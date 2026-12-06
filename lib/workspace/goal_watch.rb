module Workspace
  # The agent daemon's watch of one workspace's goal: reads it through a {GoalReader} and writes a
  # `goal_changed` line to the event log when its state, who it waits on, its step or the event that moves it
  # on has changed. It is a {HookFanout} subscriber. A hook event only marks the goal dirty, so the socket
  # thread that delivers it never waits on a read; the next scan (the monitor's thread) reads a dirty goal,
  # and every tick (the watcher's thread) re-reads it, so a change another process made is caught too. The
  # first read, taken on a scan so the monitor has panes to judge, is the baseline and writes nothing. Lines
  # go out at most one per {DEBOUNCE} seconds; a change inside that window goes out on the first read after it.
  class GoalWatch
    EVENT_TYPE = "goal_changed"

    # Seconds after a line before the next one may be written.
    DEBOUNCE = 5

    # @param workspace [String] the workspace watched
    # @param reader [#read] returns the goal's frozen Hash with "state", "waiting_on", "step", "next_event" and
    #   "reason_code"; a {Workspace::Error} or SystemCallError skips the pass, any other error reaches the fan-out
    # @param event_log [Workspace::EventLog] where the line is written
    # @param clock [#call] returns the current time in seconds, for the debounce window
    # @param logger [Workspace::Logger] debug logger
    def initialize(workspace:, reader:, event_log:, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, logger: Workspace::Logger.new)
      @workspace = workspace
      @reader = reader
      @event_log = event_log
      @clock = clock
      @logger = logger
      @mutex = Mutex.new
      @last_tuple = nil
      @last_emit_at = nil
      @dirty = false
      @in_flight = false
    end

    # A hook event arrived: the goal may have changed, so the next scan reads it. Nothing is read here.
    #
    # @param _message [Hash] the `session_event` message, not read
    # @return [void]
    def session_event(_message = nil)
      @mutex.synchronize { @dirty = true }
      nil
    end

    # The session monitor's after-scan call: reads the goal when a hook event marked it dirty, or when no
    # baseline has been taken yet.
    #
    # @return [void]
    def scan
      due = @mutex.synchronize { @dirty || @last_tuple.nil? }
      check if due
    end

    # The socket watcher's tick: re-reads the goal, once a scan has taken the baseline.
    #
    # @return [void]
    def tick
      baseline = @mutex.synchronize { !@last_tuple.nil? }
      check if baseline
    end

    private

    def check
      @mutex.synchronize do
        return if @in_flight

        @in_flight = true
        @dirty = false
      end
      # The in-flight mark is cleared only after the line is recorded, so two passes never write out of order.
      begin
        goal = read_goal
        payload = @mutex.synchronize { settle(goal) } if goal
        @event_log.record(type: EVENT_TYPE, project: @workspace, data: payload) if payload
      ensure
        @mutex.synchronize { @in_flight = false }
      end
      nil
    end

    # The goal, or nil when a source can't be read; the goal is then marked dirty again so the next scan retries.
    def read_goal
      @reader.read
    rescue Workspace::Error, SystemCallError => e
      @logger.debug { "goal_watch: #{@workspace}: read failed (#{e.class}: #{e.message})" }
      @mutex.synchronize { @dirty = true }
      nil
    end

    # Decides, under the mutex, whether this read is written; returns the payload or nil.
    def settle(goal)
      tuple = goal.values_at("state", "waiting_on", "step", "next_event")
      if @last_tuple.nil?
        @last_tuple = tuple
        return nil
      end
      if tuple == @last_tuple
        return nil
      end
      now = @clock.call
      if @last_emit_at && now - @last_emit_at < DEBOUNCE
        return nil
      end
      @last_tuple = tuple
      @last_emit_at = now
      {"workspace" => @workspace, "state" => tuple[0], "waiting_on" => tuple[1], "step" => tuple[2],
       "next_event" => tuple[3], "reason" => {"code" => goal["reason_code"]}}
    end
  end
end
