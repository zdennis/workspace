require "time"

module Workspace
  # Reads the run files of one workflow, going and finished, into the per-step figures `workflow stats`
  # shows. It reads and writes nothing else: no lock, no daemon, no tmux. A run archived earlier shows only
  # what its file kept, and the archive holds the newest finished runs (`workflows.archive.keep_runs`), so a long
  # window may cover fewer runs than were made.
  #
  # An attempt is counted by its stored `outcome`:
  # - `passed`, `failed` and `overridden` are the attempts that ran and ended. `attempts` is `passed + failed + overridden`.
  #   `overridden` is a guard stop a person accepted with `workflow resume --accept-guard`: the step's work counts as
  #   done and ran, but it is never a pass, so it is not in `passed`.
  # - `not_delivered` (and an attempt marked `redelivered`, which is an undelivered one typed again) never
  #   reached the agent, so it did no work: it is counted apart and left out of the pass counts, the median
  #   and the tokens.
  # - `unfinished` is any other attempt (no outcome yet because it is still going, it ended `checks_passed` and
  #   waits for its review round to rewrite it as `passed` or `failed`, it was replaced
  #   without ending, a cancel or kill closed it with outcome `cancelled`,
  #   or its agent crashed or its pane went away and it closed as `interrupted`, which a retry with `retry_of` follows).
  #   It is counted apart and left out of everything else, its `ended_at` included: it never enters the median.
  #
  # `median_seconds` is the middle `ended_at - started_at` of the `passed`, `failed` and `overridden` attempts that have both
  # times. `resumes` counts the `run_resumed` events in the run's history, each on the step it resumed (the
  # `from` step of a `resume --from`, else the step the run stood at); one with neither is in
  # `unattributed_resumes`. A history is read for every run in the window; a resume does not say whether
  # it followed a failed delivery.
  #
  # Tokens follow {WorkflowBudget}: input, output and cache creation tokens of the main thread and its in-step
  # sub-agents, and of each review round the attempt went through, never cache reads. For each run, a step's figure is the sum over the attempts the budget counts: `passed`,
  # `failed`, `overridden` and also `unfinished` ones that ended without passing or failing (a cancel, an `interrupted` attempt, a `resume --from`), so the tokens
  # spent on a cancelled attempt are not lost; not an attempt still going, and not an undelivered one.
  # A run where any of those attempts (or their rounds) has a null `usage` is `runs_uncounted` for that step, not a smaller
  # number; `mean` is over `runs_counted` only and is nil when there are none.
  class WorkflowStats
    # @param store [Workspace::WorkflowRunStore] reads the run files and their histories
    # @param clock [#call] returns the current Time
    # @param loader [Workspace::WorkflowRunLoader] the run loading shared with `workflow compare`
    def initialize(store:, clock: -> { Time.now }, loader: WorkflowRunLoader.new(store: store, clock: clock))
      @loader = loader
    end

    # @param workflow [String]
    # @param last [Numeric, nil] see {WorkflowRunLoader#load}
    # @param include [#call, nil] see {WorkflowRunLoader#load}
    # @param loaded [Hash, nil] the answer of {WorkflowRunLoader#load}, when the caller has read it already
    # @param resumes [#call, nil] given a run, its {WorkflowRunLoader#resumes}; for a caller that keeps the answers (default: the loader)
    # @return [Hash{String=>Object}] "runs" (how many were read), "unreadable" (files that are no run, plus runs whose
    #   content was the wrong shape), "undated", "steps" (one row per step: "step", "attempts", "passed", "failed", "overridden",
    #   "not_delivered", "unfinished", "median_seconds", "resumes", "tokens_from_unfinished" (unfinished attempts whose tokens are in the mean), "tokens" => {"mean", "runs_counted", "runs_uncounted"})
    #   in the order of the newest run's definition then the others, and "unattributed_resumes"
    def read(workflow:, last: nil, include: nil, loaded: nil, resumes: nil)
      resumes ||= ->(each) { @loader.resumes(each) }
      loaded ||= @loader.load(workflow: workflow, last: last, include: include)
      rows = {}
      unattributed = 0
      malformed = 0
      used = 0
      first_ids = nil
      loaded["runs"].each do |stored|
        raise TypeError, "a run is a Hash" unless stored.is_a?(Hash) || stored.is_a?(WorkflowRun)
        run = WorkflowRun.from_h(stored)
        row_ids = step_ids(run)
        found = tally(run)
        resumed = resumes.call(run)
      rescue NoMethodError, TypeError, ArgumentError, Workspace::Error
        malformed += 1
      else
        used += 1
        first_ids ||= row_ids
        (row_ids + found.keys + resumed.keys).uniq.each { |id| rows[id] ||= blank(id) }
        found.each { |id, tallied| merge(rows[id], tallied) }
        resumed.each { |id, count| id ? rows[id]["resumes"] += count : unattributed += count }
      end
      steps = order(rows, first_ids || []).map { |row| finish(row) }
      {"runs" => used, "unreadable" => loaded["unreadable"] + malformed, "undated" => loaded["undated"], "steps" => steps, "unattributed_resumes" => unattributed}
    end

    # A step's attempts whose stored entry is a Hash.
    #
    # @param step [WorkflowRun::Step]
    # @return [Array<WorkflowRun::Attempt>]
    def self.stored_attempts(step)
      stored = Array(step.to_h["attempts"])
      step.attempts.each_with_index.select { |_, index| stored[index].is_a?(Hash) }.map(&:first)
    end

    # How one attempt counts: `:passed`, `:failed` and `:overridden` by its stored outcome, `:not_delivered` for one that never
    # reached the agent (or was typed again), `:unfinished` for anything else.
    #
    # @param attempt [WorkflowRun::Attempt, Hash{String=>Object}]
    # @return [Symbol]
    def self.kind_of(attempt)
      attempt = WorkflowRun::Attempt.from_h(attempt) unless attempt.is_a?(WorkflowRun::Attempt)
      return :not_delivered if attempt.outcome == "not_delivered" || attempt.redelivered == true
      case attempt.outcome
      when "passed" then :passed
      when "failed" then :failed
      when "overridden" then :overridden
      else :unfinished
      end
    end

    # {WorkflowBudget}'s rule, so a run's tokens here match its budget's `used`: every attempt but a not_delivered one,
    # ended without an outcome too (a cancel or `resume --from`), but not the one still going. A redelivered attempt
    # did no work and is also left out.
    #
    # @param run [WorkflowRun]
    # @param id [String] the step id
    # @param attempts [Array<WorkflowRun::Attempt>] the step's attempts, as `run.step(id).attempts` gives them
    # @param attempt [WorkflowRun::Attempt] one of the objects in +attempts+, not a copy (the going attempt is found by identity with the last)
    # @return [Boolean]
    def self.tokens_count?(run, id, attempts, attempt)
      return false unless WorkflowBudget.counted_attempt?(attempt) && kind_of(attempt) != :not_delivered
      going = !WorkflowRunStore::TERMINAL_STATES.include?(run.state) && id == run.current && attempt.equal?(attempts.last) && attempt.outcome.nil?
      !going
    end

    private

    def order(rows, first)
      (first + rows.keys).uniq.filter_map { |id| rows[id] }
    end

    def blank(id)
      {"step" => id, "attempts" => 0, "passed" => 0, "failed" => 0, "overridden" => 0, "not_delivered" => 0, "unfinished" => 0,
       "durations" => [], "unfinished_tokens" => 0, "resumes" => 0, "token_sums" => [], "runs_uncounted" => 0}
    end

    def merge(row, tallied)
      %w[passed failed overridden not_delivered unfinished].each { |key| row[key] += tallied[key] }
      row["durations"].concat(tallied["durations"])
      row["unfinished_tokens"] += tallied["unfinished_tokens"]
      case tallied["tokens"]
      when Integer then row["token_sums"] << tallied["tokens"]
      when :uncounted then row["runs_uncounted"] += 1
      end
    end

    def finish(row)
      counted = row["token_sums"]
      {"step" => row["step"], "attempts" => row["passed"] + row["failed"] + row["overridden"], "passed" => row["passed"], "failed" => row["failed"],
       "overridden" => row["overridden"],
       "not_delivered" => row["not_delivered"], "unfinished" => row["unfinished"], "median_seconds" => median(row["durations"]),
       "resumes" => row["resumes"], "tokens_from_unfinished" => row["unfinished_tokens"],
       "tokens" => {"mean" => counted.empty? ? nil : counted.sum.fdiv(counted.size).round, "runs_counted" => counted.size, "runs_uncounted" => row["runs_uncounted"]}}
    end

    def median(values)
      return nil if values.empty?
      sorted = values.sort
      middle = sorted.size / 2
      value = sorted.size.odd? ? sorted[middle] : (sorted[middle - 1] + sorted[middle]).fdiv(2)
      value.round
    end

    def step_ids(run)
      defined = Array(run.definition&.dig("steps")).grep(Hash).filter_map { |each| each["id"] if each["id"].is_a?(String) }
      (defined + run.steps.keys).uniq
    end

    # Per step id: counts, durations and the run's token figure (an Integer, :uncounted, or nil with nothing finished).
    def tally(run)
      # A `skipped` step has no attempts, so it adds nothing here: stats count attempts, and a skip is neither a pass nor a failure.
      run.steps.to_h do |id, step|
        attempts = self.class.stored_attempts(step)
        t = {"passed" => 0, "failed" => 0, "overridden" => 0, "not_delivered" => 0, "unfinished" => 0, "durations" => [], "unfinished_tokens" => 0}
        paid = []
        attempts.each do |attempt|
          kind = kind_of(attempt)
          t[kind.to_s] += 1
          if %i[passed failed overridden].include?(kind)
            seconds = seconds_of(attempt)
            t["durations"] << seconds if seconds
          end
          paid << attempt if self.class.tokens_count?(run, id, attempts, attempt)
        end
        t["unfinished_tokens"] = paid.count { |attempt| kind_of(attempt) == :unfinished && WorkflowBudget.attempt_tokens(attempt) }
        sums = paid.map { |attempt| WorkflowBudget.attempt_tokens(attempt) }
        t["tokens"] = if paid.empty? then nil
        elsif sums.all? then sums.sum
        else :uncounted
        end
        [id, t]
      end
    end

    def kind_of(attempt) = self.class.kind_of(attempt)

    def seconds_of(attempt)
      started = @loader.time_of(attempt.started_at)
      ended = @loader.time_of(attempt.ended_at)
      return nil unless started && ended && ended >= started
      ended - started
    end
  end
end
