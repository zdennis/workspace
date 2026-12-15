require "spec_helper"
require "tmpdir"

class RestartMessageMonitor
  attr_accessor :kinds, :pids, :facts, :background

  def initialize
    @kinds = {"%17" => "shell", "%18" => "claude"}
    @pids = {}
  end

  def start = nil
  def stop = nil
  def snapshot = {"panes" => []}
  def pane_kind(id) = @kinds[id]
  def agent_pid(id) = @pids[id]
  def pane_state(_id) = "idle"
  def restart_state(_id) = nil
  def main_turn_evidence(_id) = {missing: "pane_unknown"}
  def delivery_facts(_id) = @facts
  def background_subagents(id) = @background&.fetch(id, nil)

  def rescan_pane(id)
    (@rescans ||= []) << id
    @kinds[id] = @after_rescan[id] if @after_rescan&.key?(id)
  end

  attr_reader :rescans
  attr_writer :after_rescan
end

# Records what it was asked to do and finishes when the spec says so.
class GatedRestart
  attr_reader :calls, :built_with

  def initialize(result)
    @result = result
    @calls = Queue.new
    @gate = Queue.new
  end

  def build(**kwargs)
    @built_with = kwargs
    self
  end

  def call(**kwargs)
    @calls << kwargs
    @gate.pop
    @result
  end

  def finish = @gate << :go
end

# The daemon's side of a restart_agent message: resolving the explicit pane,
# the checks made before replying, and handing the work to a worker thread.
# A restart runner that records the restart and frees the pane's claim.
class RecordingRunner
  def initialize(registry, runs)
    @registry = registry
    @runs = runs
  end

  def run(started, prompt, *_rest, **_opts)
    @runs << [started["pane_id"], prompt]
    @registry.release(started["pane_id"])
  end
end

RSpec.describe Workspace::Commands::Agent, "restart_agent" do
  let(:tmpdir) { Dir.mktmpdir("ws-restart", "/tmp") }
  let(:agent_socket_path) { File.join(tmpdir, "workspace-myapp.sock") }
  let(:output) { ReadyAnnouncingOutput.new }
  let(:error_output) { ReadyAnnouncingOutput.new }
  let(:tmux) {
    FakeTmux.new(session_name: "workspace-wt-myapp", screens: ["❯ "], details: [
      {id: "%17", window: 0, index: 0, pid: 1, command: "zsh", cwd: "/", title: ""},
      {id: "%18", window: 0, index: 1, pid: 2, command: "claude", cwd: "/", title: ""},
      {id: "%30", window: 1, index: 0, pid: 3, command: "claude", cwd: "/", title: ""}
    ])
  }
  let(:monitor) { RestartMessageMonitor.new }
  let(:config) do
    instance_double(Workspace::Config).tap do |c|
      allow(c).to receive(:agent_socket_path).with("myapp").and_return(agent_socket_path)
      allow(c).to receive(:project_config_path).with("myapp").and_return(File.join(tmpdir, "myapp.yml"))
      allow(c).to receive(:pipeline_state_path).and_return(File.join(tmpdir, "pipeline.json"))
      allow(c).to receive(:prompt_queue_path).and_return(File.join(tmpdir, "prompt-queue.json"))
      allow(c).to receive(:work_queue_path) { |name| File.join(tmpdir, "#{name}-work-queue.json") }
      allow(c).to receive(:work_queue_history_path) { |name| File.join(tmpdir, "#{name}-work-queue-history.jsonl") }
      allow(c).to receive(:agent_log_path) { |name| File.join(tmpdir, "workspace-#{name}.log") }
      allow(c).to receive(:workspace_dir).and_return(PROJECT_ROOT)
      allow(c).to receive(:run_dir).and_return(File.join(tmpdir, "run"))
      allow(c).to receive(:workflow_runs_dir).and_return(File.join(tmpdir, "workflow-runs"))
      allow(c).to receive(:workflow_archive_dir).and_return(File.join(tmpdir, "workflow-archive"))
    end
  end
  let(:coordinator_client) do
    instance_double(Workspace::WorkCoordinatorClient, register: {"ok" => true, "epoch" => "e"},
      deregister: nil, status_socket_path: nil)
  end
  let(:pipeline_config) { Workspace::PipelineConfig.new(config: config) }
  let(:pipeline_state) { Workspace::PipelineState.new(pipeline_config: pipeline_config) }
  let(:context_reader) do
    instance_double(Workspace::ContextReader).tap do |reader|
      allow(reader).to receive(:read).and_return({pct: 42, error: nil, updated_at: "2026-09-27T12:00:00Z"})
    end
  end
  let(:restart) { GatedRestart.new({"ok" => true, "status" => "restarted", "pane_id" => "%18"}) }
  let(:signal_trapper) do
    Class.new do
      attr_reader :handlers

      def initialize = @handlers = {}

      def trap(signal, &block)
        @handlers[signal] = block
      end
    end.new
  end

  subject(:agent) do
    build_agentd(config: config, tmux: tmux, work_coordinator_client: coordinator_client,
      pipeline_config: pipeline_config, pipeline_state: pipeline_state, signal_trapper: signal_trapper,
      session_monitor_factory: ->(_name) { monitor }, context_reader: context_reader,
      agent_restart_factory: ->(**kwargs) { restart.build(**kwargs) }, output: output, error_output: error_output)
  end

  after { FileUtils.remove_entry(tmpdir) if File.directory?(tmpdir) }

  def run_agent
    thread = Thread.new do
      agent.call(name: "myapp")
    ensure
      output.announce
    end
    output.wait_ready
    yield
  ensure
    restart.finish
    signal_trapper.handlers["TERM"]&.call
    thread&.join(2)
    thread&.kill
  end

  def send_restart(overrides = {})
    message = {"type" => "restart_agent", "workspace" => "myapp", "pane" => "%18", "prompt" => "Read HANDOFF.md"}.merge(overrides)
    UNIXSocket.open(agent_socket_path) do |socket|
      socket.puts(message.to_json)
      JSON.parse(socket.gets)
    end
  end

  it "replies started at once and runs the restart on the named pane" do
    run_agent do
      reply = send_restart

      expect(reply).to eq("ok" => true, "status" => "started", "pane" => "0.1", "pane_id" => "%18", "context_pct" => 42)
      expect(restart.calls.pop(timeout: 2)).to eq(pane_id: "%18", prompt: "Read HANDOFF.md", force: false,
        confirm_timeout: Workspace::AgentRestart::CONFIRM_TIMEOUT, run_id: nil, waiting: false)
      expect(restart.built_with).to include(session_name: "workspace-wt-myapp")
    end
  end

  context "with the default restart factory" do
    let(:context_reader) do
      instance_double(Workspace::ContextReader).tap do |reader|
        # The message-time check reads a usable value; the restart's own read then finds none.
        allow(reader).to receive(:read).and_return({pct: 42, error: nil, updated_at: nil}, {pct: nil, error: "no_reading", updated_at: nil})
      end
    end

    subject(:agent) do
      build_agentd(config: config, tmux: tmux, work_coordinator_client: coordinator_client,
        pipeline_config: pipeline_config, pipeline_state: pipeline_state, signal_trapper: signal_trapper,
        session_monitor_factory: ->(_name) { monitor }, context_reader: context_reader,
        output: output, error_output: error_output)
    end

    it "runs a real AgentRestart over the daemon's tmux and context reader" do
      run_agent do
        reply = send_restart("wait" => true, "timeout" => 5)

        expect(reply).to include("ok" => false, "error" => "context_unknown", "pane" => "0.1")
        expect(reply["message"]).to include("can't read context usage for pane %18 (no_reading)")
        expect(tmux.sent_keys).to be_empty
      end
    end
  end

  context "with a restart runner factory" do
    let(:registry) { Workspace::RestartRegistry.new }
    let(:runs) { Queue.new }
    let(:built_with) { [] }
    let(:runner_factory) do
      lambda do |session_monitor|
        built_with << session_monitor
        RecordingRunner.new(registry, runs)
      end
    end

    subject(:agent) do
      build_agentd(config: config, tmux: tmux, work_coordinator_client: coordinator_client,
        pipeline_config: pipeline_config, pipeline_state: pipeline_state, signal_trapper: signal_trapper,
        session_monitor_factory: ->(_name) { monitor }, context_reader: context_reader,
        restart_registry: registry, restart_runner_factory: runner_factory,
        output: output, error_output: error_output)
    end

    it "builds the runner over the session monitor as soon as the daemon starts, before any restart" do
      run_agent do
        expect(built_with).to eq([monitor])
      end
    end

    it "reuses that runner for every restart" do
      run_agent do
        send_restart
        expect(runs.pop(timeout: 2)).to eq(["%18", "Read HANDOFF.md"])
        send_restart("prompt" => "again")
        expect(runs.pop(timeout: 2)).to eq(["%18", "again"])

        expect(built_with).to eq([monitor])
      end
    end
  end

  it "hands the message's run id to the restart" do
    run_agent do
      send_restart("run_id" => "wr_1")

      expect(restart.calls.pop(timeout: 2)).to include(run_id: "wr_1")
    end
  end

  it "keeps serving other messages while a restart runs" do
    run_agent do
      send_restart
      restart.calls.pop(timeout: 2)

      reply = UNIXSocket.open(agent_socket_path) do |socket|
        socket.puts({"type" => "sessions", "workspace" => "myapp"}.to_json)
        JSON.parse(socket.gets)
      end
      expect(reply).to eq("panes" => [])
    end
  end

  it "answers a version request with the version it runs" do
    run_agent do
      reply = UNIXSocket.open(agent_socket_path) do |socket|
        socket.puts({"type" => "version", "workspace" => "myapp"}.to_json)
        JSON.parse(socket.gets)
      end
      expect(reply).to eq("ok" => true, "version" => Workspace::VERSION, "busy" => false, "busy_reasons" => [])
    end
  end

  it "with wait, replies with the outcome once the restart finishes" do
    run_agent do
      waiter = Thread.new { send_restart("wait" => true, "timeout" => 5) }
      expect(restart.calls.pop(timeout: 2)).to include(confirm_timeout: 5, waiting: true)
      expect(waiter.join(0.1)).to be_nil

      restart.finish
      expect(waiter.value).to eq("pane" => "0.1", "ok" => true, "status" => "restarted", "pane_id" => "%18")
    end
  end

  it "prints a failed restart on stderr, since a caller that didn't wait can't hear it" do
    failing = GatedRestart.new({"ok" => false, "error" => "clear_not_confirmed", "message" => "usage did not drop"})
    agent_with_failure = build_agentd(config: config, tmux: tmux, work_coordinator_client: coordinator_client,
      pipeline_config: pipeline_config, pipeline_state: pipeline_state, signal_trapper: signal_trapper,
      session_monitor_factory: ->(_name) { monitor }, context_reader: context_reader,
      agent_restart_factory: ->(**kwargs) { failing.build(**kwargs) }, output: output, error_output: error_output)
    thread = Thread.new { agent_with_failure.call(name: "myapp") }
    output.wait_ready

    send_restart
    failing.calls.pop(timeout: 2)
    failing.finish
    error_output.wait_for_text("usage did not drop")

    expect(error_output.string).to include("restart_agent for pane 0.1: usage did not drop")
  ensure
    failing.finish
    signal_trapper.handlers["TERM"]&.call
    thread&.join(2)
    thread&.kill
  end

  it "stops a restart still running when the daemon shuts down, telling a waiting caller and stderr" do
    thread = Thread.new { agent.call(name: "myapp") }
    output.wait_ready
    waiter = Thread.new do
      UNIXSocket.open(agent_socket_path) do |socket|
        socket.puts({"type" => "restart_agent", "workspace" => "myapp", "pane" => "%18",
                     "prompt" => "go", "wait" => true}.to_json)
        socket.gets
      end
    end
    restart.calls.pop(timeout: 2)

    signal_trapper.handlers["TERM"].call
    expect(thread.join(3)).to be_truthy
    reply = JSON.parse(waiter.join(2)&.value.to_s)
    expect(reply).to include("ok" => false, "error" => "agent_stopped", "pane" => "0.1", "pane_id" => "%18")
    expect(reply["message"]).to include("stopped by shutdown", "nothing was typed")
    expect(error_output.string).to include("restart_agent for pane 0.1: stopped by shutdown")
  ensure
    thread&.kill
    waiter&.kill
  end

  it "refuses a second restart on a pane while one is running" do
    run_agent do
      send_restart
      restart.calls.pop(timeout: 2)

      reply = send_restart
      expect(reply).to include("ok" => false, "error" => "restart_in_progress", "pane" => "0.1")
    end
  end

  {
    "%18" => "0.1",
    "0.1" => "0.1",
    "1" => "0.1",
    "workspace-wt-myapp:0.1" => "0.1",
    "myapp:0.1" => "0.1",
    "1.0" => "1.0"
  }.each do |spec, target|
    it "resolves pane #{spec.inspect} to #{target}" do
      monitor.kinds["%30"] = "claude"
      run_agent do
        expect(send_restart("pane" => spec)).to include("ok" => true, "pane" => target)
      end
    end
  end

  {
    nil => "missing_pane",
    "" => "missing_pane",
    "claude" => "bad_pane",
    "%99" => "no_such_pane",
    "0.7" => "no_such_pane",
    "other-session:0.1" => "wrong_session"
  }.each do |spec, error|
    it "refuses pane #{spec.inspect} with #{error} and types nothing" do
      run_agent do
        expect(send_restart("pane" => spec)).to include("ok" => false, "error" => error)
        expect(restart.calls).to be_empty
      end
    end
  end

  it "refuses a pane running a shell" do
    run_agent do
      expect(send_restart("pane" => "0.0")).to include("ok" => false, "error" => "not_an_agent", "pane" => "0.0")
    end
  end

  it "rescans a pane read as a shell once and goes on when an agent is there now" do
    monitor.after_rescan = {"%17" => "claude"}
    run_agent do
      expect(send_restart("pane" => "0.0")).not_to include("error" => "not_an_agent")
      expect(monitor.rescans).to eq(["%17"])
    end
  end

  it "refuses a pane running an agent other than Claude Code or Codex" do
    monitor.kinds["%18"] = "opencode"
    run_agent do
      reply = send_restart
      expect(reply).to include("ok" => false, "error" => "unsupported_agent", "pane" => "0.1")
      expect(reply["message"]).to include("OpenCode", "Claude Code and Codex")
      expect(restart.calls).to be_empty
    end
  end

  it "restarts a Codex pane, reading its context by kind and handing the factory the kind lookup" do
    monitor.kinds["%18"] = "codex"
    run_agent do
      expect(send_restart).to include("ok" => true, "status" => "started")
      expect(context_reader).to have_received(:read).with(hash_including(pane_id: "%18", kind: "codex"))
      expect(restart.calls.pop(timeout: 2)).not_to be_nil
      expect(restart.built_with[:pane_kind].call("%18")).to eq("codex")
    end
  end

  it "lets through a pane the session monitor hasn't identified yet" do
    monitor.kinds["%18"] = "unknown"
    run_agent do
      expect(send_restart).to include("ok" => true, "status" => "started")
    end
  end

  it "refuses a missing prompt" do
    run_agent do
      expect(send_restart("prompt" => "  ")).to include("ok" => false, "error" => "missing_prompt")
    end
  end

  [0, 601, "30"].each do |timeout|
    it "refuses a timeout of #{timeout.inspect}" do
      run_agent do
        expect(send_restart("timeout" => timeout)).to include("ok" => false, "error" => "bad_timeout")
      end
    end
  end

  it "refuses a pane with no reading that the monitor hasn't identified as Claude, with the reason and fix" do
    monitor.kinds.delete("%18")
    allow(context_reader).to receive(:read).and_return({pct: nil, error: Workspace::ContextReasons::NO_READING, updated_at: nil})

    run_agent do
      reply = send_restart

      expect(reply).to include("ok" => false, "error" => "context_unknown",
        "reason" => Workspace::ContextReasons::NO_READING, "fix" => Workspace::ContextReasons::FIX_HINT)
      expect(restart.calls).to be_empty
    end
  end

  context "when the pane's reading was recorded under the agent's pid (no $TMUX_PANE)" do
    let(:context_store) { Workspace::ContextStore.new(path: File.join(tmpdir, "context.json")) }
    let(:lock_holder) { instance_double(Workspace::LockHolder, alive?: true) }
    let(:context_reader) do
      Workspace::ContextReader.new(context_store: context_store,
        project_settings: instance_double(Workspace::ProjectSettings, load_global: {}), lock_holder: lock_holder)
    end

    before do
      monitor.kinds["%18"] = "unknown"
      monitor.pids["%18"] = 4242
      context_store.record(pct: 14, pid: 4242, started: "Wed Sep 30 21:00:00 2026", session_id: "s1")
    end

    it "finds it by the pid, as sessions and handoff check do, and starts the restart" do
      run_agent do
        expect(send_restart("pane" => "1")).to include("ok" => true, "status" => "started", "pane" => "0.1",
          "pane_id" => "%18", "context_pct" => 14)
      end
      expect(lock_holder).to have_received(:alive?).with(pid: 4242, started: "Wed Sep 30 21:00:00 2026")
    end

    it "gives the restart worker the monitor's agent pid for its readings" do
      run_agent do
        send_restart
        restart.calls.pop(timeout: 2)
        expect(restart.built_with[:agent_pid].call("%18")).to eq(4242)
      end
    end
  end

  it "refuses when scrape mode can never confirm the /clear" do
    allow(context_reader).to receive(:read).and_return({pct: nil, error: Workspace::ContextReasons::NO_PATTERN, updated_at: nil})

    run_agent do
      expect(send_restart).to include("ok" => false, "error" => "context_unknown",
        "reason" => Workspace::ContextReasons::NO_PATTERN)
      expect(restart.calls).to be_empty
    end
  end

  context "when the pane's hooks reach the daemon" do
    [["NO_READING on a pane that is not Claude", "unknown", Workspace::ContextReasons::NO_READING],
      ["NO_PATTERN", "claude", Workspace::ContextReasons::NO_PATTERN]].each do |label, kind, error|
      it "starts the restart despite #{label}" do
        monitor.kinds["%18"] = kind
        monitor.facts = {hooks: true}
        allow(context_reader).to receive(:read).and_return({pct: nil, error: error, updated_at: nil})

        run_agent do
          expect(send_restart).to include("ok" => true, "status" => "started")
          restart.finish
        end
      end

      [{hooks: false}, nil].each do |facts|
        it "still refuses #{label} with facts #{facts.inspect}" do
          monitor.kinds["%18"] = kind
          monitor.facts = facts
          allow(context_reader).to receive(:read).and_return({pct: nil, error: error, updated_at: nil})

          run_agent do
            expect(send_restart).to include("ok" => false, "error" => "context_unknown")
            expect(restart.calls).to be_empty
          end
        end
      end
    end

    it "gives the restart worker the monitor's delivery facts" do
      monitor.facts = {hooks: true, last_session_start: {source: "clear", at: Time.at(1)}}

      run_agent do
        send_restart
        restart.calls.pop(timeout: 2)
        expect(restart.built_with[:delivery_facts].call("%18")).to eq(monitor.facts)
      end
    end
  end

  it "accepts a Claude pane with no reading yet, since the new conversation's first render confirms the /clear" do
    allow(context_reader).to receive(:read).and_return({pct: nil, error: Workspace::ContextReasons::NO_READING, updated_at: nil})

    run_agent do
      expect(send_restart).to include("ok" => true, "status" => "started", "context_pct" => nil)
      restart.finish
    end
  end

  it "accepts a freshly cleared pane whose session hasn't reported usage yet" do
    allow(context_reader).to receive(:read).and_return({pct: nil, error: Workspace::ContextReasons::NO_READING_YET,
      updated_at: "2026-09-27T12:00:00Z", session_id: "s-1"})

    run_agent do
      expect(send_restart).to include("ok" => true, "status" => "started", "context_pct" => nil)
      restart.finish
    end
  end

  context "when a pipeline stage is running on the pane" do
    before do
      File.write(File.join(tmpdir, "myapp.yml"), <<~YAML)
        pipeline:
          panes:
            - role: researcher
            - role: implementer
          handoff: file_handoff
      YAML
      pipeline_state.start(work_item_ref: "WC-7", workspace_name: "myapp", dispatch_id: "d-1", sentinel_token: "t")
      pipeline_state.advance(work_item_ref: "WC-7", to_stage: {role: "implementer", pane_index: 1}, sentinel_token: "t2")
      allow(tmux).to receive(:panes).and_return([0, 1])
    end

    it "refuses without --force" do
      run_agent do
        reply = send_restart

        expect(reply).to include("ok" => false, "error" => "pane_in_pipeline", "work_item_ref" => "WC-7")
        expect(reply["message"]).to include("--force")
        expect(restart.calls).to be_empty
      end
    end

    it "restarts with force, and warns about the stage" do
      run_agent do
        reply = send_restart("force" => true)

        expect(reply).to include("ok" => true)
        expect(reply["warning"]).to include("WC-7")
        expect(restart.calls.pop(timeout: 2)).to include(force: true)
      end
    end
  end
end
