require "spec_helper"
require "tmpdir"

# The look over a real run store, WorkflowStatus and WorkflowNeedsMe; the panes, the daemon's snapshot and the questions are fakes.
RSpec.describe Workspace::WorkQueueLook do
  around do |example|
    Dir.mktmpdir("wq-look") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:now) { Time.utc(2026, 12, 13, 13, 0, 0) }
  let(:clock) { -> { now } }
  let(:store) { Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: clock, id_generator: -> { "wr_1" }) }
  let(:panes) { FakeWorkflowPanes.new }
  let(:pane) { {"pane_id" => "%5", "kind" => "claude", "state" => "idle", "main_turn_over_since" => ago(30)} }
  let(:snapshot) { {"panes" => [pane]} }
  let(:snapshot_client) { instance_double(Workspace::AgentSnapshotClient) }
  let(:asks) { [] }
  let(:ask_store) { instance_double(Workspace::AskStore) }
  let(:notes) { instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")}) }
  let(:status) do
    Workspace::WorkflowStatus.new(store: store, panes: panes, snapshot_client: snapshot_client, ask_store_for: ->(_) { ask_store },
      gate_note: Workspace::WorkflowGateNote.new(notes: notes), clock: clock)
  end
  let(:item) { {"id" => "i1", "state" => "active", "reason" => nil, "result" => {"run_id" => "wr_1"}} }
  let(:queue) { instance_double(Workspace::WorkQueueStore, snapshot: {"items" => [item]}) }

  subject(:look) do
    described_class.new(run_store: store, status: status, needs_me: Workspace::WorkflowNeedsMe.new(clock: clock),
      engine: instance_double(Workspace::WorkflowEngine), branch_check: instance_double(Workspace::WorkQueueBranchCheck),
      daemon_running: ->(_) { true }, default_stall: -> { 600 }, downtime: nil, clock: clock)
  end

  before do
    allow(snapshot_client).to receive(:fetch) { snapshot }
    allow(ask_store).to receive(:list).with(open_only: true) { asks }
  end

  def ago(seconds) = (now - seconds).iso8601

  def create(reason: nil, step_state: "running", gate: nil, **fields)
    step = {"state" => step_state, "attempts" => [{"n" => 1, "started_at" => ago(3600)}]}.merge(gate ? {"gate" => gate} : {})
    store.create({"workflow" => "rpiv", "title" => "RPIV", "workspace" => "app", "project" => "app", "worktree" => "/src/app", "task" => "t1", "inputs" => {},
                  "state" => reason ? "waiting" : "running", "created_at" => ago(3600), "started_at" => ago(3600), "ended_at" => nil, "current" => "plan", "pane" => "%5",
                  "loops" => {}, "reason" => reason, "artifacts_dir" => "/src/app/.workflow/wr", "definition" => {"steps" => [{"id" => "plan", "title" => "Plan"}]},
                  "steps" => {"plan" => step}}.merge(fields.transform_keys(&:to_s)))
    panes.bind(workspace: "app", pane: "%5", run_id: "wr_1")
  end

  def stop(code, since: ago(60), **details) = {"code" => code, "since" => since, "details" => {"step" => "plan"}.merge(details.transform_keys(&:to_s))}

  def decision = look.call(queue).decision

  def unread!
    allow(snapshot_client).to receive(:fetch).and_raise(Workspace::Error.new("down"))
  end

  def prompt!(since) = pane.merge!("state" => "waiting", "waiting_since" => since, "waiting_message" => "ok?")

  it "is going while the agent works, with or without an open question from its pane" do
    create
    pane["state"] = "working"
    expect(decision.outcome).to eq(:going)

    asks << {"id" => "a1", "question" => "Which?", "asked_at" => ago(600), "status" => "open", "pane" => "%5"}
    expect(status.run("wr_1")["runs"].first["current"]["reason"]["details"]["kind"]).to eq("ask")
    expect(decision.outcome).to eq(:going)
  end

  {"failed_check" => "failed", "review_rounds_spent" => "reviewing", "waiting_agent_input" => "running", "turn_ended_incomplete" => "running"}.each do |code, step_state|
    it "holds and pauses for a stored #{code}, with the run's own actions" do
      create(reason: stop(code), step_state: step_state)

      expect(decision).to have_attributes(outcome: :hold, reason: code, pause: true, detail: nil)
      expect(decision.next_actions.map { |each| each["action"] }).to include("workflow resume", "workflow cancel")
    end
  end

  it "holds at a gate without pausing the queue" do
    create(reason: stop("waiting_you", kind: "gate"), step_state: "passed", gate: {"state" => "waiting"})

    expect(decision).to have_attributes(outcome: :hold, reason: "gate", pause: false, detail: nil)
    expect(decision.next_actions.first).to include("action" => "workflow approve", "args" => ["wr_1", "--step", "plan", "--attempt", "1"])
  end

  it "holds a paused run without pausing the queue" do
    create(reason: stop("waiting_agent_input"), paused: {"since" => ago(60), "by" => "zach"})

    expect(decision).to have_attributes(outcome: :hold, reason: "paused", pause: false)
    expect(decision.next_actions.first["action"]).to eq("workflow unpause")
  end

  describe "a turn that ended incomplete" do
    it "is going inside its 10 seconds and once the agent works again" do
      create(reason: stop("turn_ended_incomplete", since: ago(9)))
      expect(decision.outcome).to eq(:going)

      edit_run(store, "wr_1") { |run| run["reason"]["since"] = ago(60) }
      pane["state"] = "working"
      expect(decision.outcome).to eq(:going)
    end

    it "gives a dialog the agent opens on going back to work its own 10 seconds" do
      create(reason: stop("turn_ended_incomplete"))
      prompt!(ago(1))
      expect(decision.outcome).to eq(:going)

      prompt!(ago(10))
      expect(decision).to have_attributes(outcome: :hold, reason: "turn_ended_incomplete", pause: true)
    end

    it "is unknown while its pane can't be read, and held again once it can" do
      create(reason: stop("turn_ended_incomplete"))
      unread!
      expect(decision.outcome).to eq(:unknown)

      allow(snapshot_client).to receive(:fetch) { snapshot }
      expect(decision).to have_attributes(outcome: :hold, reason: "turn_ended_incomplete", pause: true)
    end
  end

  it "holds at once for any other stop under a dialog that has just opened" do
    create(reason: stop("waiting_agent_input"))
    prompt!(ago(1))

    expect(decision).to have_attributes(outcome: :hold, reason: "waiting_agent_input", pause: true)
  end

  describe "a damaged run file the store still takes" do
    it "is unknown when its status can't be worked out" do
      create
      edit_run(store, "wr_1") { |run| run["paused"] = true }
      expect(decision.outcome).to eq(:unknown)

      edit_run(store, "wr_1") do |run|
        run.delete("paused")
        run["definition"]["steps"][0]["timeout"] = "x"
      end
      expect(decision.outcome).to eq(:unknown)
    end

    it "reads as no run when it has no fingerprint" do
      create
      edit_run(store, "wr_1") { |run| run["steps"]["plan"]["gate"] = [] }

      expect(look.call(queue)).to be_nil
    end
  end

  describe "a step whose line was not typed" do
    before { create(reason: stop("waiting_you", since: ago(3600), kind: "dispatch", error: "not_delivered", pane: "%5"), step_state: "waiting") }

    it "holds as before when the daemon is silent: its unread pane makes nothing unknown" do
      unread!

      expect(decision).to have_attributes(outcome: :hold, reason: "waiting_you", pause: true)
    end

    it "holds with the hung pane to focus first when its agent looks hung" do
      pane.merge!("state" => "working", "turn_stuck" => true, "turn_stuck_since" => ago(60))

      expect(decision).to have_attributes(outcome: :hold, reason: "waiting_you", pause: true)
      expect(decision.next_actions.first).to include("action" => "focus", "args" => ["app", "--pane", "%5"])
    end
  end

  it "holds a running step whose agent looks hung" do
    create
    pane.merge!("state" => "working", "turn_stuck" => true, "turn_stuck_since" => ago(3000))

    expect(decision).to have_attributes(outcome: :hold, reason: "stalled", pause: true)
  end

  it "is unknown when the pane was not read, though another stop still holds" do
    create
    unread!
    expect(decision.outcome).to eq(:unknown)

    edit_run(store, "wr_1") { |run| run["reason"] = stop("waiting_agent_input") }
    expect(decision).to have_attributes(outcome: :hold, reason: "waiting_agent_input")
  end
end
