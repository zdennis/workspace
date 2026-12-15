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
