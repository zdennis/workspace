require "spec_helper"
require "tmpdir"
require "stringio"

RSpec.describe Workspace::WorkflowSweep do
  around do |example|
    Dir.mktmpdir("wf-sweep") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  after { |example| EventKeysCheck.verify!(runs_dir, archive_dir) unless example.metadata[:raw_events] }

  let(:worktree) { File.join(@dir, "app") }
  let(:runs_dir) { File.join(@dir, "state", ".workflows", "runs") }
  let(:archive_dir) { File.join(@dir, "state", ".workflows", "archive") }
  let(:lock_dir) { File.join(@dir, "state", "locks", "ns") }
  let(:now) { [Time.utc(2026, 10, 4, 12, 0, 0)] }
  let(:ids) { %w[wr_1 wr_2] }
  let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }, id_generator: -> { ids.shift }) }
  let(:liveness) { RunFileLiveness.new(runs_dir) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace) }
  let(:resources) { Interceptable.subclass(Workspace::RunResources, :acquire).new(lock_namespace: lock_namespace, lock_holder: liveness, wall_clock: -> { now.first.to_i }) }
  let(:panes) { FakeWorkflowPanes.new }
  let(:composer) { FakeStepComposer.new }
  let(:commands_config) { instance_double(Workspace::CommandsConfig, for_project: {test: "true", lint: nil}) }
  let(:lineage) { instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")) }
  let(:git) { Workspace::Git.new(output: StringIO.new, input: StringIO.new) }
  let(:guard) { instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40) }
  let(:notes) { instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")}) }
  let(:gate_note) { Workspace::WorkflowGateNote.new(notes: notes) }
  let(:engine) do
    Workspace.build_workflow_engine(store: store, resources: resources, composer: composer, panes: panes,
      checker: ->(**) { {exit_code: 0, timed_out: false} }, commands_config: commands_config, lineage: lineage, git: git, guard: guard,
      excludes: Workspace::GitExclude.new(git: git), gate_note: gate_note, clock: -> { now.first })
  end
  let(:pressed) { [] }
  let(:interrupt_error) { [nil] }
  let(:interrupter) do
    lambda do |workspace, pane, keys|
      raise interrupt_error.first if interrupt_error.first
      pressed << [workspace, pane, keys]
    end
  end
  # The sweep with its review rows over the same parts (+orphans+, +holder_alive+ as build_cli gives them).
  def sweep_with(orphans: nil, holder_alive: nil, default_stall: -> {}, permission_wait_limit: -> {})
    reviews = Workspace::WorkflowReviewSweep.new(engine: engine, panes: panes, interrupter: interrupter, orphans: orphans,
      holder_alive: holder_alive, clock: -> { now.first })
    described_class.new(store: store, engine: engine, panes: panes, interrupter: interrupter, reviews: reviews, default_stall: default_stall,
      permission_wait_limit: permission_wait_limit, clock: -> { now.first })
  end

  subject(:sweep) { sweep_with }

  before do
    FileUtils.mkdir_p(worktree)
    RepoTemplate.copy(:workflow_engine_app, to: worktree) do |root|
      system("git", "-C", root, "init", "-q", "-b", "feature/x", exception: true)
      system("git", "-C", root, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "maintenance.auto=false", "-c", "gc.auto=0", "commit", "-q", "--allow-empty", "-m", "start", exception: true)
    end
    allow(lock_namespace).to receive(:resolve).with(cwd: worktree).and_return(key: "ns", display: "app", dir: lock_dir)
  end

  def flow(stall: "20m", timeout: "1h", on_timeout: "warn", on_fail: nil, run_timeout: nil, run_action: nil)
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
      #{"stall: #{stall}" if stall}
      #{"timeout: #{run_timeout}" if run_timeout}
      #{"timeout_action: #{run_action}" if run_action}
      redeliver: 3
      steps:
        build:
          prompt: Build it.
          produces: [out.md]
          context: continue
          #{"timeout: #{timeout}" if timeout}
          on_timeout: #{on_timeout}
          #{"on_fail: {goto: build, max: 1, context: continue}" if on_fail}
        verify:
          prompt: Verify it.
          context: continue
    YAML
  end

  def looping
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "loop", source: "global", path: "/defs/loop.yml")
      steps:
        plan:
          prompt: Plan it.
          context: continue
        build:
          prompt: Build it.
          context: continue
          timeout: 1h
          on_timeout: fail
          on_fail: {goto: plan, max: 1, context: continue}
    YAML
  end

  def begin_run(definition = flow)
    engine.start(actor: "person", definition: definition, workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
  end

  def artifact(name = "out.md", content: "done\n")
    path = File.join(worktree, ".workflow", "wr_1", name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    File.utime(now.first, now.first, path)
  end

  def advance(seconds) = now[0] += seconds

  def pane_shows(state, idle_seconds: 0, kind: "claude")
    panes.rows["%5"] = {"pane_id" => "%5", "kind" => kind, "state" => state, "idle_seconds" => idle_seconds, "state_since" => now.first.utc.iso8601}
  end

  def events(run_id = "wr_1") = File.readlines(store.events_path(run_id)).map { |line| JSON.parse(line) }

  def types(run_id = "wr_1") = events(run_id).map { |each| each["type"] }

  def only_row(rows)
    expect(rows.size).to eq(1)
    rows.first
  end

  describe "a step whose agent ended its turn unseen" do
    before do
      begin_run
      advance(1500)
      pane_shows("idle", idle_seconds: 1500)
    end

    it "decides the step as a turn's end would, and records the stall and the recovery before the step's own events" do
      artifact
      row = only_row(sweep.call)

      expect(row).to include("outcome" => "evaluated", "cause" => "idle_turn_over", "action" => "evaluate", "run_id" => "wr_1", "step" => "build")
      expect(types.last(5)).to eq(%w[step_stalled step_recovered step_passed step_dispatching step_dispatched])
      stalled = events.find { |each| each["type"] == "step_stalled" }
      expect(stalled).to include("step" => "build", "attempt" => 1, "cause" => "idle_turn_over", "idle_for" => 1500)
      expect(events.find { |each| each["type"] == "step_recovered" }).to include("step" => "build", "attempt" => 1, "action" => "evaluated")
      expect(stored_run(store, "wr_1")).to include("current" => "verify", "state" => "running")
    end

    it "does nothing a second time, and writes no second event" do
      artifact
      sweep.call
      before = events

      row = only_row(sweep.call)

      expect(row["outcome"]).to eq("nothing")
      expect(events).to eq(before)
    end

    it "leaves a step whose files are missing held, and a second pass leaves the hold alone" do
      row = only_row(sweep.call)
      expect(row["outcome"]).to eq("evaluated")
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "turn_ended_incomplete")
      before = events
      held = stored_run(store, "wr_1")["reason"]

      second = only_row(sweep.call)

      expect(second).to include("outcome" => "nothing", "reason" => "held")
      expect(events).to eq(before)
      expect(stored_run(store, "wr_1")["reason"]).to eq(held)
    end

    it "treats a file that is there but empty as the same kind of hold (details.invalid), not a failure" do
      artifact(content: "")
      sweep.call

      reason = stored_run(store, "wr_1")["reason"]
      expect(reason).to include("code" => "turn_ended_incomplete")
      expect(reason["details"]["invalid"]).to eq([{"file" => File.join(worktree, ".workflow", "wr_1", "out.md"), "rule" => "empty"}])
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "held")
      expect(stored_run(store, "wr_1")["steps"]["build"]["state"]).to eq("running")
    end

    it "does nothing while the pane has been idle for less than the stall" do
      pane_shows("idle", idle_seconds: 300)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "idle")
      expect(types).not_to include("step_stalled")
    end

    it "does nothing when the definition sets no stall and there is no default" do
      FileUtils.rm_rf(runs_dir)
      ids.replace(%w[wr_1 wr_2])
      now[0] = Time.utc(2026, 10, 4, 12, 0, 0)
      begin_run(flow(stall: nil))
      advance(1500)

      row = only_row(sweep_with(default_stall: -> {}).call)
      expect(row).to include("outcome" => "nothing", "reason" => "idle")
      expect(row["message"]).to include("no default stall")
      expect(types).not_to include("step_stalled")
    end

    describe "the default stall" do
      def start_flow(stall:, idle:)
        FileUtils.rm_rf(runs_dir)
        ids.replace(%w[wr_1 wr_2])
        begin_run(flow(stall: stall))
        advance(1500)
        pane_shows("idle", idle_seconds: idle)
        artifact
      end

      it "decides a step with no stall once the pane has been idle for the default" do
        start_flow(stall: nil, idle: 600)

        row = only_row(sweep_with(default_stall: -> { 600 }).call)

        expect(row).to include("outcome" => "evaluated", "cause" => "idle_turn_over")
        expect(types.last(5)).to start_with("step_stalled", "step_recovered")
        expect(events.find { |each| each["type"] == "step_stalled" }).to include("cause" => "idle_turn_over", "idle_for" => 600)
        expect(events.find { |each| each["type"] == "step_recovered" }).to include("action" => "evaluated")
        expect(stored_run(store, "wr_1")["definition"]).not_to have_key("default_stall")
      end

      it "leaves a step alone one second short of the default" do
        start_flow(stall: nil, idle: 599)

        row = only_row(sweep_with(default_stall: -> { 600 }).call)

        expect(row).to include("outcome" => "nothing", "reason" => "idle")
        expect(row["message"]).to include("default stall (10m)")
        expect(types).not_to include("step_stalled")
      end

      it "lets the definition's stall win over the default" do
        start_flow(stall: "20m", idle: 700)
        sweeper = sweep_with(default_stall: -> { 600 })

        row = only_row(sweeper.call)
        expect(row).to include("outcome" => "nothing", "reason" => "idle")
        expect(row["message"]).to include("definition's stall (20m)")
        expect(types).not_to include("step_stalled")

        pane_shows("idle", idle_seconds: 1200)
        expect(only_row(sweeper.call)).to include("outcome" => "evaluated", "cause" => "idle_turn_over")
      end

      it "asks for the default once for each pass" do
        start_flow(stall: nil, idle: 100)
        calls = 0

        sweep_with(default_stall: -> {
          calls += 1
          600
        }).call

        expect(calls).to eq(1)
      end
    end

    it "does nothing while the agent is working" do
      pane_shows("working", idle_seconds: 2)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "healthy")
    end

    it "does not decide a step the pane asks a person about" do
      pane_shows("waiting", idle_seconds: 2000)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "prompt")
    end

    it "says waiting_permission for a pane that waits on a permission dialog, however long it waits, when no limit is set" do
      pane_shows("waiting", idle_seconds: 2000)
      panes.rows["%5"]["waiting_reason"] = "waiting_permission"
      panes.rows["%5"]["waiting_since"] = (now.first - 90_000).utc.iso8601
      panes.rows["%5"]["waits"] = [{"agent_id" => nil, "permission" => true, "since" => panes.rows["%5"]["waiting_since"]}]

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "waiting_permission")
      expect(row["message"]).to include("has waited 25h 0m", "no limit is set (workflows.permission_wait_limit)")
    end

    it "reports and does not change anything with dry_run" do
      artifact
      before = [stored_run(store, "wr_1"), events]

      row = only_row(sweep.call(dry_run: true))

      expect(row).to include("outcome" => "dry_run", "action" => "evaluate", "cause" => "idle_turn_over")
      expect([stored_run(store, "wr_1"), events]).to eq(before)
    end

    it "leaves the run alone when the caller is its own agent" do
      artifact

      row = only_row(sweep.call(allow: ->(_run) { "this process runs under pane %5" }))

      expect(row).to include("outcome" => "nothing", "reason" => "refused", "message" => "this process runs under pane %5")
      expect(types).not_to include("step_stalled")
    end

    it "does not decide a step again that a resume got to first (the run moved on between the read and the change)" do
      panes.on_row = -> do
        panes.on_row = nil
        engine.resume("wr_1", actor: "person", from: "build")
      end
      artifact

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "moved_on")
      expect(types).not_to include("step_stalled")
      expect(stored_run(store, "wr_1")["steps"]["build"]["attempts"].size).to eq(2)
    end

    it "skips a run another process is changing, and looks at it on the next pass" do
      lock = nil
      panes.on_row = -> do
        lock = File.open(File.join(runs_dir, "wr_1.lock"), File::RDWR | File::CREAT)
        lock.flock(File::LOCK_EX)
        panes.on_row = nil
      end
      artifact

      busy = only_row(sweep.call)
      lock.close
      again = only_row(sweep.call)

      expect(busy).to include("outcome" => "nothing", "reason" => "busy")
      expect(again["outcome"]).to eq("evaluated")
    end
  end

  describe "a step with a live park, or a check running" do
    before do
      begin_run
      advance(1500)
      pane_shows("idle", idle_seconds: 1500)
    end

    it "leaves a live park alone" do
      engine.park("wr_1", actor: "person", turn_over: {"step" => "build", "attempt" => 1})
      before = [stored_run(store, "wr_1"), events]

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "parked")
      expect([stored_run(store, "wr_1"), events]).to eq(before)
    end

    it "leaves a step that is checking alone" do
      definition = Workspace::WorkflowDefinition.parse("stall: 20m\nsteps:\n  build:\n    prompt: B\n    status: {run: \"true\"}\n", id: "chk", source: "global", path: "/d/chk.yml")
      engine.cancel("wr_1", actor: "person")
      FileUtils.mkdir_p(File.join(runs_dir, ".."))
      ids.replace(%w[wr_2])
      checking = Workspace.build_workflow_engine(store: store, resources: resources, composer: composer, panes: panes, checker: ->(**) { {exit_code: 0, timed_out: false} },
        commands_config: commands_config, lineage: lineage, git: git, guard: guard, excludes: Workspace::GitExclude.new(git: git), gate_note: gate_note, clock: -> { now.first })
      checking.start(actor: "person", definition: definition, workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
      edit_run(store, "wr_2") { |run| run["steps"]["build"]["state"] = "checking" }
      advance(1500)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "checking")
    end

    it "leaves a step being reviewed alone, and does not read the author's idle pane as a stall" do
      edit_run(store, "wr_1") { |run| run["steps"]["build"]["state"] = "reviewing" }
      advance(1500)
      before = stored_run(store, "wr_1")

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "reviewing")
      expect(stored_run(store, "wr_1")).to eq(before)
      expect(types).not_to include("step_stalled")
    end

    it "hands a round whose recompute never reported back to tick, and records no stall" do
      edit_run(store, "wr_1") do |run|
        run["steps"]["build"].merge!("state" => "reviewing", "review_rounds" => 1,
          "review" => {"round" => 1, "pane" => "%9", "delivery" => nil, "recompute" => {"started_at" => now.first.utc.iso8601, "try" => 1}})
      end
      advance(Workspace::WorkflowTransitions::DELIVERY_WINDOW - 1)
      expect(only_row(sweep.call(dry_run: true))).to include("outcome" => "nothing", "reason" => "reviewing")
      advance(2)

      expect(only_row(sweep.call(dry_run: true))).to include("outcome" => "dry_run", "cause" => "lost_round", "action" => "judge_again")
      row = only_row(sweep.call)

      expect(row).to include("outcome" => "judged_again", "cause" => "lost_round")
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "review_incomplete")
      expect(types).not_to include("step_stalled")
    end

    it "leaves a lost round alone when allow: refuses it" do
      edit_run(store, "wr_1") do |run|
        run["steps"]["build"].merge!("state" => "reviewing", "review_rounds" => 1,
          "review" => {"round" => 1, "pane" => "%9", "delivery" => nil, "recompute" => {"started_at" => now.first.utc.iso8601, "try" => 1}})
      end
      advance(Workspace::WorkflowTransitions::DELIVERY_WINDOW + 1)
      before = stored_run(store, "wr_1")

      row = only_row(sweep.call(allow: ->(_run) { "a person is looking at it" }))

      expect(row).to include("outcome" => "nothing", "reason" => "refused", "cause" => "lost_round", "message" => "a person is looking at it")
      expect(stored_run(store, "wr_1")).to eq(before)
    end

    it "leaves a run waiting at a gate alone" do
      definition = Workspace::WorkflowDefinition.parse("stall: 20m\nsteps:\n  build:\n    prompt: B\n    gate: approve\n", id: "g", source: "global", path: "/d/g.yml")
      engine.cancel("wr_1", actor: "person")
      ids.replace(%w[wr_2])
      engine.start(actor: "person", definition: definition, workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
      engine.turn_ended("wr_2", actor: "agent", pane: "%5")

      expect(only_row(sweep.call)).to include("run_id" => "wr_2", "outcome" => "nothing", "reason" => "not_running")
    end
  end

  describe "a pane or agent that is gone" do
    before do
      begin_run
      advance(300)
    end

    it "records the stall once and keeps the run as it is, however often it runs" do
      panes.stale << "wr_1"
      before = stored_run(store, "wr_1")

      first = only_row(sweep.call)
      second = only_row(sweep.call)

      expect(first).to include("outcome" => "recorded", "cause" => "pane_gone", "action" => "record")
      expect(second).to include("outcome" => "nothing", "reason" => "already_recorded", "cause" => "pane_gone")
      expect(events.count { |each| each["type"] == "step_stalled" }).to eq(1)
      expect(events.find { |each| each["type"] == "step_stalled" }).to include("step" => "build", "attempt" => 1, "cause" => "pane_gone", "pane" => "%5")
      stored = stored_run(store, "wr_1")
      expect(stored["steps"]["build"]["attempts"].last["stalls"]).to match([a_hash_including("cause" => "pane_gone")])
      stored["steps"]["build"]["attempts"].last.delete("stalls")
      expect(stored.except("sweep")).to eq(before)
      expect(stored["state"]).to eq("running")
    end

    it "records an agent that has left its pane as a shell" do
      pane_shows("idle", idle_seconds: 120, kind: "shell")

      expect(only_row(sweep.call)).to include("outcome" => "recorded", "cause" => "agent_gone")
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "already_recorded")
      expect(events.count { |each| each["type"] == "step_stalled" }).to eq(1)
    end

    it "records again for a new attempt, since the marks belong to one attempt" do
      pane_shows("idle", idle_seconds: 120, kind: "shell")
      sweep.call
      engine.resume("wr_1", actor: "person", from: "build")

      expect(only_row(sweep.call)).to include("outcome" => "recorded", "attempt" => 2)
    end

    it "reports it with dry_run and records nothing" do
      panes.stale << "wr_1"

      expect(only_row(sweep.call(dry_run: true))).to include("outcome" => "dry_run", "action" => "record", "cause" => "pane_gone")
      expect(types).not_to include("step_stalled")
    end
  end

  describe "agentd not running" do
    before do
      begin_run
      advance(1500)
      panes.daemon = false
    end

    it "starts the daemon and leaves the pane to the next pass, since a new daemon's reading is not evidence" do
      pane_shows("idle", idle_seconds: 1500)
      artifact

      first = only_row(sweep.call)

      expect(panes.respawns).to eq(["app.worktree-x"])
      expect(first).to include("outcome" => "respawned")
      expect(events.select { |each| each["type"] == "step_stalled" }.map { |each| each["cause"] }).to eq(%w[daemon_down])
      expect(events.find { |each| each["type"] == "step_recovered" }).to include("action" => "daemon_respawned")
      expect(stored_run(store, "wr_1")["current"]).to eq("build")

      expect(only_row(sweep.call)).to include("outcome" => "evaluated")
      expect(events.select { |each| each["type"] == "step_stalled" }.map { |each| each["cause"] }).to eq(%w[daemon_down idle_turn_over])
    end

    it "writes nothing and starts nothing on a second pass after a successful start" do
      pane_shows("working", idle_seconds: 1)
      sweep.call
      before = events

      sweep.call

      expect(events).to eq(before)
      expect(panes.respawns.size).to eq(1)
    end

    it "does not act on a pane in the pass that started the daemon, even past an on_timeout: fail timeout" do
      edit_run(store, "wr_1") { |run| run["definition"]["steps"][0].merge!("timeout" => 60, "on_timeout" => "fail") }
      pane_shows("working", idle_seconds: 0)

      expect(only_row(sweep.call)).to include("outcome" => "respawned")
      expect(pressed).to be_empty
      expect(stored_run(store, "wr_1")["steps"]["build"]["attempts"].size).to eq(1)
    end

    it "writes the recovery when a start succeeds after an earlier pass failed, once" do
      panes.respawn_result = {ok: false, detail: "later"}
      sweep.call
      panes.respawn_result = {ok: true}
      sweep.call
      sweep.call

      expect(events.count { |each| each["type"] == "step_stalled" }).to eq(1)
      expect(events.count { |each| each["type"] == "step_recovered" }).to eq(1)
      expect(panes.respawns.size).to eq(2)
    end

    it "starts no daemon for a workspace with no tmux session, and says so without failing" do
      edit_run(store, "wr_1") { |run| run["steps"]["build"]["state"] = "checking" }
      panes.session = false

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "workspace_stopped")
      expect(panes.respawns).to be_empty
      expect(types).not_to include("step_stalled")
    end

    it "does not start a daemon that is running" do
      panes.daemon = true
      pane_shows("working", idle_seconds: 1)

      sweep.call

      expect(panes.respawns).to be_empty
    end

    it "starts the daemon once for a workspace with several runs" do
      pane_shows("working", idle_seconds: 1)
      second = Dir.mktmpdir("wf-sweep2")
      allow(lock_namespace).to receive(:resolve).with(cwd: second).and_return(key: "ns", display: "app", dir: lock_dir)
      engine.start(actor: "person", definition: flow, workspace: "app.worktree-x", worktree: second, inputs: {}, pane: "%6")

      sweep.call

      expect(panes.respawns.size).to eq(1)
      %w[wr_1 wr_2].each do |id|
        expect(events(id).select { |each| each["type"] == "step_recovered" }.map { |each| each["action"] }).to eq(["daemon_respawned"])
      end
    ensure
      FileUtils.rm_rf(second) if second
    end

    it "reports a daemon that can't be started, records it once and tries again on the next pass" do
      panes.respawn_result = {ok: false, detail: "no tmux session"}

      first = only_row(sweep.call)
      second = only_row(sweep.call)

      expect(first).to include("outcome" => "failed", "reason" => "daemon_not_started", "cause" => "daemon_down")
      expect(first["message"]).to include("no tmux session")
      expect(second["outcome"]).to eq("failed")
      expect(panes.respawns.size).to eq(2)
      expect(events.count { |each| each["type"] == "step_stalled" }).to eq(1)
      expect(types).not_to include("step_recovered")
    end

    it "only reports with dry_run" do
      expect(only_row(sweep.call(dry_run: true))).to include("outcome" => "dry_run", "action" => "respawn_daemon")
      expect(panes.respawns).to be_empty
    end

    it "starts a daemon for a run that waits for a lock, too" do
      edit_run(store, "wr_1") do |run|
        run["state"] = "waiting"
        run["steps"]["build"]["state"] = "waiting"
        run["reason"] = {"code" => "waiting_lock", "since" => "2026-10-04T12:00:00Z", "details" => {}}
      end

      expect(only_row(sweep.call)).to include("outcome" => "respawned")
    end
  end

  describe "a run past its timeout with timeout_action: interrupt" do
    def run_flow(**options) = begin_run(flow(timeout: nil, run_timeout: "30m", run_action: "interrupt", **options))

    it "interrupts the working agent once under its own cause, and leaves the run going" do
      run_flow
      advance(1900)
      pane_shows("working", idle_seconds: 2)

      first = only_row(sweep.call)
      second = only_row(sweep.call)

      expect(first).to include("outcome" => "interrupted", "action" => "interrupt", "cause" => "run_timed_out")
      expect(pressed).to eq([["app.worktree-x", "%5", Workspace::AgentProvider.find("claude").interrupt_keys]])
      expect(second).to include("outcome" => "nothing", "reason" => "already_interrupted", "cause" => "run_timed_out")
      expect(events.count { |each| each["type"] == "step_stalled" && each["cause"] == "run_timed_out" }).to eq(1)
      expect(events.last).to include("type" => "step_recovered", "action" => "interrupted")
      run = stored_run(store, "wr_1")
      expect(run["sweep"]["run_interrupt"]["state"]).to eq("sent")
      expect(run["sweep"]).not_to have_key("interrupt")
      expect(run["state"]).to eq("running")
    end

    it "decides the step once the interrupted agent is idle" do
      run_flow
      advance(1900)
      pane_shows("working", idle_seconds: 2)
      sweep.call
      artifact
      pane_shows("idle", idle_seconds: 30)

      expect(only_row(sweep.call)).to include("outcome" => "evaluated", "cause" => "interrupted")
    end

    it "ends held as run_timed_out, not failed or cancelled, when the next attempt would start" do
      run_flow
      advance(1900)
      pane_shows("working", idle_seconds: 2)
      sweep.call
      artifact
      pane_shows("idle", idle_seconds: 30)
      sweep.call

      run = stored_run(store, "wr_1")
      expect(run["state"]).to eq("waiting")
      expect(run["reason"]).to include("code" => "run_timed_out")
      expect(run["current"]).to eq("verify")
      expect(types).to include("run_timed_out")
    end

    it "decides a turn that ended on its own past the deadline, with no stall and either action" do
      %w[hold interrupt].each do |action|
        ids.replace(%w[wr_1])
        FileUtils.rm_rf(runs_dir)
        begin_run(flow(stall: nil, timeout: nil, run_timeout: "30m", run_action: action))
        advance(1900)
        artifact
        pane_shows("idle", idle_seconds: 300)

        expect(only_row(sweep.call)).to include("outcome" => "evaluated", "cause" => "idle_turn_over")
        expect(stored_run(store, "wr_1")["reason"]).to include("code" => "run_timed_out")
        now[0] = Time.utc(2026, 10, 4, 12, 0, 0)
      end
    end

    it "does nothing while the run is within its limit" do
      run_flow
      advance(600)
      pane_shows("working", idle_seconds: 2)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "healthy")
      expect(pressed).to be_empty
    end

    it "does not press for timeout_action: hold" do
      begin_run(flow(timeout: nil, run_timeout: "30m"))
      advance(1900)
      pane_shows("working", idle_seconds: 2)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "healthy")
      expect(pressed).to be_empty
    end

    it "reports the plan on a dry run and writes nothing" do
      run_flow
      advance(1900)
      pane_shows("working", idle_seconds: 2)

      expect(only_row(sweep.call(dry_run: true))).to include("outcome" => "dry_run", "cause" => "run_timed_out", "action" => "interrupt")
      expect(pressed).to be_empty
      expect(stored_run(store, "wr_1")["sweep"]).to be_nil
    end

    it "presses once when a step timeout with its own interrupt is due on the same attempt" do
      begin_run(flow(timeout: "10m", on_timeout: "interrupt", run_timeout: "30m", run_action: "interrupt"))
      advance(1900)
      pane_shows("working", idle_seconds: 2)

      expect(only_row(sweep.call)).to include("outcome" => "interrupted", "cause" => "timed_out")
      expect(only_row(sweep.call)).to include("reason" => "already_interrupted", "cause" => "timed_out")
      expect(pressed.size).to eq(1)
    end

    it "keeps the marks apart: a step's interrupt already sent does not stop the run's own claim" do
      run_flow
      advance(1900)
      pane_shows("working", idle_seconds: 2)
      claim, at = engine.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 1900, timeout: 1800, cause: "run_timed_out")
      expect(claim).to eq(:claimed)
      other, = engine.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 1900, timeout: 600)
      expect(other).to eq(:claimed)
      expect(engine.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: at, sent: true, cause: "run_timed_out")).to eq(:recorded)
      expect(stored_run(store, "wr_1")["sweep"].keys).to include("interrupt", "run_interrupt")
    end
  end

  describe "a step past its timeout" do
    it "does nothing for warn, as before" do
      begin_run
      advance(3700)
      pane_shows("working", idle_seconds: 2)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "timed_out")
      expect(pressed).to be_empty
      expect(types).not_to include("step_stalled")
    end

    it "does nothing for a definition stored before on_timeout and stall existed" do
      begin_run
      edit_run(store, "wr_1") do |run|
        run["definition"].delete("stall")
        run["definition"]["steps"].each { |step| step.delete("on_timeout") }
      end
      advance(3700)
      pane_shows("working", idle_seconds: 2)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "timed_out")
      pane_shows("idle", idle_seconds: 3000)
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "idle")
    end

    it "interrupts the agent once for the attempt" do
      engine.start(actor: "person", definition: flow(on_timeout: "interrupt"), workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
      advance(3700)
      pane_shows("working", idle_seconds: 2)

      first = only_row(sweep.call)
      second = only_row(sweep.call)

      expect(first).to include("outcome" => "interrupted", "action" => "interrupt", "cause" => "timed_out")
      expect(pressed).to eq([["app.worktree-x", "%5", Workspace::AgentProvider.find("claude").interrupt_keys]])
      expect(second).to include("outcome" => "nothing", "reason" => "already_interrupted")
      expect(events("wr_1").map { |each| each["type"] }.last(2)).to eq(%w[step_stalled step_recovered])
      expect(events("wr_1").last).to include("action" => "interrupted")
      expect(events("wr_1").count { |each| each["type"] == "step_stalled" }).to eq(1)
    end

    it "decides the step on a later pass once the interrupted agent is idle, with no stall configured" do
      engine.start(actor: "person", definition: flow(stall: nil, on_timeout: "interrupt"), workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
      advance(3700)
      pane_shows("working", idle_seconds: 2)
      sweep.call
      File.write(File.join(worktree, ".workflow", "wr_1", "out.md"), "done\n").tap { FileUtils.touch(File.join(worktree, ".workflow", "wr_1", "out.md"), mtime: now.first) }
      pane_shows("idle", idle_seconds: 5)

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "evaluated", "cause" => "interrupted")
      expect(stored_run(store, "wr_1")["current"]).to eq("verify")
    end

    it "releases the claim when the keys can't be pressed, so the next pass tries again" do
      engine.start(actor: "person", definition: flow(on_timeout: "interrupt"), workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
      advance(3700)
      pane_shows("working", idle_seconds: 2)
      interrupt_error[0] = Workspace::Error.new("no such pane", code: "no_such_pane")

      failed = only_row(sweep.call)
      interrupt_error[0] = nil
      retried = only_row(sweep.call)

      expect(failed).to include("outcome" => "failed", "reason" => "interrupt_failed")
      expect(retried["outcome"]).to eq("interrupted")
      expect(events("wr_1").count { |each| each["type"] == "step_stalled" }).to eq(1)
    end

    it "fails the step after pressing the interrupt keys, and the failure follows on_fail" do
      engine.start(actor: "person", definition: looping, workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
      advance(3700)
      pane_shows("working", idle_seconds: 2)

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "timed_out", "action" => "fail", "cause" => "timed_out")
      expect(pressed.size).to eq(1)
      run = stored_run(store, "wr_1")
      expect(run["steps"]["build"]["attempts"].map { |each| [each["n"], each["outcome"], each["code"]] }).to eq([[1, "failed", "step_timed_out"]])
      expect(run["current"]).to eq("plan")
      expect(run["steps"]["plan"]["attempts"].size).to eq(2)
      expect(run["loops"]).to eq("build->plan" => 1)
      expect(events("wr_1").map { |each| each["type"] }).to include("step_stalled", "step_recovered", "step_failed", "step_looped")
    end

    it "gives a paused run a paused row, presses nothing and leaves its file as it was, past its timeout" do
      begin_run(flow(timeout: "10m", on_timeout: "fail"))
      pane_shows("working", idle_seconds: 2)
      engine.pause("wr_1", actor: "person", text: "lunch")
      advance(7200)
      panes.daemon = false
      before = stored_run(store, "wr_1")

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "paused", "step" => "build", "attempt" => 1)
      expect(row["message"]).to include("by person", "(lunch)", "workspace workflow unpause wr_1")
      expect(stored_run(store, "wr_1")).to eq(before)
      expect(pressed).to be_empty
      expect(panes.respawns).to be_empty
    end

    it "leaves the time a run was paused out of its step's timeout" do
      begin_run(flow(timeout: "10m", on_timeout: "fail"))
      pane_shows("working", idle_seconds: 2)
      advance(60)
      engine.pause("wr_1", actor: "person")
      advance(7200)
      engine.unpause("wr_1", actor: "person")
      advance(60)
      pane_shows("working", idle_seconds: 2)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "healthy")
      expect(pressed).to be_empty
      expect(types).not_to include("step_stalled")

      advance(481)
      expect(only_row(sweep.call)).to include("outcome" => "timed_out", "cause" => "timed_out")
    end

    it "stops the run for a person when on_fail has nothing left, naming step_timed_out" do
      engine.start(actor: "person", definition: flow(on_timeout: "fail"), workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
      advance(3700)
      pane_shows("working", idle_seconds: 2)

      sweep.call
      second = only_row(sweep.call)

      run = stored_run(store, "wr_1")
      expect(run["reason"]).to include("code" => "failed_check")
      expect(run["reason"]["details"]).to include("cause" => "timeout", "code" => "step_timed_out", "code_source" => "engine", "timeout" => 3600)
      expect(second).to include("outcome" => "nothing", "reason" => "not_running")
      expect(events("wr_1").count { |each| each["type"] == "step_stalled" }).to eq(1)
    end

    it "decides an idle agent past its timeout rather than failing finished work" do
      engine.start(actor: "person", definition: flow(stall: nil, on_timeout: "fail"), workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
      FileUtils.mkdir_p(File.join(worktree, ".workflow", "wr_1"))
      advance(3700)
      File.write(File.join(worktree, ".workflow", "wr_1", "out.md"), "done\n")
      pane_shows("idle", idle_seconds: 600)

      expect(only_row(sweep.call)).to include("outcome" => "evaluated")
      expect(stored_run(store, "wr_1")["current"]).to eq("verify")
    end

    it "does nothing for a step with no timeout" do
      engine.start(actor: "person", definition: flow(timeout: nil), workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
      advance(90_000)
      pane_shows("working", idle_seconds: 2)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "healthy")
    end
  end

  def flow_with(on_timeout:, **options)
    ids.replace(%w[wr_1 wr_2])
    begin_run(flow(on_timeout: on_timeout, **options))
  end

  describe "the interrupt, claimed under the lock, pressed outside it and confirmed under it" do
    before do
      flow_with(on_timeout: "interrupt")
      advance(3700)
      pane_shows("working", idle_seconds: 2)
    end

    it "presses nothing when the run moved on before the claim" do
      panes.on_row = -> do
        panes.on_row = nil
        engine.resume("wr_1", actor: "person", from: "build")
      end

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "moved_on")
      expect(pressed).to be_empty
      expect(stored_run(store, "wr_1")["sweep"]).to be_nil
    end

    it "presses nothing and gives the claim back when the pane changed after the claim" do
      calls = 0
      panes.on_row = -> do
        calls += 1
        pane_shows("idle", idle_seconds: 9) if calls == 2
      end

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "pane_changed")
      expect(pressed).to be_empty
      expect(stored_run(store, "wr_1")["sweep"]).not_to have_key("interrupt")
    end

    it "presses nothing when the pane is no longer this run's" do
      calls = 0
      panes.on_row = -> do
        calls += 1
        panes.unbind("wr_1") if calls == 2
      end

      expect(only_row(sweep.call)).to include("reason" => "pane_changed")
      expect(pressed).to be_empty
    end

    it "writes the recovery and releases the claim even when another process holds the run while the keys are pressed" do
      holder = nil
      interrupt = interrupter
      allow(self).to receive(:interrupter).and_return(lambda do |workspace, pane, keys|
        holder = Thread.new { edit_run(store, "wr_1") { sleep 0.3 } }
        sleep 0.1
        interrupt.call(workspace, pane, keys)
      end)

      expect(only_row(sweep.call)).to include("outcome" => "interrupted")
      holder.join
      expect(events.last).to include("type" => "step_recovered", "action" => "interrupted")
      expect(stored_run(store, "wr_1")["sweep"]["interrupt"]["state"]).to eq("sent")
    end

    it "leaves a claim another process took over alone when a slow process reports back" do
      claim, at = engine.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 3700, timeout: 3600)
      expect(claim).to eq(:claimed)
      edit_run(store, "wr_1") { |run| run["sweep"]["interrupt"] = {"state" => "pending", "at" => "2026-10-04T13:02:00Z"} }

      expect(engine.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: at, sent: false)).to eq(:taken_over)
      expect(engine.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: at, sent: true)).to eq(:taken_over)
      expect(stored_run(store, "wr_1")["sweep"]["interrupt"]).to eq("state" => "pending", "at" => "2026-10-04T13:02:00Z")
      expect(types).not_to include("step_recovered")
    end

    it "takes over a pending claim older than a minute and leaves a fresh one" do
      edit_run(store, "wr_1") do |run|
        run["sweep"] = {"step" => "build", "attempt" => 1, "stalled" => {}, "recovered" => {}, "interrupt" => {"state" => "pending", "at" => (now.first - 20).utc.iso8601}}
      end
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "already_interrupted")

      edit_run(store, "wr_1") { |run| run["sweep"]["interrupt"]["at"] = (now.first - 90).utc.iso8601 }
      expect(only_row(sweep.call)).to include("outcome" => "interrupted")
      expect(pressed.size).to eq(1)
    end

    it "does not decide the step on a pane idle for less than the floor, nor on a pane that changed" do
      sweep.call
      pane_shows("idle", idle_seconds: 2)
      expect(only_row(sweep.call)).to include("outcome" => "nothing")
      expect(types).not_to include("step_passed")

      pane_shows("idle", idle_seconds: 30)
      calls = 0
      panes.on_row = -> do
        calls += 1
        pane_shows("working", idle_seconds: 1) if calls == 2
      end
      expect(only_row(sweep.call)).to include("reason" => "pane_changed")
      expect(types).not_to include("step_passed")
    end
  end

  describe "on_timeout: fail" do
    def failing(produces: true)
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "loop", source: "global", path: "/defs/loop.yml")
        steps:
          plan:
            prompt: Plan it.
            context: continue
          build:
            prompt: Build it.
            context: continue
            #{"produces: [out.md]" if produces}
            timeout: 1h
            on_timeout: fail
            on_fail: {goto: plan, max: 2, context: continue}
      YAML
    end

    def to_build
      begin_run(failing)
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
      advance(3700)
    end

    it "fails a step that an idle agent left incomplete, with step_timed_out, and follows on_fail" do
      to_build
      pane_shows("idle", idle_seconds: 600)

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "timed_out", "cause" => "idle_turn_over")
      expect(stored_run(store, "wr_1")["steps"]["build"]["attempts"].first).to include("outcome" => "failed", "code" => "step_timed_out")
      expect(stored_run(store, "wr_1")["current"]).to eq("plan")
    end

    it "fails a step already held on turn_ended_incomplete, T3's invalid file included" do
      to_build
      artifact_path = File.join(worktree, ".workflow", "wr_1", "out.md")
      File.write(artifact_path, "")
      engine.resume("wr_1", actor: "person", turn_over: {"step" => "build", "attempt" => 1})
      expect(stored_run(store, "wr_1")["reason"]["details"]["invalid"]).not_to be_nil

      expect(only_row(sweep.call)).to include("outcome" => "timed_out")
      expect(stored_run(store, "wr_1")["steps"]["build"]["attempts"].first["code"]).to eq("step_timed_out")
    end

    it "leaves a turn_ended_background hold alone" do
      to_build
      edit_run(store, "wr_1") { |run| run["reason"] = {"code" => "turn_ended_background", "since" => now.first.utc.iso8601, "seen_at" => now.first.utc.iso8601, "details" => {}} }

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "held")
    end

    it "leaves a held step alone under interrupt and warn" do
      %w[interrupt warn].each do |action|
        FileUtils.rm_rf(runs_dir)
        FileUtils.rm_rf(archive_dir)
        ids.replace(%w[wr_1])
        now[0] = Time.utc(2026, 10, 4, 12, 0, 0)
        begin_run(flow(on_timeout: action))
        advance(3700)
        pane_shows("idle", idle_seconds: 600)
        engine.resume("wr_1", actor: "person", turn_over: {"step" => "build", "attempt" => 1})

        expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "held")
        engine.cancel("wr_1", actor: "person")
      end
    end

    it "acts on the new attempt after a pass back, with the old marks not suppressing it, and repeats nothing" do
      to_build
      pane_shows("working", idle_seconds: 1)
      sweep.call
      expect(stored_run(store, "wr_1")["current"]).to eq("plan")
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
      expect(stored_run(store, "wr_1")["current"]).to eq("build")
      advance(3700)
      pane_shows("working", idle_seconds: 1)

      second = only_row(sweep.call)
      third = only_row(sweep.call)

      expect(second).to include("outcome" => "timed_out", "attempt" => 2)
      expect(events.count { |each| each["type"] == "step_stalled" && each["attempt"] == 2 }).to eq(1)
      expect(events.count { |each| each["type"] == "step_stalled" }).to eq(2)
      expect(third["outcome"]).to eq("nothing")
      expect(pressed.size).to eq(2)
    end

    it "carries on to fail after a press that landed but whose failure did not, instead of waiting forever" do
      to_build
      pane_shows("working", idle_seconds: 1)
      edit_run(store, "wr_1") do |run|
        run["sweep"] = {"step" => "build", "attempt" => 1, "stalled" => {}, "recovered" => {}, "interrupt" => {"state" => "sent", "at" => now.first.utc.iso8601}}
      end

      expect(only_row(sweep.call)).to include("outcome" => "timed_out")
      expect(pressed).to be_empty
    end
  end

  describe "a step whose line was not delivered" do
    let(:busy) { {ok: false, code: "pane_busy", message: "pane %5 is busy"} }

    before do
      panes.kick_result = busy
      begin_run
      pane_shows("idle", idle_seconds: 600)
    end

    def attempts = stored_run(store, "wr_1")["steps"]["build"]["attempts"]

    it "waits out the backoff, then types the line again and marks the failed attempt" do
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "backoff")
      expect(panes.kicks.size).to eq(1)

      advance(61)
      panes.kick_result = {ok: true}
      row = only_row(sweep.call)

      expect(row).to include("outcome" => "redelivered", "cause" => "undelivered", "action" => "redeliver")
      expect(panes.kicks.size).to eq(2)
      expect(attempts.map { |each| each["redelivered"] }).to eq([true, nil])
      expect(stored_run(store, "wr_1")).to include("state" => "running", "reason" => nil)
      expect(events.find { |each| each["type"] == "step_stalled" }).to include("cause" => "undelivered", "retry" => 1, "of" => 3, "code" => "pane_busy")
      expect(events.find { |each| each["type"] == "step_recovered" }).to include("action" => "redelivered")
    end

    it "backs off longer after each failed retry and stops after the definition's limit" do
      [15, 300, 900].each_with_index do |wait, index|
        advance(wait - 1)
        expect(only_row(sweep.call)).to include("reason" => "backoff")
        advance(1)
        expect(only_row(sweep.call)).to include("reason" => "not_delivered", "action" => "redeliver")
        expect(attempts.size).to eq(index + 2)
      end

      advance(10_000)
      first = only_row(sweep.call)
      expect(first).to include("outcome" => "recorded", "cause" => "redelivery_exhausted")
      expect(only_row(sweep.call)).to include("reason" => "already_recorded")
      expect(panes.kicks.size).to eq(4)
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "waiting_you")
    end

    it "does not count retried attempts against max_attempts" do
      engine.cancel("wr_1", actor: "person")
      ids.replace(%w[wr_2])
      panes.kick_result = busy
      definition = Workspace::WorkflowDefinition.parse(<<~YAML, id: "tight", source: "global", path: "/defs/tight.yml")
        max_attempts: 3
        steps:
          plan:
            prompt: Plan it.
            context: continue
          build:
            prompt: Build it.
            context: continue
            on_fail: {goto: plan, max: 1, context: continue}
      YAML
      begin_run(definition)
      advance(61)
      panes.kick_result = {ok: true}
      sweep.call

      expect(stored_run(store, "wr_2")["steps"]["plan"]["attempts"].map { |each| each["redelivered"] }).to eq([true, nil])
      engine.turn_ended("wr_2", actor: "agent", pane: "%5")
      engine.report("wr_2", actor: "agent", status: "fail")
      engine.turn_ended("wr_2", actor: "agent", pane: "%5")

      expect(stored_run(store, "wr_2")).to include("current" => "plan", "state" => "running")
      expect(stored_run(store, "wr_2")["steps"]["plan"]["attempts"].size).to eq(3)
    end

    it "leaves a pane that is not idle alone" do
      advance(61)
      pane_shows("working")

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "pane_busy")
      expect(panes.kicks.size).to eq(1)
    end

    it "leaves a pane that has not been idle for the floor alone" do
      advance(61)
      pane_shows("idle", idle_seconds: 1)

      expect(only_row(sweep.call)).to include("reason" => "pane_busy")
      expect(panes.kicks.size).to eq(1)
    end

    it "starts a daemon that is not running and retries on the next pass" do
      advance(61)
      panes.daemon = false

      expect(only_row(sweep.call)).to include("outcome" => "respawned")
      expect(panes.kicks.size).to eq(1)

      panes.kick_result = {ok: true}
      expect(only_row(sweep.call)).to include("outcome" => "redelivered")
    end

    it "changes nothing under --dry-run" do
      advance(61)

      expect(only_row(sweep.call(dry_run: true))).to include("outcome" => "dry_run", "action" => "redeliver")
      expect(panes.kicks.size).to eq(1)
      expect(attempts.size).to eq(1)
    end

    it "leaves the run alone when allow refuses" do
      advance(61)

      expect(only_row(sweep.call(allow: ->(_run) { "own pane" }))).to include("reason" => "refused")
      expect(panes.kicks.size).to eq(1)
    end

    it "does not retry when a resume got there first" do
      advance(61)
      panes.kick_result = {ok: true}
      engine.resume("wr_1", actor: "person")

      expect(engine.redeliver("wr_1", actor: "sweep", step: "build", attempt: 1)).to eq(:moved_on)
      expect(attempts.size).to eq(2)
    end

    it "does not retry beside a live park" do
      advance(61)
      engine.park("wr_1", actor: "person")

      expect(only_row(sweep.call)).to include("reason" => "parked")
      expect(panes.kicks.size).to eq(1)
    end

    it "does not retry a gone pane, a daemon's unconfirmed prompt, or a code a retry cannot help" do
      advance(61)
      %w[pane_gone run_unbound error not_delivered connection_failed unreadable_reply context_unknown].each do |code|
        edit_run(store, "wr_1") { |stored| stored["reason"]["details"]["error"] = code }
        run = stored_run(store, "wr_1")
        expect(Workspace::WorkflowEngine.redelivery(run, now.first)).to be_nil
      end
      edit_run(store, "wr_1") { |stored| stored["reason"]["details"].merge!("error" => "pane_busy", "reason" => "prompt_unconfirmed") }
      run = stored_run(store, "wr_1")
      expect(Workspace::WorkflowEngine.redelivery(run, now.first)).to be_nil
    end

    it "types the line again after an unconfirmed /clear, from one minute on and up to the limit" do
      edit_run(store, "wr_1") { |stored| stored["reason"]["details"]["error"] = "clear_not_confirmed" }
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "backoff")
      advance(59)
      expect(only_row(sweep.call)).to include("reason" => "backoff")
      advance(1)
      panes.kick_result = {ok: false, code: "clear_not_confirmed", message: "no change"}
      expect(only_row(sweep.call)).to include("reason" => "not_delivered", "action" => "redeliver")
      [300, 900].each do |wait|
        advance(wait)
        expect(only_row(sweep.call)).to include("reason" => "not_delivered")
      end
      advance(10_000)

      expect(only_row(sweep.call)).to include("outcome" => "recorded", "cause" => "redelivery_exhausted")
      expect(panes.kicks.size).to eq(4)
    end

    it "does not retry an unconfirmed /clear that may still be in the input box" do
      advance(61)
      edit_run(store, "wr_1") { |stored| stored["reason"]["details"].merge!("error" => "clear_not_confirmed", "reason" => "clear_unsubmitted") }

      expect(Workspace::WorkflowEngine.redelivery(stored_run(store, "wr_1"), now.first)).to be_nil
    end

    it "retries a no_daemon failure, which is raised before anything is sent" do
      edit_run(store, "wr_1") { |stored| stored["reason"]["details"]["error"] = "no_daemon" }
      run = stored_run(store, "wr_1")
      advance(61)

      expect(Workspace::WorkflowEngine.redelivery(run, now.first)).to include(state: :due)
    end

    it "reports a retry whose line is refused again as not delivered, with no step_recovered" do
      advance(61)
      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "not_delivered", "action" => "redeliver")
      expect(types).not_to include("step_recovered")
      expect(attempts.map { |each| each["redelivery"] }).to eq([nil, 1])
      expect(stored_run(store, "wr_1")["reason"]["details"]).to include("error" => "pane_busy")
    end

    it "counts again from zero after a person's resume whose line is also not delivered" do
      [15, 300, 900].each do |wait|
        advance(wait)
        expect(only_row(sweep.call)).to include("reason" => "not_delivered")
      end
      advance(10_000)
      expect(only_row(sweep.call)).to include("cause" => "redelivery_exhausted")

      engine.resume("wr_1", actor: "person")
      expect(stored_run(store, "wr_1")["reason"]["code"]).to eq("waiting_you")
      expect(attempts.last["redelivery"]).to be_nil
      advance(14)
      expect(only_row(sweep.call)).to include("reason" => "backoff")
      advance(2)
      expect(only_row(sweep.call)).to include("reason" => "not_delivered", "action" => "redeliver")
    end

    context "when the retry lands in a lock wait" do
      let(:lock_busy) { [false] }
      let(:locked) do
        Workspace::WorkflowDefinition.parse(<<~YAML, id: "locked", source: "global", path: "/defs/locked.yml")
          redeliver: 3
          steps:
            build:
              prompt: Build it.
              context: continue
              uses: [test-db]
        YAML
      end

      before do
        engine.cancel("wr_1", actor: "person")
        ids.replace(%w[wr_2])
        resources.on(:acquire) do |original, **args|
          next original.call(**args) unless lock_busy.first
          {status: :ok, released: [], acquired: [], handed_over: [], waiting: {name: "test-db", position: 1, total: 1, holder: {}}}
        end
        begin_run(locked)
      end

      def attempts2 = stored_run(store, "wr_2")["steps"]["build"]["attempts"]

      it "reports waiting_lock without step_recovered, keeps the count for the ticked attempt, and stops at the limit" do
        [60, 300, 900].each_with_index do |wait, index|
          advance(wait)
          lock_busy[0] = true
          expect(only_row(sweep.call)).to include("reason" => "waiting_lock", "cause" => "undelivered")
          expect(types("wr_2")).not_to include("step_recovered")
          expect(stored_run(store, "wr_2")["steps"]["build"]["redelivery_pending"]).to eq(index + 1)

          lock_busy[0] = false
          engine.tick("wr_2", actor: "daemon")
          expect(attempts2.last["redelivery"]).to eq(index + 1)
          expect(stored_run(store, "wr_2")["steps"]["build"]).not_to have_key("redelivery_pending")
        end

        advance(10_000)
        expect(only_row(sweep.call)).to include("cause" => "redelivery_exhausted")
        expect(panes.kicks.size).to eq(5)
      end

      it "starts the count again after a person's resume during the wait" do
        advance(60)
        lock_busy[0] = true
        sweep.call
        engine.resume("wr_2", actor: "person")

        expect(stored_run(store, "wr_2")["steps"]["build"]).not_to have_key("redelivery_pending")
        lock_busy[0] = false
        engine.tick("wr_2", actor: "daemon")
        expect(attempts2.last["redelivery"]).to be_nil
      end
    end

    it "does not retry a connection_failed raised after the request was sent" do
      engine.cancel("wr_1", actor: "person")
      ids.replace(%w[wr_2])
      panes.kick_result = {ok: false, code: "connection_failed", message: "no reply"}
      begin_run
      advance(10_000)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "not_running")
      expect(panes.kicks.size).to eq(2)
    end

    it "records a gone pane and retries nothing" do
      advance(61)
      panes.stale << "wr_1"

      expect(only_row(sweep.call)).to include("outcome" => "recorded", "cause" => "pane_gone")
      expect(only_row(sweep.call)).to include("reason" => "already_recorded")
      expect(panes.kicks.size).to eq(1)
    end

    it "does nothing for a run stored with redeliver: 0" do
      advance(61)
      edit_run(store, "wr_1") { |stored| stored["definition"]["redeliver"] = 0 }

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "not_running")
      expect(panes.kicks.size).to eq(1)
    end

    it "does nothing for a run stored without the key" do
      advance(61)
      edit_run(store, "wr_1") { |stored| stored["definition"].delete("redeliver") }

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "not_running")
      expect(panes.kicks.size).to eq(1)
    end
  end

  describe "a resume landing between the read and the change" do
    before do
      flow_with(on_timeout: "fail")
      advance(3700)
    end

    it "keeps time_out from failing the new attempt" do
      attempt = 1
      engine.resume("wr_1", actor: "person", from: "build")

      expect(engine.time_out("wr_1", actor: "sweep", step: "build", attempt: attempt, elapsed: 4000, timeout: 3600)).to eq(:moved_on)
      expect(stored_run(store, "wr_1")["steps"]["build"]["state"]).to eq("running")
    end

    it "keeps claim_interrupt from claiming the new attempt" do
      engine.resume("wr_1", actor: "person", from: "build")

      expect(engine.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 4000, timeout: 3600)).to eq(:moved_on)
    end

    it "keeps note_stall from recording against the new attempt" do
      engine.resume("wr_1", actor: "person", from: "build")

      expect(engine.note_stall("wr_1", actor: "sweep", step: "build", attempt: 1, cause: "pane_gone")).to eq(:moved_on)
      expect(types).not_to include("step_stalled")
    end

    it "keeps recover from deciding a step a plain resume already decided" do
      pane_shows("idle", idle_seconds: 600)
      panes.on_row = -> do
        panes.on_row = nil
        engine.resume("wr_1", actor: "person", turn_over: {"step" => "build", "attempt" => 1})
      end

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "moved_on")
      expect(types).not_to include("step_stalled")
    end
  end

  describe "runs that are not shaped as the sweep expects" do
    before { begin_run }

    it "reads a run stored before the sweep, with no sweep key and no delivery mark" do
      edit_run(store, "wr_1") do |run|
        run.delete("sweep")
        run["steps"]["build"]["attempts"].each { |each| each.delete("delivery") }
      end
      pane_shows("working", idle_seconds: 1)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "healthy")
    end

    it "reports a running step with no attempt, without failing" do
      edit_run(store, "wr_1") { |run| run["steps"]["build"]["attempts"] = [] }
      pane_shows("working", idle_seconds: 1)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "no_attempt")
    end

    it "reports an unreadable run file as a failed row" do
      File.write(File.join(runs_dir, "wr_bad.json"), "{")
      pane_shows("working", idle_seconds: 1)

      rows = sweep.call

      expect(rows.map { |each| each["outcome"] }).to contain_exactly("nothing", "failed")
      expect(rows.find { |each| each["outcome"] == "failed" }).to include("reason" => "unreadable_run", "run_id" => "wr_bad")
    end

    it "reports a program that is missing as tool_unavailable, naming it" do
      panes.on_row = -> { raise Errno::ENOENT, "tmux" }

      expect(only_row(sweep.call)).to include("outcome" => "failed", "reason" => "tool_unavailable")
      expect(only_row(sweep.call)["message"]).to include("tmux")
    end

    it "lets a real bug raise instead of calling the run unreadable" do
      panes.on_row = -> { raise NoMethodError, "undefined method" }

      expect { sweep.call }.to raise_error(NoMethodError)
    end
  end

  describe "scope" do
    it "looks at one run, one workspace, or every run going" do
      begin_run
      other = Dir.mktmpdir("wf-sweep3")
      allow(lock_namespace).to receive(:resolve).with(cwd: other).and_return(key: "ns", display: "app", dir: lock_dir)
      engine.start(actor: "person", definition: flow, workspace: "other", worktree: other, inputs: {}, pane: "%6")
      pane_shows("working", idle_seconds: 1)

      expect(sweep.call.map { |each| each["run_id"] }).to contain_exactly("wr_1", "wr_2")
      expect(sweep.call(workspace: "other").map { |each| each["run_id"] }).to eq(["wr_2"])
      expect(sweep.call(run: "wr_1").map { |each| each["run_id"] }).to eq(["wr_1"])
      expect { sweep.call(run: "wr_9") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_run") }
    ensure
      FileUtils.rm_rf(other) if other
    end

    it "reports a finished run as finished" do
      begin_run
      engine.cancel("wr_1", actor: "person")

      expect(only_row(sweep.call(run: "wr_1"))).to include("outcome" => "nothing", "reason" => "finished")
    end
  end

  describe "a run whose token budget with action: interrupt is used by the running attempt" do
    let(:budgeted) do
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
        budget: {tokens: 1000, action: interrupt}
        steps:
          build:
            prompt: Build it.
            produces: [out.md]
            context: continue
          verify:
            prompt: Verify it.
            context: continue
      YAML
    end
    # The live figure of build's running attempt; nil once it has closed, as the real reader gives for no running attempt.
    let(:live) do
      Class.new do
        def reading(run, now:) = (run.current == "build" && run.current_step.state == "running") ? 1000 : nil

        def prune(_going_ids) = []
      end.new
    end

    def budget_engine(usage)
      record = UsageAttemptRecord.new(usages: {"build" => [usage].compact}, guard: guard, clock: -> { now.first })
      Workspace.build_workflow_engine(store: store, resources: resources, composer: composer, panes: panes,
        checker: ->(**) { {exit_code: 0, timed_out: false} }, commands_config: commands_config, lineage: lineage, git: git, guard: guard,
        excludes: Workspace::GitExclude.new(git: git), gate_note: gate_note, attempt_record: record, clock: -> { now.first })
    end

    def budget_sweep(engine)
      reviews = Workspace::WorkflowReviewSweep.new(engine: engine, panes: panes, interrupter: interrupter, clock: -> { now.first })
      described_class.new(store: store, engine: engine, panes: panes, interrupter: interrupter, reviews: reviews, live_usage: live, clock: -> { now.first })
    end

    # Presses once over two passes, lets the turn end and returns the engine; the next attempt's start holds the run.
    def interrupt_and_hold(usage)
      engine = budget_engine(usage)
      engine.start(actor: "person", definition: budgeted, workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
      sweep = budget_sweep(engine)
      advance(600)
      pane_shows("working", idle_seconds: 2)

      expect(only_row(sweep.call)).to include("outcome" => "interrupted", "cause" => "budget_spent")
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "already_interrupted", "cause" => "budget_spent")
      expect(pressed).to eq([["app.worktree-x", "%5", Workspace::AgentProvider.find("claude").interrupt_keys]])

      artifact
      pane_shows("idle", idle_seconds: 30)
      expect(only_row(sweep.call)).to include("outcome" => "evaluated", "cause" => "interrupted")
      run = stored_run(store, "wr_1")
      expect(run).to include("state" => "waiting", "current" => "verify")
      expect(run["reason"]).to include("code" => "budget_spent")
      expect(run["steps"]["build"]["attempts"].size).to eq(1)
      expect(run["steps"]["build"]["attempts"].first["ended_at"]).not_to be_nil
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "budget_spent")
      engine
    end

    def resume_and_count(engine, used:, estimated:)
      expect(Workspace::WorkflowBudget.reading(store.run("wr_1"))).to include("used" => used, "counted" => 1, "estimated" => estimated, "spent" => true)
      engine.resume("wr_1", actor: "person", extra_tokens: 5000)

      run = store.run("wr_1")
      expect(run.state).to eq("running")
      expect(run.current).to eq("verify")
      expect(Workspace::WorkflowBudget.reading(run)).to include("used" => used, "counted" => 1, "estimated" => estimated, "spent" => false)
      expect(pressed.size).to eq(1)
    end

    it "counts the closed attempt once from the usage finish reads" do
      engine = interrupt_and_hold({"input_tokens" => 1500})

      resume_and_count(engine, used: 1500, estimated: 0)
    end

    it "counts the closed attempt once from its budget_interrupt record when finish reads no usage" do
      engine = interrupt_and_hold(nil)
      attempt = stored_run(store, "wr_1")["steps"]["build"]["attempts"].first
      expect(attempt["usage"]).to be_nil
      expect(attempt["budget_interrupt"]).to include("tokens" => 1000, "used" => 0, "allowance" => 1000)

      resume_and_count(engine, used: 1000, estimated: 1)
    end
  end

  describe "a run held by its timeout" do
    it "is reported as nothing with the reason run_timed_out, and names --extra-time" do
      begin_run
      edit_run(store, "wr_1") do |run|
        run["state"] = "waiting"
        run["timeout_hold"] = {}
        run["reason"] = {"code" => "run_timed_out", "since" => "2026-10-04T12:30:00Z", "details" => {"kind" => "timeout", "step" => "build"}}
      end
      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "run_timed_out")
      expect(row["message"]).to include("--extra-time")
    end
  end

  describe "a retry whose wait is over while the token budget is used" do
    let(:budgeted) do
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "back", source: "global", path: "/defs/back.yml")
        budget: {tokens: 1000}
        steps:
          plan:
            prompt: Plan it.
            context: continue
          build:
            prompt: Build it.
            context: continue
            on_fail: {goto: plan, max: 2, context: continue, backoff: 5m}
      YAML
    end

    before do
      begin_run(budgeted)
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
      engine.report("wr_1", actor: "agent", status: "fail", summary: "no")
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
      edit_run(store, "wr_1") { |run| run["steps"]["build"]["attempts"].first["usage"] = {"input_tokens" => 5000} }
      advance(300)
    end

    it "says the budget held the retry, as no failure, and the next pass says so too" do
      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "budget_spent", "cause" => "retry_backoff", "action" => "retry", "step" => "build")
      expect(row["message"]).to include("token budget is used", "--extra-tokens")
      expect(stored_run(store, "wr_1")).to include("state" => "waiting").and(satisfy { |run| run["reason"]["code"] == "budget_spent" })
      expect(types).not_to include("step_stalled")
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "budget_spent")
      expect(types.count("budget_spent")).to eq(1)
    end
  end

  describe "a failed step waiting out an on_fail backoff" do
    let(:backing_off) do
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "back", source: "global", path: "/defs/back.yml")
        stall: 1m
        steps:
          plan:
            prompt: Plan it.
            context: continue
          build:
            prompt: Build it.
            context: continue
            timeout: 1m
            on_timeout: fail
            on_fail: {goto: plan, max: 2, context: continue, backoff: 5m}
      YAML
    end

    before do
      begin_run(backing_off)
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
      engine.report("wr_1", actor: "agent", status: "fail", summary: "no")
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
    end

    it "is not stalled: nothing is recorded or acted on before the time, whatever the idle and timeout rules say" do
      advance(299)
      pane_shows("idle", idle_seconds: 5000)

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "backoff", "cause" => "retry_backoff", "step" => "build")
      expect(row["message"]).to include("starts again at 2026-10-04T12:05:00Z", "in 1 seconds")
      expect(types).not_to include("step_stalled")
      expect(stored_run(store, "wr_1")).to include("current" => "build", "state" => "waiting")
    end

    it "starts the retry once the time has passed, with no daemon needed to decide, and a second pass does nothing" do
      advance(300)
      pane_shows("idle")

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "retried", "cause" => "retry_backoff", "action" => "retry", "step" => "build")
      expect(stored_run(store, "wr_1")).to include("current" => "plan", "state" => "running", "reason" => nil)
      expect(stored_run(store, "wr_1")).not_to have_key("backoff")
      expect(types.last(3)).to eq(%w[step_retry_started step_dispatching step_dispatched])
      expect(only_row(sweep.call)["reason"]).not_to eq("backoff")
    end

    it "reports what it would do under --dry-run and changes nothing" do
      advance(300)
      before = stored_run(store, "wr_1")

      row = only_row(sweep.call(dry_run: true))

      expect(row).to include("outcome" => "dry_run", "action" => "retry", "cause" => "retry_backoff")
      expect(stored_run(store, "wr_1")).to eq(before)
    end

    it "leaves the retry alone when the caller refuses, and when a resume got there first" do
      advance(300)
      expect(only_row(sweep.call(allow: ->(_run) { "not this one" }))).to include("outcome" => "nothing", "reason" => "refused")
      expect(stored_run(store, "wr_1")).to include("state" => "waiting")

      engine.resume("wr_1", actor: "person")
      expect(only_row(sweep.call)["outcome"]).to eq("nothing")
      expect(stored_run(store, "wr_1")["current"]).to eq("plan")
      expect(panes.kicks.size).to eq(3)
    end

    it "starts a dead daemon first when the retry is due, spends nothing, and retries on the next pass" do
      panes.daemon = false
      advance(300)
      before = stored_run(store, "wr_1")

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "respawned", "cause" => "daemon_down")
      expect(panes.respawns).to eq(["app.worktree-x"])
      expect(stored_run(store, "wr_1")).to eq(before)
      expect(types).not_to include("step_stalled")
      expect(only_row(sweep.call)).to include("outcome" => "retried", "cause" => "retry_backoff")
    end

    it "only reports the respawn under --dry-run" do
      panes.daemon = false
      advance(300)
      before = stored_run(store, "wr_1")

      expect(only_row(sweep.call(dry_run: true))).to include("outcome" => "dry_run", "action" => "respawn_daemon")
      expect(panes.respawns).to eq([])
      expect(stored_run(store, "wr_1")).to eq(before)
    end

    it "needs no daemon before the time: the wait is read from the file" do
      panes.daemon = false
      advance(10)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "backoff")
      expect(panes.respawns).to eq([])
    end

    it "hands a due retry whose line meets a busy pane to the sweep's redelivery, which types it later" do
      advance(300)
      panes.kick_result = {ok: false, code: "pane_busy", message: "pane %5 is busy"}
      pane_shows("idle", idle_seconds: 600)

      expect(only_row(sweep.call)).to include("outcome" => "retried")
      expect(stored_run(store, "wr_1")).to include("current" => "plan", "state" => "waiting")
      expect(stored_run(store, "wr_1")["reason"]["details"]).to include("kind" => "dispatch", "error" => "pane_busy")
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "backoff", "cause" => "undelivered")

      advance(61)
      panes.kick_result = {ok: true}
      expect(only_row(sweep.call)).to include("outcome" => "redelivered", "cause" => "undelivered")
      expect(stored_run(store, "wr_1")).to include("current" => "plan", "state" => "running")
    end

    it "says a due retry was held when the pane id was reused, as nothing and not as retried or failed" do
      panes.changed << "%5"
      advance(300)

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "retry_blocked", "cause" => "retry_backoff", "action" => "retry")
      expect(row["message"]).to include("--pane")
      expect(stored_run(store, "wr_1")["backoff"]).to include("blocked" => "pane_changed")
      expect(panes.kicks.size).to eq(2)
      expect(types).to include("step_retry_blocked")
    end

    it "leaves a retry that was held because its pane is gone to a person" do
      panes.gone << "%5"
      advance(300)
      engine.tick("wr_1", actor: "daemon")
      held = stored_run(store, "wr_1")
      expect(held["backoff"]).to include("blocked" => "pane_gone")

      row = only_row(sweep.call)
      expect(row).to include("outcome" => "nothing", "reason" => "retry_blocked")
      expect(stored_run(store, "wr_1")).to eq(held)
    end

    it "does nothing for a run cancelled during the wait" do
      engine.cancel("wr_1", actor: "person")
      advance(300)

      expect(only_row(sweep.call(run: "wr_1"))).to include("outcome" => "nothing", "reason" => "finished")
    end
  end

  describe "a run held at a review round's start" do
    def hold_round(code, hold)
      begin_run
      edit_run(store, "wr_1") do |run|
        run["steps"]["build"].merge!("state" => "reviewing", "review_rounds" => 1, "review" => {"round" => 2, "delivery" => nil})
        run.merge!("state" => "waiting", hold => {"review_round" => 2},
          "reason" => {"code" => code, "since" => now.first.utc.iso8601, "details" => {"step" => "build", "review_round" => 2}})
      end
    end

    it "reports budget_spent as nothing, naming the round held" do
      hold_round("budget_spent", "budget_hold")

      row = only_row(sweep.call)
      expect(row).to include("outcome" => "nothing", "reason" => "budget_spent")
      expect(row["message"]).to start_with("review round 2 of step build was not started: the run's token budget is used. Resume it with --extra-tokens N")
    end

    it "reports run_timed_out as nothing, naming the round held" do
      hold_round("run_timed_out", "timeout_hold")

      row = only_row(sweep.call)
      expect(row).to include("outcome" => "nothing", "reason" => "run_timed_out")
      expect(row["message"]).to start_with("review round 2 of step build was not started: the run's time limit is used. Resume it with --extra-time DURATION")
    end
  end

  describe "a step being reviewed" do
    let(:tmux) { FakeTmux.new(sessions: ["app"], session_name: "app") }
    let(:orphans) { Workspace::WorkflowReviewOrphans.new(tmux: tmux, store: store, panes: panes) }
    subject(:sweep) { sweep_with(orphans: orphans) }

    before { allow(guard).to receive(:round_snapshot).and_return({"head" => "1" * 40, "tree_sha256" => "t"}) }

    def review(round = {}, **run_fields)
      begin_run
      edit_run(store, "wr_1") do |run|
        run["steps"]["build"].merge!("state" => "reviewing", "review_rounds" => 1,
          "review" => {"round" => 1, "delivery" => nil, "started_at" => now.first.utc.iso8601(3), "delivered_at" => now.first.utc.iso8601(3),
                       "pane" => "%9", "window" => "@9", "server_pid" => "100", "redeliveries" => 0}.merge(round))
        run.merge!(run_fields)
      end
    end

    def review_pane_shows(state, idle_seconds:)
      panes.rows["%9"] = {"pane_id" => "%9", "kind" => "claude", "state" => state, "idle_seconds" => idle_seconds, "state_since" => now.first.utc.iso8601, "review" => "wr_1:build:1"}
    end

    def stored_round = stored_run(store, "wr_1")["steps"]["build"]["review"]

    it "leaves a round stopped for a person alone, and starts no daemon for it" do
      review({}, "state" => "waiting", "reason" => {"code" => "review_incomplete", "since" => now.first.utc.iso8601, "details" => {"step" => "build"}})
      panes.daemon = false
      before = stored_run(store, "wr_1")

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "held")
      expect(row["message"]).to eq("review round 1 of step build stopped (review_incomplete); a person decides it")
      expect(panes.respawns).to be_empty
      expect(stored_run(store, "wr_1")).to eq(before)
    end

    it "starts a missing daemon for a round still going" do
      review
      panes.daemon = false

      expect(only_row(sweep.call)).to include("outcome" => "respawned", "cause" => "daemon_down")
    end

    it "reads the verdicts of a round whose review pane is gone, writing step_stalled with the round, and stops it when they fall short" do
      review
      panes.gone << "%9"

      expect(only_row(sweep.call(dry_run: true))).to include("outcome" => "dry_run", "cause" => "pane_gone", "action" => "evaluate")
      row = only_row(sweep.call)

      expect(row).to include("outcome" => "evaluated", "cause" => "pane_gone", "action" => "evaluate")
      # No verdict reader is wired here, so the round reads incomplete.
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "review_incomplete")
      expect(events.find { |each| each["type"] == "step_stalled" }).to include("cause" => "pane_gone", "round" => 1, "pane" => "%9")
    end

    it "reads the verdicts of a round whose review pane shows a shell where its agent was" do
      review
      panes.rows["%9"] = {"pane_id" => "%9", "kind" => "shell", "state" => "idle", "idle_seconds" => Workspace::WorkflowPanes::AGENT_GONE_AFTER}

      expect(only_row(sweep.call)).to include("outcome" => "evaluated", "cause" => "agent_gone")
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "review_incomplete")
    end

    it "decides nothing when it can't tell what became of the review pane, as for a round that recorded no tmux server" do
      review({"server_pid" => nil})
      panes.gone << "%9"
      before = stored_run(store, "wr_1")

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "unknown")
      expect(stored_run(store, "wr_1")).to eq(before)
    end

    it "delivers a round lost with a restarted tmux server again, counting it against redeliver" do
      review
      panes.restarted << "%9"

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "redelivered", "cause" => "server_restarted")
      expect(stored_round).to include("round" => 1, "delivery" => "delivering", "redeliveries" => 1)
      expect(stored_round).not_to include("pane", "window", "server_pid")
      expect(stored_run(store, "wr_1")["reason"]).to be_nil
    end

    it "reports no act on a paused round whose tmux server restarted or whose delivery again is due" do
      review
      engine.pause("wr_1", actor: "person")
      panes.restarted << "%9"
      before = stored_run(store, "wr_1")

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "paused")
      expect(row["message"]).to include("review round 1 of step build")
      expect(stored_run(store, "wr_1")).to eq(before)

      edit_run(store, "wr_1") { |run| run["steps"]["build"]["review"].merge!("delivery" => "delivering", "pane" => nil) }
      advance(Workspace::WorkflowTransitions::DELIVERY_WINDOW + 1)
      before = stored_run(store, "wr_1")

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "paused")
      expect(stored_run(store, "wr_1")).to eq(before)
      expect(panes.kicks.size).to eq(1)
    end

    it "decides a round whose review turn ended unseen once its pane has been idle for the stall" do
      review
      advance(1500)
      review_pane_shows("idle", idle_seconds: 600)
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "reviewing")
      review_pane_shows("idle", idle_seconds: 1500)

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "evaluated", "cause" => "idle_turn_over", "action" => "evaluate")
      # No verdict reader is wired here, so the round reads incomplete.
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "review_incomplete")
      expect(events.find { |each| each["type"] == "step_stalled" }).to include("cause" => "idle_turn_over", "round" => 1, "idle_for" => 1500)
    end

    it "says waiting_permission for a review pane that waits on a permission dialog, before the limit" do
      review
      advance(1500)
      review_pane_shows("waiting", idle_seconds: 1500)
      panes.rows["%9"]["waiting_reason"] = "waiting_permission"
      panes.rows["%9"]["waits"] = [{"agent_id" => "a1", "permission" => true, "since" => (now.first - 1400).utc.iso8601}]

      row = only_row(sweep_with(permission_wait_limit: -> { 3600 }).call)

      expect(row).to include("outcome" => "nothing", "reason" => "waiting_permission")
      expect(row["message"]).to include("has waited 23m at a permission dialog")
    end

    it "decides a round whose review pane sat at a dialog past the limit on its verdicts, marking it so no reviewer runs again" do
      review
      advance(4000)
      review_pane_shows("waiting", idle_seconds: 3800)
      panes.rows["%9"]["waiting_reason"] = "waiting_permission"
      panes.rows["%9"]["waits"] = [{"agent_id" => "a1", "permission" => true, "since" => (now.first - 3700).utc.iso8601}]

      row = only_row(sweep_with(permission_wait_limit: -> { 3600 }).call)

      # No verdict reader is wired here, so the round reads incomplete and stops for a person.
      expect(row).to include("outcome" => "stopped", "cause" => "permission_wait", "action" => "evaluate")
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "review_incomplete")
      expect(stored_run(store, "wr_1")["reason"]["details"]["problem"]).to include("sat at a dialog nobody answered")
      expect(stored_round.dig("sweep", "stalled")).to include("permission_wait")
      expect(events.find { |each| each["type"] == "step_stalled" }).to include("cause" => "permission_wait", "round" => 1, "waited" => 3700, "limit" => 3600)
    end

    it "leaves a review pane that waits for an answer alone" do
      review
      advance(1500)
      review_pane_shows("waiting", idle_seconds: 1500)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "prompt")
    end

    it "hands a round whose delivery lapsed with no holder to tick, which delivers it again, and stops it once redeliver is spent" do
      review({"delivery" => "delivering", "pane" => nil})
      advance(Workspace::WorkflowTransitions::DELIVERY_WINDOW - 1)
      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "delivering")
      advance(2)

      expect(only_row(sweep.call)).to include("outcome" => "redelivered", "cause" => "round_undelivered", "action" => "redeliver")
      expect(stored_round).to include("delivery" => "delivering", "redeliveries" => 1)

      edit_run(store, "wr_1") { |run| run["steps"]["build"]["review"]["redeliveries"] = run["definition"]["redeliver"] }
      advance(Workspace::WorkflowTransitions::DELIVERY_WINDOW + 1)
      row = only_row(sweep.call)

      expect(row).to include("outcome" => "stopped", "cause" => "round_undelivered", "action" => "stop")
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "review_incomplete")
    end

    it "reads the verdicts of a round whose line may have been typed when its pane then shows a shell, rather than delivering it again" do
      typed = {"code" => "connection_failed", "message" => "daemon gone", "at" => now.first.utc.iso8601, "typed" => true}
      review({"delivery" => "failed", "failure" => typed, "kick_at" => now.first.utc.iso8601(3)})
      panes.rows["%9"] = {"pane_id" => "%9", "kind" => "shell", "state" => "idle", "idle_seconds" => Workspace::WorkflowPanes::AGENT_GONE_AFTER}
      advance(61)

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "evaluated", "cause" => "agent_gone")
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "review_incomplete")
    end

    it "hands a round whose line may have been typed to tick past the short wait, and leaves one whose reviewer is at work" do
      typed = {"code" => "connection_failed", "message" => "daemon gone", "at" => now.first.utc.iso8601, "typed" => true}
      review({"delivery" => "failed", "failure" => typed, "kick_at" => now.first.utc.iso8601(3)})
      review_pane_shows("working", idle_seconds: 0)
      advance(Workspace::WorkflowTransitions::DELIVERY_WINDOW + Workspace::WorkflowDefinition.stall(stored_run(store, "wr_1")["definition"]).to_i + 1)

      expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "reviewing", "cause" => "round_maybe_typed")
      expect(stored_run(store, "wr_1")["reason"]).to be_nil

      panes.rows.delete("%9")
      row = only_row(sweep.call)

      expect(row).to include("outcome" => "evaluated", "cause" => "round_maybe_typed")
      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "review_incomplete")
    end

    it "decides a round whose line may have been typed in tick once its pane shows a shell" do
      typed = {"code" => "connection_failed", "message" => "daemon gone", "at" => now.first.utc.iso8601, "typed" => true}
      review({"delivery" => "failed", "failure" => typed, "kick_at" => now.first.utc.iso8601(3)})
      panes.rows["%9"] = {"pane_id" => "%9", "kind" => "shell", "state" => "idle", "idle_seconds" => Workspace::WorkflowPanes::AGENT_GONE_AFTER}
      advance(61)

      engine.tick("wr_1", actor: "daemon")

      expect(stored_run(store, "wr_1")["reason"]).to include("code" => "review_incomplete")
    end

    it "waits out the backoff of a round whose delivery failed" do
      review({"delivery" => "failed", "pane" => nil, "failure" => {"code" => "agent_not_ready", "message" => "not ready", "at" => now.first.utc.iso8601}})

      row = only_row(sweep.call)

      expect(row).to include("outcome" => "nothing", "reason" => "backoff", "cause" => "round_undelivered")
      expect(row["message"]).to include("was not delivered (agent_not_ready)", "in 60 seconds")
    end

    it "closes a review window whose run is over, with a row of its own, and only reports it on a dry run" do
      review
      engine.cancel("wr_1", actor: "person")
      tmux.review_window_list = [{window: "@9", name: "review-build", review: "wr_1:build:1", pane: "%9", pid: 9}]

      dry = sweep.call(dry_run: true)
      expect(dry).to contain_exactly(include("outcome" => "dry_run", "cause" => "orphan_review_window", "action" => "close_window", "run_id" => "wr_1"))
      expect(tmux.killed_windows).to be_empty

      rows = sweep.call

      expect(rows).to contain_exactly(include("outcome" => "closed", "cause" => "orphan_review_window", "workspace" => "app.worktree-x", "step" => "build"))
      expect(rows.first["message"]).to include("review window @9", "its run is over")
      expect(tmux.killed_windows).to eq(["@9"])
    end

    it "looks at every workspace's session on a bare sweep, and only the named workspace's with --name" do
      review
      engine.cancel("wr_1", actor: "person")
      tmux = FakeTmux.new(sessions: %w[app other], session_name: "app")
      tmux.review_windows_by_session = {"app" => [{window: "@1", name: "review-build", review: "wr_1:build:1", pane: "%1", pid: 1}],
                                        "other" => [{window: "@2", name: "review-build", review: "wr_404:build:1", pane: "%2", pid: 2}]}
      sweeping = sweep_with(orphans: Workspace::WorkflowReviewOrphans.new(tmux: tmux, store: store, panes: panes))

      expect(sweeping.call(workspace: "app.worktree-x", dry_run: true).map { |each| each["run_id"] }).to eq(["wr_1"])
      rows = sweeping.call(dry_run: true)
      expect(rows.map { |each| [each["run_id"], each["outcome"]] }).to contain_exactly(["wr_1", "dry_run"], ["wr_404", "nothing"])
    end

    it "reports a window whose run this store does not have and never closes it, as when it is another state directory's" do
      tmux.review_window_list = [{window: "@2", name: "review-build", review: "wr_404:build:1", pane: "%2", pid: 2}]

      rows = sweep.call

      expect(rows).to contain_exactly(include("outcome" => "nothing", "reason" => "unconfirmed", "run_id" => "wr_404", "cause" => "orphan_review_window"))
      expect(rows.first["message"]).to include("tmux kill-window -t @2")
      expect(tmux.killed_windows).to be_empty
    end

    it "leaves a window another run store stamped, as a scheduler's sweep with another state directory must" do
      review
      engine.cancel("wr_1", actor: "person")
      tmux.review_window_list = [{window: "@9", name: "review-build", review: "wr_1:build:1", pane: "%9", pid: 9, store: "0ther0ther0ther0"}]

      expect(sweep.call).to eq([])
      expect(tmux.killed_windows).to be_empty
    end

    it "asks allow before closing a left-over window of a run it has" do
      review
      engine.cancel("wr_1", actor: "person")
      tmux.review_window_list = [{window: "@9", name: "review-build", review: "wr_1:build:1", pane: "%9", pid: 9, store: store.stamp}]

      rows = sweep.call(allow: ->(_run) { "a person is looking at it" })

      expect(rows).to contain_exactly(include("outcome" => "nothing", "reason" => "refused", "run_id" => "wr_1"))
      expect(tmux.killed_windows).to be_empty
    end

    it "still decides an idle review turn from the daemon's pane row when tmux can't say what became of the pane" do
      review({"server_pid" => nil})
      advance(1500)
      review_pane_shows("idle", idle_seconds: 1500)

      expect(only_row(sweep.call)).to include("outcome" => "evaluated", "cause" => "idle_turn_over")
    end

    describe "a round past a time limit" do
      # Bound once the run's author pane is, as a round's delivery binds it.
      def bind_reviewer = panes.bind(workspace: "app.worktree-x", pane: "%9", run_id: "wr_1", role: "reviewer")

      it "leaves the time the run was paused out of the round's review.timeout" do
        review
        bind_reviewer
        engine.pause("wr_1", actor: "person")
        advance(7200)
        engine.unpause("wr_1", actor: "person")
        advance(60)
        review_pane_shows("working", idle_seconds: 0)

        expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "reviewing")
        expect(pressed).to be_empty

        advance(Workspace::WorkflowReviewSpec::DEFAULT_TIMEOUT - 59)
        expect(only_row(sweep.call)).to include("outcome" => "interrupted", "cause" => "review_timed_out")
      end

      it "claims, presses in the review pane and confirms once for a round past its review.timeout, then decides the turn the press ends on its verdicts" do
        review
        bind_reviewer
        advance(Workspace::WorkflowReviewSpec::DEFAULT_TIMEOUT + 1)
        review_pane_shows("working", idle_seconds: 0)

        expect(only_row(sweep.call(dry_run: true))).to include("outcome" => "dry_run", "cause" => "review_timed_out", "action" => "interrupt")
        expect(pressed).to be_empty
        row = only_row(sweep.call)

        expect(row).to include("outcome" => "interrupted", "cause" => "review_timed_out", "action" => "interrupt")
        expect(pressed).to eq([["app.worktree-x", "%9", Workspace::AgentProvider.find("claude").interrupt_keys]])
        expect(stored_round["sweep"]).to include("interrupt" => include("state" => "sent"))
        expect(events.select { |each| each["type"] == "step_stalled" }).to contain_exactly(include("cause" => "review_timed_out", "round" => 1, "pane" => "%9", "timeout" => Workspace::WorkflowReviewSpec::DEFAULT_TIMEOUT))
        expect(events.select { |each| each["type"] == "step_recovered" }).to contain_exactly(include("action" => "interrupted", "cause" => "review_timed_out", "round" => 1))

        expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "already_interrupted")
        expect(pressed.size).to eq(1)

        advance(10)
        review_pane_shows("idle", idle_seconds: 10)
        decided = only_row(sweep.call)

        expect(decided).to include("outcome" => "evaluated", "cause" => "interrupted")
        reason = stored_run(store, "wr_1")["reason"]
        expect(reason).to include("code" => "review_incomplete")
        expect(reason.dig("details", "problem")).to include("past its #{Workspace::WorkflowReviewSpec::DEFAULT_TIMEOUT} second review timeout", "Its window is kept")
        expect(stored_run(store, "wr_1")["steps"]["build"]["state"]).to eq("reviewing")
        expect(tmux.killed_windows).to be_empty
      end

      it "presses in the review pane, never the author's, for a run past its timeout with timeout_action: interrupt, and once more for the round's own timeout" do
        begin_run(flow(run_timeout: "1h", run_action: "interrupt"))
        advance(3601)
        edit_run(store, "wr_1") do |run|
          run["steps"]["build"].merge!("state" => "reviewing", "review_rounds" => 1,
            "review" => {"round" => 1, "delivery" => nil, "started_at" => now.first.utc.iso8601(3), "delivered_at" => now.first.utc.iso8601(3),
                         "pane" => "%9", "window" => "@9", "server_pid" => "100", "redeliveries" => 0})
        end
        bind_reviewer
        pane_shows("working")
        review_pane_shows("working", idle_seconds: 0)

        row = only_row(sweep.call)

        expect(row).to include("outcome" => "interrupted", "cause" => "run_timed_out")
        expect(pressed.map { |_, pane, _| pane }).to eq(["%9"])
        expect(stored_round["sweep"]).to include("run_interrupt" => include("state" => "sent"))
        expect(stored_run(store, "wr_1")["sweep"].to_h).not_to include("run_interrupt")
        expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "already_interrupted", "cause" => "run_timed_out")

        advance(Workspace::WorkflowReviewSpec::DEFAULT_TIMEOUT + 1)
        expect(only_row(sweep.call)).to include("outcome" => "interrupted", "cause" => "review_timed_out")
        expect(pressed.map { |_, pane, _| pane }).to eq(["%9", "%9"])
        expect(only_row(sweep.call)).to include("outcome" => "nothing", "reason" => "already_interrupted")

        review_pane_shows("idle", idle_seconds: 10)
        expect(only_row(sweep.call)).to include("outcome" => "evaluated", "cause" => "interrupted")
        reason = stored_run(store, "wr_1")["reason"]
        expect(reason).to include("code" => "review_incomplete")
        expect(stored_run(store, "wr_1")["state"]).not_to eq("cancelled")
      end
    end

    it "closes a window its going run's round does not use, and leaves the one it does" do
      review
      tmux.review_window_list = [{window: "@9", name: "review-build", review: "wr_1:build:1", pane: "%9", pid: 9},
        {window: "@5", name: "review-build", review: "wr_1:build:1", pane: "%5", pid: 5}]
      review_pane_shows("working", idle_seconds: 0)

      rows = sweep.call

      expect(rows.map { |each| each["outcome"] }).to contain_exactly("nothing", "closed")
      expect(tmux.killed_windows).to eq(["@5"])
    end
  end
end
