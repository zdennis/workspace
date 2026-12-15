require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkflowDispatch do
  around do |example|
    Dir.mktmpdir("wf-dispatch") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:store) { RecordingRunStore.new(going: going, parked_on: parked_on, backoff_on: backoff_on) }
  let(:going) { [] }
  let(:parked_on) { {} }
  let(:backoff_on) { {} }
  let(:finished) { [] }
  let(:change) { RecordingRunChange.new(store.runs, finished: finished) }
  let(:resources) { RecordingRunResources.new }
  let(:panes) { RecordingWorkflowPanes.new }
  let(:prompt) { RecordingWorkflowPrompt.new(text: "the instructions") }
  let(:attempt_record) { RecordingAttemptRecord.new }
  let(:guard) { instance_double(Workspace::WorkflowGuard, remote_head: {"sha" => "abc"}) }
  let(:event_log) { CLITestHelpers::FakeEventLog.new }

  subject(:dispatch) do
    described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
      guard: guard, event_log: event_log, clock: -> { now })
  end

  def run_hash(**overrides)
    {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "project" => "app", "worktree" => @dir, "state" => "waiting",
     "current" => "plan", "pane" => "%3", "loops" => {}, "pending_context" => ["from before"], "reason" => nil,
     "definition" => {"id" => "flow", "steps" => [{"id" => "plan", "prompt" => "Plan.", "produces" => ["plan.md"], "uses" => ["devenv"]}]},
     "steps" => {"plan" => {"state" => "pending", "attempts" => []}}}.merge(overrides)
  end

  def deep_copy(value) = Marshal.load(Marshal.dump(value))

  def ctx = Workspace::WorkflowRunChange::Context.new("engine", "test")

  describe "#dispatch" do
    it "stores the attempt as delivering, binds the pane and registers the line, returning a new run and leaving the one given alone" do
      given = run_hash
      before = deep_copy(given)
      context = ctx

      run = dispatch.dispatch(given, ctx: context, cause: "first")

      expect(run).to be_a(Workspace::WorkflowRun)
      expect(given).to eq(before)
      path = File.join(@dir, ".workflow", "wr_1", "steps", "plan.1.prompt.md")
      expect(run.step("plan").attempts.map(&:to_h)).to eq([{"n" => 1, "started_at" => "2026-11-10T12:00:00.000Z", "context" => ["from before"],
                                                            "delivery" => "delivering", "prompt_file" => path, "prompt_sha256" => "sha256-of-the instructions"}])
      expect(run.to_h).to include("state" => "running", "pane" => "%3", "reason" => nil, "pending_context" => [], "artifacts_dir" => File.join(@dir, ".workflow", "wr_1"))
      expect(run.step("plan").state).to eq("running")
      expect(context.delivery).to eq("step" => "plan", "attempt" => 1, "workspace" => "app", "pane" => "%3", "text" => "Read #{path} and follow it.",
        "fresh" => false, "remote_baseline" => false, "worktree" => @dir, "cause" => "first")
      expect(panes.calls).to include([:bind, {workspace: "app", pane: "%3", run_id: "wr_1", step: "plan", attempt: 1, instructions: path, artifacts: File.join(@dir, ".workflow", "wr_1")}])
      expect(resources.calls.first).to eq([:acquire, {run_id: "wr_1", step: "plan", uses: ["devenv"], worktree: @dir, workflow: "flow", workspace: "app", pane: "%3"}])
      expect(attempt_record.calls).to eq([[:start, "wr_1", 1]])
      expect(change.events).to eq([["wr_1", "step_dispatching", {"step" => "plan", "attempt" => 1, "pane" => "%3", "cause" => "first", "retry_of" => nil}]])
    end

    it "records an ungrouped step's pane at the run's top level, not under the step" do
      bound = RecordingWorkflowPanes.new(bound: {"wr_1" => "%4"})
      serial = described_class.new(change: change, store: store, resources: resources, panes: bound, prompt: prompt, attempt_record: attempt_record, guard: guard, clock: -> { now })

      run = serial.dispatch(run_hash, ctx: ctx, cause: "first")

      expect(run.to_h).to include("pane" => "%4")
      expect(run.step("plan").to_h).not_to have_key("pane")
    end

    describe "a step in a fan_out group" do
      def grouped(**overrides)
        definition = {"id" => "flow", "steps" => [{"id" => "lint", "group" => "checks", "prompt" => "Lint.", "produces" => [], "uses" => ["devenv"]},
          {"id" => "test", "group" => "checks", "prompt" => "Test.", "produces" => [], "uses" => ["devenv"]}]}
        run_hash("current" => "test", "definition" => definition, "pending_context" => ["the run's"], "reason" => {"code" => "the run's"},
          "steps" => {"lint" => {"state" => "running", "attempts" => [], "reason" => {"code" => "waiting_you"}, "pending_context" => ["for lint"]},
                      "test" => {"state" => "pending", "attempts" => [], "pending_context" => ["for test"], "reason" => {"code" => "waiting_you"}}}, **overrides)
      end

      it "starts the attempt with the step's own pending context and clears only that step's slots" do
        run = dispatch.dispatch(grouped, ctx: ctx, cause: "first")

        expect(run.step("test").last_attempt.context).to eq(["for test"])
        expect(run.step("test").to_h).to include("pending_context" => [], "reason" => nil)
        expect(run.step("lint").to_h).to include("pending_context" => ["for lint"], "reason" => {"code" => "waiting_you"})
        expect(run.to_h).to include("pending_context" => ["the run's"], "reason" => {"code" => "the run's"})
      end

      it "records the step's pane under its own hash and leaves the run's pane alone" do
        bound = RecordingWorkflowPanes.new(bound: {"wr_1" => "%4"})
        scoped = described_class.new(change: change, store: store, resources: resources, panes: bound, prompt: prompt, attempt_record: attempt_record, guard: guard, clock: -> { now })

        run = scoped.dispatch(grouped, ctx: ctx, cause: "first")

        expect(run.step("test").to_h).to include("pane" => "%4")
        expect(run.step("lint").to_h).not_to have_key("pane")
        expect(run.to_h).to include("pane" => "%3")
        expect(run.pane_for("test")).to eq("%4")
      end

      it "keeps a lock wait's reason and cause under the step that waits" do
        resources = RecordingRunResources.new(acquired: {waiting: {name: "devenv", position: 1, total: 1, holder: {"run_id" => "wr_9", "kind" => "run"}}})
        blocked = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record, guard: guard, clock: -> { now })

        run = blocked.dispatch(grouped, ctx: ctx, cause: "next_step")

        expect(run.reason_for("test")).to include("code" => "waiting_lock", "details" => include("step" => "test"))
        expect(run.dispatch_cause_pending_for("test")).to eq("step" => "test", "cause" => "next_step")
        expect(run.to_h).not_to have_key("dispatch_cause_pending")
        expect(run.reason_for("lint")).to eq("code" => "waiting_you")
      end

      it "keeps a paused step's held dispatch under that step" do
        run = dispatch.dispatch(grouped("paused" => {"since" => "2026-11-10T11:55:00Z", "by" => "person"}), ctx: ctx, cause: "loop")

        expect(run.pause_hold_for("test")).to include("kind" => "attempt", "cause" => "loop")
        expect(run.to_h).not_to have_key("pause_hold")
        expect(run.pause_hold_for("lint")).to be_nil
      end

      def over(panes) = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record, guard: guard, clock: -> { now })

      it "stops only the sibling whose own binding is dead, leaving the run running while another sibling works" do
        dead = RecordingWorkflowPanes.new(bound: {"wr_1" => {"lint" => "%5", "test" => "%6"}}, dead: [%w[wr_1 test]])

        run = over(dead).dispatch(grouped("state" => "running"), ctx: ctx, cause: "loop")

        expect(run.reason_for("test")).to include("code" => "pane_gone", "details" => include("step" => "test"))
        expect(run.step("test").state).to eq("waiting")
        expect(run.step("lint").state).to eq("running")
        expect(run.reason_for("lint")).to eq("code" => "waiting_you")
        expect(run.state).to eq("running")
        expect(run.to_h["reason"]).to eq("code" => "the run's")
      end

      it "starts a sibling whose own binding is alive though another sibling's is dead" do
        dead = RecordingWorkflowPanes.new(bound: {"wr_1" => {"lint" => "%5", "test" => "%6"}}, dead: [%w[wr_1 lint]])
        context = ctx

        run = over(dead).dispatch(grouped, ctx: context, cause: "loop")

        expect(run.step("test").state).to eq("running")
        expect(context.delivery).to include("step" => "test", "pane" => "%6")
      end

      it "holds a sibling's attempt while another sibling of the group holds the shared budget, though the purse reads unspent" do
        held = grouped("definition" => grouped["definition"].merge("budget" => {"tokens" => 1000}))
        held["steps"]["lint"]["budget_hold"] = {"pane" => "%5"}

        run = dispatch.dispatch(held, ctx: ctx, cause: "loop")

        expect(run.budget_hold_for("test")).to include("pane" => "%3")
        expect(run.reason_for("test")).to include("code" => "budget_spent")
        expect(run.step("test").attempts).to be_empty
        expect(dispatch.dispatch(grouped("definition" => held["definition"]), ctx: ctx, cause: "loop").step("test").attempts.size).to eq(1)
      end

      it "holds a sibling's attempt while another sibling of the group holds the run's timeout" do
        held = grouped("definition" => grouped["definition"].merge("timeout" => 3600))
        held["steps"]["lint"]["timeout_hold"] = {"pane" => "%5"}

        run = dispatch.dispatch(held, ctx: ctx, cause: "loop")

        expect(run.timeout_hold_for("test")).to include("pane" => "%3")
        expect(run.step("test").attempts).to be_empty
      end

      describe "entering a group none of whose siblings has started" do
        def unstarted(**overrides)
          grouped("current" => "lint", "steps" => {"lint" => {"state" => "pending", "attempts" => []}, "test" => {"state" => "pending", "attempts" => []}}, **overrides)
        end

        it "starts every sibling: the first in the run's pane, each after it in a new pane, each bound for its step with a line of its own" do
          spawning = RecordingWorkflowPanes.new(bound: {"wr_1" => "%3"}, spawned: [{pane: "%9"}])
          context = ctx

          run = over(spawning).dispatch(unstarted, ctx: context, cause: "next_step")

          expect(spawning.calls).to include([:spawn_author, "app"])
          binds = spawning.calls.select { |call| call.first == :bind }.map { |call| call.last.slice(:pane, :step, :attempt, :role) }
          expect(binds).to eq([{pane: "%3", step: "lint", attempt: 1}, {pane: "%9", step: "test", attempt: 1}])
          expect(context.deliveries.map { |line| line.slice("step", "pane", "attempt") }).to eq([{"step" => "lint", "pane" => "%3", "attempt" => 1}, {"step" => "test", "pane" => "%9", "attempt" => 1}])
          expect(run.steps.values.map(&:state)).to eq(%w[running running])
          expect([run.pane_for("lint"), run.pane_for("test")]).to eq(%w[%3 %9])
          expect(run.current).to eq("test")
          expect(run.state).to eq("running")
        end

        it "starts the others when a sibling's new pane can't be made, leaving that one waiting with why" do
          spawning = RecordingWorkflowPanes.new(spawned: [{error: "agent_not_ready", message: "not ready", pane: "%9"}])

          run = over(spawning).dispatch(unstarted, ctx: ctx, cause: "first")

          expect(run.step("lint").state).to eq("running")
          expect(run.step("test").state).to eq("waiting")
          expect(run.reason_for("test")).to include("code" => "waiting_you", "details" => include("error" => "agent_not_ready", "pane" => "%9", "step" => "test"))
          expect(run.state).to eq("running")
        end

        it "holds only the first sibling of a paused run, making no pane, so the replay enters the group" do
          spawning = RecordingWorkflowPanes.new(spawned: [{pane: "%9"}])

          run = over(spawning).dispatch(unstarted("paused" => {"since" => "2026-11-10T11:55:00Z", "by" => "person"}), ctx: ctx, cause: "first")

          expect(run.pause_hold_for("lint")).to include("kind" => "attempt")
          expect(run.pause_hold_for("test")).to be_nil
          expect(spawning.calls.map(&:first)).not_to include(:spawn_author, :bind)
        end

        describe "with siblings to skip" do
          let(:match) { {"reason" => "input mode is quick", "input" => "mode", "value" => "quick"} }

          it "marks the matching first sibling skipped and fans out the rest, the first of them in the run's pane" do
            spawning = RecordingWorkflowPanes.new(bound: {"wr_1" => "%3"}, spawned: [{pane: "%9"}])
            context = ctx

            run = over(spawning).dispatch(unstarted, ctx: context, cause: "next_step", skips: {"lint" => match})

            expect(run.step("lint").state).to eq("skipped")
            expect(run.step("lint").attempts).to be_empty
            expect(run.skip_for("lint")).to eq(match.merge("since" => "2026-11-10T12:00:00Z"))
            expect(run.step("test").state).to eq("running")
            expect(spawning.calls.map(&:first)).not_to include(:spawn_author)
            expect(context.deliveries.map { |line| line.slice("step", "pane") }).to eq([{"step" => "test", "pane" => "%3"}])
            expect(change.events.first).to eq(["wr_1", "step_skipped", {"step" => "lint"}.merge(match)])
            expect(run.current).to eq("test")
          end

          it "never starts a matching later sibling" do
            context = ctx

            run = dispatch.dispatch(unstarted, ctx: context, cause: "next_step", skips: {"test" => match})

            expect(run.step("test").state).to eq("skipped")
            expect(run.step("lint").state).to eq("running")
            expect(context.deliveries.map { |line| line["step"] }).to eq(["lint"])
          end

          it "starts nothing when every sibling matches, leaving the cursor on the last" do
            context = ctx

            run = dispatch.dispatch(unstarted, ctx: context, cause: "next_step", skips: {"lint" => match, "test" => match})

            expect(run.steps.values.map(&:state)).to eq(%w[skipped skipped])
            expect(run.current).to eq("test")
            expect(context.deliveries).to be_empty
            expect(change.events.map { |event| event[2]["step"] }).to eq(%w[lint test])
          end

          it "fans out the rest of a group held at entry once the hold ends, the skipped sibling counting as not started" do
            held = over(RecordingWorkflowPanes.new(spawned: [{pane: "%9"}]))
            three = unstarted("paused" => {"since" => "2026-11-10T11:55:00Z", "by" => "person"})
            three["definition"]["steps"] << {"id" => "docs", "group" => "checks", "prompt" => "Docs.", "produces" => []}
            three["steps"]["docs"] = {"state" => "pending", "attempts" => []}

            run = held.dispatch(three, ctx: ctx, cause: "next_step", skips: {"lint" => match})

            expect(run.step("lint").state).to eq("skipped")
            expect(run.pause_hold_for("test")).to include("kind" => "attempt")
            expect(run.step("docs").state).to eq("pending")

            replayed = held.dispatch(run.to_h.except("paused"), ctx: ctx, cause: "resume", skips: {"lint" => match})

            expect(replayed.to_h["steps"].transform_values { |each| each["state"] }).to eq("lint" => "skipped", "test" => "running", "docs" => "running")
            expect(change.events.count { |event| event[1] == "step_skipped" }).to eq(1)
            expect(replayed.skip_for("lint")).to eq(run.skip_for("lint"))
          end

          it "marks a matching sibling started alone skipped instead of starting it" do
            started = unstarted
            started["steps"]["test"] = {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed"}]}

            run = dispatch.dispatch(started, ctx: ctx, cause: "loop", skips: {"lint" => match})

            expect(run.step("lint").state).to eq("skipped")
            expect(run.step("lint").attempts).to be_empty
            expect(run.step("test").state).to eq("failed")
          end
        end

        it "does not enter a group a sibling of which has an attempt already" do
          spawning = RecordingWorkflowPanes.new(spawned: [{pane: "%9"}])
          started = unstarted
          started["steps"]["test"] = {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed"}]}

          run = over(spawning).dispatch(started, ctx: ctx, cause: "loop")

          expect(spawning.calls.map(&:first)).not_to include(:spawn_author)
          expect(run.step("lint").state).to eq("running")
          expect(run.step("test").state).to eq("failed")
        end
      end

      describe "entering a group again, every sibling having ended" do
        def ended(**overrides)
          grouped("current" => "lint", "steps" => {
            "lint" => {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed"}], "pane" => "%3"},
            "test" => {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed"}], "pane" => "%6",
                       "failed_reason" => {"step" => "test"}, "reason" => {"code" => "failed_check"}, "pending_context" => ["kept"]}
          }, **overrides)
        end

        it "starts every sibling again, each in the pane still bound to it, keeping its attempts and pending context" do
          kept = RecordingWorkflowPanes.new(bound: {"wr_1" => {"lint" => "%3", "test" => "%6"}}, spawned: [{pane: "%9"}])
          context = ctx

          run = over(kept).dispatch(ended, ctx: context, cause: "next_step", entering: true)

          expect(kept.calls.map(&:first)).not_to include(:spawn_author)
          expect(context.deliveries.map { |line| line.slice("step", "pane", "attempt") }).to eq([{"step" => "lint", "pane" => "%3", "attempt" => 2}, {"step" => "test", "pane" => "%6", "attempt" => 2}])
          expect(run.steps.values.map(&:state)).to eq(%w[running running])
          expect(run.step("test").attempts.map(&:n)).to eq([1, 2])
          expect(run.step("test").last_attempt.context).to eq(["kept"])
          expect(run.step("test").to_h).not_to include("failed_reason")
          expect(run.reason_for("test")).to be_nil
        end

        it "makes a new pane for a sibling whose own binding is gone" do
          spawning = RecordingWorkflowPanes.new(bound: {"wr_1" => {"lint" => "%3", "test" => "%6"}}, dead: [%w[wr_1 test]], spawned: [{pane: "%9"}])
          context = ctx

          over(spawning).dispatch(ended, ctx: context, cause: "next_step", entering: true)

          expect(spawning.calls).to include([:spawn_author, "app"], [:unbind, "wr_1", {step: "test"}])
          expect(context.deliveries.map { |line| line["pane"] }).to eq(%w[%3 %9])
        end

        it "types the first sibling into the run's pane when its own binding is gone" do
          moved = RecordingWorkflowPanes.new(bound: {"wr_1" => {"lint" => "%3", "test" => "%6"}}, dead: [%w[wr_1 lint]], spawned: [{pane: "%9"}])
          context = ctx

          over(moved).dispatch(ended("pane" => "%8"), ctx: context, cause: "next_step", entering: true)

          expect(context.deliveries.map { |line| line.slice("step", "pane") }).to eq([{"step" => "lint", "pane" => "%8"}, {"step" => "test", "pane" => "%6"}])
        end

        it "never unbinds on a first fan-out" do
          spawning = RecordingWorkflowPanes.new(bound: {"wr_1" => "%3"}, spawned: [{pane: "%9"}])

          over(spawning).dispatch(grouped("current" => "lint", "steps" => {"lint" => {"state" => "pending", "attempts" => []}, "test" => {"state" => "pending", "attempts" => []}}), ctx: ctx, cause: "next_step")

          expect(spawning.calls.map(&:first)).to include(:spawn_author)
          expect(spawning.calls.map(&:first)).not_to include(:unbind)
        end

        it "runs only the named sibling when the dispatch does not come from outside the group" do
          run = dispatch.dispatch(ended, ctx: ctx, cause: "loop")

          expect(run.step("lint").state).to eq("running")
          expect(run.step("test").state).to eq("failed")
        end

        it "makes a new pane for a later sibling whose own binding names a pane an earlier sibling just took" do
          shared = RecordingWorkflowPanes.new(bound: {"wr_1" => {"lint" => "%3", "test" => "%3"}}, spawned: [{pane: "%9"}])
          context = ctx

          over(shared).dispatch(ended, ctx: context, cause: "next_step", entering: true)

          expect(shared.calls).to include([:spawn_author, "app"])
          expect(context.deliveries.map { |line| line["pane"] }).to eq(%w[%3 %9])
        end

        it "puts every sibling back to pending on a paused run, dropping a deferred move and a waiting gate, holding only the first, so the replay enters the group" do
          spawning = RecordingWorkflowPanes.new(bound: {"wr_1" => {"lint" => "%3", "test" => "%6"}}, spawned: [{pane: "%9"}])
          held = ended("paused" => {"since" => "2026-11-10T11:55:00Z", "by" => "person"})
          held["steps"]["test"]["pending_move"] = {"to" => "lint"}
          held["steps"]["test"]["gate"] = {"state" => "waiting", "since" => "2026-11-10T11:00:00Z"}
          held["steps"]["lint"]["gate"] = {"state" => "approved", "at" => "2026-11-10T11:00:00Z"}

          run = over(spawning).dispatch(held, ctx: ctx, cause: "next_step", entering: true)

          expect(run.pause_hold_for("lint")).to include("kind" => "attempt")
          expect(run.step("test").state).to eq("pending")
          expect(run.step("test").to_h).not_to include("pending_move", "gate", "reason", "failed_reason")
          expect(run.step("lint").gate).to include("state" => "approved")
          expect(spawning.calls.map(&:first)).not_to include(:spawn_author, :bind)
          expect(change.events.find { |event| event[1] == "group_rearmed" }).to eq(["wr_1", "group_rearmed", {"group" => "checks", "steps" => %w[lint test], "dropped_gates" => %w[test]}])

          replayed = over(spawning).dispatch(run.to_h.except("paused"), ctx: ctx, cause: "resume")

          expect(replayed.steps.values.map(&:state)).to eq(%w[running running])
          expect(replayed.step("test").attempts.map(&:n)).to eq([1, 2])
        end

        it "puts a skipped sibling back to pending with the rest, dropping its skip record, and skips it again when it still matches" do
          skipped = ended
          skipped["steps"]["lint"] = {"state" => "skipped", "attempts" => [], "skip" => {"reason" => "old", "since" => "2026-11-10T11:00:00Z"}}
          match = {"reason" => "input mode is quick", "input" => "mode", "value" => "quick"}

          run = dispatch.dispatch(skipped, ctx: ctx, cause: "next_step", entering: true, skips: {"lint" => match})

          expect(change.events.find { |event| event[1] == "group_rearmed" }[2]).to include("steps" => %w[lint test])
          expect(run.step("lint").state).to eq("skipped")
          expect(run.skip_for("lint")).to eq(match.merge("since" => "2026-11-10T12:00:00Z"))
          expect(run.step("test").state).to eq("running")
          expect(run.step("test").attempts.map(&:n)).to eq([1, 2])
        end

        it "leaves a group alone while a sibling still waits, running only the named sibling" do
          waiting = ended
          waiting["steps"]["test"]["state"] = "waiting"

          run = dispatch.dispatch(waiting, ctx: ctx, cause: "resume", entering: true)

          expect(run.step("lint").state).to eq("running")
          expect(run.step("test").state).to eq("waiting")
          expect(run.step("test").attempts.size).to eq(1)
          expect(change.events.map { |event| event[1] }).not_to include("group_rearmed")
        end
      end

      describe "a sibling that runs again while it holds a deferred move" do
        def holding(move, joined: false)
          grouped("current" => "test", "loops" => {"checks->plan" => 1}, "steps" => {
            "lint" => {"state" => joined ? "failed" : "passed", "pane" => "%3",
                       "attempts" => [{"n" => 1, "outcome" => joined ? "failed" : "passed"}.merge(joined ? {"group_move" => {"group" => "checks", "joined" => true}} : {})]},
            "test" => {"state" => "failed", "pane" => "%3", "attempts" => [{"n" => 1, "outcome" => "failed"}.merge(move[:attempt])],
                       "pending_move" => move[:held], "reason" => {"code" => "retry_backoff"}}
          })
        end

        let(:group_move) do
          {held: {"group" => "checks", "to" => "plan", "count" => 1, "edge" => "checks->plan", "was" => nil, "until" => "2026-11-10T12:01:00Z"},
           attempt: {"group_move" => {"group" => "checks", "to" => "plan", "count" => 1}}}
        end

        it "supersedes its group move: the loop count goes back, the holder's and each joined group_move read failed, and one step_retry_blocked is written" do
          run = dispatch.dispatch(holding(group_move, joined: true), ctx: ctx, cause: "resume")

          expect(run.step("test").state).to eq("running")
          expect(run.pending_move_for("test")).to be_nil
          expect(run.to_h["loops"]).to eq({})
          expect(run.step("test").attempts.first.to_h["group_move"]).to eq("group" => "checks", "to" => "plan", "count" => 1, "failed" => "superseded")
          expect(run.step("lint").attempts.first.to_h["group_move"]).to eq("group" => "checks", "joined" => true, "failed" => "superseded")
          expect(change.events.select { |event| event[1] == "step_retry_blocked" })
            .to eq([["wr_1", "step_retry_blocked", {"from" => "test", "to" => "plan", "code" => "superseded", "group" => "checks"}]])
        end

        it "supersedes a sibling-local move, putting its edge back to the count it had" do
          local = {held: {"to" => "lint", "count" => 2, "edge" => "test->lint", "was" => 1}, attempt: {"move" => {"to" => "lint", "count" => 2}}}
          held = holding(local)
          held["loops"] = {"test->lint" => 2}

          run = dispatch.dispatch(held, ctx: ctx, cause: "resume")

          expect(run.pending_move_for("test")).to be_nil
          expect(run.to_h["loops"]).to eq("test->lint" => 1)
          expect(run.step("test").attempts.first.to_h["move"]).to eq("to" => "lint", "count" => 2, "failed" => "superseded")
          expect(Workspace::WorkflowTransitions.relay_owed?(run.to_h, "test")).to be(false)
        end

        it "writes nothing for a sibling that holds no move" do
          dispatch.dispatch(grouped, ctx: ctx, cause: "first")

          expect(change.events.map { |event| event[1] }).not_to include("step_retry_blocked")
        end
      end
    end

    it "parks the whole run on a dead binding of an ungrouped step, as always" do
      dead = described_class.new(change: change, store: store, resources: resources, panes: RecordingWorkflowPanes.new(bound: {"wr_1" => "%4"}, dead: ["wr_1"]),
        prompt: prompt, attempt_record: attempt_record, guard: guard, clock: -> { now })

      run = dead.dispatch(run_hash("state" => "running"), ctx: ctx, cause: "next_step")

      expect(run.state).to eq("waiting")
      expect(run.reason).to include("code" => "pane_gone", "details" => include("step" => "plan", "pane" => "%3"))
      expect(run.step("plan").state).to eq("waiting")
      expect(run.step("plan").attempts).to be_empty
    end

    it "drops a park as moved_on, carrying its note into the attempt's context" do
      run = dispatch.dispatch(run_hash("parked" => {"id" => "p1", "note" => "mind the flake"}), ctx: ctx, cause: "first")

      expect(run.parked).to be_nil
      expect(run.step("plan").last_attempt.context).to eq(["from before", "Note from the person who resumed the run: mind the flake"])
      expect(change.events.first).to eq(["wr_1", "resume_parked_ended", {"step" => "plan", "how" => "moved_on"}])
    end

    it "waits for a lock another holder has, writing the wait to the event log and typing nothing" do
      resources = RecordingRunResources.new(acquired: {waiting: {name: "devenv", position: 1, total: 2, holder: {"run_id" => "wr_9", "pane" => "%5", "kind" => "run"}}})
      dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, event_log: event_log, clock: -> { now })
      context = ctx

      run = dispatch.dispatch(run_hash, ctx: context, cause: "first")

      expect(run.state).to eq("waiting")
      expect(run.reason).to eq("code" => "waiting_lock", "since" => "2026-11-10T12:00:00Z",
        "details" => {"resource" => "devenv", "step" => "plan", "position" => 1, "total" => 2, "holder" => {"run_id" => "wr_9", "kind" => "run"}})
      expect(run.step("plan").attempts).to be_empty
      expect(context.delivery).to be_nil
      expect(event_log.events).to eq([{"type" => "lock_wait_started", "project" => "app",
                                       "data" => {"lock" => "devenv", "run_id" => "wr_1", "step" => "plan", "workspace" => "app", "position" => 1, "holder" => {"run_id" => "wr_9", "pane" => "%5"}}}])
    end

    it "keeps the cause of a dispatch that waited for a lock for the one that ends the wait, and falls back to lock_ended without one" do
      waiting = RecordingRunResources.new(acquired: {waiting: {name: "devenv", position: 1, total: 1, holder: {"run_id" => "wr_9", "kind" => "run"}}})
      blocked = described_class.new(change: change, store: store, resources: waiting, panes: panes, prompt: prompt, attempt_record: attempt_record, guard: guard, clock: -> { now })

      held = blocked.dispatch(run_hash, ctx: ctx, cause: "next_step")

      expect(held.to_h["dispatch_cause_pending"]).to eq("step" => "plan", "cause" => "next_step")
      again = blocked.dispatch(held, ctx: ctx, cause: "lock_ended")
      expect(again.to_h["dispatch_cause_pending"]).to eq("step" => "plan", "cause" => "next_step")

      change.events.clear
      run = dispatch.dispatch(held, ctx: ctx, cause: "lock_ended")
      expect(change.events.last).to include("wr_1", "step_dispatching")
      expect(change.events.last.last).to include("cause" => "next_step")
      expect(run.to_h).not_to have_key("dispatch_cause_pending")

      change.events.clear
      dispatch.dispatch(run_hash, ctx: ctx, cause: "lock_ended")
      expect(change.events.last.last).to include("cause" => "lock_ended")

      change.events.clear
      other = held.thawed.merge("dispatch_cause_pending" => {"step" => "elsewhere", "cause" => "loop"})
      dispatch.dispatch(other, ctx: ctx, cause: "lock_ended")
      expect(change.events.last.last).to include("cause" => "lock_ended")
    end

    it "holds a paused run's attempt before anything is taken, recording what it would have started and typing nothing" do
      paused = run_hash("paused" => {"since" => "2026-11-10T11:55:00Z", "by" => "person"}, "parked" => {"id" => "p1", "note" => "later"},
        "definition" => run_hash["definition"].merge("budget" => {"tokens" => 100}),
        "steps" => {"plan" => {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed", "usage" => {"input_tokens" => 150}}]}})
      context = ctx

      run = dispatch.dispatch(paused, ctx: context, cause: "loop", context: "fresh", retry_of: {"text" => "fix it", "attempt" => 1})

      expect(run.to_h["pause_hold"]).to eq("kind" => "attempt", "cause" => "loop", "context" => "fresh", "budgeted" => true, "pane" => "%3", "identity" => "identity-of-wr_1",
        "text" => "fix it", "retry_of" => 1)
      expect(run.state).to eq("waiting")
      expect(run.reason).to be_nil
      expect(run.budget_hold).to be_nil
      expect(run.parked).to eq("id" => "p1", "note" => "later")
      expect(run.pending_context).to eq(["from before"])
      expect(run.step("plan").state).to eq("failed")
      expect(run.step("plan").attempts.size).to eq(1)
      expect(context.delivery).to be_nil
      expect(resources.calls.map(&:first)).to eq([:release])
      expect(panes.calls.map(&:first)).not_to include(:bind, :kick)
      expect(attempt_record.calls).to be_empty
      expect(change.events).to be_empty
    end

    it "keeps the pane and identity a backoff's retry names, and an unbudgeted dispatch's budgeted, on its pause hold" do
      paused = run_hash("paused" => {"since" => "2026-11-10T11:55:00Z", "by" => "person"})

      run = dispatch.dispatch(paused, ctx: ctx, cause: "redelivery", budgeted: false, retry_of: {"pane" => "%8", "identity" => "id-8", "text" => "again"})

      expect(run.to_h["pause_hold"]).to eq("kind" => "attempt", "cause" => "redelivery", "budgeted" => false, "pane" => "%8", "identity" => "id-8", "text" => "again")
    end

    it "keeps the run's locks on a hold that asks it to, as a paused rerun's does" do
      paused = run_hash("paused" => {"since" => "2026-11-10T11:55:00Z", "by" => "person"})

      run = dispatch.hold_paused(paused, {"kind" => "round", "cause" => "rerun", "review_round" => 2}, release: false)

      expect(run.to_h["pause_hold"]).to include("cause" => "rerun")
      expect(resources.calls).to be_empty
      expect(dispatch.hold_paused(run_hash, {"kind" => "round"})).to be_nil
    end

    it "keeps the first held dispatch, leaving a run that already holds one as it is" do
      first = {"kind" => "delivery", "step" => "plan", "attempt" => 1, "delivery" => {"step" => "plan"}}
      paused = run_hash("paused" => {"since" => "2026-11-10T11:55:00Z", "by" => "person"}, "pause_hold" => first, "state" => "running")

      run = dispatch.dispatch(paused, ctx: ctx, cause: "next_step")

      expect(run.to_h).to eq(paused)
      expect(dispatch.hold_paused(paused, {"kind" => "round", "review_round" => 1}).to_h).to eq(paused)
      expect(resources.calls).to be_empty
    end

    it "holds the attempt when the token budget is spent, keeping the context for the resume" do
      spent = run_hash("definition" => run_hash["definition"].merge("budget" => {"tokens" => 100}),
        "steps" => {"plan" => {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed", "usage" => {"input_tokens" => 150}}]}})

      run = dispatch.dispatch(spent, ctx: ctx, cause: "first", context: "fresh")

      expect(run.budget_hold).to eq("context" => "fresh", "pane" => "%3", "identity" => "identity-of-wr_1")
      expect(run.state).to eq("waiting")
      expect(run.reason).to include("code" => "budget_spent")
      expect(run.reason["details"]).to include("kind" => "budget", "run_id" => "wr_1", "used" => 150, "allowance" => 100)
      expect(run.step("plan").attempts.size).to eq(1)
      expect(change.events.last).to eq(["wr_1", "budget_spent", {"used" => 150, "allowance" => 100, "counted" => 1, "uncounted" => 0, "estimated" => 0, "step" => "plan"}])
    end

    it "holds the attempt on an interrupted attempt's budget_interrupt record when its usage could not be read" do
      record = {"tokens" => 120, "used" => 120, "allowance" => 100, "at" => "2026-11-10T12:00:00Z"}
      spent = run_hash("definition" => run_hash["definition"].merge("budget" => {"tokens" => 100}),
        "steps" => {"plan" => {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "interrupted", "usage" => nil, "budget_interrupt" => record}]}})

      run = dispatch.dispatch(spent, ctx: ctx, cause: "retry")

      expect(run.reason).to include("code" => "budget_spent")
      expect(run.reason["details"]).to include("used" => 120, "allowance" => 100, "counted" => 1, "uncounted" => 0, "estimated" => 1)
      expect(change.events.last).to eq(["wr_1", "budget_spent", {"used" => 120, "allowance" => 100, "counted" => 1, "uncounted" => 0, "estimated" => 1, "step" => "plan"}])
      expect(run.step("plan").attempts.size).to eq(1)
    end

    it "records the attempt a review rejected as the new attempt's retry_of, and keeps it on a hold" do
      failed = run_hash("steps" => {"plan" => {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed"}]}})

      run = dispatch.dispatch(failed, ctx: ctx, cause: "review_rejected", retry_of: {"text" => "the verdicts", "attempt" => 1})

      expect(run.step("plan").last_attempt.to_h).to include("n" => 2, "retry_of" => 1)
      expect(change.events.last).to eq(["wr_1", "step_dispatching", {"step" => "plan", "attempt" => 2, "pane" => "%3", "cause" => "review_rejected", "retry_of" => 1}])

      spent = run_hash("definition" => run_hash["definition"].merge("budget" => {"tokens" => 100}),
        "steps" => {"plan" => {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed", "usage" => {"input_tokens" => 150}}]}})

      held = dispatch.dispatch(spent, ctx: ctx, cause: "first", retry_of: {"text" => "the verdicts", "attempt" => 1})

      expect(held.budget_hold).to include("text" => "the verdicts", "retry_of" => 1)
    end

    it "keeps a review's retry_of through a lock wait, for the dispatch that ends it, and only for that step" do
      waiting = RecordingRunResources.new(acquired: {waiting: {name: "devenv", position: 1, total: 1, holder: {"run_id" => "wr_9", "kind" => "run"}}})
      failed = run_hash("steps" => {"plan" => {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed"}]}})
      blocked = described_class.new(change: change, store: store, resources: waiting, panes: panes, prompt: prompt, attempt_record: attempt_record, guard: guard, clock: -> { now })

      held = blocked.dispatch(failed, ctx: ctx, cause: "first", context: "fresh", retry_of: {"text" => "the verdicts", "attempt" => 1})

      expect(held.reason["code"]).to eq("waiting_lock")
      expect(held.to_h["retry_of_pending"]).to eq("step" => "plan", "attempt" => 1, "context" => "fresh", "text" => "the verdicts")

      woken = ctx
      run = dispatch.dispatch(held, ctx: woken, cause: "first")

      expect(run.step("plan").last_attempt.to_h).to include("n" => 2, "retry_of" => 1)
      expect(woken.delivery).to include("fresh" => true)
      expect(run.to_h).not_to have_key("retry_of_pending")

      plain = blocked.dispatch(held.thawed.merge("retry_of_pending" => {"step" => "build", "attempt" => 1}), ctx: ctx, cause: "first")
      expect(plain.to_h).not_to have_key("retry_of_pending")

      elsewhere = dispatch.dispatch(held.thawed.merge("retry_of_pending" => {"step" => "build", "attempt" => 1}), ctx: ctx, cause: "first")
      expect(elsewhere.step("plan").last_attempt.to_h).not_to have_key("retry_of")
    end

    it "starts the attempt over a spent budget when told not to hold it (a redelivery)" do
      spent = run_hash("definition" => run_hash["definition"].merge("budget" => {"tokens" => 100}),
        "steps" => {"plan" => {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed", "usage" => {"input_tokens" => 150}}]}})

      run = dispatch.dispatch(spent, ctx: ctx, cause: "first", budgeted: false)

      expect(run.budget_hold).to be_nil
      expect(run.step("plan").attempts.map(&:n)).to eq([1, 2])
      expect(run.state).to eq("running")
    end

    describe "a step with before: checks" do
      let(:checks) { [{"exec" => ["script/ready", "{{branch}}"], "timeout" => 60}, {"exec" => ["script/also"], "timeout" => 30}] }
      let(:before_check) { RecordingRequire.new(before: before_codes) }
      let(:before_codes) { [] }

      def checked(**overrides)
        step = {"id" => "plan", "prompt" => "Plan.", "produces" => ["plan.md"], "uses" => ["devenv"], "before" => checks}
        run_hash("definition" => {"id" => "flow", "steps" => [step]}, **overrides)
      end

      def over(resources = self.resources)
        described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
          guard: guard, event_log: event_log, before_check: before_check, clock: -> { now })
      end

      it "runs each entry in order, then starts the attempt as before when every one exits 0" do
        context = ctx

        run = over.dispatch(checked, ctx: context, cause: "first")

        expect(before_check.calls).to eq([[:run_before, "plan", 0, {argv: ["script/ready", "{{branch}}"], timeout: 60}],
          [:run_before, "plan", 1, {argv: ["script/also"], timeout: 30}]])
        expect(run.step("plan").attempts.size).to eq(1)
        expect(context.delivery).to include("step" => "plan", "attempt" => 1)
        expect(run.to_h).not_to have_key("before_failure")
      end

      context "when an entry fails" do
        let(:before_codes) { [0, 3] }

        it "starts nothing: no lock, binding, attempt, prompt, event or line, and leaves the failure for progress" do
          given = checked("steps" => {"plan" => {"state" => "pending", "attempts" => []}})
          context = ctx

          run = over.dispatch(given, ctx: context, cause: "next_step")

          expect(run.to_h["before_failure"]).to eq("cause" => "before", "entry" => 2, "program" => "script/also", "exit_code" => 3, "timed_out" => false,
            "log" => File.join(@dir, ".workflow", "wr_1", "steps", "plan.before-2.log"), "code" => "before_failed", "code_source" => "engine")
          expect(run.step("plan").attempts).to be_empty
          expect(run.step("plan").state).to eq("pending")
          expect(run.to_h["pending_context"]).to eq(["from before"])
          expect(context.delivery).to be_nil
          expect(resources.calls).to be_empty
          expect(panes.calls.map(&:first)).not_to include(:bind)
          expect(prompt.calls).to be_empty
          expect(attempt_record.calls).to be_empty
          expect(change.events).to be_empty
        end

        it "fails with no exit code when no before check was given" do
          bare = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
            guard: guard, clock: -> { now })

          run = bare.dispatch(checked, ctx: ctx, cause: "first")

          expect(run.to_h["before_failure"]).to include("entry" => 1, "program" => "script/ready", "error" => "no before check is available", "code" => "before_failed")
          expect(run.step("plan").attempts).to be_empty
        end
      end

      it "takes a timed-out entry as failed" do
        timing_out = RecordingRequire.new(before: [nil])
        dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
          guard: guard, before_check: timing_out, clock: -> { now })

        run = dispatch.dispatch(checked, ctx: ctx, cause: "first")

        expect(run.to_h["before_failure"]).to include("entry" => 1, "timed_out" => true, "code" => "before_failed")
        expect(run.to_h["before_failure"]).not_to have_key("exit_code")
      end

      it "drops a rejected gate's mark before it runs the checks, so a failure leaves no stale gate" do
        before_check = RecordingRequire.new(before: [1])
        dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
          guard: guard, before_check: before_check, clock: -> { now })
        gated = checked("steps" => {"plan" => {"state" => "failed", "gate" => {"state" => "rejected", "attempt" => 7}, "attempts" => [{"n" => 1, "outcome" => "passed"}]}})

        run = dispatch.dispatch(gated, ctx: ctx, cause: "gate_rejected")

        expect(run.step("plan").to_h).not_to have_key("gate")
        expect(run.to_h["before_failure"]).to include("code" => "before_failed")
      end

      it "runs nothing for a redelivery or when told not to (a restart of the same work)" do
        over.dispatch(checked, ctx: ctx, cause: "redelivery", budgeted: false)
        over.dispatch(checked, ctx: ctx, cause: "resume", before: false)

        expect(before_check.calls).to be_empty
      end

      it "runs for every other cause" do
        %w[first next_step loop backoff_ended resume gate_rejected review_rejected].each { |cause| over.dispatch(checked, ctx: ctx, cause: cause) }

        expect(before_check.calls.size).to eq(14)
      end

      it "runs nothing for a step without before:" do
        over.dispatch(run_hash, ctx: ctx, cause: "first")

        expect(before_check.calls).to be_empty
      end

      it "does not run the checks again for the dispatch that ends a lock wait it passed them before, and does for any other" do
        waiting = RecordingRunResources.new(acquired: {waiting: {name: "devenv", position: 1, total: 1, holder: {"run_id" => "wr_9", "kind" => "run"}}})

        held = over(waiting).dispatch(checked, ctx: ctx, cause: "next_step")

        expect(held.to_h["before_passed"]).to eq("step" => "plan")
        expect(before_check.calls.size).to eq(2)
        run = over.dispatch(held, ctx: ctx, cause: "lock_ended")
        expect(before_check.calls.size).to eq(2)
        expect(run.step("plan").attempts.size).to eq(1)
        expect(run.to_h).not_to have_key("before_passed")

        over.dispatch(held, ctx: ctx, cause: "resume")
        expect(before_check.calls.size).to eq(4)
        over.dispatch(held.thawed.merge("before_passed" => {"step" => "elsewhere"}), ctx: ctx, cause: "lock_ended")
        expect(before_check.calls.size).to eq(6)
      end

      it "holds a paused run before it runs the checks" do
        run = over.dispatch(checked("paused" => {"since" => "2026-11-10T11:55:00Z", "by" => "person"}), ctx: ctx, cause: "next_step")

        expect(before_check.calls).to be_empty
        expect(run.to_h["pause_hold"]).to include("kind" => "attempt", "cause" => "next_step")
      end
    end

    context "with a run timeout" do
      let(:timed) do
        run_hash("definition" => run_hash["definition"].merge("timeout" => 3600),
          "steps" => {"plan" => {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed", "started_at" => "2026-11-10T10:00:00.000Z"}]}})
      end

      it "holds the attempt once the machine time is used, keeping the context for the resume" do
        run = dispatch.dispatch(timed, ctx: ctx, cause: "first", context: "fresh")

        expect(run.timeout_hold).to eq("context" => "fresh", "pane" => "%3", "identity" => "identity-of-wr_1")
        expect(run.budget_hold).to be_nil
        expect(run.state).to eq("waiting")
        expect(run.reason).to include("code" => "run_timed_out")
        expect(run.reason["details"]).to include("kind" => "timeout", "run_id" => "wr_1", "step" => "plan", "used" => 7200, "limit" => 3600, "needed" => 3601, "suggested" => 4500)
        expect(run.step("plan").attempts.size).to eq(1)
        expect(change.events.last).to eq(["wr_1", "run_timed_out", {"used" => 7200.0, "limit" => 3600, "timeout" => 3600, "extra_seconds" => 0, "step" => "plan"}])
      end

      it "starts the attempt when told not to hold it (a redelivery), when the lock wait it ends was allowed, or when --extra-time covers it" do
        expect(dispatch.dispatch(timed, ctx: ctx, cause: "first", budgeted: false).step("plan").attempts.map(&:n)).to eq([1, 2])
        waited = timed.merge("reason" => {"code" => "waiting_lock", "since" => "2026-11-10T11:00:00Z", "details" => {}})
        expect(dispatch.dispatch(waited, ctx: ctx, cause: "first").timeout_hold).to be_nil
        extended = timed.merge("extra_seconds" => 3601)
        expect(dispatch.dispatch(extended, ctx: ctx, cause: "first").state).to eq("running")
      end

      it "holds under both limits when the token budget is spent too, naming the budget and carrying the timeout's details" do
        both = timed.merge("definition" => timed["definition"].merge("budget" => {"tokens" => 100}))
        both["steps"]["plan"]["attempts"][0]["usage"] = {"input_tokens" => 150}

        run = dispatch.dispatch(both, ctx: ctx, cause: "first", context: "fresh")

        expect(run.reason).to include("code" => "budget_spent")
        expect(run.reason["details"]["run_timed_out"]).to include("kind" => "timeout", "limit" => 3600)
        expect(run.budget_hold).to eq(run.timeout_hold)
        expect(change.events.map { |event| event[1] }.last(2)).to eq(%w[budget_spent run_timed_out])
      end
    end

    it "leaves the run waiting for a person when the checkout is gone" do
      run = dispatch.dispatch(run_hash("worktree" => File.join(@dir, "gone")), ctx: ctx, cause: "first")

      expect(run.state).to eq("waiting")
      expect(run.reason["details"]).to include("kind" => "dispatch", "error" => "error", "message" => "the checkout #{File.join(@dir, "gone")} is gone")
      expect(resources.calls.map(&:first)).to eq([:release])
    end
  end

  describe "#hold_round" do
    def reviewing(**overrides)
      run_hash("state" => "running", "definition" => run_hash["definition"].merge(overrides),
        "steps" => {"plan" => {"state" => "reviewing", "review_rounds" => 1,
                               "attempts" => [{"n" => 1, "started_at" => "2026-11-10T10:00:00.000Z", "ended_at" => "2026-11-10T10:30:00Z",
                                               "outcome" => "checks_passed", "usage" => {"input_tokens" => 150}}]}})
    end

    it "holds a round past the token budget with budget_spent, recording the round and no pane, and gives up the locks" do
      given = reviewing("budget" => {"tokens" => 100})
      before = deep_copy(given)

      run = dispatch.hold_round(given, round: 2)

      expect(given).to eq(before)
      expect(run.budget_hold).to eq("review_round" => 2)
      expect(run.timeout_hold).to be_nil
      expect(run.state).to eq("waiting")
      expect(run.reason).to include("code" => "budget_spent")
      expect(run.reason["details"]).to include("kind" => "budget", "step" => "plan", "used" => 150, "allowance" => 100, "review_round" => 2)
      expect(run.step("plan").state).to eq("reviewing")
      expect(resources.calls.map(&:first)).to eq([:release])
      expect(change.events.last).to eq(["wr_1", "budget_spent", {"used" => 150, "allowance" => 100, "counted" => 1, "uncounted" => 0, "estimated" => 0, "step" => "plan"}])
    end

    it "holds a round past the run's timeout with run_timed_out" do
      run = dispatch.hold_round(reviewing("timeout" => 3600), round: 1)

      expect(run.timeout_hold).to eq("review_round" => 1)
      expect(run.budget_hold).to be_nil
      expect(run.reason).to include("code" => "run_timed_out")
      expect(run.reason["details"]).to include("kind" => "timeout", "limit" => 3600, "review_round" => 1)
    end

    it "holds under both limits with the one record, naming the budget" do
      run = dispatch.hold_round(reviewing("budget" => {"tokens" => 100}, "timeout" => 3600), round: 1)

      expect(run.reason["code"]).to eq("budget_spent")
      expect(run.budget_hold).to eq(run.timeout_hold)
      expect(run.reason["details"]["run_timed_out"]).to include("limit" => 3600)
    end

    it "holds a paused run's round ahead of its limits, recording pause_hold of kind round and giving up the locks" do
      given = reviewing("budget" => {"tokens" => 100}).merge("paused" => {"since" => "2026-11-10T11:55:00Z", "by" => "person"})
      before = deep_copy(given)

      run = dispatch.hold_round(given, round: 2)

      expect(given).to eq(before)
      expect(run.to_h["pause_hold"]).to eq("kind" => "round", "review_round" => 2)
      expect(run.budget_hold).to be_nil
      expect(run.state).to eq("waiting")
      expect(run.reason).to be_nil
      expect(run.step("plan").state).to eq("reviewing")
      expect(resources.calls.map(&:first)).to eq([:release])
      expect(change.events).to be_empty
    end

    it "lets the round start within the limits, with no limits, and on a wake from a lock wait" do
      expect(dispatch.hold_round(reviewing("budget" => {"tokens" => 1000}, "timeout" => 36_000), round: 1)).to be_nil
      expect(dispatch.hold_round(reviewing, round: 1)).to be_nil
      waited = reviewing("budget" => {"tokens" => 100}, "timeout" => 3600).merge("reason" => {"code" => "waiting_lock", "since" => "2026-11-10T11:00:00Z", "details" => {}})
      expect(dispatch.hold_round(waited, round: 1)).to be_nil
      expect(change.events).to be_empty
      expect(resources.calls).to be_empty
    end
  end

  describe "#hold_round_lock" do
    def reviewing(uses: ["review-db"])
      review = {"from" => %w[skeptic], "need" => 1, "must" => []}
      review["uses"] = uses if uses
      run_hash("state" => "running",
        "definition" => {"id" => "flow", "steps" => [{"id" => "plan", "prompt" => "Plan.", "produces" => ["plan.md"], "uses" => ["devenv"], "review" => review}]},
        "steps" => {"plan" => {"state" => "reviewing", "review_rounds" => 0, "attempts" => [{"n" => 1, "outcome" => "checks_passed"}]}})
    end

    it "takes the review's uses in place of the step's, with no pane, and lets the round start" do
      expect(dispatch.hold_round_lock(reviewing, round: 1, step_state: "reviewing")).to be_nil

      expect(resources.calls).to eq([[:acquire, {run_id: "wr_1", step: "plan", uses: ["review-db"], worktree: @dir, workflow: "flow", workspace: "app", pane: nil}]])
    end

    it "gives up the step's own uses when the review names none" do
      expect(dispatch.hold_round_lock(reviewing(uses: nil), round: 1, step_state: "reviewing")).to be_nil

      expect(resources.calls.first.last).to include(uses: nil)
    end

    context "when a lock the review uses is taken" do
      let(:resources) { RecordingRunResources.new(acquired: {waiting: {name: "review-db", position: 1, total: 1, holder: {"run_id" => "wr_9", "kind" => "run"}}}) }

      it "waits on waiting_lock with the round named, the step left reviewing, and leaves the run given alone" do
        given = reviewing
        before = deep_copy(given)

        run = dispatch.hold_round_lock(given, round: 2, step_state: "reviewing")

        expect(given).to eq(before)
        expect(run.state).to eq("waiting")
        expect(run.step("plan").state).to eq("reviewing")
        expect(run.reason).to include("code" => "waiting_lock", "since" => "2026-11-10T12:00:00Z")
        expect(run.reason["details"]).to include("resource" => "review-db", "step" => "plan", "review_round" => 2, "holder" => {"run_id" => "wr_9", "kind" => "run"})
        expect(event_log.events.map { |each| each["type"] }).to eq(["lock_wait_started"])
      end

      it "keeps the wait's since, and logs no second wait, when asked again for the same lock" do
        waited = reviewing.merge("reason" => {"code" => "waiting_lock", "since" => "2026-11-10T11:00:00Z", "details" => {"resource" => "review-db"}})

        run = dispatch.hold_round_lock(waited, round: 2, step_state: "reviewing")

        expect(run.reason["since"]).to eq("2026-11-10T11:00:00Z")
        expect(event_log.events).to be_empty
      end
    end

    it "keeps the round from starting for a person when the lock store can't be read, giving up none of the run's locks" do
      failing = RecordingRunResources.new(error: Errno::EACCES.new("locks.json"))
      dispatch = described_class.new(change: change, store: store, resources: failing, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, event_log: event_log, clock: -> { now })

      run = dispatch.hold_round_lock(reviewing, round: 1, step_state: "reviewing")

      expect(run.state).to eq("waiting")
      expect(run.step("plan").state).to eq("reviewing")
      expect(run.reason).to include("code" => "waiting_you")
      expect(run.reason["details"]).to include("kind" => "review", "step" => "plan", "review_round" => 1, "error" => "error")
      expect(failing.calls.map(&:first)).to eq([:acquire])
    end
  end

  describe "#type_continue" do
    let(:mark) { {"pane" => "%3", "pid" => 41, "kind" => "claude", "step" => "plan", "attempt" => 1, "since" => "2026-11-10T11:30:00Z"} }

    # The plan step's attempt 1 open and running, as a continue mark names it.
    def open_run(**overrides)
      store.runs["wr_1"] = run_hash("state" => "running", "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-11-10T11:00:00Z"}]}}, **overrides)
    end

    def over(panes) = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record, guard: guard, clock: -> { now })

    it "types the line as it is, with no new conversation, and records step_continued, changing no run" do
      open_run

      kick = dispatch.type_continue("wr_1", mark, workspace: "app", text: "Continue step plan.", actor: "person", cause: "unpause")

      expect(kick).to eq(ok: true)
      expect(panes.calls).to eq([[:kick, {workspace: "app", pane: "%3", text: "Continue step plan.", fresh: false, run_id: "wr_1", opened: false}]])
      expect(store.events).to eq([["wr_1", "step_continued", {"step" => "plan", "attempt" => 1, "pane" => "%3", "delivered" => true,
                                                              "actor" => "person", "cause" => "unpause", "from_state" => nil, "to_state" => nil}]])
      expect(change.calls).to be_empty
    end

    it "puts the mark back as continue_pending, its since kept, when the pane refuses the line or the kick raises" do
      refusing = over(RecordingWorkflowPanes.new(kick: {ok: false, code: "pane_busy", message: "busy"}))
      raising = over(RecordingWorkflowPanes.new(on_kick: ->(**) { raise Workspace::Error.new("no daemon", code: "no_daemon") }))

      open_run
      expect(refusing.type_continue("wr_1", mark, workspace: "app", text: "go", actor: "daemon", cause: "tick")).to eq(ok: false, code: "pane_busy", message: "busy", pending: true)
      expect(store.runs["wr_1"]["continue_pending"]).to eq(mark)
      open_run
      expect(raising.type_continue("wr_1", mark, workspace: "app", text: "go", actor: "daemon", cause: "tick")).to eq(ok: false, code: "no_daemon", message: "no daemon", pending: true)
      expect(change.calls).to eq([[:call, "wr_1", {nonblocking: false, actor: "daemon", cause: "tick"}]] * 2)
      expect(store.events.map { |event| event.last.slice("delivered", "code", "pending") }).to eq([
        {"delivered" => false, "code" => "pane_busy", "pending" => true}, {"delivered" => false, "code" => "no_daemon", "pending" => true}
      ])
    end

    it "records the refusal on the marked attempt and the event, and a second refusal replaces the first" do
      seen = {"state" => "working", "changed_by" => "screen", "refusal_reason" => "busy"}
      first = over(RecordingWorkflowPanes.new(kick: {ok: false, code: "pane_busy", message: "busy", reason: "working", seen: seen}))
      second = over(RecordingWorkflowPanes.new(kick: {ok: false, code: "pane_busy", message: "busy again\e[2J", reason: "waiting", seen: seen.merge("state" => "waiting")}))
      open_run

      first.type_continue("wr_1", mark, workspace: "app", text: "go", actor: "daemon", cause: "tick")
      expect(store.runs["wr_1"]["steps"]["plan"]["attempts"].last["refusal"]).to eq("error" => "pane_busy", "message" => "busy", "reason" => "working", "seen" => seen)
      second.type_continue("wr_1", mark, workspace: "app", text: "go", actor: "daemon", cause: "tick")

      expect(store.runs["wr_1"]["steps"]["plan"]["attempts"].last["refusal"]).to include("message" => "busy again\\e[2J", "reason" => "waiting", "seen" => include("state" => "waiting"))
      expect(store.events.last.last).to include("code" => "pane_busy", "reason" => "waiting", "seen_state" => "waiting", "seen_changed_by" => "screen")
      expect(store.events.last.last).to include("code" => "pane_busy", "message" => "busy again\e[2J")
      expect(store.events.last.last).not_to have_key("error")
      expect(store.events.last.last).not_to have_key("seen_seen_at")
    end

    it "flattens a seen key that already starts with seen_ without prefixing it again" do
      expect(described_class.refusal_event_keys({"error" => "pane_busy", "seen" => {"seen_at" => "t", "state" => "working"}})).to eq("error" => "pane_busy", "seen_at" => "t", "seen_state" => "working")
    end

    it "does not raise when no attempt matches the mark" do
      refusing = over(RecordingWorkflowPanes.new(kick: {ok: false, code: "pane_busy", message: "busy"}))
      open_run("steps" => {"plan" => {"state" => "running", "attempts" => []}})

      expect(refusing.type_continue("wr_1", mark, workspace: "app", text: "go", actor: "daemon", cause: "tick")).to include(ok: false)
    end

    it "types nothing into a run paused again since its caller's change, and keeps the mark for the next unpause" do
      open_run("paused" => {"since" => "2026-11-10T11:59:00Z", "by" => "person"})

      kick = dispatch.type_continue("wr_1", mark, workspace: "app", text: "go", actor: "daemon", cause: "tick")

      expect(kick).to include(ok: false, code: "run_paused", pending: true)
      expect(panes.calls).to be_empty
      expect(store.runs["wr_1"]["continue_pending"]).to eq(mark)
    end

    it "keeps no mark for a pane that is gone" do
      open_run
      gone = over(RecordingWorkflowPanes.new(kick: {ok: false, code: "pane_gone", message: "gone"}))

      expect(gone.type_continue("wr_1", mark, workspace: "app", text: "go", actor: "daemon", cause: "tick")).to include(pending: false)
      expect(store.runs["wr_1"]).not_to have_key("continue_pending")
    end

    it "types nothing and keeps no mark when the attempt was decided or the run ended since its caller's change" do
      open_run
      store.runs["wr_1"]["steps"]["plan"]["attempts"].last["ended_at"] = "2026-11-10T11:50:00Z"
      expect(dispatch.type_continue("wr_1", mark, workspace: "app", text: "go", actor: "daemon", cause: "tick")).to include(ok: false, code: "moved_on", pending: false)

      open_run("state" => "cancelled")
      expect(dispatch.type_continue("wr_1", mark, workspace: "app", text: "go", actor: "daemon", cause: "tick")).to include(ok: false, code: "moved_on", pending: false)

      expect(panes.calls).to be_empty
      expect(change.calls).to be_empty
      expect(store.runs["wr_1"]).not_to have_key("continue_pending")
      expect(store.events.map { |event| event.last["code"] }).to eq(%w[moved_on moved_on])
    end
  end

  describe "#type_reminder" do
    let(:at) { "2026-11-10T11:59:58Z" }
    let(:seen) { "2026-11-10T11:50:00Z" }
    let(:target) { {pane: "%3", steps: [{step: "plan", attempt: 1, seen_at: seen}]} }
    let(:claim) { {"count" => 1, "at" => at} }

    def held(**overrides)
      reason = {"code" => "turn_ended_background", "seen_at" => seen, "reported_done" => true, "details" => {"missing" => [], "stale" => []}}
      store.runs["wr_1"] = run_hash("reason" => reason, "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "background_reminder" => claim.dup}]}}, **overrides)
    end

    def over(panes) = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record, guard: guard, clock: -> { now })

    def type(given = panes) = over(given).type_reminder("wr_1", target, at: at, actor: "daemon", cause: "tick")

    def reminder(n = 0) = store.runs["wr_1"]["steps"]["plan"]["attempts"][n]["background_reminder"]

    it "types the line through the daemon, never as a kick, keeps the claim and records step_reminded" do
      held

      expect(type).to eq(ok: true)

      expect(panes.calls).to eq([[:type_if_idle, {workspace: "app", pane: "%3", text: Workspace::WorkflowTransitions.reminder_line(store.runs["wr_1"], target)}]])
      expect(store.events).to eq([["wr_1", "step_reminded", {"step" => "plan", "attempt" => 1, "pane" => "%3", "count" => 1, "delivered" => true,
                                                             "actor" => "daemon", "cause" => "tick", "from_state" => nil, "to_state" => nil}]])
      expect(reminder).to eq(claim)
      expect(change.calls).to be_empty
    end

    %w[pane_busy pane_waiting pane_not_ready queue_full no_daemon no_such_pane not_an_agent unsupported_agent usage].each do |code|
      it "gives the claim back after #{code}, with no event" do
        held

        expect(type(RecordingWorkflowPanes.new(typed: {ok: false, code: code, message: "no"}))).to include(ok: false, code: code)

        expect(reminder).to eq("count" => 0, "at" => at, "tried_at" => now.iso8601, "refused" => code)
        expect(store.events + change.events).to be_empty
      end
    end

    %w[not_submitted not_delivered connection_failed unreadable_reply something_new].each do |code|
      it "keeps the claim after #{code}, since the line may have arrived, and records the code" do
        held

        type(RecordingWorkflowPanes.new(typed: {ok: false, code: code, message: "maybe"}))

        expect(reminder).to eq(claim)
        expect(store.events.map { |event| event.last.slice("count", "delivered", "code") }).to eq([{"count" => 1, "delivered" => false, "code" => code}])
        expect(change.calls).to be_empty
      end
    end

    it "keeps the claim when the typing raises" do
      held
      raising = Class.new(RecordingWorkflowPanes) { def type_if_idle(**) = raise(IOError, "closed") }

      expect(type(raising.new)).to eq(ok: false, code: "error", message: "closed")

      expect(reminder).to eq(claim)
      expect(store.events.last.last).to include("delivered" => false, "code" => "error")
    end

    it "types nothing into a run paused since the claim, and gives the claim back as run_paused" do
      held("paused" => {"since" => "2026-11-10T11:59:59Z", "by" => "person"})

      expect(type).to include(ok: false, code: "run_paused")

      expect(panes.calls).to be_empty
      expect(reminder).to include("count" => 0, "refused" => "run_paused")
      expect(store.events).to be_empty
    end

    it "types nothing once the step left the hold, its seen_at or the attempt, the run was parked, or a group turn waits to judge it" do
      changes = {
        hold: ->(run) { run["reason"] = nil },
        seen_at: ->(run) { run["reason"]["seen_at"] = "2026-11-10T11:59:59Z" },
        attempt: ->(run) { run["steps"]["plan"]["attempts"] << {"n" => 2} },
        parked: ->(run) { run["parked"] = {"pane" => "%3", "expires_at" => "2026-11-10T13:00:00Z"} },
        group_turn: ->(run) { run["group_turn"] = {"siblings" => ["plan"]} }
      }

      changes.each_value do |change_run|
        held
        change_run.call(store.runs["wr_1"])
        expect(type).to include(ok: false, code: "moved_on")
        expect(reminder).to include("count" => 0, "refused" => "moved_on")
      end
      expect(panes.calls).to be_empty
      expect(store.events).to be_empty
    end

    it "types nothing without the claim it was given, and leaves another's claim as it is" do
      held
      store.runs["wr_1"]["steps"]["plan"]["attempts"].last["background_reminder"] = {"count" => 1, "at" => "2026-11-10T11:59:59Z"}

      expect(type).to include(code: "moved_on")

      expect(panes.calls).to be_empty
      expect(reminder).to eq("count" => 1, "at" => "2026-11-10T11:59:59Z")
    end

    it "gives back the claim on its own attempt only" do
      held
      store.runs["wr_1"]["steps"]["plan"]["attempts"] << {"n" => 2, "background_reminder" => claim.dup}

      type

      expect(reminder(0)).to include("count" => 0, "refused" => "moved_on")
      expect(reminder(1)).to eq(claim)
    end

    context "when the run ended meanwhile" do
      let(:finished) { ["wr_1"] }

      it "types nothing and raises nothing" do
        held("state" => "cancelled")

        expect(type).to include(ok: false, code: "moved_on")

        expect(panes.calls).to be_empty
        expect(store.events).to be_empty
      end

      it "raises nothing when it ended while the line was refused" do
        held

        expect(type(RecordingWorkflowPanes.new(typed: {ok: false, code: "pane_busy"}))).to include(code: "pane_busy")
      end
    end
  end

  describe "#deliver" do
    let(:path) { File.join(@dir, ".workflow", "wr_1", "steps", "plan.1.prompt.md") }
    let(:delivery) { {"step" => "plan", "attempt" => 1, "workspace" => "app", "pane" => "%3", "text" => "Read #{path} and follow it.", "fresh" => false, "worktree" => @dir, "cause" => "next_step"} }

    def delivering(**attempt)
      run_hash("state" => "running", "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "context" => ["told"], "delivery" => "delivering"}.merge(attempt)]}})
    end

    it "settles the mark as the engine, a change of its own after the lock" do
      store.runs["wr_1"] = delivering

      dispatch.deliver("wr_1", delivery)

      expect(change.calls).to eq([[:call, "wr_1", {nonblocking: false, actor: "engine", cause: "delivery"}]])
    end

    it "types the line and settles the mark, recording the answer in the run's history" do
      store.runs["wr_1"] = delivering

      run = dispatch.deliver("wr_1", delivery)

      expect(run).to be_a(Workspace::WorkflowRun)
      expect(run.step("plan").last_attempt.to_h).to eq("n" => 1, "context" => ["told"])
      expect(panes.calls).to include([:kick, {workspace: "app", pane: "%3", text: "Read #{path} and follow it.", fresh: false, run_id: "wr_1", opened: false}])
      expect(store.events).to eq([["wr_1", "step_dispatched", {"step" => "plan", "attempt" => 1, "pane" => "%3", "delivered" => true, "actor" => "engine", "cause" => "next_step", "from_state" => nil, "to_state" => nil}]])
    end

    it "reads the remote first for a step with a remote_unchanged proof" do
      store.runs["wr_1"] = delivering

      run = dispatch.deliver("wr_1", delivery.merge("remote_baseline" => true))

      expect(run.step("plan").last_attempt.remote).to eq("sha" => "abc")
    end

    it "records a pane_busy refusal on the attempt, the run's reason and step_dispatched, escaping pane text" do
      seen = {"state" => "working", "changed_by" => "screen", "refusal_reason" => "shows a prompt"}
      panes = RecordingWorkflowPanes.new(kick: {ok: false, code: "pane_busy", message: "pane \e[2Jbusy", reason: "prompt", seen: seen})
      dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, clock: -> { now })
      store.runs["wr_1"] = delivering

      run = dispatch.deliver("wr_1", delivery)

      refusal = {"error" => "pane_busy", "message" => "pane \\e[2Jbusy", "reason" => "prompt", "seen" => seen}
      expect(run.step("plan").last_attempt.refusal).to eq(refusal)
      expect(run.reason["details"]).to include("seen" => seen, "reason" => "prompt")
      expect(store.events.first.last).to include("delivered" => false, "error" => "pane_busy", "message" => "pane \\e[2Jbusy", "reason" => "prompt",
        "seen_state" => "working", "seen_changed_by" => "screen", "seen_refusal_reason" => "shows a prompt")
    end

    it "keeps the daemon's reason for an unconfirmed clear in the run's details, where redelivery reads it" do
      panes = RecordingWorkflowPanes.new(kick: {ok: false, code: "clear_not_confirmed", message: "no change", reason: "clear_unsubmitted"})
      dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, clock: -> { now })
      store.runs["wr_1"] = delivering

      run = dispatch.deliver("wr_1", delivery)

      expect(run.reason["details"]).to include("kind" => "dispatch", "error" => "clear_not_confirmed", "reason" => "clear_unsubmitted")
    end

    it "parks a released resume again when the pane was only busy, naming the pane it was released into" do
      panes = RecordingWorkflowPanes.new(kick: {ok: false, code: "pane_busy", message: "the agent is working"})
      dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, clock: -> { now })
      store.runs["wr_1"] = delivering("after_park" => {"expires_at" => (now + 600).utc.iso8601, "pane" => "%3", "retries" => 0})

      run = dispatch.deliver("wr_1", delivery)

      expect(run.step("plan").last_attempt.to_h).to include("outcome" => "not_delivered", "code" => "pane_busy")
      expect(run.pending_context).to eq(["told", "from before"])
      expect(run.parked).to include("from" => nil, "note" => nil, "pane" => nil, "turn_over" => nil, "requested_at" => "2026-11-10T12:00:00Z",
        "expires_at" => (now + 600).utc.iso8601, "retries" => 1)
      expect(run.parked["id"]).to match(/\A\h{16}\z/)
      expect(change.events).to eq([["wr_1", "resume_parked", {"step" => "plan", "pane" => "%3", "from" => nil, "has_note" => false, "retry" => true}]])
    end

    it "records waiting_you when the daemon says no_such_pane but tmux still lists the pane" do
      panes = RecordingWorkflowPanes.new(kick: {ok: false, code: "no_such_pane", message: "no pane"}, gone: [])
      dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, clock: -> { now })
      store.runs["wr_1"] = delivering

      run = dispatch.deliver("wr_1", delivery)

      expect(panes.gone_checks).to eq([["%3", "app"]])
      expect(run.reason).to include("code" => "waiting_you")
      expect(run.reason["details"]).to include("error" => "no_such_pane")
      expect(run.reason["details"]).not_to have_key("pane_listed")
      expect(run.step("plan").last_attempt.to_h).to include("outcome" => "not_delivered", "code" => "no_such_pane")
    end

    it "records pane_gone when the daemon says no_such_pane and tmux agrees" do
      panes = RecordingWorkflowPanes.new(kick: {ok: false, code: "no_such_pane", message: "no pane"}, gone: ["%3"])
      dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, clock: -> { now })
      store.runs["wr_1"] = delivering

      run = dispatch.deliver("wr_1", delivery)

      expect(run.reason).to include("code" => "pane_gone")
      expect(panes.gone_checks.size).to eq(1)
    end

    def dispatch_with(kick, gone: [])
      panes = RecordingWorkflowPanes.new(kick: kick, gone: gone)
      [described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, clock: -> { now }), panes]
    end

    it "parks a released resume again on no_such_pane when tmux still lists the pane" do
      dispatch, = dispatch_with({ok: false, code: "no_such_pane", message: "no pane"})
      store.runs["wr_1"] = delivering("after_park" => {"expires_at" => (now + 600).utc.iso8601, "pane" => "%3", "retries" => 0})

      run = dispatch.deliver("wr_1", delivery)

      expect(run.reason).to include("code" => "waiting_you")
      expect(run.parked).to include("retries" => 1)
      expect(change.events).to eq([["wr_1", "resume_parked", {"step" => "plan", "pane" => "%3", "from" => nil, "has_note" => false, "retry" => true}]])
    end

    it "does not park again on no_such_pane when tmux confirms the pane is gone" do
      dispatch, = dispatch_with({ok: false, code: "no_such_pane", message: "no pane"}, gone: ["%3"])
      store.runs["wr_1"] = delivering("after_park" => {"expires_at" => (now + 600).utc.iso8601, "pane" => "%3", "retries" => 0})

      run = dispatch.deliver("wr_1", delivery)

      expect(run.reason).to include("code" => "pane_gone")
      expect(run.parked).to be_nil
      expect(change.events).to eq([])
    end

    it "parks again on clear_not_confirmed up to PARK_RETRIES times, then waits for a person" do
      dispatch, = dispatch_with({ok: false, code: "clear_not_confirmed", message: "no change"})
      (0...described_class::PARK_RETRIES).each do |n|
        store.runs["wr_1"] = delivering("after_park" => {"expires_at" => (now + 600).utc.iso8601, "pane" => "%3", "retries" => n})
        run = dispatch.deliver("wr_1", delivery)
        expect(run.parked).to include("retries" => n + 1)
        expect(run.step("plan").last_attempt.to_h).to include("outcome" => "not_delivered", "code" => "clear_not_confirmed")
      end

      store.runs["wr_1"] = delivering("after_park" => {"expires_at" => (now + 600).utc.iso8601, "pane" => "%3", "retries" => described_class::PARK_RETRIES})
      run = dispatch.deliver("wr_1", delivery)

      expect(run.parked).to be_nil
      expect(run.reason).to include("code" => "waiting_you")
      expect(run.reason["details"]).to include("error" => "clear_not_confirmed")
    end

    context "when the run was paused after the line was registered" do
      let(:panes) { RecordingWorkflowPanes.new(kick: {ok: false, code: "pane_busy", message: "the agent is working"}) }

      it "types nothing, keeps the attempt open and running with no delivery mark, and holds the registered line" do
        store.runs["wr_1"] = run_hash
        context = ctx
        dispatch.dispatch(store.runs["wr_1"], ctx: context, cause: "next_step").then { |run| store.runs["wr_1"] = run.thawed }
        registered = context.delivery
        store.runs["wr_1"]["steps"]["plan"]["attempts"].last["after_park"] = {"expires_at" => (now + 600).utc.iso8601, "pane" => "%3", "retries" => 0}
        store.runs["wr_1"]["paused"] = {"since" => "2026-11-10T12:00:00Z", "by" => "person"}
        panes.calls.clear
        change.events.clear

        run = dispatch.deliver("wr_1", registered)

        expect(panes.calls.map(&:first)).not_to include(:kick)
        attempt = run.step("plan").last_attempt.to_h
        expect(attempt).not_to include("delivery", "outcome", "ended_at", "code")
        expect(run.step("plan").state).to eq("running")
        expect(run.state).to eq("running")
        expect(run.reason).to be_nil
        expect(run.parked).to be_nil
        expect(run.to_h["pause_hold"]).to eq("kind" => "delivery", "step" => "plan", "attempt" => 1, "delivery" => registered)
        expect(store.events).to eq([["wr_1", "step_dispatched", {"step" => "plan", "attempt" => 1, "pane" => "%3", "delivered" => false, "actor" => "engine",
                                                                 "cause" => "paused", "from_state" => nil, "to_state" => nil}]])
        expect(change.events).to be_empty
      end

      it "leaves the held attempt running when a late answer for the line comes after the pause ends: no not_delivered, no park again" do
        store.runs["wr_1"] = delivering("after_park" => {"expires_at" => (now + 600).utc.iso8601, "pane" => "%3", "retries" => 0})
          .merge("paused" => {"since" => "2026-11-10T12:00:00Z", "by" => "person"})
        dispatch.deliver("wr_1", delivery)
        store.runs["wr_1"].delete("paused")

        run = dispatch.deliver("wr_1", delivery)

        expect(run.step("plan").last_attempt.to_h).not_to include("delivery", "outcome", "code")
        expect(run.step("plan").state).to eq("running")
        expect(run.reason).to be_nil
        expect(run.parked).to be_nil
      end

      it "types nothing and keeps the first hold when the paused run already holds a dispatch" do
        first = {"kind" => "round", "review_round" => 1}
        store.runs["wr_1"] = delivering.merge("paused" => {"since" => "2026-11-10T12:00:00Z", "by" => "person"}, "pause_hold" => first)

        run = dispatch.deliver("wr_1", delivery)

        expect(panes.calls.map(&:first)).not_to include(:kick)
        expect(run.to_h["pause_hold"]).to eq(first)
        expect(store.events).to be_empty
      end

      context "when the pause ends between the read and the hold" do
        let(:store) do
          Class.new(RecordingRunStore) do
            def run(id)
              read = super
              Workspace::WorkflowRun.from_h(read.thawed.merge("paused" => {"since" => "2026-11-10T12:00:00Z", "by" => "person"}))
            end
          end.new(going: going, parked_on: parked_on, backoff_on: backoff_on)
        end

        it "types the line when the pause ended before the hold could be written" do
          store.runs["wr_1"] = delivering

          run = dispatch.deliver("wr_1", delivery)

          expect(panes.calls.map(&:first)).to include(:kick)
          expect(run.to_h).not_to have_key("pause_hold")
        end
      end
    end

    it "keeps a cancel that came while the line was on its way" do
      store.runs["wr_1"] = delivering.merge("state" => "cancelled")
      finished << "wr_1"

      expect(dispatch.deliver("wr_1", delivery).state).to eq("cancelled")
    end

    describe "an owed line and its typing mark" do
      let(:entry) { {"kind" => "line", "key" => "plan.1", "since" => "2026-11-10T11:59:00.000Z", "claimed_at" => nil, "claim" => 1, "line" => delivery} }
      let(:owed) { delivery.merge("claim" => 1) }
      let(:kick) { {ok: true} }
      let(:panes) { RecordingWorkflowPanes.new(mark: true, kick: kick) }

      def owing(entries = [entry], **attempt) = delivering(**attempt).merge("owed" => entries)

      def kicked? = panes.calls.any? { |call| call.first == :kick }

      it "wins the mark before typing: typing_at on the attempt and the entry taken off, as the engine, with no history line" do
        store.runs["wr_1"] = owing

        run = dispatch.deliver("wr_1", owed)

        expect(change.calls).to eq([[:call, "wr_1", {nonblocking: false, actor: "engine", cause: "typing"}], [:call, "wr_1", {nonblocking: false, actor: "engine", cause: "delivery"}]])
        expect(run.step("plan").last_attempt.to_h).to eq("n" => 1, "context" => ["told"], "typing_at" => "2026-11-10T12:00:00Z")
        expect(run.to_h).not_to have_key("owed")
        expect(change.events).to be_empty
        expect(store.events.map { |_id, type, data| [type, data["delivered"]] }).to eq([["step_dispatched", true]])
      end

      {
        "an attempt that moved on" => ->(spec) { spec.owing.tap { |run| run["steps"]["plan"]["attempts"] << {"n" => 2, "delivery" => "delivering"} } },
        "a run that has ended" => ->(spec) { spec.owing.merge("state" => "cancelled") },
        "an attempt already marked" => ->(spec) { spec.owing("typing_at" => "2026-11-10T11:59:30Z") },
        "an attempt no longer delivering" => ->(spec) { spec.owing.tap { |run| run["steps"]["plan"]["attempts"].last.delete("delivery") } },
        "a line no longer owed" => ->(spec) { spec.owing([]) },
        "an entry another kick holds (a higher claim)" => ->(spec) { spec.owing([spec.entry.merge("claim" => 2)]) }
      }.each do |what, stored|
        it "loses the mark for #{what}: types nothing, writes no step_dispatched and settles nothing" do
          store.runs["wr_1"] = stored.call(self)
          before = deep_copy(store.runs["wr_1"])

          run = dispatch.deliver("wr_1", owed)

          expect(change.calls.map(&:last).map { |call| call[:cause] }).to eq(["typing"])
          expect(store.events).to be_empty
          expect(run.to_h).to eq(before)
        end
      end

      it "loses the mark for a line with no claim" do
        store.runs["wr_1"] = owing

        dispatch.deliver("wr_1", delivery)

        expect(store.events).to be_empty
        expect(store.runs["wr_1"]["owed"]).to eq([entry])
      end

      it "types nothing into a run cancelled between the change and the kick" do
        store.runs["wr_1"] = owing.merge("state" => "cancelled")
        finished << "wr_1"

        expect(dispatch.deliver("wr_1", owed).state).to eq("cancelled")
        expect(store.events).to be_empty
      end

      context "when the kick is refused after the mark (tmux did not paste)" do
        let(:kick) { {ok: false, code: "not_delivered", message: "tmux could not paste"} }

        it "settles the refusal: this kick's claim won" do
          store.runs["wr_1"] = owing

          run = dispatch.deliver("wr_1", owed)

          expect(run.step("plan").last_attempt.to_h).to include("outcome" => "not_delivered", "code" => "not_delivered", "typing_at" => "2026-11-10T12:00:00Z")
          expect(run.to_h).not_to have_key("owed")
        end
      end

      context "when the kick is refused before the mark" do
        let(:panes) { RecordingWorkflowPanes.new(kick: {ok: false, code: "pane_busy", message: "busy"}) }

        it "settles the refusal and takes the entry off while it still holds this claim" do
          store.runs["wr_1"] = owing

          run = dispatch.deliver("wr_1", owed)

          expect(run.step("plan").last_attempt.to_h).to include("outcome" => "not_delivered", "code" => "pane_busy")
          expect(run.to_h).not_to have_key("owed")
          expect(store.events.first.last).to include("delivered" => false, "error" => "pane_busy")
        end

        it "settles nothing when another claim owns the attempt: a slow kick's late refusal leaves a retyped attempt alone" do
          retyped = entry.merge("claim" => 2, "claimed_at" => "2026-11-10T11:59:50.000Z")
          store.runs["wr_1"] = owing([retyped])

          run = dispatch.deliver("wr_1", owed)

          expect(run.step("plan").last_attempt.to_h).to eq("n" => 1, "context" => ["told"], "delivery" => "delivering")
          expect(run.to_h["owed"]).to eq([retyped])
        end

        it "settles nothing once another kick marked the attempt and took the entry off" do
          store.runs["wr_1"] = owing([], "typing_at" => "2026-11-10T11:59:55Z")

          run = dispatch.deliver("wr_1", owed)

          expect(run.step("plan").last_attempt.to_h).to eq("n" => 1, "context" => ["told"], "delivery" => "delivering", "typing_at" => "2026-11-10T11:59:55Z")
        end
      end

      it "settles a kick that typed without asking (a fake), taking off the entry that still holds its claim" do
        panes = RecordingWorkflowPanes.new
        dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record, guard: guard, clock: -> { now })
        store.runs["wr_1"] = owing

        run = dispatch.deliver("wr_1", owed)

        expect(run.step("plan").last_attempt.to_h).to eq("n" => 1, "context" => ["told"])
        expect(run.to_h).not_to have_key("owed")
      end

      it "takes the entry off when a paused run holds the line, keeping the line without its claim" do
        store.runs["wr_1"] = owing.merge("paused" => {"since" => "2026-11-10T12:00:00Z", "by" => "person"})

        run = dispatch.deliver("wr_1", owed)

        expect(kicked?).to be(false)
        expect(run.to_h).not_to have_key("owed")
        expect(run.to_h["pause_hold"]).to eq("kind" => "delivery", "step" => "plan", "attempt" => 1, "delivery" => delivery)
      end
    end
  end

  describe "#check_pane" do
    it "refuses a pane bound to a run still going, and lets one bound to a finished run go" do
      panes = RecordingWorkflowPanes.new(runs_on: {"%3" => "wr_9", "%4" => "wr_8"})
      going << "wr_9"
      dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, clock: -> { now })

      expect { dispatch.check_pane("%3") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("pane_has_run")
        expect(e.details).to eq("pane" => "%3", "run_id" => "wr_9")
      }
      expect { dispatch.check_pane("%4") }.not_to raise_error
      expect { dispatch.check_pane(nil) }.not_to raise_error
    end

    it "refuses a review pane of a run still going, for any run, so an agent is never started in it" do
      panes = RecordingWorkflowPanes.new(reviewing: {"%7" => "wr_9"})
      going << "wr_9"
      dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, clock: -> { now })

      expect { dispatch.check_pane("%7", run_id: "wr_9") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("pane_has_run") }
    end

    it "refuses a pane a parked run waits for, but not to the run that parked" do
      parked_on["%3"] = run_hash("id" => "wr_7")

      expect { dispatch.check_pane("%3", run_id: "wr_1") }.to raise_error(Workspace::Error) { |e| expect(e.details).to eq("pane" => "%3", "run_id" => "wr_7") }
      expect { dispatch.check_pane("%3", run_id: "wr_7") }.not_to raise_error
      expect(store.calls).to include([:parked_on, "%3", {except: "wr_1", now: now}])
    end

    it "refuses a pane a retry waits for while the panes say it is still the same pane" do
      backoff_on["%3"] = run_hash("id" => "wr_6", "backoff" => {"to" => "plan", "identity" => "id-6"})

      expect { dispatch.check_pane("%3") }.to raise_error(Workspace::Error) { |e| expect(e.details["run_id"]).to eq("wr_6") }
      expect(panes.calls).to eq([[:same_pane?, "%3", "id-6"]])
    end
  end

  describe "#release" do
    it "gives up the run's locks and writes lock_released for each" do
      resources = RecordingRunResources.new(released: ["devenv"])
      dispatch = described_class.new(change: change, store: store, resources: resources, panes: panes, prompt: prompt, attempt_record: attempt_record,
        guard: guard, event_log: event_log, clock: -> { now })

      dispatch.release(Workspace::WorkflowRun.from_h(run_hash))

      expect(resources.calls).to eq([[:release, {run_id: "wr_1", worktree: @dir, names: nil}]])
      expect(event_log.events).to eq([{"type" => "lock_released", "project" => "app", "data" => {"lock" => "devenv", "run_id" => "wr_1", "step" => "plan", "workspace" => "app"}}])
    end
  end

  describe "#drop_park" do
    it "returns the run without its park and writes how it ended" do
      run = dispatch.drop_park(run_hash("parked" => {"id" => "p1"}), "failed", "error" => "pane_gone")

      expect(run.parked).to be_nil
      expect(change.events).to eq([["wr_1", "resume_parked_ended", {"step" => "plan", "how" => "failed", "error" => "pane_gone"}]])
    end

    it "returns a run with no park as it is, writing nothing" do
      expect(dispatch.drop_park(run_hash, "ended")).to eq(Workspace::WorkflowRun.from_h(run_hash))
      expect(change.events).to be_empty
    end
  end
end
