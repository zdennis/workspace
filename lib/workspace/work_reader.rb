require "json"

module Workspace
  # Reads work items for `workspace work` and the daemon's `work_changed` watch: a workspace's going runs
  # ({WorkflowStatus#runs}), its goal ({GoalReader#read}, delivery not judged so no git runs), its work queue
  # items and the tmux block, handed to {WorkItems}. A source that cannot be read (a {Workspace::Error}, a
  # system call or a JSON error) is skipped and the rest kept; the result names each source skipped, so a
  # caller can report it or leave a pass out instead of acting on a partial read.
  class WorkReader
    # What one workspace's read gave.
    #
    # @!attribute items [Array<Hash>] the workspace's items as {WorkItems#items} gives them
    # @!attribute skipped [Array<String>] the sources that could not be read, among `runs`, `goal`, `queue`,
    #   `tmux`, `project`, `marks` (the run marks) and `queue_history` (read only for a queued item with needs; its items
    #   are still listed, without a verdict on their needs); empty when all were read
    Result = Struct.new(:items, :skipped, keyword_init: true)

    # Gives {GoalReader} a workspace's panes from its agent daemon's socket, for a caller that is not the
    # daemon.
    class DaemonMonitor
      # @param workspace [String]
      # @param client [#fetch] an {AgentSnapshotClient}
      # @param timeout [Numeric] seconds to wait for the daemon's reply
      def initialize(workspace:, client:, timeout: 0.25)
        @workspace = workspace
        @client = client
        @timeout = timeout
      end

      # @return [Hash] the daemon's snapshot, or `{"panes" => []}` when no daemon answers
      def snapshot
        @client.fetch(@workspace, timeout: @timeout)
      rescue AgentSnapshotClient::Unavailable
        # No daemon or no reply in time: the goal is judged without panes, not left out.
        {"panes" => []}
      end
    end

    # A monitor that never asks a daemon and has no panes, for a read that must not wait on one (the cockpit's
    # first frame). Goals and runs are judged without panes, as when no daemon answers.
    class NoDaemonMonitor
      # @return [Hash] `{"panes" => []}`
      def snapshot
        {"panes" => []}
      end
    end

    # @param status [#runs] {WorkflowStatus}: `runs(workspace:)` gives `{"runs" => [...]}`
    # @param goal_reader_for [#call] given the workspace, gives its {GoalReader} (`#read(runs:)`); the CLI builds
    #   it over a {DaemonMonitor}, the daemon over its own monitor
    # @param queue_store_for [#call] given the workspace, gives its {WorkQueueStore} (`#snapshot`)
    # @param queue_history_for [#call, nil] given the workspace, gives its {WorkQueueHistory} (`#entries`); read only when a
    #   queued item has needs. nil leaves such an item without a verdict
    # @param run_store [#going] {WorkflowRunStore}: the going runs, whose definitions give the run marks
    # @param socket_block [#for] {TmuxSocketBlock}
    # @param project_of [#call, nil] given the workspace, gives its project's name (or nil); nil names no project
    # @param items [#items] {WorkItems}
    # @param project_queue_names [#call, nil] gives the names of the projects that have a work queue file; nil reads none
    # @param project_queue_store_for [#call, nil] given a project name, gives its {WorkQueueStore} (`#peek`)
    # @param project_queue_history_for [#call, nil] given a project name, gives its {WorkQueueHistory}; read only when a
    #   queued item of the project has needs. nil leaves such an item without a verdict
    # @param marks [Boolean] when false, no run marks (dots, loops) are built and the going runs are not read for
    #   them; the daemon's `work_changed` watch compares only state and reason code
    def initialize(status:, goal_reader_for:, queue_store_for:, run_store:, socket_block:, project_of: nil, items: WorkItems.new, marks: true, queue_history_for: nil, project_queue_names: nil, project_queue_store_for: nil, project_queue_history_for: nil)
      @project_queue_history_for = project_queue_history_for
      @project_queue_names = project_queue_names
      @project_queue_store_for = project_queue_store_for
      @queue_history_for = queue_history_for
      @status = status
      @goal_reader_for = goal_reader_for
      @queue_store_for = queue_store_for
      @run_store = run_store
      @socket_block = socket_block
      @project_of = project_of
      @items = items
      @marks = marks
    end

    # Reads one workspace, reading only its runs.
    #
    # @param workspace [String]
    # @return [Result]
    def items(workspace)
      rows = guarded("runs") { Array(@status.runs(workspace: workspace)["runs"]) }
      stored = stored_runs { @run_store.going.select { |run| run.workspace == workspace } }
      read(workspace, rows, stored)
    end

    # Reads many workspaces with one read of the going runs, not one per workspace. A queue item whose run is in
    # another of them is left out, since the run is listed there; {#items} keeps it.
    #
    # @param workspaces [Array<String>]
    # @return [Hash{String=>Result}] one result per workspace
    def items_for(workspaces)
      rows = guarded("runs") { Array(@status.runs["runs"]).group_by { |row| row["workspace"] } }
      stored = stored_runs { @run_store.going.group_by(&:workspace) }
      listed = (rows.value || {}).values_at(*workspaces).compact.flatten.map { |row| row["id"] }
      workspaces.to_h do |workspace|
        [workspace, read(workspace, grouped(rows, workspace), grouped(stored, workspace), listed: listed)]
      end
    end

    # Reads project work queues, each with {WorkQueueStore#peek}, so no lock and no lock file is made. A queue that
    # cannot be read is skipped and named in its result.
    #
    # @param projects [Array<String>, nil] the projects to read; nil reads every project that has a queue file
    # @param listed [Array<String>] ids of runs the same list shows, so a queue item whose run is listed is left out
    # @return [Hash{String=>Result}] one result per project; its `skipped` is `["queue"]` or empty, and a name
    #   whose queue file is not there gives no items
    def project_items_for(projects = nil, listed: [])
      return {} unless @project_queue_names && @project_queue_store_for
      names = projects ? projects.uniq : Array(@project_queue_names.call)
      names.sort.to_h do |project|
        queue = guarded("queue") { @project_queue_store_for.call(project).peek }
        queued = queue.failed ? nil : Array(queue.value["items"])
        history = needs_history(queued, @project_queue_history_for && -> { @project_queue_history_for.call(project) })
        built = queue.failed ? [] : @items.project_items(project: project, queue_items: queued, queue_revision: queue.value["revision"], listed_runs: listed, needs: needs_for(Read.new(queued, nil), history))
        [project, Result.new(items: built, skipped: [queue.failed, history.failed].compact)]
      end
    end

    private

    # A source read: its value, or the fallback and its name noted when it could not be read.
    Read = Struct.new(:value, :failed)

    def guarded(name)
      Read.new(yield, nil)
    rescue Workspace::Error, SystemCallError, JSON::ParserError
      Read.new(nil, name)
    end

    def stored_runs(&block)
      @marks ? guarded("marks", &block) : Read.new({}, nil)
    end

    def grouped(read, workspace)
      read.failed ? read : Read.new(read.value[workspace] || [], nil)
    end

    def read(workspace, rows, stored, listed: [])
      failed = [rows.failed, stored.failed].compact
      goal = guarded("goal") { @goal_reader_for.call(workspace).read(runs: rows.value) }
      queue_snapshot = guarded("queue") { @queue_store_for.call(workspace).snapshot }
      queue = Read.new(queue_snapshot.failed ? nil : Array(queue_snapshot.value["items"]), queue_snapshot.failed)
      tmux = guarded("tmux") { @socket_block.for(workspace) }
      project = guarded("project") { @project_of&.call(workspace) }
      history = needs_history(queue.value, @queue_history_for && -> { @queue_history_for.call(workspace) })
      failed += [goal, queue, tmux, project, history].filter_map(&:failed)
      marks = marks(stored.value || [])
      built = @items.items(workspace: workspace, project: project.value, tmux: tmux.value || {}, runs: rows.value || [], goal: goal.value,
        queue_items: queue.value || [], needs: needs_for(queue, history), queue_revision: queue_snapshot.value&.dig("revision"), dots: marks[:dots], loops: marks[:loops], listed_runs: listed)
      Result.new(items: built, skipped: failed)
    end

    # The history is read after the queue, so an item that finishes in between is in at least one of them.
    def needs_history(items, history_of)
      return Read.new(nil, nil) unless history_of && Array(items).any? { |item| item["state"] == "queued" && item["needs"].to_a.any? }
      guarded("queue_history") { history_of.call.entries(prune: false) }
    end

    def needs_for(queue, history)
      return nil if queue.failed || history.failed || history.value.nil?
      WorkQueueNeeds.new(items: queue.value, finished: -> { history.value })
    end

    def marks(stored)
      stored.each_with_object({dots: {}, loops: {}}) do |run, found|
        next unless run.definition.is_a?(Hash)
        marked = WorkflowGraphStates.mark(WorkflowGraph.build(run.definition).to_h, run, now: nil)
        found[:dots][run.id] = WorkflowGraphLine.render(marked)
        found[:loops][run.id] = marked["edges"].select { |edge| %w[fail route].include?(edge["kind"]) }.to_h { |edge| [edge["loop_key"], edge["loops"]] }
      end
    end
  end
end
