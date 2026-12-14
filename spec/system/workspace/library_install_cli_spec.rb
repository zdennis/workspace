require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

# `library install` (REF-less) through a real build_cli (a system spec: build_cli runs git) over a throwaway HOME and a local source directory.
RSpec.describe "workspace library install through build_cli" do
  around do |example|
    Dir.mktmpdir("library-install-cli") do |dir|
      saved = ENV.to_h
      begin
        @home = File.realpath(dir)
        ENV.replace("HOME" => @home, "PATH" => File.dirname(RbConfig.ruby), "XDG_STATE_HOME" => File.join(@home, "state"), "XDG_CONFIG_HOME" => File.join(@home, "config"))
        example.run
      ensure
        ENV.replace(saved)
      end
    end
  end

  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:exits) { [] }
  let(:source_dir) { File.join(@home, "src") }

  let(:held) { %w[one two] }
  let(:runner) do
    names = -> { held }
    lambda do |argv, chdir:, timeout:|
      next ["aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n", "", true] if argv.last.include?("/commits/")
      key = argv.last.sub(/\?ref=\h{40}\z/, "")
      next ["# #{key.split("/").last}\n", "", true] if argv.include?("-H")
      next [JSON.generate([{"type" => "dir", "name" => "play", "path" => "root/play"}]), "", true] if key == "repos/acme/lib/contents/root"
      if key == "repos/acme/lib/contents/root/play"
        files = names.call.map { |n| {"type" => "file", "name" => "#{n}.md", "path" => "root/play/#{n}.md", "sha" => "sha-#{n}"} }
        next [JSON.generate(files), "", true]
      end
      ["", "gh: Not Found", false]
    end
  end

  def run_cli(*args)
    [out, err].each do |io|
      io.truncate(0)
      io.rewind
    end
    exits.clear
    Workspace.build_cli(output: out, error_output: err, input: StringIO.new, env: {}, library_source_runner: runner).run(args)
  rescue SystemExit => e
    exits << e.status
  end

  def write_play(name, body = "# #{name}\n")
    FileUtils.mkdir_p(File.join(source_dir, "play"))
    File.write(File.join(source_dir, "play", "#{name}.md"), body)
  end

  it "answers a well-formed document with no sources set" do
    run_cli("library", "install", "--json")

    doc = JSON.parse(out.string)
    expect(exits).to eq([])
    expect(doc).to include("ok" => true, "action" => "library install", "dry_run" => false, "failed" => false, "results" => [])
  end

  it "installs a local source into the global library, then reports it unchanged" do
    write_play("kickoff")
    run_cli("config", "set", "library.sources", source_dir, "--scope", "global")
    expect(exits).to eq([])

    run_cli("library", "install", "--json")
    row = JSON.parse(out.string)["results"].first
    expect(row).to include("index" => 1, "source" => source_dir, "kind" => "local", "outcome" => "installed")
    expect(row["entries"].first).to include("ref" => "play/kickoff", "outcome" => "installed")

    run_cli("library", "show", "play/kickoff", "--global")
    expect(out.string).to eq("# kickoff\n")

    run_cli("library", "install", "--json")
    expect(JSON.parse(out.string)["results"].first).to include("outcome" => "unchanged")
  end

  it "writes nothing under --dry-run and prints rows in words without --json" do
    write_play("kickoff")
    run_cli("config", "set", "library.sources", source_dir, "--scope", "global")

    run_cli("library", "install", "--dry-run")

    expect(out.string).to include("source:1 #{source_dir}: installed", "installed: play/kickoff", "1 of 1 library sources checked.")
    run_cli("library", "list", "--global", "--json")
    expect(JSON.parse(out.string)["entries"]).to eq([])
  end

  it "refuses a source whole and exits 1 when an entry is invalid" do
    write_play("Bad Name")
    run_cli("config", "set", "library.sources", source_dir, "--scope", "global")

    run_cli("library", "install", "--json")

    expect(exits).to eq([1])
    doc = JSON.parse(out.string)
    expect(doc).to include("failed" => true, "status" => "failed")
    expect(doc["results"].first).to include("outcome" => "refused")
    expect(doc["results"].first["problems"]).not_to be_empty
  end

  it "refuses --source past the end of the list with a usage error document and exit 1" do
    run_cli("library", "install", "--source", "3", "--json")

    expect(JSON.parse(out.string)).to include("ok" => false, "code" => "usage")
    expect(exits).to eq([1])
  end

  %w[0 abc].each do |bad|
    it "refuses --source #{bad} with a usage error document and exit 1" do
      run_cli("library", "install", "--source", bad, "--json")

      expect(JSON.parse(out.string)).to include("ok" => false, "code" => "usage")
      expect(exits).to eq([1])
    end
  end

  it "says so in words when no sources are set" do
    run_cli("library", "install")

    expect(out.string).to include("No library.sources are set")
  end

  it "prints the refused row with its problem in words" do
    write_play("Bad Name")
    run_cli("config", "set", "library.sources", source_dir, "--scope", "global")

    run_cli("library", "install")

    expect(out.string).to include("source:1 #{source_dir}: refused", "nothing from this source was installed.", "(library_source_invalid)")
  end

  it "reports an entry a GitHub source no longer holds as removed, in the document and in words" do
    run_cli("config", "set", "library.sources", "acme/lib/root", "--scope", "global")
    run_cli("library", "install", "--json")
    expect(JSON.parse(out.string)["results"].first["entries"].map { |e| e["ref"] }).to eq(%w[play/one play/two])
    expect(JSON.parse(out.string)["results"].first).to include("ref" => nil, "commit" => "a" * 40)

    held.replace(%w[one])
    run_cli("library", "install", "--json")
    expect(JSON.parse(out.string)["results"].first["removed"]).to eq(["play/two"])

    held.replace(%w[]).push("three")
    run_cli("library", "install")
    expect(out.string).to include("removed: play/one", "installed: play/three", "source:1 acme/lib/root: installed at #{"a" * 12}\n")
  end

  describe "refusal codes, --force and --source" do
    let(:other_dir) { File.join(@home, "src2") }

    def write_other_play(name, body = "# #{name}\n")
      FileUtils.mkdir_p(File.join(other_dir, "play"))
      File.write(File.join(other_dir, "play", "#{name}.md"), body)
    end

    def set_sources(*dirs)
      run_cli("config", "set", "library.sources", dirs.join(","), "--scope", "global")
      expect(exits).to eq([])
    end

    it "carries library_source_invalid in the --json problems of a refused source" do
      write_play("Bad Name")
      set_sources(source_dir)

      run_cli("library", "install", "--json")

      problems = JSON.parse(out.string)["results"].first["problems"]
      expect(problems.map { |p| p["code"] }).to eq(["library_source_invalid"])
    end

    context "with a global entry whose content differs from the source's" do
      before do
        write_play("kickoff", "# first\n")
        set_sources(source_dir)
        run_cli("library", "install")
        expect(exits).to eq([])
        write_play("kickoff", "# second\n")
      end

      it "carries library_entry_exists in the --json problems and leaves the entry alone" do
        run_cli("library", "install", "--json")

        expect(exits).to eq([1])
        problems = JSON.parse(out.string)["results"].first["problems"]
        expect(problems.map { |p| p["code"] }).to eq(["library_entry_exists"])
        run_cli("library", "show", "play/kickoff", "--global")
        expect(out.string).to eq("# first\n")
      end

      it "replaces the entry under --force" do
        run_cli("library", "install", "--force", "--json")

        expect(exits).to eq([])
        expect(JSON.parse(out.string)["results"].first["entries"].first).to include("ref" => "play/kickoff", "outcome" => "updated")
        run_cli("library", "show", "play/kickoff", "--global")
        expect(out.string).to eq("# second\n")
      end
    end

    it "installs only the Nth source under --source 1" do
      write_play("kickoff")
      write_other_play("other")
      set_sources(source_dir, other_dir)

      run_cli("library", "install", "--source", "1", "--json")

      expect(exits).to eq([])
      expect(JSON.parse(out.string)["results"].map { |r| r["index"] }).to eq([1])
      run_cli("library", "list", "--global", "--json")
      expect(JSON.parse(out.string)["entries"].map { |e| e["ref"] }).to eq(["play/kickoff"])
    end

    it "exits 3 with a partial document when one source is refused and another installs" do
      write_play("kickoff")
      write_other_play("Bad Name")
      set_sources(source_dir, other_dir)

      run_cli("library", "install", "--json")

      expect(exits).to eq([3])
      doc = JSON.parse(out.string)
      expect(doc).to include("status" => "partial", "failed" => true)
      expect(doc["results"].map { |r| r["outcome"] }).to eq(%w[installed refused])
      run_cli("library", "show", "play/kickoff", "--global")
      expect(out.string).to eq("# kickoff\n")
    end
  end

  describe "the REF form keeps the copy behavior" do
    def usage_message
      JSON.parse(out.string)["error"]
    end

    it "refuses --source when a REF is given" do
      run_cli("library", "install", "skill/nope", "--source", "1", "--json")

      expect(JSON.parse(out.string)).to include("ok" => false, "code" => "usage")
      expect(usage_message).to eq("--source is for library install without a REF.")
      expect(exits).to eq([1])
    end

    it "refuses --from when no REF is given" do
      run_cli("library", "install", "--from", "global", "--json")

      expect(JSON.parse(out.string)).to include("ok" => false, "code" => "usage")
      expect(usage_message).to eq("--from is for library install with a REF.")
      expect(exits).to eq([1])
    end

    it "refuses --user when no REF is given" do
      run_cli("library", "install", "--user", "--json")

      expect(JSON.parse(out.string)).to include("ok" => false, "code" => "usage")
      expect(usage_message).to eq("library install without a REF takes only --source, --force, --dry-run and --json.")
      expect(exits).to eq([1])
    end

    it "takes the copy path, not the source installer, when a REF is given" do
      write_play("kickoff")
      run_cli("config", "set", "library.sources", source_dir, "--scope", "global")
      expect(exits).to eq([])

      # Run from an empty directory so a `.workspace-project` marker above the
      # repo checkout cannot decide the code.
      empty = File.join(@home, "empty")
      FileUtils.mkdir_p(empty)
      Dir.chdir(empty) { run_cli("library", "install", "play/kickoff", "--json") }

      # A REF goes to the copy verb, which first resolves a workspace (none exists
      # here): the source installer would have installed the play from the
      # configured source instead of raising.
      expect(JSON.parse(out.string)).to include("ok" => false, "code" => "not_in_workspace")
      expect(exits).to eq([1])
    end
  end
end
