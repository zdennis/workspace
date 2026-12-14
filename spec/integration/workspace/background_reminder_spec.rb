require "spec_helper"
require "json"

# The one message to a finished step that leftover background work holds, from the agent's Stop hook to the line in its
# pane, through "an agent pane under real daemon parts" (spec/support/agent_pane_context.rb). The nudger is real too, and
# what it starts (`workflow advance`, `workflow sweep`) runs through the real CLI, after the hook or tick that started it.
RSpec.describe "The message to a finished step held by background work, end to end" do
  include CLITestHelpers::EnvStub
  include CLITestHelpers::WorkflowFamilyCli

  include_context "an agent pane under real daemon parts"

  let(:done) { "The plan is written.\nWORKFLOW_STATUS: done - plan.md is ready" }
  let(:shell) { {"id" => "b1a2c3d4e", "type" => "shell"} }
  let(:message) do
    "Step build is reported done and its files are in place, but background work from this conversation is still running, so the step is being held. " \
      "Stop any background work you no longer need, then end your turn with your status line."
  end

  # What the input box holds, and a dialog drawn in its place.
  let(:input) { [""] }
  let(:dialog) { [nil] }

  let(:spawned) { [] }
  def build_nudger
    Workspace::WorkflowNudger.new(store: store, panes: panes, executable: "workspace", log_path: ->(_workspace) { "workflow.log" }, clock: -> { now.first },
      spawner: ->(argv, _log) {
        spawned << argv
        nil
      })
  end
  let(:printed) { StringIO.new }
  let(:cli_errors) { StringIO.new }
  def cli = built[:cli] ||= build_cli

  def build_cli
    command = Workspace::Commands::Workflow.new(lint: nil, catalog: nil, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
      process_tree: nil, lock_holder: nil, sweep: sweep, trace: Workspace::WorkflowTrace.new, clock: -> { now.first }, output: printed, error_output: cli_errors)
    build_test_cli(workflow_command: command, output: printed, error_output: cli_errors).first
  end

  before do
    stub_env("TMUX_PANE" => nil)
    tmux.on_deliver = lambda do |text|
      next input[0] = text unless tmux.sent_keys.last[:enter]
      input[0] = ""
      begin_turn
    end
  end

  after { expect(cli_errors.string).to eq("") }

  def screen
    turn = spinning[0] ? "✽ Frosting… (#{(now.first - start).to_i}s · ↓ 1.4k tokens)" : "✻ Churned for 22s · done 9:59 AM · 1 shell still running"
    [turn, "", *(dialog[0] || ["─" * 40, "❯ #{input[0]}", "─" * 40]), "  [Model] example status", ""].join("\n")
  end

  def flow
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
      steps:
        build:
          prompt: Build it.
          context: continue
          produces: [plan.md]
        verify:
          prompt: Verify it.
          context: continue
    YAML
  end

  def run_processes
    cli.run(spawned.shift.drop(2)) until spawned.empty?
  end

  def output_of(*command)
    before = printed.string.length
    cli.run(command)
    printed.string[before..]
  end

  def tick
    daemon.hook_fanout.tick
    run_processes
  end

  # Lets time go by as `pass` does, with the daemon's tick after each scan.
  def live(seconds)
    (seconds / 10).times do
      pass(10)
      tick
    end
  end

  def plan = File.join(run["artifacts_dir"], "plan.md")

  def write_plan
    FileUtils.mkdir_p(File.dirname(plan))
    File.write(plan, "the plan\n")
    File.utime(now.first, now.first, plan)
  end

  # The main agent's Stop, its last words in the transcript and +tasks+ still going.
  def end_turn(words, tasks: [shell])
    spinning[0] = false
    transcript = File.join(@dir, "s1.jsonl")
    entry = {type: "assistant", timestamp: now.first.iso8601(3), message: {role: "assistant", content: [{type: "text", text: words}]}}
    File.write(transcript, "#{JSON.generate(entry)}\n")
    hook("stop", background_tasks: tasks, transcript_path: transcript)
    run_processes
  end

  # The run's step `build`, whose turn writes its file and ends with a background shell still going.
  def hold_the_step(words: done, files: true)
    engine.start(actor: "person", definition: flow, workspace: "app", worktree: worktree, inputs: {}, pane: "%5")
    live(60)
    write_plan if files
    end_turn(words)
    expect(reason).to include("code" => "turn_ended_background")
  end

  # A turn the agent begins by itself, as a background task's notification does, with nothing typed.
  def another_turn(words)
    begin_turn
    live(30)
    end_turn(words)
  end

  def block_the_pane(what)
    case what
    when "a draft" then input[0] = "wait, also"
    when "an open dialog" then dialog[0] = ["Bash command", "  rm -r build", "Do you want to proceed?", " ❯ 1. Yes", "   2. No"]
    end
  end

  def reason = run["reason"]

  def messages = tmux.texts.select { |text| text.include?("background work") }

  def reminded = store.events("wr_1")["events"].select { |event| event["type"] == "step_reminded" }

  def expect_no_message
    expect(messages).to be_empty
    expect(reminded).to be_empty
    expect(reason).to include("code" => "turn_ended_background")
    expect(attempts).to contain_exactly(satisfy("be still open") { |attempt| !attempt.key?("ended_at") })
  end

  describe "a finished step with leftover work" do
    it "gets exactly one message, also from daemons started after it was sent" do
      hold_the_step
      live(290)
      expect_no_message

      live(10)
      expect(messages).to eq([message])

      start_daemon
      live(60)
      end_turn(done)
      live(1200)
      start_daemon
      live(1200)

      expect(reason).to include("code" => "turn_ended_background", "reported_done" => true)
      expect(messages).to eq([message])
      expect(reminded).to contain_exactly(include("step" => "build", "attempt" => 1, "pane" => "%5", "delivered" => true))
      expect(tmux.texts.grep(/clear/)).to be_empty
      expect(attempts.size).to eq(1)
    end

    it "gets it from a daemon started after the turn ended, once the pane has been quiet for a minute there" do
      hold_the_step
      live(260)
      start_daemon

      live(50)
      expect_no_message

      live(60)
      expect(messages).to eq([message])
    end

    it "passes on the same attempt with the files it already had, once the next turn ends with nothing left" do
      hold_the_step
      written = File.stat(plan).mtime
      live(300)
      expect(messages).to eq([message])

      live(30)
      end_turn(done, tasks: [])

      expect(attempts).to contain_exactly(include("n" => 1, "outcome" => "passed"))
      expect(File.stat(plan).mtime).to eq(written)
      expect(run["current"]).to eq("verify")
      expect(messages).to eq([message])
    end

    it "has the message in `workflow trace` as an event of its step and attempt" do
      hold_the_step
      live(300)

      expect(output_of("workflow", "trace", "wr_1")).to include("build#1 step_reminded  actor=daemon  cause=tick")
      rows = JSON.parse(output_of("workflow", "trace", "wr_1", "--json"))["transitions"].select { |each| each["type"] == "step_reminded" }
      expect(rows).to contain_exactly(include("kind" => "marker", "step" => "build", "attempt" => 1, "from" => nil, "to" => nil))
    end
  end

  # Each of these ends by taking the one thing that kept the message back away, and the message goes.
  describe "a step that is not finished" do
    {
      "said it is still running" => "Tests are going.\nWORKFLOW_STATUS: running - tests",
      "gave no status line" => "The plan is written."
    }.each do |what, words|
      it "gets none when its agent #{what}" do
        hold_the_step(words: words)
        live(1200)
        expect_no_message

        another_turn(done)
        live(300)
        expect(messages).to eq([message])
      end
    end

    it "gets none when it reported done without its file" do
      hold_the_step(files: false)
      expect(reason).to include("reported_done" => true)
      live(1200)
      expect_no_message

      write_plan
      another_turn(done)
      live(300)
      expect(messages).to eq([message])
    end

    it "gets none when its file was deleted after the turn ended" do
      hold_the_step
      File.delete(plan)
      live(1200)
      expect_no_message

      write_plan
      live(60)
      expect(messages).to eq([message])
    end
  end

  describe "a pane that can't take the line" do
    ["a draft", "an open dialog"].each do |what|
      it "gets none with #{what}, and the hold goes on" do
        hold_the_step
        held = reason
        block_the_pane(what)
        live(1200)

        expect_no_message
        expect(reason).to eq(held)

        input[0] = ""
        dialog[0] = nil
        live(70)
        expect(messages).to eq([message])
      end
    end

    it "lets the hold run out after 90 minutes as before, with nothing typed" do
      hold_the_step
      input[0] = "wait, also"

      live(90 * 60 - 10)
      expect_no_message

      live(20)
      expect(reason).to include("code" => "turn_ended_incomplete")
      expect(messages).to be_empty
    end

    describe "only once the line reaches the daemon" do
      # A person's draft lands between the run's look at the pane and the daemon's own.
      let(:connection_class) do
        box = input
        drafts = ["wait, also"]
        Class.new(super()) do
          define_method(:puts) do |line|
            box[0] = drafts.shift if line.include?("prompt_send") && drafts.any?
            super(line)
          end
        end
      end

      it "gets none, and gets it a minute after the draft is gone" do
        hold_the_step
        live(310)
        expect(attempts.last["background_reminder"]).to include("count" => 0, "refused" => "pane_busy")
        expect_no_message

        input[0] = ""
        live(70)
        expect(messages).to eq([message])
      end
    end
  end

  describe "a pane the daemon marks turn_stuck" do
    # The spinner moves on after the Stop, until the daemon has marked the pane and a sweep has recorded it.
    before do
      hold_the_step
      spinning[0] = true
      live(2200)
      expect(row).to include("turn_stuck" => true)
    end

    it "gets none, also before the next scan of a screen that came to rest" do
      expect_no_message

      spinning[0] = false
      now[0] += 60
      tick
      expect(row).to include("turn_stuck" => true)
      expect(attempts.last["background_reminder"]).to include("tried_at" => now.first.iso8601)
      expect_no_message

      live(120)
      expect(row).to include("turn_stuck" => false)
      expect(messages).to eq([message])
    end

    it "gets none from a new daemon that has not marked it, as the run's own record of the hang stands" do
      start_daemon
      live(600)
      # Two scans a minute apart, as when the machine sleeps: the daemon would type into a screen that stood so long, but
      # does not yet take it as proof that the turn is not hung.
      spinning[0] = false
      pass(10)
      now[0] += 60
      scan
      tick

      expect_no_message
      expect(row).to include("turn_stuck" => false, "unstuck_at" => nil)
      expect(run["hung_panes"]).to have_key("%5")
      expect(attempts.last["background_reminder"]).to eq("tried_at" => now.first.iso8601)

      live(120)
      expect(row["unstuck_at"]).not_to be_nil
      expect(messages).to eq([message])
    end
  end
end
