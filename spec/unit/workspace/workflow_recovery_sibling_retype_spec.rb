require "spec_helper"

# Two fan_out siblings each owe a line past the delivery window: one whose pane is busy must not keep the other,
# whose pane is ready, from being typed again.
RSpec.describe Workspace::WorkflowRecovery, "owed lines of two fan_out siblings" do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:long_ago) { (now - Workspace::WorkflowTransitions::DELIVERY_WINDOW - 60).utc.iso8601(3) }
  let(:store) { RecordingRunStore.new }
  let(:change) { RecordingRunChange.new(store.runs) }
  let(:dispatch) { RecordingDispatch.new }
  let(:progress) { RecordingProgress.new(dispatch: dispatch) }
  let(:evaluation) { RecordingEvaluation.new(store.runs) }
  let(:rows) do
    {"%3" => {"pane_id" => "%3", "kind" => "claude", "state" => "working", "idle_seconds" => 0},
     "%4" => {"pane_id" => "%4", "kind" => "claude", "state" => "idle", "idle_seconds" => 60}}
  end
  let(:panes) { RecordingWorkflowPanes.new(rows: rows) }

  def recovery
    described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, panes: panes, clock: -> { now })
  end

  def line(step, pane) = {"step" => step, "attempt" => 1, "workspace" => "app", "pane" => pane, "text" => "Do #{step}.", "fresh" => false, "cause" => "first"}

  def entry(step, pane) = {"kind" => "line", "key" => "#{step}.1", "since" => long_ago, "claimed_at" => nil, "claim" => 1, "line" => line(step, pane)}

  def attempt = {"state" => "running", "attempts" => [{"n" => 1, "started_at" => long_ago, "delivery" => "delivering"}]}

  before do
    store.runs["wr_1"] = {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "worktree" => "/work/app", "state" => "running", "current" => "build",
                          "pane" => "%3", "loops" => {}, "pending_context" => [], "reason" => nil,
                          "definition" => {"id" => "flow", "steps" => [{"id" => "build", "group" => "checks", "produces" => []}, {"id" => "test", "group" => "checks", "produces" => []}]},
                          "steps" => {"build" => attempt.merge("pane" => "%3"), "test" => attempt.merge("pane" => "%4")},
                          "owed" => [entry("build", "%3"), entry("test", "%4")]}
  end

  it "types the ready sibling's line while the first sibling's pane is busy" do
    recovery.tick("wr_1", actor: "daemon")

    expect(change.deliveries).to eq([line("test", "%4")])
    owed = store.runs["wr_1"]["owed"]
    expect(owed.find { |each| each["key"] == "build.1" }["claim"]).to eq(1)
    expect(owed.find { |each| each["key"] == "test.1" }["claim"]).to eq(2)
  end

  it "types nothing when no sibling's pane is ready" do
    rows["%4"] = rows["%4"].merge("state" => "working")

    recovery.tick("wr_1", actor: "daemon")

    expect(change.deliveries).to eq([])
  end
end
