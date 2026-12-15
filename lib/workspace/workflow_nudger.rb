require "rbconfig"
require "time"

module Workspace
  # The agent daemon's part in a workflow: when a turn ends in a pane bound
  # to a run, and every so often for a run nothing else would wake, it
  # starts `workspace workflow advance` as its own process and goes back to
  # serving hooks. The run's transitions (a check that takes twenty minutes,
  # a `/clear` and a typed line) happen there, never on the daemon's threads.
  # While the workspace has a going run, its tick also starts
  # `workspace workflow sweep --name WORKSPACE` the same way, at most once
  # every {SWEEP_INTERVAL} seconds, so stalled and timed-out steps are
  # recovered without the opt-in launchd sweep. With no going run it starts that sweep only when a run of the workspace
  # that ended within {WorkflowOwed::OWED_MAX_AGE} still owes a follow-up (an alert a crash lost), reading the archive at
  # most once every {SWEEP_INTERVAL} seconds. A going run whose budget has `action: interrupt` and whose step is
  # running also gets `workflow sweep --budget-only` at most every {BUDGET_SWEEP_INTERVAL} seconds, so a runaway step is
  # pressed within about a minute; it is left out on a tick that starts the full sweep, which covers it.
  #
  # Nothing here raises: a run that can't be woken shows as stuck in
  # `workflow status`, and the daemon keeps running.
  class WorkflowNudger
    # Seconds between two sweeps the tick starts for one workspace.
    SWEEP_INTERVAL = 300

    # Seconds between two budget-only sweeps the tick starts for one workspace.
    BUDGET_SWEEP_INTERVAL = 60

    # @param store [Workspace::WorkflowRunStore]
    # @param panes [Workspace::WorkflowPanes] names the run a pane is bound to
    # @param executable [String] path to `bin/workspace`
    # @param log_path [#call] the file a workspace's advance processes write to
    # @param spawner [#call] starts a detached process: `(argv, log)`; returns the thread that
    #   reaps it (`#pid`, `#value` a Process::Status), or nil when it can not be waited on
    # @param waiter [#call] given a block, runs it off the caller (default: a new Thread)
    # @param holder_alive [#call, nil] given a review round's delivery `holder`, whether that process still runs, so
    #   a lapsed round is woken only once its holder is gone (nil takes every holder as alive)
    # @param clock [#call] returns the current Time
    # @param downtime [Workspace::WorkflowDowntime, nil] beaten first on every tick (its heartbeat)
    # @param logger [Workspace::Logger]
    # @param error_output [IO] the daemon's log, for a run that can't be looked at
    def initialize(store:, panes:, executable:, log_path:, spawner: nil, waiter: nil, holder_alive: nil, clock: -> { Time.now }, downtime: nil, logger: Workspace::Logger.new, error_output: $stderr)
      @downtime = downtime
      @holder_alive = holder_alive
      @error_output = error_output
      @store = store
      @panes = panes
      @executable = executable
      @log_path = log_path
      @spawner = spawner || method(:spawn_detached)
      @waiter = waiter || ->(&block) { Thread.new(&block) }
      @clock = clock
      @logger = logger
      @last_sweep = {}
      @last_owed_scan = {}
      @last_budget_sweep = {}
      @last_reasons = {}
      @lock = Mutex.new
    end

    # @param workspace [String] the daemon's workspace
    # @param pane_id [String] the pane the main agent's turn ended in
    # @param turn_started [Time, nil] when that turn began, when it is known; lets the
    #   run tell its step's own turn from one that was under way before the step started
    # @param background [Array<Hash>, nil] the tasks (`"id"`, `"type"`) the Stop listed as still going
    # @param transcript_path [String, nil] the Stop hook's transcript; passed on as `--transcript-path` when it is a non-empty String
    # @param hook_log [Workspace::HookEventLog, nil] the workspace's log, given by the caller that holds it; nil writes nothing
    # @param on_exit [#call, nil] called with no arguments once the `workflow advance` this started has exited (at once
    #   when the spawner gives no thread to wait on), so the caller reads what that advance left; not called when no run was woken
    # @return [String, nil] the run that was woken; nil for a pane bound to none, or when the advance could not be started
    def turn_ended(workspace, pane_id, turn_started: nil, background: nil, transcript_path: nil, hook_log: nil, on_exit: nil)
      # A review pane's turn ends its round, so a pane bound in any role wakes its run.
      run_id = @panes.bound_on(pane_id)&.fetch(:run_id)
      return nil unless run_id
      # An author pane's binding names its step; the run uses it to tell a fan_out sibling's turn end from the cursor's.
      # A pane bound to a fan_out group whole (the run pane working on its subagent siblings) names the group instead:
      # the turn end judges every sibling still without an outcome.
      bound_step = @panes.step_on(pane_id) if @panes.respond_to?(:step_on)
      group = @panes.group_on(pane_id) if @panes.respond_to?(:group_on)
      step = if bound_step
        ["--step", bound_step]
      else
        (group ? ["--group", group] : [])
      end
      started = turn_started ? ["--turn-started", turn_started.utc.iso8601(3)] : []
      tasks = Array(background).flat_map { |task| ["--background-task", "#{task["type"]}:#{task["id"]}"] }
      transcript = (transcript_path.is_a?(String) && !transcript_path.empty?) ? ["--transcript-path", transcript_path] : []
      record(hook_log, "workflow_advance_started", pane_id, "run_id" => run_id, "cause" => "turn_ended")
      advance(workspace, run_id, hook_log, "--turn-ended", "--pane", pane_id, *step, *started, "--stopped-at", @clock.call.utc.iso8601(3), *tasks, *transcript, on_exit: on_exit)
      run_id
    rescue => e
      @logger.debug { "workflow: could not wake the run on #{pane_id} (#{e.class}: #{e.message})" }
      nil
    end

    # Wakes each of the workspace's runs that has a parked resume, waits for
    # a lock (a review round's `review.uses` too), or whose check or review
    # round never reported back, or whose review round has to be delivered again
    # ({WorkflowEngine.wakeable?}). Then, when the workspace has a going run and
    # no sweep started in the last {SWEEP_INTERVAL} seconds (or none yet), starts
    # `workflow sweep` for it; a failure there never stops the advances.
    #
    # Each wake and sweep is a line in the hook log. A run that is not woken is logged
    # only when its reason differs from the last tick's, and the memory of reasons keeps
    # only the runs still going.
    #
    # @param workspace [String] the daemon's workspace
    # @param hook_log [Workspace::HookEventLog, nil] the workspace's log, given by the caller that holds it; nil writes nothing
    # @return [Array<String>] the runs that were woken
    def tick(workspace, hook_log: nil)
      beat
      now = @clock.call
      runs = @store.going.select { |run| run.workspace == workspace }
      stops = downtime_stops(now)
      note_reasons(workspace, runs.map(&:id))
      woken = runs.filter_map do |run|
        # A fan_out sibling off the cursor wakes the run too, read on its own step and slots.
        wake = WorkflowEngine.wakeable?(run.to_h, now, alive: @holder_alive, stops: stops) ||
          WorkflowTransitions.step_wake(run.to_h, now, alive: @holder_alive, stops: stops)&.first
        reason = (wake || skip_reason(run.to_h)).to_s
        changed = reason_changed?(workspace, run.id, reason)
        unless wake
          record(hook_log, "workflow_run_skipped", nil, "run_id" => run.id, "reason" => reason) if changed
          next
        end
        record(hook_log, "workflow_advance_started", nil, "run_id" => run.id, "cause" => "tick", "reason" => reason)
        advance(workspace, run.id, hook_log)
        run.id
      rescue => e
        # One malformed run file must not stop the others from being woken.
        @error_output.puts "workflow: could not look at run #{run.id} (#{e.class}: #{e.message}); its run file may be malformed"
        nil
      end
      swept = sweep(workspace, runs, now, hook_log)
      budget_sweep(workspace, runs, now, hook_log, swept)
      woken
    rescue => e
      @logger.debug { "workflow: tick failed (#{e.class}: #{e.message})" }
      []
    end

    private

    # The heartbeat is a side record: a failure to write it must not skip the tick.
    def beat
      @downtime&.beat
    rescue => e
      @logger.debug { "workflow: could not beat the heartbeat (#{e.class}: #{e.message})" }
    end

    # Read once a tick, so a wake after downtime starts no advance for a clock the downtime stopped.
    def downtime_stops(now)
      @downtime&.spans(now) || []
    rescue => e
      @logger.debug { "workflow: could not read the downtime (#{e.class}: #{e.message})" }
      []
    end

    # With no going run the sweep starts only for ended runs that owe something. That archive read has its own
    # throttle, so an idle tick that finds nothing owed does not hold back the first sweep of a run that starts soon
    # after: `@last_sweep` is set only when a sweep is started.
    #
    # @return [Boolean] whether a full sweep was started on this tick
    def sweep(workspace, runs, now, hook_log)
      due = @lock.synchronize do
        last = @last_sweep[workspace]
        if last && now - last < SWEEP_INTERVAL
          false
        elsif runs.empty?
          scanned = @last_owed_scan[workspace]
          if scanned && now - scanned < SWEEP_INTERVAL
            false
          else
            @last_owed_scan[workspace] = now
            true
          end
        else
          # Recorded before the spawn, so a spawn that raises is not retried on every tick.
          @last_sweep[workspace] = now
          true
        end
      end
      return false unless due
      swept = runs.empty? ? owing_ended(workspace, now) : runs
      return false if swept.empty?
      @lock.synchronize { @last_sweep[workspace] = now }
      ids = swept.map(&:id)
      record(hook_log, "workflow_sweep_started", nil, "run_ids" => ids)
      started = @clock.call
      thread = @spawner.call([RbConfig.ruby, @executable, "workflow", "sweep", "--name", workspace], @log_path.call(workspace))
      record_exit(thread, hook_log, started, {"kind" => "sweep", "run_ids" => ids})
      true
    rescue => e
      @logger.debug { "workflow: could not start the sweep for #{workspace} (#{e.class}: #{e.message})" }
      true
    end

    # The workspace's runs that ended within {WorkflowOwed::OWED_MAX_AGE} and still hold an owed entry.
    def owing_ended(workspace, now)
      @store.finished_since(now - WorkflowOwed::OWED_MAX_AGE).select { |run| run.workspace == workspace && run.owed.any? }
    end

    # Starts `workflow sweep --budget-only` when this workspace's budget throttle has run out and a going run has a
    # budget with `action: interrupt` and a running step. The throttle is checked first, so a tick it has not run out on
    # looks at no run; a tick that started the full sweep restarts the throttle and starts nothing more.
    def budget_sweep(workspace, runs, now, hook_log, full_sweep_started)
      return if runs.empty?
      due = @lock.synchronize do
        last = @last_budget_sweep[workspace]
        # Recorded before the spawn, so a spawn that raises is not retried on every tick.
        (@last_budget_sweep[workspace] = now) unless last && now - last < BUDGET_SWEEP_INTERVAL
      end
      return unless due && !full_sweep_started
      watched = runs.select { |run| interrupt_budget_running?(run) }
      return if watched.empty?
      ids = watched.map(&:id)
      record(hook_log, "workflow_sweep_started", nil, "run_ids" => ids)
      started = @clock.call
      thread = @spawner.call([RbConfig.ruby, @executable, "workflow", "sweep", "--name", workspace, "--budget-only"], @log_path.call(workspace))
      record_exit(thread, hook_log, started, {"kind" => "sweep", "run_ids" => ids})
    rescue => e
      @logger.debug { "workflow: could not start the budget sweep for #{workspace} (#{e.class}: #{e.message})" }
    end

    # The cursor's step, or a fan_out sibling under way, is running.
    def interrupt_budget_running?(run)
      WorkflowDefinition.budget(run.definition)&.fetch("action", nil) == "interrupt" &&
        WorkflowTransitions.step_views(run.to_h).any? { |view| run.steps[view["current"]]&.state == "running" }
    rescue KeyError, TypeError
      false
    end

    # Why a run that nothing wakes is left alone, as far as its stored state says.
    def skip_reason(run)
      return "paused" if run["paused"]
      WorkflowRun.slot_dig(run, run["current"], "reason", "code") || "not_due"
    end

    # Forgets this workspace's runs that are no longer going, so the memory does not grow with every run seen.
    def note_reasons(workspace, going_ids)
      @lock.synchronize { @last_reasons.delete_if { |(name, id), _| name == workspace && !going_ids.include?(id) } }
    end

    # Whether the run's reason differs from the last tick's; remembers it.
    def reason_changed?(workspace, run_id, reason)
      @lock.synchronize do
        changed = @last_reasons[[workspace, run_id]] != reason
        @last_reasons[[workspace, run_id]] = reason
        changed
      end
    end

    # A decision line is a side record: it never stops the decision it describes.
    def record(hook_log, type, pane_id, fields)
      hook_log&.append(type, pane_id, fields)
    rescue => e
      @logger.debug { "workflow: could not log #{type} (#{e.class}: #{e.message})" }
    end

    def advance(workspace, run_id, hook_log, *flags, on_exit: nil)
      started = @clock.call
      thread = @spawner.call([RbConfig.ruby, @executable, "workflow", "advance", run_id, *flags], @log_path.call(workspace))
      record_exit(thread, hook_log, started, {"kind" => "advance", "run_id" => run_id}, on_exit: on_exit)
    end

    # Logs how a started process ended, to the log its decision line went to, then calls +on_exit+. No thread,
    # no line, and +on_exit+ is called at once; the thread is only read, never waited on with Process.wait.
    def record_exit(thread, hook_log, started, fields, on_exit: nil)
      return exited(on_exit) unless thread
      return unless hook_log || on_exit
      @waiter.call do
        status = thread.value
        if hook_log
          ended = {"pid" => thread.pid}
          status.signaled? ? ended["signal"] = Signal.signame(status.termsig) : ended["exit_code"] = status.exitstatus
          record(hook_log, "workflow_process_exited", nil, fields.merge(ended, "seconds" => (@clock.call - started).round(1)))
        end
      rescue => e
        @logger.debug { "workflow: could not read how the process ended (#{e.class}: #{e.message})" }
      ensure
        exited(on_exit)
      end
    end

    # The caller's follow-up never stops the nudger.
    def exited(on_exit)
      on_exit&.call
    rescue => e
      @logger.debug { "workflow: the follow-up after an advance failed (#{e.class}: #{e.message})" }
    end

    def spawn_detached(argv, log)
      # The daemon may have been started from a pane: that pane is not this process's caller.
      Process.detach(Process.spawn({"TMUX_PANE" => nil}, *argv, in: File::NULL, out: [log, "a"], err: [log, "a"]))
    end
  end
end
