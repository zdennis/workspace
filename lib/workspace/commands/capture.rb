module Workspace
  module Commands
    # Reads a tmux pane's scrollback buffer and writes it to output.
    class Capture
      # @param tmux [Workspace::Tmux] tmux session operations
      # @param agent_labels [Workspace::AgentLabels, nil] lets a --pane title search match the agent label
      # @param agent_commands [Workspace::AgentCommands, nil] adds the project's configured agent programs to the label search
      # @param output [IO] output stream for captured text
      # @param error_output [IO] error output stream for error messages
      def initialize(tmux:, agent_labels: nil, agent_commands: nil, output: $stdout, error_output: $stderr)
        @tmux = tmux
        @agent_commands = agent_commands
        @agent_labels = agent_labels
        @output = output
        @error_output = error_output
      end

      # Captures a pane's scrollback buffer and writes it to @output.
      #
      # @param project [String] project/config name
      # @param pane [nil, :bottom, Integer, String] pane selector (see TmuxPane)
      # @param lines [Integer] number of lines from the bottom (default 100, ignored when all: true)
      # @param all [Boolean] capture full history up to tmux history-limit
      # @return [void]
      # @raise [Workspace::Error] if no active tmux session exists for the project (code `no_session`)
      # @raise [Workspace::Error] if the session's window has no panes
      # @raise [Workspace::Error] if pane cannot be found (code `no_such_pane`)
      # @raise [Workspace::Error] if tmux capture-pane fails (code `pane_gone`)
      def call(project, pane: :bottom, lines: 100, all: false)
        session_name = @tmux.session_name_for(project)
        unless @tmux.sessions.include?(session_name)
          raise Workspace::Error.new(
            "No active tmux session for '#{project}'.\nRun 'workspace launch #{project}' to start it.",
            code: "no_session", details: {"workspace" => project}
          )
        end

        detail = TmuxPane.new(pane, tmux: @tmux, agent_labels: @agent_labels, detector: @agent_commands&.detector(project)).detail(session_name)
        result = @tmux.capture_pane_by_id(detail[:id], lines: lines, all: all)

        unless result
          raise Workspace::Error.new("Failed to capture pane #{detail[:index]} of '#{project}'", code: "pane_gone")
        end

        @output.print result
      end
    end
  end
end
