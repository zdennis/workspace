require "socket"
require "json"

module Workspace
  module Commands
    # Shows which panes in a workspace are running a coding agent, whether each
    # is working, idle, or waiting on a person, and what sub-agents they have
    # started.
    #
    # The daemon holds the state; this command only asks for it. That keeps one
    # code path behind both the table and `--json`, so what a future UI reads is
    # exactly what the table shows.
    class Sessions
      # Raised internally by {#fetch_silently} when a member workspace has no
      # agent daemon running; swallowed there so {#fetch_members} can omit
      # that member silently while any other {Workspace::Error} propagates.
      class NoAgentDaemonError < Workspace::Error
        # @return [String] `"no_daemon"`
        def code
          @code || "no_daemon"
        end
      end

      # The lock this column shows; see {Workspace::LockEnforcer::LOCK_NAME}.
      LOCK_NAME = "edit"

      # Bumped whenever the `--json` payload's shape changes in a
      # backward-incompatible way; matches the convention in
      # {Workspace::Commands::Lock} and {Workspace::Commands::Dev}.
      JSON_SCHEMA_VERSION = 1

      # @param config [Workspace::Config] socket path lookups
      # @param lock_namespace [Workspace::LockNamespace, nil] resolves the edit
      #   lock's store directory; nil hides the LOCK column entirely
      # @param lock_holder [Workspace::LockHolder, nil] checks holder/waiter
      #   liveness for the lock store; required together with +lock_namespace+
      # @param project_config [Workspace::ProjectConfig, nil] resolves the
      #   rendered workspace's project root, so the lock namespace matches the
      #   workspace being shown rather than the command's own Dir.pwd;
      #   required together with +lock_namespace+/+lock_holder+
      # @param snapshot_client [Workspace::AgentSnapshotClient, nil] reads each
      #   daemon's snapshot with a bounded read timeout; defaults to one built
      #   from +config+
      # @param output [IO] stream for the rendered table or JSON
      # @param error_output [IO] stream for the no-daemon message
      # @param clock [#now] time source, injected for deterministic tests
      # @param sleeper [#call] delay between refreshes, injected for tests
      # @param tmux [Workspace::Tmux, nil] reads each workspace's tmux socket
      #   and session name for the `--json` `tmux` block; nil leaves the block out
      def initialize(config:, lock_namespace: nil, lock_holder: nil, project_config: nil, output: $stdout,
        error_output: $stderr, snapshot_client: nil, clock: Time, sleeper: ->(seconds) { sleep(seconds) }, tmux: nil)
        @config = config
        @snapshot_client = snapshot_client || AgentSnapshotClient.new(config: config)
        @lock_namespace = lock_namespace
        @lock_holder = lock_holder
        @project_config = project_config
        @output = output
        @error_output = error_output
        @clock = clock
        @sleeper = sleeper
        @tmux = tmux
      end

      # @param name [String] workspace name; when `worktrees` is true, this is
      #   the root project (or one of its worktree config names, which is
      #   resolved back to its root)
      # @param json [Boolean] emit the raw payload instead of a table
      # @param watch [Boolean] redraw until interrupted
      # @param interval [Numeric] seconds between redraws when watching
      # @param worktrees [Boolean] also show sessions for every child
      #   worktree workspace of the root project (config names of the form
      #   `"<root>.worktree-*"`, per {Workspace::WorkspaceLineage}). A
      #   workspace whose agent daemon isn't running is omitted silently;
      #   only when none of them answer is the usual "no agent daemon"
      #   error raised, naming the root.
      # @return [Hash] {exit_code:} — 0 on success, 1 if `--json` was given
      #   and no agent daemon answered (the error is then written to stdout
      #   as `{"schema_version":1,"ok":false,"error":...}` instead of being raised,
      #   matching `lock status --json` and `dev status --json`); this
      #   applies on the non-watch path and also stops watch mode the same
      #   way when the daemon disappears mid-watch. Watch mode otherwise
      #   loops until interrupted and never returns.
      # @raise [Workspace::Error] if no agent daemon is listening and `json`
      #   is false
      def call(name:, json: false, watch: false, interval: 2, worktrees: false)
        @name = name
        @worktrees = worktrees
        return call_once(json) unless watch

        loop do
          render_current(json, clear: true)
          @sleeper.call(interval)
        end
      rescue Interrupt
        @output.puts ""
      rescue Workspace::Error => e
        raise unless json
        @output.puts JSON.generate(Workspace::JsonEnvelope.from_exception(JSON_SCHEMA_VERSION, e))
        {exit_code: 1}
      end

      # Stamps a daemon snapshot, in place, with what `call` adds to it: each
      # pane's cleaned waiting message, its lock columns and its open-question
      # count. A column that can't be read is left off the panes, never zeroed.
      #
      # @param name [String] workspace name
      # @param snapshot [Hash] a daemon snapshot, as {Workspace::AgentSnapshotClient#fetch} returns it
      # @return [Hash] +snapshot+
      def annotate(name, snapshot)
        prepare(name, snapshot)
        snapshot
      end

      private

      def call_once(json)
        render_current(json)
        {exit_code: 0}
      rescue Workspace::Error => e
        raise unless json
        @output.puts JSON.generate(Workspace::JsonEnvelope.from_exception(JSON_SCHEMA_VERSION, e))
        {exit_code: 1}
      end

      # Fetches (root snapshot, or every member's when `--worktrees`) and
      # renders it. Shared by the watch loop and the single-shot path so
      # they never diverge on how `@worktrees` is handled. Fetches before
      # clearing the screen, so a failed fetch (no agent daemon) leaves the
      # previous frame, or nothing, on screen instead of a blank one.
      def render_current(json, clear: false)
        if @worktrees
          pairs = fetch_members(@name)
          @output.print "\e[H\e[2J" if clear
          render_members(pairs, json)
        else
          snapshot = fetch(@name)
          @output.print "\e[H\e[2J" if clear
          render(snapshot, json)
        end
      end

      # Root project plus every worktree config that belongs to it, root
      # first and children sorted, mirroring {Workspace::Commands::Tile}'s
      # `"#{project}."` prefix match.
      def members(root)
        root = WorkspaceName.project_of(root)
        prefix = "#{root}#{WorkspaceName::SEPARATOR}"
        children = @project_config ? @project_config.available_projects.select { |n| n.start_with?(prefix) }.sort : []
        [root, *children]
      end

      # Fetches every member's snapshot, silently dropping any whose agent
      # daemon isn't running. Raises the usual "no agent daemon" error,
      # naming the root, only when none of them answer.
      def fetch_members(root)
        pairs = members(root).filter_map { |member|
          snapshot = fetch_silently(member)
          [member, snapshot] if snapshot
        }
        return pairs if pairs.any?
        raise NoAgentDaemonError, "No agent daemon for '#{root}'.\nStart one with:  workspace agentd #{root}"
      end

      def fetch_silently(name)
        fetch(name)
      rescue NoAgentDaemonError
        nil
      end

      # Renders one section per member that answered: the same heading and
      # table (or JSON payload) as a single-workspace {#render}, separated
      # by a blank line in table mode, or collected under a `"workspaces"`
      # array in JSON mode.
      def render_members(pairs, json)
        if json
          workspaces = pairs.map { |member, snapshot| prepared_payload(member, snapshot) }
          return @output.puts JSON.pretty_generate({"schema_version" => JSON_SCHEMA_VERSION, "ok" => true, "workspaces" => workspaces})
        end

        pairs.each_with_index do |(member, snapshot), index|
          @output.puts "" if index.positive?
          prepare(member, snapshot)
          render_table(snapshot)
        end
      end

      def prepared_payload(member, snapshot)
        prepare(member, snapshot)
        json_payload(member, snapshot)
      end

      def fetch(name)
        @snapshot_client.fetch(name)
      rescue AgentSnapshotClient::Unavailable => e
        raise NoAgentDaemonError, e.message
      end

      def render(snapshot, json)
        prepare(@name, snapshot)
        return @output.puts(JSON.pretty_generate(json_payload(@name, snapshot))) if json

        render_table(snapshot)
      end

      # Cleans waiting messages and stamps the LOCK/ASK columns for one
      # member's panes, scoped to that member's own lock namespace and ask
      # store (each `apply_*_column` takes the workspace name explicitly,
      # rather than reading shared state, since `prepare` is called once per
      # member under `--worktrees`).
      def prepare(name, snapshot)
        panes = snapshot["panes"] || []
        # The daemon cleans messages as they arrive, but one started before an
        # upgrade may not, and --json output reaches terminals and scripts too.
        panes.each { |pane| pane["waiting_message"] &&= SessionMonitor.clean_message(pane["waiting_message"]) }
        apply_lock_column(name, panes)
        apply_ask_column(name, panes)
        apply_queue_column(name, panes)
      end

      # Stamps each coding-agent pane with `queued`: how many prompts
      # `agent-run send --when-idle` holds for it (`queued` and `delivering`
      # both; 0 for none). Reads the workspace's queue file once. A file that
      # can't be read leaves `queued` off, never 0.
      def apply_queue_column(name, panes)
        return unless name
        counts = PromptQueueStore.new(path: @config.prompt_queue_path(name)).entries.group_by { |e| e["pane_id"] }
        panes.each { |pane| pane["queued"] = counts[pane["pane_id"]]&.size || 0 unless pane["kind"] == "shell" }
      rescue Workspace::Error => e
        @error_output.puts "workspace sessions: not showing queued prompts: #{e.message}"
      end

      def json_payload(name, snapshot)
        payload = {"schema_version" => JSON_SCHEMA_VERSION, "ok" => true}.merge(snapshot)
        payload["schema_version"] = JSON_SCHEMA_VERSION
        payload["tmux"] = tmux_block(name) if @tmux
        payload
      end

      # Where a client finds the workspace's tmux session: the socket its
      # tmuxinator config starts it on (`-S` is a path, `-L` a name; the
      # default server is the name `default`) and the session name tmux stores.
      def tmux_block(name)
        flag, value = @tmux.socket_arguments(name)
        socket = case flag
        when "-S" then {"kind" => "path", "value" => value}
        when "-L" then {"kind" => "name", "value" => value}
        else {"kind" => "name", "value" => "default"}
        end
        {"socket" => socket, "session" => @tmux.session_name_for(name)}
      end

      def render_table(snapshot)
        panes = snapshot["panes"] || []
        @output.puts "workspace: #{snapshot["workspace"]}"
        @output.puts ""
        return @output.puts "  no panes" if panes.empty?

        @output.puts format_row("PANE", "KIND", "TITLE", "STATE", "IDLE", "LOCK", "ASK")
        panes.each { |pane| render_pane(pane) }
      end

      def render_pane(pane)
        @output.puts format_row(
          "#{pane["window"] || 0}.#{pane["index"]}",
          pane["kind"],
          truncate(pane["label"] || pane["title"], 22),
          pane["state"],
          duration(pane["idle_seconds"]),
          pane["lock"],
          pane["open_questions"].to_i.positive? ? "#{pane["open_questions"]} asked" : ""
        )
        render_waiting(pane) if pane["state"] == "waiting"
        Array(pane["agents"]).each { |agent| render_agent(agent) }
      end

      # Indented like a sub-agent row, so the reason reads as belonging to the
      # pane above it.
      # The tool of the oldest wait a permission request opened; `waiting_tool`
      # speaks for the oldest wait of any kind. A row without `waits` falls
      # back to `waiting_tool`.
      def permission_tool(pane)
        return pane["waiting_tool"] unless pane["waits"]

        Array(pane["waits"]).select { |w| w["permission"] }.min_by { |w| w["since"].to_s }&.dig("tool")
      end

      def render_waiting(pane)
        reason = (pane["waiting_reason"] == "waiting_permission") ? ["waiting (permission#{": #{permission_tool(pane)}" if permission_tool(pane)})"] : []
        text = (reason + [pane["waiting_message"]].compact).join(": ")
        @output.puts "#{" " * 16}└─ #{truncate(text, 60)}" unless text.empty?
      end

      # Loads every lock in the project's namespace once per render — never
      # per pane — and stamps each pane with both the human `"lock"` string
      # (each held/queued lock the pane is party to, joined with a space,
      # e.g. `"edit ✓ devenv #2"`) and structured fields for `--json`
      # consumers: `"lock_state"` ("held", "queued", or nil), `"lock_position"`
      # (1-based live-queue position, or nil), and `"lock_name"` (the lock's
      # name, or nil) describe the {LOCK_NAME} lock when the pane holds or
      # queues for it, else the pane's first lock (by the same edit-first,
      # alphabetical ordering as the label), for backward compatibility with
      # consumers written before multi-lock support. A `"locks"` array of
      # `{"name" => ..., "state" => ..., "position" => ...}` carries every
      # lock the pane is party to, in that same order.
      #
      # A holder or waiter flagged `"stale"` (its pid is no longer alive) is
      # treated as absent: it never renders "✓" or "held", and it is skipped
      # when numbering the queue, so `#1`/position 1 always refers to the
      # next live waiter.
      #
      # Hides the whole column — leaving `"lock"`, `"lock_state"`,
      # `"lock_position"`, `"lock_name"`, and `"locks"` all unset — when the
      # rendered workspace's project root can't be resolved, rather than
      # guessing at some other project's lock state via the command's own
      # working directory.
      def apply_lock_column(name, panes)
        return unless @lock_namespace && @lock_holder

        root = project_root(name)
        return unless root

        positions = lock_positions(root)
        panes.each do |pane|
          entries = positions[pane["pane_id"]] || []
          pane["lock"] = entries.map { |e| e[:label] }.join(" ")
          pane["locks"] = entries.map { |e| {"name" => e[:name], "state" => e[:state], "position" => e[:position]} }
          primary = entries.find { |e| e[:name] == LOCK_NAME } || entries.first
          pane["lock_state"] = primary ? primary[:state] : nil
          pane["lock_position"] = primary ? primary[:position] : nil
          pane["lock_name"] = primary ? primary[:name] : nil
        end
      end

      def project_root(name)
        return nil unless @project_config && name
        @project_config.project_root_for(name)
      end

      # Stamps each pane with `"open_questions"`, the count of unanswered
      # `workspace ask` questions recorded against that pane. A question
      # recorded outside tmux carries no pane id, so it is not counted
      # against any row here; `workspace ask list` still shows it. A store
      # that can't be read leaves the column off with a warning, so the rest
      # of `sessions` still works.
      def apply_ask_column(name, panes)
        return unless name
        records = AskStore.new(path: @config.ask_state_path(name), error_output: @error_output).list(open_only: true)
        by_pane = records.group_by { |r| r["pane"] }
        panes.each { |pane| pane["open_questions"] = by_pane[pane["pane_id"]]&.size || 0 }
      rescue Workspace::Error => e
        @error_output.puts "workspace sessions: not showing open questions: #{e.message}"
      end

      # Returns pane_id => ordered array of lock-entry hashes (`:label`,
      # `:state`, `:position`, `:name`), ordered {LOCK_NAME} first, then every
      # other lock name alphabetically, so the label and the primary
      # `--json` fields stay deterministic across renders.
      #
      # A pane is only ever stamped with one entry per lock name, even when
      # multiple agents sharing that pane are party to the same lock (e.g.
      # one holds it while another queues, or two both queue): held beats
      # queued, and among queued entries the lowest live-queue position wins.
      def lock_positions(root)
        namespace = @lock_namespace.resolve(cwd: root)
        store = LockStore.new(dir: namespace[:dir], liveness: @lock_holder)
        statuses = store.status
        names = statuses.keys.sort_by { |name| [(name == LOCK_NAME) ? 0 : 1, name] }

        by_pane_and_name = {}
        names.each do |name|
          entry = statuses[name] || {}
          holder = entry["holder"]
          if holder && holder["pane"] && !holder["stale"]
            by_pane_and_name[[holder["pane"], name]] = {label: "#{name} ✓", state: "held", position: nil, name: name}
          end
          live_waiters = (entry["queue"] || []).reject { |waiter| waiter["stale"] }
          live_waiters.each_with_index do |waiter, i|
            next unless waiter["pane"]
            position = i + 1
            key = [waiter["pane"], name]
            existing = by_pane_and_name[key]
            next if existing && (existing[:state] == "held" || existing[:position] <= position)
            by_pane_and_name[key] = {label: "#{name} ##{position}", state: "queued", position: position, name: name}
          end
        end

        positions = Hash.new { |h, k| h[k] = [] }
        by_pane_and_name.each do |(pane, _name), entry|
          positions[pane] << entry
        end
        positions.each_value { |entries| entries.sort_by! { |e| [(e[:name] == LOCK_NAME) ? 0 : 1, e[:name]] } }
        positions
      rescue Workspace::Error
        Hash.new { |h, k| h[k] = [] }
      end

      # Indented to start under the TITLE column so a sub-agent reads as
      # belonging to the pane above it.
      def render_agent(agent)
        @output.puts format("%-16s%-24s%-10s", "",
          "└─ #{truncate(agent["name"], 20)}", agent["state"]).rstrip
      end

      def format_row(pane, kind, title, state, idle, lock = "", ask = "")
        format("%-6s%-10s%-24s%-10s%-8s%-10s%s", pane, kind, title, state, idle, lock, ask).rstrip
      end

      def truncate(value, width)
        text = value.to_s
        (text.length > width) ? "#{text[0, width - 1]}…" : text
      end

      def duration(seconds)
        return "" if seconds.nil?
        return "#{seconds}s" if seconds < 60
        return "#{seconds / 60}m#{seconds % 60}s" if seconds < 3600
        "#{seconds / 3600}h#{(seconds % 3600) / 60}m"
      end
    end
  end
end
