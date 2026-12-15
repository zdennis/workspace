require "spec_helper"

# The sweep's rows for a step line owed past the delivery window whose typing never began: settled through the
# engine before the idle path could take the untyped line for a turn that ended.
RSpec.describe Workspace::WorkflowSweep, "an owed step line" do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:long_ago) { (now - Workspace::WorkflowTransitions::DELIVERY_WINDOW - 900).utc.iso8601(3) }
  let(:line) { {"step" => "build", "attempt" => 1, "workspace" => "app", "pane" => "%3", "text" => "Do build.", "fresh" => false} }
  let(:attempt) { {"n" => 1, "started_at" => long_ago, "delivery" => "delivering"} }
  let(:owed) { [{"kind" => "line", "key" => "build.1", "since" => long_ago, "claimed_at" => nil, "claim" => 1, "line" => line}] }
  let(:run) do
    Workspace::WorkflowRun.from_h("id" => "wr_1", "workspace" => "app", "state" => "running", "current" => "build", "pane" => "%3", "reason" => nil,
      "definition" => {"steps" => [{"id" => "build"}], "stall" => 60},
      "steps" => {"build" => {"state" => "running", "attempts" => [attempt]}}, "owed" => owed)
  end
  let(:row) { {"pane_id" => "%3", "kind" => "claude", "state" => "idle", "idle_seconds" => 900} }
  let(:panes) { RecordingWorkflowPanes.new(bound: {"wr_1" => "%3"}, rows: {"%3" => row}) }
  let(:store) { instance_double(Workspace::WorkflowRunStore, going: [run], unreadable: [], run: run) }
  let(:engine) { instance_double(Workspace::WorkflowEngine) }
  let(:sweep) do
    described_class.new(store: store, engine: engine, panes: panes, interrupter: ->(*) {}, default_stall: -> { 60 },
      reviews: instance_double(Workspace::WorkflowReviewSweep, orphan_rows: []), clock: -> { now })
  end

  def settle_answers(outcome, ready: true)
    allow(engine).to receive(:settle_line).with("wr_1", actor: "sweep", step: "build", attempt: 1, ready: ready).and_return(outcome)
  end

  it "reports a line typed again as settled, owed_line" do
    settle_answers(:retyped)

    expect(sweep.call(run: "wr_1").first).to include("outcome" => "settled", "reason" => "owed_line", "cause" => "owed_line", "step" => "build", "attempt" => 1)
  end

  it "reports a lost refusal's settle finished as settled, owed_refusal" do
    settle_answers(:refusal_settled)

    expect(sweep.call(run: "wr_1").first).to include("outcome" => "settled", "reason" => "owed_refusal", "cause" => "owed_line")
  end

  it "reports a line typed again and refused as settled, owed_line, waiting for its retry" do
    settle_answers(:not_delivered)

    found = sweep.call(run: "wr_1").first
    expect(found).to include("outcome" => "settled", "reason" => "owed_line")
    expect(found["message"]).to include("refused")
  end

  it "passes the pane's settled reading on, and leaves a busy pane to the running step's own handling, typing nothing" do
    row["state"] = "working"
    settle_answers(:not_ready, ready: false)

    expect(sweep.call(run: "wr_1").first).to include("outcome" => "nothing", "reason" => "healthy")
    expect(engine).to have_received(:settle_line).with("wr_1", actor: "sweep", step: "build", attempt: 1, ready: false)
  end

  it "takes a hung pane as not ready, so nothing is typed into it" do
    stuck = instance_double(Workspace::WorkflowStuckSweep, row: {"outcome" => "nothing", "reason" => "turn_stuck"})
    allow(stuck).to receive(:hung?).and_return(true)
    allow(stuck).to receive(:interrupt).and_return({"outcome" => "interrupted"})
    settle_answers(:not_ready, ready: false)
    hung_sweep = described_class.new(store: store, engine: engine, panes: panes, interrupter: ->(*) {}, default_stall: -> { 60 }, stuck: stuck,
      reviews: instance_double(Workspace::WorkflowReviewSweep, orphan_rows: []), clock: -> { now })

    expect(hung_sweep.call(run: "wr_1").first).to include("outcome" => "interrupted")

    expect(engine).to have_received(:settle_line).with("wr_1", actor: "sweep", step: "build", attempt: 1, ready: false)
  end

  it "reports a run another process is changing, or that moved on, as the engine's answer" do
    settle_answers(:busy)
    expect(sweep.call(run: "wr_1").first).to include("outcome" => "nothing", "reason" => "busy")

    settle_answers(:moved_on)
    expect(sweep.call(run: "wr_1").first).to include("outcome" => "nothing", "reason" => "moved_on")
  end

  it "changes nothing on a dry run" do
    expect(sweep.call(run: "wr_1", dry_run: true).first).to include("outcome" => "dry_run", "reason" => "owed_line", "cause" => "owed_line", "action" => "settle")
  end

  context "when the attempt was marked typing_at" do
    let(:attempt) { {"n" => 1, "started_at" => long_ago, "delivery" => "delivering", "typing_at" => long_ago} }

    it "settles nothing and decides the step on the idle path, as before" do
      allow(engine).to receive(:recover).and_return(:evaluated)

      expect(sweep.call(run: "wr_1").first).to include("outcome" => "evaluated")
      expect(engine).to have_received(:recover).with("wr_1", hash_including(cause: "idle_turn_over"))
    end
  end

  context "when a line typed again on the same attempt has just gone out" do
    let(:attempt) { {"n" => 1, "started_at" => long_ago, "delivering_since" => (now - 5).utc.iso8601(3)} }
    let(:owed) { [] }

    it "does not take the idle pane for a turn that ended until the grace has passed since the line" do
      expect(sweep.call(run: "wr_1").first).to include("outcome" => "nothing", "reason" => "healthy")
    end
  end
end
