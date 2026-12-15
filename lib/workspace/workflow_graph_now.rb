module Workspace
  # The `now` block of `workflow graph --run --json`: what a run's current step is doing, since when,
  # who must act next, and how many attempts it may still make. Pure: it reads a {WorkflowStatus} row and
  # the stored run, never the graph state, so a waiting, queued or failed step gets one like a running step.
  module WorkflowGraphNow
    # Reason codes that wait on a lock, an agent or a check; every other code, an unknown one included, waits
    # on a person. This mirrors the rules of {GoalState}, copied because that file is changing elsewhere;
    # item 18 (one state vocabulary) removes the copy.
    WAITING_ON = {
      "waiting_lock" => "lock",
      "checking" => "ci",
      "working" => "agent",
      "queued" => "agent",
      "retry_backoff" => "agent",
      "turn_ended_background" => "agent"
    }.freeze

    TEXTS = {
      "working" => "An agent is working on the step.",
      "checking" => "The step's status check or proofs are running.",
      "queued" => "The step is queued to start.",
      "retry_backoff" => "The step waits out a backoff before its next attempt.",
      "turn_ended_background" => "The agent's turn ended while background work runs.",
      "turn_ended_incomplete" => "The agent's turn ended without finishing the step.",
      "waiting_agent_input" => "The agent asked a question and waits for an answer.",
      "failed_check" => "The step's check failed.",
      "budget_spent" => "The run's token budget is spent.",
      "run_timed_out" => "The run's time limit passed.",
      "pane_gone" => "The step's pane is gone.",
      "stalled" => "The step has stalled.",
      "idle" => "The agent's turn is over and nothing moved on.",
      "turn_failed" => "The agent's turn ended on an error."
    }.freeze

    WAITING_YOU_TEXTS = {
      "prompt" => "The agent waits on a prompt in its pane.",
      "permission" => "The agent waits for a permission answer.",
      "ask" => "The agent waits for an answer to its question.",
      "delivery" => "The step's line is on its way to the pane.",
      "dispatch" => "The step could not be started and needs a person.",
      "reviewer" => "A reviewer's pane waits for a person."
    }.freeze

    DETAIL_LIMIT = 80

    # @param row [Hash{String=>Object}] one {WorkflowStatus} row (`runs[0]`)
    # @param run [WorkflowRun, Hash] the stored run
    # @return [Hash{String=>Object}, nil] the frozen `now` hash (`since`, `reason`, `waiting_on`, `attempt`,
    #   `max_attempts`, `turn` (always nil, reserved), `pane`, `uses_free`); nil when the run is terminal or has no `current`
    def self.build(row:, run:)
      run = WorkflowRun.from_h(run)
      step = run.current
      return nil if step.nil? || RunLiveness::TERMINAL_STATES.include?(run.state)
      current = row.is_a?(Hash) ? (row["current"] || {}) : {}
      reason = current["reason"].is_a?(Hash) ? current["reason"] : nil
      code = reason ? reason["code"].to_s : implied_code(current)
      {
        "since" => reason&.dig("since") || run.steps[step]&.last_attempt&.started_at,
        "reason" => {"code" => code, "text" => text(code, reason)}.freeze,
        "waiting_on" => waiting_on(code, reason),
        "attempt" => current["attempt"],
        "max_attempts" => max_attempts(run, step),
        "turn" => nil,
        "pane" => current.dig("review", "pane") || row["pane"],
        "uses_free" => uses_free(run, step, code)
      }.freeze
    end

    # @param current [Hash] a status row's `current`
    # @return [String] the code a step with no reason shows
    def self.implied_code(current)
      stuck = current.dig("stuck", "code")
      return stuck if stuck
      return "turn_failed" if current["turn_failed"]
      case current["state"]
      when "checking" then "checking"
      when "queued", "delivering" then "queued"
      else "working"
      end
    end

    # @param code [String] a reason code, or the one {.implied_code} gives
    # @param reason [Hash, nil] the row's reason
    # @return [String] `lock`, `ci`, `agent` or `person`; a line on its way waits on the agent unless that agent's turn
    #   looks hung, which only a person ends
    def self.waiting_on(code, reason)
      return "agent" if code == "waiting_you" && reason&.dig("details", "kind") == "delivery" && !reason.dig("details", "turn_stuck")
      WAITING_ON.fetch(code, "person")
    end

    # @param code [String] a reason code, or the one {.implied_code} gives
    # @param reason [Hash, nil] the row's reason
    # @return [Boolean] whether the step waits on a lock, a check or an agent that is not simply working
    def self.waiting?(code, reason)
      case waiting_on(code, reason)
      when "lock", "ci" then true
      when "agent" then code != "working"
      else false
      end
    end

    # @return [String] the sentence that tells what the step waits for
    def self.text(code, reason)
      details = reason&.dig("details")
      details = {} unless details.is_a?(Hash)
      case code
      when "paused" then clip(reason["text"]) || "The run is paused."
      when "waiting_lock"
        place = (details["position"] && details["total"]) ? " (#{details["position"]} of #{details["total"]})" : ""
        "The step waits for the lock on #{clip(details["resource"]) || "a resource"}#{place}."
      when "waiting_you"
        return "The agent in the step's pane looks hung, so #{WorkflowStatus::HUNG_EFFECTS[details["kind"].to_s]}." if details["turn_stuck"]
        kind = details["kind"].to_s
        return "The step waits at the gate #{clip(details["gate"] || details["step"])}." if kind == "gate" && (details["gate"] || details["step"])
        WAITING_YOU_TEXTS[kind] || "The step waits for a person."
      when "failed_check"
        return "The step was not started: its before check #{clip(details["entry"])}#{" (#{clip(details["program"])})" if details["program"]} failed." if details["cause"] == "before"
        again = WorkflowTransitions.repeat_words(details["repeated_attempts"]) if details["repeated"] == true
        again ? "The step stopped on #{again}." : TEXTS[code]
      else
        TEXTS[code] || "The step is in state #{clip(code)}."
      end
    end

    def self.clip(value)
      return nil if value.nil?
      string = value.to_s
      (string.length > DETAIL_LIMIT) ? "#{string[0, DETAIL_LIMIT - 1]}…" : string
    end
    private_class_method :clip

    def self.max_attempts(run, step)
      hash = run.to_h
      WorkflowTransitions.step_allowance(hash, step) || begin
        cap = hash.dig("definition", "max_attempts")
        cap.is_a?(Integer) ? WorkflowTransitions.attempt_allowance(hash) : nil
      end
    end
    private_class_method :max_attempts

    def self.uses_free(run, step, code)
      definition = run.definition
      steps = definition.is_a?(Hash) ? Array(definition["steps"]) : []
      uses = steps.find { |each| each.is_a?(Hash) && each["id"] == step }&.dig("uses")
      return nil if uses.nil? || uses.empty?
      code != "waiting_lock"
    end
    private_class_method :uses_free
  end
end
