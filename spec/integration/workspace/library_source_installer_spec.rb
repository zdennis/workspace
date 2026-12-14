require "tmpdir"
require "json"
require "spec_helper"

RSpec.describe Workspace::LibrarySourceInstaller do
  let(:root) { Dir.mktmpdir }
  let(:state_dir) { File.join(root, "state") }
  let(:store) { Workspace::LibraryStore.new(dir: File.join(root, "global"), scope: "global") }
  let(:local) { File.join(root, "local-lib") }
  let(:remote) { "acme/lib/root" }
  let(:entries) { [remote, local] }
  let(:resolver) do
    values = entries
    view = double("view")
    allow(view).to receive(:raw).with("library.sources") { values }
    double("ConfigResolver", view: view).tap { |r| allow(r).to receive(:view).with(workspace: "", upto: "global").and_return(view) }
  end
  let(:source_dirs) { Workspace::LibrarySourceDirs.new(config_resolver: resolver, state_dir: state_dir, home: root) }

  def dir(name, path) = {"type" => "dir", "name" => name, "path" => path}

  def file(name, path, sha) = {"type" => "file", "name" => name, "path" => path, "sha" => sha}

  let(:listings) do
    {
      "repos/acme/lib/contents/root" => [dir("play", "root/play"), dir("skill", "root/skill")],
      "repos/acme/lib/contents/root/play" => [file("a.md", "root/play/a.md", "sha-a"), file("b.md", "root/play/b.md", "sha-b")],
      "repos/acme/lib/contents/root/skill" => [dir("tdd", "root/skill/tdd")],
      "repos/acme/lib/contents/root/skill/tdd" => [file("SKILL.md", "root/skill/tdd/SKILL.md", "sha-t")]
    }
  end
  let(:runner) do
    ->(argv, chdir:, timeout:) do
      next ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n", "", true] if argv.last.include?("/commits/")
      key = argv.last.sub(/\?ref=\h{40}\z/, "")
      next ["# #{key.split("/").last(2).join("/")}\n", "", true] if argv.include?("-H")
      next [JSON.generate(listings.fetch(key)), "", true] if listings.key?(key)
      ["", "gh: Not Found", false]
    end
  end
  let(:fetcher) { Workspace::LibrarySourceFetcher.new(runner: runner, home: root, clock: -> { Time.utc(2026, 1, 1) }) }
  subject(:installer) { described_class.new(source_dirs: source_dirs, fetcher: fetcher, store: store, state_dir: state_dir) }

  before do
    FileUtils.mkdir_p(File.join(local, "prompt"))
    File.write(File.join(local, "prompt/hello.md"), "say hello\n")
  end

  after { FileUtils.rm_rf(root) }

  it "installs a remote and a local source into the global store and caches only the remote" do
    report = installer.install

    expect(report["failed"]).to be(false)
    expect(report["sources"].map { |r| [r["kind"], r["outcome"]] }).to eq([%w[github installed], %w[local installed]])
    expect(store.entries.map { |e| e["ref"] }).to eq(%w[play/a play/b prompt/hello skill/tdd])
    cache = Workspace::LibrarySourceDirs.cache_dir(state_dir, remote)
    expect(JSON.parse(File.read(File.join(cache, "manifest.json")))["files"].keys).to eq(%w[play/a.md play/b.md skill/tdd/SKILL.md])
    expect(Dir.children(File.join(state_dir, ".library-sources"))).to eq([File.basename(cache)])
    expect(source_dirs.call).to eq([cache, local])
  end

  it "is unchanged on a second run, then updates, removes and refuses by the same rules" do
    installer.install
    expect(installer.install["sources"].map { |r| r["outcome"] }).to eq(%w[unchanged unchanged])

    listings["repos/acme/lib/contents/root/play"] = [file("a.md", "root/play/a.md", "sha-a2")]
    report = installer.install

    expect(report["sources"][0]["removed"]).to eq(["play/b"])
    expect(store.find("play", "b")).to be_nil
    expect(store.find("prompt", "hello")).not_to be_nil

    store.write("play", "a", "my own\n")
    resynced = installer.install(only: 1)
    expect(resynced["sources"][0]["entries"].to_h { |e| [e["ref"], e["outcome"]] }).to eq("play/a" => "updated", "skill/tdd" => "unchanged")
    expect(store.read("play", "a")).to start_with("# ")
  end

  it "refuses a conflict with a hand-made entry and replaces it with force" do
    store.write("prompt", "hello", "mine\n")

    report = installer.install

    expect(report["failed"]).to be(true)
    expect(report["sources"].map { |r| r["outcome"] }).to eq(%w[installed refused])
    expect(report["sources"][1]["problems"].first["code"]).to eq("library_entry_exists")
    expect(store.read("prompt", "hello")).to eq("mine\n")

    forced = installer.install(only: 2, force: true)
    expect(forced["sources"][0]["entries"].first["outcome"]).to eq("updated")
    expect(store.read("prompt", "hello")).to eq("say hello\n")
  end

  it "leaves the store and cache untouched on a dry run" do
    installer.install(dry_run: true)

    expect(Dir.exist?(store.dir)).to be(false)
    expect(Dir.glob("**/*", base: File.join(state_dir, ".library-sources"))).to be_empty
  end
end
