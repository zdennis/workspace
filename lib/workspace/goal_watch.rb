module Workspace
  # The agent daemon's watch of one workspace's goal: reads it through a {GoalReader} and writes a
  # `goal_changed` line to the event log when its state, who it waits on, its step or the event that moves it
  # on has changed. It is a {HookFanout} subscriber: a hook event re-reads the goal unless a
  # read began in the last {DEBOUNCE} seconds, so a burst of tool calls costs one read; the scan and the tick
  # re-read it too, so a change another process made is caught. The first read is the baseline and writes
  # nothing. Lines go out at most one per {DEBOUNCE} seconds; a change inside that window waits and goes out on
  # the first scan or tick after it.
  class GoalWatch
    EVENT_TYPE = "goal_changed"

    # Seconds after a line before the next one may be written.
    DEBOUNCE = 5

    # @param workspace [String] the workspace watched
    # @param reader [#read] returns the goal's frozen Hash with "state", "waiting_on", "step", "next_event" and
    #   "reason_code"; raises only {Workspace::Error} or SystemCallError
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
      @last_read_at = nil
      @in_flight = false
    end

    # A hook event arrived: the goal may have changed, so it is read now, unless a read began in the last
    # {DEBOUNCE} seconds; then the next scan or tick reads it.
    #
    # @param _message [Hash] the `session_event` message, not read
    # @return [void]
    def session_event(_message = nil)
      recent = @mutex.synchronize do
        @last_read_at && @clock.call - @last_read_at < DEBOUNCE
      end
      check unless recent
    end

    # The session monitor's after-scan call: re-reads the goal.
    #
    # @return [void]
    def scan
      check
    end

    # The socket watcher's tick: re-reads the goal.
    #
    # @return [void]
    def tick
      check
    end

    private

    def check
      @mutex.synchronize do
        return if @in_flight

        @in_flight = true
        @last_read_at = @clock.call
      end
      goal = nil
      payload = nil
      begin
        goal = @reader.read
      rescue Workspace::Error, SystemCallError => e
        @logger.debug { "goal_watch: #{@workspace}: read failed (#{e.class}: #{e.message})" }
      ensure
        @mutex.synchronize do
          @in_flight = false
          payload = settle(goal) if goal
        end
      end
      @event_log.record(type: EVENT_TYPE, project: @workspace, data: payload) if payload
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
