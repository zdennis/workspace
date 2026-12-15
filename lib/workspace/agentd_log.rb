module Workspace
  # Keeps an agent daemon's log file from growing without end: past
  # {MAX_BYTES} the file is renamed to `<file>.1`, replacing the one before, so
  # at most the live log and one older copy stay on disk. Nothing is truncated,
  # so a reader or a daemon still holding the old file keeps its end.
  class AgentdLog
    # The size (bytes) at which a log is rotated.
    MAX_BYTES = 10 * 1024 * 1024

    # Seconds between the size checks of {#rotate_open}.
    CHECK_EVERY = 60

    # A {HookFanout} subscriber that rotates one daemon's own log on each tick.
    class Rotation
      # @param log [Workspace::AgentdLog] does the rotating
      # @param path [String] the daemon's log file
      # @param out [IO] the daemon's stdout
      # @param err [IO] the daemon's stderr
      def initialize(log:, path:, out: $stdout, err: $stderr)
        @log = log
        @path = path
        @out = out
        @err = err
      end

      # The socket watcher's tick.
      #
      # @return [void]
      def tick
        @log.rotate_open(@path, out: @out, err: @err)
      end
    end

    # @param max_bytes [Integer] size in bytes at which a log is rotated
    # @param clock [#call] returns monotonic seconds, for {#rotate_open}'s throttle
    def initialize(max_bytes: MAX_BYTES, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @max_bytes = max_bytes
      @clock = clock
      @checked_at = nil
    end

    # Renames the file to `<path>.1` when it is at least the limit.
    #
    # @param path [String] the log file
    # @return [Boolean] whether it was rotated; false for a missing, small or
    #   unrotatable file
    def rotate_if_large(path)
      return false unless File.size(path) >= @max_bytes

      File.rename(path, "#{path}.1")
      true
    rescue SystemCallError
      false
    end

    # Rotates the log the running process writes to, and points its output at
    # the new file. It acts only when `out` is the file at `path` (a daemon run
    # in a terminal is left alone) and the file is at least the limit; `err` is
    # reopened too when it is that file. The size is checked at most once per
    # {CHECK_EVERY} seconds. It never raises.
    #
    # @param path [String] the log file
    # @param out [IO] the process's stdout
    # @param err [IO] the process's stderr
    # @return [Boolean] whether the log was rotated
    def rotate_open(path, out: $stdout, err: $stderr)
      now = @clock.call
      return false if @checked_at && now - @checked_at < CHECK_EVERY

      @checked_at = now
      return false unless same_file?(out, path)

      out.flush
      return false unless File.size(path) >= @max_bytes

      follows = [out, err].select { |io| same_file?(io, path) }
      follows.each(&:flush)
      File.rename(path, "#{path}.1")
      follows.each do |io|
        io.reopen(path, "a")
        io.sync = true
      end
      true
    rescue SystemCallError, IOError
      false
    end

    private

    def same_file?(io, path)
      return false unless io.respond_to?(:stat)

      a = io.stat
      b = File.stat(path)
      a.dev == b.dev && a.ino == b.ino
    rescue SystemCallError, IOError
      false
    end
  end
end
