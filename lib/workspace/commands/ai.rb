# frozen_string_literal: true

module Workspace
  module Commands
    # The `ai` verbs over a workspace's agent panes: `list` and `status` show
    # every AI pane's kind, state and the exact command that would restart it
    # (read-only, from the daemon's snapshot); `restart` asks the daemon to
    # stop the pane's agent and type that command, so the conversation resumes
    # where it left off — `agent-run restart` is the fresh-conversation variant
    # (`/clear` plus a prompt).
    #
    # The default restart target is the first restartable pane in the
    # snapshot's own order (lowest window, then index); `--pane` names one.
    # The daemon does the stopping and typing, and refuses a pane that waits
    # on a person, holds an unsubmitted draft or is mid-turn (the last two
    # yield to `--force`).
    class Ai
      # Bumped whenever the `--json` payload's shape changes incompatibly.
      JSON_SCHEMA_VERSION = 1

      # @param message_client [Workspace::AgentMessageClient] sends the `ai_restart` message
      # @param resume_command [Workspace::AgentResumeCommand] builds the would-be restart command a row shows
      # @param unmanaged_agents [Workspace::UnmanagedAgents, nil] finds the agents in raw tmux
      #   sessions, which no daemon owns; nil lists none
      # @param output [IO] stream for the result
      def initialize(message_client:, snapshot_client:, resume_command:, unmanaged_agents: nil, output: $stdout)
        @message_client = message_client
        @snapshot_client = snapshot_client
        @resume_command = resume_command
        @unmanaged_agents = unmanaged_agents
        @output = output
      end

      # Every AI pane of the workspace, managed by the daemon, then the agents
      # of raw tmux sessions (read-only, not restartable). With +pane+, only
      # that managed pane's row.
      #
      # @param name [String] workspace name
      # @param pane [String, nil] a pane id ("%12") or window.pane ("0.1")
      # @param json [Boolean] print rows for the action document instead of text
      # @return [Hash] {exit_code:, results:} — the rows the `--json` action document carries
      # @raise [Workspace::Error] when the daemon can't be reached, or +pane+ names none of its panes
      def list(name:, pane: nil, json: false)
        rows = pane_rows(name, pane)
        rows += @unmanaged_agents.call if @unmanaged_agents && pane.nil?
        render_rows("list", name, rows, json: json)
      end

      # The same rows `list` shows; the second name reads better in a sentence
      # ("what is each pane doing?"). With +pane+, only that pane's row.
      def status(name:, pane: nil, json: false)
        list(name: name, pane: pane, json: json).merge(exit_code: 0)
      end

      # Asks the daemon to stop the pane's agent and type its resume line.
      #
      # @param name [String] workspace name
      # @param pane [String, nil] a pane id ("%12") or window.pane ("0.1"); nil targets
      #   the first restartable pane in the snapshot's own order
      # @param force [Boolean] discard an unsubmitted draft or stop a mid-turn agent
      # @param resume [String, nil] the session id `--resume` named, preferred over the snapshot's
      # @param wait [Boolean] wait for the outcome instead of returning once started
      # @param timeout [Numeric, nil] longest wait for the relaunched agent, in seconds
      # @param json [Boolean] print an action document with one row instead of text
      # @return [Hash] {exit_code:, row:} — the row the `--json` action document carries
      # @raise [Workspace::Error] when no pane can be picked or the daemon refuses or fails
      def restart(name:, pane: nil, force: false, resume: nil, wait: false, timeout: nil, json: false)
        snapshot = fetch_snapshot(name)
        pane_id = pane_id_of(pane, snapshot)
        message = AgentProtocol.ai_restart(workspace: name, pane: pane_id, force: force, wait: wait, resume: resume,
          timeout: timeout)
        reply = @message_client.call(name, message)
        return refused(reply, name) unless reply["ok"]

        row = if reply["status"] == "restarted"
          {"pane" => reply["pane"], "pane_id" => pane_id, "outcome" => "restarted", "kind" => reply["kind"],
           "mode" => reply["mode"], "session_before" => reply["session_before"], "session_after" => reply["session_after"]}
        else
          {"pane" => reply["pane"], "pane_id" => pane_id, "outcome" => "started", "mode" => nil}
        end
        row["warning"] = reply["warning"] if reply["warning"]
        row["warning_code"] = reply["warning_code"] if reply["warning_code"]
        render_restart(reply, pane_id, json: json)
        {exit_code: 0, row: row}
      end

      private

      # The snapshot rows that show an AI pane, as `ai list` reports them.
      #
      # @return [Array<Hash>]
      def pane_rows(name, pane)
        snapshot = fetch_snapshot(name)
        panes = snapshot["panes"].select { |row| agent_row?(row) }
        panes = [find_pane(panes, pane)] if pane
        panes.map { |row| pane_row(name, row) }
      end

      # A row shows every pane that runs a coding agent, managed or not: shells
      # and unclassified panes are not it.
      def agent_row?(row)
        !row["kind"].nil? && row["kind"] != "shell"
      end

      def pane_row(name, row)
        kind = row["kind"]
        restartable = AgentProvider.find(kind)&.restartable? || false
        line, mode = restart_line(name, row, restartable)
        {
          "pane" => "#{row["window"]}.#{row["index"]}",
          "pane_id" => row["pane_id"],
          "kind" => kind,
          "label" => row["label"] || AgentProvider.find(kind)&.label,
          "state" => row["state"],
          "session_id" => row["session_id"],
          "restartable" => restartable,
          "mode" => mode,
          "restart_command" => line,
          "unmanaged" => false
        }
      end

      # The exact line `ai restart` would type into the pane: the kind's resume
      # form from the snapshot's session id when it has one, else the continue
      # form. A pane whose kind can't be restarted shows none; one whose flags
      # can't be read (the tmuxinator config is gone) shows null — the restart
      # would refuse it the same way.
      def restart_line(name, row, restartable)
        return [nil, nil] unless restartable
        flags = @resume_command.flags_for(name)
        line = @resume_command.call(workspace: name, cwd: row["cwd"], kind: row["kind"], session_id: row["session_id"],
          flags: flags, mode: nil)
        [line, line && (row["session_id"] ? "resume" : "continue")]
      end

      # The pane to restart: the one named, else the first restartable one in
      # the snapshot's own order (lowest window, then index). An unidentified
      # pane is passed over — its kind may turn out to be one that can't be
      # restarted.
      def pane_id_of(pane, snapshot)
        return resolve_pane(snapshot, pane) if pane

        found = snapshot["panes"].find do |row|
          agent_row?(row) && (AgentProvider.find(row["kind"])&.restartable? || false)
        end
        unless found
          raise Workspace::Error.new("No pane of '#{snapshot["workspace"]}' runs an agent that can be restarted.",
            code: "no_agent_pane", details: {"workspace" => snapshot["workspace"]})
        end
        found["pane_id"]
      end

      # A pane id is used as it stands; a window.pane or bare index is resolved
      # against the snapshot, and one the snapshot doesn't know is left for the
      # daemon's own resolver to refuse.
      def resolve_pane(snapshot, pane)
        spec = pane.to_s.strip
        return spec if spec.match?(Workspace::TmuxPane::PANE_ID)

        window, index = window_index(spec)
        found = snapshot["panes"].find do |row|
          row["window"] == window && (index.nil? ? row["index"].zero? : row["index"] == index)
        end
        found ? found["pane_id"] : spec
      end

      def window_index(spec)
        return [spec.to_i, nil] if spec.match?(/\A\d+\z/)
        window, index = spec.split(":", 2).last.split(".", 2).map(&:to_i)
        [window, index]
      end

      def find_pane(panes, pane)
        spec = pane.to_s.strip
        found = panes.find do |row|
          next true if row["pane_id"] == spec
          window, index = window_index(spec)
          row["window"] == window && (index.nil? ? row["index"].zero? : row["index"] == index)
        end
        unless found
          raise Workspace::Error.new("No pane '#{pane}' runs a coding agent.", code: "no_such_pane",
            details: {"pane" => pane})
        end
        found
      end

      def fetch_snapshot(name)
        @snapshot_client.fetch(name)
      rescue AgentSnapshotClient::Unavailable => e
        code = (e.reason == :no_daemon) ? "no_daemon" : "connection_failed"
        raise Workspace::Error.new(e.message, code: code)
      end

      # The daemon's error code travels as "code", so "error" keeps the
      # documented shape: the message a person reads. Raised whatever the
      # mode: the CLI's rescue funnel prints it as text or the error envelope.
      # A refusal `--force` overrides comes with the retry hint that says so.
      FORCE_RETRY_CODES = ["pane_has_draft", "pane_busy"].freeze

      def refused(reply, name)
        code = reply["error"].to_s
        # The daemon answering predates `ai restart`; its `unknown_type` reply
        # carries no message, so one is made here rather than shown empty.
        if code == "unknown_type"
          raise Workspace::Error.new(
            "The agent daemon for '#{name}' predates ai restart; restart it with: workspace agentd restart #{name}",
            code: code
          )
        end
        message = [reply["message"], reply["fix"]].compact.join("\n")
        message = code if message.empty?
        retry_with = {"flags" => ["--force"], "destructive" => true} if FORCE_RETRY_CODES.include?(reply["error"])
        raise Workspace::Error.new(message, code: reply["error"], details: reply["details"] || {}, retry_with: retry_with)
      end

      def render_restart(reply, pane_id, json:)
        return if json

        where = "pane #{reply["pane"]} (#{pane_id})"
        if reply["status"] == "restarted"
          @output.puts "Restarted #{where}: #{reply["kind"]}, #{reply["mode"]} mode" +
            (reply["session_after"] ? ", session #{reply["session_after"]}." : ".")
        else
          @output.puts "Restart started on #{where}."
          @output.puts "The agent daemon stops the agent, waits for the shell, and types the resume line once the new agent is ready."
          @output.puts "A failure is reported on the daemon's stderr; pass --wait to see it here."
        end
        @output.puts "Warning: #{reply["warning"]}" if reply["warning"]
      end

      def render_rows(action, name, rows, json:)
        return {exit_code: 0, results: rows} if json

        rows.each do |row|
          @output.puts restart_summary(row)
        end
        @output.puts "No pane of '#{name}' runs a coding agent." if rows.empty?
        {exit_code: 0, results: []}
      end

      def restart_summary(row)
        line = "pane #{row["pane"]} (#{row["pane_id"]}): #{row["kind"]}, #{row["state"] || "unknown"}"
        line = "session #{row["session"]}, #{line}" if row["unmanaged"]
        return "#{line} — not restartable" unless row["restartable"]
        return "#{line} — restart command unknown (the flags couldn't be read)" unless row["restart_command"]

        "#{line} — restart: #{row["restart_command"]}"
      end
    end
  end
end
