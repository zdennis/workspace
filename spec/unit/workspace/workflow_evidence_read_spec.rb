require "spec_helper"
require "tmpdir"
require "fileutils"
require "digest"

RSpec.describe Workspace::WorkflowEvidence, "#read and #copy_path" do
  around do |example|
    Dir.mktmpdir("wf-evidence-read") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  let(:copies) { File.join(@dir, "wr_1") }
  subject(:evidence) { described_class.new(dir: @dir) }

  before { FileUtils.mkdir_p(copies) }

  def sha(text) = Digest::SHA256.hexdigest(text)

  def entry(name, text, extra = {})
    {"name" => name, "kind" => "output", "sha256" => sha(text), "bytes" => text.bytesize}.merge(extra)
  end

  it "returns the bytes of a copy whose hash matches, as binary" do
    File.write(File.join(copies, "a.out"), "café")
    bytes, problem = evidence.read("wr_1", entry("a.out", "café"), max_bytes: 100)
    expect(problem).to be_nil
    expect(bytes).to eq("café".b)
    expect(bytes.encoding).to eq(Encoding::BINARY)
  end

  it "reports a copy changed by one byte" do
    File.write(File.join(copies, "a.out"), "abd")
    expect(evidence.read("wr_1", entry("a.out", "abc"), max_bytes: 100)).to eq([nil, "changed"])
  end

  it "reports a link in place of the copy as missing" do
    File.write(File.join(@dir, "real"), "abc")
    File.symlink(File.join(@dir, "real"), File.join(copies, "a.out"))
    expect(evidence.read("wr_1", entry("a.out", "abc"), max_bytes: 100)).to eq([nil, "missing"])
  end

  it "reports a directory in place of the copy as missing" do
    FileUtils.mkdir_p(File.join(copies, "a.out"))
    expect(evidence.read("wr_1", entry("a.out", "abc"), max_bytes: 100)).to eq([nil, "missing"])
  end

  it "reports a gone copy as missing" do
    expect(evidence.read("wr_1", entry("a.out", "abc"), max_bytes: 100)).to eq([nil, "missing"])
  end

  it "reports a copy past max_bytes" do
    File.write(File.join(copies, "a.out"), "abcdef")
    expect(evidence.read("wr_1", entry("a.out", "abcdef"), max_bytes: 5)).to eq([nil, "too_large"])
  end

  it "refuses a name with a slash" do
    File.write(File.join(@dir, "x"), "abc")
    expect(evidence.read("wr_1", entry("../x", "abc"), max_bytes: 100)).to eq([nil, "invalid_name"])
  end

  it "refuses a run id that is not one" do
    expect(evidence.read("../wr_1", entry("a.out", "abc"), max_bytes: 100)).to eq([nil, "no_evidence_directory"])
  end

  it "reports not_copied for each marker that says nothing was copied" do
    File.write(File.join(copies, "a.out"), "abc")
    [{"problem" => "missing"}, {"too_large" => true}, {"sha256" => nil}].each do |marker|
      expect(evidence.read("wr_1", entry("a.out", "abc").merge(marker), max_bytes: 100)).to eq([nil, "not_copied"])
    end
  end

  describe "#copy_path" do
    it "gives the path of a plain name in a real run directory" do
      expect(evidence.copy_path("wr_1", "a.out")).to eq([File.join(copies, "a.out"), nil])
    end

    it "names why a path is refused" do
      expect(evidence.copy_path("wr_1", "a/b")).to eq([nil, "invalid_name"])
      expect(evidence.copy_path("wr_2", "a")).to eq([nil, "no_evidence_directory"])
    end

    it "refuses a run directory that is a link" do
      FileUtils.mkdir_p(File.join(@dir, "elsewhere"))
      File.symlink(File.join(@dir, "elsewhere"), File.join(@dir, "wr_3"))
      expect(evidence.copy_path("wr_3", "a")).to eq([nil, "no_evidence_directory"])
    end
  end
end
