require "time"

module Workspace
  # The reconcile half of a work-queue pass, shared by the per-workspace {WorkQueueAdvance} and
  # the project-wide {WorkQueueProjectAdvance}: checks the current item's claim, reads its run,
  # and finishes, holds or resumes the item for what the run says. It also finds the run a claimed
  # start left behind and answers a claim holder's liveness, the two reads a pass's start half needs.
  #
  # The queue-addressing actions its rows carry (resume, status, history show) name the
  # queue with the flags `queue_flags` builds from the name the pass passes: a workspace pass
  # passes the workspace and takes the default `--name NAME`, a project pass passes the project
  # and builds `--project NAME`.
  class WorkQueueReconcile
    # The holds that never pause the queue; a pass's row for every other one offers a way to give up on the item.
    UNPAUSED_HOLDS = %w[gate parked paused].freeze

    # @param run_store [WorkflowRunStore]
    # @param lock_holder [LockHolder] the claiming process's start time and a claim holder's liveness
    # @param status [WorkflowStatus] a parked run's actions
    # @param clock [#now]
    # @param queue_flags [#call] the queue's name to the flags that address it in a next action
    def initialize(run_store:, lock_holder:, status:, clock: Time, queue_flags: ->(name) { ["--name", name] })
      @run_store = run_store
      @lock_holder = lock_holder
      @status = status
      @clock = clock
      @queue_flags = queue_flags
    end

    # The row a pass ends a held/parked run with: the run's own next actions from {WorkflowStatus},
    # or a plain status action when the run has none or its status can't be read.
    #
    # @param row [Hash] a row of `"outcome"` "held" and `"reason"` "parked"
    # @return [Hash]
    def parked_row(row)
      actions = @status.run(row.fetch("run_id")).dig("runs", 0, "current", "reason", "actions")
      row.merge("next_actions" => (actions.is_a?(Array) && !actions.empty?) ? actions : [NextAction.build("workflow status", row.fetch("run_id"))])
    rescue Workspace::Error
      row.merge("next_actions" => [NextAction.build("workflow status", row.fetch("run_id"))])
    end

    # Reconciles the queue's current item, appending its row (or, for a `starting` item, one of
    # two) to +rows+. A `starting` item whose holder died is adopted when its run is found. With no run, one with
    # `worktree` goes back to `queued` (row `requeued`), for the pass to start again in the same checkout if nothing
    # else stops it; any other item, and one out of starts, ends `interrupted` and pauses the queue.
    #
    # @param queue [WorkQueueStore::Transaction]
    # @param name [String] the queue's name, for the rows' next actions
    # @param rows [Array<Hash>] appended to
    # @param seen [WorkQueueLook::Seen, nil] what the look saw before the transaction
    def reconcile(queue, name, rows, seen: nil)
      item = queue.current
      return unless item
      if item["state"] == "starting"
        return rows << starting_row(item, name) if holder_alive?(item["claimed_by"])
        run = claimed_run(item)
        unless run
          again = queue.requeue(item["id"])
          return rows << (again ? row("requeued", again, reason: "interrupted") : interrupted(queue, item, name, "interrupted"))
        end
        item = queue.adopt(item["id"], run_id: run.id)
      end
      rows << check_run(queue, item, name, seen: seen)
    end

    # Reads the current item's run and finishes, holds or resumes the item for what it says. A finished run, a live
    # park and a person's pause are read from the run itself. Whether any other run waits for a person is the look's
    # answer, used only while the item and run are still as the look saw them; without it an active item is held when
    # its run's own step waits at a gate, and any other item keeps its state and reason until the next pass.
    #
    # @param queue [WorkQueueStore::Transaction]
    # @param item [Hash] the current item
    # @param name [String] the queue's name, for the row's next actions
    # @param seen [WorkQueueLook::Seen, nil] what the look saw before the transaction
    # @return [Hash] the row
    def check_run(queue, item, name, seen: nil)
      run = read_run(item.dig("result", "run_id"))
      return interrupted(queue, item, name, "unknown_run") unless run
      id = run.id
      if WorkflowRunStore::TERMINAL_STATES.include?(run.state)
        entry = finish_ended(queue, item, run)
        paused = pause_after(queue, entry)
        return row(entry["outcome"], item, reason: entry["reason"], run_id: id, next_actions: paused ? [resume(name)] : [])
      end
      if WorkflowEngine.parked(run.to_h, @clock.now) == :waiting
        hold(queue, item, "parked")
        return row("held", item, reason: "parked", run_id: id)
      end
      if run.paused
        hold(queue, item, "paused")
        return row("held", item, reason: "paused", run_id: id, next_actions: [NextAction.build("workflow unpause", id), NextAction.build("workflow cancel", id)])
      end
      decision = seen.decision if seen&.current?(item, run)
      return undecided(queue, item, run, name) if decision.nil? || decision.outcome == :unknown
      return held_by(queue, item, id, decision, name) if decision.hold?
      queue.unhold(item["id"])
      active_row(item, id)
    end

    # Finishes an item as its ended run says: `succeeded` with the run's final commit, or `failed` or `cancelled` with
    # what the engine recorded as the failure. It does not pause the queue; {#pause_after} does.
    #
    # @param queue [WorkQueueStore::Transaction]
    # @param item [Hash] the item whose run ended
    # @param run [WorkflowRun] a run in one of {WorkflowRunStore::TERMINAL_STATES}
    # @return [Hash] the history entry
    def finish_ended(queue, item, run)
      return queue.finish(item["id"], outcome: "succeeded", commit: final_commit(run)) if run.state == "completed"
      queue.finish(item["id"], outcome: run.state, reason: run.state, error: failure_text(run))
    end

    # Pauses the queue, with the entry's reason, when an item that ended so stops it: `interrupted` always, `failed` and
    # `cancelled` unless the item's `on_fail` is `continue`. A queue that is paused already keeps its reason.
    #
    # @param queue [WorkQueueStore::Transaction]
    # @param entry [Hash] the history entry of an item that ended as its run did, or `interrupted`
    # @return [Boolean] whether such an end stops the queue
    def pause_after(queue, entry)
      stops = case entry["outcome"]
      when "interrupted" then true
      when "failed", "cancelled" then entry["on_fail"] != "continue"
      else false
      end
      queue.pause(entry["reason"]) if stops
      stops
    end

    # The row for an item another pass made current while this one had the queue's lock free. It changes nothing: the
    # next pass reconciles the item.
    #
    # @param item [Hash] the current item
    # @param name [String] the queue's name, for the row's next actions
    # @return [Hash]
    def taken_row(item, name)
      return starting_row(item, name) if item["state"] == "starting"
      run_id = item.dig("result", "run_id")
      row(item["state"], item, reason: item["reason"], run_id: run_id, next_actions: run_id ? [WorkQueueItem.run_action(item)] : [])
    end

    # Finds the run a claimed start made, by the `(claim TOKEN)` mark in the run's note.
    #
    # @param item [Hash] the claimed item
    # @return [WorkflowRun, nil] nil when no unarchived or since-claimed run carries the mark
    def claimed_run(item)
      mark = "(claim #{item["claim"]})"
      since = begin
        Time.iso8601(item["claimed_at"].to_s)
      rescue ArgumentError
        Time.at(0)
      end
      (@run_store.unarchived + @run_store.finished_since(since)).find { |run| run.note.to_s.include?(mark) }
    end

    # @param claimed_by [Hash, nil] the item's `claimed_by`
    # @return [Boolean] whether the claiming process still runs; a `Workspace::Error` counts as alive
    def holder_alive?(claimed_by)
      claimed_by = claimed_by.is_a?(Hash) ? claimed_by : {}
      @lock_holder.holder_alive?(pid: claimed_by["pid"], started: claimed_by["started"])
    rescue Workspace::Error
      true
    end

    # @return [String, nil] the calling process's start time, nil when the process table can't be read
    def own_start_time
      @lock_holder.start_time(Process.pid)
    rescue Workspace::Error
      nil
    end

    # The reason a queue item records when its starter raised.
    #
    # @param error [Workspace::Error]
    # @return [String] the error's code, `usage_error` for a code-less {UsageError}, `start_failed` for a code-less {Error}
    def launch_reason(error)
      return "usage_error" if error.is_a?(UsageError) && error.code == "usage"
      return "start_failed" if error.code == "error"
      error.code
    end

    private

    def read_run(id)
      return nil unless id
      @run_store.run(id)
    rescue Workspace::Error => e
      raise unless e.code == "unknown_run"
      nil
    end

    # The `head.after` of the run's attempt with the latest `ended_at`, across all steps. Nil when that attempt has none,
    # or when any attempt's time can't be read: an earlier commit may be on main while later work is not.
    def final_commit(run)
      last = run.steps.values.flat_map(&:attempts).max_by { |attempt| Time.iso8601(attempt.ended_at.to_s) }
      after = last&.head.is_a?(Hash) ? last.head["after"] : nil
      after if after.is_a?(String) && after.match?(/\A\h{40,64}\z/)
    rescue ArgumentError
      nil
    end

    # What the engine recorded when it ended the run as failed, so every pass that finishes the item writes the same text.
    def failure_text(run)
      failure = run.to_h["failure"]
      "#{failure["step"]} failed: #{failure["cause"]}" if failure.is_a?(Hash)
    end

    def interrupted(queue, item, name, reason)
      pause_after(queue, queue.finish(item["id"], outcome: "interrupted", reason: reason))
      row("interrupted", item, reason: reason, run_id: item.dig("result", "run_id"), next_actions: [history_show(item, name), resume(name)])
    end

    # Holds the item for the look's decision. The queue pauses only when the hold is new, so a pass does not undo a
    # person's `work-queue resume`.
    def held_by(queue, item, run_id, decision, name)
      held = hold(queue, item, decision.reason, detail: decision.detail)
      queue.pause(decision.reason) if held && decision.pause
      row("held", item, reason: decision.reason, run_id: run_id, next_actions: decision.pause ? stop_actions(decision.next_actions, item, name) : decision.next_actions)
    end

    # The item's row when no look can be used. A held item keeps its reason: renaming it for one pass would make the
    # next one hold it anew and pause a queue the person resumed.
    def undecided(queue, item, run, name)
      if item["state"] == "held"
        actions = [WorkQueueItem.run_action(item)]
        actions = stop_actions(actions, item, name) unless UNPAUSED_HOLDS.include?(item["reason"])
        return row("held", item, reason: item["reason"], run_id: run.id, next_actions: actions)
      end
      return active_row(item, run.id) unless run.current_step&.gate_waiting?
      hold(queue, item, "gate")
      row("held", item, reason: "gate", run_id: run.id, next_actions: [WorkQueueItem.run_action(item)])
    end

    # @return [Boolean] whether the hold is new; one under the same reason only has its detail brought up to date
    def hold(queue, item, reason, detail: nil)
      if item["state"] == "held" && item["reason"] == reason
        queue.refresh_detail(item["id"], detail)
        return false
      end
      queue.unhold(item["id"])
      !queue.hold(item["id"], reason: reason, detail: detail).nil?
    end

    def active_row(item, run_id)
      row("active", item, run_id: run_id, next_actions: [NextAction.build("workflow status", run_id)])
    end

    # A hold that pauses the queue offers a way to give up on the item, which the run's own actions may already hold,
    # and first the queue's resume once nothing is in the way any more.
    def stop_actions(actions, item, name)
      actions = [resume(name), *actions] if WorkQueueItem.cleared?(item)
      give_up = NextAction.build("work-queue skip", item["id"], *@queue_flags.call(name))
      actions.include?(give_up) ? actions : actions + [give_up]
    end

    def starting_row(item, name)
      why = "Item #{item["id"]} is being started by another pass; run advance again once its start has landed."
      row("unchanged", item, reason: "starting", next_actions: [NextAction.build("work-queue status", *@queue_flags.call(name), why: why)])
    end

    def resume(name)
      NextAction.build("work-queue resume", *@queue_flags.call(name))
    end

    def history_show(item, name)
      NextAction.build("work-queue history show", item["id"], *@queue_flags.call(name))
    end

    def row(outcome, item, reason: nil, run_id: nil, next_actions: [])
      {"outcome" => outcome, "id" => item&.dig("id"), "kind" => item&.dig("kind"), "reason" => reason, "run_id" => run_id, "next_actions" => next_actions}
        .merge(item&.slice("checkout") || {})
    end
  end
end
