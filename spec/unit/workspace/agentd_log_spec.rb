require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::AgentdLog do
  let(:tmpdir) { Dir.mktmpdir }
  let(:path) { File.join(tmpdir, "workspace-myapp.log") }

  after { FileUtils.remove_entry(tmpdir) }

  it "caps the log at 10 MB by default" do
    expect(described_class::MAX_BYTES).to eq(10 * 1024 * 1024)
  end

  it "leaves a file under the limit alone" do
    File.write(path, "x" * 100)

    expect(described_class.new.rotate_if_large(path)).to be(false)
    expect(File.read(path)).to eq("x" * 100)
    expect(File.exist?("#{path}.1")).to be(false)
  end

  it "moves a file at the limit to .1" do
    File.write(path, "x" * described_class::MAX_BYTES)

    expect(described_class.new.rotate_if_large(path)).to be(true)
    expect(File.exist?(path)).to be(false)
    expect(File.size("#{path}.1")).to eq(described_class::MAX_BYTES)
  end

  it "replaces an older .1" do
    File.write("#{path}.1", "old")
    File.write(path, "new" * 10)

    described_class.new(max_bytes: 10).rotate_if_large(path)

    expect(File.read("#{path}.1")).to eq("new" * 10)
    expect(Dir.children(tmpdir)).to eq(["workspace-myapp.log.1"])
  end

  it "is fine with a missing file" do
    expect(described_class.new.rotate_if_large(path)).to be(false)
    expect(Dir.children(tmpdir)).to be_empty
  end

  it "uses an injected limit" do
    File.write(path, "abcde")

    expect(described_class.new(max_bytes: 6).rotate_if_large(path)).to be(false)
    expect(described_class.new(max_bytes: 5).rotate_if_large(path)).to be(true)
  end

  it "reports false when the rename fails" do
    File.write(path, "abcde")
    allow(File).to receive(:rename).and_raise(Errno::EACCES)

    expect(described_class.new(max_bytes: 1).rotate_if_large(path)).to be(false)
  end
end
