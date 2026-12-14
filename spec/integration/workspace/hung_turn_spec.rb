require "spec_helper"
require "json"

# A hung agent turn from the pane's screen to what a person is told, through the real daemon parts, engine, sweep and
# status of "an agent pane under real daemon parts" (spec/support/agent_pane_context.rb).
RSpec.describe "A hung agent turn, end to end" do
  include_context "an agent pane under real daemon parts"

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
