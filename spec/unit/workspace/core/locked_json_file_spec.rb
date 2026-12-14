require "tmpdir"
require "json"

RSpec.describe Workspace::LockedJsonFile do
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "data.json") }
  let(:parse) do
    lambda do |text|
      return [] if text.nil? || text.strip.empty?
      JSON.parse(text)
    rescue JSON::ParserError
      raise Workspace::Error, "corrupt"
    end
  end

  subject(:file) { described_class.new(path, parse: parse) }

  after { FileUtils.remove_entry(dir) }

  def leftovers = Dir.children(dir) - ["data.json", "data.json.lock"]

  describe "#exclusive wait:" do
    it "returns UNAVAILABLE without running the block, writing or calling after: when the lock stays taken" do
      ran = false
      File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |held|
        held.flock(File::LOCK_EX)
        result = file.exclusive(wait: 0.05, after: ->(_) { ran = true }) { ran = true }
        expect(result).to eq(described_class::UNAVAILABLE)
      end
      expect(ran).to be(false)
      expect(File.exist?(path)).to be(false)
    end

    it "runs the block and writes when the lock is free" do
      expect(file.exclusive(wait: 0.05) { |data| data << "a" && :done }).to eq(:done)
      expect(JSON.parse(File.read(path))).to eq(["a"])
    end
  end

  describe "#exclusive after:" do
    it "calls after: with the result once the file is written" do
      seen = []
      after = ->(result) { seen << [result, File.exist?(path) ? JSON.parse(File.read(path)) : nil] }
      file.exclusive(after: after) { |data| (data << "a") && :done }
      expect(seen).to eq([[:done, ["a"]]])
    end

    it "does not call after: when the block raises" do
      called = false
      expect { file.exclusive(after: ->(_) { called = true }) { raise "boom" } }.to raise_error("boom")
      expect(called).to be(false)
    end
  end

  describe "#exclusive" do
    it "passes parse's empty value for no file, writes the change pretty and returns the block's result" do
      result = file.exclusive { |data| (data << "a") && :done }
      expect(result).to eq(:done)
      expect(File.read(path)).to eq(JSON.pretty_generate(["a"]))
      expect(File.stat(path).mode & 0o777).to eq(0o600)
      expect(leftovers).to be_empty
    end

    it "reads what an earlier call wrote" do
      file.exclusive { |data| data << 1 }
      expect(file.exclusive { |data| data.dup }).to eq([1])
    end

    it "writes even an unchanged document by default" do
      File.write(path, "[ ]")
      file.exclusive { |_| }
      expect(File.read(path)).to eq("[]")
    end

    it "skips the write with write: :if_changed when the data is equal" do
      File.write(path, "[ 1 ]")
      file.exclusive(write: :if_changed) { |_| }
      expect(File.read(path)).to eq("[ 1 ]")
      file.exclusive(write: :if_changed) { |data| data << 2 }
      expect(JSON.parse(File.read(path))).to eq([1, 2])
    end

    it "compares with fingerprint: when given, so a key reorder with equal values writes" do
      File.write(path, '{"a":1,"b":2}')
      generate = ->(data) { JSON.generate(data) }
      hashes = described_class.new(path, parse: ->(text) { text ? JSON.parse(text) : {} }, fingerprint: generate)
      hashes.exclusive(write: :if_changed) { |_| }
      expect(File.read(path)).to eq('{"a":1,"b":2}')
      hashes.exclusive(write: :if_changed) { |data| data.replace(data.slice("b", "a")) }
      expect(JSON.parse(File.read(path)).keys).to eq(%w[b a])
    end

    it "calls a callable tag at each write" do
      calls = 0
      tagged = described_class.new(path, parse: parse, tag: -> { calls += 1 })
      2.times { tagged.exclusive { |data| data << 1 } }
      expect(calls).to eq(2)
      expect(leftovers).to be_empty
    end

    it "writes with write: :if_true only when the block returns a true value" do
      file.exclusive(write: :if_true) { |data| (data << 1) && false }
      expect(File.exist?(path)).to be(false)
      expect(file.exclusive(write: :if_true) { |data| (data << 1) && true }).to be(true)
      expect(JSON.parse(File.read(path))).to eq([1])
    end

    it "leaves a corrupt file untouched when parse raises, and never yields" do
      File.write(path, "{nope")
      yielded = false
      expect { file.exclusive { yielded = true } }.to raise_error(Workspace::Error, "corrupt")
      expect(yielded).to be(false)
      expect(File.read(path)).to eq("{nope")
      expect(leftovers).to be_empty
    end

    it "writes nothing when the block raises" do
      File.write(path, "[1]")
      expect { file.exclusive { |data| data << 2 && raise("boom") } }.to raise_error("boom")
      expect(File.read(path)).to eq("[1]")
      expect(leftovers).to be_empty
    end

    it "turns a system error into the store's own error through access_error" do
      blocker = File.join(dir, "file")
      File.write(blocker, "")
      mapped = ->(e) { Workspace::Error.new("Could not access: #{e.class}") }
      failing = described_class.new(File.join(blocker, "data.json"), parse: parse, access_error: mapped)
      expect { failing.exclusive { |data| data << 1 } }.to raise_error(Workspace::Error, /Could not access: Errno::/)
    end

    it "raises read_error's exception, ahead of access_error, when the document can't be read" do
      File.write(path, "[]")
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with(path, anything).and_raise(Errno::EACCES)
      failing = described_class.new(path, parse: parse, read_error: ->(_) { Workspace::Error.new("cannot read") },
        access_error: ->(_) { Workspace::Error.new("no access") })
      expect { failing.exclusive { |data| data << 1 } }.to raise_error(Workspace::Error, "cannot read")
    end
  end

  describe "#shared" do
    it "yields the parsed data, writes nothing and lets other readers in" do
      File.write(path, "[ 1 ]")
      other = File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600)
      other.flock(File::LOCK_SH)
      expect(file.shared { |data| data.sum }).to eq(1)
      expect(File.read(path)).to eq("[ 1 ]")
    ensure
      other&.close
    end

    it "does not write a change the block makes" do
      File.write(path, "[1]")
      file.shared { |data| data << 2 }
      expect(File.read(path)).to eq("[1]")
    end

    it "lets parse decide what a corrupt file reads as" do
      File.write(path, "{nope")
      lenient = described_class.new(path, parse: ->(_) { [] })
      expect(lenient.shared { |data| data }).to eq([])
      expect(File.read(path)).to eq("{nope")
    end

    it "passes the system error through access_error" do
      blocker = File.join(dir, "file")
      File.write(blocker, "")
      mapped = described_class.new(File.join(blocker, "data.json"), parse: parse, access_error: ->(_) { Workspace::Error.new("no access") })
      expect { mapped.shared { |_| } }.to raise_error(Workspace::Error, "no access")
    end
  end

  describe "#peek" do
    it "yields the parsed data and returns the block's result" do
      File.write(path, '["a"]')
      expect(file.peek { |data| data + ["b"] }).to eq(%w[a b])
    end

    it "yields what parse: makes of no file when the file is absent" do
      expect(file.peek { |data| data }).to eq([])
    end

    it "raises what parse: raises for a corrupt file" do
      File.write(path, "not json")
      expect { file.peek { |_| } }.to raise_error(Workspace::Error, "corrupt")
    end

    it "makes no lock file, directory or other entry" do
      File.write(path, "[]")
      before = (Dir.glob("**/*", File::FNM_DOTMATCH, base: dir) - ["."]).sort
      file.peek { |_| }
      described_class.new(File.join(dir, "gone", "data.json"), parse: parse).peek { |_| }
      expect((Dir.glob("**/*", File::FNM_DOTMATCH, base: dir) - ["."]).sort).to eq(before)
    end

    it "reads while another process holds the exclusive lock" do
      File.write(path, '["a"]')
      File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |held|
        held.flock(File::LOCK_EX)
        expect(file.peek { |data| data }).to eq(["a"])
      end
    end

    it "raises the access error for a directory that can't be searched, not the empty value" do
      skip "root ignores directory modes" if Process.uid.zero?
      locked = File.join(dir, "locked")
      Dir.mkdir(locked)
      File.write(File.join(locked, "data.json"), "[]")
      File.chmod(0o000, locked)
      mapped = described_class.new(File.join(locked, "data.json"), parse: parse, access_error: ->(_) { Workspace::Error.new("no access") })
      begin
        expect { mapped.peek { |_| } }.to raise_error(Workspace::Error, "no access")
      ensure
        File.chmod(0o700, locked)
      end
    end

    it "raises the read error for a file that can't be read" do
      skip "root ignores file modes" if Process.uid.zero?
      File.write(path, "[]")
      File.chmod(0o000, path)
      mapped = described_class.new(path, parse: parse, read_error: ->(_) { Workspace::Error.new("no read") })
      expect { mapped.peek { |_| } }.to raise_error(Workspace::Error, "no read")
    end
  end
end
