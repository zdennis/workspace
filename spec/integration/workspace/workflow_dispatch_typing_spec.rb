require "spec_helper"
require "tmpdir"

# A step's line owed in the change that starts its attempt, and the typing mark the kick must win, over a real run
# store, run change and dispatch.
RSpec.describe Workspace::WorkflowDispatch do
  around do |example|
    Dir.mktmpdir("wf-dispatch-typing") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:store) { Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now }, id_generator: -> { "wr_1" }) }
  let(:attempt_record) { Workspace::WorkflowAttemptRecord.new(guard: nil, clock: -> { now }) }
  let(:seen_at_kick) { [] }
  let(:panes) { RecordingWorkflowPanes.new(mark: true, bound: {"wr_1" => "%3"}, on_kick: ->(**) { seen_at_kick << stored_run(store, "wr_1") }) }
  let(:guard) { instance_double(Workspace::WorkflowGuard, remote_head: {"sha" => "abc"}) }
  let(:change) do
    Workspace::WorkflowRunChange.new(store: store, attempt_record: attempt_record, deliver: ->(id, delivery) { dispatch.deliver(id, delivery) }, clock: -> { now })
  end
  let(:dispatch) do
    described_class.new(change: change, store: store, resources: RecordingRunResources.new, panes: panes, prompt: RecordingWorkflowPrompt.new,
      attempt_record: RecordingAttemptRecord.new, guard: guard, clock: -> { now })
  end
  let!(:run_id) do
    store.create({"workflow" => "flow", "workspace" => "app", "project" => "app", "worktree" => @dir, "state" => "waiting", "current" => "plan",
                  "pane" => "%3", "loops" => {}, "pending_context" => [], "reason" => nil,
                  "definition" => {"id" => "flow", "steps" => [{"id" => "plan", "prompt" => "Plan.", "produces" => []}]},
                  "steps" => {"plan" => {"state" => "pending", "attempts" => []}}})["id"]
  end

  def start
    registered = nil
    change.call(run_id, actor: "engine", cause: "test") do |run, ctx|
      started = dispatch.dispatch(run, ctx: ctx, cause: "first")
      registered = ctx
      started
    end
    registered.delivery
  end

  def dispatched = store.events(run_id)["events"].select { |line| line["type"] == "step_dispatched" }

  it "owes the line, claim 1, in the write that starts the attempt, and the kick's mark takes it off before typing" do
    delivery = start

    at_kick = seen_at_kick.first
    expect(at_kick["owed"]).to match([include("kind" => "line", "key" => "plan.1", "claim" => 1, "line" => delivery.except("claim"))])
    expect(at_kick.dig("steps", "plan", "attempts", 0)).to include("delivery" => "delivering")
    expect(delivery["claim"]).to eq(1)

    stored = stored_run(store, run_id)
    expect(stored).not_to have_key("owed")
    expect(stored.dig("steps", "plan", "attempts", 0)).to include("typing_at" => "2026-11-10T12:00:00Z")
    expect(stored.dig("steps", "plan", "attempts", 0)).not_to have_key("delivery")
    expect(dispatched.size).to eq(1)
  end

  it "types a line once: a second kick of it finds the mark taken and types nothing" do
    delivery = start
    before = stored_run(store, run_id)

    second = dispatch.deliver(run_id, delivery)

    expect(second.to_h).to eq(before)
    expect(dispatched.size).to eq(1)
  end

  it "writes no workflow_changed for the typing mark or the settle after it" do
    event_log = CLITestHelpers::FakeEventLog.new
    logged = Workspace::WorkflowRunChange.new(store: store, attempt_record: attempt_record, event_log: event_log, clock: -> { now },
      deliver: ->(id, delivery) { dispatch.deliver(id, delivery) })
    marking = described_class.new(change: logged, store: store, resources: RecordingRunResources.new, panes: panes, prompt: RecordingWorkflowPrompt.new,
      attempt_record: RecordingAttemptRecord.new, guard: guard, clock: -> { now })
    edit_run(store, run_id) do |run|
      run["state"] = "running"
      run["steps"]["plan"] = {"state" => "running", "attempts" => [{"n" => 1, "delivery" => "delivering"}]}
      run["owed"] = [{"kind" => "line", "key" => "plan.1", "since" => "2026-11-10T11:59:00.000Z", "claimed_at" => nil, "claim" => 1, "line" => {}}]
    end

    marking.deliver(run_id, {"step" => "plan", "attempt" => 1, "workspace" => "app", "pane" => "%3", "text" => "x", "fresh" => false, "claim" => 1})

    expect(event_log.events).to eq([])
    expect(stored_run(store, run_id)).not_to have_key("owed")
    expect(stored_run(store, run_id).dig("steps", "plan", "attempts", 0)).to include("typing_at" => "2026-11-10T12:00:00Z")
  end
end

RSpec.describe Workspace::WorkflowDispatch, "a refused line's settle" do
  around do |example|
    Dir.mktmpdir("wf-dispatch-refused") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:store) { Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now }, id_generator: -> { "wr_1" }) }
  let(:panes) { RecordingWorkflowPanes.new(mark: true, bound: {"wr_1" => "%3"}, kick: {ok: false, code: "pane_busy", message: "busy"}) }
  let(:change) do
    Workspace::WorkflowRunChange.new(store: store, attempt_record: Workspace::WorkflowAttemptRecord.new(guard: nil, clock: -> { now }),
      deliver: ->(id, delivery) { dispatch.deliver(id, delivery) }, clock: -> { now })
  end
  let(:dispatch) do
    described_class.new(change: change, store: store, resources: RecordingRunResources.new, panes: panes, prompt: RecordingWorkflowPrompt.new,
      attempt_record: RecordingAttemptRecord.new, guard: instance_double(Workspace::WorkflowGuard, remote_head: {"sha" => "abc"}), clock: -> { now })
  end
  let(:line) { {"step" => "plan", "attempt" => 1, "workspace" => "app", "pane" => "%3", "text" => "x", "fresh" => false} }
  let!(:run_id) do
    store.create({"workflow" => "flow", "workspace" => "app", "project" => "app", "worktree" => @dir, "state" => "running", "current" => "plan",
                  "pane" => "%3", "loops" => {}, "pending_context" => [], "reason" => nil,
                  "definition" => {"id" => "flow", "steps" => [{"id" => "plan", "prompt" => "Plan.", "produces" => []}]},
                  "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-11-10T11:50:00Z", "context" => [], "delivery" => "delivering"}]}},
                  "owed" => [{"kind" => "line", "key" => "plan.1", "since" => "2026-11-10T11:50:00.000Z", "claimed_at" => nil, "claim" => 2, "line" => line}]})["id"]
  end

  def refusal_event(claim)
    {"ts" => "2026-11-10T11:51:00.000Z", "type" => "step_dispatched", "step" => "plan", "attempt" => 1, "delivered" => false, "code" => "pane_busy",
     "error" => "pane_busy", "message" => "busy", "reason" => "turn_stuck", "seen_state" => "working", "claim" => claim}
  end

  def finish(claim)
    change.call(run_id, actor: "sweep", cause: "owed_line") { |run| dispatch.settle_refused(run, line.merge("claim" => claim), refusal_event(claim)) }
  end

  it "records a refused line's code and the claim it held on step_dispatched" do
    dispatch.deliver(run_id, line.merge("claim" => 2))

    dispatched = store.events(run_id)["events"].find { |each| each["type"] == "step_dispatched" }
    expect(dispatched).to include("delivered" => false, "code" => "pane_busy", "error" => "pane_busy", "claim" => 2)
    expect(dispatched).not_to have_key("pane_listed")
  end

  it "finishes the settle from the refusal line: not_delivered with its code, at its time, the entry taken off" do
    finish(2)

    stored = stored_run(store, run_id)
    expect(stored).not_to have_key("owed")
    expect(stored.dig("steps", "plan", "attempts", 0)).to include("outcome" => "not_delivered", "code" => "pane_busy", "ended_at" => "2026-11-10T11:51:00.000Z",
      "refusal" => include("error" => "pane_busy", "reason" => "turn_stuck", "seen" => {"state" => "working"}))
    expect(stored.dig("steps", "plan", "attempts", 0)).not_to have_key("delivery")
    expect(stored["reason"]).to include("code" => "waiting_you", "details" => include("kind" => "dispatch", "error" => "pane_busy"))
  end

  it "changes nothing when the entry holds another claim" do
    before = stored_run(store, run_id)

    finish(1)

    expect(stored_run(store, run_id)).to eq(before)
  end
end
