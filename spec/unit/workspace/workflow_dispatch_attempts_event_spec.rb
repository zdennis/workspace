require "spec_helper"

# A subagents group's line names each sibling's attempt in `attempts`; its `step_dispatched` line records them, so a later
# tick can tell one attempt's refusal from another's.
RSpec.describe Workspace::WorkflowDispatch, "#deliver of a subagent group's line" do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:store) { RecordingRunStore.new }
  let(:change) { RecordingRunChange.new(store.runs) }
  let(:panes) { RecordingWorkflowPanes.new(kick: {ok: false, code: "pane_busy", message: "busy"}) }
  let(:guard) { instance_double(Workspace::WorkflowGuard) }

  subject(:dispatch) do
    described_class.new(change: change, store: store, resources: RecordingRunResources.new, panes: panes, prompt: RecordingWorkflowPrompt.new(text: "x"),
      attempt_record: RecordingAttemptRecord.new, guard: guard, clock: -> { now })
  end

  it "writes the group's attempts on the step_dispatched line" do
    store.runs["wr_1"] = {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "worktree" => "/w", "state" => "running", "current" => "plan", "pane" => "%3",
                          "loops" => {}, "pending_context" => [], "reason" => nil,
                          "definition" => {"id" => "flow", "steps" => [{"id" => "plan", "produces" => []}]},
                          "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 2, "context" => [], "delivery" => "delivering"}]}}}
    line = {"step" => "plan", "steps" => ["plan"], "attempts" => {"plan" => 2}, "workspace" => "app", "pane" => "%3", "text" => "go", "fresh" => true, "cause" => "first"}

    dispatch.deliver("wr_1", line)

    event = store.events.find { |_id, type, _data| type == "step_dispatched" }[2]
    expect(event).to include("attempts" => {"plan" => 2}, "steps" => ["plan"])
  end
end
