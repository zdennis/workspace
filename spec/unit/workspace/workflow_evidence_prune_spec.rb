require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe Workspace::WorkflowEvidence, "#prunable? and #prune" do
  around do |example|
    Dir.mktmpdir("wf-evidence-prune") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  let(:copies) { File.join(@dir, "wr_1") }
  subject(:evidence) { described_class.new(dir: @dir) }

  def put(name, dir = copies)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, name), "x")
  end

  it "is prunable when the directory holds a copy" do
    put("plan.1.prompt.md")
    expect(evidence.prunable?("wr_1")).to be(true)
  end

  it "is not prunable with only the two reflection files" do
    put("reflection.md")
    put("reflection.prompt.md")
    expect(evidence.prunable?("wr_1")).to be(false)
  end

  it "matches the two names exactly: a step named reflection has copies that start the same way" do
    put("reflection.md")
    put("reflection.1.prompt.md")
    expect(evidence.prunable?("wr_1")).to be(true)
    evidence.prune("wr_1")
    expect(Dir.children(copies)).to eq(["reflection.md"])
  end

  it "keeps both reflection files and removes every other entry, a subdirectory included" do
    put("reflection.md")
    put("reflection.prompt.md")
    put("plan.1.prompt.md")
    put("inner.txt", File.join(copies, "sub"))

    evidence.prune("wr_1")

    expect(Dir.children(copies)).to contain_exactly("reflection.md", "reflection.prompt.md")
  end

  it "removes the directory too when nothing is left" do
    put("plan.1.prompt.md")
    evidence.prune("wr_1")
    expect(File.exist?(copies)).to be(false)
  end

  it "is not prunable and prunes nothing for an empty directory, and prune removes it" do
    FileUtils.mkdir_p(copies)
    expect(evidence.prunable?("wr_1")).to be(false)
    evidence.prune("wr_1")
    expect(File.exist?(copies)).to be(false)
  end

  it "does nothing for a missing directory" do
    expect(evidence.prunable?("wr_1")).to be(false)
    expect { evidence.prune("wr_1") }.not_to raise_error
  end

  it "follows no link in place of the directory" do
    target = File.join(@dir, "elsewhere")
    put("precious.txt", target)
    File.symlink(target, copies)

    expect(evidence.prunable?("wr_1")).to be(false)
    evidence.prune("wr_1")

    expect(File.exist?(File.join(target, "precious.txt"))).to be(true)
    expect(File.symlink?(copies)).to be(true)
  end

  it "removes a link inside the directory without touching its target" do
    outside = File.join(@dir, "outside.txt")
    File.write(outside, "keep")
    FileUtils.mkdir_p(copies)
    File.symlink(outside, File.join(copies, "plan.1.out.0.x"))

    evidence.prune("wr_1")

    expect(File.read(outside)).to eq("keep")
    expect(File.exist?(copies)).to be(false)
  end

  it "answers from #remove whether the evidence is gone" do
    put("plan.1.prompt.md")
    expect(evidence.remove("wr_1")).to be(true)
    expect(evidence.remove("wr_1")).to be(true)
    expect(evidence.remove("../x")).to be(false)

    put("plan.1.prompt.md")
    allow(FileUtils).to receive(:rm_rf)
    expect(evidence.remove("wr_1")).to be(false)
  end

  it "refuses an id that is not a run id" do
    put("a.txt", File.join(@dir, "x"))
    ["../x", "/tmp", "", nil, ".hidden", "a/b", 5].each do |id|
      expect(evidence.prunable?(id)).to be(false)
      evidence.prune(id)
    end
    expect(File.exist?(File.join(@dir, "x", "a.txt"))).to be(true)
  end
end
