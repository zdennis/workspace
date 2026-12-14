module Workspace
  # The rows of a {WorkflowSweep} pass for a step whose pane has a hung agent turn ({WorkflowTurnStuck}). The sweep reads
  # the pane's row and decides where in its order a hang counts; what is written and said about one is here.
  #
  # A hang the daemon marks now (`:hung`) is recorded on the run by pane, with one `step_stalled` (cause `turn_stuck`)
  # for the attempt. One only on the run's record (`:standing`, as after a daemon restart) writes nothing, since the
  # person was told when it was recorded.
  #
  # Nothing is typed for either, and by default nothing is pressed. With `workflows.turn_stuck` set to `interrupt`,
  # {#interrupt} asks the pane's agent daemon to press the agent's interrupt keys for a `:hung` one, at most once for
  # each attempt.
  class WorkflowStuckSweep
    # Seconds to wait for the daemon's answer to an `interrupt_turn` message, which it gives once the text being typed
    # into its panes is done. A press can still follow a wait that ran out.
    REPLY_TIMEOUT = 30

    # @param engine [Workspace::WorkflowEngine] makes every change to a run
    # @param mode [#call] returns `workflows.turn_stuck` ({WorkflowConfig#turn_stuck}): `interrupt` presses, anything else doesn't
    # @param client [Workspace::AgentSnapshotClient, nil] sends `interrupt_turn` to a workspace's agent daemon; only used with `interrupt`
    # @param panes [Workspace::WorkflowPanes, nil] says which step a pane is bound to; only used with `interrupt`
    def initialize(engine:, mode: -> { "ask" }, client: nil, panes: nil, clock: -> { Time.now })
      @engine = engine
      @mode = mode
      @client = client
      @panes = panes
      @clock = clock
    end

    # @param run [WorkflowRun] read on the step looked at
    # @param shown [Hash{String=>Object}, nil] the row of the pane that step waits on
    # @return [Symbol, nil] see {WorkflowTurnStuck.state}
    def state(run, shown) = WorkflowTurnStuck.state(record(run), shown)

    # @param run [WorkflowRun]
    # @param shown [Hash{String=>Object}, nil] the row of the pane that step waits on
    # @return [Boolean] see {WorkflowTurnStuck.hung?}
    def hung?(run, shown) = WorkflowTurnStuck.hung?(record(run), shown)

    # Removes the record of a hang that is over (`:cleared`).
    #
    # @param run [WorkflowRun]
    # @param shown [Hash{String=>Object}] the pane's row, whose `unstuck_at` proves it
    # @return [Symbol] see {WorkflowRecovery#clear_hung_pane}
    def clear(run, shown)
      @engine.clear_hung_pane(run.id, actor: "sweep", step: run.current, attempt: WorkflowSweepRows.attempt_of(run),
        pane: WorkflowTurnStuck.waiting_pane(run), unstuck_at: shown["unstuck_at"])
    end

    # The row of a hung step, recording the hang when the daemon marks the pane and this attempt has no open stall for it.
    #
    # @param run [WorkflowRun]
    # @param shown [Hash{String=>Object}] the pane's row
    # @param pass [Hash] the pass's `dry_run`
    # @return [Hash{String=>Object}] a sweep row, cause `turn_stuck`
    def row(run, shown, pass)
      pane = WorkflowTurnStuck.waiting_pane(run)
      found = record(run)
      message = message_for(run, shown)
      if state(run, shown) != :hung || recorded?(run, pane, found, shown)
        return WorkflowSweepRows.row(run, "nothing", reason: "already_recorded", message: message, cause: WorkflowTurnStuck::CAUSE)
      end
      return WorkflowSweepRows.row(run, "dry_run", message: message, cause: WorkflowTurnStuck::CAUSE, action: "record") if pass[:dry_run]
      outcome = @engine.note_hung_pane(run.id, actor: "sweep", step: run.current, attempt: WorkflowSweepRows.attempt_of(run), pane: pane, running: turn(run),
        since: shown["turn_stuck_since"], last_event_at: shown["last_event_at"], unstuck_at: shown["unstuck_at"])
      WorkflowSweepRows.engine_row(run, outcome, "recorded", cause: WorkflowTurnStuck::CAUSE, message: message, action: "record")
    end

    # Has the daemon press the interrupt keys in the pane of a step whose {#row} says it is hung, when
    # `workflows.turn_stuck` is `interrupt`. Call it only when no limit of the step, the run or the budget is due to press
    # (none acts on a step held until its agent's next turn ends).
    #
    # Only a hang the daemon marks now is pressed (`:hung`), and only once for the attempt: not when it has an interrupt
    # mark for any cause, however old. A step presses only the pane bound to it. A park is the run's, so every fan_out
    # sibling waits on its pane, and it may name a pane bound to none of them: a step that only waits on the pane is told
    # about. So is a sibling that runs as a sub-agent of the run's own pane, which is bound to no one step. The claim is written as spent before the daemon is
    # asked, and given back only when the daemon says it pressed nothing. An answer that doesn't say so, or none, leaves
    # it spent: the press may have gone out, or still follow.
    #
    # @param run [WorkflowRun] as it was read before {#row}
    # @param shown [Hash{String=>Object}] the pane's row
    # @param pass [Hash] the pass's `dry_run` and `allow`
    # @param row [Hash{String=>Object}] what {#row} answered; returned as it is when nothing is to be pressed
    # @return [Hash{String=>Object}] a sweep row, cause `turn_stuck`: outcome `interrupted` (action `interrupt`) once
    #   pressed, else +row+ with a `reason` (`no_interrupt_key`, `refused`, `interrupt_refused`, `interrupt_unconfirmed`)
    #   and its message
    def interrupt(run, shown, pass, row)
      return row if %w[moved_on busy].include?(row["reason"]) || state(run, shown) != :hung || @mode.call != "interrupt"
      return row if used?(run)
      if WorkflowRun.pane_free?(run.to_h, run.current)
        return row.merge("message" => message_for(run, shown, "Nothing was pressed, since the group's subagent steps share that pane: "))
      end
      pane = WorkflowTurnStuck.waiting_pane(run)
      unless @panes.run_on(pane) == run.id && @panes.step_on(pane) == run.current
        return row.merge("message" => message_for(run, shown, "Nothing was pressed, since that pane is not bound to this step: "))
      end
      if AgentProvider.find(shown["kind"].to_s)&.interrupt_keys.to_a.empty?
        return unpressed(run, shown, row, "no_interrupt_key", "workspace knows no interrupt key for #{shown["kind"] || "this agent"}")
      end
      if pass[:dry_run]
        return row.merge("outcome" => "dry_run", "reason" => nil, "action" => "interrupt", "message" => message_for(run, shown, "Its interrupt key would be pressed once. Or "))
      end
      refusal = pass[:allow]&.call(run)
      return unpressed(run, shown, row, "refused", refusal) if refusal
      press(run, shown, row)
    end

    private

    # Claims the attempt's interrupt, asks the daemon for the press and gives the claim back if it made none.
    def press(run, shown, row)
      pane = WorkflowTurnStuck.waiting_pane(run)
      step_ref = {step: run.current, attempt: WorkflowSweepRows.attempt_of(run)}
      details = {"pane" => pane, "since" => WorkflowTurnStuck.since(record(run), shown), "last_event_at" => shown["last_event_at"]}
      claim, claim_at = @engine.claim_interrupt(run.id, actor: "sweep", **step_ref, cause: WorkflowTurnStuck::CAUSE, pane: pane,
        running: turn(run), details: details)
      return row unless claim == :claimed

      reply, problem = ask(run, pane)
      pressed = pressed?(reply)
      if pressed.nil?
        said = "The agent daemon was asked to press its interrupt key and did not say whether it did (#{problem || reply_text(reply)}), so it is not asked again for this attempt. If the agent stays hung, "
        return row.merge("reason" => "interrupt_unconfirmed", "message" => message_for(run, shown, said))
      end
      @engine.interrupt_sent(run.id, actor: "sweep", **step_ref, claim_at: claim_at, sent: pressed, record: false, cause: WorkflowTurnStuck::CAUSE)
      return unpressed(run, shown, row, "interrupt_refused", reply_text(reply, run), again: true) unless pressed
      row.merge("outcome" => "interrupted", "reason" => nil, "action" => "interrupt",
        "message" => message_for(run, shown, "Its interrupt key was pressed once. If the agent stays hung, "))
    end

    # @return [Array(Hash, String)] the daemon's reply, or nil and why there is none
    def ask(run, pane)
      [@client.exchange_message(run.workspace, AgentProtocol.interrupt_turn(pane_id: pane, run_id: run.id), timeout: REPLY_TIMEOUT), nil]
    rescue Workspace::Error => e
      [nil, e.message.lines.first.to_s.strip.chomp(".")]
    end

    # Whether the daemon pressed a key: true, false when its reply says none was, nil when that can't be known.
    def pressed?(reply)
      return nil unless reply.is_a?(Hash)
      return true if reply["ok"] == true
      case reply["error"]
      when "not_delivered" then (reply["keys_sent"] == 0) ? false : nil
      when AgentProtocol::INTERNAL_ERROR then nil
      when String then false
      end
    end

    def reply_text(reply, run = nil)
      return "its reply could not be read" unless reply.is_a?(Hash) && reply["error"]
      if run && reply["error"] == AgentProtocol::UNKNOWN_TYPE
        return "the agent daemon is too old to be asked; restart it with `workspace daemon restart #{run.workspace}`"
      end
      [reply["error"], reply["message"]&.delete_suffix("; nothing was pressed")].compact.join(": ")
    end

    def unpressed(run, shown, row, reason, why, again: false)
      row.merge("reason" => reason, "message" => message_for(run, shown, "Nothing was pressed (#{why})#{again ? ", and the next pass asks again. Or " : ": "}"))
    end

    # Whether an interrupt of this attempt went out already, or may have, for a hung turn or for a limit.
    def used?(run) = WorkflowTransitions.attempt_interrupt_marked?(run.to_h)

    # What a change to the step asks of it, read again under the run's lock ({WorkflowTransitions.sweep_target?}'s
    # `running`): false when it waits on a line to be typed or a parked resume, not on its own agent's turn. A step seen
    # with no reason must still have none, since a hold that came meanwhile says that turn ended.
    def turn(run)
      return false unless WorkflowTurnStuck.own_turn?(run)
      run.reason_for(run.current) ? :or_held : true
    end

    def record(run) = WorkflowTurnStuck.record(run, WorkflowTurnStuck.waiting_pane(run))

    # Whether the run has this hang already, and this attempt an open stall for it.
    def recorded?(run, pane, found, shown)
      return false if found.nil? || WorkflowTurnStuck.ended?(found, shown["unstuck_at"])
      WorkflowTurnStuck.stall_open?(WorkflowEngine.sweep_marks(run.to_h), pane)
    end

    # +said+ is what became of the press and leads into the advice; without it, that the attempt's one press was made earlier or that none was.
    def message_for(run, shown, said = nil)
      pane = WorkflowTurnStuck.waiting_pane(run)
      since = WorkflowTurnStuck.since(record(run), shown)
      head = if state(run, shown) == :hung
        "the agent in pane #{pane} looks hung since #{since}: its screen shows a running turn, but it sends no events"
      else
        "the agent in pane #{pane} was recorded as hung at #{since}, and nothing since shows its turn moving"
      end
      said ||= used?(run) ? "This attempt's one interrupt was used already: " : "Nothing was pressed: "
      parked = WorkflowEngine.parked(run.to_h, @clock.call) == :waiting
      tail = "#{said}#{WorkflowStatus.hung_fix(parked: parked).sub(/\A[A-Z]/, &:downcase)}"
      return "#{head}, so nothing is typed for step #{run.current}. #{tail}" if parked
      tail += " The command is `workspace workflow resume #{run.id}`."
      return "#{head}, so step #{run.current} may never end. #{tail}" if run.step(run.current)&.state == "running" && !run.parked
      "#{head}, so nothing is typed for step #{run.current}. #{tail} A resume while it is still hung is refused and uses up an attempt."
    end
  end
end
