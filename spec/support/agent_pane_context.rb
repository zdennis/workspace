require "tmpdir"
require "fileutils"
require "json"
require "stringio"

# One Claude Code pane and the workflow run bound to it, as the hung-turn and background-reminder specs share them. The
# agent daemon's parts (session monitor, restart, prompt and interrupt desks, pane registry), WorkflowPanes, the engine,
# the sweep and status are real and wired as the daemon and the CLI wire them, over a fake tmux, a hand-built process
# table and one fake clock. Only what the agent does (its screen, its hooks, its processes) is scripted, and the two
# sockets are calls.
RSpec.shared_context "an agent pane under real daemon parts" do
  # XDG_STATE_HOME goes too: the parallel runner sets it, and the examples would share one prompt queue file there.
  around do |example|
    saved = ENV.to_h.slice("HOME", "XDG_STATE_HOME")
    Dir.mktmpdir("agent-pane") do |dir|
      @dir = ENV["HOME"] = File.realpath(dir)
      ENV.delete("XDG_STATE_HOME")
      example.run
    end
  ensure
    ENV.update(saved)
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

  # Each daemon started, the running one last: its parts and the registry that holds its panes' claims.
  let(:daemons) { [] }
  let(:workers) { [] }

  # What a daemon, or a command it starts, builds for itself and loses when it ends: `start_daemon` forgets each, so the
  # next use builds it again over the same files.
  def built = (@built ||= {})

  def bindings = built[:bindings] ||= Workspace::PaneBindings.new(path: File.join(@dir, "bindings.json"))

  def store = built[:store] ||= Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }, id_generator: -> { "wr_1" })

  def event_log = built[:event_log] ||= Workspace::EventLog.new(config: config, clock: clock, error_output: StringIO.new)

  def panes = built[:panes] ||= build_panes

  def engine = built[:engine] ||= build_engine

  def sweep = built[:sweep] ||= build_sweep

  def status = built[:status] ||= build_status

  # Wakes the run; none unless a spec builds one.
  def build_nudger = nil

  def build_parts(**served)
    monitor_factory = Workspace::SessionMonitorBuilder.new(tmux: tmux, logger: Workspace::Logger.new, error_output: StringIO.new, scan_slots: nil,
      event_log: event_log, turn_stuck_after: -> { workflow_config.turn_stuck_after },
      monitor_factory: ->(**given) { Workspace::SessionMonitor.new(**given, clock: clock) },
      process_tree_factory: ->(**) { instance_double(Workspace::ProcessTree).tap { |tree| allow(tree).to receive(:snapshot) { Workspace::ProcessTree::Snapshot.new(processes.dup) } } })
    Workspace.build_agentd_parts(tmux: tmux, config: config, work_coordinator_client: RecordingCoordinatorClient.new, pipeline_config: RecordingPipelineConfig.new,
      pipeline_state: RecordingPipelineState.new, session_monitor_factory: monitor_factory, event_log: event_log, context_reader: context_reader,
      pane_bindings: bindings, workflow_store: store, workflow_nudger: build_nudger, clock: -> { now.first }, error_output: StringIO.new,
      prompt_queue_desk_factory: ->(workspace:, **given) do
        Workspace::PromptQueueDesk.new(panes: Workspace::PaneFactory.new(tmux: tmux, session_name: "app"), workspace: workspace, clock: clock,
          store: Workspace::PromptQueueStore.new(path: config.prompt_queue_path(workspace), clock: clock), sleeper: ->(seconds) { pass(seconds) },
          spawn: ->(&work) { work.call }, event_log: event_log, **given)
      end,
      agent_restart_factory: ->(**given) do
        Workspace::AgentRestart.new(panes: Workspace::PaneFactory.new(tmux: tmux, session_name: "app"), context_reader: context_reader,
          clock: -> { now.first.to_f }, wall_clock: -> { now.first }, sleeper: ->(seconds) { pass(seconds) }, **given)
      end).call(**served)
  end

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

  # A connection to the daemon's restart and prompt desks; a restart's worker runs when the caller reads the reply.
  let(:connection_class) do
    Class.new do
      def initialize(parts, workers)
        @parts = parts
        @workers = workers
        @reply = StringIO.new
      end

      def puts(line)
        message = JSON.parse(line)
        return @parts.restart_desk.handle(message, @reply) unless message["type"] == "prompt_send"
        @reply.puts(JSON.generate(@parts.queue_desk.send_prompt(message)))
      end

      def wait_readable(_timeout) = self

      def gets
        @workers.shift.call until @workers.empty?
        @reply.string.lines.first
      end

      def close = nil
    end
  end

  def build_panes
    locator = instance_double(Workspace::PaneLocator, locate: {id: "%5", session: "app", window: 0, index: 1})
    Workspace::WorkflowPanes.new(config: instance_double(Workspace::Config, agent_socket_path: "/run/app.sock", agent_running?: true), bindings: bindings, tmux: tmux, locator: locator,
      binder: Workspace::Commands::Binding.new(bindings: bindings, locator: locator, tmux: tmux, output: StringIO.new), snapshot_client: snapshot_client,
      agent_ensurer: ->(name:) { Workspace::Commands::EnsureAgent::Result.new(:running) }, connector: ->(_path) { connection_class.new(daemon, workers) },
      clock: -> { now.first }, sleeper: ->(seconds) { pass(seconds) }, error_output: StringIO.new)
  end

  let(:alerted) { [] }
  let(:alerts) do
    Workspace::WorkflowAlerts.new(alert_config: instance_double(Workspace::AlertConfig, for_workspace: {notify: "notify-me", workflow: %w[stalled]}),
      spawner: ->(_argv, env, _log) { alerted << env["WORKSPACE_ALERT_CAUSE"] }, clock: -> { now.first })
  end

  let(:git) { FakeGit.new(worktree_branch: "feature/x") }
  let(:gate_note) { Workspace::WorkflowGateNote.new(notes: instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")})) }

  def build_engine
    lock_namespace = instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "app", dir: File.join(@dir, "locks")})
    Workspace.build_workflow_engine(store: store, composer: FakeStepComposer.new, panes: panes, alerts: alerts, git: git, gate_note: gate_note,
      resources: Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: RunFileLiveness.new(runs_dir), wall_clock: -> { now.first.to_i }),
      checker: ->(**) { {exit_code: 0, timed_out: false} }, commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "true", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")),
      guard: instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40),
      excludes: Workspace::GitExclude.new(git: git), clock: -> { now.first })
  end

  def build_sweep
    interrupter = ->(_workspace, pane, keys) { keys.each { |key| tmux.send_key("app", pane, key) } }
    Workspace::WorkflowSweep.new(store: store, engine: engine, panes: panes, interrupter: interrupter, default_stall: -> { workflow_config.default_stall }, clock: -> { now.first },
      reviews: Workspace::WorkflowReviewSweep.new(engine: engine, panes: panes, interrupter: interrupter, clock: -> { now.first }),
      stuck: Workspace::WorkflowStuckSweep.new(engine: engine, mode: -> { workflow_config.turn_stuck }, client: snapshot_client, panes: panes, clock: -> { now.first }))
  end

  def build_status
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
    built.clear
    claims = Workspace::RestartRegistry.new(spawn: ->(&work) {
      workers << work
      Thread.current
    })
    parts = build_parts(workspace: "app", session_name: "app", delivery_lock: Mutex.new, registry: claims, recovering: ->(_pane_id) { false })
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

  def row = daemon.monitor.snapshot["panes"].find { |pane| pane["pane_id"] == "%5" }

  def run = stored_run(store, "wr_1")

  def attempts = run["steps"]["build"]["attempts"]
end
