require "time"

module Workspace
  # Reads the attempts a stored run recorded (see {WorkflowAttemptRecord}) into the rows
  # `workflow attempts` shows. It reads the run hash it is given and writes nothing. A run
  # stored before a key existed has no such key: the row holds `nil` for it, never an error.
  class WorkflowAttempts
    # The `check` keys a row carries.
    CHECK_KEYS = %w[command log started_at ended_at exit_code timed_out].freeze

    # @param run [WorkflowRun, Hash{String=>Object}] a stored run, going or finished
    # @param step [String, nil] only this step's attempts (and the reasons held outside any attempt for it)
    # @return [Hash{String=>Object}] `"attempts"`, one row per attempt in the order they began, and
    #   `"unowned_reasons"`, the run's own `reasons` (waits that had no attempt to own them, each with a
    #   `step`), oldest first
    # @raise [Workspace::Error] code `unknown_step` when +step+ is not one of the run's steps
    def read(run, step: nil)
      run = WorkflowRun.from_h(run)
      ids = step_ids(run)
      if step && !ids.include?(step)
        raise Workspace::Error.new("Run #{run.id} has no step #{step.to_s[0, 60].inspect}. Its steps: #{ids.join(", ")}.",
          code: "unknown_step", details: {"run_id" => run.id, "step" => step.to_s[0, 60], "steps" => ids})
      end
      rows = ids.each_with_index.flat_map do |id, index|
        next [] if step && id != step
        attempts_of(run, id).map { |attempt| [row(id, attempt), index] }
      end
      rows = rows.sort_by { |each, index| [each["started_at"].to_s, index, each["attempt"].to_i] }.map(&:first)
      unowned = Array(run.reasons).grep(Hash).select { |each| step.nil? || each["step"] == step }
      {"attempts" => rows, "unowned_reasons" => unowned.map { |each| each.slice("step", "code", "since", "until") }
        .sort_by { |each| each["since"].to_s }}
    end

    private

    def step_ids(run)
      defined = Array(run.definition&.dig("steps")).grep(Hash).filter_map { |each| each["id"] }
      (defined + run.steps.keys).uniq
    end

    def attempts_of(run, id)
      step = run.step(id)
      return [] unless step
      stored = Array(step.to_h["attempts"])
      step.attempts.each_with_index.select { |_, index| stored[index].is_a?(Hash) }.map(&:first)
    end

    def row(step, attempt)
      check = attempt.check.is_a?(Hash) ? attempt.check.slice(*CHECK_KEYS) : nil
      {"step" => step, "attempt" => attempt.n, "outcome" => attempt.outcome, "code" => attempt.code,
       "started_at" => attempt.started_at, "ended_at" => attempt.ended_at,
       "agent" => attempt.agent, "session" => attempt.session, "head" => attempt.head,
       "definition_sha256" => attempt.definition_sha256, "prompt_sha256" => attempt.prompt_sha256,
       "packs" => attempt.packs, "outputs" => attempt.outputs, "check" => check,
       "reported" => attempt.reported, "proofs" => attempt.proofs, "usage" => attempt.usage, "evidence" => attempt.evidence, "reasons" => attempt.reasons,
       "warnings" => attempt.warnings, "rounds" => attempt.rounds, "refusal" => attempt.refusal,
       "redelivered" => (attempt.redelivered == true) ? true : nil,
       "review" => review_summary(attempt), "review_outcome" => attempt.review_outcome, "reviews" => attempt.reviews,
       "retry_of" => attempt.retry_of.is_a?(Integer) ? attempt.retry_of : nil}.merge(status_report_row(attempt))
    end

    def status_report_row(attempt)
      report = WorkflowReportedStatus.shown(attempt.status_report)
      report ? {"status_report" => report} : {}
    end

    # The verdicts of a reviewed attempt in a line (`2/3 approve, skeptic comment`): the approvals of the verdict
    # rows it kept, then each reviewer whose verdict blocks (a stored row's word read through
    # {WorkflowReviewTally.verdict_alias}, so an older run's `reject` reads as `comment`); nil for an attempt with
    # none. A reviewer that gave no verdict (a row with `problem`) is counted in the total and named after
    # `no verdict`.
    def review_summary(attempt)
      rows = Array(attempt.reviews).grep(Hash)
      return nil if rows.empty?
      words = rows.map { |each| WorkflowReviewTally.verdict_alias(each["verdict"]) }
      approved = words.count("approve")
      blocked = words.each_index.select { |index| words[index] == "comment" }.map { |index| "#{rows[index]["reviewer"]} comment" }
      missing = words.each_index.select { |index| words[index].nil? }.map { |index| rows[index]["reviewer"] }
      parts = ["#{approved}/#{rows.size} approve"] + blocked
      parts << "no verdict: #{missing.join(", ")}" unless missing.empty?
      parts.join(", ")
    end
  end
end
