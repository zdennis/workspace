require "spec_helper"

# A time source that advances on every read, so the bounded waits end.
class WorkerTickClock
  def initialize(step = 2.0)
    @t = 0.0
    @step = step
  end

  def now
    @t += @step
  end
end

# The monitor reads the worker makes, with facts a test can change between
# steps (a SessionStart that names the relaunched session, say).
class FakeAiRestartMonitor
  attr_accessor :facts

  def initialize(facts)
    @facts = facts
  end

  def delivery_facts(pane_id)
    @facts
  end

  def typing_facts(pane_id)
    {kind: @facts[:kind], state: @facts[:state], open_tools: []}
  end

  def rescan_pane(pane_id)
    nil
  end
end

# The stopper's answers a test sets directly; `on_stop` runs when the SIGINT
# goes out (the stop is what ends the old session).
class FakeStopper
  attr_accessor :found, :restartable, :stop_result, :pane_clear, :on_stop
  attr_reader :stop_calls, :clear_reads

  def initialize
    @found = {pid: 42, started: "x", flags: []}
    @restartable = true
    @stop_result = :signalled
    @pane_clear = true
    @on_stop = nil
    @stop_calls = 0
    @clear_reads = 0
  end

  def find_agent(**_kwargs)
    @found
  end

  def restartable?(**_kwargs)
    @restartable
  end

  def stop(**_kwargs)
    @stop_calls += 1
    @on_stop&.call
    @stop_result
  end

  def pane_clear?(**_kwargs)
    @clear_reads += 1
    @pane_clear
  end
end

RSpec.describe Workspace::AiRestartWorker do
  let(:session_id) { "123e4567-e89b-12d3-a456-426614174000" }
  let(:new_session_id) { "223e4567-e89b-12d3-a456-426614174001" }
  let(:pane_row) { {id: "%5", window: 0, index: 1, pid: 100, command: "zsh", cwd: "/work"} }
  let(:pane_details) { -> { [pane_row] } }
  let(:facts) { {kind: "claude", pane_pid: 100, agent_pid: 42, session_id: session_id, state: "idle", hooks: true} }
  let(:monitor) { FakeAiRestartMonitor.new(facts) }
  let(:detector) { instance_double(Workspace::AgentDetector) }
  let(:stopper) { FakeStopper.new }
  let(:process_tree) { instance_double(Workspace::ProcessTree, snapshot: Object.new) }
  let(:readiness_result) { instance_double(Workspace::AgentReadiness::Result, ready?: true) }
  let(:readiness) do
    instance_double(Workspace::AgentReadiness, deadline_in: 60.0, wait: readiness_result)
  end
  let(:report) { instance_double(Workspace::TmuxinatorReport) }
  let(:resume_command) { Workspace::AgentResumeCommand.new(tmuxinator_report: report) }
  let(:delivery_lock) { Mutex.new }
  let(:registry) { Workspace::RestartRegistry.new }
  let(:idle_check_refusal) { nil }
  let(:idle_prompt_check) { instance_double(Workspace::IdlePromptCheck, refusal: idle_check_refusal) }
  let(:deliveries) { [] }
  let(:pane) do
    p = double("pane", send_key: true, capture_styled: nil)
    allow(p).to receive(:deliver) { |line|
      deliveries << line
      double("delivery", landed?: true)
    }
    p
  end
  let(:panes) { instance_double(Workspace::PaneFactory, for: pane) }
  let(:clock) { WorkerTickClock.new }

  # The stop is what ends the old session, so the SessionStart wait that
  # follows reads the new one.
  before do
    stopper.on_stop = -> { monitor.facts = monitor.facts.merge(session_id: new_session_id) }
  end

  def build_worker(event_log: nil)
    described_class.new(panes: panes, workspace: "ws", session_name: "ws-session", monitor: monitor,
      pane_details: pane_details, detector: detector, stopper: stopper, process_tree: process_tree,
      readiness: readiness, resume_command: resume_command, delivery_lock: delivery_lock, registry: registry,
      event_log: event_log, idle_prompt_check: idle_prompt_check, clock: clock, sleeper: ->(_s) {},
      error_output: StringIO.new)
  end

  describe "#call" do
    subject(:call) { worker.call(pane_id: "%5") }

    let(:worker) { build_worker }

    it "stops the agent and types the kind's resume line, preferring the snapshot's session id" do
      expect(call).to include("ok" => true, "status" => "restarted", "kind" => "claude", "mode" => "resume")
      expect(stopper.stop_calls).to eq(1)
      expect(deliveries.last).to include("--resume #{session_id}")
    end

    it "waits for the agent to leave before typing" do
      call
      expect(stopper.clear_reads).to be >= 2
    end

    it "continues when the snapshot has no session id" do
      monitor.facts[:session_id] = nil
      expect(call).to include("ok" => true, "mode" => "continue")
    end

    it "resumes a codex session by id and checks no draft for it" do
      monitor.facts = {kind: "codex", pane_pid: 100, agent_pid: 42, session_id: session_id, state: "idle", hooks: false}
      expect(call).to include("ok" => true, "kind" => "codex", "mode" => "resume")
    end

    it "refuses a pane waiting on a person, whatever the flags say" do
      monitor.facts[:state] = "waiting"
      expect(call).to include("ok" => false, "error" => "pane_waiting")
      expect(stopper.stop_calls).to eq(0)
    end

    it "refuses a waiting pane under --force too: no flag overrides that one" do
      monitor.facts[:state] = "waiting"
      expect(worker.call(pane_id: "%5", force: true)).to include("ok" => false, "error" => "pane_waiting")
      expect(stopper.stop_calls).to eq(0)
    end

    it "refuses a pane whose agent shows a question" do
      allow(idle_prompt_check).to receive(:refusal).and_return({reason: "question_open", message: "a question"})
      expect(call).to include("ok" => false, "error" => "pane_waiting")
      expect(stopper.stop_calls).to eq(0)
    end

    it "refuses a pane the monitor hasn't seen yet" do
      allow(monitor).to receive(:delivery_facts) { nil }
      expect(call).to include("ok" => false, "error" => "pane_not_ready")
    end

    it "refuses a shell pane" do
      monitor.facts[:kind] = "shell"
      expect(call).to include("ok" => false, "error" => "not_an_agent")
      expect(stopper.stop_calls).to eq(0)
    end

    it "refuses a draft without force" do
      allow(idle_prompt_check).to receive(:refusal).and_return({reason: "input_not_empty", message: "a draft"})
      expect(call).to include("ok" => false, "error" => "pane_has_draft")
      expect(stopper.stop_calls).to eq(0)
    end

    it "stops anyway under force past a draft" do
      allow(idle_prompt_check).to receive(:refusal).and_return({reason: "input_not_empty", message: "a draft"})
      expect(worker.call(pane_id: "%5", force: true)).to include("ok" => true)
    end

    it "refuses a mid-turn pane without force, and stops it under force" do
      allow(idle_prompt_check).to receive(:refusal).and_return({reason: "turn_started", message: "a spinner"})
      expect(call).to include("ok" => false, "error" => "pane_busy")
      expect(worker.call(pane_id: "%5", force: true)).to include("ok" => true)
    end

    it "refuses a pane whose screen shows no input prompt, as mid-turn" do
      allow(idle_prompt_check).to receive(:refusal).and_return({reason: "no_input_prompt", message: "no prompt"})
      expect(call).to include("ok" => false, "error" => "pane_busy")
      expect(stopper.stop_calls).to eq(0)
    end

    it "refuses a pane whose screen can't be read safely at all" do
      allow(idle_prompt_check).to receive(:refusal).and_return({reason: "alt_screen", message: "alt screen"})
      expect(call).to include("ok" => false, "error" => "pane_not_ready")
      expect(stopper.stop_calls).to eq(0)
    end

    it "goes on when the draft check can't run, as for codex, and carries the warning" do
      allow(idle_prompt_check).to receive(:refusal).and_return({reason: "unsupported_agent", message: "codex has no draft check"})
      monitor.facts = {kind: "codex", pane_pid: 100, agent_pid: 42, session_id: nil, state: "idle", hooks: false}
      expect(call).to include("ok" => true, "warning" => "codex has no draft check", "warning_code" => "unsupported_agent")
    end

    it "resumes the caller's --resume session over the snapshot's" do
      caller_id = "923e4567-e89b-12d3-a456-426614174009"
      expect(worker.call(pane_id: "%5", resume: caller_id)).to include("ok" => true, "mode" => "resume")
      expect(deliveries.last).to include("--resume #{caller_id}")
      expect(deliveries.last).not_to include(session_id)
    end

    it "continues when the caller's --resume is not a session id" do
      expect(worker.call(pane_id: "%5", resume: "search term")).to include("ok" => true, "mode" => "continue")
      expect(deliveries.last).to include("--continue")
    end

    it "reports relaunch_failed before anything is stopped when no line can be built" do
      allow(stopper).to receive(:find_agent).and_return({pid: 42, started: "x", flags: nil})
      expect(call).to include("ok" => false, "error" => "relaunch_failed")
      expect(call["details"]).to include("stopped" => false, "relaunched" => false)
      expect(stopper.stop_calls).to eq(0)
    end

    it "refuses an agent no shell wrapper sits above" do
      stopper.restartable = false
      expect(call).to include("ok" => false, "error" => "unsupported_agent")
      expect(stopper.stop_calls).to eq(0)
    end

    it "refuses when no agent process runs in the pane" do
      allow(stopper).to receive(:find_agent).and_return(nil)
      expect(call).to include("ok" => false, "error" => "not_an_agent")
      expect(stopper.stop_calls).to eq(0)
    end

    it "refuses when the stop finds the process gone or changed" do
      allow(stopper).to receive(:stop).and_return(:not_running)
      expect(call).to include("ok" => false, "error" => "agent_stopped")
    end

    it "reports relaunch_failed when the stopped agent never leaves the pane" do
      allow(stopper).to receive(:pane_clear?).and_return(false)
      expect(call).to include("ok" => false, "error" => "relaunch_failed", "stopped" => true, "relaunched" => false)
      expect(call["message"]).to include("claude --resume")
      expect(call["details"]).to include("stopped" => true, "relaunched" => false, "typed" => false,
        "command" => a_string_including("--resume"))
    end

    it "reports relaunch_failed when the line can't be typed" do
      allow(pane).to receive(:send_key).and_return(false)
      expect(call).to include("ok" => false, "error" => "relaunch_failed", "stopped" => true, "relaunched" => false)
    end

    it "reports relaunch_failed when no ready agent appears" do
      allow(readiness_result).to receive(:ready?).and_return(false)
      expect(call).to include("ok" => false, "error" => "relaunch_failed", "stopped" => true, "relaunched" => false)
    end

    it "reports relaunch_failed when no SessionStart confirms the new session" do
      stopper.on_stop = nil # the pane's session id never changes, so none can confirm
      expect(call).to include("ok" => false, "error" => "relaunch_failed")
    end

    it "skips the SessionStart wait for a pane whose hooks don't reach the daemon" do
      monitor.facts[:hooks] = false
      expect(call).to include("ok" => true, "status" => "restarted")
    end
  end

  describe "event recording" do
    let(:events) { [] }
    let(:event_log) do
      double("event_log").tap do |log|
        allow(log).to receive(:record) { |type:, project:, data:| events << [type, project, data] }
      end
    end
    let(:worker) { build_worker(event_log: event_log) }

    it "records one success line with the kind, mode and session ids" do
      worker.call(pane_id: "%5")
      expect(events.length).to eq(1)
      type, project, data = events[0]
      expect(type).to eq("ai_restart")
      expect(project).to eq("ws")
      expect(data).to include(outcome: "restarted", kind: "claude", mode: :resume, stopped: true,
        relaunched: true, typed: true, pane: "%5", workspace: "ws")
      expect(data[:session_before]).to eq(session_id)
      expect(data[:session_after]).to eq(new_session_id)
    end

    it "records one refusal line, before any signal" do
      monitor.facts[:state] = "waiting"
      worker.call(pane_id: "%5")
      expect(events.length).to eq(1)
      expect(events[0][2]).to include(outcome: "pane_waiting", stopped: false, relaunched: false)
    end

    it "records one relaunch_failed line with the line's mode" do
      stopper.pane_clear = false
      worker.call(pane_id: "%5")
      expect(events.length).to eq(1)
      expect(events[0][2]).to include(outcome: "relaunch_failed", stopped: true, relaunched: false, typed: false,
        mode: :resume)
    end

    it "records the force-past-draft attempt as its own line when it goes through" do
      allow(idle_prompt_check).to receive(:refusal).and_return({reason: "input_not_empty", message: "a draft"})
      worker.call(pane_id: "%5", force: true)
      expect(events.length).to eq(1)
      expect(events[0][2]).to include(outcome: "restarted", force: true)
    end

    it "records nothing when no event log is wired" do
      build_worker.call(pane_id: "%5")
      expect(events).to be_empty
    end

    it "records one line when the run itself raises" do
      broken = build_worker(event_log: event_log)
      allow(broken).to receive(:call).and_raise("boom")
      broken.run({"pane" => "0.1", "pane_id" => "%5"}, {"force" => false, "resume" => nil, "timeout" => nil}, nil)
      expect(events.length).to eq(1)
      # A raise can have happened at any point, so nothing is claimed about
      # where the attempt stopped.
      expect(events[0][2]).to include(outcome: "internal_error", stopped: nil, relaunched: nil, pane: "%5")
    end
  end

  describe "#run" do
    let(:worker) { build_worker }
    let(:client) { double("client", puts: nil, close: nil) }

    before do
      registry.claim_pending("%5")
    end

    it "replies on the caller's connection and releases the claim" do
      expect(client).to receive(:puts).with(a_string_including('"status":"restarted"'))
      worker_thread = registry.start_worker("%5") do
        worker.run({"pane" => "0.1", "pane_id" => "%5"}, {"force" => false, "resume" => nil, "timeout" => nil}, client)
      end
      worker_thread.join
      expect(registry.held?("%5")).to be false
      expect(client).to have_received(:close)
    end

    it "replies an internal error when the run raises" do
      running = build_worker
      allow(running).to receive(:call).and_raise("boom")
      expect(client).to receive(:puts).with(a_string_including("internal_error"))
      running.run({"pane" => "0.1", "pane_id" => "%5"}, {"force" => false, "resume" => nil, "timeout" => nil}, client)
    end
  end
end
