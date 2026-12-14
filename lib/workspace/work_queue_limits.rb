# frozen_string_literal: true

require_relative "core/next_action"
require_relative "workflow_run"
require_relative "run_liveness"
require_relative "workflow_budget"
require_relative "work_queue_store"

module Workspace
  # The one reading of a work queue's limits: what its counted runs have used against what it allows.
  # The workspace pass, the project pass and the `work-queue` verbs all go through it, so the
  # figures, the pause detail, the event and the next actions say the same thing.
  #
  # The stored `limits` of a queue file are `{"max_runs", "max_tokens", "set_at", "runs"}` (see
  # {WorkQueueStore}). A reading is `{"set_at", "runs" => {"used", "allowed"},
  # "tokens" => {"used", "allowed", "uncounted"}, "reached"}`, with `allowed` nil for a limit that is not set.
  class WorkQueueLimits
    # The `why` of the enable action offered while a queue is off and holds limits.
    OFF_WITH_LIMITS = "queue_off_with_limits"

    ENABLE = "work-queue enable"
    private_constant :ENABLE

    # @param run_store [WorkflowRunStore]
    def initialize(run_store:)
      @run_store = run_store
    end

    # @param limits [Hash, nil] the queue's stored limits
    # @return [Hash, nil] the reading; nil when there are no limits
    def reading(limits)
      return nil unless limits
      figures = limits["runs"].map { |entry| figures_of(entry) }
      tokens = figures.sum { |tokens_used, _| tokens_used }
      uncounted = figures.sum { |_, missing| missing }
      {
        "set_at" => limits["set_at"],
        "runs" => {"used" => limits["runs"].size, "allowed" => limits["max_runs"]},
        "tokens" => {"used" => tokens, "allowed" => limits["max_tokens"], "uncounted" => uncounted},
        "reached" => reached?(limits, limits["runs"].size, tokens)
      }
    end

    # Stores the figures of counted runs that have ended. Runs still going and runs whose file can't be
    # read are left alone, so a pass does not rewrite the file as they move.
    #
    # @param queue [WorkQueueStore::Transaction]
    # @return [Boolean] whether any figures changed
    def settle(queue)
      entries = queue.limits&.fetch("runs") || []
      entries.map { |entry|
        run = read_run(entry["run_id"])
        next false unless run && ended?(run)
        tally = WorkflowBudget.tally(run, live: false)
        tally ? queue.settle_run(entry["run_id"], tokens: tally["used"], uncounted: tally["uncounted"]) : false
      }.any?
    end

    # @param paused [Hash] a queue's pause at its limit
    # @param limits [Hash, nil] the queue's stored limits
    # @return [Hash, nil] the reading stored with the pause, else one made now; nil when the file holds neither
    def paused_reading(paused, limits)
      paused["detail"].is_a?(Hash) ? paused["detail"] : reading(limits)
    end

    # Pauses the queue when it has reached a limit, and answers for a queue that is already paused at one
    # from the detail stored with the pause.
    #
    # @param queue [WorkQueueStore::Transaction]
    # @param flags [Array<String>] the flags that address the queue, such as `["--name", "x"]` or `["--project", "x"]`
    # @return [Hash, nil] nil when there is room; else `{"reason", "limits", "next_actions"}` for the pass to merge
    #   into its row (`limits` is left out when nothing can be read for it)
    def refuse(queue, flags)
      limits = queue.limits
      paused = queue.paused
      if paused
        return nil unless self.class.at_limit?(paused)
        detail = paused_reading(paused, limits)
        return row(detail, self.class.enable_action(limits || detail, flags, why: WorkQueueStore::LIMIT_REASON))
      end
      return nil unless limits
      current = reading(limits)
      return nil unless current["reached"]
      queue.pause(WorkQueueStore::LIMIT_REASON, detail: current)
      row(current, self.class.enable_action(limits, flags, why: WorkQueueStore::LIMIT_REASON))
    end

    # The one `work-queue enable` action a queue offers in the state it is in. The plain one, which a script
    # can run as it stands, is only for an off queue it takes nothing from: turning a queue on drops its
    # limits and a pause at them, so a queue with either gets {.enable_action}. A limit pause whose file no
    # longer holds `limits` (an older version wrote it) counts too, with the figures of its `paused.detail`.
    #
    # @param flags [Array<String>] the flags that address the queue
    # @param enabled [Boolean, nil] the queue's toggle
    # @param limits [Hash, nil] its stored limits
    # @param paused [Hash, nil] its pause
    # @return [Hash, nil] the next action; nil for a queue that is on and not paused at its limit
    def self.next_enable(flags, enabled:, limits:, paused:)
      at_limit = at_limit?(paused)
      return nil if enabled == true && !at_limit
      return NextAction.build(ENABLE, *flags) unless limits || at_limit
      why = (enabled == true) ? WorkQueueStore::LIMIT_REASON : OFF_WITH_LIMITS
      enable_action(limits || paused["detail"], flags, why: why)
    end

    # @param paused [Hash, nil] a queue's pause
    # @return [Boolean] whether the queue is paused at its limit
    def self.at_limit?(paused)
      paused&.dig("reason") == WorkQueueStore::LIMIT_REASON
    end

    # The `work-queue enable` action that asks for new limits: one `needs` entry per limit set, each
    # suggesting the old figure, so a script that follows next actions can't lift or remove a limit by itself.
    #
    # @param limits [Hash, nil] the stored limits (`max_runs`, `max_tokens`) or a reading (as `refuse` gives
    #   for a queue paused at its limit, so the figures of its `paused.detail` do too). With neither limit
    #   known, `needs` holds `max_runs` alone with no suggestion, so it is never empty.
    # @param flags [Array<String>] the flags that address the queue
    # @param why [String] why the action is offered
    # @return [Hash] the next action
    def self.enable_action(limits, flags, why:)
      runs, tokens = allowed_of(limits)
      needs = []
      needs << NextAction.need("max_runs", "--max-runs", "min" => 1, **suggestion(runs)) if runs
      needs << NextAction.need("max_tokens", "--max-tokens", "min" => 1, **suggestion(tokens)) if tokens
      needs << NextAction.need("max_runs", "--max-runs", "min" => 1) if needs.empty?
      NextAction.build(ENABLE, *flags, needs: needs, why: why)
    end

    # @param action [Hash] an action from {.enable_action}
    # @return [String] the action as a command, such as `workspace work-queue enable --max-runs N --name x`;
    #   for an off queue it adds that without the flags the limits are removed. With a block, what the block
    #   makes of the command, ended by a full stop, takes the command's place
    # @yieldparam command [String] the command
    # @yieldreturn [String] a sentence with the command in it, without its full stop
    def self.enable_hint(action)
      flags = action["needs"].map { |need| "#{need["flag"]} N" }
      command = ["workspace", action["action"], *flags, *action["args"]].join(" ")
      off = action["why"] == OFF_WITH_LIMITS
      return command unless off || block_given?
      "#{block_given? ? yield(command) : command}.#{" Without the limit flags its limits are removed." if off}"
    end

    # @param reading [Hash] a reading
    # @return [String] such as `2 of 2 runs, at least 900000 tokens (1 attempt with no recorded tokens)`
    def self.text(reading)
      runs = reading["runs"]
      tokens = reading["tokens"]
      missing = tokens["uncounted"].to_i
      token_part = [tokens["used"], ("of #{tokens["allowed"]}" if tokens["allowed"]), "tokens"].compact.join(" ")
      token_part = "at least #{token_part}" if missing > 0
      run_part = "#{runs["used"]} #{(runs["used"] == 1) ? "run" : "runs"}"
      run_part = "#{runs["used"]} of #{runs["allowed"]} runs" if runs["allowed"]
      text = "#{run_part}, #{token_part}"
      return text unless missing > 0
      "#{text} (#{missing} #{(missing == 1) ? "attempt" : "attempts"} with no recorded tokens)"
    end

    def self.allowed_of(source)
      return [nil, nil] unless source.is_a?(Hash)
      if source["runs"].is_a?(Hash)
        [source["runs"]["allowed"], source.dig("tokens", "allowed")]
      else
        source.values_at("max_runs", "max_tokens")
      end
    end
    private_class_method :allowed_of

    def self.suggestion(value)
      value.is_a?(Integer) ? {"suggested" => value} : {}
    end
    private_class_method :suggestion

    private

    def row(detail, action)
      {"reason" => WorkQueueStore::LIMIT_REASON, "limits" => detail, "next_actions" => [action]}.compact
    end

    def reached?(limits, runs, tokens)
      (!limits["max_runs"].nil? && runs >= limits["max_runs"]) ||
        (!limits["max_tokens"].nil? && tokens >= limits["max_tokens"])
    end

    # [tokens, uncounted] of one counted run: its run file when it can be read, else its stored figures,
    # else one attempt with no recorded tokens.
    def figures_of(entry)
      run = read_run(entry["run_id"])
      tally = run && WorkflowBudget.tally(run, live: !ended?(run))
      return [tally["used"], tally["uncounted"]] if tally
      return [entry["tokens"], entry["uncounted"].to_i] if entry["tokens"]
      [0, 1]
    end

    def read_run(id)
      @run_store.run(id)
    rescue
      nil
    end

    def ended?(run)
      RunLiveness::TERMINAL_STATES.include?(run.state)
    end
  end
end
