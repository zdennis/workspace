require "spec_helper"

RSpec.describe Workspace::WorkflowRecovery do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:store) { RecordingRunStore.new }
  let(:busy) { [] }
  let(:change) { RecordingRunChange.new(store.runs, busy: busy) }
  let(:dispatch) { RecordingDispatch.new }
  let(:progress) { RecordingProgress.new(dispatch: dispatch) }
  let(:evaluation) { RecordingEvaluation.new(store.runs) }
  let(:clock_at) { [now] }

  let(:holder_alive) { nil }

  def recovery
    described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, holder_alive: holder_alive, clock: -> { clock_at.first })
  end

  # A step being reviewed, its round as given over a delivering round 1 that started an hour before +now+.
  def reviewing(round = {})
    run_hash(step_state: "reviewing").tap do |hash|
      hash["steps"]["build"]["review"] = {"round" => 1, "delivery" => "delivering", "started_at" => "2026-11-10T11:00:00Z", "redeliveries" => 0}.merge(round)
    end
  end

  def run_hash(state: "running", step_state: "running", reason: nil, attempt: {}, extra: {})
    {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "worktree" => "/work/app", "artifacts_dir" => "/work/app/.workflow/wr_1",
     "state" => state, "current" => "build", "pane" => "%3", "loops" => {}, "pending_context" => [], "reason" => reason,
     "definition" => {"id" => "flow", "max_attempts" => 5, "redeliver" => 2,
                      "steps" => [{"id" => "build", "produces" => [], "status" => {"command" => "rake", "timeout" => 60}}]},
     "steps" => {"build" => {"state" => step_state, "attempts" => [{"n" => 1, "started_at" => "2026-11-10T11:00:00Z"}.merge(attempt)]}}}.merge(extra)
  end

  def stored(hash = run_hash)
    store.runs[hash["id"]] = hash
  end

  def backoff_wait(until_at: "2026-11-10T11:59:00Z")
    {"until" => until_at, "to" => "build", "text" => "try again", "context" => []}
  end

  def undelivered(code = "pane_busy")
    run_hash(state: "waiting", step_state: "waiting",
      reason: {"code" => "waiting_you", "since" => "2026-11-10T11:00:05Z", "details" => {"kind" => "dispatch", "error" => code}},
      attempt: {"outcome" => "not_delivered", "ended_at" => "2026-11-10T11:00:05Z"})
  end

  def event_types = change.events.map { |_, type, data| [type, data] }

  describe "#tick" do
    it "starts the retry of a backoff that is over and answers a WorkflowRun" do
      stored(run_hash(state: "waiting", step_state: "failed", reason: {"code" => "retry_backoff"}, extra: {"backoff" => backoff_wait}))

      run = recovery.tick("wr_1", actor: "sweep")

      expect(run).to be_a(Workspace::WorkflowRun)
      expect(progress.calls).to eq([[:start_retry, "build", backoff_wait, {cause: "backoff_ended", proven: false, budgeted: true}]])
      expect(store.runs["wr_1"]).not_to have_key("backoff")
      expect(change.calls).to eq([[:call, "wr_1", {nonblocking: true, actor: "sweep", cause: "tick"}]])
    end

    describe "a fan_out sibling's deferred move" do
      def grouped(until_at)
        run_hash(state: "waiting", step_state: "failed").tap do |hash|
          hash["definition"]["steps"] = [{"id" => "build", "group" => "checks", "produces" => []}, {"id" => "lint", "group" => "checks", "produces" => []}]
          hash["steps"]["build"].merge!("pending_move" => {"to" => "lint", "until" => until_at}, "reason" => {"code" => "retry_backoff"})
          hash["steps"]["lint"] = {"state" => "passed", "attempts" => [{"n" => 1}]}
        end
      end

      it "runs the group's join once the move's wait is over, starting nothing itself" do
        stored(grouped("2026-11-10T11:59:00Z"))

        expect(recovery.tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)

        expect(progress.calls).to eq([[:join, "checks"]])
        expect(dispatch.calls).to be_empty
      end

      it "runs the join for a group's move held by one sibling while another is joined to it" do
        hash = grouped("2026-11-10T11:59:00Z")
        hash["steps"]["build"]["pending_move"]["group"] = "checks"
        hash["steps"]["lint"] = {"state" => "failed", "attempts" => [{"n" => 1, "group_move" => {"group" => "checks", "joined" => true}}]}
        stored(hash)

        expect(recovery.tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)

        expect(progress.calls).to eq([[:join, "checks"]])
      end

      it "leaves the move alone while its wait lasts" do
        stored(grouped("2026-11-10T12:01:00Z"))

        expect(recovery.tick("wr_1", actor: "daemon")).to be_nil

        expect(progress.calls).to be_empty
      end
    end

    it "leaves a paused run's file unchanged, though its backoff is over" do
      paused = run_hash(state: "waiting", step_state: "failed", reason: {"code" => "retry_backoff"},
        extra: {"backoff" => backoff_wait, "paused" => {"since" => "2026-11-10T11:30:00Z", "by" => "person", "text" => nil}})
      stored(paused)
      before = Marshal.load(Marshal.dump(paused))

      expect(recovery.tick("wr_1", actor: "sweep")).to be_nil

      expect(store.runs["wr_1"]).to eq(before)
      expect(progress.calls).to be_empty
    end

    describe "with a continue line pending" do
      let(:mark) { {"pane" => "%3", "pid" => 41, "kind" => "claude", "step" => "build", "attempt" => 1, "since" => "2026-11-10T11:30:00Z"} }

      def pending_run = stored(run_hash(attempt: {"prompt_file" => "/b.1.md"}, extra: {"continue_pending" => mark}))

      def ticking(panes)
        described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, panes: panes, clock: -> { clock_at.first })
      end

      it "types the line once the pane proves idle, dropping the mark under the lock" do
        pending_run

        run = ticking(RecordingWorkflowPanes.new(turn_over: ["%3"], pids: {"%3" => 41})).tick("wr_1", actor: "daemon")

        expect(run).to be_a(Workspace::WorkflowRun)
        expect(store.runs["wr_1"]).not_to have_key("continue_pending")
        expect(dispatch.calls).to eq([[:type_continue, "wr_1", "%3", {workspace: "app", actor: "daemon", cause: "tick",
                                                                      text: "Continue step build. Your instructions are still in /b.1.md."}]])
        expect(change.events).to eq([["wr_1", "continue_pending_ended", {"step" => "build", "attempt" => 1, "pane" => "%3", "how" => "pane_idle"}]])
        expect(store.runs["wr_1"]["steps"]["build"]["attempts"].size).to eq(1)

        expect(ticking(RecordingWorkflowPanes.new(turn_over: ["%3"], pids: {"%3" => 41})).tick("wr_1", actor: "daemon")).to be_nil
        expect(dispatch.calls.size).to eq(1)
      end

      it "types a pane-free sibling's pending line into the run's pane, its mark kept under its own step" do
        hash = run_hash(attempt: {"prompt_file" => "/b.1.md"})
        hash["definition"]["steps"] = [{"id" => "build", "group" => "checks", "execution_mode" => "subagents", "produces" => []},
          {"id" => "lint", "group" => "checks", "execution_mode" => "subagents", "produces" => []}]
        hash["steps"]["build"]["continue_pending"] = mark
        hash["steps"]["lint"] = {"state" => "passed", "attempts" => [{"n" => 1}]}
        stored(hash)

        ticking(RecordingWorkflowPanes.new(turn_over: ["%3"], pids: {"%3" => 41})).tick("wr_1", actor: "daemon")

        expect(dispatch.calls.map { |each| each.first(3) }).to eq([[:type_continue, "wr_1", "%3"]])
        expect(store.runs["wr_1"]["steps"]["build"]).not_to have_key("continue_pending")
        expect(store.runs["wr_1"]["steps"]["build"]).not_to have_key("pane")
      end

      it "types nothing and keeps the mark while the pane is not yet proven idle" do
        pending_run

        expect(ticking(RecordingWorkflowPanes.new(idle: ["%3"], pids: {"%3" => 41})).tick("wr_1", actor: "daemon")).to be_nil

        expect(store.runs["wr_1"]["continue_pending"]).to eq(mark)
        expect(dispatch.calls).to be_empty
      end

      it "drops the mark with nothing typed when the pane's process is not the one marked" do
        pending_run

        ticking(RecordingWorkflowPanes.new(turn_over: ["%3"], pids: {"%3" => 99})).tick("wr_1", actor: "daemon")

        expect(store.runs["wr_1"]).not_to have_key("continue_pending")
        expect(dispatch.calls).to be_empty
        expect(change.events.last.last).to include("how" => "pane_replaced")
      end

      it "keeps the mark, typing nothing, when tmux names no pid for the pane" do
        pending_run

        expect(ticking(RecordingWorkflowPanes.new(turn_over: ["%3"], pids: {})).tick("wr_1", actor: "daemon")).to be_nil

        expect(store.runs["wr_1"]["continue_pending"]).to eq(mark)
        expect(dispatch.calls).to be_empty
        expect(change.events).to be_empty
      end

      it "drops a mark older than PARK_SECONDS as expired, typing nothing and reading no pane" do
        pending_run
        clock_at[0] = Time.iso8601(mark["since"]) + Workspace::WorkflowTransitions::PARK_SECONDS + 1
        counting = Class.new(RecordingWorkflowPanes) do
          def pid_reads = (@pid_reads ||= [])

          def pane_pid(workspace, pane)
            pid_reads << pane
            super
          end
        end
        panes = counting.new(turn_over: ["%3"], pids: {"%3" => 41})

        run = ticking(panes).tick("wr_1", actor: "daemon")

        expect(run).to be_a(Workspace::WorkflowRun)
        expect(store.runs["wr_1"]).not_to have_key("continue_pending")
        expect(dispatch.calls).to be_empty
        expect(panes.pid_reads).to be_empty
        expect(change.events).to eq([["wr_1", "continue_pending_ended", {"step" => "build", "attempt" => 1, "pane" => "%3", "how" => "expired"}]])
        expect(store.runs["wr_1"]["steps"]["build"]["attempts"].last).not_to include("ended_at")
      end

      it "types nothing for a paused run" do
        stored(run_hash(extra: {"continue_pending" => mark, "paused" => {"since" => "2026-11-10T11:40:00Z", "by" => "person"}}))

        expect(ticking(RecordingWorkflowPanes.new(turn_over: ["%3"], pids: {"%3" => 41})).tick("wr_1", actor: "daemon")).to be_nil

        expect(store.runs["wr_1"]["continue_pending"]).to eq(mark)
        expect(dispatch.calls).to be_empty
      end
    end

    it "hands the actor it was given to the change, whether the daemon's advance or the sweep" do
      stored(run_hash(state: "waiting", step_state: "failed", reason: {"code" => "retry_backoff"}, extra: {"backoff" => backoff_wait}))

      recovery.tick("wr_1", actor: "daemon")

      expect(change.calls).to eq([[:call, "wr_1", {nonblocking: true, actor: "daemon", cause: "tick"}]])
    end

    it "asks again for the lock a run waits on" do
      stored(run_hash(state: "waiting", reason: {"code" => "waiting_lock", "details" => {}}))

      recovery.tick("wr_1", actor: "sweep")

      expect(dispatch.calls).to eq([[:dispatch, "wr_1", {cause: "lock_ended", context: nil, budgeted: true, retry_of: nil}]])
      expect(change.deliveries).to eq([{"step" => "build"}])
    end

    it "decides a delivered round the sweep pressed and whose turn never ended, once the review timeout has passed since the press, with no sweep" do
      pressed = ->(at) { reviewing("delivery" => nil, "pane" => "%9", "sweep" => {"interrupt" => {"state" => "sent", "at" => at}, "run_interrupt" => {"state" => "sent", "at" => "2026-11-10T11:00:00Z"}}) }
      stored(pressed.call("2026-11-10T11:30:01Z"))

      expect(recovery.tick("wr_1", actor: "sweep")).to be_nil
      expect(evaluation.calls).to be_empty

      stored(pressed.call("2026-11-10T11:30:00Z"))
      recovery.tick("wr_1", actor: "sweep")

      expect(evaluation.calls.first).to eq([:review_ended, "build"])
      expect(event_types.first).to eq(["step_stalled", {"step" => "build", "attempt" => 1, "round" => 1, "pane" => "%9", "cause" => "interrupt_unanswered", "waited" => 1800}])
    end

    it "leaves a delivered round whose press is still pending (never confirmed) to its turn's end" do
      stored(reviewing("delivery" => nil, "pane" => "%9", "sweep" => {"interrupt" => {"state" => "pending", "at" => "2026-11-10T10:00:00Z"}}))

      expect(recovery.tick("wr_1", actor: "sweep")).to be_nil
      expect(evaluation.calls).to be_empty
    end

    it "asks again for the lock a review round waits on through the round's own start, never an author attempt" do
      stored(run_hash(state: "waiting", step_state: "reviewing", reason: {"code" => "waiting_lock", "details" => {"review_round" => 1}}))

      recovery.tick("wr_1", actor: "sweep")

      expect(progress.calls).to eq([[:restart_review, "build"]])
      expect(dispatch.calls).to be_empty
      expect(change.reviews).to eq([{"step" => "build"}])
    end

    it "turns a background hold that ran out into a turn_ended_incomplete stop" do
      hold = {"code" => "turn_ended_background", "since" => "2026-11-10T09:00:00Z", "seen_at" => "2026-11-10T10:00:00Z",
              "details" => {"step" => "build", "attempt" => 1, "missing" => ["out.md"], "tasks" => [{"id" => "t1"}], "other" => 1}}
      stored(run_hash(reason: hold))

      run = recovery.tick("wr_1", actor: "sweep")

      expect(run.reason).to eq("code" => "turn_ended_incomplete", "since" => "2026-11-10T12:00:00Z",
        "details" => {"step" => "build", "attempt" => 1, "missing" => ["out.md"], "background_tasks" => [{"id" => "t1"}]})
    end

    it "runs again a check that never reported back, the check outside the lock" do
      evaluation = RecordingEvaluation.new(store.runs, check: {"kind" => "status"})
      stored(run_hash(step_state: "checking", attempt: {"check" => {"started_at" => "2026-11-10T11:00:00Z"}}))

      run = described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, clock: -> { now }).tick("wr_1", actor: "sweep")

      expect(run.id).to eq("wr_1")
      expect(evaluation.calls).to eq([[:evaluate, "build"], [:finish_check, "wr_1", {"kind" => "status"}]])
    end

    it "judges again the end of a review round whose recompute never reported back, the recompute outside the lock" do
      round = {"round" => 1, "pane" => "%9", "recompute" => {"started_at" => "2026-11-10T11:00:00Z", "try" => 1}}
      stored(run_hash(step_state: "reviewing").tap { |hash| hash["steps"]["build"]["review"] = round })

      run = recovery.tick("wr_1", actor: "sweep")

      expect(run.id).to eq("wr_1")
      expect(evaluation.calls).to eq([[:review_ended, "build"], [:review_end, "wr_1", {"step" => "build"}]])
    end

    it "leaves a review round's recompute alone while it may still report back" do
      round = {"round" => 1, "pane" => "%9", "recompute" => {"started_at" => "2026-11-10T11:59:00Z", "try" => 1}}
      stored(run_hash(step_state: "reviewing").tap { |hash| hash["steps"]["build"]["review"] = round })

      expect(recovery.tick("wr_1", actor: "sweep")).to be_nil
      expect(evaluation.calls).to be_empty
    end

    it "follows up a review round the tick registered, outside the lock" do
      evaluation = RecordingEvaluation.new(store.runs, review: {"round" => 1})
      stored(run_hash(step_state: "checking", attempt: {"check" => {"started_at" => "2026-11-10T11:00:00Z"}}))

      described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, clock: -> { now }).tick("wr_1", actor: "sweep")

      expect(evaluation.calls).to eq([[:evaluate, "build"], [:review_round, "wr_1", {"round" => 1}]])
    end

    describe "a review round to be delivered again" do
      let(:holder) { {"pid" => 41, "started" => "Tue Nov 10 11:00:00 2026"} }

      it "delivers a lapsed round again once its holder is gone, counting one redelivery" do
        alive = []
        recovery = described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation,
          holder_alive: ->(found) { alive << found && false }, clock: -> { now })
        stored(reviewing("holder" => holder))

        run = recovery.tick("wr_1", actor: "sweep")

        expect(alive).to eq([holder])
        expect(progress.calls).to eq([[:redeliver_round, "build"]])
        expect(run.step("build").review).to include("delivery" => "delivering", "redeliveries" => 1)
        expect(change.reviews).to eq([{"step" => "build", "round" => 1}])
      end

      context "while the holder of a slow delivery lives" do
        let(:holder_alive) { ->(_found) { true } }

        it "leaves the round alone" do
          stored(reviewing("holder" => holder))

          expect(recovery.tick("wr_1", actor: "sweep")).to be_nil
          expect(progress.calls).to be_empty
        end
      end

      it "delivers a failed round again once its backoff is over, and not before" do
        failure = {"code" => "agent_not_ready", "message" => "not ready", "at" => "2026-11-10T11:59:30Z"}
        stored(reviewing("delivery" => "failed", "failure" => failure))

        expect(recovery.tick("wr_1", actor: "sweep")).to be_nil
        clock_at.replace([now + 30])
        recovery.tick("wr_1", actor: "sweep")

        expect(progress.calls).to eq([[:redeliver_round, "build"]])
      end

      it "stops the round review_incomplete once its redeliveries reach the definition's redeliver, saying why" do
        failure = {"code" => "agent_not_ready", "message" => "not ready", "at" => "2026-11-10T11:00:00Z"}
        stored(reviewing("delivery" => "failed", "failure" => failure, "redeliveries" => 2))

        recovery.tick("wr_1", actor: "sweep")

        decided = progress.calls.last
        expect(decided[0..1]).to eq([:decide_review, "build"])
        expect(decided[2]).to include(outcome: :incomplete, reviews: [])
        expect(decided[2][:problem]).to eq("the round could not be delivered: its delivery failed (agent_not_ready: not ready), and it was delivered again 2 times, its `redeliver` limit")
      end

      it "judges a round whose line may have been typed before the agent daemon went away, rather than delivering it again whole" do
        failure = {"code" => "connection_failed", "message" => "daemon gone", "at" => "2026-11-10T11:00:00Z"}
        stored(reviewing("delivery" => "failed", "failure" => failure, "kick_at" => "2026-11-10T10:59:59.000Z", "pane" => "%9"))

        recovery.tick("wr_1", actor: "sweep")

        expect(evaluation.calls.first).to eq([:review_ended, "build"])
        expect(progress.calls).to be_empty
      end

      it "judges a round whose line may have been typed even once its redeliveries are spent, so a finished review counts" do
        stored(reviewing("holder" => holder, "kick_at" => "2026-11-10T11:00:01.000Z", "redeliveries" => 2))

        described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation,
          holder_alive: ->(_found) { false }, clock: -> { now }).tick("wr_1", actor: "sweep")

        expect(evaluation.calls.first).to eq([:review_ended, "build"])
        expect(progress.calls).to be_empty
      end

      describe "with a reader of the review pane" do
        let(:typed_failure) { {"code" => "connection_failed", "message" => "daemon gone", "at" => "2026-11-10T11:00:00Z", "typed" => true} }

        def with_panes(panes)
          described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, panes: panes, clock: -> { now })
        end

        let(:recent_failure) { typed_failure.merge("at" => "2026-11-10T11:59:00Z") }

        it "waits while the review pane's turn is not proven over, so a reviewer still at work is neither judged nor typed into" do
          stored(reviewing("delivery" => "failed", "failure" => recent_failure, "kick_at" => "2026-11-10T11:58:59.000Z", "pane" => "%9"))

          expect(with_panes(RecordingWorkflowPanes.new).tick("wr_1", actor: "sweep")).to be_nil
          expect(evaluation.calls + progress.calls).to be_empty
        end

        it "judges a round whose review pane shows a shell: its agent exited" do
          stored(reviewing("delivery" => "failed", "failure" => recent_failure, "kick_at" => "2026-11-10T11:58:59.000Z", "pane" => "%9"))
          shell = {"kind" => "shell", "idle_seconds" => Workspace::WorkflowPanes::AGENT_GONE_AFTER}

          with_panes(RecordingWorkflowPanes.new(rows: {"%9" => shell})).tick("wr_1", actor: "sweep")

          expect(evaluation.calls.first).to eq([:review_ended, "build"])
        end

        it "judges the round anyway once its wait passed the delivery window, whatever the pane shows (one that could not be read; a prompt is never judged by a wait)" do
          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T10:59:59.000Z", "pane" => "%9"))

          with_panes(RecordingWorkflowPanes.new).tick("wr_1", actor: "sweep")

          expect(evaluation.calls.first).to eq([:review_ended, "build"])
        end

        def claude_row(state, **rest) = {"kind" => "claude", "state" => state, "idle_seconds" => 0}.merge(rest)

        it "waits for a reviewer at work past its review timeout for the sweep's press, and stops the round review_incomplete only at twice that timeout with no press" do
          busy = RecordingWorkflowPanes.new(rows: {"%9" => claude_row("working")})
          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T11:29:59.000Z", "started_at" => "2026-11-10T11:29:50.000Z", "pane" => "%9"))

          expect(with_panes(busy).tick("wr_1", actor: "sweep")).to be_nil
          expect(evaluation.calls + progress.calls).to be_empty

          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T10:59:59.000Z", "started_at" => "2026-11-10T10:59:50.000Z", "pane" => "%9"))
          with_panes(busy).tick("wr_1", actor: "sweep")

          expect(evaluation.calls).to be_empty
          decided = progress.calls.last
          expect(decided[0..1]).to eq([:decide_review, "build"])
          expect(decided[2]).to include(outcome: :incomplete, reviews: [])
          expect(decided[2][:problem]).to include("still at work at twice the round's review timeout", "no workflow sweep interrupted it")
          expect(decided[2][:problem]).to include("a resume starts a fresh round and closes this window, stopping any reviewer still at work there")
        end

        it "keeps waiting for a reviewer at work the sweep interrupted, whose turn's end decides the round" do
          busy = RecordingWorkflowPanes.new(rows: {"%9" => claude_row("working")})
          pressed = {"interrupt" => {"state" => "sent", "at" => "2026-11-10T11:59:00Z"}}
          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T10:59:59.000Z", "started_at" => "2026-11-10T10:59:50.000Z",
            "pane" => "%9", "sweep" => pressed))

          expect(with_panes(busy).tick("wr_1", actor: "sweep")).to be_nil
          expect(evaluation.calls + progress.calls).to be_empty
        end

        it "decides a round whose review pane the sweep pressed and that still works on its verdicts first (interrupt_unanswered)" do
          stored(reviewing("delivery" => nil, "pane" => "%9", "window" => "@4", "server_pid" => "100"))

          outcome = recovery.review_stalled("wr_1", actor: "sweep", step: "build", attempt: 1, round: 1, pane: "%9", cause: "interrupt_unanswered", data: {"waited" => 1300})

          expect(outcome).to eq(:evaluated)
          expect(evaluation.calls.first).to eq([:review_ended, "build"])
          expect(progress.calls).to be_empty
          expect(event_types.first).to eq(["step_stalled", {"step" => "build", "attempt" => 1, "round" => 1, "pane" => "%9", "cause" => "interrupt_unanswered", "waited" => 1300}])
        end

        it "decides a round whose review pane sat at a dialog on its verdicts, marking the round so no reviewer runs again (permission_wait)" do
          stored(reviewing("delivery" => nil, "pane" => "%9", "window" => "@4", "server_pid" => "100"))

          outcome = recovery.review_stalled("wr_1", actor: "sweep", step: "build", attempt: 1, round: 1, pane: "%9", cause: "permission_wait", data: {"waited" => 3700})

          expect(outcome).to eq(:evaluated)
          expect(evaluation.calls.first).to eq([:review_ended, "build"])
          expect(store.runs["wr_1"]["steps"]["build"]["review"].dig("sweep", "stalled")).to include("permission_wait")
          expect(Workspace::WorkflowTransitions.round_interrupted(store.runs["wr_1"]["steps"]["build"]["review"], clock_at.first)).to eq("permission_wait")
          expect(event_types.first).to eq(["step_stalled", {"step" => "build", "attempt" => 1, "round" => 1, "pane" => "%9", "cause" => "permission_wait", "waited" => 3700}])
        end

        it "judges a typed round the sweep pressed whose pane still works once the longer of stall and review timeout has passed since the press" do
          busy = RecordingWorkflowPanes.new(rows: {"%9" => claude_row("working")})
          definition = reviewing["definition"].merge("stall" => 600)
          round = {"delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T10:59:59.000Z", "started_at" => "2026-11-10T10:59:50.000Z", "pane" => "%9"}
          stored(reviewing(round.merge("sweep" => {"interrupt" => {"state" => "sent", "at" => "2026-11-10T11:30:01Z"}})).merge("definition" => definition))

          expect(with_panes(busy).tick("wr_1", actor: "sweep")).to be_nil
          expect(evaluation.calls + progress.calls).to be_empty

          stored(reviewing(round.merge("sweep" => {"interrupt" => {"state" => "sent", "at" => "2026-11-10T11:30:00Z"}})).merge("definition" => definition))
          with_panes(busy).tick("wr_1", actor: "sweep")

          expect(evaluation.calls.first).to eq([:review_ended, "build"])
          expect(progress.calls).to be_empty
          expect(event_types.first).to eq(["step_stalled", {"step" => "build", "attempt" => 1, "round" => 1, "pane" => "%9", "cause" => "interrupt_unanswered", "waited" => 1800}])
        end

        describe "when the verdicts read leave the round stopped for a person" do
          let(:evaluation) { RecordingEvaluation.new(store.runs, review_reason: {"code" => "review_incomplete"}) }

          it "answers :stopped for interrupt_unanswered" do
            stored(reviewing("delivery" => nil, "pane" => "%9", "window" => "@4", "server_pid" => "100"))

            outcome = recovery.review_stalled("wr_1", actor: "sweep", step: "build", attempt: 1, round: 1, pane: "%9", cause: "interrupt_unanswered", data: {"waited" => 1800})

            expect(outcome).to eq(:stopped)
            expect(evaluation.calls).to eq([[:review_ended, "build"]])
          end
        end

        describe "when a fan_out sibling is left stopped under its own step" do
          let(:evaluation) do
            Class.new(RecordingEvaluation) do
              def review_ended(run, ctx:)
                hash = Workspace::WorkflowRun.from_h(run).thawed
                @calls << [:review_ended, hash["current"]]
                hash["steps"][hash["current"]]["reason"] = {"code" => "review_incomplete"}
                Workspace::WorkflowRun.from_h(hash)
              end
            end.new(store.runs)
          end

          it "answers :stopped for interrupt_unanswered from the sibling's own reason slot" do
            hash = reviewing("delivery" => nil, "pane" => "%9", "window" => "@4", "server_pid" => "100")
            hash["definition"]["steps"][0]["group"] = "checks"
            stored(hash)

            outcome = recovery.review_stalled("wr_1", actor: "sweep", step: "build", attempt: 1, round: 1, pane: "%9", cause: "interrupt_unanswered", data: {"waited" => 1800})

            expect(outcome).to eq(:stopped)
          end
        end

        it "waits for an agent daemon that can't be reached until the review's timeout, then judges the round" do
          down = RecordingWorkflowPanes.new(no_daemon: true)
          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T11:50:00.000Z", "started_at" => "2026-11-10T11:49:50.000Z", "pane" => "%9"))

          expect(with_panes(down).tick("wr_1", actor: "sweep")).to be_nil

          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T11:29:59.000Z", "started_at" => "2026-11-10T11:29:50.000Z", "pane" => "%9"))
          with_panes(down).tick("wr_1", actor: "sweep")

          expect(evaluation.calls.first).to eq([:review_ended, "build"])
        end

        it "counts running sub-agents in an idle-looking pane as at work" do
          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T11:50:00.000Z", "started_at" => "2026-11-10T11:49:50.000Z", "pane" => "%9"))

          expect(with_panes(RecordingWorkflowPanes.new(rows: {"%9" => claude_row("idle", "subagents" => [{"id" => "a"}])})).tick("wr_1", actor: "sweep")).to be_nil
        end

        it "never judges a review pane waiting for an answer by a wait, however long" do
          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T09:00:00.000Z", "pane" => "%9"))

          expect(with_panes(RecordingWorkflowPanes.new(rows: {"%9" => claude_row("waiting")})).tick("wr_1", actor: "sweep")).to be_nil
          expect(evaluation.calls).to be_empty
        end

        it "judges a round with no daemon row for its pane once the short wait is over" do
          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T11:50:00.000Z", "pane" => "%9"))

          with_panes(RecordingWorkflowPanes.new).tick("wr_1", actor: "sweep")

          expect(evaluation.calls.first).to eq([:review_ended, "build"])
        end

        it "answers nil, having done nothing, while a failed round waits out its backoff" do
          stored(reviewing("delivery" => "failed", "failure" => {"code" => "agent_not_ready", "message" => "x", "at" => "2026-11-10T11:59:50Z"}))

          expect(with_panes(RecordingWorkflowPanes.new).tick("wr_1", actor: "sweep")).to be_nil
        end

        it "waits the definition's stall on top of the delivery window" do
          at = (now - Workspace::WorkflowTransitions::DELIVERY_WINDOW - 30).utc.iso8601
          given = reviewing("delivery" => "failed", "failure" => typed_failure.merge("at" => at), "kick_at" => at, "pane" => "%9")
          given["definition"]["stall"] = 60
          stored(given)

          expect(with_panes(RecordingWorkflowPanes.new).tick("wr_1", actor: "sweep")).to be_nil
        end

        it "judges the round once the review pane's turn is proven over, or the pane is gone" do
          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T10:59:59.000Z", "pane" => "%9"))
          with_panes(RecordingWorkflowPanes.new(turn_over: ["%9"])).tick("wr_1", actor: "sweep")
          stored(reviewing("delivery" => "failed", "failure" => typed_failure, "kick_at" => "2026-11-10T10:59:59.000Z", "pane" => "%9"))
          gone = RecordingWorkflowPanes.new(gone: ["%9"])
          with_panes(gone).tick("wr_1", actor: "sweep")

          expect(gone.gone_checks).to eq([["%9", "app"]])
          expect(evaluation.calls.map(&:first).count(:review_ended)).to eq(2)
          expect(progress.calls).to be_empty
        end

        it "delivers a round whose line may have been typed again in a new window once tmux says its server restarted, as the sweep's server_restarted does" do
          stored(reviewing("delivery" => "failed", "failure" => recent_failure, "kick_at" => "2026-11-10T11:58:59.000Z", "pane" => "%9", "panes" => ["%9"],
            "window" => "@4", "server_pid" => "100"))
          restarted = RecordingWorkflowPanes.new(restarted: ["%9"], rows: {"%9" => claude_row("working")})

          with_panes(restarted).tick("wr_1", actor: "sweep")

          expect(restarted.calls).to include([:review_pane_state, "app", "%9", "100"])
          expect(evaluation.calls.map(&:first)).not_to include(:review_ended)
          expect(progress.calls).to eq([[:redeliver_round, "build", {new_server: true}]])
          expect(store.runs["wr_1"]["steps"]["build"]["review"]).not_to include("pane", "window", "server_pid")
        end
      end

      it "delivers again whole a round whose line was not confirmed (not_delivered): only a failure.typed says it went out" do
        failure = {"code" => "not_delivered", "message" => "no confirmation", "at" => "2026-11-10T11:00:00Z"}
        stored(reviewing("delivery" => "failed", "failure" => failure, "kick_at" => "2026-11-10T10:59:59.000Z"))

        recovery.tick("wr_1", actor: "sweep")

        expect(progress.calls).to eq([[:redeliver_round, "build"]])
      end

      it "delivers again whole a round whose failure proves the line never went out, though it got as far as typing" do
        failure = {"code" => "pane_busy", "message" => "busy", "at" => "2026-11-10T11:00:00Z"}
        stored(reviewing("delivery" => "failed", "failure" => failure, "kick_at" => "2026-11-10T10:59:59.000Z"))

        recovery.tick("wr_1", actor: "sweep")

        expect(progress.calls).to eq([[:redeliver_round, "build"]])
      end

      it "stops a round whose failure no delivery again gets past at once" do
        failure = {"code" => "review_custom_socket", "message" => "own socket", "at" => "2026-11-10T11:00:00Z"}
        stored(reviewing("delivery" => "failed", "failure" => failure))

        recovery.tick("wr_1", actor: "sweep")

        expect(progress.calls.last[2][:problem]).to include("which delivering it again cannot get past")
      end
    end

    it "answers nil for a run nothing wakes" do
      stored

      expect(recovery.tick("wr_1", actor: "sweep")).to be_nil
      expect(progress.calls + dispatch.calls + evaluation.calls).to be_empty
    end

    context "when another process is changing the run" do
      let(:busy) { ["wr_1"] }

      it "answers nil" do
        stored(run_hash(state: "waiting", reason: {"code" => "waiting_lock", "details" => {}}))

        expect(recovery.tick("wr_1", actor: "sweep")).to be_nil
        expect(dispatch.calls).to be_empty
      end
    end
  end

  describe "#note_stall" do
    it "records a cause once for the attempt" do
      stored

      expect(recovery.note_stall("wr_1", actor: "sweep", step: "build", attempt: 1, cause: "pane_gone", data: {"pane" => "%3"})).to eq(:recorded)
      expect(recovery.note_stall("wr_1", actor: "sweep", step: "build", attempt: 1, cause: "pane_gone")).to eq(:repeat)

      expect(event_types).to eq([["step_stalled", {"step" => "build", "attempt" => 1, "cause" => "pane_gone", "pane" => "%3"}]])
      expect(store.runs["wr_1"]["sweep"]).to eq("step" => "build", "attempt" => 1, "stalled" => {"pane_gone" => "2026-11-10T12:00:00Z"}, "recovered" => {})
    end

    it "changes nothing once the run is on another attempt" do
      stored

      expect(recovery.note_stall("wr_1", actor: "sweep", step: "build", attempt: 2, cause: "pane_gone")).to eq(:moved_on)
      expect(change.events).to be_empty
    end

    context "when another process is changing the run" do
      let(:busy) { ["wr_1"] }

      it "answers :busy" do
        stored

        expect(recovery.note_stall("wr_1", actor: "sweep", step: "build", attempt: 1, cause: "pane_gone")).to eq(:busy)
      end
    end
  end

  describe "#note_recovery" do
    it "records the recovery only of a cause that was noted, and waits for the lock" do
      stored

      expect(recovery.note_recovery("wr_1", actor: "sweep", step: "build", attempt: 1, cause: "daemon_down", action: "daemon_respawned")).to eq(:repeat)
      recovery.note_stall("wr_1", actor: "sweep", step: "build", attempt: 1, cause: "daemon_down")
      expect(recovery.note_recovery("wr_1", actor: "sweep", step: "build", attempt: 1, cause: "daemon_down", action: "daemon_respawned")).to eq(:recorded)

      expect(event_types.last).to eq(["step_recovered", {"step" => "build", "attempt" => 1, "action" => "daemon_respawned", "cause" => "daemon_down"}])
      expect(change.calls.first).to eq([:call, "wr_1", {nonblocking: false, actor: "sweep", cause: "daemon_down"}])
    end
  end

  describe "#recover" do
    it "follows up a review round the recovered turn registered, outside the lock" do
      evaluation = RecordingEvaluation.new(store.runs, review: {"round" => 1})
      stored

      described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, clock: -> { now })
        .recover("wr_1", actor: "sweep", turn_over: {"step" => "build", "attempt" => 1}, cause: "idle_turn_over")

      expect(evaluation.calls).to eq([[:evaluate, "build"], [:review_round, "wr_1", {"round" => 1}]])
    end

    it "decides a turn that ended unseen and runs the check it registers" do
      evaluation = RecordingEvaluation.new(store.runs, check: {"kind" => "status"})
      stored

      outcome = described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, clock: -> { now })
        .recover("wr_1", actor: "sweep", turn_over: {"step" => "build", "attempt" => 1}, cause: "idle_turn_over")

      expect(outcome).to eq(:evaluated)
      expect(evaluation.calls).to eq([[:evaluate, "build"], [:finish_check, "wr_1", {"kind" => "status"}]])
      expect(event_types.map(&:first)).to eq(%w[step_stalled step_recovered])
    end

    it "fails a step past its timeout when the decision is a turn_ended_incomplete stop" do
      evaluation = RecordingEvaluation.new(store.runs, reason: {"code" => "turn_ended_incomplete", "details" => {}})
      stored

      outcome = described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, clock: -> { now })
        .recover("wr_1", actor: "sweep", turn_over: {"step" => "build", "attempt" => 1}, cause: "idle_turn_over", fail_if_incomplete: {"elapsed" => 900.4, "timeout" => 600})

      expect(outcome).to eq(:timed_out)
      expect(progress.calls).to eq([[:fail_step, "build", {"cause" => "timeout", "timeout" => 600, "elapsed" => 900, "code" => "step_timed_out", "code_source" => "engine"}]])
    end

    it "leaves a step that is no longer running alone" do
      stored(run_hash(step_state: "checking"))

      expect(recovery.recover("wr_1", actor: "sweep", turn_over: {"step" => "build", "attempt" => 1}, cause: "idle_turn_over")).to eq(:moved_on)
      expect(evaluation.calls).to be_empty
    end
  end

  describe "#review_stalled" do
    def delivered(round = {})
      reviewing({"delivery" => nil, "pane" => "%9", "window" => "@4", "server_pid" => "100"}.merge(round))
    end

    def stall(cause, **rest)
      recovery.review_stalled("wr_1", actor: "sweep", step: "build", attempt: 1, round: 1, pane: "%9", cause: cause, **rest)
    end

    it "decides a round whose review turn ended unseen as its turn's end would, writing step_stalled with the round" do
      stored(delivered)

      expect(stall("idle_turn_over", data: {"idle_for" => 1500})).to eq(:evaluated)
      expect(evaluation.calls).to eq([[:review_ended, "build"], [:review_end, "wr_1", {"step" => "build"}]])
      expect(event_types).to eq([["step_stalled", {"step" => "build", "attempt" => 1, "round" => 1, "pane" => "%9", "cause" => "idle_turn_over", "idle_for" => 1500}]])
    end

    it "reads the verdicts of a round whose review pane is gone or whose agent exited, as its turn's end would, so those written still count" do
      %w[pane_gone agent_gone].each do |cause|
        stored(delivered)

        expect(stall(cause)).to eq(:evaluated)
      end
      expect(evaluation.calls.map(&:first)).to eq(%i[review_ended review_end review_ended review_end])
      expect(progress.calls).to be_empty
    end

    it "delivers a round lost with a restarted tmux server again in a new window, counting it, and stops it once redeliver is spent" do
      stored(delivered)

      expect(stall("server_restarted")).to eq(:redelivered)
      expect(progress.calls).to eq([[:redeliver_round, "build", {new_server: true}]])
      expect(store.runs["wr_1"]["steps"]["build"]["review"]).not_to include("pane", "window", "server_pid")

      stored(delivered("redeliveries" => 2))
      expect(stall("server_restarted")).to eq(:stopped)
      expect(progress.calls.last[2][:problem]).to include("was restarted, and the round was delivered again 2 times")
    end

    describe "for a review pane whose turn failed on an API error" do
      it "reads the verdicts and advances the round when they are enough, writing step_stalled with the failure's start" do
        stored(delivered)

        expect(stall("turn_failed", data: {"since" => "2026-11-10T11:40:00Z"})).to eq(:evaluated)
        expect(evaluation.calls).to eq([[:review_ended, "build"], [:review_end, "wr_1", {"step" => "build"}]])
        expect(event_types).to eq([["step_stalled", {"step" => "build", "attempt" => 1, "round" => 1, "pane" => "%9", "cause" => "turn_failed", "since" => "2026-11-10T11:40:00Z"}]])
      end

      context "when the verdicts fall short" do
        let(:evaluation) { RecordingEvaluation.new(store.runs, review_reason: {"code" => "review_incomplete"}) }

        it "stops the round review_incomplete with its window kept" do
          stored(delivered)

          stall("turn_failed", data: {"since" => "2026-11-10T11:40:00Z"})

          expect(store.runs["wr_1"]["reason"]).to eq({"code" => "review_incomplete"})
          expect(store.runs["wr_1"]["steps"]["build"]["review"]).to include("pane" => "%9", "window" => "@4")
          expect(evaluation.calls).to eq([[:review_ended, "build"]])
          expect(progress.calls).to be_empty
        end
      end
    end

    it "changes nothing for a round that moved on: another round, another pane, still delivering, being judged, or stopped" do
      [delivered("round" => 2), delivered("pane" => "%8"), delivered("delivery" => "delivering"), delivered("recompute" => {"try" => 1}),
        delivered.merge("reason" => {"code" => "review_incomplete"})].each do |hash|
        stored(hash)
        expect(stall("pane_gone")).to eq(:moved_on)
      end
      expect(progress.calls).to be_empty
      expect(change.events).to be_empty
    end

    context "when another process is changing the run" do
      let(:busy) { ["wr_1"] }

      it "answers :busy" do
        stored(delivered)

        expect(stall("pane_gone")).to eq(:busy)
      end
    end
  end

  describe "#time_out" do
    it "fails a step held on turn_ended_incomplete with step_timed_out" do
      stored(run_hash(reason: {"code" => "turn_ended_incomplete", "details" => {}}))

      expect(recovery.time_out("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 600)).to eq(:timed_out)

      expect(progress.calls).to eq([[:fail_step, "build", {"cause" => "timeout", "timeout" => 600, "elapsed" => 700, "code" => "step_timed_out", "code_source" => "engine"}]])
      expect(event_types).to eq([
        ["step_stalled", {"step" => "build", "attempt" => 1, "cause" => "timed_out", "elapsed" => 700, "timeout" => 600}],
        ["step_recovered", {"step" => "build", "attempt" => 1, "action" => "failed", "cause" => "timed_out"}]
      ])
      stalled, recovered = event_types.map(&:last)
      expect(recovered["cause"]).to eq(stalled["cause"])
      expect(store.runs["wr_1"]["steps"]["build"]["state"]).to eq("failed")
    end

    context "when the step changed a file another step protects" do
      let(:changed) { {"cause" => "guard", "guard" => "protected_changed", "code" => "protected_changed", "code_source" => "engine", "paths" => ["acceptance.md"]} }
      let(:evaluation) { RecordingEvaluation.new(store.runs, protected_changed: changed) }

      it "fails the step with protected_changed, the timeout kept under replaced" do
        stored(run_hash(reason: {"code" => "turn_ended_incomplete", "details" => {}}))

        expect(recovery.time_out("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 600)).to eq(:timed_out)

        expect(progress.calls).to eq([[:fail_step, "build", changed.merge("replaced" => {"cause" => "timeout", "timeout" => 600, "elapsed" => 700, "code" => "step_timed_out", "code_source" => "engine"})]])
      end

      it "keeps permission_wait_timeout for a step past its permission wait, so the stop can't be accepted as a guard stop" do
        stored(run_hash)
        data = {"pane" => "%3", "since" => "2026-10-04T11:00:00Z", "waited" => 3700, "limit" => 3600}

        recovery.permission_wait_out("wr_1", actor: "sweep", step: "build", attempt: 1, data: data)

        expect(progress.calls).to eq([[:fail_step, "build", {"cause" => "permission_wait"}.merge(data).merge("code" => "permission_wait_timeout", "code_source" => "engine")]])
      end
    end
  end

  describe "#permission_wait_out" do
    let(:data) { {"pane" => "%3", "since" => "2026-10-04T11:00:00Z", "waited" => 3700, "limit" => 3600} }

    it "fails the running step with permission_wait_timeout and records a stall that opens no clock-cutting span" do
      stored(run_hash)

      expect(recovery.permission_wait_out("wr_1", actor: "sweep", step: "build", attempt: 1, data: data)).to eq(:timed_out)

      expect(progress.calls).to eq([[:fail_step, "build", {"cause" => "permission_wait"}.merge(data).merge("code" => "permission_wait_timeout", "code_source" => "engine")]])
      expect(event_types).to eq([
        ["step_stalled", {"step" => "build", "attempt" => 1, "cause" => "permission_wait"}.merge(data)],
        ["step_recovered", {"step" => "build", "attempt" => 1, "action" => "failed", "cause" => "permission_wait"}]
      ])
      expect(store.runs["wr_1"]["steps"]["build"]["attempts"].last).not_to have_key("stalls")
    end

    it "does nothing to a step that is held" do
      stored(run_hash(reason: {"code" => "turn_ended_incomplete", "details" => {}}))

      expect(recovery.permission_wait_out("wr_1", actor: "sweep", step: "build", attempt: 1, data: data)).to eq(:moved_on)
      expect(progress.calls).to be_empty
    end
  end

  describe "#note_hung_pane and #clear_hung_pane" do
    let(:mark) { "2026-11-10T11:30:00.000Z" }

    def note(attempt: 1, since: mark, unstuck_at: nil)
      recovery.note_hung_pane("wr_1", actor: "sweep", step: "build", attempt: attempt, pane: "%3", since: since, last_event_at: "2026-11-10T11:00:00.000Z", unstuck_at: unstuck_at)
    end

    def clear(unstuck_at, attempt: 1)
      recovery.clear_hung_pane("wr_1", actor: "sweep", step: "build", attempt: attempt, pane: "%3", unstuck_at: unstuck_at)
    end

    def hung = store.runs["wr_1"]["hung_panes"]

    it "records the hang and the attempt's stall once, opening no span that stops the step's clocks" do
      stored

      expect([note, note(since: "2026-11-10T11:45:00.000Z")]).to eq(%i[recorded repeat])

      expect(hung).to eq("%3" => {"since" => mark, "last_event_at" => "2026-11-10T11:00:00.000Z", "step" => "build", "attempt" => 1})
      expect(event_types).to eq([["step_stalled", {"step" => "build", "attempt" => 1, "cause" => "turn_stuck", "pane" => "%3", "since" => mark, "last_event_at" => "2026-11-10T11:00:00.000Z"}]])
      expect(Workspace::WorkflowTransitions.stall_spans(store.runs["wr_1"], "build")).to eq([])
    end

    it "does not wait for a busy run, and leaves a run that moved on alone" do
      stored
      expect(note(attempt: 2)).to eq(:moved_on)
      busy << "wr_1"
      expect(note).to eq(:busy)
      expect(hung).to be_nil
    end

    it "records nothing once the step no longer waits on the pane" do
      stored(run_hash(extra: {"paused" => {"since" => mark}}))
      expect(note).to eq(:moved_on)
      stored(run_hash(extra: {"parked" => {"pane" => "%9"}}))
      expect(note).to eq(:moved_on)

      expect(event_types).to be_empty
      expect(hung).to be_nil
    end

    it "removes the record only for proof later than it, and writes one step_recovered with the stall's mark" do
      stored
      note

      expect([clear(nil), clear(mark), clear("2026-11-10T11:50:00.000Z"), clear("2026-11-10T11:50:00.000Z")]).to eq(%i[repeat repeat recorded repeat])

      expect(store.runs["wr_1"]).not_to have_key("hung_panes")
      expect(store.runs["wr_1"]["sweep"]["recovered"].keys).to eq(["turn_stuck"])
      expect(event_types.last).to eq(["step_recovered", {"step" => "build", "attempt" => 1, "action" => "unstuck", "cause" => "turn_stuck", "pane" => "%3", "since" => mark}])
      expect(event_types.size).to eq(2)
    end

    it "writes step_recovered for an attempt with no stall of its own, marking nothing" do
      stored(run_hash(extra: {"hung_panes" => {"%3" => {"since" => mark}, "%9" => {"since" => mark}}}))

      expect(clear("2026-11-10T11:50:00.000Z")).to eq(:recorded)

      expect(hung.keys).to eq(["%9"])
      expect(event_types.map(&:first)).to eq(["step_recovered"])
      expect(store.runs["wr_1"]).not_to have_key("sweep")
    end

    it "opens the recovered stall again for a second hang, so that hang and its end are each written" do
      stored
      note
      clear("2026-11-10T11:50:00.000Z")

      expect(note(since: "2026-11-10T11:58:00.000Z", unstuck_at: "2026-11-10T11:50:00.000Z")).to eq(:recorded)
      expect(store.runs["wr_1"]["sweep"]).to include("stalled" => include("turn_stuck"), "recovered" => {})
      expect(clear("2026-11-10T11:59:00.000Z")).to eq(:recorded)

      expect(event_types.map(&:first)).to eq(%w[step_stalled step_recovered step_stalled step_recovered])
    end
  end

  describe "#tick on a step's undelivered line" do
    let(:dispatch) { RecordingDispatch.new(appends: true) }

    def with_panes(panes)
      described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, panes: panes, clock: -> { clock_at.first })
    end

    def pane(state, idle_seconds, **rest) = RecordingWorkflowPanes.new(rows: {"%3" => {"kind" => "claude", "state" => state, "idle_seconds" => idle_seconds, **rest}})

    it "types the line again once its retry is due and the pane is settled, as the sweep's redelivery does" do
      stored(undelivered)

      expect(with_panes(pane("idle", 10)).tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)

      build = store.runs["wr_1"]["steps"]["build"]
      expect(build["attempts"].first).to include("redelivered" => true)
      expect(build["redelivery_pending"]).to eq(1)
      expect(dispatch.calls).to eq([[:dispatch, "wr_1", {cause: "tick", context: nil, budgeted: false, retry_of: nil}]])
      expect(event_types).to eq([["step_stalled", {"step" => "build", "attempt" => 1, "cause" => "undelivered", "code" => "pane_busy", "retry" => 1, "of" => 2}]])
      expect(store.events).to eq([["wr_1", "step_recovered", {"step" => "build", "attempt" => 1, "action" => "redelivered", "actor" => "daemon", "cause" => "tick", "from_state" => nil, "to_state" => nil}]])
    end

    it "types the line again after an unconfirmed clear on a settled pane, and nothing on a working one" do
      clock_at.replace([Time.utc(2026, 11, 10, 11, 1, 5)])
      stored(undelivered("clear_not_confirmed"))

      expect(with_panes(pane("working", 30)).tick("wr_1", actor: "daemon")).to be_nil
      expect(dispatch.calls).to be_empty

      expect(with_panes(pane("idle", 10)).tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)
      expect(dispatch.calls.size).to eq(1)
      expect(store.runs["wr_1"]["steps"]["build"]["attempts"].first).to include("redelivered" => true)
    end

    it "leaves nothing for a sweep that comes after it to type again" do
      stored(undelivered)
      with_panes(pane("idle", 10)).tick("wr_1", actor: "daemon")

      expect(recovery.redeliver("wr_1", actor: "sweep", step: "build", attempt: 1)).to eq(:moved_on)
      expect(dispatch.calls.size).to eq(1)
    end

    it "types nothing and spends no retry while the pane is at work or idle only a moment" do
      stored(undelivered)

      expect(with_panes(pane("working", 30)).tick("wr_1", actor: "daemon")).to be_nil
      expect(with_panes(pane("idle", 2)).tick("wr_1", actor: "daemon")).to be_nil
      expect(dispatch.calls).to be_empty
      expect(store.runs["wr_1"]["steps"]["build"]["attempts"].first).not_to have_key("redelivered")
    end

    it "spends no retry on a pane whose turn is marked as hung, and goes on once the mark clears" do
      stored(undelivered)

      expect(with_panes(pane("idle", 10, "turn_stuck" => true)).tick("wr_1", actor: "daemon")).to be_nil
      expect(dispatch.calls).to be_empty
      expect(store.runs["wr_1"]["steps"]["build"]["attempts"].first).not_to have_key("redelivered")

      expect(with_panes(pane("idle", 10, "turn_stuck" => false)).tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)
      expect(dispatch.calls.size).to eq(1)
    end

    it "spends no retry on a pane whose recorded hang a restarted daemon can't speak for, and goes on once it has proof" do
      stored(undelivered.merge("hung_panes" => {"%3" => {"since" => "2026-11-10T11:30:00.000Z", "step" => "build", "attempt" => 1}}))

      expect(with_panes(pane("idle", 10, "turn_stuck" => false, "unstuck_at" => nil)).tick("wr_1", actor: "daemon")).to be_nil
      expect(with_panes(pane("idle", 10, "unstuck_at" => "2026-11-10T11:29:59.000Z")).tick("wr_1", actor: "daemon")).to be_nil
      expect(dispatch.calls).to be_empty
      expect(store.runs["wr_1"]["steps"]["build"]["attempts"].first).not_to have_key("redelivered")

      expect(with_panes(pane("idle", 10, "unstuck_at" => "2026-11-10T11:59:00.000Z")).tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)
      expect(dispatch.calls.size).to eq(1)
    end

    it "reads the pane the refused line names, not the run's, for the hang and the settled row" do
      hash = undelivered.merge("hung_panes" => {"%4" => {"since" => "2026-11-10T11:30:00.000Z"}})
      hash["reason"]["details"]["pane"] = "%4"
      stored(hash)
      settled = {"kind" => "claude", "state" => "idle", "idle_seconds" => 10}
      rows = {"%3" => {"kind" => "claude", "state" => "working", "idle_seconds" => 0}, "%4" => settled}

      expect(with_panes(RecordingWorkflowPanes.new(rows: rows)).tick("wr_1", actor: "daemon")).to be_nil
      rows["%4"] = settled.merge("unstuck_at" => "2026-11-10T11:59:00.000Z")
      expect(with_panes(RecordingWorkflowPanes.new(rows: rows)).tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)
    end

    it "is not held back by a hang recorded in another pane" do
      stored(undelivered.merge("hung_panes" => {"%9" => {"since" => "2026-11-10T11:30:00.000Z"}}))

      expect(with_panes(pane("idle", 10)).tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)
    end

    it "types nothing before the retry is due or with no reader of the pane" do
      stored(undelivered)

      clock_at.replace([Time.utc(2026, 11, 10, 11, 0, 15)])
      expect(with_panes(pane("idle", 10)).tick("wr_1", actor: "daemon")).to be_nil
      clock_at.replace([now])
      expect(recovery.tick("wr_1", actor: "daemon")).to be_nil
      expect(dispatch.calls).to be_empty
    end
  end

  describe "#tick on a finished step held for background work" do
    around do |example|
      Dir.mktmpdir("wf-remind") do |dir|
        @dir = dir
        example.run
      end
    end

    let(:seen) { (now - 300).iso8601 }
    let(:idle_row) { {"kind" => "claude", "state" => "idle", "idle_seconds" => 300} }
    let(:target) { {pane: "%3", steps: [{step: "build", attempt: 1, seen_at: seen}]} }
    let(:file) { File.join(@dir, "build.md") }

    def held_reason = {"code" => "turn_ended_background", "since" => seen, "seen_at" => seen, "reported_done" => true, "details" => {"missing" => [], "stale" => []}}

    def held(extra = {})
      File.write(file, "done\n")
      File.utime(now, now, file)
      hash = run_hash(state: "waiting", reason: held_reason, extra: {"artifacts_dir" => @dir}.merge(extra))
      hash["definition"]["produces_check"] = "strict"
      hash["definition"]["steps"].first["produces"] = ["build.md"]
      stored(hash)
    end

    def panes(**overrides)
      RecordingWorkflowPanes.new(runs_on: {"%3" => "wr_1"}, rows: {"%3" => idle_row}, turn_over: ["%3"], **overrides)
    end

    def tick(panes = self.panes, change: self.change)
      described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, panes: panes, clock: -> { clock_at.first })
        .tick("wr_1", actor: "daemon")
    end

    def reminder(step = "build") = store.runs["wr_1"]["steps"][step]["attempts"].last["background_reminder"]

    it "claims the message on the attempt, then has it typed, once" do
      held

      expect(tick).to be_a(Workspace::WorkflowRun)

      expect(reminder).to eq("count" => 1, "at" => now.iso8601)
      expect(dispatch.calls).to eq([[:type_reminder, "wr_1", target, {at: now.iso8601, actor: "daemon", cause: "tick"}]])
      expect(change.events).to be_empty
      expect(tick).to be_nil
      expect(dispatch.calls.size).to eq(1)
    end

    def expect_tried(panes = self.panes)
      expect(tick(panes)).to be_a(Workspace::WorkflowRun)
      expect(reminder).to eq("tried_at" => now.iso8601)
      expect(dispatch.calls).to be_empty
      expect(change.events).to be_empty
      expect(store.events).to be_empty
    end

    it "only notes the try when the pane is bound to another run, or to none" do
      held
      expect_tried(panes(runs_on: {"%3" => "wr_9"}))
      held
      expect_tried(panes(runs_on: {}))
    end

    it "only notes the try when the pane has no row" do
      held
      expect_tried(panes(rows: {}))
    end

    it "only notes the try when the daemon marks the turn as hung" do
      held
      expect_tried(panes(rows: {"%3" => idle_row.merge("turn_stuck" => true)}))
    end

    it "only notes the try when the run's own record of a hang still stands, and types once the daemon has proof" do
      hung = {"hung_panes" => {"%3" => {"since" => "2026-11-10T11:30:00.000Z"}}}
      held(hung)
      expect_tried

      held(hung)
      tick(panes(rows: {"%3" => idle_row.merge("unstuck_at" => "2026-11-10T11:40:00.000Z")}))
      expect(dispatch.calls.map(&:first)).to eq([:type_reminder])
    end

    it "only notes the try when the turn is not proven over" do
      held
      expect_tried(panes(turn_over: []))
    end

    describe "the age of the pane's last turn end" do
      def row(**fields) = panes(rows: {"%3" => idle_row.merge(fields.transform_keys(&:to_s))})

      def ago(seconds) = (now - seconds).iso8601(3)

      def expect_typed(panes)
        tick(panes)
        expect(reminder).to include("count" => 1)
        expect(dispatch.calls.map(&:first)).to eq([:type_reminder])
      end

      before { held }

      it "only notes the try while a Stop is less than REMIND_SETTLE old" do
        expect(Workspace::WorkflowTransitions::REMIND_SETTLE).to eq(60)
        expect_tried(row(main_turn_over_since: ago(59.9)))
      end

      it "types once it is that old, though it is newer than the hold's seen_at and the screen moved since" do
        expect_typed(row(main_turn_over_since: ago(60), last_event_at: ago(1), idle_seconds: 0))
      end

      it "goes by the last hook event when the row has no Stop" do
        expect_tried(row(main_turn_over_since: nil, last_event_at: ago(59)))
        held
        expect_typed(row(main_turn_over_since: nil, last_event_at: ago(60)))
      end

      it "goes by the quiet screen when a restarted daemon has had no event" do
        expect_tried(row(main_turn_over_since: nil, last_event_at: nil, idle_seconds: 59))
        held
        expect_typed(row(main_turn_over_since: nil, last_event_at: nil, idle_seconds: 60))
      end

      it "only notes the try when the time can't be read" do
        expect_tried(row(main_turn_over_since: "yesterday"))
      end
    end

    it "only notes the try when a file is gone, empty or older than the attempt" do
      held
      File.delete(file)
      expect_tried
      held
      File.write(file, "")
      expect_tried
      held
      File.utime(now - 7200, now - 7200, file)
      expect_tried
    end

    it "only notes the try when reading the pane raises" do
      raising = Class.new(RecordingWorkflowPanes) { def bound_on(_pane) = raise(Workspace::Error, "no tmux") }
      held
      expect_tried(raising.new)
    end

    it "asks again a minute after a try, keeping the last refusal's code until the message is claimed" do
      held
      store.runs["wr_1"]["steps"]["build"]["attempts"].last["background_reminder"] = {"count" => 0, "at" => "t", "tried_at" => (now - 60).iso8601, "refused" => "pane_busy"}
      tick(panes(turn_over: []))
      expect(reminder).to include("count" => 0, "tried_at" => now.iso8601, "refused" => "pane_busy")

      clock_at[0] = now + 59
      expect(tick).to be_nil
      clock_at[0] = now + 60
      expect(tick).not_to be_nil
      expect(reminder).to eq("count" => 1, "at" => (now + 60).iso8601, "tried_at" => now.iso8601)
      expect(dispatch.calls.size).to eq(1)
    end

    it "does nothing when the hold changed between the read and the lock" do
      changing = Class.new(RecordingWorkflowPanes) do
        attr_accessor :on_read

        def main_turn_over?(workspace, pane)
          on_read.call
          super
        end
      end
      given = changing.new(runs_on: {"%3" => "wr_1"}, rows: {"%3" => idle_row}, turn_over: ["%3"])
      # A later turn end, held long enough to be due a message of its own.
      given.on_read = -> { store.runs["wr_1"]["reason"]["seen_at"] = (now - 301).iso8601 }
      held

      expect(tick(given)).to be_nil

      expect(reminder).to be_nil
      expect(dispatch.calls).to be_empty
    end

    it "types nothing when another process is changing the run" do
      held

      expect(tick(change: RecordingRunChange.new(store.runs, busy: ["wr_1"]))).to be_nil

      expect(reminder).to be_nil
      expect(dispatch.calls).to be_empty
    end

    it "asks no pane and types nothing while it holds the run's lock" do
      held
      locked = [false]
      during = []
      locking = Class.new(RecordingRunChange) do
        define_method(:call) do |run_id, **options, &block|
          super(run_id, **options) do |run, ctx|
            locked[0] = true
            block.call(run, ctx)
          ensure
            locked[0] = false
          end
        end
      end
      watched_panes = Class.new(RecordingWorkflowPanes) do
        %i[bound_on pane_row main_turn_over? type_if_idle kick pane_pid idle? pane_of run_on step_on].each do |name|
          define_method(name) do |*args, **options|
            during << [name, locked[0]]
            super(*args, **options)
          end
        end
      end
      watched_dispatch = Class.new(RecordingDispatch) do
        define_method(:type_reminder) do |*args, **options|
          during << [:type_reminder, locked[0]]
          super(*args, **options)
        end
      end
      given = watched_panes.new(runs_on: {"%3" => "wr_1"}, rows: {"%3" => idle_row}, turn_over: ["%3"])

      described_class.new(change: locking.new(store.runs), store: store, dispatch: watched_dispatch.new, progress: progress, evaluation: evaluation,
        panes: given, clock: -> { now }).tick("wr_1", actor: "daemon")

      expect(during.map(&:first)).to include(:bound_on, :pane_row, :main_turn_over?, :type_reminder)
      expect(during.map(&:last)).to all(be(false))
    end

    describe "with fan_out siblings" do
      def siblings(build: {}, lint: {}, current: "lint")
        hash = held("current" => current, "reason" => nil)
        hash["definition"]["steps"] = %w[build lint].map { |id| {"id" => id, "group" => "checks", "produces" => []} }
        hash["steps"] = {"build" => build, "lint" => lint}.to_h do |id, own|
          [id, {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-11-10T11:00:00Z"}], "reason" => held_reason}.merge(own)]
        end
        hash
      end

      it "acts once for siblings that share the pane, on both attempts" do
        siblings

        tick

        expect(dispatch.calls.size).to eq(1)
        expect(dispatch.calls.first[2]).to eq(pane: "%3", steps: %w[build lint].map { |id| {step: id, attempt: 1, seen_at: seen} })
        expect([reminder("build"), reminder("lint")]).to all(eq("count" => 1, "at" => now.iso8601))
      end

      it "notes one shared try on both attempts" do
        siblings

        tick(panes(turn_over: []))

        expect(change.calls.size).to eq(2)
        expect([reminder("build"), reminder("lint")]).to all(eq("tried_at" => now.iso8601))
      end

      it "leaves the cursor on the step it was on when another sibling is sent its message" do
        siblings(build: {"pane" => "%4"}, lint: {"state" => "checking", "reason" => nil, "attempts" => [{"n" => 1, "check" => {"started_at" => now.iso8601}}]})

        run = tick(panes(runs_on: {"%4" => "wr_1"}, rows: {"%4" => idle_row}, turn_over: ["%4"]))

        expect(dispatch.calls.map { |call| call[2][:steps].map { |each| each[:step] } }).to eq([["build"]])
        expect([run.current, store.runs["wr_1"]["current"]]).to eq(%w[lint lint])
      end
    end
  end

  describe "#redeliver" do
    let(:dispatch) { RecordingDispatch.new(appends: true) }

    it "marks the failed attempt redelivered, starts a new one outside the budget and records the recovery" do
      stored(undelivered)

      expect(recovery.redeliver("wr_1", actor: "sweep", step: "build", attempt: 1)).to eq(:redelivered)

      build = store.runs["wr_1"]["steps"]["build"]
      expect(build["attempts"].first).to include("redelivered" => true)
      expect(build["redelivery_pending"]).to eq(1)
      expect(dispatch.calls).to eq([[:dispatch, "wr_1", {cause: "redelivery", context: nil, budgeted: false, retry_of: nil}]])
      expect(event_types).to eq([["step_stalled", {"step" => "build", "attempt" => 1, "cause" => "undelivered", "code" => "pane_busy", "retry" => 1, "of" => 2}]])
      expect(store.events).to eq([["wr_1", "step_recovered", {"step" => "build", "attempt" => 1, "action" => "redelivered", "actor" => "sweep", "cause" => "redelivery", "from_state" => nil, "to_state" => nil}]])
    end

    context "when the line was refused again" do
      let(:dispatch) { RecordingDispatch.new }

      it "answers :not_delivered and records no recovery" do
        stored(undelivered)

        expect(recovery.redeliver("wr_1", actor: "sweep", step: "build", attempt: 1)).to eq(:not_delivered)
        expect(store.events).to be_empty
      end
    end

    it "does nothing before the retry is due" do
      clock_at.replace([Time.utc(2026, 11, 10, 11, 0, 15)])
      stored(undelivered)

      expect(recovery.redeliver("wr_1", actor: "sweep", step: "build", attempt: 1)).to eq(:moved_on)
      expect(dispatch.calls).to be_empty
    end

    context "when another process is changing the run" do
      let(:busy) { ["wr_1"] }

      it "answers :busy" do
        stored(undelivered)

        expect(recovery.redeliver("wr_1", actor: "sweep", step: "build", attempt: 1)).to eq(:busy)
      end
    end
  end

  describe "#retry_backoff" do
    it "starts a retry whose wait is over" do
      stored(run_hash(state: "waiting", step_state: "failed", reason: {"code" => "retry_backoff"}, extra: {"backoff" => backoff_wait}))

      expect(recovery.retry_backoff("wr_1", actor: "sweep", step: "build", attempt: 1)).to eq(:retried)
      expect(progress.calls.map(&:first)).to eq([:start_retry])
    end

    it "answers :held when the retry is held on the token budget" do
      stored(run_hash(state: "waiting", step_state: "failed", reason: {"code" => "retry_backoff"}, extra: {"backoff" => backoff_wait, "budget_hold" => {"to" => "build"}}))

      expect(recovery.retry_backoff("wr_1", actor: "sweep", step: "build", attempt: 1)).to eq(:held)
    end

    it "leaves a wait that is not over" do
      stored(run_hash(state: "waiting", step_state: "failed", reason: {"code" => "retry_backoff"}, extra: {"backoff" => backoff_wait(until_at: "2026-11-10T12:05:00Z")}))

      expect(recovery.retry_backoff("wr_1", actor: "sweep", step: "build", attempt: 1)).to eq(:moved_on)
      expect(progress.calls).to be_empty
    end
  end

  describe "#claim_interrupt and #interrupt_sent" do
    it "claims the interrupt once and records it sent" do
      stored

      outcome = recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 600)
      expect(outcome).to eq([:claimed, "2026-11-10T12:00:00Z"])
      expect(recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 600)).to eq(:repeat)

      expect(recovery.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: outcome.last, sent: true)).to eq(:recorded)
      expect(store.runs["wr_1"]["sweep"]["interrupt"]).to eq("state" => "sent", "at" => "2026-11-10T12:00:00Z")
      expect(event_types.map(&:first)).to eq(%w[step_stalled step_recovered])
    end

    describe "for a hung turn" do
      let(:details) { {"pane" => "%3", "since" => "2026-11-10T11:30:00.000Z", "last_event_at" => "2026-11-10T11:00:00.000Z"} }

      def claim(cause: "turn_stuck", **options)
        recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, cause: cause, details: details, **options)
      end

      def confirm(claim_at, sent)
        recovery.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: claim_at, sent: sent, record: false, cause: "turn_stuck")
      end

      def mark = store.runs["wr_1"].dig("sweep", "turn_interrupt")

      it "is spent as soon as it is claimed, however long ago, and the press ends no stall" do
        stored
        outcome = claim
        expect(outcome).to eq([:claimed, "2026-11-10T12:00:00Z"])
        expect(mark).to include("state" => "sent")

        clock_at.replace([Time.utc(2026, 11, 10, 14, 0, 0)])
        expect(claim).to eq(:repeat)
        expect(confirm(outcome.last, true)).to eq(:recorded)

        expect(mark).to include("state" => "sent")
        expect(event_types).to eq([["step_stalled", {"step" => "build", "attempt" => 1, "cause" => "turn_stuck"}.merge(details)]])
      end

      it "is given back when nothing was pressed" do
        stored
        expect(confirm(claim.last, false)).to eq(:released)

        expect(mark).to be_nil
        expect(claim.first).to eq(:claimed)
      end

      it "writes no second step_stalled for a hang that is on the record" do
        stored
        recovery.note_hung_pane("wr_1", actor: "sweep", step: "build", attempt: 1, pane: "%3", since: details["since"])
        claim

        expect(event_types.map(&:first)).to eq(["step_stalled"])
      end

      %w[timed_out run_timed_out budget_spent].each do |other|
        it "is refused while a #{other} interrupt stands, and stands for one" do
          stored
          _, at = claim(cause: other)
          expect(claim).to eq(:repeat)
          recovery.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: at, sent: false, cause: other)

          expect(claim.first).to eq(:claimed)
          expect(claim(cause: other, budget: {tokens: 1, used: 2, allowance: 3})).to eq(:repeat)
          expect(store.runs["wr_1"]["steps"]["build"]["attempts"].last).not_to have_key("budget_interrupt")
        end
      end

      it "is refused by a limit's claim no sweep confirmed, however old, though the limit itself may take that over" do
        stored
        claim(cause: "timed_out")
        clock_at.replace([Time.utc(2026, 11, 10, 14, 0, 0)])

        expect(claim).to eq(:repeat)
        expect(claim(cause: "timed_out").first).to eq(:claimed)
      end

      describe "in the pane a parked step waits on" do
        let(:bound) { {"wr_1" => {"build" => "%9"}} }
        let(:runs_on) { {"%9" => "wr_1"} }
        let(:recovery) do
          described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation,
            panes: RecordingWorkflowPanes.new(bound: bound, runs_on: runs_on), clock: -> { clock_at.first })
        end

        before { stored(run_hash(extra: {"parked" => {"pane" => "%9"}})) }

        it "is taken only when asked for a step that is not running, and only for that pane" do
          expect(claim).to eq(:moved_on)
          expect(claim(running: false, pane: "%3")).to eq(:moved_on)
          expect(claim(running: false, pane: "%9").first).to eq(:claimed)
        end

        it "is refused when the pane is bound to another step, to another run or to none" do
          bound["wr_1"] = {"verify" => "%9"}
          expect(claim(running: false, pane: "%9")).to eq(:moved_on)

          bound["wr_1"] = {"build" => "%9"}
          runs_on["%9"] = "wr_2"
          expect(claim(running: false, pane: "%9")).to eq(:moved_on)
          runs_on.clear
          expect(claim(running: false, pane: "%9")).to eq(:moved_on)
          expect(mark).to be_nil
        end
      end
    end

    it "keeps the run's own cause apart from the step's" do
      stored
      step_claim = recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 600)
      run_claim = recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 650, cause: "run_timed_out")
      expect(run_claim.first).to eq(:claimed)
      expect(recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 650, cause: "run_timed_out")).to eq(:repeat)

      expect(recovery.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: run_claim.last, sent: true, cause: "run_timed_out")).to eq(:recorded)
      marks = store.runs["wr_1"]["sweep"]
      expect(marks["run_interrupt"]["state"]).to eq("sent")
      expect(marks["interrupt"]["state"]).to eq("pending")
      expect(marks["stalled"].keys).to eq(%w[timed_out run_timed_out])
      expect(marks["recovered"].keys).to eq(%w[run_timed_out])
      expect(step_claim.first).to eq(:claimed)
    end

    it "keeps the budget's cause on its own mark, with the usage in step_stalled and no clock pause" do
      stored
      step_claim = recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 600)
      run_claim = recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 650, cause: "run_timed_out")
      details = {"used" => 5200, "allowance" => 5000, "live" => true}
      budget_claim = recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 0, timeout: 0, cause: "budget_spent", details: details)
      expect([step_claim.first, run_claim.first, budget_claim.first]).to eq(%i[claimed claimed claimed])
      expect(recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 0, timeout: 0, cause: "budget_spent", details: details)).to eq(:repeat)

      expect(recovery.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: budget_claim.last, sent: true, cause: "budget_spent")).to eq(:recorded)
      marks = store.runs["wr_1"]["sweep"]
      expect(marks["budget_interrupt"]["state"]).to eq("sent")
      expect(marks["interrupt"]["state"]).to eq("pending")
      expect(marks["run_interrupt"]["state"]).to eq("pending")
      expect(marks["recovered"].keys).to eq(%w[budget_spent])
      expect(store.runs["wr_1"]["steps"]["build"]["attempts"].last).not_to have_key("stalls")
      stalled = event_types.find { |type, data| type == "step_stalled" && data["cause"] == "budget_spent" }
      expect(stalled.last).to include("used" => 5200, "allowance" => 5000, "live" => true)
      expect(stalled.last).not_to include("elapsed", "timeout")
    end

    describe "the budget_interrupt record" do
      let(:budget) { {tokens: 5200, used: 5200, allowance: 5000} }
      let(:details) { {"used" => 5200, "allowance" => 5000, "live" => true} }

      def last_attempt = store.runs["wr_1"]["steps"]["build"]["attempts"].last

      it "is written on the attempt in the claim's own change, and kept when the keys were pressed" do
        stored
        _, at = recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 0, timeout: 0, cause: "budget_spent", details: details, budget: budget)

        expect(last_attempt["budget_interrupt"]).to eq("tokens" => 5200, "used" => 5200, "allowance" => 5000, "at" => at)
        recovery.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: at, sent: true, cause: "budget_spent")
        expect(last_attempt["budget_interrupt"]).to eq("tokens" => 5200, "used" => 5200, "allowance" => 5000, "at" => at)
      end

      it "is dropped when the claim is given back" do
        stored
        _, at = recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 0, timeout: 0, cause: "budget_spent", details: details, budget: budget)

        expect(recovery.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: at, sent: false, cause: "budget_spent")).to eq(:released)
        expect(last_attempt).not_to have_key("budget_interrupt")
      end

      it "is not written by a timeout's claim, or a budget claim without figures" do
        stored
        recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 600, budget: budget)
        recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 650, cause: "run_timed_out", budget: budget)
        recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 0, timeout: 0, cause: "budget_spent", details: details)

        expect(last_attempt).not_to have_key("budget_interrupt")
      end
    end

    it "lets a later sweep take over a pending claim past its hold" do
      stored
      recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 600)
      clock_at.replace([now + described_class::INTERRUPT_CLAIM_SECONDS + 1])

      expect(recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 761, timeout: 600)).to eq([:claimed, "2026-11-10T12:01:01Z"])
    end

    it "gives a claim back when the keys were not pressed, and leaves one taken over" do
      stored
      _, at = recovery.claim_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, elapsed: 700, timeout: 600)

      expect(recovery.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: "2026-11-10T11:00:00Z", sent: true)).to eq(:taken_over)
      expect(recovery.interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, claim_at: at, sent: false)).to eq(:released)
      expect(store.runs["wr_1"]["sweep"]).not_to have_key("interrupt")
    end
  end

  describe "#claim_round_interrupt and #round_interrupt_sent" do
    def delivered(round = {})
      reviewing({"delivery" => nil, "pane" => "%9", "window" => "@4", "server_pid" => "100"}.merge(round))
    end

    def claim(cause = "review_timed_out", **rest)
      recovery.claim_round_interrupt("wr_1", actor: "sweep", step: "build", attempt: 1, round: 1, pane: "%9", elapsed: 1801, timeout: 1800, cause: cause, **rest)
    end

    def confirm(at, sent: true, cause: "review_timed_out")
      recovery.round_interrupt_sent("wr_1", actor: "sweep", step: "build", attempt: 1, round: 1, pane: "%9", claim_at: at, sent: sent, cause: cause)
    end

    def round_marks = store.runs["wr_1"]["steps"]["build"]["review"]["sweep"]

    it "claims once on the round itself, records it sent, and writes step_stalled and step_recovered with the round" do
      stored(delivered)

      outcome = claim
      expect(outcome).to eq([:claimed, "2026-11-10T12:00:00Z"])
      expect(claim).to eq(:repeat)
      expect(confirm(outcome.last)).to eq(:recorded)

      expect(round_marks["interrupt"]).to eq("state" => "sent", "at" => "2026-11-10T12:00:00Z")
      expect(store.runs["wr_1"]).not_to have_key("sweep")
      expect(event_types).to eq([
        ["step_stalled", {"step" => "build", "attempt" => 1, "round" => 1, "pane" => "%9", "cause" => "review_timed_out", "elapsed" => 1801, "timeout" => 1800}],
        ["step_recovered", {"step" => "build", "attempt" => 1, "round" => 1, "pane" => "%9", "action" => "interrupted", "cause" => "review_timed_out"}]
      ])
    end

    it "keeps the round's cause and the run's apart, and never reads the reviewed attempt's own marks as the round's" do
      stored(delivered.merge("sweep" => {"step" => "build", "attempt" => 1, "run_interrupt" => {"state" => "sent", "at" => "2026-11-10T11:00:00Z"}, "stalled" => {"run_timed_out" => "x"}}))

      round_claim = claim
      run_claim = claim("run_timed_out")
      expect([round_claim.first, run_claim.first]).to eq(%i[claimed claimed])
      confirm(run_claim.last, cause: "run_timed_out")

      expect(round_marks["interrupt"]["state"]).to eq("pending")
      expect(round_marks["run_interrupt"]["state"]).to eq("sent")
      expect(round_marks["stalled"].keys).to eq(%w[review_timed_out run_timed_out])
      expect(event_types.map(&:first)).to eq(%w[step_stalled step_stalled step_recovered])
    end

    it "lets a later sweep take over a pending claim past its hold, and gives back one whose keys were not pressed" do
      stored(delivered)
      _, at = claim
      clock_at.replace([now + described_class::INTERRUPT_CLAIM_SECONDS + 1])
      _, later = claim

      expect(confirm(at)).to eq(:taken_over)
      expect(confirm(later, sent: false)).to eq(:released)
      expect(round_marks).not_to have_key("interrupt")
    end

    it "claims nothing for a round that moved on: another round, another pane, still delivering, being judged, or stopped" do
      [delivered("round" => 2), delivered("pane" => "%8"), delivered("delivery" => "delivering"), delivered("recompute" => {"try" => 1}),
        delivered.merge("reason" => {"code" => "review_incomplete"})].each do |hash|
        stored(hash)
        expect(claim).to eq(:moved_on)
      end
      expect(change.events).to be_empty
    end

    it "confirms a press on a round whose end is being judged by now, but not on one that ended" do
      stored(delivered)
      _, at = claim
      store.runs["wr_1"]["steps"]["build"]["review"]["recompute"] = {"try" => 1}
      expect(confirm(at)).to eq(:recorded)

      stored(delivered)
      _, at = claim
      store.runs["wr_1"]["steps"]["build"].delete("review")
      expect(confirm(at)).to eq(:moved_on)
    end

    context "when another process is changing the run" do
      let(:busy) { ["wr_1"] }

      it "answers :busy for the claim" do
        stored(delivered)

        expect(claim).to eq(:busy)
      end
    end
  end
end
