module Workspace
  # Keeps an agent daemon's log file from growing without end: past
  # {MAX_BYTES} the file is renamed to `<file>.1`, replacing the one before, so
  # at most the live log and one older copy stay on disk. Nothing is truncated,
  # so a reader or a daemon still holding the old file keeps its end.
  class AgentdLog
    # The size (bytes) at which a log is rotated.
    MAX_BYTES = 10 * 1024 * 1024

    # @param max_bytes [Integer] size in bytes at which a log is rotated
    def initialize(max_bytes: MAX_BYTES)
      @max_bytes = max_bytes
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
  end
end
