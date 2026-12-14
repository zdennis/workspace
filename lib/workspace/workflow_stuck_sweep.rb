module Workspace
  # The rows of a {WorkflowSweep} pass for a step whose pane has a hung agent turn ({WorkflowTurnStuck}). The sweep reads
  # the pane's row and decides where in its order a hang counts; what is written and said about one is here.
  #
  # A hang the daemon marks now (`:hung`) is recorded on the run by pane, with one `step_stalled` (cause `turn_stuck`)
  # for the attempt. One only on the run's record (`:standing`, as after a daemon restart) writes nothing, since the
  # person was told when it was recorded. Nothing is typed or pressed for either.
  class WorkflowStuckSweep
    # @param engine [Workspace::WorkflowEngine] makes every change to a run
    def initialize(engine:)
      @engine = engine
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
      marked = state(run, shown) == :hung
      message = message_for(run, pane, WorkflowTurnStuck.since(found, shown), marked)
      if !marked || recorded?(run, pane, found, shown)
        return WorkflowSweepRows.row(run, "nothing", reason: "already_recorded", message: message, cause: WorkflowTurnStuck::CAUSE)
      end
      return WorkflowSweepRows.row(run, "dry_run", message: message, cause: WorkflowTurnStuck::CAUSE, action: "record") if pass[:dry_run]
      outcome = @engine.note_hung_pane(run.id, actor: "sweep", step: run.current, attempt: WorkflowSweepRows.attempt_of(run), pane: pane,
        since: shown["turn_stuck_since"], last_event_at: shown["last_event_at"], unstuck_at: shown["unstuck_at"])
      WorkflowSweepRows.engine_row(run, outcome, "recorded", cause: WorkflowTurnStuck::CAUSE, message: message, action: "record")
    end

    private

    def record(run) = WorkflowTurnStuck.record(run, WorkflowTurnStuck.waiting_pane(run))

    # Whether the run has this hang already, and this attempt an open stall for it.
    def recorded?(run, pane, found, shown)
      return false if found.nil? || WorkflowTurnStuck.ended?(found, shown["unstuck_at"])
      WorkflowTurnStuck.stall_open?(WorkflowEngine.sweep_marks(run.to_h), pane)
    end

    def message_for(run, pane, since, marked)
      head = if marked
        "the agent in pane #{pane} looks hung since #{since}: its screen shows a running turn, but it sends no events"
      else
        "the agent in pane #{pane} was recorded as hung at #{since}, and nothing since shows its turn moving"
      end
      fix = "press Escape in pane #{pane} or stop its agent, then resume the run (`workspace workflow resume #{run.id}`)"
      return "#{head}, so step #{run.current} may never end. Nothing was pressed: #{fix}" if run.step(run.current)&.state == "running" && !run.parked
      "#{head}, so nothing is typed for step #{run.current}: #{fix}. A resume while it is still hung is refused and uses up an attempt"
    end
  end
end
