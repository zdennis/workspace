require "spec_helper"

# A subagents group's line has no `attempt`, only `attempts` per step, and claims start at 1 for each entry: an
# older attempt's refusal must not settle a later attempt's owed line.
RSpec.describe Workspace::WorkflowRecovery, "a subagent line's refusal" do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:long_ago) { (now - Workspace::WorkflowTransitions::DELIVERY_WINDOW - 60).utc.iso8601(3) }
  let(:store) { RecordingRunStore.new }
  let(:change) { RecordingRunChange.new(store.runs) }
  let(:dispatch) { RecordingDispatch.new }
  let(:progress) { RecordingProgress.new(dispatch: dispatch) }
  let(:evaluation) { RecordingEvaluation.new(store.runs) }
  let(:rows) { {"%3" => {"pane_id" => "%3", "kind" => "claude", "state" => "idle", "idle_seconds" => 60}} }
  let(:panes) { RecordingWorkflowPanes.new(rows: rows) }
  let(:line) { {"step" => "build", "steps" => ["build"], "attempts" => {"build" => 2}, "workspace" => "app", "pane" => "%3", "text" => "Do build.", "fresh" => true, "cause" => "first"} }
  let(:entry) { {"kind" => "line", "key" => "build.2", "since" => long_ago, "claimed_at" => nil, "claim" => 1, "line" => line} }

  def recovery
    described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, panes: panes, clock: -> { now })
  end

  def stored
    store.runs["wr_1"] = {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "worktree" => "/work/app", "state" => "running", "current" => "build",
                          "pane" => "%3", "loops" => {}, "pending_context" => [], "reason" => nil,
                          "definition" => {"id" => "flow", "steps" => [{"id" => "build", "produces" => []}]},
                          "steps" => {"build" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => long_ago, "outcome" => "not_delivered"}, {"n" => 2, "started_at" => long_ago, "delivery" => "delivering"}]}},
                          "owed" => [entry]}
  end

  def refused(attempts)
    store.record_event("wr_1", "step_dispatched", "ts" => long_ago, "step" => "build", "attempt" => nil, "attempts" => attempts, "pane" => "%3",
      "delivered" => false, "code" => "pane_busy", "error" => "pane_busy", "claim" => 1)
  end

  it "types the line again when the refusal recorded was for an older attempt of the same step" do
    stored
    refused({"build" => 1})

    recovery.tick("wr_1", actor: "daemon")

    expect(dispatch.calls).to eq([])
    expect(change.deliveries).to eq([line])
  end

  it "finishes the settle of a refusal recorded for this attempt" do
    stored
    refused({"build" => 2})

    recovery.tick("wr_1", actor: "daemon")

    expect(dispatch.calls.map(&:first)).to eq([:settle_refused])
    expect(change.deliveries).to eq([])
  end
end
