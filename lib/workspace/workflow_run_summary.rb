module Workspace
  # One finished run as a single permanent line: ids, hashes, codes, times and counts only, never agent or
  # reviewer text. Pure; the rules for attempts, tokens and versions are the ones {WorkflowStats},
  # {WorkflowBudget} and {WorkflowDefinition} already hold. Unknown is nil, never 0.
  module WorkflowRunSummary
    SCHEMA_VERSION = 1

    # @param run [WorkflowRun, Hash{String=>Object}] a finished run
    # @param resumes [Hash{String,nil=>Integer}, Integer, nil] the run's `run_resumed` counts (as
    #   {WorkflowRunLoader#resumes} gives them) or their total; nil when unknown
    # @param workspace_version [String, nil] the workspace version that wrote the line; nil when unknown
    # @return [Hash{String=>Object}] the summary; `id` is its first key
    def self.build(run, resumes:, workspace_version: nil)
      run = WorkflowRun.from_h(run)
      rows = run.steps.map { |id, step| step_row(run, id, step) }
      attempts = run.steps.values.flat_map { |step| WorkflowStats.stored_attempts(step) }
      counted = rows.filter_map { |row| row["tokens"] }
      {
        "id" => run.id,
        "schema_version" => SCHEMA_VERSION,
        "workflow" => run.workflow,
        "definition_sha256" => run.definition_sha256,
        "definition_version" => WorkflowDefinition.version(run.definition),
        "workspace_version" => workspace_version,
        "packs" => packs(attempts),
        "workspace" => run.workspace,
        "project" => run.project,
        "created_at" => run.created_at,
        "started_at" => run.started_at,
        "ended_at" => run.ended_at,
        "outcome" => run.state,
        "failure" => failure(run.failure),
        "cancelled_by" => run.cancelled_by,
        "attempts" => rows.sum { |row| row["attempts"] },
        "resumes" => resume_total(resumes),
        "tokens" => counted.empty? ? nil : counted.sum,
        "models" => models(attempts),
        "steps" => rows,
        "merge_commit" => (run.to_h["merge_commit"].is_a?(String) ? run.to_h["merge_commit"] : nil)
      }
    end

    # One step's row. `attempts` leaves out the ones never delivered. `tokens` adds the attempts that have a
    # count and is nil when none has one; `tokens_uncounted` says how many that should have one do not. A fan-out
    # sibling that shares another's usage (`usage_shared`) adds only its review rounds, so shared usage counts once.
    def self.step_row(run, id, step)
      stored = WorkflowStats.stored_attempts(step)
      codes = stored.select { |attempt| attempt.outcome == "failed" && attempt.code.is_a?(String) && !attempt.code.empty? }
        .each_with_object(Hash.new(0)) { |attempt, found| found[attempt.code] += 1 }
      sums = stored.select { |attempt| WorkflowStats.tokens_count?(run, id, stored, attempt) }.flat_map { |attempt| token_sums(attempt) }
      known = sums.compact
      {
        "id" => id,
        "attempts" => stored.count { |attempt| WorkflowStats.kind_of(attempt) != :not_delivered },
        "failure_codes" => codes.to_h,
        "tokens" => known.empty? ? nil : known.sum,
        "tokens_uncounted" => sums.count(nil)
      }
    end
    private_class_method :step_row

    def self.token_sums(attempt)
      return [WorkflowBudget.attempt_tokens(attempt)] unless attempt.to_h["usage_shared"]
      rounds = WorkflowBudget.rounds_of(attempt).map { |round| WorkflowBudget.tokens_of(round["usage"]) }
      return [] if rounds.empty?
      [rounds.all? ? rounds.sum : nil]
    end
    private_class_method :token_sums

    def self.packs(attempts)
      found = attempts.flat_map { |attempt| Array(attempt.packs) + WorkflowBudget.rounds_of(attempt).flat_map { |round| Array(round["packs"]) } }
      found.grep(Hash).filter_map { |pack| {"ref" => pack["ref"], "sha256" => pack["sha256"]} if pack["ref"].is_a?(String) }.uniq
    end
    private_class_method :packs

    def self.models(attempts)
      found = attempts.flat_map { |attempt| [attempt.agent] + WorkflowBudget.rounds_of(attempt).map { |round| round["agent"] } }
      found.filter_map { |agent| agent["model"] if agent.is_a?(Hash) && agent["model"].is_a?(String) && !agent["model"].empty? }.uniq
    end
    private_class_method :models

    def self.failure(stored)
      return nil unless stored.is_a?(Hash)
      {"step" => stored["step"], "attempt" => stored["attempt"], "code" => stored["code"]}
    end
    private_class_method :failure

    def self.resume_total(resumes)
      case resumes
      when Hash then resumes.values.grep(Integer).sum
      when Integer then resumes
      end
    end
    private_class_method :resume_total
  end
end
