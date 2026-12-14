require "json"
require_relative "work_queue_reconcile"
require_relative "work_queue_limits"
require_relative "work_queue_rounds"

module Workspace
  # One pass of a project's work queue: like {WorkQueueAdvance} over the project's own store
  # (`Config#project_work_queue_path`), but a claimed item starts in the first member of the
  # project that {WorkQueueMemberRule} lets it run in and that can take it now — no going run, no conflicting `uses:`
  # lock, a daemon that answers — instead of in one fixed workspace. The item is the first one whose needs are met,
  # chosen in the same {WorkQueueRounds}. A start is claimed under the store's lock, run outside it, and recorded
  # under it again, so two passes never start the same item. Rows carry
  # a `workspace` key naming where an item landed (nil on the rows that name no destination); an item
  # with `worktree` runs in the workspace its row's `checkout` names, started from that member.
  class WorkQueueProjectAdvance
    # @param store_factory [#call] project name to its {WorkQueueStore} (over `Config#project_work_queue_path`)
    # @param run_store [WorkflowRunStore]
    # @param starters [Hash{String=>#call}] kind to starter, as {WorkQueueStarters#to_h} gives
    # @param worktrees [WorkQueueWorktree] starts an item with `worktree`, of either kind, in a checkout of its own
    # @param lock_holder [LockHolder] the claiming process's start time and a claim holder's liveness
    # @param status [WorkflowStatus] a parked run's actions
    # @param look [WorkQueueLook] whether the current item's run waits for a person, asked before the queue's lock is taken
    # @param catalog [ProjectCatalog] maps a lock holder's worktree to the member working on it
    # @param member_rule [WorkQueueMemberRule] which members an item may ever start in
    # @param lock_namespace [LockNamespace] resolves the project's shared lock store
    # @param workflow_catalog [WorkflowCatalog] reads an item's workflow definition, project-aware
    # @param agent_running [#call] workspace name to whether its daemon answers
    # @param here [#call] member to the `WorkflowStart::Here` its items start from, built by the caller
    #   (`build_cli`), which names the {Commands::WorkflowStart::Here} class this file may not
    # @param lock_names [#call, nil] item and project name to the lock names its workflow's `uses:` name;
    #   nil collects them from the definition's steps through {RunResources.names}
    # @param branch_of [#call, nil] checkout path to the branch checked out there (`HEAD` when detached) or nil;
    #   read from the picked member's checkout just before a starter runs and recorded as the item's
    #   `start_branch`, except for an item with `worktree`. Nil records none.
    # @param merged_check [WorkQueueMergedCheck, nil] finds the commits on the default branch for a need that asks for the
    #   merge, asked in the project's path with the queue's lock free; with nil such a need is never met
    # @param clock [#now]
    def initialize(store_factory:, run_store:, starters:, worktrees:, lock_holder:, status:, look:, catalog:, member_rule:, lock_namespace:,
      workflow_catalog:, agent_running:, here:, lock_names: nil, branch_of: nil, merged_check: nil, clock: Time)
      @branch_of = branch_of
      @look = look
      @store_factory = store_factory
      @run_store = run_store
      @starters = starters
      @worktrees = worktrees
      @catalog = catalog
      @member_rule = member_rule
      @lock_holder = lock_holder
      @lock_namespace = lock_namespace
      @workflow_catalog = workflow_catalog
      @agent_running = agent_running
      @here = here
      @lock_names = lock_names
      @queue_flags = ->(name) { ["--project", name] }
      @reconcile = WorkQueueReconcile.new(run_store: run_store, lock_holder: lock_holder, status: status, clock: clock,
        queue_flags: @queue_flags)
      @limits = WorkQueueLimits.new(run_store: run_store)
      @rounds = WorkQueueRounds.new(check: merged_check)
      @clock = clock
    end

    # Runs one pass. The current item is reconciled whatever the toggle or pause; only a new start
    # is refused (`disabled`, `paused`, `empty`) or left queued when no member can take it
    # (`no_destination`, the queue not paused — a member may qualify by the next pass). Only items
    # that the member rule lets start in one of +members+ are looked at. The branches it goes by are read before the
    # queue's lock is taken; under the lock only for an item this could not foresee, such as one added meanwhile.
    #
    # An item whose needs are met but whose members are all busy, locked or without a daemon ends the pass, for as long
    # as they stay so. When no item's needs are met, the first one that waits has the row `unchanged` with the reason
    # `need_waiting` or `need_failed`, and the queue is not paused either.
    #
    # @param project [ProjectCatalog::Project] the project whose queue runs
    # @param members [Array<ProjectCatalog::Member>] where an item may start, in pick order
    # @return [Array<Hash>] rows of `"outcome"`, `"id"`, `"kind"`, `"workspace"`, `"reason"`,
    #   `"run_id"` and `"next_actions"`, and `"checkout"` once the item has one of its own; the row of an item that
    #   waits for its needs also has `"blocked_by"` and `"problem"` ({WorkQueueRounds::Round#waiting_fields})
    # @raise [Workspace::Error] when the queue or a run file can't be read
    def call(project:, members:)
      store = @store_factory.call(project.name)
      rows = []
      picked = nil
      seen = @look.call(store)
      reading = @member_rule.for(project, members)
      read_ahead(store, reading, seen)
      claimed = @rounds.call(store, path: project.path) do |queue, round|
        if round.first?
          @reconcile.reconcile(queue, project.name, rows, seen: seen)
        elsif queue.current
          rows << @reconcile.taken_row(queue.current, project.name)
        end
        next nil if queue.current
        @limits.settle(queue)
        refusal = refusal(queue, project)
        if refusal
          rows << refusal
          next nil
        end
        queued = queue.items.select { |item| WorkQueueItem.startable?(item) }
        made = nil
        names = -> { made ||= item_worktrees(queue) }
        standing = queued.to_h { |item| [item["id"], reading.standing(item, made: names)] }
        candidates = queued.reject { |item| standing[item["id"]].empty? }
        if candidates.empty?
          rows << row("unchanged", queued.first, reason: "no_destination")
          next nil
        end
        pick = round.pick(queue, candidates)
        rows << row("unchanged", pick.waiting).merge(round.waiting_fields(pick)) if pick.waiting
        next nil unless pick.item
        picked = destination_for(pick.item, project, standing[pick.item["id"]])
        unless picked
          rows << row("unchanged", pick.item, reason: "no_destination")
          next nil
        end
        claim(queue, pick.item)
      end
      rows << start(store, claimed, project, picked) if claimed
      rows.map { |each| (each["outcome"] == "held" && each["reason"] == "parked") ? @reconcile.parked_row(each) : each }
        .map { |each| each.key?("workspace") ? each : each.merge("workspace" => nil) }
    end

    private

    def claim(queue, item)
      claimed = queue.claim_next(claimed_by: {"pid" => Process.pid, "started" => @reconcile.own_start_time},
        where: ->(each) { each["id"] == item["id"] })
      claimed && JSON.parse(JSON.generate(claimed))
    end

    # Reads the members' branches with the queue's lock free, when this pass may start an item. A queue that is off or
    # paused starts none, and neither does one whose current run goes on.
    def read_ahead(store, reading, seen)
      return if seen&.decision&.outcome == :going
      queue = store.snapshot
      return if queue["enabled"] != true || queue["paused"]
      reading.read_ahead(queue["items"].select { |item| WorkQueueItem.startable?(item) })
    end

    # The first member in pick order, of those the item may run in, that has no going run, no lock the item's
    # workflow needs, and a daemon that answers. One read of the project's lock store serves every candidate of the pick.
    def destination_for(item, project, standing)
      names = lock_names_for(item, project)
      locks = names.empty? ? {} : lock_store(project).status
      standing.find { |member| qualifies?(member, project, names, locks) }
    end

    # The workspaces of the worktrees made for items of this queue. An item that runs in place and is
    # not pinned to one by name stays out of them, off the commits their item left.
    def item_worktrees(queue)
      (queue.items + queue.finished).filter_map { |each| each.dig("checkout", "workspace") }
    end

    def qualifies?(member, project, names, locks)
      return false unless member.workspace
      return false if @run_store.going.any? { |run| run.workspace == member.workspace }
      return false if lock_conflict?(member, project, names, locks)
      @agent_running.call(member.workspace)
    end

    # The project's shared lock store; the directory is stable per project, its `status` re-read each pass.
    def lock_store(project)
      @lock_stores ||= {}
      @lock_stores[project.name] ||= LockStore.new(dir: @lock_namespace.resolve(cwd: project.path)[:dir], liveness: @lock_holder)
    end

    # True when a live holder in this member's checkout holds a lock the item's workflow names.
    def lock_conflict?(member, project, names, locks)
      locks.any? do |name, entry|
        next false unless names.include?(name)
        holder = entry["holder"]
        holder.is_a?(Hash) && holder["stale"] != true &&
          @catalog.member_at(project, holder["worktree"])&.workspace == member.workspace
      end
    end

    # A `go` item names no workflow until it runs, so only a `workflow` item's locks are known;
    # a definition that can't be read contributes none (the starter's refusal records it).
    def lock_names_for(item, project)
      return @lock_names.call(item, project.name) if @lock_names
      return [] unless item["kind"] == "workflow"
      id = item.dig("spec", "workflow")
      return [] unless id
      definition = @workflow_catalog.find(id, project: project.name)
      definition.steps.flat_map do |step|
        RunResources.names(step["uses"]) + RunResources.names(step.dig("review", "uses"))
      end.uniq
    rescue Workspace::Error
      []
    end

    def refusal(queue, project)
      flags = @queue_flags.call(project.name)
      unless queue.enabled == true
        action = WorkQueueLimits.next_enable(flags, enabled: queue.enabled, limits: queue.limits, paused: queue.paused)
        return row("unchanged", nil, reason: "disabled", next_actions: [action])
      end
      if queue.paused
        return row("unchanged", nil, reason: "paused", next_actions: [resume_queue(project)]) unless WorkQueueLimits.at_limit?(queue.paused)
        return limit_row(queue, flags)
      end
      return row("unchanged", nil, reason: "empty") if queue.items.empty?
      return row("unchanged", queue.items.first, reason: "on_hold") if queue.items.all? { |item| item["on_hold"] }
      limit_row(queue, flags)
    end

    def limit_row(queue, flags)
      refused = @limits.refuse(queue, flags)
      refused && row("unchanged", nil).merge(refused)
    end

    def start(store, item, project, member)
      id = item["id"]
      claim = item["claim"]
      unless member.exists
        return launch_failed(store, item, project, member, "destination_gone",
          "The destination checkout #{member.path} no longer exists.")
      end
      starter = @starters[item["kind"]]
      return launch_failed(store, item, project, member, "unknown_kind", "No starter for queue items of kind #{item["kind"].inspect}.") unless starter
      checkout = @here.call(member)
      branch = @branch_of&.call(checkout.path) unless item["worktree"]
      note = "Started by work-queue item #{id} (claim #{claim}) in #{member.workspace}"
      begin
        run_id = if item["worktree"]
          @worktrees.call(store, item, checkout: checkout, note: note)
        else
          starter.call(item, workspace: member.workspace, checkout: checkout, note: note)
        end
      rescue Workspace::Error => e
        return launch_failed(store, item, project, member, @reconcile.launch_reason(e), e.message, run: @reconcile.claimed_run(item), branch: branch)
      end
      store.transaction do |queue|
        if queue.record_run(id, claim: claim, run_id: run_id, branch: branch) == :recorded
          next row("started", item, workspace: member.workspace, run_id: run_id,
            next_actions: [NextAction.build("workflow status", run_id)])
        end
        claim_lost(queue, item, project, member, run_id)
      end
    end

    def launch_failed(store, item, project, member, reason, error, run: nil, branch: nil)
      store.transaction do |queue|
        next recorded_or_lost(queue, item, project, run.id, branch) if run
        if queue.finish(item["id"], outcome: "launch_failed", reason: reason, error: error, claim: item["claim"]) == :lost
          next claim_lost(queue, item, project, member, nil)
        end
        queue.pause("launch_failed")
        row("launch_failed", item, workspace: member.workspace, reason: reason,
          next_actions: [NextAction.build("work-queue history show", item["id"], *@queue_flags.call(project.name)), resume_queue(project)])
      end
    end

    def recorded_or_lost(queue, item, project, run_id, branch)
      return claim_lost(queue, item, project, nil, run_id) if queue.record_run(item["id"], claim: item["claim"], run_id: run_id, branch: branch) == :lost
      @reconcile.check_run(queue, queue.items.find { |each| each["id"] == item["id"] }, project.name)
    end

    def claim_lost(queue, item, project, member, run_id)
      queue.count_run(run_id, started_at: item["started_at"])
      queue.pause("claim_lost")
      actions = run_id ? [NextAction.build("workflow status", run_id)] : []
      row("claim_lost", item, workspace: member&.workspace, reason: "claim_lost", run_id: run_id,
        next_actions: actions + [resume_queue(project)])
    end

    def resume_queue(project)
      NextAction.build("work-queue resume", *@queue_flags.call(project.name))
    end

    def row(outcome, item, reason: nil, workspace: nil, run_id: nil, next_actions: [])
      {"outcome" => outcome, "id" => item&.dig("id"), "kind" => item&.dig("kind"), "workspace" => workspace,
       "reason" => reason, "run_id" => run_id, "next_actions" => next_actions}.merge(item&.slice("checkout") || {})
    end
  end
end
