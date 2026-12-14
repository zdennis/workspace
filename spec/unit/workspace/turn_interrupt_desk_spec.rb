RSpec.describe Workspace::TurnInterruptDesk do
  def screen(*rows) = [*rows, "────────────────────", "❯ ", "────────────────────", ""].join("\n")

  let(:running_screen) { screen("✶ Thinking… (40m 2s)", "") }
  let(:screens) { [running_screen] }
  let(:tmux) { Interceptable.subclass(FakeTmux, :send_key, :capture_screen_scrollback).new(screens: screens) }
  let(:pane) { FakePane.new(id: "%5", tmux: tmux) }
  let(:panes) { FakePaneFactory.new(panes: [pane]) }
  let(:marked) { [true] }
  let(:facts) { {kind: "claude", state: "working", open_tools: []} }
  let(:monitor) do
    instance_double(Workspace::SessionMonitor).tap do |m|
      allow(m).to receive(:turn_stuck?) { |id| id == "%5" && marked[0] }
      allow(m).to receive(:typing_facts) { facts }
    end
  end
  let(:registry) { Workspace::RestartRegistry.new }
  let(:delivery_lock) { Mutex.new }
  let(:bound) { {"%5" => "wr_1"} }
  let(:run) { {"id" => "wr_1", "state" => "running"} }
  let(:run_store) { instance_double(Workspace::WorkflowRunStore).tap { |store| allow(store).to receive(:run).with("wr_1") { Workspace::WorkflowRun.from_h(run) } } }
  let(:message) { {"pane_id" => "%5", "run_id" => "wr_1"} }

  subject(:desk) do
    described_class.new(panes: panes, session_name: "app", monitor: monitor, registry: registry, delivery_lock: delivery_lock,
      run_of: ->(id) { bound[id] }, run_store: run_store)
  end

  def expect_refusal(reply, code, reason: nil)
    expect(reply).to include({"ok" => false, "error" => code, "reason" => reason}.compact)
    expect(reply["message"]).to end_with("nothing was pressed")
    expect(reply).not_to have_key("reason") unless reason
    expect(pane.keys).to be_empty
    expect(pane.deliveries).to be_empty
    expect(registry.held?("%5")).to be(false)
  end

  it "presses the agent's interrupt key once in a marked pane and types nothing" do
    expect(desk.interrupt(message)).to eq("ok" => true, "status" => "interrupted", "pane_id" => "%5", "keys" => ["Escape"])

    expect(pane.keys).to eq(["Escape"])
    expect(pane.deliveries).to be_empty
    expect(registry.held?("%5")).to be(false)
  end

  it "holds the pane's claim and the delivery lock while it presses, so a restart is refused" do
    during = nil
    tmux.on(:send_key) do |original, *args|
      during = {restart: registry.claim_pending("%5"), recovery: registry.claim_for_recovery("%5"), locked: delivery_lock.locked?}
      original.call(*args)
    end

    desk.interrupt(message)

    expect(during).to eq(restart: false, recovery: nil, locked: true)
    expect(registry.claim_pending("%5")).to be(true)
  end

  it "presses nothing while a restart holds the pane, and leaves the restart its claim" do
    registry.claim_pending("%5")

    expect(desk.interrupt(message)).to include("ok" => false, "error" => "restart_in_progress", "pane_id" => "%5")
    expect(pane.keys).to be_empty
    expect(tmux.calls_to(:capture_screen_scrollback)).to be_empty
    expect(registry.held?("%5")).to be(true)
  end

  it "refuses a pane that is not marked, with no look at its screen" do
    marked[0] = false

    expect_refusal(desk.interrupt(message), "turn_not_stuck", reason: "not_marked")
    expect(tmux.calls_to(:capture_screen_scrollback)).to be_empty
  end

  it "refuses when the mark goes away while the screen is read" do
    tmux.on(:capture_screen_scrollback) do |original, *args|
      marked[0] = false
      original.call(*args)
    end

    expect_refusal(desk.interrupt(message), "turn_not_stuck", reason: "not_marked")
  end

  it "waits for a delivery under way, then checks the mark again" do
    reply = nil
    delivery_lock.lock
    worker = Thread.new { reply = desk.interrupt(message) }
    Thread.pass until registry.held?("%5") && worker.stop?
    expect(pane.keys).to be_empty
    marked[0] = false
    delivery_lock.unlock
    worker.join

    expect_refusal(reply, "turn_not_stuck", reason: "not_marked")
  end

  it "refuses a pane bound to another run, or to none" do
    bound["%5"] = "wr_2"
    expect_refusal(desk.interrupt(message), "run_unbound")

    bound.clear
    expect_refusal(desk.interrupt(message), "run_unbound")
  end

  it "refuses for a run a person paused or ended while the message waited for the delivery lock" do
    {"run_paused" => {"paused" => {"by" => "me"}}, "run_not_active" => {"state" => "cancelled"}}.each do |code, change|
      delivery_lock.lock
      reply = Thread.new { desk.interrupt(message) }
      Thread.pass until registry.held?("%5")
      before = run.dup
      run.merge!(change)
      delivery_lock.unlock

      expect_refusal(reply.value, code)
      run.replace(before)
    end
  end

  it "refuses for a run that can't be read" do
    allow(run_store).to receive(:run).and_raise(Workspace::Error.new("No run wr_1", code: "unknown_run"))
    expect_refusal(desk.interrupt(message), "unknown_run")
  end

  it "refuses a pane with an open dialog the monitor knows of, though its spinner shows" do
    facts[:state] = "waiting"
    expect_refusal(desk.interrupt(message), "pane_waiting", reason: "waiting")
  end

  it "refuses a pane that shows a question" do
    facts[:open_tools] = ["AskUserQuestion"]
    expect_refusal(desk.interrupt(message), "pane_waiting", reason: "question_open")
  end

  context "when the screen shows a dialog the monitor has not seen" do
    let(:screens) { ["Do you want to proceed?\n❯ 1. Yes\n  2. No\n\nEsc to cancel\n"] }

    it "refuses, since Escape would answer it" do
      expect_refusal(desk.interrupt(message), "pane_not_ready", reason: "no_input_prompt")
    end
  end

  context "when the screen shows no running turn" do
    let(:screens) { [screen("✻ Churned for 22s · done 9:59 AM", "")] }

    it "refuses" do
      expect_refusal(desk.interrupt(message), "turn_not_stuck", reason: "no_running_turn")
    end
  end

  it "refuses when the screen can't be read" do
    tmux.on(:capture_screen_scrollback) { nil }
    expect_refusal(desk.interrupt(message), "pane_not_ready", reason: "no_input_prompt")
  end

  it "refuses a pane that closed" do
    panes.panes.replace([FakePane.new(id: "%6", tmux: tmux)])
    expect_refusal(desk.interrupt(message), "no_such_pane")
  end

  context "when tmux lists no pane at all" do
    let(:panes) { FakePaneFactory.new(panes: [pane], unlisted: true) }

    it "refuses without saying the pane closed" do
      expect_refusal(desk.interrupt(message), "pane_not_ready", reason: "unknown")
    end
  end

  it "refuses an agent with no known interrupt key" do
    silent = instance_double(Workspace::AgentProvider, key: "claude", interrupt_keys: [])
    keyless = described_class.new(panes: panes, session_name: "app", monitor: monitor, registry: registry, delivery_lock: delivery_lock,
      run_of: ->(id) { bound[id] }, run_store: run_store, providers: [silent])

    expect_refusal(keyless.interrupt(message), "no_interrupt_key")
  end

  it "refuses a message without a pane or a run" do
    expect_refusal(desk.interrupt("pane_id" => "%5"), "usage")
    expect_refusal(desk.interrupt("run_id" => "wr_1"), "usage")
    expect_refusal(desk.interrupt("pane_id" => 5, "run_id" => ""), "usage")
  end

  it "says the key did not go out when tmux fails, and does not try again" do
    tmux.on(:send_key) { false }

    expect(desk.interrupt(message)).to include("ok" => false, "error" => "not_delivered", "pane_id" => "%5", "keys_sent" => 0)
    expect(tmux.calls_to(:send_key).size).to eq(1)
    expect(registry.held?("%5")).to be(false)
  end

  it "releases the claim and the lock when a check raises" do
    tmux.on(:capture_screen_scrollback) { raise IOError, "tmux went away" }

    expect { desk.interrupt(message) }.to raise_error(IOError)
    expect(registry.held?("%5")).to be(false)
    expect(delivery_lock).not_to be_locked
  end
end
