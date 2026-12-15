require "spec_helper"
require "tmpdir"

# A pane that runs +before_mark+ once before it asks its first kick's +typing:+, and +after_mark+ once after a won
# mark, before its first key; +refuse+ is the first kick's answer, given before any mark (a refusal). +typed+ holds
# each line typed.
class RetypeRacePanes < RecordingWorkflowPanes
  attr_reader :typed

  def initialize(before_mark: nil, after_mark: nil, refuse: nil, **rest)
    super(mark: true, **rest)
    @before_mark = before_mark
    @after_mark = after_mark
    @refuse = refuse
    @typed = []
  end

  def kick(workspace:, pane:, text:, fresh:, run_id: nil, opened: false, typing: nil)
    hook, @before_mark = @before_mark, nil
    refuse, @refuse = @refuse, nil
    hook&.call
    return refuse if refuse
    return Workspace::WorkflowPanes::NOT_TYPED.dup unless typing.nil? || typing.call == true
    hook, @after_mark = @after_mark, nil
    hook&.call
    @typed << text
    {ok: true}
  end
end

# Two kicks of one owed step line, the original and a retype ({Workspace::WorkflowRecovery#settle_line}), over a real
# run store, run change and dispatch: whichever order they reach the typing mark in, the line is typed once.
RSpec.describe Workspace::WorkflowRecovery, "a retype racing the original kick" do
  around do |example|
    Dir.mktmpdir("wf-retype-race") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:clock) { [Time.utc(2026, 11, 10, 12, 0, 0)] }
  let(:store) { Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { clock.first }, id_generator: -> { "wr_1" }) }
  let(:guard) { instance_double(Workspace::WorkflowGuard, remote_head: {"sha" => "abc"}) }
  let(:hooks) { {} }
  let(:panes) { RetypeRacePanes.new(bound: {"wr_1" => "%3"}, **hooks) }
  let(:change) do
    Workspace::WorkflowRunChange.new(store: store, attempt_record: Workspace::WorkflowAttemptRecord.new(guard: nil, clock: -> { clock.first }),
      deliver: ->(id, delivery) { dispatch.deliver(id, delivery) }, clock: -> { clock.first })
  end
  let(:dispatch) do
    Workspace::WorkflowDispatch.new(change: change, store: store, resources: RecordingRunResources.new, panes: panes, prompt: RecordingWorkflowPrompt.new,
      attempt_record: RecordingAttemptRecord.new, guard: guard, clock: -> { clock.first })
  end
  let(:recovery) do
    described_class.new(change: change, store: store, dispatch: dispatch, progress: instance_double(Workspace::WorkflowProgress),
      evaluation: instance_double(Workspace::WorkflowEvaluation), panes: panes, clock: -> { clock.first })
  end
  let(:settled) { [] }
  let!(:run_id) do
    store.create({"workflow" => "flow", "workspace" => "app", "project" => "app", "worktree" => @dir, "state" => "waiting", "current" => "plan",
                  "pane" => "%3", "loops" => {}, "pending_context" => [], "reason" => nil,
                  "definition" => {"id" => "flow", "steps" => [{"id" => "plan", "prompt" => "Plan.", "produces" => []}]},
                  "steps" => {"plan" => {"state" => "pending", "attempts" => []}}})["id"]
  end

  # The retype, made while the original kick is still on its way: past the delivery window, with the pane settled.
  def retype
    clock[0] += Workspace::WorkflowTransitions::DELIVERY_WINDOW + 5
    settled << recovery.settle_line(run_id, actor: "sweep", step: "plan", attempt: 1, ready: true)
  end

  def start
    change.call(run_id, actor: "engine", cause: "test") { |run, ctx| dispatch.dispatch(run, ctx: ctx, cause: "first") }
  end

  def attempt = stored_run(store, run_id).dig("steps", "plan", "attempts", 0)

  def dispatched = store.events(run_id)["events"].select { |line| line["type"] == "step_dispatched" }

  context "when the original kick asks for the mark after the retype raised the claim" do
    let(:hooks) { {before_mark: -> { retype }} }

    it "types the line once, by the retype; the original answers not_typed and records nothing" do
      start

      expect(settled).to eq([:retyped])
      expect(panes.typed.size).to eq(1)
      expect(stored_run(store, run_id)).not_to have_key("owed")
      expect(attempt).to include("n" => 1, "typing_at" => a_kind_of(String))
      expect(attempt).not_to have_key("delivery")
      expect(stored_run(store, run_id).dig("steps", "plan", "attempts").size).to eq(1)
      expect(dispatched.map { |line| line["delivered"] }).to eq([true])
    end
  end

  context "when the original kick wins the mark before the retype claims" do
    let(:hooks) { {after_mark: -> { retype }} }

    it "types the line once, by the original; the retype finds the mark and types nothing" do
      start

      expect(settled).to eq([:moved_on])
      expect(panes.typed.size).to eq(1)
      expect(attempt).to include("typing_at" => a_kind_of(String))
      expect(attempt).not_to have_key("delivery")
      expect(dispatched.map { |line| line["delivered"] }).to eq([true])
    end
  end

  context "when a slow original is refused after a retype typed the line" do
    let(:hooks) { {before_mark: -> { retype }, refuse: {ok: false, code: "pane_busy", message: "busy"}} }

    it "leaves the retyped attempt as the retype settled it, with one line typed" do
      start

      expect(settled).to eq([:retyped])
      expect(panes.typed.size).to eq(1)
      expect(attempt).to include("typing_at" => a_kind_of(String))
      expect(attempt).not_to include("outcome" => "not_delivered")
      expect(attempt).not_to have_key("delivery")
      expect(stored_run(store, run_id)["steps"]["plan"]["state"]).to eq("running")
      expect(dispatched.map { |line| line.slice("delivered", "code", "claim") }).to eq([{"delivered" => true}, {"delivered" => false, "code" => "pane_busy", "claim" => 1}])
    end
  end
end
