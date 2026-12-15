require "time"

module Workspace
  # The runs `workflow status --needs-me` lists: the rows {WorkflowStatus} already built, narrowed to the
  # ones that wait for a person, each with the first of its own `actions` as the next command. It keeps no
  # table of its own from a reason to a command and reads nothing outside the rows.
  #
  # A going run with a shown reason is listed, so a reason code added later shows up here until it is
  # named in {CLEARS_BY_ITSELF}. Left out: `turn_ended_background` (a hold for background tasks), a
  # `retry_backoff` whose resume needs no other pane (the wait ends alone), and a `waiting_lock` for less
  # than {LOCK_WAIT_LIMIT} seconds, or with no `since` (a holder that does not let go in that time is stuck).
  # A `paused` run is listed too: it waits for a person to `unpause`, and `paused` is not in {CLEARS_BY_ITSELF}.
  # A lock wait with nothing but `cancel` to offer has a null `next_action`. A run with no reason is listed when {WorkflowStatus} reports it `stuck`. A run that is working or
  # parked has neither and is not listed.
  class WorkflowNeedsMe
    # Reason codes that end without anyone acting.
    CLEARS_BY_ITSELF = %w[turn_ended_background retry_backoff].freeze

    # Seconds a run may queue for a lock before it is listed.
    LOCK_WAIT_LIMIT = 30 * 60

    # @param clock [#call] returns the current Time
    def initialize(clock: -> { Time.now })
      @clock = clock
    end

    # The one rule for whether a stored stop reason waits for a person, shared with the digest.
    #
    # @param code [String] the reason's code
    # @param since [Time, nil] when the reason began
    # @param now [Time]
    #   Known gap: this rule counts every `retry_backoff` as clearing by itself, while {#rows} lists one whose
    #   resume needs a pane (it reads the reason's actions); the digest has no actions, so it never lists it.
    # @return [Boolean] false for {CLEARS_BY_ITSELF}, and for a `waiting_lock` within {LOCK_WAIT_LIMIT} or with no `since`
    def self.stopped?(code, since:, now:)
      return false if CLEARS_BY_ITSELF.include?(code)
      return !since.nil? && now - since > LOCK_WAIT_LIMIT if code == "waiting_lock"
      true
    end

    # @param runs [Array<Hash>] rows as {WorkflowStatus#runs} returns them
    # @return [Array<Hash>] one row per run that needs the person, longest wait first, a wait with no known start last:
    #   "run", "workflow", "workspace", "step", "attempt", "code" (the reason's code, or `stalled` / `idle`),
    #   "kind" (a `waiting_you` reason's kind, else null), "gate_file" (a gate's note as {WorkflowGateNote} found it, else null), "detail" (the failing check's code, a stall's cause, `turn_stuck` for a line that was not typed, or may not have arrived, in a pane whose agent looks hung, else null),
    #   "repeated" (true) and "repeated_attempts" (each one's "attempt" and "log") for a `failed_check` that stopped on the same failure again, else absent,
    #   "since" (ISO 8601 or null), "waiting_seconds" (whole seconds or null), "next_action" (the first of "actions"),
    #   "actions" (all, as {WorkflowStatus} gives them), and, for a step of a fan_out group only, "group" (its id) and
    #   "group_state" (as {WorkflowStatus} derives it), so several rows of one run can be told apart from an ordinary step's. "next_action" is a suggestion for a person who has read the run:
    #   a program must not run it unattended (approving a gate or cancelling a run is the person's call)
    def rows(runs)
      found = runs.flat_map { |run| [row(run), *sibling_rows(run)] }.compact
      found.sort_by { |each| [each["since"] ? 0 : 1, each["since"].to_s, each["run"]] }
    end

    private

    # One row for each fan_out sibling that waits for a person and is not the run's cursor (the cursor's is {#row}):
    # {WorkflowStatus} gives a sibling under way its own `reason`, `stuck` and `attempt` in its `steps` entry.
    def sibling_rows(run)
      return [] if WorkflowRunStore::TERMINAL_STATES.include?(run["state"])
      cursor = run.dig("current", "step")
      Array(run["steps"]).filter_map do |entry|
        next unless entry.is_a?(Hash) && entry["group"] && entry.key?("flags") && entry["id"] != cursor
        row(run, entry.merge("step" => entry["id"]))
      end
    end

    def row(run, current = run["current"] || {})
      return nil if WorkflowRunStore::TERMINAL_STATES.include?(run["state"])
      reason = current["reason"]
      stuck = current["stuck"]
      source = reason || stuck
      return nil unless source
      return nil if stuck && !reason && %w[scheduled restarting].include?(current.dig("infra_retry", "state"))
      since = parse(source["since"])
      return nil unless needs_person?(reason, stuck, since)
      actions = Array(source["actions"])
      details = reason&.fetch("details", nil) || {}
      {"run" => run["id"], "workflow" => run["workflow"], "workspace" => run["workspace"], "step" => current["step"], "attempt" => current["attempt"],
       "code" => source["code"], "kind" => details["kind"], "gate_file" => details["gate_file"], "detail" => reason ? detail_of(details) : stuck["cause"],
       "since" => since&.utc&.iso8601, "waiting_seconds" => since && [(@clock.call - since).to_i, 0].max,
       "next_action" => next_action(source, actions), "actions" => actions}.merge(repeat_fields(reason, details)).merge(group_fields(run, current))
    end

    # "repeated" and "repeated_attempts" of a `failed_check` that stopped on a repeat, else nothing.
    def repeat_fields(reason, details)
      return {} unless reason && reason["code"] == "failed_check" && details["repeated"] == true && details["repeated_attempts"].is_a?(Array)
      {"repeated" => true, "repeated_attempts" => details["repeated_attempts"]}
    end

    def detail_of(details) = details["turn_stuck"] ? WorkflowTurnStuck::CAUSE : (details["code"] || details["cause"])

    # "group" and "group_state" of the step's `steps` entry when it belongs to a fan_out group, else nothing.
    def group_fields(run, current)
      entry = current["group"] ? current : Array(run["steps"]).find { |each| each.is_a?(Hash) && each["id"] == current["step"] }
      return {} unless entry.is_a?(Hash) && entry["group"]
      {"group" => entry["group"], "group_state" => entry["group_state"]}
    end

    # The first action; for a lock wait never a bare cancel, which would end a run for waiting in a queue.
    def next_action(source, actions)
      first = actions.first
      (source["code"] == "waiting_lock" && first && first["action"] == "workflow cancel") ? nil : first
    end

    def needs_person?(reason, stuck, since)
      return true if stuck && !reason
      case reason["code"]
      when "retry_backoff" then Array(reason["actions"]).first&.fetch("needs", [])&.any? { |need| need["name"] == "pane" } || false
      else self.class.stopped?(reason["code"], since: since, now: @clock.call)
      end
    end

    def parse(time)
      Time.iso8601(time) if time.is_a?(String)
    rescue ArgumentError
      nil
    end
  end
end
