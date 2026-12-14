require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"

# A hung agent turn from the pane's screen to what a person is told. The agent daemon's parts (session monitor, restart
# and interrupt desks, pane registry), WorkflowPanes, the engine, the sweep and status are real and wired as the daemon
# and the CLI wire them, over a fake tmux, a hand-built process table and one fake clock. Only what the agent does
# (its screen, its hooks, its processes) is scripted, and the two sockets are calls.
RSpec.describe "A hung agent turn, end to end" do
  around do |example|
    home = ENV["HOME"]
    Dir.mktmpdir("hung-turn") do |dir|
      @dir = ENV["HOME"] = File.realpath(dir)
      example.run
    end
  ensure
    ENV["HOME"] = home
  end

  let(:start) { Time.utc(2026, 12, 4, 12, 0, 0) }
  let(:now) { [start] }
  let(:clock) { Struct.new(:source) { def now = source[0] }.new(now) }
  let(:worktree) { File.join(@dir, "app") }
  let(:runs_dir) { File.join(@dir, "runs") }
  let(:archive_dir) { File.join(@dir, "archive") }
  let(:config) { Workspace::Config.new }
  # The global config file, empty unless an example sets something, so each default is the shipped one.
  let(:global) { {} }
  let(:workflow_config) do
    Workspace::WorkflowConfig.new(config_resolver: Workspace::ConfigResolver.new(project_settings: instance_double(Workspace::ProjectSettings, load_global: global)))
  end

  # The agent's pane. A shell, the agent in it, and an MCP server the agent started long before its turn.
  let(:processes) { [process(200, 1, "-zsh", start - 7200), process(250, 200, "claude", start - 3600), process(260, 250, "node /mcp/server.js", start - 3590)] }
  let(:spinning) { [false] }
  let(:tmux_class) do
    Class.new(Interceptable.subclass(FakeTmux, :send_key)) do
      def pane_slot(_pane_id) = "app:0.1"
    end
  end
  let(:tmux) do
    tmux_class.new(sessions: ["app"], session_name: "app", pane_sessions: {"%5" => "app"},
      details: [{id: "%5", window: 0, index: 1, pid: 200, command: "node", cwd: worktree, title: "Claude"}])
  end
  let(:context_reader) { RecordingContextReader.new(reading: {pct: 40, error: nil, updated_at: start.iso8601, session_id: "s1"}) }

  let(:bindings) { Workspace::PaneBindings.new(path: File.join(@dir, "bindings.json")) }
  let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }, id_generator: -> { "wr_1" }) }

  # Each daemon started, the running one last: its parts and the registry that holds its panes' claims.
  let(:daemons) { [] }
  let(:workers) { [] }
  let(:parts_for) do
    monitor_factory = Workspace::SessionMonitorBuilder.new(tmux: tmux, logger: Workspace::Logger.new, error_output: StringIO.new, scan_slots: nil,
      event_log: event_log, turn_stuck_after: -> { workflow_config.turn_stuck_after },
      monitor_factory: ->(**given) { Workspace::SessionMonitor.new(**given, clock: clock) },
      process_tree_factory: ->(**) { instance_double(Workspace::ProcessTree).tap { |tree| allow(tree).to receive(:snapshot) { Workspace::ProcessTree::Snapshot.new(processes.dup) } } })
    Workspace.build_agentd_parts(tmux: tmux, config: config, work_coordinator_client: RecordingCoordinatorClient.new, pipeline_config: RecordingPipelineConfig.new,
      pipeline_state: RecordingPipelineState.new, session_monitor_factory: monitor_factory, event_log: event_log, context_reader: context_reader,
      pane_bindings: bindings, workflow_store: store, clock: -> { now.first }, error_output: StringIO.new,
      agent_restart_factory: ->(**given) do
        Workspace::AgentRestart.new(panes: Workspace::PaneFactory.new(tmux: tmux, session_name: "app"), context_reader: context_reader,
          clock: -> { now.first.to_f }, wall_clock: -> { now.first }, sleeper: ->(seconds) { pass(seconds) }, **given)
      end)
  end
  let(:event_log) { Workspace::EventLog.new(config: config, clock: clock, error_output: StringIO.new) }

  # What the sweep asks the daemon, and the daemon's answers, as JSON both ways.
  let(:asked) { [] }
  let(:snapshot_client) do
    instance_double(Workspace::AgentSnapshotClient).tap do |client|
      allow(client).to receive(:fetch) { over_the_wire(daemon.monitor.snapshot) }
      allow(client).to receive(:exchange_message) do |_workspace, message, **|
        asked << message["type"]
        over_the_wire(daemon.turn_interrupt_desk.interrupt(over_the_wire(message)))
      end
    end
  end
  # A connection to the daemon's restart desk, whose worker runs when the caller reads the reply.
  let(:connection_class) do
    Class.new do
      def initialize(desk, workers)
        @desk = desk
        @workers = workers
        @reply = StringIO.new
      end

      def puts(line) = @desk.handle(JSON.parse(line), @reply)

      def wait_readable(_timeout) = self

      def gets
        @workers.shift.call until @workers.empty?
        @reply.string.lines.first
      end

      def close = nil
    end
  end
  let(:panes) do
    locator = instance_double(Workspace::PaneLocator, locate: {id: "%5", session: "app", window: 0, index: 1})
    Workspace::WorkflowPanes.new(config: instance_double(Workspace::Config, agent_socket_path: "/run/app.sock", agent_running?: true), bindings: bindings, tmux: tmux, locator: locator,
      binder: Workspace::Commands::Binding.new(bindings: bindings, locator: locator, tmux: tmux, output: StringIO.new), snapshot_client: snapshot_client,
      agent_ensurer: ->(name:) { Workspace::Commands::EnsureAgent::Result.new(:running) }, connector: ->(_path) { connection_class.new(daemon.restart_desk, workers) },
      clock: -> { now.first }, sleeper: ->(seconds) { pass(seconds) }, error_output: StringIO.new)
  end

  let(:alerted) { [] }
  let(:alerts) do
    Workspace::WorkflowAlerts.new(alert_config: instance_double(Workspace::AlertConfig, for_workspace: {notify: "notify-me", workflow: %w[stalled]}),
      spawner: ->(_argv, env, _log) { alerted << env["WORKSPACE_ALERT_CAUSE"] }, clock: -> { now.first })
  end
  let(:git) { FakeGit.new(worktree_branch: "feature/x") }
  let(:gate_note) { Workspace::WorkflowGateNote.new(notes: instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")})) }
  let(:engine) do
    lock_namespace = instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "app", dir: File.join(@dir, "locks")})
    Workspace.build_workflow_engine(store: store, composer: FakeStepComposer.new, panes: panes, alerts: alerts, git: git, gate_note: gate_note,
      resources: Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: RunFileLiveness.new(runs_dir), wall_clock: -> { now.first.to_i }),
      checker: ->(**) { {exit_code: 0, timed_out: false} }, commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "true", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")),
      guard: instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40),
      excludes: Workspace::GitExclude.new(git: git), clock: -> { now.first })
  end
  let(:sweep) do
    interrupter = ->(_workspace, pane, keys) { keys.each { |key| tmux.send_key("app", pane, key) } }
    Workspace::WorkflowSweep.new(store: store, engine: engine, panes: panes, interrupter: interrupter, default_stall: -> { workflow_config.default_stall }, clock: -> { now.first },
      reviews: Workspace::WorkflowReviewSweep.new(engine: engine, panes: panes, interrupter: interrupter, clock: -> { now.first }),
      stuck: Workspace::WorkflowStuckSweep.new(engine: engine, mode: -> { workflow_config.turn_stuck }, client: snapshot_client, panes: panes, clock: -> { now.first }))
  end
  let(:status) do
    Workspace::WorkflowStatus.new(store: store, panes: panes, snapshot_client: snapshot_client, gate_note: gate_note,
      ask_store_for: ->(_workspace) { instance_double(Workspace::AskStore, list: []) }, clock: -> { now.first })
  end

  # The agent has ended an earlier turn and waits at its input box. A line typed there begins a turn.
  before do
    FileUtils.mkdir_p(worktree)
    tmux.screen_script = -> { screen }
    tmux.on_deliver = ->(_text) { begin_turn }
    start_daemon
    hook("session_start", source: "startup")
    hook("user_prompt")
    hook("stop")
    pass(60)
  end

  after { EventKeysCheck.verify!(runs_dir, archive_dir) }

  def process(pid, ppid, args, started)
    {pid: pid, ppid: ppid, command: args.split.first, args: args, lstart: started.strftime("%a %b %e %H:%M:%S %Y")}
  end

  # The spinner's clock moves with the time, so a running turn's screen is never still.
  def screen
    turn = spinning[0] ? "✽ Frosting… (#{(now.first - start).to_i}s · ↓ 1.4k tokens)" : "✻ Churned for 22s · done 9:59 AM"
    [turn, "", "─" * 40, "❯ ", "─" * 40, "  [Model] example status", ""].join("\n")
  end

  def over_the_wire(document) = JSON.parse(JSON.generate(document))

  def daemon = daemons.last.first

  def registry = daemons.last.last

  def start_daemon
    claims = Workspace::RestartRegistry.new(spawn: ->(&work) {
      workers << work
      Thread.current
    })
    parts = parts_for.call(workspace: "app", session_name: "app", delivery_lock: Mutex.new, registry: claims, recovering: ->(_pane_id) { false })
    daemons << [parts, claims]
    scan
  end

  def scan
    @scanned_at = now.first
    tmux.captured_output = screen
    daemon.monitor.scan
  end

  # Lets time go by, with the daemon's scan every 10 seconds.
  def pass(seconds)
    finish = now.first + seconds
    while @scanned_at + 10 <= finish
      now[0] = @scanned_at + 10
      scan
    end
    now[0] = finish
  end

  # The same with a sweep every 5 minutes, as the daemon starts them. Answers the sweep's rows for the run.
  def pass_with_sweeps(count)
    Array.new(count) do
      pass(300)
      sweep.call.first
    end
  end

  def hook(name, **fields)
    daemon.hook_fanout.session_event({"event" => name, "pane_id" => "%5", "session_id" => "s1", "agent_kind" => "claude"}.merge(fields.transform_keys(&:to_s)))
  end

  def begin_turn
    spinning[0] = true
    hook("user_prompt")
  end

  # Something in the turn that explains its silence.
  def open_work(work)
    case work
    when "a child process started during the turn" then processes << process(270, 250, "sh -c sleep", now.first)
    when "an open tool" then hook("tool_start", tool: "Bash", tool_use_id: "t1")
    when "a running sub-agent"
      hook("subagent_start", tool: "Agent", tool_use_id: "t1", description: "look around")
      hook("tool_use", tool: "Agent", tool_use_id: "t1")
    end
  end

  def flow(context: "continue")
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
      steps:
        build:
          prompt: Build it.
          context: #{context}
        verify:
          prompt: Verify it.
          context: continue
    YAML
  end

  def begin_run(**options) = engine.start(actor: "person", definition: flow(**options), workspace: "app", worktree: worktree, inputs: {}, pane: "%5")

  # The run's step `build`, its line typed, in a turn that then goes silent until the daemon marks the pane.
  def hang_the_step
    begin_run
    pass(1900)
    expect(row).to include("turn_stuck" => true)
  end

  def row = daemon.monitor.snapshot["panes"].find { |pane| pane["pane_id"] == "%5" }

  def run = stored_run(store, "wr_1")

  def attempts = run["steps"]["build"]["attempts"]

  def events(type) = File.readlines(store.events_path("wr_1")).map { |line| JSON.parse(line) }.select { |event| event["type"] == type && event["cause"] == "turn_stuck" }

  def shown = status.run("wr_1")["runs"].first

  def needs = Workspace::WorkflowNeedsMe.new(clock: -> { now.first }).rows([shown])

  def goal
    member = {"plan" => nil, "spine" => nil, "running" => true, "daemon" => {"up" => true}, "questions" => []}
    Workspace::GoalState.new(name: "app", member: member, run: shown, turn: Workspace::GoalLevels.turn_of(row), pane: row, plan_present: false)
  end

  def keys = tmux.sent_key_names.map { |sent| sent.values_at(:pane, :key) }

  describe "the acceptance criteria" do
    it "marks a pane whose spinner moves past the limit with no event, though its agent has an MCP server older than the turn" do
      begin_run
      pass(1800)
      expect(row).to include("state" => "working", "turn_stuck" => false)

      pass(100)

      expect(row).to include("state" => "working", "turn_stuck" => true)
      expect(shown["current"]["stuck"]).to include("cause" => "turn_stuck", "pane" => "%5", "turn_stuck_state" => "hung")
    end

    ["a child process started during the turn", "an open tool", "a running sub-agent"].each do |work|
      it "does not mark a pane just as silent whose agent has #{work}" do
        begin_run
        pass(60)
        open_work(work)

        pass(7200)

        expect(row).to include("state" => "working", "turn_stuck" => false)
        expect(shown["current"]).not_to have_key("stuck")
      end
    end

    it "says the pane is hung, not only pane_busy, for a step line that waits on it" do
      begin_turn
      pass(60)
      begin_run
      expect(shown["current"]["reason"]["details"]).to include("error" => "pane_busy", "message" => include("in the middle of a turn"))
      expect(shown["current"]["reason"]["details"]).not_to have_key("turn_stuck")

      pass_with_sweeps(7)

      expect(shown["current"]["reason"]["details"]).to include("error" => "pane_busy", "turn_stuck" => true, "turn_stuck_state" => "hung")
      expect(needs).to contain_exactly(include("code" => "waiting_you", "detail" => "turn_stuck"))

      engine.resume("wr_1", actor: "person")

      expect(run["reason"]["details"]).to include("error" => "pane_busy", "reason" => "turn_stuck", "message" => include("the agent in pane %5 looks hung", "Try Escape in pane %5"))
      expect(tmux.texts).to be_empty
    end

    it "types, presses and asks for nothing with the default setting, and tells once" do
      hang_the_step
      typed = tmux.texts.dup

      rows = pass_with_sweeps(4)
      engine.tick("wr_1", actor: "daemon")

      expect(rows.first).to include("outcome" => "recorded", "cause" => "turn_stuck")
      expect(rows.drop(1)).to all(include("reason" => "already_recorded", "cause" => "turn_stuck"))
      expect(alerted).to eq(["turn_stuck"])
      expect(typed.size).to eq(1)
      expect(tmux.texts).to eq(typed)
      expect(keys).to be_empty
      expect(asked).to be_empty
    end

    it "has the daemon press once for each attempt with interrupt, under the claim that keeps two restarters off a pane" do
      global["workflows"] = {"turn_stuck" => "interrupt"}
      others = []
      tmux.on(:send_key) do |original, *args|
        others << [registry.claim_pending("%5"), registry.claim_for_recovery("%5")]
        original.call(*args)
      end
      hang_the_step

      registry.claim_pending("%5")
      expect(sweep.call.first).to include("reason" => "interrupt_refused", "message" => include("restart_in_progress"))
      expect(keys).to be_empty
      registry.abandon_pending("%5")

      expect(sweep.call.first).to include("outcome" => "interrupted", "cause" => "turn_stuck")
      pass_with_sweeps(3)
      expect(keys).to eq([["%5", "Escape"]])

      engine.resume("wr_1", actor: "person", from: "build")
      expect(attempts.size).to eq(2)
      pass_with_sweeps(3)

      expect(keys).to eq([["%5", "Escape"]] * 2)
      expect(others).to eq([[false, nil]] * 2)
      expect(registry.held?("%5")).to be(false)
      expect(asked).to eq(["interrupt_turn"] * 3)
      expect(tmux.texts.size).to eq(1)
    end

    # The longest silence measured in a healthy turn is 3.6 minutes (docs/README.workflow.md, "What counts as a hung turn").
    it "leaves a long thinking turn with no tool calls alone, at eight times the longest silence measured, twice over" do
      begin_run

      2.times do
        pass(8 * 3.6 * 60)
        expect(row).to include("state" => "working", "turn_stuck" => false)
        hook("tool_start", tool: "Read", tool_use_id: "t1")
        hook("tool_use", tool: "Read", tool_use_id: "t1")
      end

      expect(sweep.call.first).to include("outcome" => "nothing", "reason" => "healthy")
      expect(shown["current"]).not_to have_key("stuck")
      expect(alerted).to be_empty
    end
  end

  it "marks a pane whose turn's Stop came before the hang, and keeps its step running" do
    begin_run
    pass(60)
    hook("stop")

    rows = pass_with_sweeps(8)

    expect(row).to include("state" => "done", "turn_stuck" => true)
    expect(rows.last).to include("cause" => "turn_stuck")
    expect(shown["current"]).to include("step" => "build", "state" => "running", "flags" => [], "stuck" => include("cause" => "turn_stuck"))
    expect(attempts).to contain_exactly(satisfy("be still open") { |attempt| !attempt.key?("ended_at") })
    expect(alerted).to eq(["turn_stuck"])
  end

  it "still says hung after a new daemon reads the same screen, and after a resume there, until an event arrives" do
    hang_the_step
    sweep.call
    since = run["hung_panes"]["%5"]["since"]

    start_daemon
    pass_with_sweeps(8)

    expect(row).to include("turn_stuck" => false, "unstuck_at" => nil)
    expect(shown["current"]["stuck"]).to include("cause" => "turn_stuck", "since" => since, "turn_stuck_state" => "standing")
    expect(needs).to contain_exactly(include("code" => "stalled", "detail" => "turn_stuck"))
    expect(events("step_recovered")).to be_empty

    engine.resume("wr_1", actor: "person", from: "build")
    pass_with_sweeps(8)

    expect(attempts.size).to eq(2)
    expect(shown["current"]["reason"]["details"]).to include("error" => "pane_busy", "turn_stuck" => true, "turn_stuck_since" => since, "turn_stuck_state" => "standing")
    expect(needs).to contain_exactly(include("code" => "waiting_you", "detail" => "turn_stuck"))
    expect(events("step_recovered")).to be_empty
    expect(events("step_stalled").size).to eq(1)
    expect(tmux.texts.size).to eq(1)

    hook("notification", message: "hello")
    sweep.call

    expect(events("step_recovered")).to contain_exactly(include("action" => "unstuck", "pane" => "%5", "since" => since))
    expect(shown["current"]["reason"]["details"]).not_to have_key("turn_stuck")
  end

  it "says hung everywhere for a /clear that hangs after its SessionEnd" do
    tmux.on_deliver = lambda do |_text|
      spinning[0] = true
      hook("session_end", reason: "clear")
    end
    begin_run(context: "fresh")
    expect(tmux.texts).to eq(["/clear"])
    expect(run["reason"]["details"]).to include("error" => "clear_not_confirmed")

    pass_with_sweeps(8)

    expect(shown["current"]["reason"]["details"]).to include("error" => "clear_not_confirmed", "turn_stuck" => true, "turn_stuck_state" => "hung")
    expect(needs).to contain_exactly(include("code" => "waiting_you", "detail" => "turn_stuck", "next_action" => include("action" => "focus")))
    expect(goal).to have_attributes(state: "stuck", waiting_on: "person")
    expect(alerted).to include("turn_stuck")
    expect(tmux.texts).to eq(["/clear"])
    expect(attempts.size).to eq(1)
  end
end
