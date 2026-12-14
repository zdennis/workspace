module Workspace
  class CLI
    # Ends a `workspace session-event` process that runs too long. A coding agent waits for its hooks,
    # and a hook can block in many places (a lock another process holds, tmux, `git`), so one thread
    # watches the whole run instead of each wait. When the time passes it writes one line to stderr and
    # ends the process with exit code 0, as every other failure of the hook does.
    #
    # A deny a guard has returned is safe: the deadline is cancelled before the deny is printed. A guard
    # that has not returned when the time passes lets the tool call through, as Claude Code's own limit
    # of 600 seconds does. A guard records its deny before it returns, with a limit on each lock wait (3
    # seconds in all for the edit lock, 6 for the event log the others write), so only a deny found in
    # the last seconds of the run can still be lost.
    #
    # `exit!` ends only this process: a `git` or `tmux` it was waiting for is left running.
    #
    # This file requires nothing, so it can be loaded before the hook's other files.
    class HookDeadline
      # @param error_output [IO] where the line about giving up goes
      # @param clock [#call] monotonic seconds
      # @param sleeper [#call] `(seconds)`, called on the watching thread
      # @param terminator [#call] ends the process; `exit!` because it runs no `at_exit` blocks and
      #   flushes nothing, either of which could block too
      def initialize(error_output: $stderr, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
        sleeper: ->(seconds) { sleep(seconds) }, terminator: -> { Process.exit!(0) })
        @error_output = error_output
        @clock = clock
        @sleeper = sleeper
        @terminator = terminator
      end

      # Starts the run's time.
      #
      # @param seconds [Numeric] how long the run may take from now
      # @return [void]
      def start(seconds)
        cancel
        @started_at = @clock.call
        watch(seconds)
      end

      # Shortens the limit. It still counts from {#start}, and a longer limit than the current one
      # changes nothing. Does nothing when no deadline is running.
      #
      # @param seconds [Numeric] how long the run may take from its start
      # @return [void]
      def tighten(seconds)
        return if @thread.nil? || seconds >= @limit

        @thread.kill
        watch(seconds)
      end

      # Stops the deadline, so the process is left to end by itself.
      #
      # @return [void]
      def cancel
        @thread&.kill
        @thread = nil
      end

      private

      def watch(seconds)
        @limit = seconds
        remaining = @started_at + seconds - @clock.call
        @thread = Thread.new do
          @sleeper.call(remaining) if remaining.positive?
          report(seconds)
          @terminator.call
        end
      end

      def report(seconds)
        # A full pipe nobody reads would block the write, and with it the end of the process.
        return if @error_output.respond_to?(:wait_writable) && !@error_output.wait_writable(0)

        @error_output.puts "workspace session-event: gave up after #{seconds} seconds; the agent goes on without this hook"
      rescue IOError, SystemCallError
        # Nobody reads stderr any more; the process still has to end.
      end
    end
  end
end
