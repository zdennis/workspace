require "json"
require_relative "work_queue_reconcile"
require_relative "work_queue_limits"
require_relative "work_queue_rounds"

module Workspace
  # One pass of a workspace's work queue: reads the current item's run and finishes or holds the item,
  # then starts the first queued item whose needs are met when nothing blocks. A start is claimed under
  # the store's lock, run outside it, and recorded under it again, so two passes never start the same item.
  # The reconcile and claim-liveness halves are shared with {WorkQueueProjectAdvance}, and so are the
  # {WorkQueueRounds} in which the item is chosen.
  class WorkQueueAdvance
    # @param store_factory [#call] workspace name to its {WorkQueueStore}
    # @param run_store [WorkflowRunStore]
    # @param starters [Hash{String=>#call}] kind to starter, as {WorkQueueStarters#to_h} gives
    # @param worktrees [WorkQueueWorktree] starts an item with `worktree`, of either kind, in a checkout of its own
    # @param lock_holder [LockHolder] the claiming process's start time and a claim holder's liveness
    # @param status [WorkflowStatus] a parked run's actions
    # @param look [WorkQueueLook] whether the current item's run waits for a person, asked before the queue's lock is taken
    # @param branch_of [#call, nil] checkout path to the branch checked out there (`HEAD` when detached) or nil;
    #   read just before a starter runs and recorded as the item's `start_branch`, except for an item with `worktree`.
    #   Nil records none.
    # @param merged_check [WorkQueueMergedCheck, nil] finds the commits on the default branch for a need that asks for the
    #   merge, asked with the queue's lock free; with nil such a need is never met
    # @param clock [#now]
    def initialize(store_factory:, run_store:, starters:, worktrees:, lock_holder:, status:, look:, branch_of: nil, merged_check: nil, clock: Time)
      @branch_of = branch_of
      @look = look
      @store_factory = store_factory
      @run_store = run_store
      @starters = starters
      @worktrees = worktrees
      @reconcile = WorkQueueReconcile.new(run_store: run_store, lock_holder: lock_holder, status: status, clock: clock)
      @limits = WorkQueueLimits.new(run_store: run_store)
      @rounds = WorkQueueRounds.new(check: merged_check)
      @clock = clock
    end

    # Runs one pass. The current item is reconciled whatever the toggle or pause; only a new start is refused.
    # When no queued item's needs are met, the queue is not paused and the first one that waits has the row
    # `unchanged` with the reason `need_waiting` or `need_failed`.
    #
    # @param workspace [String] the queue's workspace
    # @param checkout [Workspace::Commands::WorkflowStart::Here] where its items start
    # @return [Array<Hash>] rows of `"outcome"`, `"id"`, `"kind"`, `"reason"`, `"run_id"` and `"next_actions"`,
    #   and `"checkout"` once the item has one of its own; the row of an item that waits for its needs also has
    #   `"blocked_by"` and `"problem"` ({WorkQueueRounds::Round#waiting_fields})
    # @raise [Workspace::Error] when the queue or a run file can't be read
    def call(workspace:, checkout:)
      store = @store_factory.call(workspace)
      rows = []
      seen = @look.call(store)
      claimed = @rounds.call(store, path: checkout.path) do |queue, round|
        if round.first?
          @reconcile.reconcile(queue, workspace, rows, seen: seen)
        elsif queue.current
          rows << @reconcile.taken_row(queue.current, workspace)
        end
        next nil if queue.current
        @limits.settle(queue)
        refusal = refusal(queue, workspace)
        if refusal
          rows << refusal
          next nil
        end
        pick = round.pick(queue, queue.items.select { |item| WorkQueueItem.startable?(item) })
        rows << row("unchanged", pick.waiting).merge(round.waiting_fields(pick)) if pick.waiting
        claim(queue, pick.item) if pick.item
      end
      rows << start(store, claimed, workspace, checkout) if claimed
      rows.map { |each| (each["outcome"] == "held" && each["reason"] == "parked") ? @reconcile.parked_row(each) : each }
    end

    private

    def claim(queue, item)
      claimed = queue.claim_next(claimed_by: {"pid" => Process.pid, "started" => @reconcile.own_start_time},
        where: ->(each) { each["id"] == item["id"] })
      claimed && JSON.parse(JSON.generate(claimed))
    end

    def refusal(queue, workspace)
      flags = ["--name", workspace]
      unless queue.enabled == true
        action = WorkQueueLimits.next_enable(flags, enabled: queue.enabled, limits: queue.limits, paused: queue.paused)
        return row("unchanged", nil, reason: "disabled", next_actions: [action])
      end
      if queue.paused
        return row("unchanged", nil, reason: "paused", next_actions: [resume(workspace)]) unless WorkQueueLimits.at_limit?(queue.paused)
        return limit_row(queue, flags)
      end
      return row("unchanged", nil, reason: "empty") if queue.items.empty?
      if queue.items.all? { |item| item["on_hold"] }
        first = queue.items.first
        return row("unchanged", first, reason: "on_hold", next_actions: [NextAction.build("work-queue release", first["id"], *flags)])
      end
      going = @run_store.going.find { |run| run.workspace == workspace }
      return row("unchanged", nil, reason: "run_going", run_id: going.id, next_actions: [NextAction.build("workflow status", going.id)]) if going
      limit_row(queue, flags)
    end

    def limit_row(queue, flags)
      refused = @limits.refuse(queue, flags)
      row("unchanged", nil).merge(refused) if refused
    end

    def start(store, item, workspace, checkout)
      id = item["id"]
      claim = item["claim"]
      starter = @starters[item["kind"]]
      return launch_failed(store, item, workspace, "unknown_kind", "No starter for queue items of kind #{item["kind"].inspect}.") unless starter
      branch = @branch_of&.call(checkout.path) unless item["worktree"]
      note = "Started by work-queue item #{id} (claim #{claim})"
      begin
        run_id = if item["worktree"]
          @worktrees.call(store, item, checkout: checkout, note: note)
        else
          starter.call(item, workspace: workspace, checkout: checkout, note: note)
        end
      rescue Workspace::Error => e
        return launch_failed(store, item, workspace, @reconcile.launch_reason(e), e.message, run: @reconcile.claimed_run(item), branch: branch)
      end
      store.transaction do |queue|
        next row("started", item, run_id: run_id, next_actions: [NextAction.build("workflow status", run_id)]) if queue.record_run(id, claim: claim, run_id: run_id, branch: branch) == :recorded
        claim_lost(queue, item, workspace, run_id)
      end
    end

    def launch_failed(store, item, workspace, reason, error, run: nil, branch: nil)
      store.transaction do |queue|
        next recorded_or_lost(queue, item, workspace, run.id, branch) if run
        next claim_lost(queue, item, workspace, nil) if queue.finish(item["id"], outcome: "launch_failed", reason: reason, error: error, claim: item["claim"]) == :lost
        queue.pause("launch_failed")
        row("launch_failed", item, reason: reason, next_actions: [history_show(item, workspace), resume(workspace)])
      end
    end

    def recorded_or_lost(queue, item, workspace, run_id, branch)
      return claim_lost(queue, item, workspace, run_id) if queue.record_run(item["id"], claim: item["claim"], run_id: run_id, branch: branch) == :lost
      @reconcile.check_run(queue, queue.items.find { |i| i["id"] == item["id"] }, workspace)
    end

    def claim_lost(queue, item, workspace, run_id)
      queue.count_run(run_id, started_at: item["started_at"]) if run_id
      queue.pause("claim_lost")
      actions = run_id ? [NextAction.build("workflow status", run_id)] : []
      row("claim_lost", item, reason: "claim_lost", run_id: run_id, next_actions: actions + [resume(workspace)])
    end

    def resume(workspace)
      NextAction.build("work-queue resume", "--name", workspace)
    end

    def history_show(item, workspace)
      NextAction.build("work-queue history show", item["id"], "--name", workspace)
    end

    def row(outcome, item, reason: nil, run_id: nil, next_actions: [])
      {"outcome" => outcome, "id" => item&.dig("id"), "kind" => item&.dig("kind"), "reason" => reason, "run_id" => run_id, "next_actions" => next_actions}
        .merge(item&.slice("checkout") || {})
    end
  end
end
