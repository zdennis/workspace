require "spec_helper"

RSpec.describe Workspace::WorkflowGraphNow do
  def run_hash(state: "running", current: "build", step_state: "running", definition: {}, extra: {}, steps: {})
    {
      "state" => state, "current" => current,
      "definition" => {"max_attempts" => 5, "steps" => [{"id" => "build"}]}.merge(definition),
      "steps" => {"build" => {"state" => step_state, "attempts" => [{"n" => 2, "started_at" => "2026-01-01T00:00:02Z"}]}.merge(steps)}
    }.merge(extra)
  end

  def run(**opts) = Workspace::WorkflowRun.from_h(run_hash(**opts))

  def row(reason: nil, state: "running", pane: "%1", **current)
    {"pane" => pane, "current" => {"step" => "build", "attempt" => 2, "state" => state, "reason" => reason}.merge(current.transform_keys(&:to_s))}
  end

  def now(row:, run: self.run) = described_class.build(row: row, run: run)

  describe "a failed check that stopped on a repeat" do
    it "names the repeat in the reason text" do
      reason = {"code" => "failed_check", "details" => {"repeated" => true, "repeated_attempts" => [{"attempt" => 1, "log" => "/a/1.log"}, {"attempt" => 2, "log" => "/a/2.log"}]}}
      expect(now(row: row(reason: reason, state: "waiting"))["reason"]["text"]).to eq("The step stopped on the same failure twice.")
    end
  end

  describe "a stop by a before: check" do
    it "says the step was not started and names the check, never the step's own check, and waits on a person" do
      reason = {"code" => "failed_check", "since" => "2026-01-01T00:00:09Z",
                "details" => {"step" => "build", "code" => "before_failed", "cause" => "before", "entry" => 1, "program" => "bin/ready", "exit_code" => 4}}
      built = now(row: row(reason: reason, state: "waiting"), run: run(state: "waiting", step_state: "failed"))

      expect(built["reason"]).to eq("code" => "failed_check", "text" => "The step was not started: its before check 1 (bin/ready) failed.")
      expect(built).to include("waiting_on" => "person", "since" => "2026-01-01T00:00:09Z")
    end

    it "leaves out a program the details do not hold" do
      reason = {"code" => "failed_check", "details" => {"cause" => "before", "entry" => 2}}

      expect(now(row: row(reason: reason, state: "waiting"))["reason"]["text"]).to eq("The step was not started: its before check 2 failed.")
    end
  end

  describe "reason and waiting_on" do
    [
      [{reason: {"code" => "waiting_lock", "details" => {"resource" => "devenv", "position" => 2, "total" => 3}}, state: "waiting"}, "waiting_lock", "lock", /devenv.*2 of 3/],
      [{reason: nil, state: "checking"}, "checking", "ci", /check/],
      [{reason: nil}, "working", "agent", /working/],
      [{reason: nil, state: "queued"}, "queued", "agent", /queued/],
      [{reason: nil, state: "delivering"}, "queued", "agent", /queued/],
      [{reason: {"code" => "retry_backoff"}}, "retry_backoff", "agent", /backoff/],
      [{reason: {"code" => "turn_ended_background"}}, "turn_ended_background", "agent", /background/],
      [{reason: {"code" => "waiting_you", "details" => {"kind" => "delivery"}}}, "waiting_you", "agent", /on its way/],
      [{reason: {"code" => "waiting_you", "details" => {"kind" => "delivery", "turn_stuck" => true}}}, "waiting_you", "person", /looks hung, so the step's line may not have arrived\.\z/],
      [{reason: {"code" => "waiting_you", "details" => {"kind" => "dispatch", "turn_stuck" => true}}}, "waiting_you", "person", /looks hung, so the step's line was not typed\.\z/],
      [{reason: {"code" => "waiting_you", "details" => {"kind" => "gate", "step" => "plan"}}, state: "waiting"}, "waiting_you", "person", /gate plan/],
      [{reason: {"code" => "waiting_you", "details" => {"kind" => "gate"}}, state: "waiting"}, "waiting_you", "person", /waits for a person/],
      [{reason: {"code" => "turn_ended_incomplete"}}, "turn_ended_incomplete", "person", /without finishing/],
      [{reason: {"code" => "waiting_agent_input"}}, "waiting_agent_input", "person", /asked a question/],
      [{reason: {"code" => "run_timed_out"}}, "run_timed_out", "person", /time limit/],
      [{reason: {"code" => "waiting_you", "details" => {"kind" => "permission"}}}, "waiting_you", "person", /permission/],
      [{reason: {"code" => "waiting_you", "details" => {"kind" => "reviewer"}}}, "waiting_you", "person", /reviewer/],
      [{reason: {"code" => "failed_check"}}, "failed_check", "person", /check failed/],
      [{reason: {"code" => "paused", "text" => "back at 3"}}, "paused", "person", /back at 3/],
      [{reason: {"code" => "budget_spent"}}, "budget_spent", "person", /budget/],
      [{reason: nil, stuck: {"code" => "stalled"}}, "stalled", "person", /stalled/],
      [{reason: nil, stuck: {"code" => "idle"}}, "idle", "person", /turn is over/],
      [{reason: nil, turn_failed: {"since" => "x"}}, "turn_failed", "person", /error/],
      [{reason: {"code" => "pane_gone"}}, "pane_gone", "person", /pane is gone/],
      [{reason: {"code" => "mystery"}}, "mystery", "person", /mystery/]
    ].each do |args, code, waiting_on, text|
      it "reads #{code}#{args.dig(:reason, "details", "kind")&.then { " #{_1}" }}#{" in a hung pane" if args.dig(:reason, "details", "turn_stuck")} (#{args[:state] || "running"}) as waiting on #{waiting_on}" do
        result = now(row: row(**args))
        expect(result["reason"]["code"]).to eq(code)
        expect(result["reason"]["text"]).to match(text)
        expect(result["waiting_on"]).to eq(waiting_on)
      end
    end

    it "clips a long detail" do
      long = "r" * 300
      result = now(row: row(reason: {"code" => "waiting_lock", "details" => {"resource" => long}}))
      expect(result["reason"]["text"].length).to be < 150
    end
  end

  describe "since" do
    it "comes from the reason" do
      expect(now(row: row(reason: {"code" => "paused", "since" => "2026-02-02T00:00:00Z"}))["since"]).to eq("2026-02-02T00:00:00Z")
    end

    it "falls back to the last attempt's start" do
      expect(now(row: row)["since"]).to eq("2026-01-01T00:00:02Z")
    end

    it "is nil with neither" do
      expect(now(row: row, run: run(steps: {"attempts" => []}))["since"]).to be_nil
    end
  end

  describe "max_attempts" do
    it "comes from the step allowance first" do
      r = run(definition: {"steps" => [{"id" => "build", "max_attempts" => 3}]}, steps: {"extra_attempts" => 1})
      expect(now(row: row, run: r)["max_attempts"]).to eq(4)
    end

    it "comes from the run allowance without a step cap" do
      expect(now(row: row, run: run(extra: {"extra_attempts" => 2}))["max_attempts"]).to eq(7)
    end

    it "is nil when the definition has no cap" do
      expect(now(row: row, run: run(definition: {"max_attempts" => nil}))["max_attempts"]).to be_nil
    end
  end

  describe "uses_free" do
    let(:uses) { {"steps" => [{"id" => "build", "uses" => ["devenv"]}]} }

    it "is nil when the step has no uses" do
      expect(now(row: row)["uses_free"]).to be_nil
    end

    it "is true when the step has uses and no lock wait" do
      expect(now(row: row, run: run(definition: uses))["uses_free"]).to be true
    end

    it "is false on waiting_lock" do
      expect(now(row: row(reason: {"code" => "waiting_lock"}, state: "waiting"), run: run(definition: uses))["uses_free"]).to be false
    end
  end

  describe "attempt, turn and pane" do
    it "carries the attempt and a nil turn" do
      result = now(row: row)
      expect(result).to include("attempt" => 2, "turn" => nil, "pane" => "%1")
    end

    it "prefers the review pane while reviewing" do
      expect(now(row: row(state: "reviewing", review: {"pane" => "%9"}))["pane"]).to eq("%9")
    end
  end

  describe "no now" do
    %w[completed failed cancelled].each do |state|
      it "is nil for a #{state} run" do
        expect(now(row: row, run: run(state: state))).to be_nil
      end
    end

    it "is nil for a run with no current" do
      expect(now(row: row, run: run(current: nil))).to be_nil
    end
  end

  describe ".waiting?" do
    {["waiting_lock", nil] => true, ["checking", nil] => true, ["queued", nil] => true, ["retry_backoff", nil] => true,
     ["working", nil] => false, ["waiting_you", {"details" => {"kind" => "gate"}}] => false,
     ["waiting_you", {"details" => {"kind" => "delivery"}}] => true}.each do |(code, reason), expected|
      it "is #{expected} for #{code} #{reason&.dig("details", "kind")}" do
        expect(described_class.waiting?(code, reason)).to eq(expected)
      end
    end
  end

  it "returns a frozen hash" do
    result = now(row: row(reason: {"code" => "waiting_lock"}))
    expect(result).to be_frozen
    expect(result["reason"]).to be_frozen
  end
end
