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

    private

    def append_summary(run)
      @summary_log.add([summary_of(run)])
    rescue => e
      warn_log_problem("could not write the summary of run #{run.id} (#{e.message})")
    end

    def summary_of(run)
      WorkflowRunSummary.build(run, resumes: @loader.resumes(run), workspace_version: @workspace_version)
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
