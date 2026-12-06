module Workspace
  module Commands
    # Reads a tmux pane's scrollback buffer and writes it to output.
    class Capture
      # @return [Integer] schema version of the `--json` document
      JSON_SCHEMA_VERSION = 1
      # Seconds to wait for the agent snapshot behind `kind` and `state`.
      SNAPSHOT_TIMEOUT = 0.5

      # @param tmux [Workspace::Tmux] tmux session operations
      # @param agent_labels [Workspace::AgentLabels, nil] lets a --pane title search match the agent label
      # @param agent_commands [Workspace::AgentCommands, nil] adds the project's configured agent programs to the label search
      # @param snapshot_client [Workspace::AgentSnapshotClient, nil] names the agent kind and state of the pane for `--json`
      # @param follower [Workspace::CaptureFollow, nil] the polling loop behind `--follow --json` (default: one over +tmux+ and +output+)
      # @param output [IO] output stream for captured text
      # @param error_output [IO] error output stream for error messages
      def initialize(tmux:, agent_labels: nil, agent_commands: nil, snapshot_client: nil, follower: nil, output: $stdout, error_output: $stderr)
        @tmux = tmux
        @follower = follower || CaptureFollow.new(tmux: tmux, output: output)
        @agent_commands = agent_commands
        @agent_labels = agent_labels
        @snapshot_client = snapshot_client
        @output = output
        @error_output = error_output
      end

      # Captures a pane's scrollback buffer and writes it to @output.
      #
      # @param project [String] project/config name
      # @param pane [nil, :bottom, Integer, String] pane selector (see TmuxPane)
      # @param lines [Integer] number of lines from the bottom (default 100, ignored when all: true)
      # @param all [Boolean] capture full history up to tmux history-limit
      # @param json [Boolean] write one JSON document (pane facts, capped lines, cursor) instead of the text
      # @param follow [Boolean] with +json+, keep polling the pane and write one JSON line per change ({CaptureFollow})
      # @param since [String, nil] with +follow+, a cursor from an earlier capture of this pane
      # @param interval [Numeric, nil] with +follow+, seconds between polls (default {CaptureFollow::DEFAULT_INTERVAL})
      # @param max_polls [Integer, nil] with +follow+, stops after this many polls (specs only)
      # @return [void]
      # @raise [Workspace::Error] if no active tmux session exists for the project (code `no_session`)
      # @raise [Workspace::Error] if the session's window has no panes
      # @raise [Workspace::Error] if pane cannot be found (code `no_such_pane`)
      # @raise [Workspace::Error] if tmux capture-pane fails (code `pane_gone`)
      # @raise [Workspace::UsageError] if +since+ is malformed or names another pane (code `usage`)
      def call(project, pane: :bottom, lines: 100, all: false, json: false, follow: false, since: nil, interval: nil, max_polls: nil)
        session_name = @tmux.session_name_for(project)
        unless @tmux.sessions.include?(session_name)
          raise Workspace::Error.new(
            "No active tmux session for '#{project}'.\nRun 'workspace launch #{project}' to start it.",
            code: "no_session", details: {"workspace" => project}
          )
        end

        detail = TmuxPane.new(pane, tmux: @tmux, agent_labels: @agent_labels, detector: @agent_commands&.detector(project)).detail(session_name)
        if follow
          return @follower.call(session_name: session_name, pane: pane_facts(project, detail), lines: lines,
            interval: interval || CaptureFollow::DEFAULT_INTERVAL, since: since, max_polls: max_polls)
        end

        result = @tmux.capture_pane_by_id(detail[:id], lines: lines, all: all)

        unless result
          raise Workspace::Error.new("Failed to capture pane #{detail[:index]} of '#{project}'", code: "pane_gone")
        end

        if json
          @output.puts JSON.generate(document(project, detail, result, lines: lines, all: all))
        else
          @output.print result
        end
      end

      private

      def document(project, detail, raw, lines:, all:)
        capped, truncated = CaptureText.cap(CaptureText.lines(raw), max_lines: all ? CaptureText::MAX_LINES : lines)
        {
          schema_version: JSON_SCHEMA_VERSION,
          ok: true,
          workspace: project,
          pane: pane_facts(project, detail),
          lines: capped,
          truncated: truncated,
          cursor: CaptureText.cursor(detail[:id], capped)
        }
      end

      def pane_facts(project, detail)
        kind, state = agent_facts(project, detail[:id])
        {id: detail[:id], window: detail[:window], index: detail[:index], kind: kind, state: state}
      end

      def agent_facts(project, pane_id)
        return [nil, nil] unless @snapshot_client
        snapshot = @snapshot_client.fetch(project, timeout: SNAPSHOT_TIMEOUT)
        panes = snapshot["panes"] if snapshot.is_a?(Hash)
        row = panes.find { |p| p.is_a?(Hash) && p["pane_id"] == pane_id } if panes.is_a?(Array)
        row ? [row["kind"], row["state"]] : [nil, nil]
      rescue Workspace::Error
        [nil, nil]
      end
    end
  end
end
