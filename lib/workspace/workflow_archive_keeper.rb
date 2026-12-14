module Workspace
  # What happens once a run has finished and its lock is released: the run's summary line is appended, then
  # the archive is pruned by file time. Runs past `keep_runs` are deleted, each only after its summary line is
  # read back; runs past `keep_evidence` lose their evidence and are marked as pruned. It never raises, since
  # the run has already finished: a problem is one warning per cause, and the archive is left as it was.
  class WorkflowArchiveKeeper
    # @param store [WorkflowRunStore] the archive: ages, marker and delete
    # @param loader [WorkflowRunLoader] reads a run's resumes for its summary line
    # @param summary_log [WorkflowRunSummaryLog] the permanent summary lines
    # @param evidence [WorkflowEvidence] the evidence directories
    # @param limits [#call] answers `{runs:, evidence:}` (raises when the config can't be trusted)
    # @param event_log [#record] receives `workflow_run_pruned`
    # @param lock_path [String] the prune lock file, taken without waiting
    # @param workspace_version [String, nil] written on the lines this makes
    # @param error_output [IO] where warnings go
    def initialize(store:, loader:, summary_log:, evidence:, limits:, event_log:, lock_path:, workspace_version: nil,
      error_output: $stderr)
      @store = store
      @loader = loader
      @summary_log = summary_log
      @evidence = evidence
      @limits = limits
      @event_log = event_log
      @lock = FileLock.new(lock_path)
      @workspace_version = workspace_version
      @error_output = error_output
    end

    # @param run [WorkflowRun, Hash{String=>Object}] the run that just finished
    # @return [void]
    def call(run)
      @warned = []
      run = WorkflowRun.from_h(run)
      append_summary(run)
      limits = read_limits
      prune(limits, run.id) if limits
      nil
    rescue => e
      warn_once(:unexpected, "Warning: could not tidy the finished workflow runs (#{e.message}); they are being kept.")
      nil
    end

    # Builds the summary line of every archived run that has none and adds them in one append. A line counts as
    # present only when it parses: a damaged line is never proof, and a run whose id has only a damaged line can't
    # be added, so it counts as failed. The lines carry no workspace version, since the version that ran them is
    # unknown. Nothing is deleted.
    #
    # @return [Hash{Symbol=>Object}] `added`, `present`, `unreadable` (archived files that are not runs) and
    #   `failed` (runs whose line could not be built or written); they add up to the archived runs;
    #   and `unsummarised`, the ids behind the last two
    # @raise [Workspace::Error] when the summary file can't be read or written
    def backfill
      @warned = []
      ids = @store.archived_ids_by_age
      before = parsed(ids).keys
      todo = ids - before
      runs = todo.filter_map { |id| stored_run(id) }
      lines = runs.filter_map { |run| backfill_line(run) }
      added = @summary_log.add(lines)
      after = lines.empty? ? [] : parsed(lines.map { |line| line["id"] }).keys
      landed = lines.map { |line| line["id"] }.select { |id| after.include?(id) }
      fresh = added & landed
      {added: fresh.size, present: before.size + landed.size - fresh.size, unreadable: todo.size - runs.size,
       failed: runs.size - landed.size, unsummarised: todo - landed}
    rescue SystemCallError, IOError => e
      raise Workspace::Error.new("could not read or write #{@summary_log.path} (#{e.message})")
    end

    # @return [String] the summary file's path
    def summary_path
      @summary_log.path
    end

    private

    def append_summary(run)
      @summary_log.add([summary_of(run)])
    rescue => e
      warn_log_problem("could not write the summary of run #{run.id} (#{e.message})")
    end

    def summary_of(run, workspace_version: @workspace_version)
      counts = @loader.resumes(run)
      WorkflowRunSummary.build(run, resumes: (counts if @loader.history?(run)), workspace_version: workspace_version)
    end

    def backfill_line(run)
      summary_of(run, workspace_version: nil)
    rescue
      nil
    end

    def read_limits
      limits = @limits.call
      {runs: Integer(limits.fetch(:runs)), evidence: Integer(limits.fetch(:evidence))}
    rescue => e
      warn_once(:limits, "Warning: finished workflow runs are being kept until the config is fixed: #{e.message}")
      nil
    end

    # The run that just finished is left alone whatever its file time, since its caller may still read it.
    def prune(limits, finished_id)
      @lock.hold(nonblocking: true) do
        ids = @store.archived_ids_by_age
        delete_runs(ids.drop(limits[:runs]) - [finished_id])
        prune_evidence(ids.first(limits[:runs]).drop(limits[:evidence]) - [finished_id])
      end
    end

    # Deletes the runs whose summary line comes back parsed and keeps the rest.
    def delete_runs(ids)
      return if ids.empty?
      lines = proven_lines(ids)
      ids.each { |id| delete_run(id, lines[id]) if lines.key?(id) }
    end

    # The marker first, so a run whose delete stops halfway reads as pruned and not as missing its evidence; the
    # run file only once the evidence is gone, since no later pass looks at evidence that has no run.
    def delete_run(id, line)
      raise Workspace::Error.new("its evidence could not be marked as pruned") unless @store.mark_evidence_pruned(id)
      raise Workspace::Error.new("its evidence could not be removed") unless @evidence.remove(id)
      @store.delete_archived(id)
      @event_log.record(type: "workflow_run_pruned", project: line["workspace"],
        data: {"run" => id, "workflow" => line["workflow"], "ended_at" => line["ended_at"]})
    rescue => e
      warn_once(:delete, "Warning: could not delete the finished workflow run #{id} (#{e.message}); the next run that finishes tries again.")
    end

    # One read of the log for the batch; a run with no parsed line gets one built, written and read back before it
    # counts. A run file that can't be read is kept without a warning, which every later finish would repeat.
    #
    # @return [Hash{String=>Hash}] id => parsed line
    def proven_lines(ids)
      found = parsed(ids)
      runs = (ids - found.keys).filter_map { |id| stored_run(id) }
      return found if runs.empty?
      @summary_log.add(runs.filter_map { |run| buildable_summary(run) })
      found.merge!(parsed(runs.map(&:id)))
      kept = runs.map(&:id) - found.keys
      warn_log_problem("could not read back the summary of finished run #{kept.first}") if kept.any?
      found
    rescue => e
      warn_log_problem("could not read or write the summary lines (#{e.message})")
      found || {}
    end

    def stored_run(id)
      @store.run(id)
    rescue Workspace::Error
      nil
    end

    def buildable_summary(run)
      summary_of(run)
    rescue => e
      warn_log_problem("could not summarise finished run #{run.id} (#{e.message})")
      nil
    end

    def parsed(ids)
      @summary_log.entries(ids).each_with_object({}) { |line, by_id| by_id[line["id"]] = line if line.is_a?(Hash) }
    end

    def prune_evidence(ids)
      ids.each do |id|
        next unless @evidence.prunable?(id)
        next unless @store.mark_evidence_pruned(id)
        @evidence.prune(id)
      end
    end

    def warn_log_problem(text)
      warn_once(:summary_log, "Warning: #{text}; finished runs without a readable summary line are being kept.")
    end

    def warn_once(cause, message)
      return if @warned.include?(cause)
      @warned << cause
      Warn.puts(@error_output, message)
    rescue IOError, SystemCallError
      nil
    end
  end
end
