require "socket"
require "json"

module Workspace
  # Asks one workspace's agent daemon for its session snapshot over the
  # daemon's Unix socket, with a bound on how long it waits for the reply.
  # The bound covers the wait for the reply only: opening the socket and
  # writing the one-line request are not timed, though both are local and
  # return at once unless the daemon's accept queue or socket buffer is full.
  #
  # Shared by `workspace sessions` and `workspace projects show`, so a hung
  # daemon costs a caller at most the timeout instead of blocking forever.
  class AgentSnapshotClient
    # The `error` {#version_info} reports for a reply that isn't a JSON object.
    MALFORMED_REPLY = "malformed_reply"

    # Seconds to wait for a reply when the caller gives no timeout.
    DEFAULT_TIMEOUT = 5.0

    # Nothing answered: the socket is missing or refused the connection, or
    # the daemon didn't reply in time. Callers that can carry on without the
    # snapshot rescue this; {#reason} says which of the two it was.
    class Unavailable < Workspace::Error
      # @return [Symbol] `:no_daemon` or `:timeout`
      attr_reader :reason

      def initialize(message, reason:)
        super(message)
        @reason = reason
      end
    end

    # @param config [Workspace::Config] socket path lookups
    # @param timeout [Numeric] default seconds to wait for a reply
    # @param connector [#call] opens a socket for a path; injected so tests need no real daemon
    # @param clock [#call] monotonic seconds, injected for tests
    def initialize(config:, timeout: DEFAULT_TIMEOUT, connector: ->(path) { UNIXSocket.new(path) },
      clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
      @config = config
      @timeout = timeout
      @connector = connector
      @clock = clock
    end

    # @param name [String] workspace name
    # @param timeout [Numeric, nil] seconds to wait for the reply; nil uses the default
    # @param rescan [Boolean] ask the daemon to re-read the panes it has not named an agent in first, so a pane whose
    #   agent started since the last scan is listed as it (a daemon from before this asks nothing and answers as usual)
    # @return [Hash] the daemon's parsed snapshot
    # @raise [Unavailable] if no daemon is listening or it doesn't answer in time
    # @raise [Workspace::Error] if the daemon closes the connection or sends a malformed reply
    def fetch(name, timeout: nil, rescan: false)
      snapshot = exchange(name, AgentProtocol.sessions(rescan: rescan), timeout || @timeout)
      raise Workspace::Error, "Malformed reply from session monitor for '#{name}'." unless snapshot.is_a?(Hash)
      snapshot
    end

    # Asks the daemon which workspace version it is running. A daemon from
    # before the `version` request answers `unknown_type`, which is nil here.
    #
    # @param name [String] workspace name
    # @param timeout [Numeric, nil] seconds to wait for the reply; nil uses the default
    # @return [String, nil] the daemon's version, or nil when it doesn't say
    # @raise [Unavailable] if no daemon is listening or it doesn't answer in time
    # @raise [Workspace::Error] if the daemon closes the connection
    def version(name, timeout: nil)
      reply = exchange(name, AgentProtocol.version, timeout || @timeout)
      version = reply.is_a?(Hash) && reply["version"]
      version.is_a?(String) ? version : nil
    end

    # Asks the daemon which version it runs and whether it is busy. A daemon from before the
    # busy fields reads as not busy.
    #
    # @param name [String] workspace name
    # @param timeout [Numeric, nil] seconds to wait for the reply; nil uses the default
    # @return [Hash] `{version:, busy:, busy_reasons:, error:}`; `version` is nil when the daemon doesn't say; `error` is
    #   the reply's error code (`unknown_type` from a daemon too old for `version`) or nil;
    #   `malformed_reply` when the reply wasn't a JSON object
    # @raise [Unavailable] if no daemon is listening or it doesn't answer in time
    # @raise [Workspace::Error] if the daemon closes the connection
    def version_info(name, timeout: nil)
      reply = exchange(name, AgentProtocol.version, timeout || @timeout)
      return {version: nil, busy: false, busy_reasons: [], error: MALFORMED_REPLY} unless reply.is_a?(Hash)

      reasons = reply["busy_reasons"].is_a?(Array) ? reply["busy_reasons"].grep(String) : []
      {version: reply["version"].is_a?(String) ? reply["version"] : nil, busy: reply["busy"] == true, busy_reasons: reasons,
       error: reply["error"].is_a?(String) ? reply["error"] : nil}
    end

    # Sends one message to the daemon and reads its one-line reply.
    #
    # @param name [String] workspace name
    # @param message [Hash] the message; "workspace" is filled in
    # @param timeout [Numeric, nil] seconds to wait for the reply; nil uses the default
    # @return [Hash, nil] the parsed reply, or nil when it isn't JSON
    # @raise [Unavailable] if no daemon is listening or it doesn't answer in time
    # @raise [Workspace::Error] if the daemon closes the connection
    def exchange_message(name, message, timeout: nil)
      exchange(name, message, timeout || @timeout)
    end

    private

    def exchange(name, message, limit)
      deadline = @clock.call + limit
      socket = @connector.call(@config.agent_socket_path(name))
      begin
        socket.puts(JSON.generate(message.merge("workspace" => name)))
        reply = read_line(socket, deadline, name, limit)
      ensure
        socket.close unless socket.closed?
      end
      begin
        JSON.parse(reply)
      rescue JSON::ParserError
        nil
      end
    rescue SystemCallError, IOError
      raise Unavailable.new("No agent daemon for '#{name}'.\nStart one with:  workspace agentd #{name}", reason: :no_daemon)
    end

    def read_line(socket, deadline, name, limit)
      buffer = +""
      until buffer.include?("\n")
        remaining = deadline - @clock.call
        raise timeout_error(name, limit) unless remaining.positive? && socket.wait_readable(remaining)
        chunk = socket.read_nonblock(65_536, exception: false)
        next if chunk == :wait_readable
        break if chunk.nil?
        buffer << chunk
      end
      raise Workspace::Error, "Agent for '#{name}' closed the connection." if buffer.empty?
      buffer.lines.first
    end

    def timeout_error(name, limit)
      Unavailable.new("Agent daemon for '#{name}' did not answer within #{limit}s.", reason: :timeout)
    end
  end
end
