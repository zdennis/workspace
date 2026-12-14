require "tmpdir"
require "json"
require "spec_helper"

RSpec.describe Workspace::LibrarySourceInstaller do
  let(:root) { Dir.mktmpdir }
  let(:state_dir) { File.join(root, "state") }
  let(:store) { Workspace::LibraryStore.new(dir: File.join(root, "global"), scope: "global") }
  let(:listed) { [] }
  let(:source_dirs) { double("LibrarySourceDirs", entries: listed) }
  # entry => {"files" => {relative => text}} for a GitHub source, or {"local" => dir}
  let(:sources) { {} }
  let(:fetched) { [] }
  let(:fetcher) do
    fetched_log = fetched
    table = sources
    Class.new do
      define_method(:fetch) do |entry, into:|
        fetched_log << entry
        spec = table.fetch(entry)
        raise spec["raise"] if spec["raise"]
        return Workspace::LibrarySourceFetcher::Result.new(dir: spec["local"], local: true, manifest: nil) if spec["local"]
        FileUtils.mkdir_p(into)
        spec["files"].each do |rel, text|
          FileUtils.mkdir_p(File.dirname(File.join(into, rel)))
          File.write(File.join(into, rel), text)
        end
        manifest = {"source" => entry, "ref" => nil, "commit" => "c" * 40, "files" => spec["files"].transform_values { |t| t.hash.to_s }, "installed_at" => "t"}
        File.write(File.join(into, "manifest.json"), JSON.generate(manifest))
        Workspace::LibrarySourceFetcher::Result.new(dir: into, local: false, manifest: manifest)
      end
    end.new
  end
  subject(:installer) { described_class.new(source_dirs: source_dirs, fetcher: fetcher, store: store, state_dir: state_dir) }

  after { FileUtils.rm_rf(root) }

  def source(entry, spec)
    listed << entry
    sources[entry] = spec
  end

  def cache(entry) = Workspace::LibrarySourceDirs.cache_dir(state_dir, entry)

  def outcomes(report, index = 0) = report["sources"][index]["entries"].to_h { |e| [e["ref"], e["outcome"]] }

  describe "installing" do
    it "reports new entries as installed and writes them to the global store" do
      source("acme/lib", {"files" => {"play/a.md" => "# A\n", "skill/tdd/SKILL.md" => "# T\n", "recipe/r.md" => "prompt: go\n"}})

      report = installer.install

      expect(report["failed"]).to be(false)
      expect(report["sources"][0]).to include("index" => 1, "source" => "acme/lib", "kind" => "github", "outcome" => "installed", "path" => cache("acme/lib"))
      expect(outcomes(report)).to eq("play/a" => "installed", "recipe/r" => "installed", "skill/tdd" => "installed")
      expect(store.read("play", "a")).to eq("# A\n")
      expect(store.read("skill", "tdd")).to eq("# T\n")
      expect(File.file?(File.join(cache("acme/lib"), "manifest.json"))).to be(true)
      expect(report["sources"][0]).to include("ref" => nil, "commit" => "c" * 40)
      expect(Dir.glob("#{cache("acme/lib")}.*")).to be_empty
    end

    it "reports identical content as unchanged" do
      store.write("play", "a", "# A\n")
      source("acme/lib", {"files" => {"play/a.md" => "# A\n"}})

      report = installer.install

      expect(outcomes(report)).to eq("play/a" => "unchanged")
      expect(report["sources"][0]["outcome"]).to eq("unchanged")
    end

    it "updates an entry its own previous install recorded when the source changed it" do
      source("acme/lib", {"files" => {"play/a.md" => "one\n"}})
      installer.install
      sources["acme/lib"] = {"files" => {"play/a.md" => "two\n"}}

      report = installer.install

      expect(outcomes(report)).to eq("play/a" => "updated")
      expect(store.read("play", "a")).to eq("two\n")
    end

    it "installs a local source in place and never copies it into the cache" do
      local = File.join(root, "local")
      FileUtils.mkdir_p(File.join(local, "play"))
      File.write(File.join(local, "play/x.md"), "# X\n")
      source(local, {"local" => local})

      report = installer.install

      expect(report["sources"][0]).to include("kind" => "local", "path" => local, "outcome" => "installed", "ref" => nil, "commit" => nil)
      expect(store.read("play", "x")).to eq("# X\n")
      expect(File.exist?(File.join(state_dir, ".library-sources"))).to be(false)
    end

    it "installs a directory kind with its whole tree from a local source" do
      local = File.join(root, "local")
      FileUtils.mkdir_p(File.join(local, "template/t"))
      File.write(File.join(local, "template/t/README.md"), "r")
      File.write(File.join(local, "template/t/project.yml"), "p")
      source(local, {"local" => local})

      installer.install

      expect(File.read(File.join(store.path_for("template", "t"), "project.yml"))).to eq("p")
    end

    it "treats duplicate entries as one source" do
      listed.push("acme/lib", "acme/lib")
      sources["acme/lib"] = {"files" => {"play/a.md" => "x"}}

      report = installer.install

      expect(report["sources"].size).to eq(1)
      expect(fetched).to eq(["acme/lib"])
    end

    it "installs only the numbered source with only:" do
      source("acme/one", {"files" => {"play/one.md" => "1"}})
      source("acme/two", {"files" => {"play/two.md" => "2"}})

      report = installer.install(only: 2)

      expect(report["sources"].map { |r| r["index"] }).to eq([2])
      expect(store.find("play", "one")).to be_nil
      expect(store.find("play", "two")).not_to be_nil
    end
  end

  describe "conflicts" do
    before do
      store.write("play", "a", "mine\n")
      source("acme/lib", {"files" => {"play/a.md" => "theirs\n", "play/b.md" => "b\n"}})
    end

    it "refuses the whole source with library_entry_exists and writes nothing" do
      report = installer.install

      expect(report["failed"]).to be(true)
      expect(report["sources"][0]["outcome"]).to eq("refused")
      expect(report["sources"][0]["problems"]).to contain_exactly(include("file" => "play/a", "code" => "library_entry_exists"))
      expect(outcomes(report).values.uniq).to eq(["refused"])
      expect(store.read("play", "a")).to eq("mine\n")
      expect(store.find("play", "b")).to be_nil
      expect(File.exist?(cache("acme/lib"))).to be(false)
    end

    it "replaces the entry with force: true" do
      report = installer.install(force: true)

      expect(report["failed"]).to be(false)
      expect(outcomes(report)).to eq("play/a" => "updated", "play/b" => "installed")
      expect(store.read("play", "a")).to eq("theirs\n")
    end
  end

  describe "two sources holding the same entry" do
    it "refuses the later one when the copies differ, and accepts identical copies" do
      source("acme/one", {"files" => {"play/a.md" => "one\n", "play/same.md" => "s"}})
      source("acme/two", {"files" => {"play/a.md" => "two\n", "play/same.md" => "s"}})

      report = installer.install

      expect(report["sources"].map { |r| r["outcome"] }).to eq(%w[installed refused])
      expect(report["sources"][1]["problems"]).to contain_exactly(include("file" => "play/a", "code" => "library_entry_exists"))
    end
  end

  describe "validation" do
    it "refuses a source whose recipe is invalid, listing the recipe's problems" do
      source("acme/lib", {"files" => {"recipe/bad.md" => "nonsense: 1\n", "play/ok.md" => "ok"}})

      report = installer.install

      expect(report["sources"][0]["outcome"]).to eq("refused")
      expect(report["sources"][0]["problems"]).to include(include("file" => "recipe/bad.md", "code" => "invalid_recipe"))
      expect(store.find("play", "ok")).to be_nil
    end

    it "refuses an illegal name, a skill without SKILL.md and a prompt_file:" do
      source("acme/lib", {"files" => {"play/Bad_Name.md" => "x", "skill/s/other.md" => "x", "recipe/r.md" => "prompt_file: x\n",
                                      "prompt/p.md" => "---\nprompt_file: x\n---\nbody\n"}})

      problems = installer.install["sources"][0]["problems"]

      expect(problems).to include(include("file" => "play/Bad_Name.md", "code" => "library_source_invalid"))
      expect(problems).to include(include("file" => "skill/s/SKILL.md", "code" => "library_source_invalid"))
      expect(problems).to include(include("file" => "recipe/r.md", "code" => "library_source_prompt_file"))
      expect(problems).to include(include("file" => "prompt/p.md", "code" => "library_source_prompt_file"))
    end

    it "refuses a link in a local source" do
      local = File.join(root, "local")
      FileUtils.mkdir_p(File.join(local, "play"))
      File.write(File.join(root, "outside.md"), "x")
      File.symlink(File.join(root, "outside.md"), File.join(local, "play/l.md"))
      source(local, {"local" => local})

      expect(installer.install["sources"][0]["problems"]).to include(include("file" => "play/l.md"))
    end

    it "installs the other sources when one is refused" do
      source("acme/bad", {"files" => {"play/Bad_Name.md" => "x"}})
      source("acme/good", {"files" => {"play/good.md" => "g"}})

      report = installer.install

      expect(report["failed"]).to be(true)
      expect(report["sources"].map { |r| r["outcome"] }).to eq(%w[refused installed])
      expect(store.read("play", "good")).to eq("g")
      expect(File.exist?(cache("acme/bad"))).to be(false)
      expect(File.exist?(cache("acme/good"))).to be(true)
    end

    it "keeps the previous cache when a source is refused" do
      source("acme/lib", {"files" => {"play/a.md" => "a"}})
      installer.install
      sources["acme/lib"] = {"files" => {"play/Bad_Name.md" => "x"}}

      installer.install

      expect(File.file?(File.join(cache("acme/lib"), "play/a.md"))).to be(true)
    end

    it "refuses only the source whose fetch fails, cleans its staging directory and installs the others" do
      source("acme/one", {"files" => {"play/one.md" => "1"}})
      source("acme/two", {"raise" => Workspace::Error.new("no access", code: "library_source_failed")})

      report = installer.install

      expect(report["failed"]).to be(true)
      expect(report["sources"].map { |r| r["outcome"] }).to eq(%w[installed refused])
      expect(report["sources"][1]["problems"]).to contain_exactly(include("code" => "library_source_failed", "message" => "no access"))
      expect(store.find("play", "one")).not_to be_nil
      expect(Dir.glob(File.join(state_dir, ".library-sources", "*.staging-*"))).to be_empty
    end

    it "refuses a source whole when a staged file cannot be read" do
      local = File.join(root, "local")
      FileUtils.mkdir_p(File.join(local, "play"))
      File.write(File.join(local, "play/ok.md"), "ok")
      File.write(File.join(local, "play/locked.md"), "x")
      File.chmod(0o000, File.join(local, "play/locked.md"))
      source(local, {"local" => local})
      source("acme/good", {"files" => {"play/good.md" => "g"}})

      report = installer.install

      expect(report["sources"].map { |r| r["outcome"] }).to eq(%w[refused installed])
      expect(report["sources"][0]["problems"]).to contain_exactly(include("file" => "play/locked", "code" => "library_source_invalid"))
      expect(store.find("play", "ok")).to be_nil
    ensure
      File.chmod(0o644, File.join(local, "play/locked.md"))
    end

    it "does not require a README.md for a spine or a template, but a SKILL.md for a skill" do
      source("acme/lib", {"files" => {"spine/s/stage.md" => "s", "template/t/project.yml" => "p", "skill/k/other.md" => "o"}})

      problems = installer.install["sources"][0]["problems"]

      expect(problems.map { |p| p["file"] }).to eq(["skill/k/SKILL.md"])
    end

    it "installs a spine and a template that have no README.md" do
      source("acme/lib", {"files" => {"spine/s/stage.md" => "s", "template/t/project.yml" => "p"}})

      report = installer.install

      expect(outcomes(report)).to eq("spine/s" => "installed", "template/t" => "installed")
      expect(File.read(File.join(store.path_for("template", "t"), "project.yml"))).to eq("p")
    end
  end

  describe "removal" do
    it "removes an entry the source's previous manifest recorded and the source dropped" do
      source("acme/lib", {"files" => {"play/a.md" => "a", "play/b.md" => "b"}})
      installer.install
      sources["acme/lib"] = {"files" => {"play/a.md" => "a"}}

      report = installer.install

      expect(report["sources"][0]["removed"]).to eq(["play/b"])
      expect(report["sources"][0]["outcome"]).to eq("installed")
      expect(store.find("play", "b")).to be_nil
      expect(store.find("play", "a")).not_to be_nil
    end

    it "never removes anything for a source that was never installed from" do
      store.write("play", "b", "mine")
      source("acme/lib", {"files" => {"play/a.md" => "a"}})

      report = installer.install

      expect(report["sources"][0]["removed"]).to eq([])
      expect(store.find("play", "b")).not_to be_nil
    end

    it "never removes an entry added by hand, even one named like a dropped one's neighbour" do
      source("acme/lib", {"files" => {"play/a.md" => "a"}})
      installer.install
      store.write("play", "hand", "by hand")
      sources["acme/lib"] = {"files" => {"play/z.md" => "z"}}

      installer.install

      expect(store.find("play", "hand")).not_to be_nil
    end

    it "keeps a dropped entry another source in the run still holds" do
      source("acme/one", {"files" => {"play/a.md" => "a"}})
      installer.install
      source("acme/two", {"files" => {"play/a.md" => "a"}})
      sources["acme/one"] = {"files" => {"play/other.md" => "o"}}

      installer.install

      expect(store.find("play", "a")).not_to be_nil
    end
  end

  describe "removal and other sources" do
    it "keeps a dropped entry another listed source still holds, even when only: leaves that source out" do
      source("acme/a", {"files" => {"play/x.md" => "x"}})
      source("acme/b", {"files" => {"play/x.md" => "x"}})
      installer.install
      sources["acme/a"] = {"files" => {"play/y.md" => "y"}}

      report = installer.install(only: 1)

      expect(report["sources"][0]["removed"]).to eq([])
      expect(store.find("play", "x")).not_to be_nil
    end
  end

  describe "the store" do
    it "refuses a project-scope store" do
      project = Workspace::LibraryStore.new(dir: File.join(root, "p"), scope: "project", project: "demo")

      expect { described_class.new(source_dirs: source_dirs, fetcher: fetcher, store: project, state_dir: state_dir) }
        .to raise_error(ArgumentError, /global/)
    end
  end

  describe "dry_run" do
    it "reports the outcomes and writes nothing" do
      store.write("play", "gone", "g")
      source("acme/lib", {"files" => {"play/gone.md" => "g", "play/old.md" => "o"}})
      installer.install
      sources["acme/lib"] = {"files" => {"play/gone.md" => "g", "play/new.md" => "n"}}
      before = Dir.glob("**/*", base: root).sort

      report = installer.install(dry_run: true)

      expect(report["dry_run"]).to be(true)
      expect(outcomes(report)).to eq("play/gone" => "unchanged", "play/new" => "installed")
      expect(report["sources"][0]["removed"]).to eq(["play/old"])
      expect(Dir.glob("**/*", base: root).sort).to eq(before)
    end

    it "still refuses what a real run would refuse" do
      source("acme/lib", {"files" => {"play/Bad_Name.md" => "x"}})

      expect(installer.install(dry_run: true)["failed"]).to be(true)
    end
  end

  describe "the only: selection" do
    before { source("acme/lib", {"files" => {"play/a.md" => "a"}}) }

    [0, 2, -1, "1", 1.5, "x"].each do |bad|
      it "refuses #{bad.inspect} as a usage error" do
        expect { installer.install(only: bad) }.to raise_error(Workspace::UsageError, /--source/)
      end
    end

    it "says so when no source is listed" do
      listed.clear

      expect { installer.install(only: 1) }.to raise_error(Workspace::UsageError, /none is listed/)
    end

    it "reports no sources when none is listed" do
      listed.clear

      expect(installer.install).to eq("sources" => [], "dry_run" => false, "failed" => false)
    end
  end
end
