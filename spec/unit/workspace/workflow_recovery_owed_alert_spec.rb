require "spec_helper"

# An alert a change owed and its process never sent, settled by the tick ({Workspace::WorkflowRunChange#settle_owed}).
RSpec.describe Workspace::WorkflowRecovery, "an owed alert" do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:window) { Workspace::WorkflowTransitions::DELIVERY_WINDOW }
  let(:store) { RecordingRunStore.new }
  let(:settled) { {} }
  let(:change) { RecordingRunChange.new(store.runs, settled: settled) }
  let(:dispatch) { RecordingDispatch.new }
  let(:alert) { {"kind" => "alert", "key" => "wr_1/build/gate", "since" => (now - window - 1).utc.iso8601(3), "claimed_at" => nil, "episode" => {"event" => "gate"}} }

  let(:recovery) do
    described_class.new(change: change, store: store, dispatch: dispatch, progress: RecordingProgress.new(dispatch: dispatch),
      evaluation: RecordingEvaluation.new(store.runs), clock: -> { now })
  end

  def stored(owed)
    store.runs["wr_1"] = {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "worktree" => "/work/app", "state" => "waiting", "current" => "build",
                          "pane" => "%3", "loops" => {}, "pending_context" => [], "reason" => nil,
                          "definition" => {"id" => "flow", "steps" => [{"id" => "build", "produces" => []}]},
                          "steps" => {"build" => {"state" => "passed", "attempts" => [{"n" => 1}], "gate" => {"state" => "waiting"}}}, "owed" => owed}
  end

  it "settles a due alert on a tick nothing else wakes, and answers the run" do
    stored([alert])
    settled["wr_1"] = [{"kind" => "alert", "key" => "wr_1/build/gate", "outcome" => "sent"}]

    expect(recovery.tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)
    expect(change.calls.first).to eq([:settle_owed, "wr_1", {dry_run: false}])
  end

  it "settles a due review inbox item the same way" do
    stored([{"kind" => "inbox", "key" => "review:wr_1:build", "since" => (now - window - 1).utc.iso8601(3), "claimed_at" => nil, "payload" => {"step" => "build"}}])
    settled["wr_1"] = [{"kind" => "inbox", "key" => "review:wr_1:build", "outcome" => "sent"}]

    expect(recovery.tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)
    expect(change.calls.first).to eq([:settle_owed, "wr_1", {dry_run: false}])
  end

  it "answers nil when the settle sent nothing (another settler held it)" do
    stored([alert])

    expect(recovery.tick("wr_1", actor: "daemon")).to be_nil
    expect(change.calls.map(&:first)).to include(:settle_owed)
  end

  it "asks no settle for an alert inside the delivery window" do
    stored([alert.merge("since" => now.utc.iso8601(3))])

    recovery.tick("wr_1", actor: "daemon")

    expect(change.calls.map(&:first)).not_to include(:settle_owed)
  end

  it "passes the sweep's settle on, dry run included" do
    stored([alert])
    settled["wr_1"] = [{"kind" => "alert", "key" => "wr_1/build/gate", "outcome" => "sent"}]

    expect(recovery.settle_owed_entries("wr_1", dry_run: true)).to eq(settled["wr_1"])
    expect(change.calls).to eq([[:settle_owed, "wr_1", {dry_run: true}]])
  end
end
