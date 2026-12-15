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

  describe "#rotate_open" do
    let(:now) { [0] }
    let(:log) { described_class.new(max_bytes: 100, clock: -> { now[0] }) }
    let(:out) { File.open(path, "a") }
    let(:err) { File.open(path, "a") }

    after do
      out.close unless out.closed?
      err.close unless err.closed?
    end

    it "renames a large log and points both streams at a fresh file" do
      out.write("o" * 120)
      err.write("e" * 80)

      expect(log.rotate_open(path, out: out, err: err)).to be(true)
      out.write("new-out\n")
      err.write("new-err\n")
      out.flush
      err.flush

      expect(File.read("#{path}.1")).to eq(("o" * 120) + ("e" * 80))
      expect(File.read(path)).to eq("new-out\nnew-err\n")
      expect(out.sync).to be(true)
      expect(err.sync).to be(true)
    end

    it "replaces an older .1" do
      File.write("#{path}.1", "ancient")
      out.write("x" * 120)

      log.rotate_open(path, out: out, err: err)

      expect(File.read("#{path}.1")).to eq("x" * 120)
    end

    it "leaves a log under the limit alone" do
      out.write("x" * 10)

      expect(log.rotate_open(path, out: out, err: err)).to be(false)
      expect(File.exist?("#{path}.1")).to be(false)
    end

    it "leaves the log alone when stdout is not that file" do
      File.write(path, "x" * 200)
      other = File.open(File.join(tmpdir, "other"), "a")

      expect(log.rotate_open(path, out: other, err: other)).to be(false)
      expect(log.rotate_open(path, out: StringIO.new, err: StringIO.new)).to be(false)
      expect(File.exist?("#{path}.1")).to be(false)
    ensure
      other&.close
    end

    it "does not reopen an err that is another file" do
      other = File.open(File.join(tmpdir, "other"), "a")
      out.write("x" * 200)

      log.rotate_open(path, out: out, err: other)
      other.write("kept")
      other.flush

      expect(File.read(File.join(tmpdir, "other"))).to eq("kept")
    ensure
      other&.close
    end

    it "checks the size at most once a minute" do
      out.write("x" * 10)
      log.rotate_open(path, out: out, err: err)
      out.write("x" * 200)
      out.flush

      now[0] = 59
      expect(log.rotate_open(path, out: out, err: err)).to be(false)
      expect(File.exist?("#{path}.1")).to be(false)

      now[0] = 60
      expect(log.rotate_open(path, out: out, err: err)).to be(true)
    end

    it "is safe for a missing file" do
      expect(log.rotate_open(File.join(tmpdir, "gone.log"), out: StringIO.new, err: StringIO.new)).to be(false)
      out
      FileUtils.rm_f(path)
      expect(log.rotate_open(path, out: out, err: err)).to be(false)
    end
  end

  describe Workspace::AgentdLog::Rotation do
    it "rotates its path on a tick" do
      log = double("log")
      out = StringIO.new
      err = StringIO.new
      expect(log).to receive(:rotate_open).with("/p.log", out: out, err: err)

      described_class.new(log: log, path: "/p.log", out: out, err: err).tick
    end
  end
end
