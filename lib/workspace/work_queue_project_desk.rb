require "rbconfig"

module Workspace
  # The agent daemon's part in a project's work queue: a sibling of {WorkQueueDesk} — that file is
  # untouched — that starts `workspace work-queue advance --project PROJECT` ({WorkQueueProjectAdvance})
  # as its own process, the very pass a person runs ({Commands::WorkQueue#project_pass}), so a start
  # never runs on the daemon's threads. Every workspace of the project's daemon builds one over the
  # same project queue file (`Config#project_work_queue_path`), and all of them are triggered the same
  # way the per-workspace desk is:
  #
  # - {#turn_ended}: a main agent's turn ended (and the `workflow advance` it woke has exited).
  # - {#scan}: the session monitor's scan (`agentd.poll_interval`), the backstop.
  #
  # The store's flock serializes the claim across the daemons, so two of these starting one pass only
  # ever run the project's pass twice, the second over what the first left. At most one pass runs at a
  # time per desk; a turn end that arrives while one runs starts another right after it. A queue with
  # no items starts none. A scan starts one only when the queue file's revision or the run it waits on
  # changed since the last pass ended, or, with an item current or a queued item's need unmet ({WorkQueueNeeds.timed?}), {BACKSTOP} seconds have gone by (a
  # park's time running out changes no file). Whether the queue is on, paused or blocked is the pass's
  # own question.
  #
  # Nothing here raises: a pass that can't be started is logged at debug and tried again on the next ask.
  class WorkQueueProjectDesk
    # Seconds after which a scan starts a pass for a current item, or for a queued item with an unmet need, even when
    # nothing it reads has changed.
    BACKSTOP = 60

    # @return [String] the project the desk starts a pass for
    attr_reader :project

    # @return [Array<String>] the member workspaces a going run blocks a start in
    attr_reader :members

    # @param project [String] the project's name, the pass's `--project` argument
    # @param members [Array<String>] the project's member workspace names: a going run in any of them
    #   blocks a start, as {WorkQueueProjectAdvance} refuses one while any member is busy
    # @param store [Workspace::WorkQueueStore] the project's queue over `Config#project_work_queue_path`,
    #   read through {WorkQueueStore#snapshot} only (built without `workspace:`/`event_log:`, the desk's
    #   read-only store)
    # @param run_store [Workspace::WorkflowRunStore] the runs the queue waits on
    # @param executable [String] path to `bin/workspace`
    # @param log_path [#call] given the project, the file the pass writes to (the builder logs into
    #   the serving workspace's agent log, so each member daemon's passes land in its own log)
    # @param spawner [#call, nil] starts a detached process: `(argv, log)`; returns the thread that reaps it
    #   (`#value`), or nil when it can not be waited on; nil spawns the real one
    # @param waiter [#call, nil] given a block, runs it off the caller; nil starts a Thread
    # @param clock [#call] returns the current Time
    # @param logger [Workspace::Logger]
    def initialize(project:, members:, store:, run_store:, executable:, log_path:, spawner: nil, waiter: nil, clock: -> { Time.now }, logger: Workspace::Logger.new)
      @project = project
      @members = members
      @store = store
      @run_store = run_store
      @executable = executable
      @log_path = log_path
      @spawner = spawner || method(:spawn_detached)
      @waiter = waiter || ->(&block) { Thread.new(&block) }
      @clock = clock
      @logger = logger
      @lock = Mutex.new
      @running = false
      @again = false
      @last_facts = nil
      @last_pass = nil
    end

    # A main agent's turn ended (and the workflow advance it woke, if any, has exited): a pass now, or right
    # after the one running.
    #
    # @return [void]
    def turn_ended
      request(forced: true)
    end

    # The session monitor's after-scan call: a pass when something it reads changed.
    #
    # @return [void]
    def scan
      request(forced: false)
    end

    private

    def request(forced:)
      start = @lock.synchronize do
        if @running
          @again ||= forced
          next false
        end
        facts = queue_facts
        next false unless facts && due?(facts, forced)
        @running = true
        @last_pass = @clock.call
      end
      run_pass if start
    rescue => e
      @logger.debug { "work queue: could not look at the queue of project #{@project} (#{e.class}: #{e.message})" }
    end

    def due?(facts, forced)
      return true if forced || facts != @last_facts
      (facts[:current] || facts[:timed]) && (@last_pass.nil? || @clock.call - @last_pass >= BACKSTOP)
    end

    # What a pass reads, nil for a queue with no items. With an item current: the revision and its run;
    # with none: the revision and the going runs of any member, which block a start — the project pass
    # starts an item in the first member that can take it, so a run going anywhere in the project holds
    # one back ({WorkQueueProjectAdvance} picks the destination).
    def queue_facts
      snapshot = @store.snapshot
      return nil if snapshot["items"].empty?
      current = snapshot["items"].find { |item| WorkQueueStore::CURRENT_STATES.include?(item["state"]) }
      timed = WorkQueueNeeds.timed?(snapshot)
      return {revision: snapshot["revision"], current: true, timed: timed, run: run_facts(current.dig("result", "run_id"))} if current
      {revision: snapshot["revision"], current: false, timed: timed, going: @run_store.going.select { |run| @members.include?(run.workspace) }.map(&:id)}
    end

    def run_facts(run_id)
      run_id && @run_store.run(run_id).to_h
    rescue Workspace::Error => e
      raise unless e.code == "unknown_run"
      :unknown
    end

    def run_pass
      thread = @spawner.call([RbConfig.ruby, @executable, "work-queue", "advance", "--project", @project], @log_path.call(@project))
      return pass_ended unless thread
      @waiter.call do
        thread.value
      rescue => e
        @logger.debug { "work queue: could not read how the pass ended (#{e.class}: #{e.message})" }
      ensure
        pass_ended
      end
    rescue => e
      @logger.debug { "work queue: could not start a pass for project #{@project} (#{e.class}: #{e.message})" }
      pass_ended
    end

    # Notes what the pass left, so the next scan waits for a change, then runs the pass a turn end asked for meanwhile.
    def pass_ended
      again = @lock.synchronize do
        @running = false
        @last_facts = begin
          queue_facts
        rescue => e
          @logger.debug { "work queue: could not read the queue after a pass (#{e.class}: #{e.message})" }
          nil
        end
        asked = @again
        @again = false
        asked
      end
      request(forced: true) if again
    end

    def spawn_detached(argv, log)
      # The daemon may have been started from a pane: that pane is not this process's caller.
      Process.detach(Process.spawn({"TMUX_PANE" => nil}, *argv, in: File::NULL, out: [log, "a"], err: [log, "a"]))
    end
  end
end
