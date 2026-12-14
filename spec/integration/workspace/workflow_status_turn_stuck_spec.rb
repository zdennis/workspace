require "spec_helper"
require "tmpdir"
require "fileutils"

# What `workflow status`, `--needs-me` and the goal say of a step whose pane's agent turn is hung: a real engine and sweep
# over a tmpdir store, fake panes and a fake clock (the setup of the sweep's hung-turn spec). A "new daemon" is a row with
# no mark and no `unstuck_at`.
RSpec.describe Workspace::WorkflowStatus, "a hung turn" do
  around do |example|
    Dir.mktmpdir("wf-status-stuck") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  let(:worktree) { File.join(@dir, "app") }
  let(:runs_dir) { File.join(@dir, "runs") }
  let(:now) { [Time.utc(2026, 12, 4, 12, 0, 0)] }
  let(:ids) { %w[wr_1 wr_2] }
  let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: File.join(@dir, "archive"), clock: -> { now.first }, id_generator: -> { ids.shift }) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "app", dir: File.join(@dir, "locks")}) }
  let(:resources) { Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: RunFileLiveness.new(runs_dir), wall_clock: -> { now.first.to_i }) }
  let(:panes) { FakeWorkflowPanes.new }
  let(:git) { FakeGit.new(worktree_branch: "feature/x") }
  let(:gate_note) { Workspace::WorkflowGateNote.new(notes: instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")})) }
  let(:engine) do
    Workspace.build_workflow_engine(store: store, resources: resources, composer: FakeStepComposer.new, panes: panes,
      checker: ->(**) { {exit_code: 0, timed_out: false} },
      commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "true", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")), git: git,
      guard: instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40),
      excludes: Workspace::GitExclude.new(git: git), gate_note: gate_note, clock: -> { now.first })
  end
  let(:sweep) do
    interrupter = ->(*) { raise "nothing is pressed" }
    Workspace::WorkflowSweep.new(store: store, engine: engine, panes: panes, interrupter: interrupter,
      reviews: Workspace::WorkflowReviewSweep.new(engine: engine, panes: panes, interrupter: interrupter, clock: -> { now.first }),
      stuck: Workspace::WorkflowStuckSweep.new(engine: engine, clock: -> { now.first }), clock: -> { now.first })
  end
  let(:daemon_answers) { [true] }
  let(:snapshot_client) do
    instance_double(Workspace::AgentSnapshotClient).tap do |client|
      allow(client).to receive(:fetch) do
        raise Workspace::Error.new("down", code: "daemon_unavailable") unless daemon_answers.first
        {"panes" => panes.rows.values}
      end
    end
  end
  let(:asks) { [] }
  let(:status) do
    described_class.new(store: store, panes: panes, snapshot_client: snapshot_client, gate_note: gate_note,
      ask_store_for: ->(_workspace) { instance_double(Workspace::AskStore, list: asks) }, clock: -> { now.first })
  end

  before { FileUtils.mkdir_p(worktree) }

  let(:flow) do
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
      steps:
        build:
          prompt: Build it.
          context: continue
        verify:
          prompt: Verify it.
          context: continue
    YAML
  end

  def begin_run(definition = flow)
    engine.start(actor: "person", definition: definition, workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
  end

  def refuse_lines(code)
    panes.kick_result = {ok: false, code: code, message: "pane %5 did not take the line"}
  end

  def advance(seconds) = now[0] += seconds

  def at(time = now.first) = time.utc.iso8601(3)

  def row(state, pane: "%5", idle: 0, **rest)
    panes.rows[pane] = {"pane_id" => pane, "kind" => "claude", "state" => state, "idle_seconds" => idle, "state_since" => at(now.first - 600),
                        "last_event_at" => nil, "turn_failed" => false, "turn_stuck" => false, "turn_stuck_since" => nil, "unstuck_at" => nil}.merge(rest)
  end

  def hung(state = "working", pane: "%5", **rest)
    row(state, :pane => pane, "turn_stuck" => true, "turn_stuck_since" => at, "last_event_at" => at(now.first - 1800), "unstuck_at" => at(now.first - 1800), **rest)
  end

  # A hang a sweep recorded, then the daemon replaced. Answers when the hang began.
  def record_then_replace(state = "working")
    hung
    since = at
    sweep.call
    expect(stored_run(store, "wr_1")["hung_panes"]["%5"]).to include("since" => since)
    advance(60)
    row(state, "idle_seconds" => 60)
    since
  end

  # The run again as `wr_2`, with +fields+ changed.
  def copy_run(**fields) = store.create(stored_run(store, "wr_1").except("id").merge(fields.transform_keys(&:to_s)))

  def shown = status.run("wr_1")["runs"].first

  def needs(run = shown) = Workspace::WorkflowNeedsMe.new(clock: -> { now.first }).rows([run])

  def goal(run = shown)
    pane = panes.rows["%5"]
    member = {"plan" => nil, "spine" => nil, "running" => true, "daemon" => {"up" => true}, "questions" => []}
    Workspace::GoalState.new(name: "app.worktree-x", member: member, run: run, turn: Workspace::GoalLevels.turn_of(pane), pane: pane, plan_present: false)
  end

  let(:focus) { {"action" => "focus", "args" => ["app.worktree-x", "--pane", "%5"], "needs" => []} }
  let(:actions) { [focus, {"action" => "workflow resume", "args" => ["wr_1"], "needs" => []}, {"action" => "workflow cancel", "args" => ["wr_1"], "needs" => []}] }

  # The three views of one hang: a running step's is in `stuck`, an undelivered one's in its reason's details.
  def expect_hang(state, since:, error: nil, attempt: 1, kind: "dispatch")
    current = shown["current"]
    expect(current["attempt"]).to eq(attempt)
    expect(current["flags"]).to eq([])
    if error
      expect(current).not_to have_key("stuck")
      expect(current["reason"]).to include("code" => "waiting_you", "actions" => actions)
      expect(current["reason"]["details"]).to include({"kind" => kind, "pane" => "%5", "turn_stuck" => true, "turn_stuck_since" => since, "turn_stuck_state" => state}
        .merge((error == :lost) ? {} : {"error" => error}))
    else
      expect(current["reason"]).to be_nil
      expect(current["stuck"]).to eq("code" => "stalled", "cause" => "turn_stuck", "since" => since, "pane" => "%5", "turn_stuck_state" => state, "actions" => actions)
    end
    expect(needs).to contain_exactly(include("code" => error ? "waiting_you" : "stalled", "detail" => "turn_stuck", "next_action" => focus, "actions" => actions))
    expect(goal).to have_attributes(state: "stuck", waiting_on: "person", next_step: {"event" => "workflow_resumed", "action" => focus})
  end

  def expect_no_hang(current = shown["current"])
    expect(current).not_to have_key("stuck")
    expect(current.dig("reason", "details").to_h.keys.grep(/turn_stuck/)).to eq([])
  end

  describe "a running step" do
    before { begin_run }

    %w[working done idle].each do |state|
      it "names a hang the daemon marks on a #{state} row, before any sweep, and does not call the step idle" do
        advance(2000)
        hung(state, "idle_seconds" => 60)

        expect_hang("hung", since: at)
      end

      it "still names a recorded hang when a new daemon reads the pane #{state}" do
        since = record_then_replace(state)

        expect_hang("standing", since: since)
      end
    end

    it "still names a recorded hang when the daemon is silent" do
      since = record_then_replace
      daemon_answers[0] = false

      expect_hang("standing", since: since)
    end

    it "still names the hang on the attempt a person's resume started" do
      since = record_then_replace
      engine.resume("wr_1", actor: "person", from: "build")

      expect_hang("standing", since: since, attempt: 2)
    end

    it "reads as healthy once the daemon has later proof, with no sweep in between" do
      record_then_replace
      row("working", "unstuck_at" => at)

      expect_no_hang
      expect(needs).to eq([])
      expect(goal.state).to eq("working")
      expect(stored_run(store, "wr_1")).to have_key("hung_panes")
    end

    it "reads agent_gone once a person killed the agent and a sweep saw it" do
      record_then_replace
      row("idle", "kind" => "shell", "idle_seconds" => 60, "unstuck_at" => at)
      expect_no_hang
      sweep.call

      expect(shown["current"]["stuck"]).to include("code" => "stalled", "cause" => "agent_gone")
      expect(needs.first).to include("detail" => "agent_gone")
      expect(goal).to have_attributes(state: "stuck", next_step: {"event" => "workflow_resumed", "action" => include("action" => "workflow resume")})
    end

    it "names a hang that only stands, not an idle turn, on a done row that says when its turn ended" do
      since = record_then_replace("done")
      panes.rows["%5"].merge!("main_turn_over_since" => at(now.first - 3600), "unstuck_at" => at(now.first - 3600))
      advance(600)

      expect_hang("standing", since: since)
    end

    it "names another open cause before a hang that only stands, and after one the daemon marks" do
      since = record_then_replace("idle")
      edit_run(store, "wr_1") { |run| run["sweep"]["stalled"]["agent_gone"] = at }
      expect(shown["current"]["stuck"]).to include("cause" => "agent_gone")

      hung("done", "idle_seconds" => 60)
      expect(shown["current"]["stuck"]).to include("cause" => "turn_stuck", "since" => since)
    end

    it "names the question, not the hang, while the pane waits on a person" do
      record_then_replace("waiting")

      expect_no_hang
      expect(shown["current"]["reason"]).to include("code" => "waiting_you", "details" => include("kind" => "prompt"))
    end

    it "names the failed turn, not an older hang" do
      record_then_replace("idle")
      panes.rows["%5"]["turn_failed"] = true

      expect_no_hang
      expect(shown["current"]).to have_key("turn_failed")
    end

    it "keeps saying pane_gone for a pane that is gone" do
      record_then_replace
      panes.stale << "wr_1"
      panes.gone << "%5"

      expect_no_hang
      expect(shown["current"]["reason"]).to include("code" => "pane_gone")
    end

    it "names the hang beside a line that may have been lost" do
      advance(2000)
      hung("done", "idle_seconds" => 60)
      allow(Workspace::WorkflowEngine).to receive(:delivery).and_return(:unknown)

      expect_hang("hung", since: at, error: :lost, kind: "delivery")
    end

    it "shows no hang for a line still on its way" do
      record_then_replace
      allow(Workspace::WorkflowEngine).to receive(:delivery).and_return(:delivering)

      expect_no_hang
    end

    it "shows no hang for a paused run or a finished one" do
      record_then_replace
      engine.pause("wr_1", actor: "person")
      expect_no_hang
      engine.cancel("wr_1", actor: "person")
      expect_no_hang
    end
  end

  describe "a running step held until its agent's next turn ends" do
    let(:flow) do
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
        steps:
          build:
            prompt: Build it.
            produces: [out.md]
      YAML
    end

    # The step's turn ended with background tasks, or without its file; a notification then started another.
    def begin_held(code)
      begin_run
      tasks = (code == "turn_ended_background") ? [{"id" => "t1", "type" => "shell"}] : []
      engine.turn_ended("wr_1", actor: "agent", pane: "%5", background: tasks)
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => code)
      advance(2000)
    end

    def expect_held_hang(state, since:)
      expect(shown["current"]["reason"]).to be_nil
      expect(shown["state"]).to eq("running")
      expect(shown["current"]["stuck"]).to eq("code" => "stalled", "cause" => "turn_stuck", "since" => since, "pane" => "%5", "turn_stuck_state" => state, "actions" => actions)
      expect(needs).to contain_exactly(include("code" => "stalled", "detail" => "turn_stuck", "next_action" => focus))
      expect(goal).to have_attributes(state: "stuck", waiting_on: "person", next_step: {"event" => "workflow_resumed", "action" => focus})
    end

    %w[turn_ended_background turn_ended_incomplete].each do |code|
      it "names a hang while #{code} is hidden, marked or only recorded" do
        begin_held(code)
        hung
        expect_held_hang("hung", since: at)

        since = record_then_replace

        expect_held_hang("standing", since: since)
      end

      it "reads as before with #{code} and no hang, or one that is over, in a waiting pane or with a failed turn" do
        begin_held(code)
        row("working")
        was = shown["current"]
        expect(was["reason"]).to be_nil
        expect_no_hang(was)
        expect(needs).to eq([])
        expect(goal.state).to eq("working")

        record_then_replace
        row("working", "unstuck_at" => at)
        expect(shown["current"]).to eq(was)
        hung("working", "turn_failed" => true)
        expect_no_hang
        hung("waiting")
        expect_no_hang
      end
    end

    it "names the hang of a turn_ended_background hold whatever the pane reads, also with a silent daemon" do
      begin_held("turn_ended_background")
      hung("done", "idle_seconds" => 60)
      expect_held_hang("hung", since: at)

      since = record_then_replace("idle")
      daemon_answers[0] = false
      expect_held_hang("standing", since: since)
    end

    it "shows turn_ended_incomplete first once the pane no longer works" do
      begin_held("turn_ended_incomplete")
      hung("done", "idle_seconds" => 60)

      expect_no_hang
      expect(shown["current"]["reason"]).to include("code" => "turn_ended_incomplete")
      expect(needs).to contain_exactly(include("code" => "turn_ended_incomplete", "detail" => nil))
    end
  end

  %w[pane_busy clear_not_confirmed].each do |error|
    describe "a step whose line was refused as #{error}" do
      before do
        refuse_lines(error)
        begin_run
      end

      it "names a hang the daemon marks, before any sweep, and keeps the reason's code, kind and error" do
        before_hang = shown["current"]["reason"]
        hung

        expect_hang("hung", since: at, error: error)
        expect(shown["current"]["reason"]["details"]).to include(before_hang["details"])
      end

      %w[working done idle].each do |state|
        it "still names a recorded hang when a new daemon reads the pane #{state}" do
          since = record_then_replace(state)

          expect_hang("standing", since: since, error: error)
        end
      end

      it "still names the hang on the attempt a person's resume started" do
        since = record_then_replace
        engine.resume("wr_1", actor: "person")

        expect_hang("standing", since: since, error: error, attempt: 2)
      end

      it "reads as before once the daemon has later proof, with no sweep in between" do
        row("working")
        was = shown["current"]["reason"]
        record_then_replace
        row("working", "unstuck_at" => at)

        expect(shown["current"]["reason"]).to eq(was)
        expect(needs.first).to include("code" => "waiting_you", "detail" => nil)
        expect(goal).to have_attributes(state: "waiting", next_step: include("event" => "answered"))
      end

      it "reads as before once a person killed the agent" do
        row("working")
        was = shown["current"]["reason"]
        record_then_replace
        row("idle", "kind" => "shell", "idle_seconds" => 60, "unstuck_at" => at)

        expect(shown["current"]["reason"]).to eq(was)
        expect(needs).to contain_exactly(include("code" => "waiting_you", "detail" => nil, "next_action" => include("action" => "workflow resume")))
        expect(goal).to have_attributes(state: "waiting", next_step: include("event" => "answered", "action" => include("action" => "workflow resume")))
      end

      it "does not send a person to press Escape while the pane waits on them" do
        record_then_replace("waiting")

        expect_no_hang
        hung("waiting")
        expect_no_hang
      end

      it "reads as before in a pane tmux no longer has" do
        record_then_replace
        panes.gone << "%5"

        expect_no_hang
      end

      it "reads as before when the daemon is silent and no hang is recorded, with no warning and nothing marked unread" do
        row("working")
        was = shown["current"]
        daemon_answers[0] = false
        result = status.run("wr_1")

        expect(result["runs"].first["current"]).to eq(was)
        expect(was).not_to have_key("pane_unread")
        expect(result["warnings"]).to eq([])
        expect(status.runs["warnings"]).to eq([])
      end
    end
  end

  it "names the hang of a step whose line was not_delivered" do
    refuse_lines("not_delivered")
    begin_run
    hung

    expect_hang("hung", since: at, error: "not_delivered")
  end

  it "names the hang of the pane a parked resume waits on, before and after the park's limit" do
    begin_run
    engine.park("wr_1", actor: "person", from: "verify")
    hung
    since = at

    expect(shown["current"]).to include("reason" => nil, "flags" => ["parked"], "stuck" => include("cause" => "turn_stuck", "since" => since, "actions" => [focus, actions.last]))
    expect(needs).to contain_exactly(include("code" => "stalled", "detail" => "turn_stuck", "next_action" => focus, "actions" => [focus, actions.last]))
    expect(goal).to have_attributes(state: "stuck", next_step: {"event" => "workflow_resumed", "action" => focus})
    expect(described_class.hung_advice(described_class.hung_turn(shown["current"]))).to end_with(described_class::PARKED_HUNG_FIX)

    advance(7 * 86_400)
    expect(shown["current"]["reason"]["details"]).to include("error" => "parked_timeout", "turn_stuck" => true, "turn_stuck_since" => since)
    expect(shown["current"]["reason"]["actions"]).to eq(actions)
    expect(described_class.hung_advice(described_class.hung_turn(shown["current"]))).to end_with(described_class::HUNG_FIX)
  end

  describe "the pane a refused line names" do
    before do
      refuse_lines("not_delivered")
      begin_run
    end

    it "is the hung one and the one to focus, though another pane is bound to the run" do
      edit_run(store, "wr_1") { |run| run["reason"]["details"]["pane"] = "%9" }
      row("working")
      hung(pane: "%9")
      reason = shown["current"]["reason"]

      expect(reason["details"]).to include("pane" => "%9", "turn_stuck" => true)
      expect(reason["actions"].first).to include("action" => "focus", "args" => ["app.worktree-x", "--pane", "%9"])
    end

    it "is filled in from the step's own when the reason has none" do
      edit_run(store, "wr_1") { |run| run["reason"]["details"].delete("pane") }
      hung

      expect(shown["current"]["reason"]["details"]).to include("pane" => "%5", "turn_stuck" => true)
    end
  end

  it "asks the daemon once for a list with two undelivered runs of one workspace, ahead of showing them" do
    refuse_lines("clear_not_confirmed")
    begin_run
    hung
    copy_run

    rows = status.runs["runs"]

    expect(rows.map { |each| each["id"] }).to match_array(%w[wr_1 wr_2])
    expect(rows.map { |each| each["current"]["reason"]["details"]["turn_stuck"] }).to eq([true, true])
    expect(snapshot_client).to have_received(:fetch).once
  end

  it "asks the daemons of two undelivered runs at the same time, so a list does not wait for one after the other" do
    refuse_lines("clear_not_confirmed")
    begin_run
    hung
    copy_run(workspace: "other")
    asked = {"app.worktree-x" => Queue.new, "other" => Queue.new}
    allow(snapshot_client).to receive(:fetch) do |name, **|
      asked[name] << true
      other = asked.find { |each, _| each != name }.last
      raise Workspace::Error.new("the other daemon was not asked meanwhile", code: "daemon_unavailable") unless other.pop(timeout: 0.5)
      {"panes" => panes.rows.values}
    end

    expect(status.runs["runs"].map { |each| each["current"]["reason"]["details"]["turn_stuck"] }).to eq([true, true])
  end

  describe "a fan_out group" do
    let(:group) do
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
        steps:
          checks:
            checkout: shared
            execution_mode: process_separation
            fan_out:
              lint:
                prompt: Do lint.
                produces: [lint.md]
              test:
                prompt: Do test.
                produces: [test.md]
      YAML
    end

    def sibling_panes = %w[lint test].map { |id| stored_run(store, "wr_1")["steps"][id]["pane"] }

    it "asks a daemon that does not answer once for the panes of two undelivered siblings" do
      refuse_lines("not_delivered")
      begin_run(group)
      daemon_answers[0] = false

      expect(shown["steps"].map { |each| each.dig("reason", "code") }).to eq(%w[waiting_you waiting_you])
      expect(snapshot_client).to have_received(:fetch).once
    end

    it "gives the goal the hung sibling that is not the cursor's step" do
      begin_run(group)
      cursor = stored_run(store, "wr_1")["current"]
      other = (%w[lint test] - [cursor]).first
      panes_by_step = %w[lint test].zip(sibling_panes).to_h
      row("working", pane: panes_by_step[cursor])
      hung(pane: panes_by_step[other])

      expect(shown["current"]).not_to have_key("stuck")
      expect(goal).to have_attributes(state: "stuck", step_id: other)
    end

    it "names the hang of the sibling it is in, for needs-me and the goal too, and leaves the other alone" do
      begin_run(group)
      lint, test = sibling_panes
      row("working", pane: lint)
      hung(pane: test)

      entries = shown["steps"].to_h { |each| [each["id"], each] }

      expect(entries["lint"]).not_to have_key("stuck")
      expect(entries["test"]["stuck"]).to include("cause" => "turn_stuck", "pane" => test)
      expect(needs).to contain_exactly(include("step" => "test", "detail" => "turn_stuck"))
      expect(goal).to have_attributes(state: "stuck", step_id: "test")
    end
  end
end
