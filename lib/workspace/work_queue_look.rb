require "time"

module Workspace
  # Says whether the run of a work queue's current item is still going or waits for a person, for a queue pass to ask
  # before it takes the queue's lock. It reads the item, its run and the run's status.
  #
  # It changes one thing: the run of an `--on-fail continue` item that gave up ({WorkflowTransitions.gave_up?}) is
  # ended as `failed` when its checkout is as the item found it ({WorkQueueBranchCheck}), so the pass finishes the item
  # and goes on. That can't be undone, so when the checkout is not untouched the item is held for a person instead.
  #
  # It starts from the rows {WorkflowNeedsMe} gives for the run and leaves out the ones something else will still
  # move: a lock wait, an automatic retry that is pending, a stall or an idle turn the next sweep decides, and a
  # dialog that has just opened. Open `workspace ask` questions are not read.
  #
  # What it could not see makes the answer `:unknown`, never `:going`. The pass reads a finished run, a parked resume
  # and a person's pause from the run itself, ahead of this answer.
  class WorkQueueLook
    # Seconds a retry, an idle turn or an interrupted step may wait on the sweep that decides it: two of the daemon's
    # sweep intervals, so nothing waits for ever on a sweep that does not act.
    SWEEP_MARGIN = 2 * WorkflowNudger::SWEEP_INTERVAL

    # What reading the run and its status raises: {Workspace::Error}; SystemCallError for a program that can't be run
    # (no `tmux`); and, for a damaged run file the store still takes, NoMethodError (`"paused": true`), TypeError (a
    # step's `"gate": []`) and ArgumentError (a step's `"timeout": "x"`).
    READ_ERRORS = [Workspace::Error, NoMethodError, TypeError, ArgumentError, SystemCallError].freeze

    # The reasons of a held item whose run a person may be about to resume.
    LEFT_REASONS = [WorkQueueItem::FAILED_WORK, "paused", "parked"].freeze
    private_constant :LEFT_REASONS

    # What to do with the item.
    #
    # @!attribute [r] outcome
    #   @return [Symbol] `:going`, `:unknown` or `:hold`
    # @!attribute [r] reason
    #   @return [String, nil] why the item is held
    # @!attribute [r] pause
    #   @return [Boolean] whether the queue pauses too
    # @!attribute [r] detail
    #   @return [Hash{String=>Object}, nil] `{"step" => ID}` for a gate on a step that is not the run's cursor; what is in
    #     the way for {WorkQueueItem::FAILED_WORK}, or `{"problem" => "cleared"}` once nothing is
    # @!attribute [r] next_actions
    #   @return [Array<Hash>] the status row's own actions; `workflow status` for {WorkQueueItem::FAILED_WORK}
    Decision = Data.define(:outcome, :reason, :pause, :detail, :next_actions) do
      def initialize(outcome:, reason: nil, pause: false, detail: nil, next_actions: []) = super

      # @return [Boolean]
      def hold? = outcome == :hold
    end

    # What the look saw, with its decision. The pass uses it only while the item's id, state and reason and the run's
    # {WorkQueueLook.fingerprint} are still the same.
    Seen = Data.define(:item_id, :item_state, :item_reason, :run_id, :fingerprint, :decision) do
      # @param item [Hash] the queue's current item, read again under the lock
      # @param run [WorkflowRun] its run, read again too
      # @return [Boolean] whether both still stand as the look saw them
      def current?(item, run)
        [item_id, item_state, item_reason, run_id] == [item["id"], item["state"], item["reason"], run.id] &&
          fingerprint == WorkQueueLook.fingerprint(run)
      rescue *READ_ERRORS
        false
      end
    end

    GOING = Decision.new(outcome: :going)
    UNKNOWN = Decision.new(outcome: :unknown)
    private_constant :GOING, :UNKNOWN

    # A run at one moment, with the spans its clocks skip.
    Moment = Data.define(:run, :now, :stops)
    private_constant :Moment

    # What tells one standing of a run from another: the pause, and for each step under way what `workflow status`
    # shows of it (its gate's state included) and its last attempt.
    #
    # @param run [WorkflowRun]
    # @return [Array]
    def self.fingerprint(run)
      hash = run.to_h
      views = WorkflowTransitions.step_views(hash).map do |view|
        [WorkflowTransitions.fingerprint(view), view.dig("steps", view["current"], "attempts").last&.fetch("n", nil)]
      end
      [hash["paused"], views]
    end

    # @param run_store [WorkflowRunStore]
    # @param status [WorkflowStatus]
    # @param needs_me [WorkflowNeedsMe]
    # @param engine [WorkflowEngine] ends a run that gave up (`fail_run`)
    # @param branch_check [WorkQueueBranchCheck] whether a run's checkout is as the item found it
    # @param daemon_running [#call] given a workspace, whether its agent daemon runs
    # @param default_stall [#call] returns the idle seconds that decide a step whose definition sets no `stall:`, or nil for none
    # @param downtime [WorkflowDowntime, nil] its spans are cut from the times measured here (nil: none)
    # @param clock [#call] returns the current Time
    def initialize(run_store:, status:, needs_me:, engine:, branch_check:, daemon_running:, default_stall:, downtime:, clock: -> { Time.now })
      @run_store = run_store
      @status = status
      @needs_me = needs_me
      @engine = engine
      @branch_check = branch_check
      @daemon_running = daemon_running
      @default_stall = default_stall
      @downtime = downtime
      @clock = clock
    end

    # @param store [WorkQueueStore]
    # @return [Seen, nil] nil when no item is current with a run that can be read
    def call(store)
      queue = store.snapshot
      item = current_item(queue)
      run = item && read_run(item.dig("result", "run_id"))
      return nil unless run
      Seen.new(item_id: item["id"], item_state: item["state"], item_reason: item["reason"], run_id: run.id,
        fingerprint: self.class.fingerprint(run), decision: gave_up?(item, run) ? after_giving_up(store, queue, item, run) : decide(item, run))
    end

    private

    def current_item(queue) = queue["items"].find { |each| WorkQueueStore::CURRENT_STATES.include?(each["state"]) }

    # The fingerprint is taken here too, so a run file too damaged for one reads as no run.
    def read_run(id)
      return nil unless id
      run = @run_store.run(id)
      self.class.fingerprint(run)
      run
    rescue *READ_ERRORS
      nil
    end

    def gave_up?(item, run)
      item["on_fail"] == "continue" && WorkflowTransitions.gave_up?(run)
    rescue *READ_ERRORS
      false
    end

    # Ends the run when the pass may go on past it, else holds the item. The item is read again after git, for one
    # skipped or changed meanwhile, and the engine ends the run only as it was read here. The answer is then unknown
    # whether the run was ended or not: the pass reads a `failed` run itself, as one does after a pass that died here.
    def after_giving_up(store, queue, item, run)
      # A worktree item has a checkout of its own, so what it left there is in no one's way.
      checked = check_checkout(item, run) unless item["worktree"]
      return failed_work(run, checked.detail) if checked && !checked.safe?
      return failed_work(run, {"problem" => "cleared"}) if left_to_person?(queue, item)
      latest = store.snapshot
      return UNKNOWN if current_item(latest) != item || left_to_person?(latest, item)
      @engine.fail_run(run.id, step: run.current, attempt: run.current_step.last_attempt&.n, since: run.reason_for(run.current)["since"], actor: "daemon")
      UNKNOWN
    rescue *READ_ERRORS
      UNKNOWN
    end

    def check_checkout(item, run)
      @branch_check.call(run, branch: item["start_branch"])
    rescue *READ_ERRORS
      WorkQueueBranchCheck::Result.new(safe: false, detail: {"problem" => "unreadable"})
    end

    # Whether the queue is paused and this item may be held over leftover work: the person may be about to resume the
    # run. A `workflow pause` or a parked resume renames the item's hold, and a queue keeps the first reason it paused
    # for, so neither reason alone says it.
    def left_to_person?(queue, item)
      !queue["paused"].nil? && (queue["paused"]["reason"] == WorkQueueItem::FAILED_WORK || LEFT_REASONS.include?(item["reason"]))
    end

    def failed_work(run, detail)
      Decision.new(outcome: :hold, reason: WorkQueueItem::FAILED_WORK, pause: true, detail: detail, next_actions: [NextAction.build("workflow status", run.id)])
    end

    def decide(item, run)
      now = @clock.call
      return UNKNOWN if ended?(run.state) || WorkflowTransitions.parked(run.to_h, now) == :waiting
      row = @status.run(run.id, asks: false)["runs"].first
      # The run moved on between the two reads.
      return UNKNOWN if ended?(row["state"]) || row["current"]["step"] != run.current
      moment = Moment.new(run: run, now: now, stops: stops(run, now))
      row = without_overdue_restarts(row, moment)
      choose(item, row, @needs_me.rows([row]).map { |need| judge(need, entry_of(row, need["step"]), moment) })
    rescue *READ_ERRORS
      UNKNOWN
    end

    def ended?(state) = WorkflowRunStore::TERMINAL_STATES.include?(state)

    # One answer for the run: a hold that pauses, else a gate, else going. A pane that should have been read and was
    # not may hide a row, so then only an active item's hold that pauses stands.
    def choose(item, row, decisions)
      holds = decisions.select(&:hold?)
      stop = holds.find(&:pause)
      unread = [row["current"], *row["steps"]].any? { |entry| entry["pane_unread"] }
      return UNKNOWN if unread && !(stop && item["state"] == "active")
      stop || holds.first || GOING
    end

    # The first rule that fits a step that {WorkflowNeedsMe} lists.
    def judge(need, entry, moment)
      code = need["code"]
      view = WorkflowTransitions.at_step(moment.run.to_h, need["step"])
      return hold(need, code, pause: false) if code == "paused"
      return GOING if code == "waiting_lock"
      return GOING if restart_pending?(view, moment) || redelivery_pending?(view, moment)
      # An incomplete turn ends by itself when the agent goes on, which only its pane can say.
      return UNKNOWN if code == "turn_ended_incomplete" && entry["pane_unread"]
      opening = WorkflowStatus::PANE_KINDS.include?(need["kind"]) && just_opened?(need["since"], moment.now)
      held = entry.dig("reason", "details", "held")
      if held
        # An agent back at work after an incomplete turn may open a dialog, which has its own few seconds.
        return (opening && held["code"] == "turn_ended_incomplete") ? GOING : hold(need, held["code"])
      end
      return GOING if code == "pane_gone" && sweep_to_come?(view, moment)
      return GOING if code == "idle" && !lasted?(need["since"], idle_limit(moment.run), moment)
      return GOING if code == "stalled" && WorkflowTransitions::INTERRUPT_MARK_KEYS.key?(need["detail"]) && !lasted?(need["since"], SWEEP_MARGIN, moment)
      if need["kind"] == "gate"
        return hold(need, "gate", pause: false, detail: (need["step"] == moment.run.current) ? nil : {"step" => need["step"]})
      end
      opening ? GOING : hold(need, code)
    end

    def hold(need, reason, pause: true, detail: nil)
      Decision.new(outcome: :hold, reason: reason, pause: pause, detail: detail, next_actions: need["actions"])
    end

    # The status entry of a step: `current` for the cursor's, else the sibling's in `steps`.
    def entry_of(row, step)
      (row["current"]["step"] == step) ? row["current"] : row["steps"].find { |entry| entry["id"] == step }
    end

    # The row without the `infra_retry` of a step whose restart is overdue, so {WorkflowNeedsMe} lists its stall.
    def without_overdue_restarts(row, moment)
      overdue = WorkflowTransitions.step_views(moment.run.to_h).reject { |view| restart_pending?(view, moment) }.map { |view| view["current"] }
      strip = ->(entry, step) { overdue.include?(step) ? entry.except("infra_retry") : entry }
      row.merge("current" => strip.call(row["current"], row["current"]["step"]), "steps" => row["steps"].map { |entry| strip.call(entry, entry["id"]) })
    end

    # Whether an automatic restart of the step is still to come.
    def restart_pending?(view, moment)
      retry_pending?(WorkflowTransitions.infra_retry(view, moment.now), %i[waiting claimed], %i[due stale_claim], moment)
    end

    # Whether the step's line will be typed again; nothing can be typed into a pane recorded as gone.
    def redelivery_pending?(view, moment)
      return false if WorkflowTransitions.open_stalls(view).include?("pane_gone")
      retry_pending?(WorkflowTransitions.redelivery(view, moment.now), %i[waiting], %i[due], moment)
    end

    def retry_pending?(info, waiting, due, moment)
      return false unless info
      waiting.include?(info[:state]) || (due.include?(info[:state]) && !lasted?(info[:due], SWEEP_MARGIN, moment))
    end

    # Whether the sweep has yet to look at a running step's gone pane. It records the cause once for each attempt, so
    # a pane lost again after it came back is not looked at again.
    def sweep_to_come?(view, moment)
      return false unless view.dig("steps", view["current"], "state") == "running"
      stalled = WorkflowTransitions.sweep_marks(view)["stalled"]
      !(stalled.is_a?(Hash) && stalled.key?("pane_gone")) && @daemon_running.call(moment.run.workspace)
    end

    # With no stall limit only a timeout decides an idle step, so no sweep is waited for.
    def idle_limit(run)
      stall = WorkflowDefinition.stall(run.definition) || @default_stall.call
      stall ? stall + SWEEP_MARGIN : WorkflowStatus::INCOMPLETE_GRACE
    end

    # The machine's downtime and the run's pauses. A pause stops every step but is kept on the one the cursor was on,
    # so all of them are read; a step's stalls are not cut, since a stall is what is timed here.
    def stops(run, now)
      Array(@downtime&.spans(now)) + run.steps.keys.flat_map { |step| WorkflowTransitions.pause_spans(run.to_h, step) }
    end

    # Whether +seconds+ of the run's own time have passed since +since+; a time that can't be read counts as old.
    def lasted?(since, seconds, moment)
      at = time(since)
      at.nil? || WorkflowDeadline.active_seconds(at, moment.now, moment.stops) >= seconds
    end

    # Whether a wait read from the pane is younger than {WorkflowStatus::INCOMPLETE_GRACE}: a dialog answered at once holds nothing.
    def just_opened?(since, now)
      at = time(since)
      !at.nil? && now - at < WorkflowStatus::INCOMPLETE_GRACE
    end

    def time(value)
      value.is_a?(String) ? Time.iso8601(value) : nil
    rescue ArgumentError
      nil
    end
  end
end
