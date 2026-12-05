require "socket"
require "json"

module Workspace
  # Sends one `ai_restart` message to a workspace's agent daemon and reads its
  # one-line reply, the way {Commands::RestartAgent} sends `restart_agent`: the
  # CLI's half of `ai restart`, with the connection failures named so `--json`
  # can answer with a stable code.
  class AiRestartClient
    # A failure to reach the daemon or read its reply, with the stable
    # `--json` "code" for it.
    class ConnectionError < Workspace::Error
      # @return [String] "no_daemon", "connection_failed" or "unreadable_reply"
      attr_reader :code

      # @param message [String]
      # @param code [String] see {#code}
      def initialize(message, code)
        super(message)
        @code = code
      end
    end

    # @param config [Workspace::Config] socket path lookups
    def initialize(config:)
      @config = config
    end

    # @param name [String] workspace name
    # @param message [Hash] the {AgentProtocol.ai_restart} message
    # @return [Hash] the daemon's parsed reply
    # @raise [ConnectionError] when the daemon can't be reached or answers unreadably
    def send_message(name, message)
      socket = begin
        UNIXSocket.open(@config.agent_socket_path(name))
      rescue SystemCallError, IOError
        raise ConnectionError.new("No agent daemon for '#{name}'. Start one with: workspace agentd --name #{name}", "no_daemon")
      end
      begin
        socket.puts(JSON.generate(message))
        reply = socket.gets
      rescue SystemCallError, IOError
        raise ConnectionError.new("The agent for #{name} closed the connection without replying", "connection_failed")
      ensure
        socket.close
      end
      raise ConnectionError.new("The agent for #{name} closed the connection without replying", "connection_failed") unless reply
      JSON.parse(reply)
    rescue JSON::ParserError
      raise ConnectionError.new("Unreadable reply from the agent for #{name}", "unreadable_reply")
    end
  end
end
