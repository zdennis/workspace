require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkflowEvaluation do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:dir) { Dir.mktmpdir("evaluation") }
  let(:artifacts) { File.join(dir, ".workflow", "wr_1") }
  let(:store) { RecordingRunStore.new }
  let(:change) { RecordingRunChange.new(store.runs) }
  let(:progress) { RecordingProgress.new }
  let(:panes) { RecordingWorkflowPanes.new(bound: {"wr_1" => "%3"}) }
  let(:checker) { RecordingChecker.new }
  let(:require_check) { RecordingRequire.new }
  let(:guard) { RecordingGuard.new }
  let(:commands) { RecordingCommandsConfig.new(test: "rake test") }
  let(:inbox) { RecordingInbox.new }
  let(:asks) { RecordingAskStore.new }

  after { FileUtils.rm_rf(dir) }

  def evaluation(**overrides)
    described_class.new(change: change, store: store, progress: progress, panes: panes, checker: checker, require_check: require_check,
      guard: guard, commands_config: commands, inbox_for: ->(_workspace) { inbox }, ask_for: ->(_workspace) { asks }, clock: -> { now }, **overrides)
  end

  def step(**overrides)
    {"id" => "plan", "produces" => ["plan.md"]}.merge(overrides)
  end

  def run_hash(definition_step: step, state: "running", **overrides)
    {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "project" => "app", "worktree" => dir, "artifacts_dir" => artifacts,
     "state" => "running", "current" => "plan", "pane" => "%3", "loops" => {}, "pending_context" => [], "reason" => nil,
     "definition" => {"id" => "flow", "max_attempts" => 5, "steps" => [definition_step]},
     "steps" => {"plan" => {"state" => state, "attempts" => [{"n" => 1, "started_at" => "2026-11-10T11:00:00.000Z"}]}}}.merge(overrides)
  end

  def stored(hash = run_hash)
    store.runs["wr_1"] = hash
  end

  def produce(name = "plan.md", at: now)
    FileUtils.mkdir_p(artifacts)
    path = File.join(artifacts, name)
    File.write(path, "done\n")
    File.utime(at, at, path)
    path
  end

  def deep_copy(value) = Marshal.load(Marshal.dump(value))

  def ctx = Workspace::WorkflowRunChange::Context.new("engine", "test")

  describe "#report" do
    it "stores the agent's report on the attempt and answers a Reported value" do
      stored

      reported = evaluation.report("wr_1", actor: "agent", status: "fail", summary: "tests fail", code: "flaky")

      expect(reported).to be_a(described_class::Reported)
      expect(reported).to be_frozen
      expect(reported.to_h).to eq(run_id: "wr_1", step: "plan", attempt: 1,
        reported: {"status" => "fail", "summary" => "tests fail", "code" => "flaky", "at" => "2026-11-10T12:00:00Z"})
      expect(store.runs["wr_1"]["steps"]["plan"]["attempts"].last["reported"]).to eq(reported.reported)
      expect(change.events).to eq([["wr_1", "step_reported", {"step" => "plan", "attempt" => 1, "status" => "fail"}]])
    end

    it "leaves out a code the agent did not give" do
      stored

      expect(evaluation.report("wr_1", actor: "agent", status: "pass").reported).to eq("status" => "pass", "summary" => nil, "at" => "2026-11-10T12:00:00Z")
    end

    %w[done running needs_input stuck].each do |state|
      it "stores a #{state} report as the attempt's status_report with source report, not as reported" do
        stored

        reported = evaluation.report("wr_1", actor: "agent", status: state, summary: "why")

        expected = {"state" => state, "detail" => "why", "at" => "2026-11-10T12:00:00Z", "source" => "report"}
        expect(reported.reported).to eq(expected)
        attempt = store.runs["wr_1"]["steps"]["plan"]["attempts"].last
        expect(attempt["status_report"]).to eq(expected)
        expect(attempt).not_to have_key("reported")
        expect(change.events).to eq([["wr_1", "step_reported", {"step" => "plan", "attempt" => 1, "status" => state}]])
      end
    end

    it "stores an empty detail when a stated status has no summary" do
      stored

      expect(evaluation.report("wr_1", actor: "agent", status: "done").reported).to include("detail" => "")
    end

    it "refuses a step that is not being worked on" do
      stored(run_hash(state: "passed"))

      expect { evaluation.report("wr_1", actor: "agent", status: "pass") }.to raise_error(Workspace::Error) { |error|
        expect(error.code).to eq("step_not_running")
        expect(error.details).to eq("run_id" => "wr_1", "step" => "plan", "state" => "passed")
      }
      expect(change.events).to be_empty
    end

    it "refuses a step being reviewed, since its attempt has ended" do
      stored(run_hash(state: "reviewing"))

      expect { evaluation.report("wr_1", actor: "agent", status: "pass") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("step_not_running") }
    end
  end

  describe "#turn_ended for the siblings of a fan_out group" do
    let(:panes) { RecordingWorkflowPanes.new(bound: {"wr_1" => {"lint" => "%3", "test" => "%4"}}, runs_on: {"%3" => "wr_1", "%4" => "wr_1"}) }

    # The cursor sits on the last sibling started, as the group's dispatch leaves it.
    def siblings
      attempt = [{"n" => 1, "started_at" => "2026-11-10T11:00:00.000Z"}]
      hash = run_hash
      hash["current"] = "test"
      hash["definition"]["steps"] = [step("id" => "lint", "group" => "checks", "produces" => ["lint.md"]), step("id" => "test", "group" => "checks", "produces" => ["test.md"])]
      hash["steps"] = {"lint" => {"state" => "running", "attempts" => attempt, "pane" => "%3"}, "test" => {"state" => "running", "attempts" => attempt, "pane" => "%4"}}
      hash
    end

    before do
      produce("lint.md")
      produce("test.md")
      stored(siblings)
    end

    it "decides the step the turn's pane is bound for, whichever step the cursor is on, and puts the cursor there" do
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3", step: "lint")

      expect(progress.calls).to eq([[:pass_step, "lint"]])
      expect(store.runs["wr_1"]["current"]).to eq("lint")
    end

    it "takes the step from the pane's binding when none is named" do
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(progress.calls).to eq([[:pass_step, "lint"]])
    end

    it "decides the cursor's own sibling from its pane" do
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%4", step: "test")

      expect(progress.calls).to eq([[:pass_step, "test"]])
    end

    it "ignores a pane that is not the named step's pane" do
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%4", step: "lint")
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%9", step: "lint")
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%9")

      expect(progress.calls).to be_empty
    end

    it "reports on the named sibling, not the cursor's step" do
      reported = evaluation.report("wr_1", actor: "agent", status: "pass", step: "lint")

      expect(reported.step).to eq("lint")
      expect(store.runs["wr_1"]["steps"]["lint"]["attempts"].last).to include("reported" => include("status" => "pass"))
      expect(store.runs["wr_1"]["steps"]["test"]["attempts"].last).not_to have_key("reported")
    end

    describe "a pane bound to the group whole" do
      # Two pane-free subagent siblings of one group: no pane slots, the run pane bound to the group.
      def group_hash(lints: "running", tests: "running", lint_report: nil)
        hash = run_hash
        hash["pane"] = "%3"
        hash["current"] = "test"
        hash["definition"]["steps"] = [step("id" => "lint", "group" => "checks", "execution_mode" => "subagents", "produces" => ["lint.md"]),
          step("id" => "test", "group" => "checks", "execution_mode" => "subagents", "produces" => ["test.md"])]
        attempt = [{"n" => 1, "started_at" => "2026-11-10T11:00:00.000Z"}]
        hash["steps"] = {
          "lint" => {"state" => lints, "attempts" => (if lints == "pending"
                                                        []
                                                      else
                                                        attempt.map { |each| lint_report ? each.merge(lint_report) : each }
                                                      end)},
          "test" => {"state" => tests, "attempts" => ((tests == "pending") ? [] : deep_copy(attempt))}
        }
        hash
      end

      it "judges every sibling still without an outcome, in order, and runs the group's join as each lands" do
        produce("lint.md")
        produce("test.md")
        stored(group_hash)

        evaluation.turn_ended("wr_1", actor: "agent", pane: "%3", group: "checks")

        expect(progress.calls).to eq([[:pass_step, "lint"], [:pass_step, "test"]])
      end

      it "judges a sibling that reported fail from its report, and the unreported one from its files" do
        produce("test.md")
        stored(group_hash(lint_report: {"reported" => {"status" => "fail", "summary" => "red", "at" => "2026-11-10T11:30:00.000Z"}}))

        evaluation.turn_ended("wr_1", actor: "agent", pane: "%3", group: "checks")

        expect(progress.calls).to match([[:fail_step, "lint", hash_including("cause" => "reported")], [:pass_step, "test"]])
      end

      it "ignores a pane that is not the run pane the group is bound to" do
        produce("lint.md")
        produce("test.md")
        stored(group_hash)

        evaluation.turn_ended("wr_1", actor: "agent", pane: "%9", group: "checks")

        expect(progress.calls).to be_empty
      end

      it "leaves a sibling whose attempt never started, and one whose turn began before this one, as they are" do
        produce("test.md")
        stored(group_hash(lints: "pending"))

        evaluation.turn_ended("wr_1", actor: "agent", pane: "%3", group: "checks", turn_started: Time.utc(2026, 11, 10, 11, 30))

        expect(progress.calls).to eq([[:pass_step, "test"]])
      end

      it "runs a sibling's outside check through the chain, then judges the sibling still open" do
        produce("lint.md")
        produce("test.md")
        hash = group_hash
        hash["definition"]["steps"][0]["status"] = {"command" => "test"}
        stored(hash)

        evaluation.turn_ended("wr_1", actor: "agent", pane: "%3", group: "checks")

        # lint's check ran outside the lock and passed it; the chain then judged test, and the mark is spent.
        expect(checker.calls).not_to be_empty
        expect(progress.calls).to eq([[:pass_step, "lint"], [:pass_step, "test"]])
        expect(store.runs["wr_1"]["steps"]["lint"]["attempts"].last["check"]).to include("exit_code" => 0)
        expect(store.runs["wr_1"]["group_turn"]).to be_nil
      end

      it "leaves a process_separation sibling of a mixed group to its own pane's turn end" do
        produce("test.md")
        hash = group_hash
        hash["definition"]["steps"][1] = step("id" => "test", "group" => "checks", "execution_mode" => "process_separation", "produces" => ["test.md"])
        hash["steps"]["test"]["pane"] = "%4"
        stored(hash)

        evaluation.turn_ended("wr_1", actor: "agent", pane: "%3", group: "checks")

        # lint (the subagent sibling) is judged; test works in its own pane and its own turn's end decides it.
        expect(progress.calls).to eq([[:pass_step, "lint"]])
        expect(store.runs["wr_1"]["steps"]["test"]["attempts"].last).not_to have_key("ended_at")
      end
    end

    it "keeps the cursor's step for a step named outside any group" do
      produce
      stored(run_hash)

      evaluation.turn_ended("wr_1", actor: "agent", pane: nil, step: "other")

      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end
  end

  describe "#turn_ended for a step of a group" do
    let(:bound) { {} }
    let(:panes) { RecordingWorkflowPanes.new(bound: bound) }

    def grouped_run(**own)
      hash = run_hash(definition_step: step("group" => "checks"))
      hash["steps"]["plan"].merge!(own)
      hash
    end

    it "judges a turn in the step's own recorded pane, not the run's" do
      produce
      stored(grouped_run("pane" => "%7"))

      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")
      expect(progress.calls).to be_empty

      evaluation.turn_ended("wr_1", actor: "agent", pane: "%7")
      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "falls back to the run's pane when the step records none" do
      produce
      stored(grouped_run)

      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    context "with a binding for the step" do
      let(:bound) { {"wr_1" => {"plan" => "%8"}} }

      it "judges the step's binding over a stale recorded pane" do
        produce
        stored(grouped_run("pane" => "%7"))

        evaluation.turn_ended("wr_1", actor: "agent", pane: "%7")
        expect(progress.calls).to be_empty

        evaluation.turn_ended("wr_1", actor: "agent", pane: "%8")
        expect(progress.calls).to eq([[:pass_step, "plan"]])
      end
    end

    context "with a binding for another step only" do
      let(:bound) { {"wr_1" => {"build" => "%9"}} }

      it "uses the recorded pane of the step" do
        produce
        stored(grouped_run("pane" => "%7"))

        evaluation.turn_ended("wr_1", actor: "agent", pane: "%9")
        expect(progress.calls).to be_empty

        evaluation.turn_ended("wr_1", actor: "agent", pane: "%7")
        expect(progress.calls).to eq([[:pass_step, "plan"]])
      end
    end

    it "ignores a pane recorded under an ungrouped step" do
      produce
      stored(run_hash.tap { |hash| hash["steps"]["plan"]["pane"] = "%7" })

      evaluation.turn_ended("wr_1", actor: "agent", pane: "%7")
      expect(progress.calls).to be_empty

      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")
      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end
  end

  describe "#turn_ended" do
    it "decides nothing for a parked run, another pane, or a turn that began before the attempt" do
      stored(run_hash("parked" => {"id" => "p1"}))
      expect(evaluation.turn_ended("wr_1", actor: "agent")).to be_a(Workspace::WorkflowRun)
      stored
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%9")
      evaluation.turn_ended("wr_1", actor: "agent", turn_started: Time.utc(2026, 11, 10, 10))
      evaluation.turn_ended("wr_1", actor: "agent", stopped_at: Time.utc(2026, 11, 10, 10))

      expect(store.runs["wr_1"]["reason"]).to be_nil
      expect(progress.calls).to be_empty
    end

    it "decides nothing for an attempt whose line a pause holds untyped, and judges one the hold does not name" do
      produce
      paused = {"since" => "2026-11-10T11:30:00Z", "by" => "person"}
      held = {"kind" => "delivery", "step" => "plan", "attempt" => 1, "delivery" => {"step" => "plan", "attempt" => 1}}
      stored(run_hash("paused" => paused, "pause_hold" => held))
      before = deep_copy(store.runs["wr_1"])

      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(store.runs["wr_1"]).to eq(before)
      expect(progress.calls).to be_empty

      stored(run_hash("paused" => paused, "pause_hold" => held.merge("attempt" => 0)))
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "drops a continue mark when a turn of the attempt ends, and decides the turn as any other" do
      mark = {"pane" => "%3", "pid" => 41, "kind" => "claude", "step" => "plan", "attempt" => 1}
      stored(run_hash("continue_pending" => mark, "paused" => {"since" => "2026-11-10T11:30:00Z", "by" => "person", "interrupt" => mark}))
      produce

      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(store.runs["wr_1"]).not_to have_key("continue_pending")
      expect(store.runs["wr_1"]["paused"]).to eq("since" => "2026-11-10T11:30:00Z", "by" => "person")
      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "follows up a review round the passing step registered, once the change is done" do
      rounds = []
      stored
      produce
      progress = RecordingProgress.new(review: {"round" => 1})

      evaluation(progress: progress, review_round: ->(run_id, review) { rounds << [run_id, review] && nil }).turn_ended("wr_1", actor: "agent")

      expect(progress.calls).to eq([[:pass_step, "plan"]])
      expect(rounds).to eq([["wr_1", {"round" => 1}]])
    end

    it "holds the step on turn_ended_incomplete when a file it produces is missing" do
      stored

      run = evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(run.state).to eq("waiting")
      expect(run.reason).to eq("code" => "turn_ended_incomplete", "since" => "2026-11-10T12:00:00Z",
        "details" => {"step" => "plan", "attempt" => 1, "missing" => [File.join(artifacts, "plan.md")], "stale" => []})
      expect(run.step("plan").state).to eq("running")
    end

    it "counts a file an earlier attempt left as stale" do
      stored
      path = produce(at: Time.utc(2026, 11, 10, 10))

      expect(evaluation.turn_ended("wr_1", actor: "agent").reason["details"]).to include("missing" => [], "stale" => [path])
    end

    it "holds a turn that ended with background tasks on turn_ended_background" do
      stored

      run = evaluation.turn_ended("wr_1", actor: "agent", background: [{"id" => "b1", "type" => "bash"}])

      expect(run.reason).to include("code" => "turn_ended_background", "seen_at" => "2026-11-10T12:00:00Z")
      expect(run.reason["details"]["tasks"]).to eq([{"id" => "b1", "type" => "bash"}])
    end

    it "holds a turn with background tasks whose produced files are written, before its require proofs are judged" do
      produce
      require_check = RecordingRequire.new(checks: [{"proof" => "plan_status", "code" => "require_plan_status", "detail" => "found active"}])
      stored(run_hash(definition_step: step("require" => [{"plan_status" => "done"}])))

      run = evaluation(require_check: require_check).turn_ended("wr_1", actor: "agent", background: [{"id" => "a1", "type" => "subagent"}])

      expect(run.reason).to include("code" => "turn_ended_background", "seen_at" => "2026-11-10T12:00:00Z")
      expect(run.reason["details"]).to include("missing" => [], "tasks" => [{"id" => "a1", "type" => "subagent"}])
      expect(require_check.calls).to be_empty
      expect(progress.calls).to be_empty
    end

    it "judges the require proofs of a turn with written files and no background tasks" do
      produce
      require_check = RecordingRequire.new(checks: [{"proof" => "plan_status", "code" => "require_plan_status", "detail" => "found active"}])
      stored(run_hash(definition_step: step("require" => [{"plan_status" => "done"}])))

      evaluation(require_check: require_check).turn_ended("wr_1", actor: "agent", background: [])

      expect(require_check.calls).to eq([[:check, "plan", 1, {from: 0}]])
      expect(progress.calls.first).to match([:fail_step, "plan", hash_including("cause" => "require", "code" => "require_plan_status")])
    end

    it "fails the step with the agent's word when it reported fail" do
      stored(run_hash.tap { |run| run["steps"]["plan"]["attempts"].last["reported"] = {"status" => "fail", "summary" => "no", "code" => "flaky"} })

      run = evaluation.turn_ended("wr_1", actor: "agent")

      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "reported", "summary" => "no", "code" => "flaky", "code_source" => "agent"}]])
      expect(run.step("plan").state).to eq("failed")
    end

    it "passes a step with its files and no status check" do
      stored
      produce

      run = evaluation.turn_ended("wr_1", actor: "agent")

      expect(progress.calls).to eq([[:pass_step, "plan"]])
      expect(run.step("plan").state).to eq("passed")
      expect(checker.calls).to be_empty
    end

    it "reads the status command through the run's workspace, not its project" do
      stored(run_hash(:definition_step => step("status" => {"command" => "test", "timeout" => 60}), "workspace" => "app.wt-feature"))
      produce
      evaluation.turn_ended("wr_1", actor: "agent")
      expect(commands.calls).to eq([[:for_project, "app.wt-feature"]])
    end

    it "runs the status check outside the lock and passes the step when it exits 0" do
      stored(run_hash(definition_step: step("status" => {"command" => "test", "timeout" => 60})))
      produce
      log = File.join(artifacts, "steps", "plan.1.check.log")

      run = evaluation.turn_ended("wr_1", actor: "agent")

      expect(change.calls.size).to eq(2)
      expect(checker.calls).to eq([[:call, {command: "rake test", cwd: dir, timeout: 60, log: log, env: Workspace::WorkflowCheck.env_for(run)}]])
      expect(checker.stop_answers).to eq([false])
      expect(commands.calls).to eq([[:for_project, "app"]])
      expect(run.step("plan").last_attempt.check).to eq("started_at" => "2026-11-10T12:00:00Z", "log" => log, "command" => "rake test",
        "ended_at" => "2026-11-10T12:00:00Z", "exit_code" => 0, "timed_out" => false)
      expect(change.events).to eq([["wr_1", "check_finished", {"step" => "plan", "attempt" => 1, "exit_code" => 0}]])
      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "fails the step on a failed check, with the code its log names when the step lets it" do
      stored(run_hash(definition_step: step("status" => {"run" => "make check", "report_code" => true})))
      produce
      log = File.join(artifacts, "steps", "plan.1.check.log")
      FileUtils.mkdir_p(File.dirname(log))
      File.write(log, "lots of output\ncode: plan_edited\n\n")
      checker = RecordingChecker.new(result: {exit_code: 1, timed_out: false, error: nil})

      evaluation(checker: checker).turn_ended("wr_1", actor: "agent")

      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "check", "exit_code" => 1, "timed_out" => false, "log" => log,
                                                          "code" => "plan_edited", "code_source" => "check"}]])
    end

    it "keeps the engine's code when the log names one the engine hands out itself" do
      stored(run_hash(definition_step: step("status" => {"run" => "make check", "report_code" => true})))
      produce
      log = File.join(artifacts, "steps", "plan.1.check.log")
      FileUtils.mkdir_p(File.dirname(log))
      File.write(log, "code: check_timed_out\n")

      evaluation(checker: RecordingChecker.new(result: {exit_code: 2, timed_out: false, error: nil})).turn_ended("wr_1", actor: "agent")

      expect(progress.calls.last[2]).to include("code" => "check_failed", "code_source" => "engine")
    end

    it "fails the step without running anything when the workspace's command is not set" do
      stored(run_hash(definition_step: step("status" => {"command" => "lint"})))
      produce

      evaluation(commands_config: RecordingCommandsConfig.new).turn_ended("wr_1", actor: "agent")

      expect(checker.calls).to be_empty
      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "check", "timed_out" => false, "error" => "the workspace's lint command is not set",
                                                          "log" => File.join(artifacts, "steps", "plan.1.check.log"), "code" => "check_error", "code_source" => "engine"}]])
    end
  end

  describe "a retry: check route" do
    # Answers each scripted run in turn, writing its log text first; the last one repeats.
    let(:scripted_checker) do
      Class.new do
        attr_reader :logs, :stop_answers

        def initialize(*runs)
          @runs = runs
          @logs = []
          @stop_answers = []
        end

        def call(cwd:, timeout:, log:, command: nil, argv: nil, stop_when: nil, env: {}, err_log: nil)
          @stop_answers << stop_when&.call
          result, text = @runs[[@logs.size, @runs.size - 1].min]
          @logs << log
          FileUtils.mkdir_p(File.dirname(log))
          File.write(log, text)
          result
        end
      end
    end

    let(:failed) { {exit_code: 1, timed_out: false, error: nil} }
    let(:passed) { {exit_code: 0, timed_out: false, error: nil} }

    def log(name) = File.join(artifacts, "steps", name)

    def routed(max)
      stored(run_hash(definition_step: step("status" => {"run" => "make check", "report_code" => true},
        "on_fail_routes" => {"flaky" => {"retry" => "check", "max" => max}})))
      produce
    end

    it "runs the check again in the same attempt, each run with its own log, and passes the step when a later run passes" do
      routed(2)
      checker = scripted_checker.new([failed, "code: flaky\n"], [failed, "code: flaky\n"], [passed, "ok\n"])

      run = evaluation(checker: checker).turn_ended("wr_1", actor: "agent")

      expect(checker.logs).to eq([log("plan.1.check.log"), log("plan.1.check.2.log"), log("plan.1.check.3.log")])
      expect(progress.calls).to eq([[:pass_step, "plan"]])
      attempt = run.step("plan").last_attempt
      expect(run.step("plan").attempts.size).to eq(1)
      expect(attempt.check_runs.map { |each| [each["log"], each["code"], each["exit_code"]] })
        .to eq([[log("plan.1.check.log"), "flaky", 1], [log("plan.1.check.2.log"), "flaky", 1]])
      expect(attempt.check).to include("log" => log("plan.1.check.3.log"), "exit_code" => 0)
      expect(run.loops).to eq("plan#flaky" => 2)
      expect(change.events.map { |each| each[1..] }).to eq([
        ["check_finished", {"step" => "plan", "attempt" => 1, "exit_code" => 1}],
        ["check_retried", {"step" => "plan", "attempt" => 1, "code" => "flaky", "count" => 1, "max" => 2}],
        ["check_finished", {"step" => "plan", "attempt" => 1, "exit_code" => 1}],
        ["check_retried", {"step" => "plan", "attempt" => 1, "code" => "flaky", "count" => 2, "max" => 2}],
        ["check_finished", {"step" => "plan", "attempt" => 1, "exit_code" => 0}]
      ])
    end

    it "fails the step with the last run's failure once the route's max is spent" do
      routed(1)
      checker = scripted_checker.new([failed, "code: flaky\n"])

      run = evaluation(checker: checker).turn_ended("wr_1", actor: "agent")

      expect(checker.logs).to eq([log("plan.1.check.log"), log("plan.1.check.2.log")])
      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "check", "exit_code" => 1, "timed_out" => false, "log" => log("plan.1.check.2.log"),
                                                          "code" => "flaky", "code_source" => "check"}]])
      expect(run.loops).to eq("plan#flaky" => 1)
    end

    it "fails the step at once on a code the route does not name" do
      routed(3)
      checker = scripted_checker.new([failed, "code: other\n"])

      evaluation(checker: checker).turn_ended("wr_1", actor: "agent")

      expect(checker.logs).to eq([log("plan.1.check.log")])
      expect(progress.calls.map(&:first)).to eq([:fail_step])
      expect(store.runs["wr_1"]["loops"]).to eq({})
    end

    it "stops and drops the result of a run the check was started again over" do
      run = run_hash(definition_step: step("status" => {"run" => "make check"}), state: "checking")
      run["steps"]["plan"]["attempts"].last.merge!("check" => {"started_at" => "2026-11-10T11:59:00Z", "log" => log("plan.1.check.2.log")},
        "check_runs" => [{"log" => log("plan.1.check.log"), "code" => "flaky", "exit_code" => 1}])
      stored(run)
      before = deep_copy(run)
      checker = scripted_checker.new([failed, "code: flaky\n"])
      stale = {"step" => "plan", "attempt" => 1, "command" => "make check", "timeout" => 60, "log" => log("plan.1.check.log"), "cwd" => dir}

      evaluation(checker: checker).finish_check("wr_1", stale, "engine", "turn_ended")

      expect(checker.stop_answers).to eq([true])
      expect(store.runs["wr_1"]).to eq(before)
      expect(progress.calls).to be_empty
    end
  end

  describe "#turn_ended status_report" do
    let(:reads) { [] }
    let(:message) { {"text" => "All done.\nWORKFLOW_STATUS: done — plan written"} }
    let(:reader) do
      reads_log = reads
      msg = -> { message }
      Class.new do
        define_method(:last_assistant_message) { |path| reads_log << path && msg.call }
      end.new
    end

    def attempt = store.runs["wr_1"]["steps"]["plan"]["attempts"].last

    before do
      produce
      stored
    end

    it "stores the state, detail and time of the status line on the attempt" do
      evaluation(transcript: reader).turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl")

      expect(reads).to eq(["/t/s.jsonl"])
      expect(attempt["status_report"]).to eq("state" => "done", "detail" => "plan written", "at" => "2026-11-10T12:00:00Z")
    end

    it "stores nothing without a transcript path, and reads nothing" do
      evaluation(transcript: reader).turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(reads).to be_empty
      expect(attempt).not_to have_key("status_report")
    end

    it "stores nothing when no reader is injected" do
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl")

      expect(attempt).not_to have_key("status_report")
    end

    it "stores nothing for a message with no status line" do
      message["text"] = "All done, nothing else to say."
      evaluation(transcript: reader).turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl")

      expect(attempt).not_to have_key("status_report")
    end

    it "stores nothing when there is no message" do
      empty = Class.new { def last_assistant_message(_path) = nil }.new
      evaluation(transcript: empty).turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl")

      expect(attempt).not_to have_key("status_report")
    end

    it "leaves the step judged as before" do
      evaluation(transcript: reader).turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl")

      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end
  end

  describe "#turn_ended after a stated report from `step done`" do
    let(:line) { "WORKFLOW_STATUS: done" }
    let(:reader) do
      msg = -> { {"text" => "Finished.\n#{line}"} }
      Class.new { define_method(:last_assistant_message) { |_path| msg.call } }.new
    end

    def attempt = store.runs["wr_1"]["steps"]["plan"]["attempts"].last

    def end_turn
      evaluation(transcript: reader).turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl")
    end

    it "holds on a reported needs_input over a parsed done line and consumes the report" do
      produce
      stored
      evaluation.report("wr_1", actor: "agent", status: "needs_input", summary: "which database?")

      run = end_turn

      expect(progress.calls).to be_empty
      expect(run.reason).to include("code" => "waiting_agent_input")
      expect(run.reason["details"]).to include("state" => "needs_input", "detail" => "which database?")
      expect(attempt).not_to have_key("status_report")
    end

    it "decides only the first judging: a later turn on current evidence passes" do
      produce
      stored
      evaluation.report("wr_1", actor: "agent", status: "needs_input", summary: "which database?")
      end_turn
      expect(progress.calls).to be_empty

      run = end_turn

      expect(run.step("plan").state).to eq("passed")
      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "does not wake forever on a reported running" do
      stored
      evaluation.report("wr_1", actor: "agent", status: "running")
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      run = evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(run.reason).to include("code" => "turn_ended_incomplete")
    end

    it "does not let a consumed done mask a later parsed needs_input" do
      produce
      stored
      evaluation.report("wr_1", actor: "agent", status: "done")
      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")
      store.runs["wr_1"]["steps"]["plan"]["state"] = "running"
      store.runs["wr_1"]["state"] = "running"
      line_reader = Class.new { def last_assistant_message(_path) = {"text" => "x\nWORKFLOW_STATUS: needs_input — q"} }.new

      run = evaluation(transcript: line_reader).turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl")

      expect(run.reason).to include("code" => "waiting_agent_input")
    end

    it "is overwritten by a fresh step done" do
      stored
      evaluation.report("wr_1", actor: "agent", status: "needs_input", summary: "first")
      evaluation.report("wr_1", actor: "agent", status: "stuck", summary: "second")

      expect(attempt["status_report"]).to include("state" => "stuck", "detail" => "second", "source" => "report")
    end

    it "caps the stored detail at the parser's bound" do
      stored
      evaluation.report("wr_1", actor: "agent", status: "needs_input", summary: "q" * 500)

      expect(attempt["status_report"]["detail"].size).to eq(Workspace::WorkflowReportedStatus::TAIL_CHARS)
    end

    it "lets a reported fail win over a later explicit needs_input" do
      produce
      stored
      evaluation.report("wr_1", actor: "agent", status: "fail", summary: "broke")
      evaluation.report("wr_1", actor: "agent", status: "needs_input", summary: "q")

      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(progress.calls.map(&:first)).to eq([:fail_step])
    end

    it "lets a reported done fall through to the checks over a parsed needs_input line" do
      produce
      stored
      evaluation.report("wr_1", actor: "agent", status: "done")
      @line = nil

      line_reader = Class.new { def last_assistant_message(_path) = {"text" => "x\nWORKFLOW_STATUS: needs_input — q"} }.new
      evaluation(transcript: line_reader).turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl")

      expect(progress.calls).to eq([[:pass_step, "plan"]])
      expect(attempt).not_to have_key("status_report")
    end

    it "wakes on a reported running when a file is missing" do
      stored
      evaluation.report("wr_1", actor: "agent", status: "running")

      run = evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(run.reason).to include("code" => "turn_ended_background")
    end

    it "still holds when a resume judges the attempt with no stated line" do
      produce
      stored
      evaluation.report("wr_1", actor: "agent", status: "stuck", summary: "blocked")

      run = evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(run.reason).to include("code" => "waiting_agent_input")
    end

    it "does not let a stored parsed status_report hold a later judging" do
      produce
      stored(run_hash.tap { |r| r["steps"]["plan"]["attempts"].last["status_report"] = {"state" => "needs_input", "detail" => "q", "at" => "t"} })

      evaluation.turn_ended("wr_1", actor: "agent", pane: "%3")

      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end
  end

  describe "#turn_ended with a stated status" do
    let(:line) { "WORKFLOW_STATUS: done" }
    let(:reader) do
      msg = -> { {"text" => "Finished.\n#{line}"} }
      Class.new { define_method(:last_assistant_message) { |_path| msg.call } }.new
    end

    def attempt = store.runs["wr_1"]["steps"]["plan"]["attempts"].last

    def end_turn(overrides: {}, **args)
      evaluation(transcript: reader, **overrides).turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl", **args)
    end

    context "when needs_input" do
      let(:line) { "WORKFLOW_STATUS: needs_input — which database?" }

      it "holds with waiting_agent_input even when the checks would pass" do
        produce
        stored

        run = end_turn

        expect(progress.calls).to be_empty
        expect(run.state).to eq("waiting")
        expect(run.reason).to eq("code" => "waiting_agent_input", "since" => "2026-11-10T12:00:00Z",
          "details" => {"step" => "plan", "attempt" => 1, "state" => "needs_input", "detail" => "which database?"})
        expect(run.step("plan").state).to eq("running")
      end

      it "records one ask with the detail as the question and no default taken" do
        stored

        end_turn

        expect(asks.calls).to eq([{"question" => "which database?", "default" => "workflow held; no default taken",
                                   "context" => nil, "pane" => "%3", "worktree" => dir}])
        expect(attempt["asked_input"]).to be(true)
      end

      it "records no second ask when the same attempt ends another turn in the hold" do
        stored

        end_turn
        expect(attempt["asked_input"]).to be(true)
        run = end_turn

        expect(run.reason).to include("code" => "waiting_agent_input")
        expect(attempt["asked_input"]).to be(true)
        expect(asks.calls.size).to eq(1)
      end

      it "records no ask when the agent reported its outcome out of band" do
        produce
        stored(run_hash.tap { |run| run["steps"]["plan"]["attempts"].last["reported"] = {"status" => "pass"} })

        run = end_turn

        expect(run.reason).to be_nil.or(satisfy { |reason| reason["code"] != "waiting_agent_input" })
        expect(progress.calls).to eq([[:pass_step, "plan"]])
        expect(asks.calls).to be_empty
      end

      [Workspace::Error.new("ask store unreadable"), Errno::EACCES.new("asks.json")].each do |error|
        it "still holds, leaves asked_input unset and asks on the next advance when the ask write raises #{error.class}" do
          stored
          failing = ->(_workspace) { raise error }

          run = end_turn(overrides: {ask_for: failing})

          expect(run.reason).to include("code" => "waiting_agent_input")
          expect(run.state).to eq("waiting")
          expect(attempt).not_to have_key("asked_input")

          end_turn
          expect(asks.calls.map { |call| call["question"] }).to eq(["which database?"])
          expect(attempt["asked_input"]).to be(true)
        end
      end

      describe "agent_asked" do
        let(:turn_started) { Time.utc(2026, 11, 10, 11, 30, 0, 600_000) }
        let(:asks) { RecordingAskStore.new(records: records) }
        let(:records) { [agent_ask] }

        def agent_ask(**overrides)
          {"id" => "a1", "question" => "which database?", "default" => "postgres", "pane" => "%3", "asked_at" => "2026-11-10T11:45:00Z", "status" => "open"}
            .merge(overrides.transform_keys(&:to_s))
        end

        def details(turn_started: self.turn_started, **args)
          stored
          run = end_turn(turn_started: turn_started, **args)
          expect(run.reason).to include("code" => "waiting_agent_input")
          run.reason["details"]
        end

        it "is set when the agent ran workspace ask in the turn" do
          expect(details).to include("agent_asked" => true)
        end

        it "is set for an ask in the turn's first second, whose asked_at has no fraction" do
          records.replace([agent_ask(asked_at: "2026-11-10T11:30:00Z")])

          expect(details).to include("agent_asked" => true)
        end

        %w[answered withdrawn].each do |status|
          it "is set for an ask #{status} since" do
            records.replace([agent_ask(status: status)])

            expect(details).to include("agent_asked" => true)
          end
        end

        it "is set when a record with no readable time comes before the agent's ask" do
          records.unshift(agent_ask(asked_at: nil))

          expect(details).to include("agent_asked" => true)
        end

        {
          "from another pane" => {pane: "%9"},
          "from an earlier turn" => {asked_at: "2026-11-10T11:29:59Z"},
          "the engine recorded" => {default: described_class::ASK_DEFAULT},
          "with a time that can't be parsed" => {asked_at: "yesterday"}
        }.each do |which, overrides|
          it "is left out for an ask #{which}" do
            records.replace([agent_ask(**overrides)])

            expect(details).not_to have_key("agent_asked")
          end
        end

        it "is left out when the turn's start is not known" do
          expect(details(turn_started: nil)).not_to have_key("agent_asked")
        end

        [Workspace::Error.new("ask store unreadable"), Errno::EACCES.new("asks.json"), IOError.new("closed")].each do |error|
          it "is left out, and the run still held, when reading the store raises #{error.class}" do
            allow(asks).to receive(:list).and_raise(error)

            expect(details).not_to have_key("agent_asked")
          end
        end

        it "is left out when no ask store is given" do
          expect(details(overrides: {ask_for: nil})).not_to have_key("agent_asked")
        end

        it "looks for an ask from a sibling's own pane, not the run's" do
          panes = RecordingWorkflowPanes.new(bound: {"wr_1" => {"lint" => "%3", "test" => "%4"}}, runs_on: {"%3" => "wr_1", "%4" => "wr_1"})
          hash = run_hash("current" => "test")
          hash["definition"]["steps"] = %w[lint test].map { |id| step("id" => id, "group" => "checks") }
          hash["steps"] = {"lint" => "%3", "test" => "%4"}.transform_values { |pane| {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-11-10T11:00:00.000Z"}], "pane" => pane} }
          records.replace([agent_ask(pane: "%4")])
          held = lambda do |pane|
            stored(Marshal.load(Marshal.dump(hash)))
            evaluation(transcript: reader, panes: panes).turn_ended("wr_1", actor: "agent", pane: pane, transcript_path: "/t/s.jsonl", turn_started: turn_started)
          end

          expect(held.call("%4").reason_for("test")["details"]).to include("agent_asked" => true)
          expect(held.call("%3").reason_for("lint")["details"]).not_to have_key("agent_asked")
        end
      end

      it "does not hold when the agent reported its outcome out of band" do
        produce
        stored(run_hash.tap { |run| run["steps"]["plan"]["attempts"].last["reported"] = {"status" => "pass"} })

        end_turn

        expect(progress.calls).to eq([[:pass_step, "plan"]])
      end
    end

    context "when needs_input with no detail" do
      let(:line) { "WORKFLOW_STATUS: needs_input" }

      it "holds but records no ask" do
        stored

        run = end_turn

        expect(run.reason).to include("code" => "waiting_agent_input")
        expect(asks.calls).to be_empty
        expect(attempt).not_to have_key("asked_input")
      end
    end

    context "when stuck" do
      let(:line) { "WORKFLOW_STATUS: stuck — cannot reach the registry" }

      it "records no ask" do
        stored

        end_turn

        expect(asks.calls).to be_empty
      end

      it "holds with the detail as the reason" do
        stored

        run = end_turn

        expect(run.reason).to include("code" => "waiting_agent_input")
        expect(run.reason["details"]).to include("state" => "stuck", "detail" => "cannot reach the registry")
        expect(run.state).to eq("waiting")
        expect(run.step("plan").state).to eq("running")
        expect(progress.calls).to be_empty
      end
    end

    context "when running" do
      let(:line) { "WORKFLOW_STATUS: running — tests still going" }

      it "waits on turn_ended_background instead of turn_ended_incomplete" do
        stored

        run = end_turn

        expect(run.reason).to include("code" => "turn_ended_background", "seen_at" => "2026-11-10T12:00:00Z")
        expect(run.reason["details"]["tasks"]).to eq([])
      end

      it "keeps the listed tasks when there are background tasks" do
        stored

        run = end_turn(background: [{"id" => "b1", "type" => "bash"}])

        expect(run.reason["details"]["tasks"]).to eq([{"id" => "b1", "type" => "bash"}])
      end

      it "holds a step whose produced files are written, before its require proofs are judged" do
        produce
        require_check = RecordingRequire.new(checks: [{"proof" => "plan_status", "code" => "require_plan_status", "detail" => "found active"}])
        stored(run_hash(definition_step: step("require" => [{"plan_status" => "done"}])))

        run = end_turn(overrides: {require_check: require_check})

        expect(run.reason).to include("code" => "turn_ended_background", "seen_at" => "2026-11-10T12:00:00Z")
        expect(run.reason["details"]).to include("missing" => [], "stale" => [], "tasks" => [])
        expect(run.state).to eq("waiting")
        expect(run.step("plan").state).to eq("running")
        expect(require_check.calls).to be_empty
        expect(progress.calls).to be_empty
      end

      it "does not hold when the agent reported its outcome out of band" do
        produce
        stored(run_hash.tap { |run| run["steps"]["plan"]["attempts"].last["reported"] = {"status" => "pass"} })

        end_turn

        expect(progress.calls).to eq([[:pass_step, "plan"]])
      end
    end

    context "when done" do
      it "fails to complete when the produced file is missing" do
        stored

        run = end_turn

        expect(run.reason["code"]).to eq("turn_ended_incomplete")
        expect(run.step("plan").state).to eq("running")
        expect(progress.calls).to be_empty
      end

      it "passes when the checks pass" do
        produce
        stored

        end_turn

        expect(progress.calls).to eq([[:pass_step, "plan"]])
      end

      it "judges the require proofs once the produced files are written" do
        produce
        require_check = RecordingRequire.new(checks: [{"proof" => "plan_status", "code" => "require_plan_status", "detail" => "found active"}])
        stored(run_hash(definition_step: step("require" => [{"plan_status" => "done"}])))

        end_turn(overrides: {require_check: require_check})

        expect(require_check.calls).to eq([[:check, "plan", 1, {from: 0}]])
        expect(progress.calls.first).to match([:fail_step, "plan", hash_including("cause" => "require", "code" => "require_plan_status")])
      end

      it "loses to an out-of-band reported fail" do
        produce
        stored(run_hash.tap { |run| run["steps"]["plan"]["attempts"].last["reported"] = {"status" => "fail", "summary" => "no"} })

        end_turn

        expect(progress.calls.first).to eq([:fail_step, "plan", {"cause" => "reported", "summary" => "no", "code" => "reported", "code_source" => "engine"}])
      end
    end

    context "with a report stored from an earlier turn" do
      let(:stale) { {"state" => "needs_input", "detail" => "which database?", "at" => "2026-11-10T11:30:00Z"} }

      before do
        produce
        stored(run_hash.tap { |run| run["steps"]["plan"]["attempts"].last["status_report"] = stale })
      end

      it "does not hold a resume's judging, which brings no report" do
        run = evaluation.evaluate(store.runs["wr_1"], ctx: ctx)

        expect(run.reason).to be_nil
        expect(progress.calls).to eq([[:pass_step, "plan"]])
      end

      it "does not hold a later turn that ends with no status line, and keeps the stored report" do
        empty = Class.new { def last_assistant_message(_path) = {"text" => "all done"} }.new

        run = evaluation(transcript: empty).turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl")

        expect(run.reason).to be_nil
        expect(progress.calls).to eq([[:pass_step, "plan"]])
        expect(attempt["status_report"]).to eq(stale)
      end

      it "does not take a stored running report for a wake" do
        FileUtils.rm_f(File.join(artifacts, "plan.md"))
        store.runs["wr_1"]["steps"]["plan"]["attempts"].last["status_report"] = stale.merge("state" => "running")

        run = evaluation.evaluate(store.runs["wr_1"], ctx: ctx)

        expect(run.reason["code"]).to eq("turn_ended_incomplete")
      end
    end

    it "leaves today's turn_ended_incomplete when there is no status line" do
      stored
      empty = Class.new { def last_assistant_message(_path) = {"text" => "nothing"} }.new

      run = evaluation(transcript: empty).turn_ended("wr_1", actor: "agent", pane: "%3", transcript_path: "/t/s.jsonl")

      expect(run.reason["code"]).to eq("turn_ended_incomplete")
    end
  end

  describe "a step being reviewed" do
    let(:tally) { RecordingReviewTally.new(outcome: :approved, reviews: [{"reviewer" => "skeptic"}]) }
    let(:round) { {"round" => 1, "delivery" => nil, "pane" => "%9", "started_at" => "2026-11-10T11:30:00.000Z", "pending" => ["skeptic"], "redeliveries" => 0} }

    def reviewing(**overrides)
      run_hash(definition_step: step("review" => {"from" => ["skeptic"]}), state: "reviewing", **overrides).tap do |hash|
        hash["steps"]["plan"]["review"] = round
        hash["steps"]["plan"]["attempts"][0].merge!("ended_at" => "2026-11-10T11:20:00Z", "outcome" => "checks_passed")
      end
    end

    it "decides the round when the review pane's turn ends, through the tally" do
      stored(reviewing)

      evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 31))

      expect(tally.calls).to eq([[:call, "wr_1", "plan", round]])
      expect(progress.calls).to eq([[:decide_review, "plan", {outcome: :approved, reviews: [{"reviewer" => "skeptic"}]}]])
      expect(store.runs["wr_1"]["steps"]["plan"]["state"]).to eq("passed")
    end

    describe "against the checkout the round began with" do
      let(:snapshot) { {"head" => "a" * 40, "tree_sha256" => "t" * 64} }
      let(:round) { super().merge("snapshot" => snapshot) }
      let(:progress) { Workspace::WorkflowProgress.new(change: change, store: store, dispatch: RecordingDispatch.new, attempt_record: RecordingAttemptRecord.new, panes: panes, log_tail: RecordingLogTail.new, failure_signature: Workspace::WorkflowFailureSignature.new, clock: -> { now }) }

      it "goes on to the tally when nothing changed" do
        stored(reviewing)

        evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9")

        expect(guard.calls.map(&:first)).to eq([:round_check])
        expect(guard.calls.last[2]).to eq(snapshot)
        expect(tally.calls.size).to eq(1)
      end

      it "stops a changed checkout review_guard, the round recorded, with no tally, no loop and no round spent" do
        stored(reviewing.tap { |hash| hash["steps"]["plan"]["review_rounds"] = 1 })
        changed = RecordingGuard.new(round_found: {"changed" => ["tree"], "snapshot_head" => "a" * 40, "head" => "a" * 40})

        run = evaluation(review_tally: tally, guard: changed).turn_ended("wr_1", actor: "agent", pane: "%9")

        expect(tally.calls).to be_empty
        expect(run.state).to eq("waiting")
        expect(run.reason).to include("code" => "review_guard")
        expect(run.reason["details"]).to include("step" => "plan", "attempt" => 1, "round" => 1, "changed" => ["tree"])
        plan = run.step("plan")
        expect(plan.state).to eq("reviewing")
        expect(plan.review_rounds).to eq(1)
        expect(plan.review).to include("recorded" => true)
        expect(plan.last_attempt.to_h["rounds"].map { |each| each["ended"] }).to eq(["review_guard"])
        expect(plan.last_attempt.to_h["outcome"]).to eq("checks_passed")
        expect(change.reviews).to be_empty
        expect(change.events.map { |each| each[1] }).to include("review_ended")
      end

      it "stops review_incomplete, not a pass, when the checkout can't be compared" do
        stored(reviewing)
        unread = RecordingGuard.new(round_found: {"unread" => ["tree"]})

        run = evaluation(review_tally: tally, guard: unread).turn_ended("wr_1", actor: "agent", pane: "%9")

        expect(tally.calls).to be_empty
        expect(run.reason["code"]).to eq("review_incomplete")
        expect(run.reason["details"]["problem"]).to include("tree unread")
      end

      it "checks before the revision is computed again" do
        stored(reviewing)
        changed = RecordingGuard.new(round_found: {"changed" => ["head"], "snapshot_head" => "a" * 40, "head" => "b" * 40})
        revision = RecordingReviewRevision.new({revision: "rev1", problem: nil})

        run = evaluation(review_tally: tally, guard: changed, review_revision: revision).turn_ended("wr_1", actor: "agent", pane: "%9")

        expect(revision.calls).to be_empty
        expect(change.review_ends).to be_empty
        expect(run.reason["code"]).to eq("review_guard")
      end
    end

    it "leaves the round undecided while the review pane's Stop lists background tasks, and decides it on the next Stop with none" do
      stored(reviewing)
      tasks = [{"id" => "a1", "type" => "subagent"}, {"id" => "a2", "type" => "subagent"}]

      held = evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 31), background: tasks)

      expect(tally.calls).to be_empty
      expect(progress.calls).to be_empty
      expect(held.step("plan").state).to eq("reviewing")
      expect(held.reason).to be_nil
      expect(change.events).to eq([["wr_1", "review_turn_held", {"step" => "plan", "attempt" => 1, "round" => 1, "tasks" => tasks}]])

      evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 35), background: [])

      expect(tally.calls).to eq([[:call, "wr_1", "plan", round]])
      expect(store.runs["wr_1"]["steps"]["plan"]["state"]).to eq("passed")
    end

    it "decides a round the sweep interrupted for a time limit even when the Stop lists background tasks" do
      stored(reviewing.tap { |hash| hash["steps"]["plan"]["review"] = round.merge("sweep" => {"interrupt" => {"state" => "sent", "at" => "2026-11-10T11:59:00Z"}}) })

      evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 31), background: [{"id" => "a1", "type" => "subagent"}])

      expect(tally.calls.size).to eq(1)
      expect(progress.calls.map(&:first)).to eq([:decide_review])
      expect(change.events.map { |each| each[1] }).not_to include("review_turn_held")
    end

    it "ignores a turn's end in the author's pane, a turn begun before the round, and a stopped round" do
      stored(reviewing)
      evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%3")
      evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent")
      evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 29))
      evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", stopped_at: Time.utc(2026, 11, 10, 11, 29))
      stored(reviewing("reason" => {"code" => "review_incomplete"}))
      evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9")

      expect(tally.calls).to be_empty
      expect(progress.calls).to be_empty
    end

    describe "in a window an earlier round left, being cleared for this one" do
      let(:round) { super().merge("clear_from" => "2026-11-10T11:40:00.000Z") }

      it "ignores the end of a turn a person had there before the clear, and one whose start is not known, costing no round" do
        stored(reviewing.tap { |hash| hash["steps"]["plan"]["review_rounds"] = 2 })

        evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 35), stopped_at: Time.utc(2026, 11, 10, 11, 41))
        evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", stopped_at: Time.utc(2026, 11, 10, 11, 41))

        expect(tally.calls).to be_empty
        expect(progress.calls).to be_empty
        expect(store.runs["wr_1"]["steps"]["plan"]).to include("state" => "reviewing", "review_rounds" => 2)
        expect(store.runs["wr_1"]["reason"]).to be_nil
      end

      it "ignores a turn begun once the clear was under way while the line is still being typed, no clear confirmed" do
        stored(reviewing)

        evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 40, 5))

        expect(tally.calls).to be_empty
        expect(store.runs["wr_1"]["reason"]).to be_nil
      end

      it "decides the round on the reviewers' turn, begun once the clear was under way, once the line was delivered" do
        stored(reviewing.tap { |hash| hash["steps"]["plan"]["review"]["delivered_at"] = "2026-11-10T11:40:10.000Z" })

        evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 40, 5))

        expect(tally.calls.size).to eq(1)
      end

      describe "for a round whose line may have been typed, waiting on a prompt in the review pane" do
        let(:typed) { {"code" => "connection_failed", "message" => "daemon gone", "at" => "2026-11-10T11:41:30Z", "typed" => true} }

        it "counts the reviewers' Stop once the person answers, the clear confirmed though the delivery never was" do
          stored(reviewing.tap do |hash|
            hash["steps"]["plan"]["review"].merge!("delivery" => "failed", "failure" => typed, "kick_at" => "2026-11-10T11:41:10.000Z",
              "cleared_at" => "2026-11-10T11:41:00.000Z")
          end)

          evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 41, 20), stopped_at: Time.utc(2026, 11, 10, 11, 55))

          expect(tally.calls.size).to eq(1)
        end

        it "leaves such a Stop uncounted when neither the clear nor the delivery is known, for the sweep or the tick to judge" do
          stored(reviewing.tap do |hash|
            hash["steps"]["plan"]["review"].merge!("delivery" => "failed", "failure" => typed, "kick_at" => "2026-11-10T11:41:10.000Z")
          end)

          evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 41, 20), stopped_at: Time.utc(2026, 11, 10, 11, 55))

          expect(tally.calls).to be_empty
          expect(store.runs["wr_1"]["reason"]).to be_nil
        end
      end

      describe "once the daemon confirmed the clear and the delivery was recorded" do
        let(:round) { super().merge("cleared_at" => "2026-11-10T11:41:00.000Z", "delivered_at" => "2026-11-10T11:42:00.000Z") }

        it "ignores a person's turn begun before the confirmed clear, though after the clear began" do
          stored(reviewing)

          evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", turn_started: Time.utc(2026, 11, 10, 11, 40, 30))

          expect(tally.calls).to be_empty
        end

        it "counts a Stop with no known start (the daemon restarted during the round) that came after the delivery" do
          stored(reviewing)

          evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", stopped_at: Time.utc(2026, 11, 10, 11, 50))

          expect(tally.calls.size).to eq(1)
        end

        it "leaves uncounted such a Stop from before the delivery, and one with no time at all" do
          stored(reviewing)

          evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9", stopped_at: Time.utc(2026, 11, 10, 11, 41, 30))
          evaluation(review_tally: tally).turn_ended("wr_1", actor: "agent", pane: "%9")

          expect(tally.calls).to be_empty
        end
      end
    end

    it "takes a round as incomplete when no tally is set up" do
      stored(reviewing)

      evaluation.turn_ended("wr_1", actor: "agent", pane: "%9")

      expect(progress.calls.first[2]).to include(outcome: :incomplete, reviews: [])
    end

    it "follows up the next round a decision registers" do
      rounds = []
      stored(reviewing)
      decided = Class.new(RecordingProgress) do
        def decide_review(run, tally, ctx:)
          ctx.review({"round" => 2})
          super
        end
      end.new

      evaluation(progress: decided, review_tally: tally, review_round: ->(run_id, review) { rounds << [run_id, review] && nil }).turn_ended("wr_1", actor: "agent", pane: "%9")

      expect(rounds).to eq([["wr_1", {"round" => 2}]])
    end

    describe "with its revision computed again" do
      let(:round) { {"round" => 1, "delivery" => nil, "pane" => "%9", "started_at" => "2026-11-10T11:30:00.000Z", "pending" => ["skeptic"], "redeliveries" => 0, "revision" => "rev1"} }
      let(:progress) { Workspace::WorkflowProgress.new(change: change, store: store, dispatch: RecordingDispatch.new, attempt_record: RecordingAttemptRecord.new, panes: panes, log_tail: RecordingLogTail.new, failure_signature: Workspace::WorkflowFailureSignature.new, clock: -> { now }) }

      def ended(revision, **overrides)
        evaluation(review_tally: tally, review_revision: revision, **overrides).turn_ended("wr_1", actor: "agent", pane: "%9")
      end

      it "computes it with the lock given up, and tallies an unchanged round" do
        stored(reviewing)
        revision = RecordingReviewRevision.new({revision: "rev1", problem: nil})

        run = ended(revision)

        expect(change.review_ends).to eq([{"step" => "plan", "attempt" => 1, "round" => 1, "try" => 1}])
        expect(revision.calls).to eq([[:call, "wr_1", "plan"]])
        expect(revision.stop_answers).to eq([false])
        expect(tally.calls.size).to eq(1)
        expect(run.current).to eq("plan")
        expect(run.step("plan").state).to eq("passed")
        expect(run.step("plan").to_h).not_to have_key("review")
      end

      it "stops a changed round as review_stale in the run's reasons, with no loop, no tally and no round spent" do
        stored(reviewing.tap { |hash| hash["steps"]["plan"]["review_rounds"] = 1 })

        run = ended(RecordingReviewRevision.new({revision: "rev2", problem: nil}))

        expect(tally.calls).to be_empty
        expect(run.state).to eq("waiting")
        expect(run.reason).to include("code" => "review_stale")
        expect(run.reason["details"]).to include("step" => "plan", "attempt" => 1, "round" => 1, "revision" => "rev1", "revision_now" => "rev2")
        plan = run.step("plan")
        expect(plan.state).to eq("reviewing")
        expect(plan.review_rounds).to eq(1)
        expect(plan.review).to include("recorded" => true).and(satisfy { |each| !each.key?("recompute") })
        expect(plan.last_attempt.to_h["rounds"].map { |each| each["ended"] }).to eq(["stale"])
        expect(change.reviews).to be_empty
        expect(change.events.map { |each| each[1] }).to include("review_ended")
      end

      it "stops review_incomplete with the problem when the revision can't be computed" do
        stored(reviewing)

        run = ended(RecordingReviewRevision.new({revision: nil, problem: "the review revision command exited 1"}))

        expect(tally.calls).to be_empty
        expect(run.reason["code"]).to eq("review_incomplete")
        expect(run.reason["details"]["problem"]).to eq("the round's revision could not be computed again: the review revision command exited 1")
      end

      it "drops a result for a round that moved on while it was computed (wanted_round?)" do
        stored(reviewing)
        stale_result = Class.new(RecordingReviewRevision) do
          attr_accessor :runs

          def call(run:, step:, stop_when: nil)
            runs["wr_1"]["steps"]["plan"]["review"]["round"] = 2
            super
          end
        end.new({revision: "rev2", problem: nil})
        stale_result.runs = store.runs

        run = ended(stale_result)

        expect(stale_result.stop_answers).to eq([true])
        expect(run.reason).to be_nil
        expect(tally.calls).to be_empty
        expect(store.runs["wr_1"]["steps"]["plan"]["review"]).to include("round" => 2, "recompute" => include("try" => 1))
      end

      it "drops a result whose try a later recompute replaced" do
        stored(reviewing)
        replaced = Class.new(RecordingReviewRevision) do
          attr_accessor :runs

          def call(run:, step:, stop_when: nil)
            runs["wr_1"]["steps"]["plan"]["review"]["recompute"]["try"] = 2
            super
          end
        end.new({revision: "rev1", problem: nil})
        replaced.runs = store.runs

        ended(replaced)

        expect(tally.calls).to be_empty
      end

      it "ignores the review pane's turn ending again while the recompute runs" do
        stored(reviewing.tap { |hash| hash["steps"]["plan"]["review"]["recompute"] = {"started_at" => "2026-11-10T11:59:00Z", "try" => 1} })
        revision = RecordingReviewRevision.new

        ended(revision)

        expect(revision.calls).to be_empty
        expect(change.review_ends).to be_empty
      end

      it "tries a lost recompute once more, then stops review_incomplete" do
        stored(reviewing.tap { |hash| hash["steps"]["plan"]["review"]["recompute"] = {"started_at" => "2026-11-10T11:00:00Z", "try" => 1} })
        work = evaluation(review_revision: RecordingReviewRevision.new)
        again = work.review_ended(store.runs["wr_1"], ctx: ctx)
        expect(again.step("plan").review["recompute"]).to eq("started_at" => "2026-11-10T12:00:00Z", "try" => 2)

        stopped = work.review_ended(again, ctx: ctx)

        expect(stopped.reason["code"]).to eq("review_incomplete")
        expect(stopped.reason["details"]["problem"]).to eq("the round's revision was computed again 2 times and none reported back")
        expect(stopped.step("plan").review).not_to have_key("recompute")
      end

      it "answers the run as stored when it was cancelled while the revision was computed" do
        stored(reviewing)
        ended_ids = []
        finished = RecordingRunChange.new(store.runs, finished: ended_ids)
        cancelling = Class.new(RecordingReviewRevision) do
          attr_accessor :ids

          def call(run:, step:, stop_when: nil)
            ids << "wr_1"
            super
          end
        end.new
        cancelling.ids = ended_ids

        run = evaluation(change: finished, review_tally: tally, review_revision: cancelling).turn_ended("wr_1", actor: "agent", pane: "%9")

        expect(run.step("plan").review["recompute"]).to include("try" => 1)
        expect(tally.calls).to be_empty
      end
    end
  end

  describe "#evaluate" do
    it "answers a new run and leaves the run given alone" do
      given = run_hash
      before = deep_copy(given)

      run = evaluation.evaluate(given, ctx: ctx)

      expect(run).to be_a(Workspace::WorkflowRun)
      expect(given).to eq(before)
      expect(run.reason["code"]).to eq("turn_ended_incomplete")
    end

    it "drops the attempt's delivery mark and old proofs" do
      given = run_hash.tap { |run| run["steps"]["plan"]["attempts"].last.merge!("delivery" => "delivering", "proofs" => [{"index" => 0}]) }

      attempt = evaluation.evaluate(given, ctx: ctx).step("plan").last_attempt

      expect(attempt.delivery).to be_nil
      expect(attempt.proofs).to be_nil
    end

    it "fails a guarded step the guard finds changed" do
      guard = RecordingGuard.new(found: {"code" => "head_moved", "base_sha" => "a" * 40, "head" => "b" * 40})

      evaluation(guard: guard).evaluate(run_hash(definition_step: step("guard" => "unchanged")), ctx: ctx)

      expect(guard.calls.map(&:first)).to eq(%i[check config_change])
      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "guard", "guard" => "head_moved", "base_sha" => "a" * 40, "head" => "b" * 40,
                                                          "code" => "head_moved", "code_source" => "engine"}]])
    end

    it "fails as a check error when the guard can't run" do
      guard = RecordingGuard.new
      allow(guard).to receive(:check).and_raise(IOError)

      evaluation(guard: guard).evaluate(run_hash(definition_step: step("guard" => "unchanged")), ctx: ctx)

      expect(progress.calls.last[2]).to eq("cause" => "check", "error" => "the guard could not run (IOError)", "code" => "check_error", "code_source" => "engine")
    end

    it "warns of a changed config once on the attempt, in its history and the inbox, and goes on" do
      guard = RecordingGuard.new(config: {"code" => "config_changed", "reading" => "r2"})
      produce

      run = evaluation(guard: guard).evaluate(run_hash(definition_step: step("guard" => "config")).merge("guard_config_seen" => "r1"), ctx: ctx)

      expect(guard.calls.last).to eq([:config_change, dir, {seen: "r1"}])
      expect(run.guard_config_seen).to eq("r2")
      expect(run.step("plan").last_attempt.warnings).to eq([{"code" => "config_changed", "at" => "2026-11-10T12:00:00Z",
                                                             "message" => "the repository's config, attributes or replace refs changed; the run went on"}])
      expect(change.events).to eq([["wr_1", "guard_warning", {"step" => "plan", "attempt" => 1, "code" => "config_changed", "inbox" => true}]])
      record, options = inbox.calls.last[1..]
      expect(record).to include("dedupe_key" => "workflow-guard:wr_1:config_changed", "links" => {"run_id" => "wr_1", "step" => "plan", "attempt" => 1})
      expect(options).to eq(reopen: true)
      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "clears the reading warned of once the config is back at the base" do
      guard = RecordingGuard.new(config: {"code" => nil})

      run = evaluation(guard: guard).evaluate(run_hash(definition_step: step("guard" => "config")).merge("guard_config_seen" => "r1"), ctx: ctx)

      expect(run.to_h).not_to have_key("guard_config_seen")
      expect(inbox.calls).to be_empty
    end

    it "fails the step on an unmet require proof" do
      produce
      require_check = RecordingRequire.new(checks: [{"proof" => "commits", "code" => "require_commits", "detail" => "no commit", "required" => 1, "found" => 0}])

      evaluation(require_check: require_check).evaluate(run_hash(definition_step: step("require" => [{"commits" => 1}])), ctx: ctx)

      expect(require_check.calls).to eq([[:check, "plan", 1, {from: 0}]])
      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "require", "require" => "commits", "detail" => "no commit", "required" => 1, "found" => 0,
                                                          "code" => "require_commits", "code_source" => "engine"}]])
    end

    it "records a skipped proof as ended and checks on from the next entry" do
      produce
      require_check = RecordingRequire.new(checks: [{"skipped" => {"index" => 0, "proof" => "command", "skipped" => true}}, nil])

      run = evaluation(require_check: require_check).evaluate(run_hash(definition_step: step("require" => [{"command" => "lint"}, {"commits" => 1}])), ctx: ctx)

      expect(require_check.calls.map(&:last)).to eq([{from: 0}, {from: 1}])
      expect(run.step("plan").last_attempt.proofs).to eq([{"index" => 0, "proof" => "command", "skipped" => true,
                                                           "started_at" => "2026-11-10T12:00:00Z", "ended_at" => "2026-11-10T12:00:00Z"}])
      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "takes the step to checking for a proof that runs outside the lock, and registers it on the context" do
      produce
      pending = {"index" => 0, "proof" => "command", "token" => "t1", Workspace::WorkflowRequire::FACTS_KEY => {"head" => "abc"}}
      context = ctx

      run = evaluation(require_check: RecordingRequire.new(checks: [{"outside" => pending}])).evaluate(run_hash(definition_step: step("require" => [{"command" => "lint"}])), ctx: context)

      expect(run.step("plan").state).to eq("checking")
      expect(run.state).to eq("running")
      expect(run.step("plan").last_attempt.proofs).to eq([{"index" => 0, "proof" => "command", "token" => "t1", "started_at" => "2026-11-10T12:00:00Z"}])
      expect(context.check).to eq("step" => "plan", "attempt" => 1, "cwd" => dir, "proof" => pending)
      expect(progress.calls).to be_empty
    end
  end

  describe "#evaluate with files other steps protect" do
    let(:protected) { Workspace::WorkflowProtected.new(guard: guard, commands_config: commands) }

    def write(root, name, content)
      path = File.join(root, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, content)
    end

    def sha(content) = Digest::SHA256.hexdigest(content)

    def protected_run(entries, overrides = {})
      run_hash(**overrides).merge("protected" => entries)
    end

    it "fails a later step that edited a protected artifact with protected_changed, naming the file and its owner" do
      produce
      write(artifacts, "acceptance.md", "edited\n")

      evaluation(protected: protected).evaluate(protected_run("goals" => {"files" => {"acceptance.md" => sha("approved\n")}, "committed" => {}}), ctx: ctx)

      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "guard", "guard" => "protected_changed", "paths" => ["acceptance.md"],
                                                          "protected" => [{"path" => "acceptance.md", "step" => "goals", "kind" => "artifact"}],
                                                          "code" => "protected_changed", "code_source" => "engine"}]])
    end

    it "fails a later step that edited a committed test another step protects, before its proofs and check run" do
      produce
      write(dir, "spec/a_spec.rb", "weakened\n")
      require_check = RecordingRequire.new(checks: [nil])

      evaluation(protected: protected, require_check: require_check)
        .evaluate(protected_run({"tests_first" => {"files" => {}, "committed" => {"spec/a_spec.rb" => sha("strict\n")}}},
          definition_step: step("require" => [{"commits" => 1}], "status" => {"command" => "test", "timeout" => 60})), ctx: ctx)

      expect(require_check.calls).to be_empty
      expect(progress.calls.last[2]).to include("guard" => "protected_changed", "paths" => ["spec/a_spec.rb"],
        "protected" => [{"path" => "spec/a_spec.rb", "step" => "tests_first", "kind" => "committed"}])
    end

    it "fails a step that edited a protected file and reported fail with protected_changed, keeping its own word under replaced" do
      write(artifacts, "acceptance.md", "edited\n")
      run = protected_run("goals" => {"files" => {"acceptance.md" => sha("approved\n")}, "committed" => {}})
      run["steps"]["plan"]["attempts"].last["reported"] = {"status" => "fail", "summary" => "no", "code" => "flaky"}

      evaluation(protected: protected).evaluate(run, ctx: ctx)

      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "guard", "guard" => "protected_changed", "paths" => ["acceptance.md"],
                                                          "protected" => [{"path" => "acceptance.md", "step" => "goals", "kind" => "artifact"}],
                                                          "code" => "protected_changed", "code_source" => "engine",
                                                          "replaced" => {"cause" => "reported", "summary" => "no", "code" => "flaky", "code_source" => "agent"}}]])
    end

    it "checks the protected files when a person accepted a different guard stop, so the step itself is stopped" do
      produce
      write(artifacts, "acceptance.md", "edited\n")
      accepted = protected_run({"goals" => {"files" => {"acceptance.md" => sha("approved\n")}, "committed" => {}}}, definition_step: step("guard" => "unchanged"), state: "failed")
      accepted["steps"]["plan"]["reason"] = {"code" => "failed_check", "since" => "2026-11-10T11:55:00Z", "details" => {"cause" => "guard", "guard" => "head_moved"}}
      accepted["steps"]["plan"]["attempts"][0].merge!("ended_at" => "2026-11-10T11:55:00Z", "outcome" => "failed", "code" => "head_moved")

      evaluation(protected: protected).evaluate_accepted(accepted, ctx: ctx)

      expect(guard.calls).to be_empty
      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "guard", "guard" => "protected_changed", "paths" => ["acceptance.md"],
                                                          "protected" => [{"path" => "acceptance.md", "step" => "goals", "kind" => "artifact"}],
                                                          "code" => "protected_changed", "code_source" => "engine"}]])
    end

    it "fails a step whose status check failed with protected_changed when a protected file changed since its turn was judged" do
      produce
      write(artifacts, "acceptance.md", "approved\n")
      context = ctx
      run = evaluation(protected: protected).evaluate(protected_run({"goals" => {"files" => {"acceptance.md" => sha("approved\n")}, "committed" => {}}},
        definition_step: step("status" => {"command" => "test", "timeout" => 60})), ctx: context)
      store.runs["wr_1"] = run.thawed
      write(artifacts, "acceptance.md", "edited\n")

      evaluation(protected: protected, checker: RecordingChecker.new(result: {exit_code: 1, timed_out: false, error: nil}))
        .finish_check("wr_1", context.check, "daemon", "turn_ended")

      expect(progress.calls.map(&:first)).to eq([:fail_step])
      expect(progress.calls.first[2]).to include("code" => "protected_changed", "paths" => ["acceptance.md"])
      expect(progress.calls.first[2]["replaced"]).to include("cause" => "check", "code" => "check_failed")
    end

    it "fails a step that reported fail with its own word when the protected files are as they were" do
      write(artifacts, "acceptance.md", "approved\n")
      run = protected_run("goals" => {"files" => {"acceptance.md" => sha("approved\n")}, "committed" => {}})
      run["steps"]["plan"]["attempts"].last["reported"] = {"status" => "fail", "summary" => "no", "code" => "flaky"}

      evaluation(protected: protected).evaluate(run, ctx: ctx)

      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "reported", "summary" => "no", "code" => "flaky", "code_source" => "agent"}]])
    end

    it "counts a deleted protected file as changed" do
      produce

      evaluation(protected: protected).evaluate(protected_run("goals" => {"files" => {"acceptance.md" => sha("approved\n")}, "committed" => {}}), ctx: ctx)

      expect(progress.calls.last[2]).to include("code" => "protected_changed", "paths" => ["acceptance.md"])
    end

    it "passes a step that left the protected files as they were" do
      produce
      write(artifacts, "acceptance.md", "approved\n")

      evaluation(protected: protected).evaluate(protected_run("goals" => {"files" => {"acceptance.md" => sha("approved\n")}, "committed" => {}}), ctx: ctx)

      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "does not check the step's own protected files" do
      produce

      evaluation(protected: protected).evaluate(protected_run("plan" => {"files" => {"plan.md" => sha("approved\n")}, "committed" => {}}), ctx: ctx)

      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "reports the step's own missing produces file first, as turn_ended_incomplete" do
      write(artifacts, "acceptance.md", "edited\n")

      run = evaluation(protected: protected).evaluate(protected_run("goals" => {"files" => {"acceptance.md" => sha("approved\n")}, "committed" => {}}), ctx: ctx)

      expect(run.reason["code"]).to eq("turn_ended_incomplete")
      expect(progress.calls).to be_empty
    end

    it "leaves the check out when a person accepted a guard stop" do
      produce
      accepted = protected_run({"goals" => {"files" => {"acceptance.md" => sha("approved\n")}, "committed" => {}}}, state: "failed").merge(
        "state" => "waiting", "reason" => {"code" => "failed_check", "since" => "2026-11-10T11:55:00Z", "details" => {"cause" => "guard", "guard" => "protected_changed"}}
      )
      accepted["steps"]["plan"]["attempts"][0].merge!("ended_at" => "2026-11-10T11:55:00Z", "outcome" => "failed", "code" => "protected_changed")

      evaluation(protected: protected).evaluate_accepted(accepted, ctx: ctx)

      expect(progress.calls).to eq([[:pass_overridden, "plan"]])
    end
  end

  describe "#protected_failure" do
    let(:protected) { Workspace::WorkflowProtected.new(guard: guard, commands_config: commands) }
    let(:timed_out) { {"cause" => "timeout", "timeout" => 60, "elapsed" => 90, "code" => "step_timed_out", "code_source" => "engine"} }

    def changed_run
      FileUtils.mkdir_p(artifacts)
      File.write(File.join(artifacts, "acceptance.md"), "edited\n")
      run_hash.merge("protected" => {"goals" => {"files" => {"acceptance.md" => Digest::SHA256.hexdigest("approved\n")}, "committed" => {}}})
    end

    it "puts protected_changed in place of a timed-out step's failure, keeping that failure under replaced" do
      failure = evaluation(protected: protected).protected_failure(changed_run, timed_out)

      expect(failure).to include("guard" => "protected_changed", "code" => "protected_changed", "paths" => ["acceptance.md"], "replaced" => timed_out)
    end

    it "leaves a guard failure as it is" do
      guarded = {"cause" => "guard", "guard" => "head_moved", "code" => "head_moved", "code_source" => "engine"}

      expect(evaluation(protected: protected).protected_failure(changed_run, guarded)).to eq(guarded)
    end

    it "leaves a failure whose code always stops the run as it is, so it can't become an acceptable guard stop" do
      waited = {"cause" => "permission_wait", "pane" => "%3", "code" => "permission_wait_timeout", "code_source" => "engine"}

      expect(evaluation(protected: protected).protected_failure(changed_run, waited)).to eq(waited)
    end

    it "leaves the failure of an attempt whose protected_changed stop a person accepted as it is" do
      run = changed_run
      run["steps"]["plan"]["attempts"].last["guard_accepted"] = "protected_changed"

      expect(evaluation(protected: protected).protected_failure(run, timed_out)).to eq(timed_out)
    end

    it "leaves the failure as it is when the protected files are as they were" do
      run = changed_run
      File.write(File.join(artifacts, "acceptance.md"), "approved\n")

      expect(evaluation(protected: protected).protected_failure(run, timed_out)).to eq(timed_out)
    end
  end

  describe "#evaluate_accepted" do
    def accepted_run(definition_step: step("guard" => "unchanged"))
      run_hash(definition_step: definition_step, state: "failed").merge(
        "state" => "waiting", "reason" => {"code" => "failed_check", "since" => "2026-11-10T11:55:00Z", "details" => {"cause" => "guard", "guard" => "head_moved"}}
      ).tap do |run|
        run["steps"]["plan"]["attempts"][0].merge!("started_at" => "2026-11-10T11:00:00Z", "ended_at" => "2026-11-10T11:55:00Z", "outcome" => "failed", "code" => "head_moved")
      end
    end

    it "skips the guard and passes the step overridden once its files are there" do
      produce
      given = accepted_run
      before = deep_copy(given)

      run = evaluation.evaluate_accepted(given, ctx: ctx)

      expect(given).to eq(before)
      expect(guard.calls).to be_empty
      expect(progress.calls).to eq([[:pass_overridden, "plan"]])
      expect(run.step("plan").last_attempt.to_h).to include("guard_accepted" => "head_moved", "outcome" => "overridden")
    end

    it "stops on turn_ended_incomplete when a produces file is missing, and does not pass" do
      run = evaluation.evaluate_accepted(accepted_run, ctx: ctx)

      expect(run.reason).to include("code" => "turn_ended_incomplete")
      expect(run.state).to eq("waiting")
      expect(progress.calls).to be_empty
      expect(run.step("plan").last_attempt.to_h).to include("guard_accepted" => "head_moved", "outcome" => "failed")
    end

    it "fails the step on an unmet require: proof with the proof's code" do
      produce
      require_check = RecordingRequire.new(checks: [{"name" => "commits", "code" => "require_commits", "detail" => "no commits"}])

      evaluation(require_check: require_check).evaluate_accepted(accepted_run(definition_step: step("guard" => "unchanged", "require" => [{"commits" => 1}])), ctx: ctx)

      expect(progress.calls.map(&:first)).to eq([:fail_step])
      expect(progress.calls.first[2]).to include("code" => "require_commits")
    end

    it "registers the status check, and passes overridden only once finish_check sees it pass" do
      produce
      context = ctx
      definition_step = step("guard" => "unchanged", "status" => {"command" => "test", "timeout" => 60})

      run = evaluation.evaluate_accepted(accepted_run(definition_step: definition_step), ctx: context)

      expect(run.step("plan").state).to eq("checking")
      expect(context.check).to include("step" => "plan", "attempt" => 1, "command" => "rake test")
      expect(progress.calls).to be_empty

      store.runs["wr_1"] = run.thawed
      evaluation(progress: progress).finish_check("wr_1", context.check, "daemon", "turn_ended")
      expect(progress.calls).to eq([[:pass_overridden, "plan"]])
    end

    it "fails the step with the check's code when finish_check sees the status check fail" do
      produce
      context = ctx
      run = evaluation.evaluate_accepted(accepted_run(definition_step: step("guard" => "unchanged", "status" => {"command" => "test", "timeout" => 60})), ctx: context)
      store.runs["wr_1"] = run.thawed

      evaluation(checker: RecordingChecker.new(result: {exit_code: 1, timed_out: false, error: nil})).finish_check("wr_1", context.check, "daemon", "turn_ended")

      expect(progress.calls.map(&:first)).to eq([:fail_step])
      expect(progress.calls.first[2]).to include("cause" => "check", "code" => "check_failed")
    end
  end

  describe "a review round registered with a round rerun collaborator" do
    let(:review) { {"step" => "plan", "attempt" => 2, "round" => 2} }
    let(:rounds) { [] }
    let(:runner) { ->(run_id, pending) { rounds << [run_id, pending] && nil } }

    def follow(rerun)
      stored(run_hash(state: "reviewing"))
      context = ctx
      context.review(review)
      evaluation(review_round: runner, round_rerun: rerun).finish_follow_ups("wr_1", context, Workspace::WorkflowRun.from_h(store.runs["wr_1"]))
    end

    it "asks it about the round before the delivery, and delivers the round as registered when it answers nothing" do
      rerun = RecordingRoundRerun.new

      follow(rerun)

      expect(rerun.calls).to eq([[:check_revision, "wr_1", review]])
      expect(rounds).to eq([["wr_1", review]])
    end

    it "hands the delivery the revision it computed" do
      follow(RecordingRoundRerun.new({revision: "rev2"}))

      expect(rounds).to eq([["wr_1", review.merge("revision" => "rev2")]])
    end

    it "delivers nothing and answers the run it stopped" do
      stopped = Workspace::WorkflowRun.from_h(run_hash(:state => "reviewing", "reason" => {"code" => "review_no_change"}))

      result = follow(RecordingRoundRerun.new({run: stopped}))

      expect(rounds).to be_empty
      expect(result).to equal(stopped)
    end
  end

  describe "#finish_follow_ups" do
    let(:check) { {"step" => "plan", "attempt" => 1, "command" => "rake test", "timeout" => 60, "log" => File.join(artifacts, "c.log")} }

    it "answers the run as given when the change registered nothing, or did not run" do
      stored
      given = Workspace::WorkflowRun.from_h(run_hash)

      expect(evaluation.finish_follow_ups("wr_1", ctx, given)).to equal(given)
      expect(evaluation.finish_follow_ups("wr_1", nil, given)).to equal(given)
    end

    it "hands a registered review round to the round runner and answers the run it returns" do
      stored
      after = Workspace::WorkflowRun.from_h(run_hash.merge("note" => "after"))
      rounds = []
      runner = ->(run_id, review) { rounds << [run_id, review] && after }
      context = ctx
      context.review({"round" => 1})

      result = evaluation(review_round: runner).finish_follow_ups("wr_1", context, Workspace::WorkflowRun.from_h(run_hash))

      expect(rounds).to eq([["wr_1", {"round" => 1}]])
      expect(result).to equal(after)
    end

    it "keeps the run as given when the round runner answers nil, or when there is no runner" do
      stored
      given = Workspace::WorkflowRun.from_h(run_hash)
      context = ctx
      context.review({"round" => 1})

      expect(evaluation(review_round: ->(_id, _review) {}).finish_follow_ups("wr_1", context, given)).to equal(given)
      expect(evaluation.finish_follow_ups("wr_1", context, given)).to equal(given)
    end

    it "runs a registered check before a registered review round" do
      stored
      order = []
      context = ctx
      context.check(check)
      context.review({"round" => 1})
      subject = evaluation(review_round: ->(*) { order << :review && nil })
      allow(subject).to receive(:finish_check) { order << :check && Workspace::WorkflowRun.from_h(run_hash) }

      subject.finish_follow_ups("wr_1", context, Workspace::WorkflowRun.from_h(run_hash))

      expect(order).to eq(%i[check review])
    end

    it "closes a registered review window first, keeping the run, and closes nothing without a closer" do
      stored
      order = []
      context = ctx
      context.close_review({"step" => "plan", "round" => 1, "pane" => "%9"})
      context.review({"round" => 2})
      closer = ->(run_id, found) { order << [:close, run_id, found] && :ignored }
      given = Workspace::WorkflowRun.from_h(run_hash)

      result = evaluation(review_closer: closer, review_round: ->(*) { order << :review && nil }).finish_follow_ups("wr_1", context, given)

      expect(order).to eq([[:close, "wr_1", {"step" => "plan", "round" => 1, "pane" => "%9"}], :review])
      expect(result).to equal(given)
      expect(evaluation.finish_follow_ups("wr_1", context, given)).to equal(given)
    end
  end

  describe "#finish_check" do
    let(:pending) { {"index" => 0, "proof" => "command", "token" => "t1"} }
    let(:check) { {"step" => "plan", "attempt" => 1, "cwd" => dir, "proof" => pending} }

    def checking_run
      run_hash(definition_step: step("require" => [{"command" => "lint"}]), state: "checking").tap do |run|
        run["steps"]["plan"]["attempts"].last["proofs"] = [pending.merge("started_at" => "2026-11-10T11:30:00Z")]
      end
    end

    it "runs a proof, records its result, and goes on to the status check or the pass" do
      stored(checking_run)
      require_check = RecordingRequire.new(outside: {"record" => {"exit_code" => 0}, "unmet" => nil})

      run = evaluation(require_check: require_check).finish_check("wr_1", check, "daemon", "turn_ended")

      expect(require_check.calls).to eq([[:run_outside, pending, {cwd: dir}], [:check, "plan", 1, {from: 1}]])
      expect(run.step("plan").last_attempt.proofs.last).to include("token" => "t1", "exit_code" => 0, "ended_at" => "2026-11-10T12:00:00Z")
      expect(change.events).to eq([["wr_1", "proof_finished", {"step" => "plan", "attempt" => 1, "proof" => "command", "passed" => true}]])
      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "runs the review round a step registered when a proof chain ends in its pass" do
      rounds = []
      stored(checking_run)
      progress = RecordingProgress.new(review: {"round" => 1})
      require_check = RecordingRequire.new(outside: {"record" => {"exit_code" => 0}, "unmet" => nil})

      evaluation(progress: progress, require_check: require_check, review_round: ->(run_id, review) { rounds << [run_id, review] && nil }).finish_check("wr_1", check, "daemon", "turn_ended")

      expect(rounds).to eq([["wr_1", {"round" => 1}]])
    end

    it "runs the review round a step registered when its status check passes" do
      rounds = []
      stored(checking_run.tap { |run| run["steps"]["plan"]["attempts"].last["check"] = {"started_at" => "2026-11-10T11:30:00Z", "log" => "/tmp/x.log"} })
      progress = RecordingProgress.new(review: {"round" => 1})
      status_check = {"step" => "plan", "attempt" => 1, "command" => "rake", "timeout" => 5, "log" => "/tmp/x.log", "cwd" => dir, "role" => "test"}

      evaluation(progress: progress, review_round: ->(run_id, review) { rounds << [run_id, review] && nil }).finish_check("wr_1", status_check, "daemon", "turn_ended")

      expect(progress.calls).to eq([[:pass_step, "plan"]])
      expect(rounds).to eq([["wr_1", {"round" => 1}]])
    end

    it "fails the step on a proof found unmet outside the lock" do
      stored(checking_run)
      unmet = {"proof" => "command", "code" => "require_command", "detail" => "lint failed", "exit_code" => 1}

      evaluation(require_check: RecordingRequire.new(outside: {"record" => {"exit_code" => 1}, "unmet" => unmet})).finish_check("wr_1", check, "daemon", "turn_ended")

      expect(progress.calls).to eq([[:fail_step, "plan", {"cause" => "require", "require" => "command", "detail" => "lint failed", "exit_code" => 1,
                                                          "code" => "require_command", "code_source" => "engine"}]])
    end

    it "judges the rest of a group turn when a sibling's proof chain finishes its judging" do
      produce("lint.md")
      produce("test.md")
      hash = run_hash(definition_step: step("id" => "lint", "group" => "checks", "execution_mode" => "subagents",
        "require" => [{"command" => "lint"}]), state: "checking")
      hash["definition"]["steps"] << step("id" => "test", "group" => "checks", "execution_mode" => "subagents", "produces" => ["test.md"])
      hash["current"] = "lint"
      attempt = {"n" => 1, "started_at" => "2026-11-10T11:00:00.000Z"}
      hash["steps"] = {
        "lint" => {"state" => "checking", "attempts" => [attempt.merge("proofs" => [pending.merge("started_at" => "2026-11-10T11:30:00Z")])]},
        "test" => {"state" => "running", "attempts" => [deep_copy(attempt)]}
      }
      hash["group_turn"] = {"group" => "checks", "siblings" => ["test"], "turn_started" => nil, "stopped_at" => nil, "background" => nil}
      stored(hash)
      check = {"step" => "lint", "attempt" => 1, "cwd" => dir, "proof" => pending}
      require_check = RecordingRequire.new(outside: {"record" => {"exit_code" => 0}, "unmet" => nil})

      evaluation(require_check: require_check).finish_check("wr_1", check, "daemon", "turn_ended")

      # lint's proof passed it and its judging finished; the chain then judged test, and the mark is spent.
      expect(progress.calls).to eq([[:pass_step, "lint"], [:pass_step, "test"]])
      expect(store.runs["wr_1"]["group_turn"]).to be_nil
    end

    it "goes on through the next proof the chain queues after one passes" do
      second = {"index" => 1, "proof" => "command", "token" => "t2", Workspace::WorkflowRequire::FACTS_KEY => {"head" => "abc"}}
      stored(checking_run.tap { |run| run["definition"]["steps"][0]["require"] = [{"command" => "lint"}, {"command" => "audit"}] })
      require_check = RecordingRequire.new(checks: [{"outside" => second}], outside: {"record" => {"exit_code" => 0}, "unmet" => nil})

      run = evaluation(require_check: require_check).finish_check("wr_1", check, "daemon", "turn_ended")

      # The first proof's apply queued the second outside the lock, and the chain ran it to the pass.
      expect(require_check.calls).to eq([
        [:run_outside, {"index" => 0, "proof" => "command", "token" => "t1"}, {cwd: dir}],
        [:check, "plan", 1, {from: 1}],
        [:run_outside, second, {cwd: dir}],
        [:check, "plan", 1, {from: 2}]
      ])
      expect(run.step("plan").last_attempt.proofs.map { |each| each["token"] }).to eq(%w[t1 t2])
      expect(progress.calls).to eq([[:pass_step, "plan"]])
    end

    it "drops a result the run moved on from" do
      stored(checking_run.merge("current" => "plan").tap { |run| run["steps"]["plan"]["state"] = "failed" })

      run = evaluation.finish_check("wr_1", check, "daemon", "turn_ended")

      expect(run.step("plan").state).to eq("failed")
      expect(change.events).to be_empty
      expect(progress.calls).to be_empty
    end

    it "answers the stored run when it was cancelled while the check ran" do
      stored(checking_run)
      change = RecordingRunChange.new(store.runs, finished: ["wr_1"])

      run = evaluation(change: change).finish_check("wr_1", check, "daemon", "turn_ended")

      expect(run).to eq(Workspace::WorkflowRun.from_h(checking_run))
      expect(store.calls.last).to eq([:run, "wr_1"])
    end

    it "tells the check to stop once the run no longer waits for it" do
      stored(checking_run.merge("state" => "cancelled").tap { |run| run["steps"]["plan"]["attempts"].last["check"] = {"started_at" => "2026-11-10T11:30:00Z", "log" => "/tmp/x.log"} })
      checker = RecordingChecker.new
      status_check = {"step" => "plan", "attempt" => 1, "command" => "rake", "timeout" => 5, "log" => "/tmp/x.log", "cwd" => dir, "role" => "test"}

      evaluation(checker: checker).finish_check("wr_1", status_check, "daemon", "turn_ended")

      expect(checker.stop_answers).to eq([true])
    end
  end
end
