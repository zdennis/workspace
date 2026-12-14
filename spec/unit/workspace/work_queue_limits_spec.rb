require "spec_helper"

RSpec.describe Workspace::WorkQueueLimits do
  let(:runs) { {} }
  let(:run_store) do
    store = double("run_store")
    allow(store).to receive(:run) { |id| runs.fetch(id) { raise Workspace::Error.new("No run", code: "unknown_run") } }
    store
  end
  let(:limits_object) { described_class.new(run_store: run_store) }
  let(:reason) { Workspace::WorkQueueStore::LIMIT_REASON }

  # Just enough of WorkQueueStore::Transaction for the calls WorkQueueLimits makes.
  let(:queue_class) do
    Class.new do
      attr_reader :limits, :paused, :settled

      def initialize(limits, paused = nil)
        @limits = limits
        @paused = paused
        @settled = 0
      end

      def pause(reason, detail: nil)
        return false if @paused
        @paused = {"reason" => reason, "detail" => detail}
        true
      end

      def settle_run(run_id, tokens:, uncounted:)
        entry = @limits["runs"].find { |r| r["run_id"] == run_id }
        return false if entry["tokens"] == tokens && entry["uncounted"] == uncounted
        entry["tokens"] = tokens
        entry["uncounted"] = uncounted
        @settled += 1
        true
      end
    end
  end

  def stored(max_runs: nil, max_tokens: nil, ids: [], extra: {})
    {"max_runs" => max_runs, "max_tokens" => max_tokens, "set_at" => "2026-12-14T00:00:00.000Z",
     "runs" => ids.map { |id| {"run_id" => id}.merge(extra.fetch(id, {})) }}
  end

  def run_hash(tokens, state: "completed", running: false, steps: nil)
    attempt = {"n" => 1, "outcome" => running ? nil : "passed", "usage" => {"input_tokens" => tokens}}
    Workspace::WorkflowRun.from_h("definition" => {}, "state" => state, "current" => "a",
      "steps" => steps || {"a" => {"state" => running ? "running" : "passed", "attempts" => [attempt]}})
  end

  describe "#reading" do
    it "is nil without limits" do
      expect(limits_object.reading(nil)).to be_nil
    end

    it "reads runs only" do
      runs["wr_1"] = run_hash(100)
      reading = limits_object.reading(stored(max_runs: 2, ids: %w[wr_1]))

      expect(reading).to eq("set_at" => "2026-12-14T00:00:00.000Z", "runs" => {"used" => 1, "allowed" => 2},
        "tokens" => {"used" => 100, "allowed" => nil, "uncounted" => 0}, "reached" => false)
    end

    it "reads tokens only, reached at exactly the limit and not one below" do
      runs["wr_1"] = run_hash(900)

      expect(limits_object.reading(stored(max_tokens: 900, ids: %w[wr_1]))).to include("reached" => true)
      expect(limits_object.reading(stored(max_tokens: 901, ids: %w[wr_1]))).to include("reached" => false)
    end

    it "reads both limits and reaches either" do
      runs["wr_1"] = run_hash(10)

      expect(limits_object.reading(stored(max_runs: 1, max_tokens: 1000, ids: %w[wr_1]))).to include("reached" => true)
      expect(limits_object.reading(stored(max_runs: 2, max_tokens: 5, ids: %w[wr_1]))).to include("reached" => true)
      expect(limits_object.reading(stored(max_runs: 2, max_tokens: 1000, ids: %w[wr_1]))).to include("reached" => false)
    end

    it "shows attempts with no recorded tokens as uncounted" do
      runs["wr_1"] = run_hash(0, steps: {"a" => {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed"}]}})

      expect(limits_object.reading(stored(max_runs: 5, ids: %w[wr_1])).fetch("tokens")).to include("used" => 0, "uncounted" => 1)
    end

    it "counts the last attempt of a cancelled run whose step is still marked running" do
      steps = {"a" => {"state" => "running", "attempts" => [{"n" => 1, "usage" => {"input_tokens" => 70}}]}}
      runs["wr_1"] = run_hash(0, state: "cancelled", steps: steps)

      expect(limits_object.reading(stored(max_runs: 5, ids: %w[wr_1])).dig("tokens", "used")).to eq(70)
    end

    it "leaves out the running attempt of a run that is going" do
      runs["wr_1"] = run_hash(70, state: "running", running: true)

      expect(limits_object.reading(stored(max_runs: 5, ids: %w[wr_1])).dig("tokens", "used")).to eq(0)
    end

    it "uses the stored figures of a pruned run, and counts one uncounted when it has none" do
      data = stored(max_runs: 5, ids: %w[wr_gone wr_bare], extra: {"wr_gone" => {"tokens" => 400, "uncounted" => 2}})

      expect(limits_object.reading(data).fetch("tokens")).to include("used" => 400, "uncounted" => 3)
    end

    it "does not raise on a damaged run" do
      broken = double("run", state: "completed", to_h: {"steps" => "x"})
      runs["wr_1"] = broken
      runs["wr_2"] = nil

      expect(limits_object.reading(stored(max_runs: 5, ids: %w[wr_1 wr_2])).dig("tokens", "uncounted")).to eq(2)
    end
  end

  describe "#settle" do
    it "stores the figures of an ended run once, and leaves a going run alone" do
      runs["wr_1"] = run_hash(300)
      runs["wr_2"] = run_hash(50, state: "running", running: false)
      queue = queue_class.new(stored(max_runs: 5, ids: %w[wr_1 wr_2]))

      expect(limits_object.settle(queue)).to be(true)
      expect(limits_object.settle(queue)).to be(false)
      expect(queue.settled).to eq(1)
      expect(queue.limits["runs"][0]).to include("tokens" => 300, "uncounted" => 0)
      expect(queue.limits["runs"][1]).not_to have_key("tokens")
    end

    it "stores the last attempt of a cancelled run whose step is still marked running" do
      steps = {"a" => {"state" => "running", "attempts" => [{"n" => 1, "usage" => {"input_tokens" => 70}}]}}
      runs["wr_1"] = run_hash(0, state: "cancelled", steps: steps)
      queue = queue_class.new(stored(max_runs: 5, ids: %w[wr_1]))
      limits_object.settle(queue)

      expect(queue.limits["runs"][0]).to include("tokens" => 70, "uncounted" => 0)
    end

    it "replaces the stored figures of an ended run whose file now says more" do
      runs["wr_1"] = run_hash(300)
      queue = queue_class.new(stored(max_runs: 5, ids: %w[wr_1], extra: {"wr_1" => {"tokens" => 100, "uncounted" => 1}}))

      expect(limits_object.settle(queue)).to be(true)
      expect(queue.limits["runs"][0]).to include("tokens" => 300, "uncounted" => 0)
    end

    it "does nothing without limits or a readable run" do
      expect(limits_object.settle(queue_class.new(nil))).to be(false)
      expect(limits_object.settle(queue_class.new(stored(max_runs: 1, ids: %w[wr_missing])))).to be(false)
    end
  end

  describe "#refuse" do
    let(:flags) { ["--name", "x"] }

    it "answers nil with no limits or with room" do
      runs["wr_1"] = run_hash(1)

      expect(limits_object.refuse(queue_class.new(nil), flags)).to be_nil
      expect(limits_object.refuse(queue_class.new(stored(max_runs: 2, ids: %w[wr_1])), flags)).to be_nil
    end

    it "pauses once at the limit with the reading as detail, and answers the same later" do
      runs["wr_1"] = run_hash(1)
      queue = queue_class.new(stored(max_runs: 1, ids: %w[wr_1]))

      first = limits_object.refuse(queue, flags)
      second = limits_object.refuse(queue, flags)

      expect(first).to eq(second)
      expect(first).to include("reason" => reason)
      expect(first["limits"]).to include("reached" => true)
      expect(queue.paused).to include("reason" => reason, "detail" => first["limits"])
      expect(first["next_actions"].map { |a| a["action"] }).to eq(["work-queue enable"])
      expect(first["next_actions"][0]["needs"].map { |n| n["flag"] }).to eq(["--max-runs"])
    end

    it "leaves a pause for another reason alone" do
      queue = queue_class.new(stored(max_runs: 1, ids: %w[wr_1]), {"reason" => "failed"})

      expect(limits_object.refuse(queue, flags)).to be_nil
    end

    it "falls back to the stored detail when an older binary dropped the limits" do
      detail = {"runs" => {"used" => 2, "allowed" => 2}, "tokens" => {"used" => 5, "allowed" => 9, "uncounted" => 0}, "reached" => true}
      row = limits_object.refuse(queue_class.new(nil, {"reason" => reason, "detail" => detail}), flags)

      expect(row["limits"]).to eq(detail)
      expect(row["next_actions"][0]["needs"].map { |n| [n["name"], n["suggested"]] }).to eq([["max_runs", 2], ["max_tokens", 9]])
    end

    it "asks for max_runs alone when neither limits nor detail are left" do
      row = limits_object.refuse(queue_class.new(nil, {"reason" => reason}), flags)

      expect(row).not_to have_key("limits")
      expect(row["next_actions"][0]["needs"]).to eq([{"name" => "max_runs", "flag" => "--max-runs", "min" => 1}])
    end
  end

  describe ".enable_action" do
    it "has one needs entry per limit set, suggesting the old figure, and the queue's flags" do
      action = described_class.enable_action(stored(max_runs: 3, max_tokens: 500), ["--project", "p"], why: reason)

      expect(action).to eq("action" => "work-queue enable", "args" => ["--project", "p"], "why" => reason,
        "needs" => [{"name" => "max_runs", "flag" => "--max-runs", "min" => 1, "suggested" => 3},
          {"name" => "max_tokens", "flag" => "--max-tokens", "min" => 1, "suggested" => 500}])
    end

    it "is never without needs and has no nil values in them" do
      action = described_class.enable_action(nil, ["--name", "x"], why: reason)

      expect(action["needs"]).to eq([{"name" => "max_runs", "flag" => "--max-runs", "min" => 1}])
      expect(described_class.enable_action(stored(max_tokens: 5), [], why: reason)["needs"].map { |n| n["name"] }).to eq(["max_tokens"])
    end
  end

  describe ".next_enable" do
    def next_enable(enabled:, limits: nil, paused: nil)
      described_class.next_enable(["--name", "x"], enabled: enabled, limits: limits, paused: paused)
    end

    it "is nothing for a queue that is on and not paused at its limit" do
      expect(next_enable(enabled: true, limits: stored(max_runs: 3))).to be_nil
      expect(next_enable(enabled: true, limits: stored(max_runs: 3), paused: {"reason" => "failed"})).to be_nil
    end

    it "is the plain action only for an off queue with no limits and no pause at one" do
      plain = {"action" => "work-queue enable", "args" => ["--name", "x"], "needs" => []}

      expect(next_enable(enabled: false)).to eq(plain)
      expect(next_enable(enabled: nil, paused: {"reason" => "failed"})).to eq(plain)
    end

    it "asks for each limit, with the reason of the state the queue is in" do
      limits = stored(max_runs: 3)

      expect(next_enable(enabled: true, limits: limits, paused: {"reason" => reason})).to eq(described_class.enable_action(limits, ["--name", "x"], why: reason))
      expect(next_enable(enabled: false, limits: limits)).to eq(described_class.enable_action(limits, ["--name", "x"], why: "queue_off_with_limits"))
    end

    it "falls back to the pause's figures, then to max_runs alone, when the file holds no limits" do
      detail = {"runs" => {"used" => 1, "allowed" => nil}, "tokens" => {"used" => 9, "allowed" => 5, "uncounted" => 0}}

      [true, false].each do |enabled|
        expect(next_enable(enabled: enabled, paused: {"reason" => reason, "detail" => detail})["needs"])
          .to eq([{"name" => "max_tokens", "flag" => "--max-tokens", "min" => 1, "suggested" => 5}])
        expect(next_enable(enabled: enabled, paused: {"reason" => reason})["needs"]).to eq([{"name" => "max_runs", "flag" => "--max-runs", "min" => 1}])
      end
    end
  end

  describe ".enable_hint" do
    it "puts the sentence of a block in the command's place" do
      on = described_class.enable_action(stored(max_runs: 3), ["--name", "x"], why: reason)
      off = described_class.enable_action(stored(max_runs: 3), ["--name", "x"], why: described_class::OFF_WITH_LIMITS)

      expect(described_class.enable_hint(on) { |c| "Run `#{c}`" }).to eq("Run `workspace work-queue enable --max-runs N --name x`.")
      expect(described_class.enable_hint(off) { |c| "Run `#{c}`" }).to eq("Run `workspace work-queue enable --max-runs N --name x`. Without the limit flags its limits are removed.")
    end

    it "names each flag, and says the limits are removed for an off queue" do
      action = described_class.enable_action(stored(max_runs: 3, max_tokens: 500), ["--name", "x"], why: reason)
      off = described_class.enable_action(stored(max_runs: 3), ["--name", "x"], why: described_class::OFF_WITH_LIMITS)

      expect(described_class.enable_hint(action)).to eq("workspace work-queue enable --max-runs N --max-tokens N --name x")
      expect(described_class.enable_hint(off)).to eq("workspace work-queue enable --max-runs N --name x. Without the limit flags its limits are removed.")
    end
  end

  describe ".text" do
    it "writes the figures, with at least and the uncounted note when some attempts have no tokens" do
      reading = {"runs" => {"used" => 2, "allowed" => 2}, "tokens" => {"used" => 900_000, "allowed" => nil, "uncounted" => 1}}

      expect(described_class.text(reading)).to eq("2 of 2 runs, at least 900000 tokens (1 attempt with no recorded tokens)")
    end

    it "shows both limits when set and no note when all is counted" do
      reading = {"runs" => {"used" => 1, "allowed" => nil}, "tokens" => {"used" => 5, "allowed" => 10, "uncounted" => 0}}

      expect(described_class.text(reading)).to eq("1 run, 5 of 10 tokens")
    end
  end
end
