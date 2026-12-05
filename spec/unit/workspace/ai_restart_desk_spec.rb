require "spec_helper"

RSpec.describe Workspace::AiRestartDesk do
  let(:pane_rows) { [{id: "%5", window: 0, index: 1, pid: 100, command: "zsh", cwd: "/work"}] }
  let(:pane_details) { -> { pane_rows } }
  let(:monitor) do
    double("monitor", pane_kind: "claude", rescan_pane: nil)
  end
  let(:runner) { double("runner", run: nil) }
  let(:events) { [] }
  let(:event_log) do
    double("event_log").tap { |log| allow(log).to receive(:record) { |type:, project:, data:| events << [type, project, data] } }
  end
  # Spawns the worker inline, so the desk's handle answers synchronously in specs.
  let(:registry) do
    spawn = ->(&work) do
      work.call
      Thread.new { nil }
    end
    Workspace::RestartRegistry.new(spawn: spawn)
  end
  let(:desk) do
    described_class.new(workspace: "ws", session_name: "ws-session", pane_details: pane_details, monitor: monitor,
      registry: registry, runner: runner, event_log: event_log)
  end

  def reply_for(message)
    client = StringIO.new
    handed = desk.handle(message, client)
    [JSON.parse(client.string), handed]
  end

  it "claims the pane and starts the worker" do
    reply, handed = reply_for({"pane" => "%5", "force" => false, "wait" => false})
    expect(reply).to include("ok" => true, "status" => "started", "pane" => "0.1", "pane_id" => "%5")
    expect(handed).to be_nil
    expect(registry.held?("%5")).to be true
  end

  it "hands the client to the worker when the caller waits" do
    client = StringIO.new
    allow(registry).to receive(:start_worker).and_yield
    expect(desk.handle({"pane" => "%5", "wait" => true}, client)).to eq(:handed_off)
    expect(client.string).to be_empty
  end

  it "refuses a second restart on a claimed pane without starting a worker" do
    registry.claim_pending("%5")
    reply, = reply_for({"pane" => "%5"})
    expect(reply).to include("ok" => false, "error" => "restart_in_progress")
    expect(events.length).to eq(1)
    expect(events[0]).to include("ai_restart", "ws")
    expect(events[0][2]).to include(outcome: "restart_in_progress", pane: "%5")
  end

  it "gives the claim back when no worker could start" do
    allow(registry).to receive(:start_worker).and_raise("no thread")
    begin
      reply_for({"pane" => "%5"})
    rescue RuntimeError
      nil
    end
    expect(registry.held?("%5")).to be false
  end

  it "rescans once before refusing a pane the monitor hasn't identified" do
    allow(monitor).to receive(:pane_kind).and_return(nil, "claude")
    reply, = reply_for({"pane" => "%5"})
    expect(reply).to include("ok" => true, "status" => "started")
    expect(monitor).to have_received(:rescan_pane).with("%5")
  end

  it "refuses a shell pane" do
    allow(monitor).to receive(:pane_kind).and_return("shell")
    reply, = reply_for({"pane" => "%5"})
    expect(reply).to include("ok" => false, "error" => "not_an_agent")
    expect(events[0][2]).to include(outcome: "not_an_agent")
  end

  it "refuses a kind whose agent can't be stopped and relaunched" do
    allow(monitor).to receive(:pane_kind).and_return("opencode")
    reply, = reply_for({"pane" => "%5"})
    expect(reply).to include("ok" => false, "error" => "unsupported_agent")
  end

  it "refuses an out-of-range timeout, and records the attempt" do
    reply, = reply_for({"pane" => "%5", "timeout" => 0})
    expect(reply).to include("ok" => false, "error" => "bad_timeout")
    expect(events.length).to eq(1)
    expect(events[0][2]).to include(outcome: "bad_timeout", pane: nil, stopped: false)
  end

  it "resolves a window.pane target, and refuses an unknown pane" do
    expect(reply_for({"pane" => "0.1"})[0]).to include("ok" => true)
    expect(reply_for({"pane" => "9.9"})[0]).to include("ok" => false, "error" => "no_such_pane")
    expect(reply_for({"pane" => "other:0.1"})[0]).to include("ok" => false, "error" => "wrong_session")
    expect(reply_for({"pane" => "junk"})[0]).to include("ok" => false, "error" => "bad_pane")
    expect(reply_for({"pane" => ""})[0]).to include("ok" => false, "error" => "missing_pane")
  end

  it "resolves a bare index as window 0's pane of that index" do
    expect(reply_for({"pane" => "1"})[0]).to include("ok" => true, "pane_id" => "%5")
  end

  it "records one line for each refusal that named no resolvable pane" do
    reply_for({"pane" => "9.9"})
    reply_for({"pane" => "other:0.1"})
    reply_for({"pane" => "junk"})
    reply_for({"pane" => ""})
    expect(events.map { |_, _, data| data[:outcome] }).to eq(["no_such_pane", "wrong_session", "bad_pane", "missing_pane"])
    expect(events.map { |_, _, data| data[:pane] }).to all(be_nil)
  end

  it "refuses every restart when the daemon has no worker yet" do
    expect(described_class.unavailable).to include("ok" => false, "error" => "internal_error")
  end

  it "records no event for a started restart (the worker records its own outcome)" do
    reply_for({"pane" => "%5"})
    expect(events).to be_empty
  end
end
