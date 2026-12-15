require "spec_helper"

# A kick that reaches a paused run holds its line only while the line is still its own: a kick that lost its claim, or
# one whose attempt another kick is already typing, leaves the attempt and its entry alone.
RSpec.describe Workspace::WorkflowDispatch, "#deliver to a paused run" do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:store) { RecordingRunStore.new }
  let(:change) { RecordingRunChange.new(store.runs) }
  let(:panes) { RecordingWorkflowPanes.new(mark: true, kick: {ok: true}) }
  let(:line) { {"step" => "plan", "attempt" => 1, "workspace" => "app", "pane" => "%3", "text" => "go", "fresh" => false, "cause" => "next_step"} }
  let(:entry) { {"kind" => "line", "key" => "plan.1", "since" => "2026-11-10T11:59:00.000Z", "claimed_at" => nil, "claim" => 1, "line" => line} }

  subject(:dispatch) do
    described_class.new(change: change, store: store, resources: RecordingRunResources.new, panes: panes, prompt: RecordingWorkflowPrompt.new(text: "x"),
      attempt_record: RecordingAttemptRecord.new, guard: instance_double(Workspace::WorkflowGuard), clock: -> { now })
  end

  def paused_run(entries: [entry], attempt: {})
    {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "worktree" => "/w", "state" => "running", "current" => "plan", "pane" => "%3",
     "loops" => {}, "pending_context" => [], "reason" => nil, "paused" => {"since" => "2026-11-10T12:00:00Z", "by" => "person"},
     "definition" => {"id" => "flow", "steps" => [{"id" => "plan", "produces" => []}]},
     "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "context" => [], "delivery" => "delivering"}.merge(attempt)]}},
     "owed" => entries}
  end

  def untouched(stored)
    before = Marshal.load(Marshal.dump(stored))
    store.runs["wr_1"] = stored
    dispatch.deliver("wr_1", line.merge("claim" => 1))
    expect(store.runs["wr_1"]).to eq(before)
    expect(store.events).to be_empty
    expect(panes.calls.map(&:first)).not_to include(:kick)
  end

  it "holds the line it owns: the entry is taken off and the hold kept" do
    store.runs["wr_1"] = paused_run

    dispatch.deliver("wr_1", line.merge("claim" => 1))

    expect(store.runs["wr_1"]["pause_hold"]).to include("kind" => "delivery")
    expect(store.runs["wr_1"]).not_to have_key("owed")
  end

  it "holds nothing for an attempt another kick is typing" do
    untouched(paused_run(entries: [], attempt: {"typing_at" => "2026-11-10T11:59:50Z"}))
  end

  it "holds nothing when the entry is held under a higher claim" do
    untouched(paused_run(entries: [entry.merge("claim" => 2)]))
  end

  it "holds nothing when the entry is gone" do
    untouched(paused_run(entries: []))
  end
end
