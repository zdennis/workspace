require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

# The sweep over a run whose pane's agent turn is hung: a real engine over a tmpdir store, fake panes and a fake clock
# (the setup of the failed-turn spec), so nothing spawns. A "new daemon" is a row with no mark and no `unstuck_at`.
RSpec.describe Workspace::WorkflowSweep, "a hung turn" do
  around do |example|
    Dir.mktmpdir("wf-sweep-stuck") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  # With the default `ask` no example may reach the daemon.
  after do
    expect(asked).to be_empty if mode == "ask"
    EventKeysCheck.verify!(runs_dir, archive_dir)
  end

  let(:worktree) { File.join(@dir, "app") }
  let(:runs_dir) { File.join(@dir, "state", ".workflows", "runs") }
  let(:archive_dir) { File.join(@dir, "state", ".workflows", "archive") }
  let(:lock_dir) { File.join(@dir, "state", "locks", "ns") }
  let(:now) { [Time.utc(2026, 12, 4, 12, 0, 0)] }
  let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }, id_generator: -> { "wr_1" }) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace) }
  let(:resources) { Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: RunFileLiveness.new(runs_dir), wall_clock: -> { now.first.to_i }) }
  let(:panes) { FakeWorkflowPanes.new }
  let(:git) { FakeGit.new(worktree_branch: "feature/x") }
  let(:notes) { instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")}) }
  let(:alerted) { [] }
  let(:alerts) do
    Workspace::WorkflowAlerts.new(alert_config: instance_double(Workspace::AlertConfig, for_workspace: {notify: "notify-me", workflow: %w[stalled]}),
      spawner: ->(_argv, env, _log) { alerted << env["WORKSPACE_ALERT_CAUSE"] }, clock: -> { now.first })
  end
  let(:engine) do
    Workspace.build_workflow_engine(store: store, resources: resources, composer: FakeStepComposer.new, panes: panes,
      checker: ->(**) { {exit_code: 0, timed_out: false} },
      commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "true", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")), git: git,
      guard: instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40),
      excludes: Workspace::GitExclude.new(git: git), gate_note: Workspace::WorkflowGateNote.new(notes: notes), alerts: alerts, clock: -> { now.first })
  end
  let(:pressed) { [] }
  let(:live) { double("live usage", prune: nil, reading: 0) }
  let(:mode) { "ask" }
  # The agent daemon: each message it is sent, and what it answers (a reply, or a proc that makes one).
  let(:asked) { [] }
  let(:reply) { [{"ok" => true, "status" => "interrupted", "pane_id" => "%5", "keys" => ["Escape"]}] }
  let(:daemon) do
    instance_double(Workspace::AgentSnapshotClient).tap do |client|
      allow(client).to receive(:exchange_message) do |workspace, message, timeout:|
        asked << [workspace, message, timeout]
        reply.first.respond_to?(:call) ? reply.first.call : reply.first
      end
    end
  end
  let(:sweep) do
    interrupter = ->(*args) { pressed << args }
    reviews = Workspace::WorkflowReviewSweep.new(engine: engine, panes: panes, interrupter: interrupter, clock: -> { now.first })
    described_class.new(store: store, engine: engine, panes: panes, interrupter: interrupter, reviews: reviews,
      stuck: Workspace::WorkflowStuckSweep.new(engine: engine, mode: -> { mode }, client: daemon, panes: panes, clock: -> { now.first }), default_stall: -> { 600 }, live_usage: live, clock: -> { now.first })
  end

  before do
    FileUtils.mkdir_p(worktree)
    allow(lock_namespace).to receive(:resolve).and_return(key: "ns", display: "app", dir: lock_dir)
  end

  def flow(timeout: nil, on_timeout: "warn", redeliver: 3, top: nil, gate: false, produces: false)
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
      redeliver: #{redeliver}
      #{top}
      steps:
        build:
          prompt: Build it.
          context: continue
          #{"timeout: #{timeout}" if timeout}
          on_timeout: #{on_timeout}
          #{"gate: approve" if gate}
          #{"produces: [out.md]" if produces}
        verify:
          prompt: Verify it.
          context: continue
          timeout: 1h
          on_timeout: fail
          on_fail: {goto: build, max: 1, context: continue}
    YAML
  end

  let(:busy) { {ok: false, code: "pane_busy", reason: "turn_stuck", message: "pane %5's agent looks hung"} }

  def begin_run(definition = flow)
    engine.start(actor: "person", definition: definition, workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
  end

  # A run whose first line was refused, with +code+ as the stored error.
  def begin_undelivered(code = "pane_busy", **options)
    panes.kick_result = busy.merge(code: code)
    begin_run(flow(**options))
    expect(run["reason"]["details"]).to include("kind" => "dispatch", "error" => code)
  end

  def advance(seconds) = now[0] += seconds

  def at(time = now.first) = time.utc.iso8601(3)

  def row(state, pane: "%5", idle: 0, **rest)
    panes.rows[pane] = {"pane_id" => pane, "kind" => "claude", "state" => state, "idle_seconds" => idle, "state_since" => at(now.first - 600),
                        "last_event_at" => nil, "turn_failed" => false, "turn_stuck" => false, "turn_stuck_since" => nil, "unstuck_at" => nil}.merge(rest)
  end

  # The daemon marks the pane now.
  def hung(state = "working", pane: "%5", **rest)
    row(state, :pane => pane, "turn_stuck" => true, "turn_stuck_since" => at, "last_event_at" => at(now.first - 1800), "unstuck_at" => at(now.first - 1800), **rest)
  end

  # The same screen as a daemon that was just replaced reads it: it has no proof of anything.
  def new_daemon(state = "working", idle: 0) = row(state, idle: idle)

  # A hook event +ago+ seconds ago: the daemon's proof that the turn is not hung.
  def moved(state = "working", idle: 0, ago: 0) = row(state, :idle => idle, "unstuck_at" => at(now.first - ago), "last_event_at" => at(now.first - ago))

  def run = stored_run(store, "wr_1")

  def events = File.readlines(store.events_path("wr_1")).map { |line| JSON.parse(line) }

  def stalls = events.select { |each| each["type"] == "step_stalled" && each["cause"] == "turn_stuck" }

  def recoveries = events.select { |each| each["type"] == "step_recovered" && each["cause"] == "turn_stuck" }

  def attempts(step = "build") = run["steps"][step]["attempts"]

  def swept(**options)
    rows = sweep.call(**options)
    expect(rows.size).to eq(1)
    rows.first
  end

  def tick = engine.tick("wr_1", actor: "daemon")

  # A hang recorded on the run, then the daemon replaced.
  def record_then_replace(state = "working", idle: 0)
    hung
    expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck")
    advance(60)
    new_daemon(state, idle: idle)
  end

  describe "a running step" do
    it "is recorded on the run by pane and alerted once, over many sweeps, with nothing pressed or typed" do
      begin_run
      advance(2000)
      hung
      since = at

      first = swept
      later = Array.new(3) {
        advance(300)
        swept
      }

      expect(first).to include("outcome" => "recorded", "cause" => "turn_stuck", "action" => "record", "step" => "build", "attempt" => 1)
      expect(first["message"]).to include("pane %5 looks hung since #{since}", "Nothing was pressed", Workspace::WorkflowStatus::HUNG_FIX.sub("Try", "try"), "workspace workflow resume wr_1")
      expect(later).to all(include("outcome" => "nothing", "reason" => "already_recorded", "cause" => "turn_stuck"))
      expect(run["hung_panes"]).to eq("%5" => {"since" => since, "last_event_at" => at(Time.iso8601(since) - 1800), "step" => "build", "attempt" => 1})
      expect(stalls).to contain_exactly(include("step" => "build", "attempt" => 1, "pane" => "%5", "since" => since, "last_event_at" => at(Time.iso8601(since) - 1800)))
      expect(alerted).to eq(["turn_stuck"])
      expect(attempts.first).not_to have_key("stalls")
      expect(pressed).to be_empty
      expect(panes.kicks.size).to eq(1)
    end

    it "writes nothing on a dry run, neither a record nor the end of one" do
      begin_run
      hung
      before = run

      expect(swept(dry_run: true)).to include("outcome" => "dry_run", "cause" => "turn_stuck", "action" => "record")
      expect(run).to eq(before)

      swept
      advance(60)
      moved
      before = run
      expect(swept(dry_run: true)).to include("reason" => "healthy")
      expect(run).to eq(before)
      expect(recoveries).to be_empty
    end

    %w[working done idle].each do |state|
      it "leaves the hang standing over many sweeps when a new daemon reads the pane #{state}" do
        begin_run
        record_then_replace(state, idle: 700)

        rows = Array.new(4) {
          advance(300)
          swept
        }

        expect(rows).to all(include("outcome" => "nothing", "reason" => "already_recorded", "cause" => "turn_stuck"))
        expect(rows.last["message"]).to include("was recorded as hung at", "nothing since shows its turn moving")
        expect(run["hung_panes"]).to have_key("%5")
        expect(recoveries).to be_empty
        expect(stalls.size).to eq(1)
        expect(run["steps"]["build"]["state"]).to eq("running")
      end
    end

    it "clears the record with one step_recovered once the daemon has later proof, and reads the step as before" do
      begin_run
      hung
      since = at
      swept
      advance(60)
      moved

      expect(swept).to include("outcome" => "nothing", "reason" => "healthy")
      advance(300)
      swept

      expect(run).not_to have_key("hung_panes")
      expect(recoveries).to contain_exactly(include("action" => "unstuck", "pane" => "%5", "since" => since, "step" => "build", "attempt" => 1))
      expect(run["sweep"]["recovered"]).to have_key("turn_stuck")
    end

    it "decides the step as before once the hang is cleared and the turn is over" do
      begin_run
      record_then_replace
      moved("idle", idle: 700, ago: 10)

      expect(swept).to include("outcome" => "evaluated", "cause" => "idle_turn_over")
      expect(recoveries.size).to eq(1)
      expect(run["current"]).to eq("verify")
    end

    it "clears on the next sweep when an event landed after the row was read and before the record was written" do
      begin_run
      hung
      marked_at = now.first
      event_at = marked_at + 1
      panes.on_row = -> { now[0] = marked_at + 2 }

      expect(swept).to include("outcome" => "recorded")
      panes.on_row = nil
      row("working", "unstuck_at" => at(event_at), "last_event_at" => at(event_at))
      expect(swept).to include("reason" => "healthy")

      expect(run).not_to have_key("hung_panes")
      expect(recoveries.size).to eq(1)
    end

    [5, 10].each do |idle|
      it "records and alerts a marked done row with #{idle} idle seconds, and does not decide the step, also after an interrupt was sent" do
        begin_run
        advance(2000)
        hung("done", "idle_seconds" => idle)

        expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck")
        edit_run(store, "wr_1") { |stored| stored["sweep"]["interrupt"] = {"state" => "sent", "at" => at} }
        expect(swept).to include("reason" => "already_recorded", "cause" => "turn_stuck")

        expect(alerted).to eq(["turn_stuck"])
        expect(attempts.first).not_to have_key("ended_at")
        expect(run["steps"]["build"]["state"]).to eq("running")
      end
    end

    it "does not decide a marked done row past the stall either" do
      begin_run
      advance(2000)
      hung("done", "idle_seconds" => 5000)

      2.times { swept }

      expect(run["current"]).to eq("build")
      expect(attempts.first).not_to have_key("ended_at")
    end

    it "leaves agent_gone as the cause once a person killed the agent" do
      begin_run
      hung
      swept
      advance(60)
      row("idle", "kind" => "shell", "idle_seconds" => 60, "unstuck_at" => at)

      expect(swept).to include("outcome" => "recorded", "cause" => "agent_gone")
      expect(run).not_to have_key("hung_panes")
      expect(recoveries.size).to eq(1)
      expect(Workspace::WorkflowTransitions.open_stalls(run)).to eq(["agent_gone"])
    end

    it "records a second hang in the attempt again, with no second alert, and it survives a new daemon" do
      begin_run
      hung
      swept
      advance(60)
      moved
      swept
      advance(1900)
      hung
      second = at

      expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck")
      advance(60)
      new_daemon
      2.times { expect(swept).to include("reason" => "already_recorded", "cause" => "turn_stuck") }

      expect(run["hung_panes"]["%5"]).to include("since" => second)
      expect(run["sweep"]["recovered"]).not_to have_key("turn_stuck")
      expect(stalls.map { |each| each["since"] }).to eq([at(Time.utc(2026, 12, 4, 12, 0, 0)), second])
      expect(alerted).to eq(["turn_stuck"])

      moved
      swept
      expect(recoveries.size).to eq(2)
    end

    it "ends the first hang and records the next when both fell between two sweeps" do
      begin_run
      hung
      first = at
      swept
      advance(4000)
      hung

      expect(swept).to include("outcome" => "recorded")

      expect(run["hung_panes"]["%5"]).to include("since" => at)
      expect(recoveries).to contain_exactly(include("action" => "unstuck", "since" => first))
      expect(stalls.size).to eq(2)
    end

    it "records nothing when the pane waits on a person or its row can't be read" do
      begin_run
      hung("waiting")
      expect(swept).to include("reason" => "prompt")
      panes.rows.clear
      expect(swept).to include("reason" => "unknown")

      expect(run).not_to have_key("hung_panes")
    end
  end

  describe "the limits of a hung running step" do
    it "fails a marked working row past its timeout after one press, as any working step" do
      begin_run(flow(timeout: "1h", on_timeout: "fail"))
      advance(3700)
      hung

      expect(swept).to include("outcome" => "timed_out", "cause" => "timed_out")

      expect(pressed.size).to eq(1)
      expect(attempts.first).to include("outcome" => "failed", "code" => "step_timed_out")
      expect(stalls.size).to eq(1)
    end

    it "fails a marked done row past its timeout with no press" do
      begin_run(flow(timeout: "1h", on_timeout: "fail"))
      advance(3700)
      hung("done", "idle_seconds" => 7)

      expect(swept).to include("outcome" => "timed_out", "cause" => "timed_out")

      expect(pressed).to be_empty
      expect(attempts.first).to include("outcome" => "failed", "code" => "step_timed_out")
      expect(run["hung_panes"]).to have_key("%5")
    end

    it "fails a standing done row past its timeout with no press" do
      begin_run(flow(timeout: "1h", on_timeout: "fail"))
      record_then_replace("done", idle: 700)
      advance(3700)

      expect(swept).to include("outcome" => "timed_out")
      expect(pressed).to be_empty
    end

    {"on_timeout: interrupt" => [{timeout: "1h", on_timeout: "interrupt"}, "timed_out"],
     "the run deadline" => [{top: "timeout: 1h\ntimeout_action: interrupt"}, "run_timed_out"],
     "the budget" => [{top: "budget: {tokens: 1000, action: interrupt}"}, "budget_spent"]}.each do |name, (options, cause)|
      it "presses a marked working row once for #{name}, as today" do
        begin_run(flow(**options))
        advance(3700)
        allow(live).to receive(:reading).and_return(2000)
        hung

        expect(swept).to include("outcome" => "interrupted", "cause" => cause)
        expect(pressed.size).to eq(1)
      end

      it "says a marked done row is hung, and presses nothing, for #{name}" do
        begin_run(flow(**options))
        advance(3700)
        allow(live).to receive(:reading).and_return(2000)
        hung("done", "idle_seconds" => 7)

        expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck")
        expect(swept).to include("reason" => "already_recorded", "cause" => "turn_stuck")
        expect(pressed).to be_empty
      end
    end

    it "says the row is hung past a timeout that only warns" do
      begin_run(flow(timeout: "1h", on_timeout: "warn"))
      advance(3700)
      hung

      expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck")
      expect(pressed).to be_empty
    end
  end

  # A run whose step's turn ended with background tasks, or without its file, so it is held with +code+.
  def begin_held(code, **options)
    begin_run(flow(produces: true, **options))
    advance(60)
    tasks = (code == "turn_ended_background") ? [{"id" => "t1", "type" => "shell"}] : []
    engine.turn_ended("wr_1", actor: "agent", pane: "%5", background: tasks)
    expect(run["reason"]).to include("code" => code)
    expect(run["steps"]["build"]["state"]).to eq("running")
  end

  %w[turn_ended_background turn_ended_incomplete].each do |code|
    describe "a running step held on #{code}" do
      it "records and alerts once a hang of the turn that came next, keeping the hold, with nothing pressed or typed" do
        begin_held(code)
        advance(2000)
        hung
        since = at
        held = run["reason"]

        rows = Array.new(3) {
          advance(300)
          swept
        }

        expect(rows.first).to include("outcome" => "recorded", "cause" => "turn_stuck", "action" => "record", "step" => "build", "attempt" => 1)
        expect(rows.first["message"]).to include("pane %5 looks hung since #{since}", "step build may never end", "Nothing was pressed")
        expect(rows.drop(1)).to all(include("outcome" => "nothing", "reason" => "already_recorded", "cause" => "turn_stuck"))
        expect(run["hung_panes"]["%5"]).to include("since" => since, "step" => "build", "attempt" => 1)
        expect(run["reason"]).to eq(held)
        expect(alerted).to eq(["turn_stuck"])
        expect(pressed).to be_empty
        expect(panes.kicks.size).to eq(1)
      end

      it "changes nothing with no hang, whatever the pane reads" do
        begin_held(code)
        advance(2000)
        before = run

        %w[working done idle waiting].each do |state|
          row(state, idle: 700)
          expect(swept).to include("outcome" => "nothing", "reason" => "held", "message" => "step build is held (#{code}); a person decides it")
        end
        panes.rows.clear
        expect(swept).to include("reason" => "held")

        expect(run).to eq(before)
      end

      it "leaves the hang standing with a new daemon, and clears it once there is later proof" do
        begin_held(code)
        record_then_replace
        expect(swept).to include("reason" => "already_recorded", "cause" => "turn_stuck")

        moved
        expect(swept).to include("outcome" => "nothing", "reason" => "held")

        expect(run).not_to have_key("hung_panes")
        expect(recoveries).to contain_exactly(include("action" => "unstuck", "pane" => "%5"))
        expect(run["reason"]).to include("code" => code)
      end

      it "records no hang while the pane waits on a person, shows a shell or has a failed turn" do
        begin_held(code)
        hung("waiting")
        expect(swept).to include("reason" => "held")
        hung("idle", "kind" => "shell", "idle_seconds" => 60)
        expect(swept).to include("reason" => "held")
        hung("working", "turn_failed" => true)
        expect(swept).to include("reason" => "held")

        expect(run).not_to have_key("hung_panes")
        expect(alerted).to be_empty
      end

      it "writes nothing on a dry run" do
        begin_held(code)
        hung
        before = run

        expect(swept(dry_run: true)).to include("outcome" => "dry_run", "cause" => "turn_stuck", "action" => "record")
        expect(run).to eq(before)
      end

      it "says the run stalled in the alert, not that the turn ended" do
        texts = []
        alerts = Workspace::WorkflowAlerts.new(alert_config: instance_double(Workspace::AlertConfig, for_workspace: {notify: "notify-me", workflow: %w[stalled]}),
          spawner: ->(_argv, env, _log) { texts << env["WORKSPACE_ALERT_TEXT"] }, clock: -> { now.first })
        begin_held(code)
        before = alerts.marks(run)
        hung
        swept

        alerts.fire(before, run)

        expect(texts).to eq(["app.worktree-x: workflow run wr_1 has stalled at build"])
      end
    end
  end

  it "records nothing for a turn that ended as a hold between the read of the pane and the change" do
    begin_run(flow(produces: true))
    hung
    panes.on_row = -> {
      panes.on_row = nil
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
    }

    expect(swept).to include("outcome" => "nothing", "reason" => "moved_on")

    expect(run["reason"]).to include("code" => "turn_ended_incomplete")
    expect(run).not_to have_key("hung_panes")
    expect(alerted).to be_empty
  end

  it "fails a step held on turn_ended_incomplete past its timeout, ahead of its hang" do
    begin_held("turn_ended_incomplete", timeout: "1h", on_timeout: "fail")
    advance(3700)
    hung

    expect(swept).to include("outcome" => "timed_out", "cause" => "timed_out")

    expect(attempts.first).to include("outcome" => "failed", "code" => "step_timed_out")
    expect(stalls).to be_empty
    expect(pressed).to be_empty
  end

  it "records the hang of a step held on turn_ended_background past its timeout, which that hold is not failed for" do
    begin_held("turn_ended_background", timeout: "1h", on_timeout: "fail")
    advance(3700)
    hung

    expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck")

    expect(attempts.first).not_to have_key("ended_at")
    expect(pressed).to be_empty
  end

  it "goes on naming the hang, with no second alert, once the hold for background tasks ran out" do
    begin_held("turn_ended_background")
    hung
    swept
    advance(91 * 60)
    tick
    expect(run["reason"]).to include("code" => "turn_ended_incomplete")

    expect(swept).to include("reason" => "already_recorded", "cause" => "turn_stuck")
    expect(alerted).to eq(["turn_stuck"])
  end

  describe "a step whose line was not typed" do
    %w[working done idle].each do |state|
      it "leaves the hang standing over many sweeps and ticks when a new daemon reads the pane #{state}" do
        begin_undelivered
        record_then_replace(state, idle: 700)

        4.times do
          advance(1000)
          expect(swept).to include("outcome" => "nothing", "reason" => "already_recorded", "cause" => "turn_stuck")
          tick
        end

        expect(run["hung_panes"]).to have_key("%5")
        expect(recoveries).to be_empty
        expect(attempts.size).to eq(1)
        expect(panes.kicks.size).to eq(1)
      end
    end

    {"waiting" => 0, "due" => 61}.each do |standing, seconds|
      it "records and alerts a hung /clear (clear_not_confirmed) whose retry is #{standing}, typing nothing" do
        begin_undelivered("clear_not_confirmed")
        advance(seconds)
        hung
        expect(Workspace::WorkflowEngine.redelivery(run, now.first)).to include(state: standing.to_sym)

        expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck", "attempt" => 1)
        tick

        expect(run["hung_panes"]["%5"]).to include("step" => "build", "attempt" => 1)
        expect(alerted).to eq(["turn_stuck"])
        expect(panes.kicks.size).to eq(1)
      end
    end

    it "records and alerts a hung /clear (clear_not_confirmed) whose retries are exhausted" do
      begin_undelivered("clear_not_confirmed", redeliver: 1)
      advance(61)
      row("idle", idle: 60)
      expect(swept).to include("reason" => "not_delivered", "action" => "redeliver")
      hung
      expect(Workspace::WorkflowEngine.redelivery(run, now.first)).to include(state: :exhausted)

      expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck", "attempt" => 2)
      expect(alerted).to include("turn_stuck")
      expect(panes.kicks.size).to eq(2)
    end

    {"an error never retried (not_delivered)" => ["not_delivered", {}], "redeliver: 0" => ["pane_busy", {redeliver: 0}]}.each do |name, (code, options)|
      it "records and alerts a step with #{name}" do
        begin_undelivered(code, **options)
        hung
        expect(Workspace::WorkflowEngine.redelivery(run, now.first)).to be_nil

        expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck")
        expect(swept["message"]).to include("nothing is typed for step build", "uses up an attempt")
        expect(alerted.count("turn_stuck")).to eq(1)
      end
    end

    it "types nothing into a marked pane whose row reads settled" do
      begin_undelivered
      advance(61)
      hung("done", "idle_seconds" => 60)

      swept
      tick

      expect(panes.kicks.size).to eq(1)
      expect(pressed).to be_empty
    end

    it "records no hang while the pane waits on a person, whose answer Escape would give, and types nothing" do
      begin_undelivered
      advance(61)
      hung("waiting")

      expect(swept).to include("outcome" => "nothing", "reason" => "pane_busy")

      expect(run).not_to have_key("hung_panes")
      expect(panes.kicks.size).to eq(1)
    end

    it "types the line again in the pass that finds the hang cleared" do
      begin_undelivered
      record_then_replace
      moved("idle", idle: 30, ago: 5)
      panes.kick_result = {ok: true}

      expect(swept).to include("outcome" => "redelivered", "cause" => "undelivered")

      expect(recoveries.size).to eq(1)
      expect(run).not_to have_key("hung_panes")
      expect(panes.kicks.size).to eq(2)
    end

    it "still starts a stopped daemon's pass over, and notes a gone pane, with a hang on the record" do
      begin_undelivered
      record_then_replace
      panes.daemon = false
      expect(swept).to include("outcome" => "respawned", "cause" => "daemon_down")
      panes.stale << "wr_1"
      expect(swept).to include("outcome" => "recorded", "cause" => "pane_gone")
      expect(panes.kicks.size).to eq(1)
    end
  end

  describe "a run that changes between the read of the pane and the change" do
    # Runs the block once, as the pane is read.
    def while_read(&block)
      panes.on_row = -> {
        panes.on_row = nil
        block.call
      }
    end

    def expect_nothing_recorded
      expect(run).not_to have_key("hung_panes")
      expect(stalls).to be_empty
      expect(alerted).to be_empty
    end

    it "records and alerts nothing for a turn that ended at a gate" do
      begin_run(flow(gate: true))
      hung
      while_read { engine.turn_ended("wr_1", actor: "agent", pane: "%5") }

      expect(swept).to include("outcome" => "nothing", "reason" => "moved_on")

      expect(run["steps"]["build"]["gate"]).to include("state" => "waiting")
      expect_nothing_recorded
    end

    it "records and alerts nothing for a run a person paused, and does not fail its step past the timeout" do
      begin_run(flow(timeout: "1h", on_timeout: "fail"))
      advance(3700)
      hung("done", "idle_seconds" => 7)
      while_read { engine.pause("wr_1", actor: "person") }

      expect(swept).to include("outcome" => "nothing", "reason" => "moved_on")

      expect(attempts.first).not_to have_key("ended_at")
      expect_nothing_recorded
    end

    it "ends the look at a busy run, leaving a due timeout to the next pass" do
      begin_run(flow(timeout: "1h", on_timeout: "fail"))
      advance(3700)
      hung("done", "idle_seconds" => 7)
      allow(engine).to receive(:note_hung_pane).and_return(:busy)

      expect(swept).to include("outcome" => "nothing", "reason" => "busy", "cause" => "turn_stuck")

      expect(attempts.first).not_to have_key("ended_at")
    end

    it "stops at a moved_on row when the undelivered step was resumed as its hang cleared, typing nothing more" do
      begin_undelivered
      record_then_replace
      moved("idle", idle: 30, ago: 5)
      while_read { engine.resume("wr_1", actor: "person") }

      expect(swept).to include("outcome" => "nothing", "reason" => "moved_on")

      expect(attempts.size).to eq(2)
      expect(panes.kicks.size).to eq(2)
    end

    it "stops at a moved_on row when the same attempt reads another state after its hang cleared" do
      begin_run
      record_then_replace
      moved
      while_read { edit_run(store, "wr_1") { |stored| stored["steps"]["build"]["state"] = "checking" } }

      expect(swept).to include("outcome" => "nothing", "reason" => "moved_on")
      expect(recoveries.size).to eq(1)
    end
  end

  describe "a resume parked on another pane than the step's own" do
    before do
      begin_run
      panes.rows.clear
    end

    def park = engine.park("wr_1", actor: "person", from: "verify", pane: "%9")

    def marks = run["sweep"]

    it "recovers the stall when the parked pane's hang ends, and writes a second hang there with no second alert" do
      park
      hung(pane: "%9")
      expect(swept).to include("outcome" => "recorded")
      advance(60)
      row("working", :pane => "%9", "unstuck_at" => at)
      swept
      expect(marks["recovered"]).to have_key("turn_stuck")
      expect(recoveries).to contain_exactly(include("pane" => "%9"))

      advance(1900)
      hung(pane: "%9")
      expect(swept).to include("outcome" => "recorded")
      expect(swept).to include("reason" => "already_recorded")

      expect(stalls.map { |each| each["pane"] }).to eq(%w[%9 %9])
      expect(alerted).to eq(["turn_stuck"])
    end

    it "writes and alerts a hang in the parked pane after one in the step's own, in the same attempt" do
      hung
      swept
      park
      advance(60)
      hung(pane: "%9")

      expect(swept).to include("outcome" => "recorded", "attempt" => 1)
      expect(swept).to include("reason" => "already_recorded")

      expect(run["hung_panes"].keys).to eq(%w[%5 %9])
      expect(stalls.map { |each| each.values_at("pane", "attempt") }).to eq([["%5", 1], ["%9", 1]])
      expect(alerted).to eq(%w[turn_stuck turn_stuck])

      advance(60)
      row("working", :pane => "%9", "unstuck_at" => at)
      swept
      expect(run["hung_panes"].keys).to eq(["%5"])
      expect(marks["recovered"]).not_to have_key("turn_stuck")
      expect(alerted.size).to eq(2)
    end
  end

  it "records a hang in the pane a parked resume waits on" do
    begin_run
    engine.park("wr_1", actor: "person", from: "verify")
    hung

    expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck")
    expect(run["hung_panes"]).to have_key("%5")
  end

  # Each starts another attempt in the pane that is still hung, whose line is refused.
  describe "another attempt in a pane whose hang stands after the daemon was replaced" do
    def expect_hang_to_stand(step, attempt)
      expect(run["reason"]["details"]).to include("error" => "pane_busy", "step" => step)
      expect(run["steps"][step]["attempts"].last["n"]).to eq(attempt)
      typed = panes.kicks.size
      3.times do
        advance(1000)
        expect(swept).to include("outcome" => "nothing", "reason" => "already_recorded", "cause" => "turn_stuck", "step" => step)
        tick
      end
      expect(panes.kicks.size).to eq(typed)
      expect(run["hung_panes"]).to have_key("%5")
      expect(stalls.size).to eq(1)
      expect(recoveries).to be_empty
      expect(alerted.count("turn_stuck")).to eq(1)
    end

    def expect_typed_again_once_moved(step, attempt)
      moved("idle", idle: 30, ago: 5)
      panes.kick_result = {ok: true}

      expect(swept).to include("outcome" => "redelivered", "step" => step)

      expect(run).not_to have_key("hung_panes")
      expect(recoveries).to contain_exactly(include("action" => "unstuck", "pane" => "%5", "step" => step, "attempt" => attempt))
      expect(run["steps"][step]["state"]).to eq("running")
    end

    it "keeps the hang after a plain resume of the undelivered step" do
      begin_undelivered
      record_then_replace

      engine.resume("wr_1", actor: "person")

      expect_hang_to_stand("build", 2)
      expect_typed_again_once_moved("build", 2)
    end

    it "keeps the hang after a resume --from another step in the same pane" do
      begin_undelivered
      record_then_replace

      engine.resume("wr_1", actor: "person", from: "verify")

      expect_hang_to_stand("verify", 1)
      expect_typed_again_once_moved("verify", 1)
    end

    it "keeps the hang after a step timeout whose on_fail starts a new attempt" do
      begin_run
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
      expect(run["current"]).to eq("verify")
      record_then_replace("done", idle: 700)
      advance(3700)
      panes.kick_result = busy

      expect(swept).to include("outcome" => "timed_out")

      expect_hang_to_stand("build", 2)
      expect_typed_again_once_moved("build", 2)
    end

    it "stalls and alerts the new attempt once more while the daemon marks the pane, keeping the record's since" do
      begin_undelivered
      hung
      since = at
      swept
      advance(60)
      engine.resume("wr_1", actor: "person")

      expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck", "attempt" => 2)
      expect(swept).to include("reason" => "already_recorded")

      expect(run["hung_panes"]["%5"]).to include("since" => since, "attempt" => 1)
      expect(stalls.map { |each| each["attempt"] }).to eq([1, 2])
      expect(alerted.count("turn_stuck")).to eq(2)
    end
  end

  describe "a fan_out group" do
    def group(mode)
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
        steps:
          checks:
            checkout: shared
            execution_mode: #{mode}
            fan_out:
              lint:
                prompt: Do lint.
                produces: [lint.md]
              test:
                prompt: Do test.
                produces: [test.md]
      YAML
    end

    it "keeps a record for each of two siblings hung in two panes, and clears each on its own" do
      begin_run(group("process_separation"))
      lint, test = %w[lint test].map { |id| run["steps"][id]["pane"] }
      expect(lint).not_to eq(test)
      hung(pane: lint)
      hung(pane: test)

      rows = sweep.call

      expect(rows.map { |each| [each["step"], each["outcome"], each["cause"]] }).to contain_exactly(%w[lint recorded turn_stuck], %w[test recorded turn_stuck])
      expect(run["hung_panes"].transform_values { |each| each["step"] }).to eq(lint => "lint", test => "test")

      advance(60)
      row("working", :pane => lint, "unstuck_at" => at)
      sweep.call

      expect(run["hung_panes"].keys).to eq([test])
      expect(recoveries).to contain_exactly(include("step" => "lint", "pane" => lint))
      expect(run["steps"]["test"]["sweep"]["recovered"]).not_to have_key("turn_stuck")
    end

    it "writes a second hang for a sibling that shares the pane when the other's is on the record already" do
      begin_run(group("subagents"))
      hung
      sweep.call
      advance(4000)
      hung
      shown = panes.rows["%5"]
      engine.note_hung_pane("wr_1", actor: "sweep", step: "lint", attempt: 1, pane: "%5", since: shown["turn_stuck_since"], unstuck_at: shown["unstuck_at"])

      rows = sweep.call

      expect(rows.map { |each| each.values_at("step", "outcome", "reason") }).to contain_exactly(["lint", "nothing", "already_recorded"], ["test", "recorded", nil])
      expect(stalls.map { |each| each["step"] }).to contain_exactly("lint", "test", "lint", "test")
      expect(recoveries.size).to eq(1)
    end

    it "keeps one record for siblings that share the run's pane, and ends it for both with one step_recovered" do
      begin_run(group("subagents"))
      hung
      2.times { sweep.call }
      expect(run["hung_panes"].keys).to eq(["%5"])
      expect(stalls.map { |each| each["step"] }).to contain_exactly("lint", "test")

      advance(60)
      moved
      sweep.call

      expect(run).not_to have_key("hung_panes")
      expect(recoveries.size).to eq(1)
      expect(%w[lint test].map { |id| run["steps"][id]["sweep"]["recovered"].keys }).to all(eq(["turn_stuck"]))
    end
  end

  describe "with workflows.turn_stuck set to interrupt" do
    let(:mode) { "interrupt" }

    # The current attempt's own claim.
    def mark = Workspace::WorkflowEngine.sweep_marks(run)["turn_interrupt"]

    # Sweeps +times+ more, five minutes apart, the daemon marking the pane all along.
    def sweep_on(times = 4)
      Array.new(times) do
        advance(300)
        swept
      end
    end

    def refuse(code, **extra) = reply[0] = {"ok" => false, "error" => code, "message" => "why; nothing was pressed"}.merge(extra.transform_keys(&:to_s))

    it "asks the daemon once for the attempt over many sweeps, having written the claim and the hang first" do
      begin_run
      hung
      since = at
      before = nil
      reply[0] = -> {
        before = [mark, run["hung_panes"], stalls.size]
        {"ok" => true, "keys" => ["Escape"]}
      }

      first = swept
      later = sweep_on

      expect(first).to include("outcome" => "interrupted", "reason" => nil, "cause" => "turn_stuck", "action" => "interrupt", "attempt" => 1)
      expect(first["message"]).to include("Its interrupt key was pressed once. If the agent stays hung, try Escape in that pane")
      expect(asked).to eq([["app.worktree-x", {"type" => "interrupt_turn", "pane_id" => "%5", "run_id" => "wr_1"}, 30]])
      expect(before).to match([include("state" => "sent"), {"%5" => include("since" => since)}, 1])
      expect(stalls).to contain_exactly(include("pane" => "%5", "since" => since, "last_event_at" => at(Time.iso8601(since) - 1800)))
      expect(later).to all(include("outcome" => "nothing", "reason" => "already_recorded", "cause" => "turn_stuck"))
      expect(later.last["message"]).to include("This attempt's one interrupt was used already")
      expect(alerted).to eq(["turn_stuck"])
      expect(pressed).to be_empty
    end

    %w[turn_ended_background turn_ended_incomplete].each do |code|
      it "asks the daemon once for a step held on #{code}, and leaves it held once the press worked" do
        begin_held(code)
        hung

        expect(swept).to include("outcome" => "interrupted", "cause" => "turn_stuck", "action" => "interrupt", "attempt" => 1)
        expect(sweep_on).to all(include("reason" => "already_recorded"))
        expect(asked.map { |each| each[1]["pane_id"] }).to eq(["%5"])
        expect(mark).to include("state" => "sent")

        moved("idle", idle: 30, ago: 20)
        expect(swept).to include("reason" => "held")
        expect(recoveries.size).to eq(1)
        expect(pressed).to be_empty
      end

      it "asks nothing for a step held on #{code} with no hang, or while its pane waits on a person, shows a shell or has a failed turn" do
        begin_held(code)
        row("working", idle: 5000)
        swept
        hung("waiting")
        swept
        hung("idle", "kind" => "shell", "idle_seconds" => 60)
        swept
        hung("working", "turn_failed" => true)
        swept

        expect(asked).to be_empty
        expect(mark).to be_nil
      end

      it "presses nothing when the hold on #{code} gave way to a stop for a person before the claim" do
        begin_held(code)
        hung
        stopping = ->(_run) {
          edit_run(store, "wr_1") { |stored| stored["reason"] = {"code" => "failed_check", "details" => {}} }
          nil
        }

        expect(swept(allow: stopping)).to include("outcome" => "recorded", "reason" => nil)
        expect(asked).to be_empty
        expect(mark).to be_nil
      end
    end

    it "asks nothing for a step held on turn_ended_incomplete that its timeout fails" do
      begin_held("turn_ended_incomplete", timeout: "1h", on_timeout: "fail")
      advance(3700)
      hung

      expect(swept).to include("outcome" => "timed_out")
      expect(asked).to be_empty
    end

    it "leaves the hang recorded and the step undecided after a press that changes nothing" do
      begin_run
      hung("done", "idle_seconds" => 700)

      swept
      sweep_on

      expect(asked.size).to eq(1)
      expect(run["hung_panes"]).to have_key("%5")
      expect(recoveries).to be_empty
      expect(attempts.first).not_to have_key("ended_at")
    end

    it "decides the running step as interrupted once the press worked, with no check of its files when it names none" do
      begin_run
      hung
      swept
      advance(60)
      moved("idle", idle: 30, ago: 20)

      expect(swept).to include("outcome" => "evaluated", "cause" => "interrupted")

      expect(recoveries).to contain_exactly(include("action" => "unstuck", "pane" => "%5"))
      expect(run["steps"]["build"]["state"]).to eq("passed")
    end

    it "presses no second time for a second hang in the attempt, also after a new daemon marks the pane" do
      begin_run
      hung
      swept
      advance(60)
      moved
      swept
      advance(1900)
      new_daemon
      swept
      hung

      expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck")
      sweep_on(2)

      expect(stalls.size).to eq(2)
      expect(asked.size).to eq(1)
    end

    it "never asks for a hang that only stands, and asks once the new daemon marks the pane itself" do
      reply[0] = -> { raise "asked too early" }
      begin_run
      engine.note_hung_pane("wr_1", actor: "sweep", step: "build", attempt: 1, pane: "%5", since: at)
      advance(60)
      new_daemon("done", idle: 700)
      sweep_on
      expect(asked).to be_empty

      reply[0] = {"ok" => true}
      row("working", "turn_stuck" => true, "turn_stuck_since" => at)
      expect(swept).to include("outcome" => "interrupted")
      expect(asked.size).to eq(1)
    end

    it "says what it would do on a dry run, and writes and asks nothing" do
      begin_run
      hung
      before = run

      expect(swept(dry_run: true)).to include("outcome" => "dry_run", "cause" => "turn_stuck", "action" => "interrupt")

      expect(run).to eq(before)
      expect(asked).to be_empty
    end

    it "asks nothing for a run the caller may not move, and says why" do
      begin_run
      hung

      expect(swept(allow: ->(_run) { "this is the run's own pane" })).to include("outcome" => "recorded", "reason" => "refused", "message" => include("Nothing was pressed (this is the run's own pane)"))

      expect(asked).to be_empty
      expect(mark).to be_nil
      expect(swept).to include("outcome" => "interrupted")
    end

    it "asks nothing for an agent with no interrupt key" do
      begin_run
      hung("working", "kind" => "mystery")

      expect(swept).to include("outcome" => "recorded", "reason" => "no_interrupt_key", "message" => include("no interrupt key for mystery"))
      expect(asked).to be_empty
      expect(mark).to be_nil
    end

    {"turn_not_stuck" => {}, "restart_in_progress" => {}, "run_unbound" => {}, "pane_waiting" => {}, "usage" => {}, "not_delivered" => {keys_sent: 0}}.each do |code, extra|
      it "leaves the attempt free after a #{code} refusal, so the next sweep asks again" do
        begin_run
        hung
        refuse(code, **extra)

        expect(swept).to include("outcome" => "recorded", "reason" => "interrupt_refused", "message" => include("Nothing was pressed (#{code}: why), and the next pass asks again"))
        expect(mark).to be_nil
        expect(sweep_on(1)).to all(include("outcome" => "nothing", "reason" => "interrupt_refused"))

        reply[0] = {"ok" => true}
        expect(sweep_on(3).map { |each| each["outcome"] }).to eq(%w[interrupted nothing nothing])
        expect(asked.size).to eq(3)
        expect(stalls.size).to eq(1)
        expect(alerted).to eq(["turn_stuck"])
      end
    end

    it "takes a daemon from before the message as a refusal, and says to restart it" do
      begin_run
      hung
      reply[0] = {"ok" => false, "error" => "unknown_type"}

      expect(swept).to include("reason" => "interrupt_refused", "message" => include("restart it with `workspace daemon restart app.worktree-x`"))
      expect(mark).to be_nil
    end

    unavailable = ->(reason) { -> { raise Workspace::AgentSnapshotClient::Unavailable.new("It did not answer.\nmore", reason: reason) } }
    {"no reply in time" => unavailable.call(:timeout), "no daemon on the socket" => unavailable.call(:no_daemon),
     "a closed connection" => -> { raise Workspace::Error, "closed" }, "a reply that can't be read" => nil, "a reply of another shape" => {"ok" => false},
     "internal_error" => {"ok" => false, "error" => "internal_error", "message" => "boom"},
     "not_delivered after a key" => {"ok" => false, "error" => "not_delivered", "keys_sent" => 1},
     "not_delivered with no count" => {"ok" => false, "error" => "not_delivered"}}.each do |name, answer|
      it "never asks again for the attempt after #{name}, since the key may have been pressed" do
        begin_run
        hung
        reply[0] = answer

        expect(swept).to include("outcome" => "recorded", "reason" => "interrupt_unconfirmed", "message" => include("did not say whether it did", "not asked again for this attempt"))
        reply[0] = {"ok" => true}
        expect(sweep_on).to all(include("reason" => "already_recorded"))

        expect(asked.size).to eq(1)
        expect(mark).to include("state" => "sent")
      end
    end

    it "never asks again when the sweep died between the claim and the answer" do
      begin_run
      hung
      reply[0] = -> { raise Interrupt }
      expect { sweep.call }.to raise_error(Interrupt)
      reply[0] = {"ok" => true}

      sweep_on

      expect(asked.size).to eq(1)
    end

    it "presses nothing when the run moved on between the record and the claim" do
      begin_run
      hung
      pausing = ->(_run) {
        engine.pause("wr_1", actor: "person")
        nil
      }

      expect(swept(allow: pausing)).to include("outcome" => "recorded", "reason" => nil)
      expect(mark).to be_nil
      expect(asked).to be_empty
    end

    %w[pane_busy clear_not_confirmed].each do |code|
      it "asks once for an undelivered step (#{code}), whose line is typed again once the press worked" do
        begin_undelivered(code)
        hung
        expect(swept).to include("outcome" => "interrupted", "cause" => "turn_stuck")
        sweep_on
        expect(asked.map { |each| each[1]["pane_id"] }).to eq(["%5"])
        expect(panes.kicks.size).to eq(1)

        moved("idle", idle: 30, ago: 5)
        panes.kick_result = {ok: true}
        expect(swept).to include("outcome" => "redelivered")
        expect(mark).to be_nil
      end
    end

    it "presses once for the new attempt a resume starts in the pane that is still hung" do
      begin_undelivered
      hung
      swept
      engine.resume("wr_1", actor: "person")

      expect(swept).to include("outcome" => "interrupted", "attempt" => 2)
      sweep_on

      expect(asked.size).to eq(2)
    end

    it "presses once for the attempt, not once for each pane it waits on" do
      begin_run
      hung
      swept
      engine.park("wr_1", actor: "person", from: "verify", pane: "%9")
      advance(60)
      hung(pane: "%9")

      expect(swept).to include("outcome" => "recorded", "attempt" => 1, "message" => include("one interrupt was used already"))
      sweep_on

      expect(run["hung_panes"].keys).to eq(%w[%5 %9])
      expect(asked.size).to eq(1)
    end

    it "says a live park is carried out by itself, and names the resume only past the park's limit" do
      begin_run
      engine.park("wr_1", actor: "person", from: "verify")
      hung
      live = swept["message"]

      expect(live).to include("so nothing is typed for step build", Workspace::WorkflowStatus::PARKED_HUNG_FIX.sub("Try", "try"))
      expect(live).not_to include("workflow resume", "uses up an attempt")

      advance(7 * 86_400)
      expect(swept["message"]).to include(Workspace::WorkflowStatus::HUNG_FIX.sub("Try", "try"), "workspace workflow resume wr_1", "uses up an attempt")
    end

    it "asks once for a resume parked in the step's own pane" do
      begin_run
      engine.park("wr_1", actor: "person", from: "verify")
      hung

      expect(swept).to include("outcome" => "interrupted")
      sweep_on

      expect(asked.map { |each| each[1]["pane_id"] }).to eq(["%5"])
    end

    it "tells about a hang in a pane a resume is parked on that is not bound to the step, and never asks" do
      begin_run
      panes.rows.clear
      engine.park("wr_1", actor: "person", from: "verify", pane: "%9")
      hung(pane: "%9")

      expect(swept(dry_run: true)).to include("outcome" => "dry_run", "action" => "record")
      rows = [swept, *sweep_on]

      expect(rows.first).to include("outcome" => "recorded", "reason" => nil)
      expect(rows.drop(1)).to all(include("outcome" => "nothing", "reason" => "already_recorded"))
      expect(rows.map { |each| each["message"] }).to all(include("Nothing was pressed, since that pane is not bound to this step: try Escape in that pane"))
      expect(rows.map { |each| each["message"] }.join).not_to include("asks again")
      expect(asked).to be_empty
      expect(mark).to be_nil
    end

    it "asks once, for the sibling whose own pane it is, when a resume of the group is parked there" do
      begin_run(fan_out_group("process_separation"))
      expect(%w[lint test].map { |id| run["steps"][id]["pane"] }).to eq(%w[%5 %101])
      engine.park("wr_1", actor: "person", pane: "%5")
      hung
      row("working", pane: "%101")

      rows = sweep.call
      expect(rows.map { |each| each.values_at("step", "outcome") }).to contain_exactly(%w[lint interrupted], %w[test recorded])
      advance(300)
      sweep.call

      expect(asked.map { |each| each[1]["pane_id"] }).to eq(["%5"])
      expect(run["steps"].transform_values { |step| step.dig("sweep", "turn_interrupt", "state") }).to include("lint" => "sent", "test" => nil)
    end

    # The sweep that claimed a limit's press died before it confirmed, so the key may have gone out.
    {"timed_out" => "interrupt", "run_timed_out" => "run_interrupt", "budget_spent" => "budget_interrupt"}.each do |cause, key|
      it "asks nothing after a sweep died in a #{cause} press, however long ago" do
        begin_run
        engine.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 1, timeout: 1, cause: cause)
        expect(run["sweep"][key]).to include("state" => "pending")
        advance(7200)
        hung

        expect([swept, *sweep_on]).to all(include("cause" => "turn_stuck", "message" => include("one interrupt was used already")))

        expect(asked).to be_empty
      end
    end

    it "lets no limit press after a sweep died as it asked the daemon, however long ago" do
      begin_run(flow(timeout: "1h", on_timeout: "interrupt", top: "timeout: 1h\ntimeout_action: interrupt\nbudget: {tokens: 1000, action: interrupt}"))
      hung
      reply[0] = -> { raise Interrupt }
      expect { sweep.call }.to raise_error(Interrupt)
      advance(7200)
      allow(live).to receive(:reading).and_return(2000)

      expect(swept).to include("outcome" => "nothing", "reason" => "already_interrupted", "cause" => "timed_out")
      expect(Workspace::WorkflowTransitions::INTERRUPT_MARK_KEYS.keys.map { |cause| engine.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 1, timeout: 1, cause: cause) }).to all(eq(:repeat))

      expect(pressed).to be_empty
      expect(asked.size).to eq(1)
    end

    it "asks nothing after a timeout's press in the attempt" do
      begin_run(flow(timeout: "1h", on_timeout: "interrupt"))
      advance(3700)
      row("working")
      expect(swept).to include("outcome" => "interrupted", "cause" => "timed_out")
      hung("done", "idle_seconds" => 7)

      expect(swept).to include("outcome" => "recorded", "cause" => "turn_stuck", "message" => include("one interrupt was used already"))
      sweep_on

      expect(asked).to be_empty
      expect(pressed.size).to eq(1)
    end

    it "lets a limit that is due press a working row itself, in place of the daemon" do
      begin_run(flow(timeout: "1h", on_timeout: "interrupt"))
      advance(3700)
      hung

      expect(swept).to include("outcome" => "interrupted", "cause" => "timed_out")
      sweep_on

      expect(pressed.size).to eq(1)
      expect(asked).to be_empty
    end

    it "asks for a marked done row that a due interrupt limit would not press" do
      begin_run(flow(timeout: "1h", on_timeout: "interrupt"))
      advance(3700)
      hung("done", "idle_seconds" => 7)

      expect(swept).to include("outcome" => "interrupted", "cause" => "turn_stuck")
      expect(asked.size).to eq(1)
      expect(pressed).to be_empty
    end

    it "asks nothing for a step that its timeout fails" do
      begin_run(flow(timeout: "1h", on_timeout: "fail"))
      advance(3700)
      hung("done", "idle_seconds" => 7)

      expect(swept).to include("outcome" => "timed_out")
      expect(asked).to be_empty
    end

    it "fails the step at its timeout after a spent press, with no second one" do
      begin_run(flow(timeout: "1h", on_timeout: "fail"))
      hung
      swept
      advance(3700)

      expect(swept).to include("outcome" => "timed_out", "cause" => "timed_out")
      expect(asked.size).to eq(1)
      expect(pressed).to be_empty
    end

    # One press serves every cause, so the budget gets none and writes no `budget_interrupt` on the attempt, as after a
    # timeout's press.
    it "counts as the budget's press too, when the budget runs out later in the attempt" do
      begin_run(flow(top: "budget: {tokens: 1000, action: interrupt}"))
      hung
      swept
      allow(live).to receive(:reading).and_return(2000)

      expect(swept).to include("outcome" => "nothing", "reason" => "already_interrupted", "cause" => "budget_spent")
      expect(pressed).to be_empty
      expect(attempts.first).not_to have_key("budget_interrupt")
    end

    it "asks nothing for siblings that run as sub-agents of the run's own pane" do
      begin_run(fan_out_group("subagents"))
      hung

      rows = Array.new(3) { sweep.call }.flatten

      expect(rows.size).to eq(6)
      expect(rows).to all(include("cause" => "turn_stuck", "message" => include("the group's subagent steps share that pane")))
      expect(asked).to be_empty
    end

    it "asks nothing for a step in review" do
      begin_run
      edit_run(store, "wr_1") { |stored| stored["steps"]["build"]["state"] = "reviewing" }
      hung

      sweep.call

      expect(asked).to be_empty
    end

    def fan_out_group(mode)
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
        steps:
          checks:
            checkout: shared
            execution_mode: #{mode}
            fan_out:
              lint:
                prompt: Do lint.
                produces: [lint.md]
              test:
                prompt: Do test.
                produces: [test.md]
      YAML
    end
  end
end
