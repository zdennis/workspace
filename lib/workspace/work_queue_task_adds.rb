# frozen_string_literal: true

module Workspace
  # Puts the tasks of a checked {WorkQueueTaskList} on one work queue, all of them or none, and says what came of each.
  # A task is known by its dedupe key. One that is on the queue or that succeeded is left alone, and one that ended any
  # other way is named and queued again only when asked, so the same list can be added again and again.
  class WorkQueueTaskAdds
    # What came of one task.
    #
    # - `task`: the {WorkQueueTaskList::Task}
    # - `outcome`: `:added`; `:would_add` (only from {#preview}); `:unchanged` (on the queue, or it succeeded);
    #   `:not_queued` (it ended some other way)
    # - `item`: the queue's item, or nil when there is none
    # - `position`: the item's place in the queue from 1, or nil
    # - `finished`: the history entry the answer comes from, or nil; an added task has none, even a retried one
    # - `needs_unmet`: the ids of the tasks it needs directly that are themselves `:not_queued`
    Entry = Data.define(:task, :outcome, :item, :position, :finished, :needs_unmet) do
      # @return [String, nil] how the task ended, when the answer comes from the history
      def last_outcome
        finished && finished["outcome"]
      end
    end

    # @param store [WorkQueueStore] the queue to add to; its history says how earlier tasks ended
    # @param list [WorkQueueTaskList]
    # @param headless [Boolean] for every task, as in {WorkQueueStore::Transaction#add}
    # @param on_fail [String] `stop` or `continue`, for every task
    # @param added_by [String, nil]
    # @param target [String, nil] `"any"` or the workspace to run every task in; nil for a workspace's own queue
    # @param worktree [Boolean] run every task in a worktree of its own; a task that asks for one gets one either way
    # @param base [String, nil] the ref each of those worktrees starts from
    def initialize(store:, list:, headless:, on_fail:, added_by:, target:, worktree: false, base: nil)
      @store = store
      @list = list
      @options = {headless: headless, on_fail: on_fail, added_by: added_by, target: target, worktree: worktree, base: base}
    end

    # Adds the tasks in one transaction. New tasks go to the end of the queue, except that a task goes before the
    # first queued task of the list that needs it.
    #
    # @param retry_failed [Boolean] queue the tasks that ended badly again
    # @return [Array<Entry>] one for each task, in the list's order; positions are those after the last add
    # @raise [Workspace::Error] `queue_full` with `details` of `limit`, `needed` and `free`, or what
    #   {WorkQueueStore::Transaction#add} raises; nothing is added then
    def call(retry_failed:)
      @store.transaction do |queue|
        entries = answers(queue.items, retry_failed).map do |entry|
          next entry unless entry.outcome == :would_add
          entry.with(outcome: :added, item: add(queue, entry.task))
        end
        with_positions(entries, queue.items)
      end
    end

    # Says what {#call} would do, and writes nothing.
    #
    # @param retry_failed [Boolean]
    # @return [Array<Entry>] as {#call}, with `:would_add` and no item or position for a task it would add
    # @raise [Workspace::Error] `queue_full`, as {#call}
    def preview(retry_failed:)
      # The queue is read before the history, so a task that finishes in between is seen in at least one of them.
      items = @store.snapshot["items"]
      with_positions(answers(items, retry_failed), items)
    end

    private

    # The one rule for what happens to each task.
    def answers(items, retry_failed)
      queued = items.to_h { |item| [item["dedupe_key"], item] }
      # Oldest first, so the newest entry of a key is the one kept.
      finished = @store.history.entries(prune: false).to_h { |entry| [entry["dedupe_key"], entry] }
      entries = @list.tasks.map { |task| answer(task, queued[task.dedupe_key], finished[task.dedupe_key], retry_failed) }
      refuse_if_full(entries.count { |entry| entry.outcome == :would_add }, items.size)
      left_out = entries.filter_map { |entry| entry.task.id if entry.outcome == :not_queued }
      entries.map { |entry| entry.with(needs_unmet: entry.task.needs & left_out) }
    end

    def answer(task, item, finished, retry_failed)
      outcome = if item then :unchanged
      elsif finished.nil? then :would_add
      elsif finished["outcome"] == "succeeded" then :unchanged
      else retry_failed ? :would_add : :not_queued
      end
      finished = nil if item || outcome == :would_add
      Entry.new(task: task, outcome: outcome, item: item, position: nil, finished: finished, needs_unmet: [])
    end

    def refuse_if_full(needed, held)
      limit = @store.max_items
      free = [limit - held, 0].max
      return if needed <= free
      raise Workspace::Error.new("The task list needs #{needed} places in the work queue and #{free} of #{limit} are free; nothing was queued.",
        code: "queue_full", details: {limit: limit, needed: needed, free: free})
    end

    def add(queue, task)
      _, item, = queue.add(kind: "workflow", spec: task.spec, position: position_for(queue, task),
        dedupe_key: task.dedupe_key, source: task.source, **@options, worktree: @options[:worktree] || task.worktree)
      item
    end

    def position_for(queue, task)
      keys = follower_keys(task)
      follower = queue.items.find { |item| item["state"] == "queued" && keys.include?(item["dedupe_key"]) }
      follower ? {before: follower["id"]} : :bottom
    end

    # The keys of the tasks that need this one, directly or through others. The list has each task after its needs,
    # so one pass finds them all.
    def follower_keys(task)
      ids = [task.id]
      @list.tasks.filter_map do |other|
        next unless other.needs.intersect?(ids)
        ids << other.id
        other.dedupe_key
      end
    end

    # Worked out at the end, since a later add can move an item already placed.
    def with_positions(entries, items)
      places = items.each_with_index.to_h { |item, index| [item["id"], index + 1] }
      entries.map { |entry| entry.item ? entry.with(position: places[entry.item["id"]]) : entry }
    end
  end
end
