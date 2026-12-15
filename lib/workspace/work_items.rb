module Workspace
  # The work items of one workspace, from reads that already exist: its going runs (rows as
  # {WorkflowStatus#runs} gives them), its goal reading ({GoalReader#read}'s Hash), its work queue items and
  # the tmux block. It reads nothing and runs nothing, so `workspace work` and the daemon's watch cannot
  # disagree about an item's shape or state.
  #
  # An item is `id`, `kind`, `project`, `workspace`, `title`, `state`, `reason` (`code`, `text`, `since`,
  # `source`), `run` (`id`, `workflow`, `node`, `attempt`, `loops`, `dots`; nil for an item with no run), `tmux`
  # (`socket`, `session`, `pane`), `holds`, `blocked_by` and `actions` (`label`, `argv`, `needs`).
  #
  # A workspace's goal and its newest going run are one item, `kind: "goal"`, id `goal:<workspace>`. Any
  # further going run is `kind: "run"`, id `run:<run id>`; a queue item is `kind: "queue"`, id
  # `queue:<workspace>:<item id>`; a project's queue item (see {#project_items}) has id `queue:@<project>:<item id>`,
  # `project` set and `workspace` nil. Every queue item also carries `queue` (`{"workspace" => name}` or
  # `{"project" => name}`), `position` (1-based in the queue, the current item counted, as `work-queue list` counts it)
  # `queued_ahead` (how many queued items come before it in its queue; `work-queue move --top` goes to the first queued slot, so a move to top changes something only when this is above 0) and `queue_revision` (for `work-queue move --if-revision`). `kind: "task"` is reserved for the backlog.
  class WorkItems
    # What an item's `state` can be.
    STATES = %w[needs_you running waiting queued done dormant].freeze

    # What a goal with no run says for each of {GoalState}'s states.
    GOAL_TEXTS = {
      "done" => "The goal is done.",
      "waiting" => "The goal waits.",
      "waiting_lock" => "The goal waits for a lock.",
      "working" => "An agent is working on the goal.",
      "stuck" => "The goal is stuck.",
      "stopped" => "The workspace is stopped.",
      "idle" => "Nothing is moving the goal.",
      "none" => "The workspace has no goal in progress."
    }.freeze

    QUEUE_STATES = {"queued" => "queued", "starting" => "running", "active" => "running", "held" => "needs_you"}.freeze

    QUEUE_TEXTS = {
      "queued" => "The item waits its turn in the work queue.",
      "starting" => "The item is starting.",
      "active" => "The item's run is under way.",
      "held" => "The item is held for a person.",
      "on_hold" => "The item is on hold; it waits until a person releases it."
    }.freeze

    # @param needs_me [#rows] the rule for which runs wait for a person ({WorkflowNeedsMe})
    def initialize(needs_me: WorkflowNeedsMe.new)
      @needs_me = needs_me
    end

    # @param workspace [String]
    # @param project [String, nil] the workspace's project
    # @param tmux [Hash] {TmuxSocketBlock#for}'s `socket` and `session`
    # @param runs [Array<Hash>] status rows of the workspace's runs, as {WorkflowStatus#runs} gives them
    # @param goal [Hash, nil] {GoalReader#read}'s Hash (`state`, `waiting_on`, `step`, `next_event`,
    #   `reason_code`), with an optional `title` and an optional `action` ({NextAction} entry); nil for no goal
    # @param queue_items [Array<Hash>] {WorkQueueStore} items
    # @param dots [Hash{String=>String}] one-line run marks by run id
    # @param loops [Hash{String=>Hash}] loop counts by run id, `loop_key` to count, as the `fail` edges of {WorkflowGraphStates.mark} give them
    # @param listed_runs [Array<String>] ids of runs of other workspaces that the same list shows, so that an item
    #   whose run is in a worktree of its own is not shown twice
    # @param needs [WorkQueueNeeds, nil] judges the needs of queued items; nil says nothing about them
    # @param queue_revision [Integer, nil] the revision of the workspace's queue
    # @return [Array<Hash>] the goal's item, the further runs' items, then the queue items
    def items(workspace:, project:, tmux:, runs: [], goal: nil, queue_items: [], dots: {}, loops: {}, listed_runs: [], needs: nil, queue_revision: nil)
      needing = @needs_me.rows(runs).group_by { |row| row["run"] }
      ordered = runs.sort_by { |run| run["created_at"].to_s }.reverse
      lead = goal && ordered.shift
      found = []
      found << (lead ? goal_run_item(lead, goal, needing, dots, loops, workspace, project, tmux) : goal_item(goal, workspace, project, tmux)) if goal
      ordered.each { |run| found << run_item(run, "run", "run:#{run["id"]}", needing, dots, loops, workspace, project, tmux) }
      covered = runs.map { |run| run["id"] } + listed_runs
      queue_items.each_with_index do |item, index|
        run_id = item.dig("result", "run_id")
        next if %w[starting active].include?(item["state"]) && run_id && covered.include?(run_id)
        found << queue_item(item, workspace, project, tmux, needs, {"workspace" => workspace}, index + 1, queue_revision, queued_ahead(queue_items, index))
      end
      found
    end

    # The items of one project's work queue (the queue `work-queue --project` reads), which belongs to no workspace.
    #
    # @param project [String] the project's name
    # @param queue_items [Array<Hash>] the project's {WorkQueueStore} items
    # @param queue_revision [Integer, nil] the revision of the project's queue
    # @param listed_runs [Array<String>] ids of runs the same list shows, so an item whose run is listed is not shown twice
    # @param needs [WorkQueueNeeds, nil] judges the needs of queued items; nil says nothing about them
    # @return [Array<Hash>] one item per queue item, id `queue:@<project>:<item id>`, `workspace` nil
    def project_items(project:, queue_items: [], queue_revision: nil, listed_runs: [], needs: nil)
      found = []
      queue_items.each_with_index do |item, index|
        run_id = item.dig("result", "run_id")
        next if %w[starting active].include?(item["state"]) && run_id && listed_runs.include?(run_id)
        found << queue_item(item, nil, project, {"socket" => nil, "session" => nil}, needs, {"project" => project}, index + 1, queue_revision, queued_ahead(queue_items, index))
      end
      found
    end

    # @param actions [Array<Hash>] {NextAction} entries
    # @return [Array<Hash>] `{label, argv, needs}` each; `argv` is `workspace` and the words of the command
    #   then its arguments. `needs` is an array of `{name, flag}` entries (as {NextAction.need} builds, with
    #   maybe extra keys such as `min`): when it is not empty the caller appends each value after `argv`,
    #   after `flag` unless `flag` is nil, as {WorkflowStatus} documents.
    def self.actions(actions)
      Array(actions).select { |entry| entry.is_a?(Hash) && entry["action"] }.map do |entry|
        {"label" => entry["why"] || entry["action"], "argv" => ["workspace", *entry["action"].split(" "), *Array(entry["args"]).map(&:to_s)],
         "needs" => Array(entry["needs"])}
      end
    end

    private

    def goal_run_item(run, goal, needing, dots, loops, workspace, project, tmux)
      run_item(run, "goal", "goal:#{workspace}", needing, dots, loops, workspace, project, tmux, title: goal["title"])
    end

    def run_item(run, kind, id, needing, dots, loops, workspace, project, tmux, title: nil)
      current = run["current"] || {}
      rows = Array(needing[run["id"]])
      row = rows.find { |each| each["step"] == current["step"] } || rows.first
      reason = current["reason"].is_a?(Hash) ? current["reason"] : nil
      reason = nil if row && row["step"] != current["step"]
      terminal = RunLiveness::TERMINAL_STATES.include?(run["state"])
      state, code, text, since, actions = terminal ? finished(run) : going(current, row, reason)
      item(id, kind, workspace, project, title || run["title"] || run["workflow"], state,
        {"code" => code, "text" => text, "since" => since, "source" => "run"}, tmux.merge("pane" => run["pane"]),
        run: {"id" => run["id"], "workflow" => run["workflow"], "node" => current["step"], "attempt" => current["attempt"], "loops" => loops[run["id"]] || {}, "dots" => dots[run["id"]]},
        blocked_by: terminal ? [] : blocked_by(code, reason), actions: WorkItems.actions(actions))
    end

    def finished(run)
      ["done", run["state"], "The run #{run["state"]}.", run["ended_at"], []]
    end

    def going(current, row, reason)
      code = row ? row["code"] : (reason&.dig("code") || WorkflowGraphNow.implied_code(current))
      delivery = code == "waiting_you" && WorkflowGraphNow.waiting_on(code, reason) == "agent"
      state = if row && !delivery then "needs_you"
      elsif WorkflowGraphNow.waiting?(code, reason) || delivery then "waiting"
      else "running"
      end
      since = row ? row["since"] : reason&.dig("since")
      actions = Array((row || {})["actions"] || reason&.dig("actions") || current.dig("stuck", "actions"))
      [state, code, WorkflowGraphNow.text(code, reason), since, actions]
    end

    def goal_item(goal, workspace, project, tmux)
      state = case goal["state"]
      when "stuck" then "needs_you"
      when "waiting" then (goal["waiting_on"] == "person") ? "needs_you" : "waiting"
      when "waiting_lock" then "waiting"
      when "working" then "running"
      when "done" then "done"
      else "dormant"
      end
      code = goal["reason_code"] || goal["state"].to_s
      item("goal:#{workspace}", "goal", workspace, project, goal["title"] || workspace, state,
        {"code" => code, "text" => GOAL_TEXTS.fetch(goal["state"].to_s, WorkflowGraphNow.text(code, nil)), "since" => goal["since"], "source" => "goal"},
        tmux.merge("pane" => nil), actions: WorkItems.actions([goal["action"]]))
    end

    def queue_item(queue_item, workspace, project, tmux, needs, queue, position, revision, ahead)
      state = QUEUE_STATES.fetch(queue_item["state"].to_s, "queued")
      text = queue_item["reason"] || QUEUE_TEXTS.fetch(queue_item["state"].to_s, "The item is in the work queue.")
      run_id = queue_item.dig("result", "run_id")
      verdict = needs.verdict(queue_item) if needs && queue_item["state"] == "queued" && queue_item["needs"].to_a.any?
      waiting = verdict && !verdict.ready?
      hold = queue_item["state"] == "queued" && queue_item["on_hold"]
      text = "The item #{verdict.blockers.map { |blocker| WorkQueueNeeds.text(blocker) }.join(", and it ")}." if waiting
      text = QUEUE_TEXTS["on_hold"] if hold
      code = if hold then "on_hold"
      elsif waiting then verdict.state
      else queue_item["state"].to_s
      end
      item("queue:#{workspace || "@#{project}"}:#{queue_item["id"]}", "queue", workspace, project, WorkQueueItem.summary(queue_item), state,
        {"code" => code, "text" => text, "since" => hold ? hold["at"] : queue_item["started_at"] || queue_item["added_at"], "source" => "queue"},
        tmux.merge("pane" => nil), blocked_by: waiting ? verdict.blockers.map { |blocker| queue_blocker(blocker) } : [], run: run_id ? {"id" => run_id, "workflow" => nil, "node" => nil, "attempt" => nil, "loops" => {}, "dots" => nil} : nil,
        actions: WorkItems.actions(WorkQueueItem.item_actions(queue_item, workspace ? ["--name", workspace] : ["--project", project])))
        .merge("queue" => queue, "position" => position, "queued_ahead" => ahead, "queue_revision" => revision)
    end

    def queued_ahead(queue_items, index)
      queue_items.first(index).count { |each| each["state"] == "queued" }
    end

    def queue_blocker(blocker)
      entry = {"kind" => "queue_item", "id" => blocker["item"], "title" => blocker["title"]&.scrub, "until" => blocker["until"], "state" => blocker["state"]}
      blocker["commit"] ? entry.merge("commit" => blocker["commit"]) : entry
    end

    def blocked_by(code, reason)
      return [] unless code == "waiting_lock"
      details = reason&.dig("details") || {}
      [{"kind" => "lock", "resource" => details["resource"], "holder" => details["holder"]}]
    end

    def item(id, kind, workspace, project, title, state, reason, tmux, run: nil, blocked_by: [], actions: [])
      title = title.to_s.scrub unless title.nil?
      reason = reason.merge("text" => reason["text"].to_s.scrub) unless reason["text"].nil?
      {"id" => id, "kind" => kind, "project" => project, "workspace" => workspace, "title" => title, "state" => state,
       "reason" => reason, "run" => run, "tmux" => tmux, "holds" => [], "blocked_by" => blocked_by, "actions" => actions}
    end
  end
end
