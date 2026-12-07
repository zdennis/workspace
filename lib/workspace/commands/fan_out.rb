module Workspace
  module Commands
    # Sends one message to the main agent pane of every running workspace that matches, so a
    # person or an agent need not name each workspace. Backs `fan-out`.
    #
    # Workspaces are picked from the tmuxinator configs by case-insensitive substring of their
    # name, then kept only when their tmux session is running. The text goes through the
    # agent daemon's `--when-idle` path ({Commands::Send#through_daemon}), so a busy pane
    # queues it. One workspace failing never stops the others. The command prints nothing: the
    # caller owns all output, so the sender it is given must not print either.
    class FanOut
      # Outcomes of a row whose pane got, or on a dry run would get, the message.
      REACHED = %w[delivered queued would_send].freeze

      # @param project_config [Workspace::ProjectConfig] lists the workspace names (`available_projects`)
      # @param liveness [Workspace::Liveness] tells running workspaces from stopped ones
      # @param panes [Workspace::PaneDispatch] reads the daemon's panes and picks the main agent pane
      # @param binder [Workspace::Commands::Binding] names the going run that owns a pane
      # @param sender [Workspace::Commands::Send] hands the text to the agent daemon; build it with a quiet output
      def initialize(project_config:, liveness:, panes:, binder:, sender:)
        @project_config = project_config
        @liveness = liveness
        @panes = panes
        @binder = binder
        @sender = sender
      end

      # @param patterns [Array<String>] case-insensitive substrings of workspace names; any one
      #   matching picks a workspace; empty picks every running workspace
      # @param body [String] the text to type, at most {PromptQueueStore::MAX_BYTES} bytes
      # @param dry_run [Boolean] report the panes that would be sent to, and send nothing
      # @param include_runs [Boolean] also send to a pane a going workflow run owns
      # @param self_pane [String, nil] the caller's own pane id ("%19"), which is never sent to
      # @return [Hash] `{results:, exit_code:, status:}`, the shape {CLI::Common#run_action} takes;
      #   status is `failed` when no row reached a pane, even if none failed (all skipped).
      #   Each row has `"workspace"` and an `"outcome"`: `delivered` or `queued` (with `"pane"`,
      #   `"id"`, `"position"`), `would_send`, `skipped` (`"reason"`: `self`, `run_owned` with
      #   `"run"`, or `unknown_liveness`) or `failed` (`"code"`, `"message"`, `"details"`, and
      #   `"maybe_delivered"` when the text may already be in the pane)
      # @raise [Workspace::UsageError] when the body is over the limit or a pattern is blank; nothing is sent
      # @raise [Workspace::Error] code `no_matching_workspaces` when no running workspace matches
      def call(patterns:, body:, dry_run: false, include_runs: false, self_pane: nil)
        if body.bytesize > PromptQueueStore::MAX_BYTES
          raise Workspace::UsageError.new("The message is #{body.bytesize} bytes; fan-out takes at most #{PromptQueueStore::MAX_BYTES}.",
            details: {"limit" => PromptQueueStore::MAX_BYTES})
        end

        if patterns.any? { |pattern| pattern.strip.empty? }
          raise Workspace::UsageError, "A pattern is blank, which would match every workspace; leave patterns out to pick them all."
        end

        skipped, targets = pick_targets(patterns.map(&:strip))
        results = skipped + targets.map { |name| send_to(name, body, dry_run, include_runs, self_pane) }
        status = JsonEnvelope.action_status(results)
        status = "failed" if results.none? { |row| REACHED.include?(row["outcome"]) }
        status = "dry_run" if dry_run && status == "ok"
        {results: results, exit_code: JsonEnvelope::ACTION_EXIT_CODES.fetch(status), status: status}
      end

      private

      def pick_targets(patterns)
        wanted = patterns.map(&:downcase)
        names = @project_config.available_projects.select do |name|
          wanted.empty? || wanted.any? { |pattern| name.downcase.include?(pattern) }
        end
        alive = @liveness.call(names)
        targets = names.select { |name| alive[name] == true }
        unknown = names.select { |name| alive[name].nil? }
        if targets.empty? && unknown.empty?
          raise Workspace::Error.new("No running workspace matches #{patterns.empty? ? "(no filter)" : patterns.map(&:inspect).join(", ")}.",
            code: "no_matching_workspaces", details: {"patterns" => patterns})
        end
        [unknown.map { |name| skip(name, "unknown_liveness") }, targets]
      end

      def skip(name, reason, extra = {})
        {"workspace" => name, "outcome" => "skipped", "reason" => reason}.merge(extra)
      end

      def send_to(name, body, dry_run, include_runs, self_pane)
        panes = @panes.panes(name)
        pane = @panes.main_pane(name, panes, preferred: nil, what: "the message")
        pane_id = pane["pane_id"]
        return skip(name, "self", "pane" => pane_id) if pane_id == self_pane

        run = include_runs ? nil : @binder.owning_run(pane: pane_id)
        return skip(name, "run_owned", "pane" => pane_id, "run" => run) if run
        return {"workspace" => name, "outcome" => "would_send", "pane" => pane_id} if dry_run

        reply = @sender.through_daemon(name: name, pane: pane_id, body: body, when_idle: true, json: true)
        row = {"workspace" => name, "outcome" => reply["queued"] ? "queued" : "delivered", "pane" => pane_id}
        row.merge(reply.slice("id", "position"))
      rescue Workspace::Error => e
        failure(name, e)
      end

      def failure(name, error)
        row = {"workspace" => name, "outcome" => "failed", "code" => error.code, "message" => error.message, "details" => error.details}
        row["maybe_delivered"] = true if error.details["maybe_delivered"] || error.code == "not_submitted"
        row
      end
    end
  end
end
