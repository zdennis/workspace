require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::DigestStore do
  let(:tmpdir) { Dir.mktmpdir("ws-digest-store") }
  let(:path) { File.join(tmpdir, ".digest", "situations.json") }
  let(:now) { Time.utc(2026, 12, 5, 12, 0, 0) }
  subject(:store) { described_class.new(path: path) }

  after { FileUtils.remove_entry(tmpdir) if File.directory?(tmpdir) }

  def situation(state: "open", last_seen: now)
    {"key" => "k", "class" => "need", "state" => state, "last_seen" => last_seen.utc.iso8601, "refs" => {}}
  end

  describe "#read" do
    it "reads as empty when there is no file, without creating one" do
      state = store.read
      expect(state).to include("revision" => 0, "events_cursor" => nil, "situations" => {})
      expect(File.exist?(path)).to be(false)
    end

    it "reads as empty when the file is corrupt" do
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "{not json")
      expect(store.read["situations"]).to eq({})
    end

    it "drops situations that are not hashes or have no refs hash" do
      FileUtils.mkdir_p(File.dirname(path))
      good = {"key" => "a", "class" => "need", "state" => "open", "refs" => {}}
      File.write(path, JSON.generate("revision" => 3, "situations" => {"a" => good, "b" => 5, "c" => {"state" => "open"}, "d" => {"refs" => []}}))
      state = store.read
      expect(state["situations"]).to eq("a" => good)
      expect(state["revision"]).to eq(3)
    end

    it "drops a situation with no string key, state or class, so a fold never meets one" do
      FileUtils.mkdir_p(File.dirname(path))
      good = {"key" => "a", "class" => "need", "state" => "open", "refs" => {}}
      File.write(path, JSON.generate("situations" => {"a" => good, "b" => good.merge("key" => 7), "c" => good.except("key"),
                                                      "d" => good.except("state"), "e" => good.except("class")}))
      expect(store.read["situations"].keys).to eq(["a"])
    end

    it "reads as empty when the file is not a state document" do
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "[1, 2]")
      expect(store.read["revision"]).to eq(0)
    end
  end

  describe "#transaction" do
    it "round trips situations, cursor and revision" do
      store.transaction(now: now) do |state|
        state["situations"]["perm:%1:1"] = situation
        state["events_cursor"] = "1.abc"
      end

      state = described_class.new(path: path).read
      expect(state).to include("version" => 1, "revision" => 1, "events_cursor" => "1.abc",
        "saved_at" => now.iso8601)
      expect(state["situations"].keys).to eq(["perm:%1:1"])
    end

    it "keeps last_reconciled_at, and reads an older file without it as nil" do
      expect(store.read["last_reconciled_at"]).to be_nil
      store.transaction(now: now) { |state| state["last_reconciled_at"] = "2026-12-05T11:00:00.000Z" }
      expect(described_class.new(path: path).read["last_reconciled_at"]).to eq("2026-12-05T11:00:00.000Z")
      File.write(path, JSON.generate("revision" => 1, "situations" => {}))
      expect(store.read["last_reconciled_at"]).to be_nil
    end

    it "returns the block's result" do
      expect(store.transaction(now: now) { :done }).to eq(:done)
    end

    it "bumps the revision only when the situations change" do
      store.transaction(now: now) { |s| s["situations"]["a"] = situation }
      store.transaction(now: now) { |s| s["situations"]["a"]["count"] = 2 }
      expect(store.read["revision"]).to eq(2)

      store.transaction(now: now + 60) { |_s| nil }
      expect(store.read["revision"]).to eq(2)
      expect(store.read["saved_at"]).to eq(now.iso8601)
    end

    it "keeps the revision when only the cursor changes, and saves the cursor" do
      store.transaction(now: now) { |s| s["situations"]["a"] = situation }
      store.transaction(now: now + 60) { |s| s["events_cursor"] = "1.next" }
      expect(store.read).to include("revision" => 1, "events_cursor" => "1.next")
    end

    it "does not write a file for a transaction that changed nothing" do
      store.transaction(now: now) { |_s| nil }
      expect(File.exist?(path)).to be(false)
    end

    it "starts from an empty state when the file is corrupt" do
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "garbage")
      store.transaction(now: now) { |s| s["situations"]["a"] = situation }
      expect(store.read["situations"].keys).to eq(["a"])
    end

    it "prunes handled situations older than 24 hours and keeps the rest" do
      store.transaction(now: now) do |s|
        s["situations"]["old"] = situation(state: "handled", last_seen: now - (25 * 3600))
        s["situations"]["recent"] = situation(state: "handled", last_seen: now - (23 * 3600))
        s["situations"]["open"] = situation(state: "open", last_seen: now - (30 * 3600))
      end

      store.transaction(now: now) { |_s| nil }
      expect(store.read["situations"].keys).to contain_exactly("recent", "open")
      expect(store.read["revision"]).to eq(2)

      store.transaction(now: now + (2 * 3600)) { |_s| nil }
      expect(store.read["situations"].keys).to contain_exactly("open")
      expect(store.read["revision"]).to eq(3)
    end
  end

  describe "#try_transaction" do
    it "runs the block and returns its result when the lock is free" do
      expect(store.try_transaction(now: now) { |s|
        s["situations"]["a"] = situation
        :ran
      }).to eq(:ran)
      expect(store.read["situations"].keys).to eq(["a"])
    end

    it "returns nil without running the block while another holder has the lock" do
      FileUtils.mkdir_p(File.dirname(path))
      ran = false
      File.open("#{path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        expect(store.try_transaction(now: now) { ran = true }).to be_nil
      end
      expect(ran).to be(false)
    end
  end

  describe "#damaged?" do
    let(:dir) { Dir.mktmpdir("digest-damaged") }
    let(:path) { File.join(dir, "situations.json") }

    after { FileUtils.remove_entry(dir) }

    it "is false for a missing, blank or valid file" do
      store = described_class.new(path: path)
      expect(store.damaged?).to be(false)
      File.write(path, "  \n")
      expect(store.damaged?).to be(false)
      File.write(path, '{"revision":1,"situations":{}}')
      expect(store.damaged?).to be(false)
    end

    it "is true for text that is not a situations document" do
      store = described_class.new(path: path)
      File.write(path, "{oops")
      expect(store.damaged?).to be(true)
      File.write(path, "[1]")
      expect(store.damaged?).to be(true)
    end
  end
end
