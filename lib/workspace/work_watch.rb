module Workspace
  # The agent daemon's watch of one workspace's work items: reads them through a {WorkReader} and writes a
  # `work_changed` line to the event log for each item whose state or reason code changed, that is new, or that
  # is gone. It is a {HookFanout} subscriber and follows {GoalWatch}'s rules: a hook event only marks the items
  # dirty, the next scan reads a dirty set, every tick re-reads it, the first read (on a scan) is the baseline
  # and writes nothing, and lines go out at most one pass per {DEBOUNCE} seconds; a change inside that window
  # goes out on the first read after it. A read that skipped any source is left out whole, so a source that
  # failed for a moment does not make its items look gone.
  class WorkWatch
    EVENT_TYPE = "work_changed"

    # Seconds after a pass of lines before the next one may be written.
    DEBOUNCE = 5

    # @param workspace [String] the workspace watched
    # @param reader [#items] a {WorkReader}; `items(workspace)` gives a result with `items` and `skipped`; a
    #   {Workspace::Error} or SystemCallError skips the pass, any other error reaches the fan-out
    # @param event_log [Workspace::EventLog] where the lines are written
    # @param clock [#call] returns the current time in seconds, for the debounce window
    # @param logger [Workspace::Logger] debug logger
    def initialize(workspace:, reader:, event_log:, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, logger: Workspace::Logger.new)
      @workspace = workspace
      @reader = reader
      @event_log = event_log
      @clock = clock
      @logger = logger
      @mutex = Mutex.new
      @last = nil
      @last_emit_at = nil
      @dirty = false
      @in_flight = false
    end

    # A hook event arrived: the items may have changed, so the next scan reads them. Nothing is read here.
    #
    # @param _message [Hash] the `session_event` message, not read
    # @return [void]
    def session_event(_message = nil)
      @mutex.synchronize { @dirty = true }
      nil
    end

    # The session monitor's after-scan call: reads the items when a hook event marked them dirty, or when no
    # baseline has been taken yet.
    #
    # @return [void]
    def scan
      due = @mutex.synchronize { @dirty || @last.nil? }
      check if due
    end

    # The socket watcher's tick: re-reads the items, once a scan has taken the baseline.
    #
    # @return [void]
    def tick
      baseline = @mutex.synchronize { !@last.nil? }
      check if baseline
    end

    private

    def check
      @mutex.synchronize do
        return if @in_flight

        @in_flight = true
        @dirty = false
      end
      # The in-flight mark is cleared only after the lines are recorded, so two passes never write out of order.
      begin
        items = read_items
        payloads = @mutex.synchronize { settle(items) } if items
        payloads&.each { |payload| @event_log.record(type: EVENT_TYPE, project: @workspace, data: payload) }
      ensure
        @mutex.synchronize { @in_flight = false }
      end
      nil
    end

    # The items, or nil when the read failed or skipped a source; the items are then marked dirty again so the
    # next scan retries.
    def read_items
      result = @reader.items(@workspace)
      return result.items if result.skipped.empty?

      @logger.debug { "work_watch: #{@workspace}: skipped #{result.skipped.join(", ")}" }
      @mutex.synchronize { @dirty = true }
      nil
    rescue Workspace::Error, SystemCallError => e
      @logger.debug { "work_watch: #{@workspace}: read failed (#{e.class}: #{e.message})" }
      @mutex.synchronize { @dirty = true }
      nil
    end

    # Decides, under the mutex, which lines this read writes; returns their payloads or nil.
    def settle(items)
      current = items.to_h { |item| [item["id"], [item["state"], item.dig("reason", "code")]] }
      if @last.nil?
        @last = current
        return nil
      end
      return nil if current == @last

      now = @clock.call
      return nil if @last_emit_at && now - @last_emit_at < DEBOUNCE

      previous = @last
      @last = current
      @last_emit_at = now
      changed = current.reject { |id, tuple| previous[id] == tuple }.map { |id, (state, code)| payload(id, state, code) }
      gone = (previous.keys - current.keys).map { |id| payload(id, "gone", previous[id][1]) }
      changed + gone
    end

    def payload(id, state, code)
      {"workspace" => @workspace, "id" => id, "state" => state, "reason" => {"code" => code}}
    end
  end
end
