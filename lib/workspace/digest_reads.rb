module Workspace
  # The digest's re-reads: what the stores say now about the thing an event line names ({#for_line}), or about
  # everything the digest watches ({#full}). It returns the string-keyed facts {DigestFold} consumes and
  # never writes. A key that is absent means "not read"; the fold then trusts the event.
  #
  # Inbox facts come from the stored items of each scope, never from derived rows, so a cause is not counted
  # twice. Pane facts come from the agent daemon and are left out when the daemon cannot be reached.
  class DigestReads
    # Seconds a daemon snapshot may take before the pane facts are left out.
    SNAPSHOT_TIMEOUT = 1.5

    # Run states that mean a run has ended.
    TERMINAL_STATES = %w[completed failed cancelled].freeze

    # Event types whose line names a pane to re-read.
    PANE_TYPES = %w[notification agent_alert agent_state].freeze

    # @param config [Workspace::Config] where the inbox, ask and queue files live
    # @param run_store [Workspace::WorkflowRunStore] going and finished runs
    # @param inbox_store_factory [#call] `path:, scope:` to an {InboxStore}
    # @param ask_store_factory [#call] a path to an {AskStore}
    # @param queue_store_factory [#call] a workspace name to a {WorkQueueStore}
    # @param snapshot_client [Workspace::AgentSnapshotClient, nil] nil leaves pane facts out
    # @param pane_workspaces [#call, nil] returns the workspace names whose panes {#full} reads; nil leaves
    #   `panes` out of the full read
    # @param snapshot_timeout [Numeric] seconds to wait for each daemon's reply
    def initialize(config:, run_store:, inbox_store_factory:, ask_store_factory:, queue_store_factory:,
      snapshot_client: nil, pane_workspaces: nil, snapshot_timeout: SNAPSHOT_TIMEOUT)
      @config = config
      @run_store = run_store
      @inbox_store_factory = inbox_store_factory
      @ask_store_factory = ask_store_factory
      @queue_store_factory = queue_store_factory
      @snapshot_client = snapshot_client
      @pane_workspaces = pane_workspaces
      @snapshot_timeout = snapshot_timeout
      @snapshots = {}
    end

    # Starts a batch of {#for_line} reads: each workspace's daemon is asked at most once until the next call.
    #
    # @return [void]
    def begin_batch
      @snapshots = {}
    end

    # Re-reads the one thing a line names.
    #
    # @param line [Hash] an event line as {EventStream} reads it
    # @return [Hash] the fact for that line (`run`, `asks`, `inbox`, `queue` or `pane`), `{}` when the line names
    #   nothing to re-read or the read is not possible
    def for_line(line)
      f = fields(line)
      workspace = f["workspace"] || f["project"]
      case line["type"]
      when "workflow_changed", "workflow_process_exited"
        f["run_id"] ? {"run" => run_fact(f["run_id"])} : {}
      when "ask_created", "ask_answered", "ask_withdrawn"
        workspace ? {"asks" => asks_of(workspace)} : {}
      when "inbox_changed" then inbox_for(f)
      when "work_queue_item_finished", "work_queue_item_held", "work_queue_paused"
        workspace ? {"queue" => queue_of(workspace)} : {}
      when *PANE_TYPES then pane_for(f["pane_id"], workspace)
      else {}
      end
    end

    # Re-reads everything the digest watches, for a reconcile.
    #
    # @return [Hash] `runs`, `asks`, `inbox`, `queues` and, when the daemons answered, `panes`
    def full
      facts = {
        "runs" => @run_store.going.map { |run| shape_run(run) },
        "asks" => workspaces_with(@config.ask_state_path("*")).flat_map { |name| asks_of(name).map { |ask| ask.merge("workspace" => name) } },
        "inbox" => inbox_scopes,
        "queues" => workspaces_with(@config.work_queue_path("*")).map { |name| queue_of(name) }
      }
      panes = all_panes
      facts["panes"] = panes if panes
      facts
    end

    private

    # A lifecycle line carries its fields under `data`, a hook line flat.
    def fields(line)
      data = line["data"]
      data.is_a?(Hash) ? line.except("data").merge(data) : line
    end

    # --- runs

    def run_fact(run_id)
      shape_run(@run_store.run(run_id))
    rescue Workspace::Error
      {"id" => run_id, "terminal" => true}
    end

    def shape_run(run)
      reason = run.reason_for(run.current)
      code = reason.is_a?(Hash) ? reason["code"] : reason
      details = reason.is_a?(Hash) ? reason["details"] : nil
      {"id" => run.id, "workspace" => run.workspace, "state" => run.state, "step" => run.current,
       "reason" => code, "reason_kind" => details.is_a?(Hash) ? details["kind"] : nil,
       "reason_since" => reason.is_a?(Hash) ? reason["since"] : nil, "paused" => run.paused, "parked" => !run.parked.nil?, "parked_expires_at" => run.parked&.to_h&.dig("expires_at"), "gate_waiting" => run.current_step&.gate_waiting? || false,
       "terminal" => TERMINAL_STATES.include?(run.state)}
    end

    def run_going?(run_id)
      return nil unless run_id
      @run_store.going?(run_id)
    end

    # --- asks

    def asks_of(workspace)
      @ask_store_factory.call(@config.ask_state_path(workspace)).list(open_only: true).map do |ask|
        {"id" => ask["id"], "question" => ask["question"], "pane_id" => ask["pane"], "asked_at" => ask["asked_at"]}
      end
    end

    # --- inbox

    def inbox_for(f)
      kind = f["scope"]
      path = case kind
      when "global" then @config.inbox_path("global")
      when "workspace" then @config.inbox_path("workspace", f["scope_key"]) if f["scope_key"]
      when "project" then @config.inbox_path("project", f["scope_key"], name: f["project"]) if f["scope_key"]
      end
      return {} unless path
      {"inbox" => scope_fact(kind, path)}
    rescue ArgumentError
      {}
    end

    def inbox_scopes
      dir = @config.inbox_dir
      paths = Dir.glob(File.join(dir, "workspace", "*.json")).sort.map { |path| ["workspace", path] }
      paths += Dir.glob(File.join(dir, "project", "*.json")).sort.map { |path| ["project", path] }
      global = @config.inbox_path("global")
      paths << ["global", global] if File.exist?(global)
      paths.map { |kind, path| scope_fact(kind, path) }
    end

    def scope_fact(kind, path)
      base = File.basename(path, ".json")
      label = (kind == "global") ? "global" : "#{kind}:#{base}"
      store = @inbox_store_factory.call(path: path, scope: label)
      items = store.list.map { |item| inbox_item(item) }
      {"scope" => label, "workspace" => (kind == "workspace") ? base : nil, "items" => items}
    end

    def inbox_item(item)
      run_id = item.dig("links", "run_id")
      terminal = (item["type"] == "review_request") ? run_terminal(run_id) : nil
      {"id" => item["id"], "type" => item["type"], "title" => item["title"], "dedupe_key" => item["dedupe_key"],
       "state" => item["state"], "run_id" => run_id, "run_terminal" => terminal}
    end

    # False for a run that is going; true for one that ended or is unknown or has no id.
    def run_terminal(run_id)
      !run_going?(run_id)
    end

    # --- queues

    def queue_of(workspace)
      snapshot = @queue_store_factory.call(workspace).snapshot
      held = Array(snapshot["items"]).select { |item| item["state"] == "held" }.map { |item| {"id" => item["id"], "reason" => item["reason"]} }
      {"workspace" => workspace, "paused" => snapshot["paused"] ? true : false, "held" => held}
    end

    # The names under the state directory that have the file +pattern+ names, with `*` where the name goes.
    def workspaces_with(pattern)
      prefix, suffix = pattern.split("*", 2)
      Dir.glob(pattern).sort.map { |path| path[prefix.size...(path.size - suffix.size)] }
        .reject { |name| name.empty? || name.include?("/") }
    end

    # --- panes

    def pane_for(pane_id, workspace)
      return {} unless pane_id && workspace && @snapshot_client
      row = snapshot_panes(workspace).find { |pane| pane["pane_id"] == pane_id }
      return {} unless row
      {"pane" => pane_fact(row, workspace)}
    end

    # The workspace's panes from its daemon, asked once per batch; a daemon that cannot answer reads as no panes.
    def snapshot_panes(workspace)
      @snapshots.fetch(workspace) do
        @snapshots[workspace] = begin
          Array(@snapshot_client.fetch(workspace, timeout: @snapshot_timeout)["panes"])
        rescue Workspace::Error
          []
        end
      end
    end

    # Nil when any daemon cannot answer: a part of the panes would make the fold resolve the rest.
    def all_panes
      return nil unless @snapshot_client && @pane_workspaces
      @pane_workspaces.call.flat_map do |workspace|
        Array(@snapshot_client.fetch(workspace, timeout: @snapshot_timeout)["panes"]).map { |row| pane_fact(row, workspace) }
      end
    rescue Workspace::Error
      nil
    end

    def pane_fact(row, workspace)
      {"pane_id" => row["pane_id"], "workspace" => workspace, "state" => row["state"], "waiting_reason" => row["waiting_reason"]}
    end
  end
end
