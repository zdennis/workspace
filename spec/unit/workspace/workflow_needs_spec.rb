require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkflowNeeds do
  let(:git) { FakeGit.new(remote_names: %w[origin], path_in_commit: true) }
  let(:library) { instance_double(Workspace::Library) }
  let(:features) { {"envelope" => 3, "no_input" => 1} }
  let(:exec_program) { class_double(Workspace::WorkflowExecProgram, problem: nil) }
  let(:checker) { described_class.new(git: git, library: library, features: features, exec_program: exec_program) }
  let(:dir) { Dir.mktmpdir }
  let(:place) { described_class::Place.in_directory(dir) }

  before { allow(library).to receive(:pack).and_return([{}, ""]) }

  after { FileUtils.remove_entry(dir) }

  def check(needs, cwd: dir, place: self.place) = checker.call(needs, cwd: cwd, place: place)

  describe "files in a directory" do
    it "is met by a file or a directory" do
      File.write(File.join(dir, "a.md"), "x")
      Dir.mkdir(File.join(dir, "docs"))
      expect(check({"files" => %w[a.md docs]}).unmet).to eq([])
    end

    it "follows a symlink to a directory" do
      Dir.mkdir(File.join(dir, "real"))
      File.symlink("real", File.join(dir, "link"))
      expect(check({"files" => %w[link]}).unmet).to eq([])
    end

    it "is unmet when missing, naming where" do
      item = check({"files" => %w[a.md]}).unmet.first
      expect(item).to include("kind" => "file", "name" => "a.md", "where" => dir)
      expect(item["problem"]).to include("is not in #{dir}")
    end
  end

  describe "files in a commit" do
    let(:place) { described_class::Place.in_commit(repo: "/repo", commit: "abc123", label: "origin/main") }

    it "is met when the commit holds it" do
      expect(check({"files" => %w[a.md]}).unmet).to eq([])
      expect(git.calls).to include([:path_in_commit?, "/repo", "abc123", "a.md"])
    end

    it "is unmet when the commit lacks it, with a fix naming --base and fetch" do
      git = FakeGit.new(path_in_commit: false)
      checker = described_class.new(git: git, library: library, features: features, exec_program: exec_program)
      item = checker.call({"files" => %w[a.md]}, cwd: dir, place: place).unmet.first
      expect(item).to include("where" => "origin/main")
      expect(item["fix"]).to include("origin/main", "--base", "git fetch")
    end

    it "is unmet, never a pass, when git cannot answer" do
      git = FakeGit.new(path_in_commit: nil)
      checker = described_class.new(git: git, library: library, features: features, exec_program: exec_program)
      item = checker.call({"files" => %w[a.md]}, cwd: dir, place: place).unmet.first
      expect(item["problem"]).to include("could not be read")
    end

    it "counts a copied path as present by exact path only" do
      git = FakeGit.new(path_in_commit: false)
      checker = described_class.new(git: git, library: library, features: features, exec_program: exec_program)
      copied = described_class::Place.in_commit(repo: "/repo", commit: "abc", label: "origin/main", copied: %w[.env])
      result = checker.call({"files" => %w[.env .env.local]}, cwd: dir, place: copied)
      expect(result.unmet.map { |item| item["name"] }).to eq(%w[.env.local])
      expect(git.calls.map { |call| call.last }).to eq(%w[.env.local])
    end
  end

  it "reports an unreadable place as an unmet file with the reason" do
    unreadable = described_class::Place.unreadable("the base is gone", label: "origin/main")
    item = check({"files" => %w[a.md]}, place: unreadable).unmet.first
    expect(item["problem"]).to include("the base is gone")
    expect(item["where"]).to eq("origin/main")
    expect(check({"files" => %w[a.md]}, place: described_class::Place.unreadable("gone")).unmet.first).not_to have_key("where")
  end

  it "does not report a copied file of an unreadable place" do
    unreadable = described_class::Place.unreadable("gone", copied: %w[.env])
    expect(check({"files" => %w[.env]}, place: unreadable).unmet).to eq([])
  end

  describe "programs" do
    it "is unmet with the rule's problem" do
      allow(exec_program).to receive(:problem).with("gh", checkout: dir).and_return("is not on PATH")
      expect(check({"programs" => %w[gh]}).unmet).to match([include("kind" => "program", "name" => "gh", "problem" => "is not on PATH")])
    end

    it "is met when the rule has no problem" do
      expect(check({"programs" => %w[gh]}).unmet).to eq([])
    end
  end

  describe "remotes" do
    it "is met by a listed remote and unmet by another" do
      result = check({"remotes" => %w[origin upstream]})
      expect(result.unmet.map { |item| item["name"] }).to eq(%w[upstream])
      expect(result.unmet.first["fix"]).to include("git remote add upstream")
      expect(check({"remotes" => ["a;b"]}).unmet.first["fix"]).to include('git remote add a\;b URL')
    end

    it "is unmet when git cannot answer" do
      checker = described_class.new(git: FakeGit.new(remote_names: nil), library: library, features: features, exec_program: exec_program)
      expect(checker.call({"remotes" => %w[origin]}, cwd: dir, place: place).unmet.first["problem"]).to include("could not be read")
    end
  end

  describe "packs" do
    it "reads the library from cwd" do
      check({"packs" => %w[commits]})
      expect(library).to have_received(:pack).with("commits", cwd: dir)
    end

    it "is unmet for an unknown entry, with the library's message less its full stop" do
      allow(library).to receive(:pack).and_raise(Workspace::Error.new("No library entry 'play/x'.", code: "unknown_library_entry"))
      item = check({"packs" => %w[x]}).unmet.first
      expect(item).to include("kind" => "pack", "name" => "x", "problem" => "No library entry 'play/x'")
    end

    it "is unmet for a bad name" do
      allow(library).to receive(:pack).and_raise(Workspace::UsageError, "'X' is not a valid library name")
      expect(check({"packs" => %w[X]}).unmet.first["problem"]).to include("not a valid pack name")
    end

    it "is unmet for an entry that can't be read, with or without a cwd, and still judges the rest" do
      allow(library).to receive(:pack).and_raise(Workspace::Error.new("Can't read play/x at /p: gone.", code: "library_source_missing"))
      result = check({"packs" => %w[x], "workspace" => {"nonesuch" => 1}})
      expect(result.unmet.map { |item| item["kind"] }).to eq(%w[pack workspace])
      expect(result.unmet.first).to include("name" => "x", "problem" => "Can't read play/x at /p: gone", "fix" => /Restore the file/)
      without_cwd = check({"packs" => %w[x]}, cwd: nil, place: nil)
      expect(without_cwd.unmet.size).to eq(1)
      expect(without_cwd.not_checked).to be_empty
    end

    it "lets any other error through" do
      allow(library).to receive(:pack).and_raise(Workspace::Error.new("cannot read", code: "config_parse"))
      expect { check({"packs" => %w[x]}) }.to raise_error(Workspace::Error, "cannot read")
    end
  end

  describe "workspace features" do
    it "is met at an equal or higher revision" do
      expect(check({"workspace" => {"envelope" => 2, "no_input" => 1}}).unmet).to eq([])
    end

    it "is unmet below, with wanted and found" do
      item = check({"workspace" => {"envelope" => 4}}).unmet.first
      expect(item).to include("kind" => "workspace", "name" => "envelope", "wanted" => 4, "found" => 3)
      expect(item["problem"]).to eq("is at revision 3, and 4 is wanted")
      expect(item["fix"]).to include("brew upgrade workspace")
    end

    it "is unmet for an unknown name, found 0" do
      item = check({"workspace" => {"nope" => 1}}).unmet.first
      expect(item).to include("found" => 0, "wanted" => 1)
      expect(item["fix"]).to include("workspace capabilities")
    end
  end

  it "lists every kind at once in a fixed order" do
    allow(exec_program).to receive(:problem).and_return("is not on PATH")
    allow(library).to receive(:pack).and_raise(Workspace::Error.new("No library entry.", code: "unknown_library_entry"))
    needs = {"workspace" => {"nope" => 1}, "packs" => %w[x], "remotes" => %w[upstream], "programs" => %w[gh], "files" => %w[a.md]}
    expect(check(needs).unmet.map { |item| item["kind"] }).to eq(%w[file program remote pack workspace])
  end

  it "checks nothing when nothing is declared" do
    expect(check({})).to have_attributes(unmet: [], not_checked: [])
  end

  describe "a nil cwd or place" do
    it "leaves files unchecked with a nil place" do
      result = check({"files" => %w[a.md], "programs" => %w[gh]}, place: nil)
      expect(result).to have_attributes(unmet: [], not_checked: %w[file])
    end

    it "leaves remotes and unknown packs unchecked with a nil cwd, and still judges programs and features" do
      allow(exec_program).to receive(:problem).and_return("is not on PATH")
      allow(library).to receive(:pack).and_raise(Workspace::Error.new("No library entry.", code: "unknown_library_entry"))
      result = check({"remotes" => %w[origin], "packs" => %w[x y], "programs" => %w[gh], "workspace" => {"nope" => 1}}, cwd: nil)
      expect(result.not_checked).to eq(%w[remote pack])
      expect(result.unmet.map { |item| item["kind"] }).to eq(%w[program workspace])
    end
  end

  describe ".lines" do
    it "gives a line and a fix line for each item, escaped" do
      lines = described_class.lines([{"kind" => "file", "name" => "a\e[2J", "problem" => "is not in x", "fix" => "Add it."}])
      expect(lines).to eq(["file a\\e[2J: is not in x", "  Add it."])
    end
  end
end
