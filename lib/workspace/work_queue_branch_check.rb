require "time"

module Workspace
  # Says whether a run's checkout is as its work queue item found it: the branch the item started on is checked
  # out, HEAD is the commit the run's first attempt began at, no merge, rebase or other git operation is unfinished
  # (the next commit would complete it, though the tree is clean), and nothing is changed or untracked. Reads only;
  # it never moves, resets or stashes anything. Anything it cannot read counts as not safe.
  # A clean tree is what `git status` calls clean: files marked `--assume-unchanged` are not looked at.
  class WorkQueueBranchCheck
    # How many commits and paths the detail names.
    LIMIT = 20

    # The answer of one check.
    #
    # @!attribute [r] detail
    #   @return [Hash{String=>Object}] empty when safe; else `start`, `head`, `start_branch`, `branch`, `commits`,
    #     `paths`, `paths_total` and `problem` (`unreadable`, `operation`, `unknown_start`, `switched`, `commits`, `moved` or
    #     `dirty`), with `operation` (`merge`, `rebase`, `cherry_pick`, `revert` or `bisect`) while one is unfinished
    Result = Data.define(:safe, :detail) do
      # @return [Boolean]
      def safe? = safe
    end

    # @param git [Git] answers `head_name`, `rev_parse`, `status_entries`, `commits_since`,
    #   `operation_in_progress` and `rebase_in_progress?`
    # @param guard [WorkflowGuard] answers `operation_state`
    def initialize(git:, guard:)
      @git = git
      @guard = guard
    end

    # @param run [WorkflowRun] the item's run
    # @param branch [String, nil] the branch name `Git#head_name` gave when the item started (`HEAD` when detached)
    # @return [Result]
    def call(run, branch:)
      worktree = run.worktree
      start = start_commit(run)
      unless worktree.is_a?(String) && File.directory?(worktree)
        return unsafe("unreadable", start: start, start_branch: branch)
      end
      head = @git.rev_parse(worktree, "HEAD")
      current = @git.head_name(worktree)
      entries = @git.status_entries(worktree)
      under_way = @guard.operation_state(worktree)
      if head.nil? || current.nil? || entries.nil? || under_way == :unknown
        return unsafe("unreadable", start: start, start_branch: branch, head: head, branch: current)
      end

      commits = start ? (@git.commits_since(worktree, start, limit: LIMIT) || []) : []
      paths = entries.values.flatten.uniq
      problem = if under_way == :found then "operation"
      elsif start.nil? || branch.nil? then "unknown_start"
      elsif current != branch then "switched"
      elsif !commits.empty? then "commits"
      elsif head != start then "moved"
      elsif !paths.empty? then "dirty"
      end
      return Result.new(safe: true, detail: {}.freeze) unless problem

      detail = {"start" => start, "head" => head, "start_branch" => branch, "branch" => current, "commits" => commits,
                "paths" => paths.first(LIMIT), "paths_total" => paths.size, "problem" => problem}
      name = operation(worktree) if under_way == :found
      detail["operation"] = name if name
      Result.new(safe: false, detail: detail.freeze)
    end

    private

    # A stopped rebase keeps a cherry-pick's file too, so it is asked about first.
    def operation(worktree) = @git.rebase_in_progress?(worktree) ? "rebase" : @git.operation_in_progress(worktree)

    def unsafe(problem, start:, start_branch:, head: nil, branch: nil)
      detail = {"start" => start, "head" => head, "start_branch" => start_branch, "branch" => branch, "commits" => [],
                "paths" => [], "paths_total" => 0, "problem" => problem}
      Result.new(safe: false, detail: detail.freeze)
    end

    # The `head.before` of the run's earliest attempt by `started_at`, across all steps. Nil when it was not
    # recorded, or when any attempt's time can't be read: a later attempt's commit may already hold the run's work.
    def start_commit(run)
      first = run.steps.values.flat_map(&:attempts).min_by { |attempt| Time.iso8601(attempt.started_at.to_s) }
      before = first&.head.is_a?(Hash) ? first.head["before"] : nil
      before if before.is_a?(String) && before.match?(/\A\h+\z/)
    rescue ArgumentError
      nil
    end
  end
end
