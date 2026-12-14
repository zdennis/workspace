require "time"

module Workspace
  # Whether the pane a run's step waits on has a hung agent turn, from the run's own record and the pane's row in the
  # agent daemon's snapshot. Pure functions: nothing here reads a pane, a clock or a file.
  #
  # A hang belongs to the pane, not to the attempt: the sweep's marks go when another attempt starts, while the pane
  # stays hung. So the run keeps `hung_panes`, a Hash by pane id of `since` (when the daemon marked the turn),
  # `last_event_at`, `step` and `attempt`, written and removed by {WorkflowRecovery}. Only the daemon's proof that the
  # turn is not hung (`unstuck_at` in the row) later than `since` ends a record. A daemon that was restarted has no
  # such proof yet, so its unmarked row leaves the record standing.
  module WorkflowTurnStuck
    # The stall cause of a hung turn. Not one of {WorkflowTransitions::STALL_CAUSES}: those stop the step's clocks, and
    # a hung step must still reach its `timeout:`.
    CAUSE = "turn_stuck"

    # The reasons a running step is held with until its agent's next turn ends. Background work starts that turn by itself,
    # so the agent may be in one, and it can hang like any other.
    TURN_HOLDS = %w[turn_ended_background turn_ended_incomplete].freeze

    # Whether the step the run is read on waits for its own agent's turn: it reads `running`, no resume is parked, and it
    # has no stored reason or one of {TURN_HOLDS}.
    #
    # @param run [WorkflowRun, Hash{String=>Object}] a stored run, read on the step asked about
    # @return [Boolean]
    def self.own_turn?(run)
      run = WorkflowRun.from_h(run)
      return false unless run.parked.nil? && run.step(run.current)&.state == "running"
      reason = run.reason_for(run.current)
      reason.nil? || (reason.is_a?(Hash) && TURN_HOLDS.include?(reason["code"]))
    end

    # The one pane the step the run is read on waits for, or nil when it waits for no pane's turn.
    #
    # In this order: a parked resume's pane (a park past its limit too, since the run then reads `parked_timeout` in
    # that pane); nil for a review round, a gate, a check, a backoff, and a budget or timeout hold; the pane of a
    # `running` step that waits on its own agent's turn ({.own_turn?}: no stored reason, or one of {TURN_HOLDS}); the pane
    # a line could not be typed into (reason kind `dispatch`, whatever its error, except `not_started`). Nil for any
    # other reason, and for a paused or ended run.
    #
    # @param run [WorkflowRun, Hash{String=>Object}] a stored run, read on the step asked about ({WorkflowTransitions.at_step})
    # @return [String, nil]
    def self.waiting_pane(run)
      run = WorkflowRun.from_h(run)
      return nil if run.paused || RunLiveness::TERMINAL_STATES.include?(run.state)
      at = run.current
      return run.parked["pane"] || run.pane_for(at) if run.parked.is_a?(Hash)
      step = run.step(at)
      return nil if step.nil? || step.state == "reviewing" || step.gate_waiting?
      return nil if run.backoff_for(at) || run.budget_hold_for(at) || run.timeout_hold_for(at)
      return run.pane_for(at) if own_turn?(run)
      reason = run.reason_for(at)
      details = reason.is_a?(Hash) ? reason["details"] : nil
      return nil unless details.is_a?(Hash) && details["kind"] == "dispatch" && details["error"] != "not_started"
      details["pane"] || run.pane_for(at)
    end

    # The run's record of a hang in +pane+.
    #
    # @param run [WorkflowRun, Hash{String=>Object}] a stored run
    # @param pane [String, nil] a pane id
    # @return [Hash{String=>Object}, nil]
    def self.record(run, pane)
      panes = WorkflowRun.from_h(run).hung_panes
      found = panes.is_a?(Hash) ? panes[pane] : nil
      found if found.is_a?(Hash)
    end

    # Where a hang stands.
    #
    # @param record [Hash{String=>Object}, nil] the run's record for the pane ({.record})
    # @param row [Hash{String=>Object}, nil] the pane's row in the daemon's snapshot; nil when it can't be read
    # @return [Symbol, nil] `:hung` (the daemon marks the pane now), `:cleared` (recorded, and the daemon has proof
    #   since that the turn is not hung), `:standing` (recorded, with no such proof), or nil for no hang
    def self.state(record, row)
      return :hung if row && row["turn_stuck"] == true
      return nil unless record
      (row && ended?(record, row["unstuck_at"])) ? :cleared : :standing
    end

    # Whether the pane counts as hung: the daemon marks it, or a recorded hang there still stands.
    #
    # @param record [Hash{String=>Object}, nil]
    # @param row [Hash{String=>Object}, nil]
    # @return [Boolean]
    def self.hung?(record, row) = %i[hung standing].include?(state(record, row))

    # Whether an attempt's sweep marks have a `turn_stuck` stall for +pane+ that has not recovered. The marks keep one
    # entry for each pane (`stuck_panes`), since a step can wait on two in one attempt: its own, then a parked resume's.
    #
    # @param marks [Hash{String=>Object}] {WorkflowTransitions.sweep_marks}
    # @param pane [String]
    # @return [Boolean]
    def self.stall_open?(marks, pane)
      entry = marks.dig("stuck_panes", pane)
      !entry.nil? && entry["recovered"].nil?
    end

    # When the hang a reader shows began: the record's own time, or the row's mark when there is no record or the
    # record's hang has ended since.
    #
    # @param record [Hash{String=>Object}, nil]
    # @param row [Hash{String=>Object}, nil]
    # @return [String, nil] ISO 8601 text as stored
    def self.since(record, row)
      return record["since"] if record && !(row && ended?(record, row["unstuck_at"]))
      row && row["turn_stuck_since"]
    end

    # Whether +unstuck_at+ proves the recorded hang over: it is later than the mark's own time, so an event that lands
    # between the sweep's read of the pane and its write still counts. False when either time can't be read.
    #
    # @param record [Hash{String=>Object}]
    # @param unstuck_at [String, nil] the row's `unstuck_at`
    # @return [Boolean]
    def self.ended?(record, unstuck_at)
      Time.iso8601(unstuck_at) > Time.iso8601(record["since"])
    rescue ArgumentError, TypeError
      false
    end
  end
end
