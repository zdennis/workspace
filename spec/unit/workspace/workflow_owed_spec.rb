require "spec_helper"

RSpec.describe Workspace::WorkflowOwed do
  let(:now) { Time.utc(2026, 10, 4, 12, 0, 0) }
  let(:window) { Workspace::WorkflowTransitions::DELIVERY_WINDOW }
  let(:max_age) { described_class::OWED_MAX_AGE }

  def entry(kind: "alert", key: "k", ago: 0, claimed_ago: nil)
    {"kind" => kind, "key" => key, "since" => (now - ago).iso8601, "claimed_at" => claimed_ago && (now - claimed_ago).iso8601}
  end

  it "keeps a day as the longest an entry stays owed" do
    expect(max_age).to eq(86_400)
  end

  describe ".entries" do
    it "is empty for a run with no owed key, an older file" do
      expect(described_class.entries({"id" => "wr_1"})).to eq([])
      expect(described_class.due(described_class.entries({"id" => "wr_1"}), now)).to eq([])
    end

    it "reads the entries of a Hash or a WorkflowRun" do
      hash = {"owed" => [entry]}
      expect(described_class.entries(hash)).to eq([entry])
      expect(described_class.entries(Workspace::WorkflowRun.from_h(hash))).to eq([entry])
    end

    it "ignores an owed value that is not a list of Hashes" do
      expect(described_class.entries({"owed" => "x"})).to eq([])
      expect(described_class.entries({"owed" => [1, entry]})).to eq([entry])
    end
  end

  describe ".add" do
    it "adds an entry without changing the run it was given" do
      run = {"id" => "wr_1"}.freeze
      added = described_class.add(run, entry)

      expect(added).to eq({"id" => "wr_1", "owed" => [entry]})
      expect(run).to eq({"id" => "wr_1"})
    end

    it "replaces the entry of the same kind and key, and keeps one of another kind" do
      run = {"owed" => [entry(key: "a", ago: 5), entry(kind: "inbox", key: "a")]}
      added = described_class.add(run, entry(key: "a", ago: 1))

      expect(added["owed"].map { |each| [each["kind"], each["key"], each["since"]] }).to eq([
        ["inbox", "a", now.iso8601], ["alert", "a", (now - 1).iso8601]
      ])
    end
  end

  describe ".remove" do
    it "drops entries by key, and the owed key when none is left" do
      run = {"id" => "wr_1", "owed" => [entry(key: "a"), entry(key: "b")]}

      expect(described_class.remove(run, ["a"])["owed"].map { |each| each["key"] }).to eq(["b"])
      expect(described_class.remove(run, %w[a b])).to eq({"id" => "wr_1"})
    end

    it "drops an entry named by kind, key and since only when all match, so a newer entry stays" do
      old = entry(key: "a", ago: 10)
      newer = entry(key: "a", ago: 1)
      removed = described_class.remove({"owed" => [newer]}, [old])

      expect(removed["owed"]).to eq([newer])
      expect(described_class.remove({"owed" => [old]}, [old])).to eq({})
    end

    it "leaves a run with no owed key as it is" do
      expect(described_class.remove({"id" => "wr_1"}, ["a"])).to eq({"id" => "wr_1"})
    end
  end

  describe ".due" do
    it "takes an entry only once it is older than the delivery window" do
      expect(described_class.due([entry(ago: window)], now)).to eq([])
      expect(described_class.due([entry(ago: window + 1)], now).size).to eq(1)
    end

    it "skips an entry claimed within the window and takes one whose claim lapsed" do
      held = entry(key: "held", ago: window * 3, claimed_ago: window)
      lapsed = entry(key: "lapsed", ago: window * 3, claimed_ago: window + 1)

      expect(described_class.due([held, lapsed], now)).to eq([lapsed])
    end

    it "counts an unreadable time as old" do
      expect(described_class.due([{"kind" => "alert", "key" => "k", "since" => "soon"}], now).size).to eq(1)
    end
  end

  describe ".expired" do
    it "takes an entry only once it is older than the maximum age" do
      expect(described_class.expired([entry(ago: max_age)], now)).to eq([])
      expect(described_class.expired([entry(ago: max_age + 1)], now).size).to eq(1)
    end
  end

  describe ".fresh?" do
    it "is true while an entry is younger than the maximum age" do
      expect(described_class.fresh?({"owed" => [entry(ago: max_age - 1)]}, now)).to be(true)
      expect(described_class.fresh?({"owed" => [entry(ago: max_age + 1)]}, now)).to be(false)
      expect(described_class.fresh?({}, now)).to be(false)
    end
  end

  describe ".settling" do
    def sorted(entries, ended:) = described_class.settling(entries, ended: ended, now: now).map { |found, outcome| [found["key"], outcome] }

    it "sends a due alert, clears an expired entry of any kind, and leaves an alert inside the window or freshly claimed" do
      entries = [entry(key: "due", ago: window + 1), entry(key: "young", ago: window - 1), entry(key: "held", ago: window + 1, claimed_ago: 10),
        entry(key: "old", ago: max_age + 1), entry(kind: "line", key: "stale", ago: max_age + 1)]

      expect(sorted(entries, ended: false)).to eq([%w[old expired], %w[stale expired], %w[due sent]])
    end

    it "leaves a going run's line to its own wake and drops an ended run's, due or not" do
      lines = [entry(kind: "line", key: "a.1", ago: window + 1), entry(kind: "line", key: "b.1")]

      expect(sorted(lines, ended: false)).to eq([])
      expect(sorted(lines, ended: true)).to eq([%w[a.1 dropped], %w[b.1 dropped]])
    end

    it "sends a going run's due inbox item and drops an ended run's, due or not, never sending it" do
      items = [entry(kind: "inbox", key: "review:wr_1:plan", ago: window + 1), entry(kind: "inbox", key: "review:wr_1:build")]

      expect(sorted(items, ended: false)).to eq([%w[review:wr_1:plan sent]])
      expect(sorted(items, ended: true)).to eq([%w[review:wr_1:plan dropped], %w[review:wr_1:build dropped]])
    end

    it "settles nothing for an older file with no entries" do
      expect(described_class.settling(described_class.entries({"id" => "wr_1"}), ended: true, now: now)).to eq([])
    end
  end
end
