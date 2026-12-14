require "json"
require "securerandom"
require "time"

module Workspace
  # The pending items of one workspace's work queue: `work-queue.json` in the
  # workspace's state directory, guarded by `flock` on `<path>.lock` and
  # written whole through a temp file and rename, mode 0600, as
  # {PromptQueueStore} is. The file holds a `revision` (an integer bumped on
  # every write), `enabled` (absent until a person toggles the queue), `paused`
  # (`{reason, at}`, with a `detail` when given, or nil), `items` and, once limits are set, `limits`.
  #
  # An item is `queued`, `starting` (claimed: it carries `claim`, `claimed_at`
  # and `claimed_by`), `active` (it carries `result.run_id`) or `held`. A held item may carry a `detail`. Items
  # that are not `queued` come first, and at most one exists. A finished item
  # leaves the file and goes to the {WorkQueueHistory} inside the same lock.
  #
  # A file that can't be read raises and changes nothing.
  #
  # Each transition (a run recorded or adopted, an item held or finished, the queue
  # paused or resumed) is recorded in the {EventLog} once, after the queue file is
  # written and still under the lock, so two passes racing never record one twice.
  #
  # Times are ISO 8601 UTC with milliseconds.
  class WorkQueueStore
    # Most items a queue may hold.
    MAX_ITEMS = 50

    # What a claim writes into an item, removed once the run is recorded.
    CLAIM_KEYS = %w[claim claimed_at claimed_by].freeze

    # How many times a worktree item is started in all; once this many starts were interrupted, the item
    # is not put back in the queue.
    MAX_STARTS = 3

    # The states that make an item the queue's current one.
    CURRENT_STATES = %w[starting active held].freeze

    # Characters of {.summary} a `work_queue_item_started` event carries, so a long prompt stays out of the log.
    EVENT_WHAT_LENGTH = 80

    # The `paused.reason` of a queue stopped at its run or token limit.
    LIMIT_REASON = "queue_limit_reached"

    # The store's own time strings, which compare as text.
    TIME_PATTERN = /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z\z/

    # One locked read-modify-write of the queue file. The advance pass, `skip`
    # and `cancel` change the queue through these methods, so each step of a
    # claim is one named change. Nothing is written when the block raises.
    class Transaction
      # @param data [Hash] the parsed file, changed in place
      # @param store [WorkQueueStore] the owner, for its clock, ids and cap
      # @param pending [Array<Hash>] where {#finish} leaves history entries until the queue is written
      # @param events [Array<Array>] where each transition leaves `[type, data]` until the queue is written
      def initialize(data, store, pending, events = [])
        @data = data
        @store = store
        @pending = pending
        @events = events
      end

      # @return [Integer] the revision the file had when this transaction began
      def revision
        @data["revision"]
      end

      # @return [Array<Hash>] the items in queue order
      def items
        @data["items"]
      end

      # @return [Hash, nil] the starting, active or held item
      def current
        items.find { |i| CURRENT_STATES.include?(i["state"]) }
      end

      # @return [Boolean, nil] the queue's own toggle; nil when never set
      def enabled
        @data["enabled"]
      end

      # @return [Hash, nil] `{"reason", "at"}` while the queue is paused
      def paused
        @data["paused"]
      end

      # @param id [String] an item id or a unique prefix of one
      # @return [Hash] the item
      # @raise [Workspace::Error] `unknown_queue_item` or `ambiguous_queue_item`
      def find(id)
        @store.resolve(items, id)
      end

      # Adds an item as `queued`. A dedupe key already on an item gives
      # `:unchanged` and that item.
      #
      # @param kind [String]
      # @param spec [Hash] what to run
      # @param position [Symbol, Hash] `:bottom`, `:top`, `:after_current`,
      #   `{before: ID}` or `{after: ID}`
      # @param headless [Boolean]
      # @param on_fail [String] `stop` or `continue`
      # @param dedupe_key [String, nil]
      # @param added_by [String, nil]
      # @param added_via [Hash, nil] the caller's `via`; the key `added_via` is left out when nil
      # @param target [String, nil] `"any"` or the workspace to run the item in; nil means
      #   the item's own queue's workspace
      # @param source [Hash, nil] where the item came from, such as a task list; the key is left out when nil
      # @param worktree [Boolean] whether the item runs in a worktree of its own; the key is left out when false
      # @param base [String, nil] the ref that worktree starts from; the key is left out when nil
      # @param needs [Array<Hash>] `{"item" => id or unique prefix, "until" => "completed" or "merged"}`, each
      #   looked up over the pending items and the finished ones. The full id is stored, with `list` and `task` when
      #   that item's `source` has both. One item named twice is stored once, `merged` winning. The key is left out
      #   when there are none.
      # @return [Array(Symbol, Hash, Integer)] `:added` or `:unchanged`, the item and its position from 1
      # @raise [Workspace::Error] `queue_full`, `invalid_queue_target`, `unknown_queue_item`,
      #   `ambiguous_queue_item`, `queue_needs_cycle` or `item_active` for a `before:` target that is not queued
      # @raise [ArgumentError] for a need whose `until` is neither `completed` nor `merged`
      def add(kind:, spec:, position: :bottom, headless: false, on_fail: "stop", dedupe_key: nil, added_by: nil, target: nil, source: nil, worktree: false, base: nil, needs: [], added_via: nil)
        if dedupe_key
          same = items.find { |i| i["dedupe_key"] == dedupe_key }
          return [:unchanged, same, items.index(same) + 1] if same
        end
        if items.size >= @store.max_items
          raise Workspace::Error.new("The work queue already holds #{@store.max_items} items; remove one first.",
            code: "queue_full", details: {limit: @store.max_items})
        end
        valid_target = target.nil? || (target.is_a?(String) && !target.strip.empty?)
        unless valid_target
          raise Workspace::Error.new("An item's target is \"any\" or the name of a workspace, not #{target.inspect}.",
            code: "invalid_queue_target", details: {target: target})
        end
        stored = stored_needs(needs)
        item = {"id" => @store.unused_id(items), "kind" => kind, "spec" => spec, "headless" => headless,
                "on_fail" => on_fail, "added_at" => @store.now, "added_by" => added_by,
                "dedupe_key" => dedupe_key, "target" => target, "state" => "queued", "started_at" => nil,
                "reason" => nil, "result" => {"run_id" => nil, "log_path" => nil, "error" => nil}}
        item["added_via"] = added_via if added_via
        item["source"] = source if source
        item["worktree"] = true if worktree
        item["base"] = base if base
        item["needs"] = stored if stored.any?
        WorkQueueNeeds.check_cycle!(items, item) if stored.any?
        index = insertion_index(position)
        items.insert(index, item)
        [:added, item, index + 1]
      end

      # The finished entries a need may name: the history, then the items this transaction has finished. The history is
      # read once, when first asked for, under the queue's lock.
      #
      # @return [Array<Hash>] oldest first
      def finished
        @history_entries ||= @store.history.entries(prune: false)
        @history_entries + @pending
      end

      # Stamps `met_at` on needs a pass has proven. A need that has it keeps it.
      #
      # @param needs [Array<Hash>] the stored need Hashes of queued items, such as {WorkQueueNeeds#proven} gives
      # @return [Array<Hash>] the needs that were stamped
      def meet(needs)
        stamp = @store.now
        needs.reject { |need| need["met_at"] }.each { |need| need["met_at"] = stamp }
      end

      # Removes queued items, all or none.
      #
      # @param ids [Array<String>] ids or unique prefixes
      # @return [Array<Hash>] the removed items
      # @raise [Workspace::Error] `unknown_queue_item`, `ambiguous_queue_item`, `item_starting` or `item_active`
      def remove(ids)
        found = ids.map { |id| find(id) }
        found.each { |item| refuse_unless_queued(item, "remove") }
        items.reject! { |i| found.include?(i) }
        found
      end

      # Moves a queued item.
      #
      # @param id [String]
      # @param before [String, nil] put it before this item
      # @param after [String, nil] put it after this item
      # @param top [Boolean] put it first among the queued items
      # @param bottom [Boolean] put it last
      # @param if_revision [Integer, nil] refuse unless the queue is at this revision
      # @return [Array(Symbol, Hash, Integer)] `:moved` or `:unchanged`, the item and its position from 1
      # @raise [Workspace::Error] `stale_revision`, `unknown_queue_item`, `ambiguous_queue_item`,
      #   `item_starting`, `item_active`, or `ArgumentError` unless exactly one target is given
      def move(id, before: nil, after: nil, top: false, bottom: false, if_revision: nil)
        raise ArgumentError, "give exactly one of before:, after:, top: and bottom:" unless [before, after, top || nil, bottom || nil].compact.size == 1
        check_revision(if_revision)
        item = find(id)
        refuse_unless_queued(item, "move")
        return [:unchanged, item, items.index(item) + 1] if (before || after) && find(before || after).equal?(item)
        position = if before then {before: before}
        elsif after then {after: after}
        else top ? :top : :bottom
        end
        before_index = items.index(item)
        rest = items - [item]
        index = @store.index_in(rest, position, current: rest.find { |i| CURRENT_STATES.include?(i["state"]) })
        return [:unchanged, item, before_index + 1] if index == before_index
        items.delete(item)
        items.insert(index, item)
        [:moved, item, index + 1]
      end

      # Changes the prompt, inputs or `on_fail` of a queued item, also one on hold. Its id, place, needs, source,
      # target and hold stay. Recorded as no event.
      #
      # @param id [String] an id or a unique prefix
      # @param prompt [String, nil] see {WorkQueueItem.edited}
      # @param inputs [Hash{String=>String}] inputs to set; the others stay
      # @param on_fail [String, nil] `stop` or `continue`
      # @param if_revision [Integer, nil] refuse unless the queue is at this revision
      # @param actor [String, nil] who edited it, stored as `edited_by` (`actor`, `via`, `at`); nothing when nil
      # @param via [Hash, nil] the agent's `via`
      # @return [Array(Symbol, Hash)] `:edited` or `:unchanged` (the same values), and the item
      # @raise [Workspace::Error] `stale_revision`, `unknown_queue_item`, `ambiguous_queue_item`, `item_starting`,
      #   `item_active` or `item_not_editable`
      # @raise [Workspace::UsageError] when the new text of a `go` item is one word
      def edit(id, prompt: nil, inputs: {}, on_fail: nil, if_revision: nil, actor: nil, via: nil)
        check_revision(if_revision)
        item = find(id)
        refuse_unless_queued(item, "edit")
        spec, new_on_fail = WorkQueueItem.edited(item, prompt: prompt, inputs: inputs, on_fail: on_fail)
        return [:unchanged, item] if spec == item["spec"] && new_on_fail == item["on_fail"]
        item["spec"] = spec
        item["on_fail"] = new_on_fail
        item["edited_by"] = stamp(actor, via) if actor
        [:edited, item]
      end

      # Puts a queued item on hold: a pass passes it over and it keeps its place. The item's `state` stays `queued`.
      # Recorded as no event, as for {#remove} and {#move}.
      #
      # @param id [String] an id or a unique prefix
      # @return [Array(Symbol, Hash)] `:on_hold` or `:unchanged` (already on hold), and the item
      # @raise [Workspace::Error] `unknown_queue_item`, `ambiguous_queue_item`, `item_starting` or `item_active`
      def put_on_hold(id, actor: nil, via: nil)
        item = find(id)
        refuse_unless_queued(item, "hold")
        return [:unchanged, item] if item["on_hold"]
        item["on_hold"] = {"at" => @store.now}
        item["held_by"] = stamp(actor, via) if actor
        [:on_hold, item]
      end

      # Takes a queued item off hold; it runs in the place it kept.
      #
      # @param id [String] an id or a unique prefix
      # @return [Array(Symbol, Hash)] `:released` or `:unchanged` (not on hold), and the item
      # @raise [Workspace::Error] `unknown_queue_item`, `ambiguous_queue_item`, `item_starting` or `item_active`
      def release(id, actor: nil, via: nil)
        item = find(id)
        refuse_unless_queued(item, "release")
        return [:unchanged, item] unless item["on_hold"]
        item.delete("on_hold")
        item.delete("held_by")
        item["released_by"] = stamp(actor, via) if actor
        [:released, item]
      end

      # @return [Hash, nil] `{"max_runs", "max_tokens", "set_at", "runs"}` while limits are set; nil otherwise
      def limits
        @data["limits"]
      end

      # Replaces both limits, starts a new count and lifts a pause that the old limits caused.
      # Any other pause stays.
      #
      # @param max_runs [Integer, nil]
      # @param max_tokens [Integer, nil]
      # @return [Hash] the new limits
      def set_limits(max_runs:, max_tokens:)
        resume if paused&.dig("reason") == LIMIT_REASON
        @data["limits"] = {"max_runs" => max_runs, "max_tokens" => max_tokens, "set_at" => @store.now, "runs" => []}
      end

      # Counts a run against the limits. Nothing is counted without limits, for a nil or known id,
      # or for a run started before the limits were set.
      #
      # @param run_id [String, nil]
      # @param started_at [String, nil] the store's own time string of the start
      # @return [Boolean] whether the run was added
      def count_run(run_id, started_at:)
        return false unless limits && run_id
        return false if limits["runs"].any? { |r| r["run_id"] == run_id }
        return false if started_at && started_at < limits["set_at"]
        limits["runs"] << {"run_id" => run_id}
        true
      end

      # Stores the token figures of a counted run that has ended. The same figures again change nothing.
      #
      # @param run_id [String]
      # @param tokens [Integer]
      # @param uncounted [Integer]
      # @return [Boolean] whether the figures changed
      def settle_run(run_id, tokens:, uncounted:)
        entry = limits&.fetch("runs")&.find { |r| r["run_id"] == run_id }
        return false unless entry
        return false if entry["tokens"] == tokens && entry["uncounted"] == uncounted
        entry["tokens"] = tokens
        entry["uncounted"] = uncounted
        true
      end

      # Sets the queue's own toggle. Turning a queue on that was not on removes its limits
      # and lifts a pause they caused; one that is already on keeps both.
      #
      # @param value [Boolean]
      # @return [Boolean] whether it changed
      def set_enabled(value)
        changed = @data["enabled"] != value
        if value && changed
          @data.delete("limits")
          resume if paused&.dig("reason") == LIMIT_REASON
        end
        @data["enabled"] = value
        changed
      end

      # Pauses the queue. A queue that is paused keeps its first reason.
      #
      # @param reason [String]
      # @param detail [Hash, nil] stored in `paused` and on the event; left out when nil
      # @return [Boolean] whether it was not paused before
      def pause(reason, detail: nil)
        return false if paused
        extra = detail ? {"detail" => detail} : {}
        @data["paused"] = {"reason" => reason, "at" => @store.now}.merge(extra)
        @events << [EventLog::WORK_QUEUE_PAUSED, {"reason" => reason, "id" => current&.dig("id")}.merge(extra)]
        true
      end

      # @return [Boolean] whether the queue was paused
      def resume
        was = !paused.nil?
        @data["paused"] = nil
        @events << [EventLog::WORK_QUEUE_RESUMED, {}] if was
        was
      end

      # Claims the first queued item: it becomes `starting`. A `where` block narrows which queued
      # items may be claimed; the first one passing it wins.
      #
      # @param claimed_by [Hash] `{"pid", "started"}` of the claiming process
      # @param where [Proc, nil] item to whether it may be claimed; nil takes any queued item
      # @return [Hash, nil] the item with its claim, or nil when none is queued or a current item exists
      def claim_next(claimed_by:, where: nil)
        return nil if current
        item = items.find { |i| WorkQueueItem.startable?(i) && (where.nil? || where.call(i)) }
        return nil unless item
        now = @store.now
        item.merge!("state" => "starting", "claim" => @store.claim_token, "claimed_at" => now,
          "claimed_by" => claimed_by, "started_at" => now)
        item
      end

      # Records the run a claimed start made: the item becomes `active` and its claim is cleared.
      #
      # @param id [String] the item's exact id
      # @param claim [String] the token {#claim_next} gave
      # @param run_id [String, nil]
      # @param branch [String, nil] the branch the checkout was on just before the start (`HEAD` when detached);
      #   stored as `start_branch`, and the key is left out when nil
      # @return [Symbol] `:recorded`, or `:lost` when the item is gone, no longer `starting` or carries another claim
      def record_run(id, claim:, run_id:, branch: nil)
        item = items.find { |i| i["id"] == id && i["state"] == "starting" && i["claim"] == claim }
        return :lost unless item
        activate(item, run_id)
        item["start_branch"] = branch if branch
        :recorded
      end

      # Stores the checkout a worktree item's start chose, before anything is made. The key is not a claim key,
      # so it stays through {#record_run}, {#finish} and into the history.
      #
      # @param id [String] the item's exact id
      # @param claim [String] the token {#claim_next} gave
      # @param checkout [Hash] the checkout's branch, workspace, path and so on
      # @return [Symbol] `:recorded`, or `:lost` when the item is gone, no longer `starting` or carries another claim
      def record_checkout(id, claim:, checkout:)
        item = items.find { |i| i["id"] == id && i["state"] == "starting" && i["claim"] == claim }
        return :lost unless item
        item["checkout"] = checkout
        :recorded
      end

      # Puts a `starting` worktree item back to `queued` in its place, so its start can be tried again. The claim
      # fields and `started_at` go, the `checkout` stays, and `interrupted_starts` counts the unfinished start. Its needs
      # were met when it was claimed, so they get `met_at`: a history cleared since can't hold it back.
      #
      # @param id [String] the item's exact id
      # @return [Hash, nil] the item, or nil when it is gone, not `starting`, has no `worktree`, or the
      #   interrupted start was its {MAX_STARTS}th; nothing changes then
      def requeue(id)
        item = items.find { |i| i["id"] == id && i["state"] == "starting" }
        return nil unless item && item["worktree"]
        interrupted = item.fetch("interrupted_starts", 0) + 1
        return nil if interrupted >= MAX_STARTS
        CLAIM_KEYS.each { |key| item.delete(key) }
        meet(item["needs"] || [])
        item.merge!("state" => "queued", "started_at" => nil, "interrupted_starts" => interrupted)
      end

      # Takes a `starting` item whose run was found after its holder died as `active`.
      #
      # @param id [String] the item's exact id
      # @param run_id [String]
      # @return [Hash, nil] the item, or nil when it is gone or not `starting`
      def adopt(id, run_id:)
        item = items.find { |i| i["id"] == id && i["state"] == "starting" }
        activate(item, run_id) if item
        item
      end

      # Marks an `active` item `held`. Any other state, or an unknown id, changes nothing.
      #
      # @param id [String] the item's exact id
      # @param reason [String]
      # @param detail [Hash, nil] what is in the way, stored on the item and put on the `work_queue_item_held`
      #   event; the key is left out when nil
      # @return [Hash, nil] the item, or nil when it is gone or not `active`
      def hold(id, reason:, detail: nil)
        item = items.find { |i| i["id"] == id && i["state"] == "active" }
        return nil unless item
        @events << [EventLog::WORK_QUEUE_ITEM_HELD, {"id" => id, "reason" => reason}.merge(detail ? {"detail" => detail} : {})]
        item["state"] = "held"
        item["reason"] = reason
        item["detail"] = detail if detail
        item
      end

      # Puts a `held` item back to `active`, dropping its detail. Any other state, or an unknown id, changes nothing.
      #
      # @param id [String] the item's exact id
      # @return [Hash, nil] the item, or nil when it is gone or not `held`
      def unhold(id)
        item = items.find { |i| i["id"] == id && i["state"] == "held" }
        return nil unless item
        item.delete("detail")
        item.merge!("state" => "active", "reason" => nil)
      end

      # Replaces the detail of a `held` item. Records no event and touches neither the item's state and reason
      # nor the queue's pause; the same detail again changes nothing. A nil detail removes the key, and on an
      # item with none changes nothing.
      #
      # @param id [String] the item's exact id
      # @param detail [Hash, nil]
      # @return [Hash, nil] the item, or nil when it is gone or not `held`
      def refresh_detail(id, detail)
        item = items.find { |i| i["id"] == id && i["state"] == "held" }
        return nil unless item
        if detail.nil? then item.delete("detail")
        elsif item["detail"] != detail then item["detail"] = detail
        end
        item
      end

      # Takes an item out of the queue for the history. The entry is appended after
      # the queue file is written, still under the lock.
      #
      # @param id [String] the item's exact id
      # @param outcome [String] `succeeded`, `failed`, `cancelled`, `skipped`, `interrupted` or `launch_failed`
      # @param reason [String, nil]
      # @param error [String, nil] stored as `result.error`
      # @param commit [String, nil] a succeeded run's final commit, stored as `commit`; the key is left out when nil
      # @param claim [String, nil] when given, the item must still carry this claim
      # @param actor [String, nil] who finished it, stored as `actor` with `via`; neither key when nil
      # @param via [Hash, nil] the agent's `via`
      # @return [Hash, Symbol, nil] the history entry; `:lost` when a claim was given and the item is
      #   gone or carries another (nothing changes); nil when no claim was given and the item is gone
      def finish(id, outcome:, reason: nil, error: nil, commit: nil, claim: nil, actor: nil, via: nil)
        item = items.find { |i| i["id"] == id }
        return (claim ? :lost : nil) unless item
        return :lost if claim && item["claim"] != claim
        items.delete(item)
        result = (item["result"] || {}).merge("error" => error || item.dig("result", "error"))
        entry = {"finished_at" => @store.now}
          .merge(item.reject { |k, _| CLAIM_KEYS.include?(k) || k == "state" || k == "on_hold" })
          .merge("result" => result, "outcome" => outcome, "reason" => reason)
        entry["commit"] = commit if commit
        if actor
          entry["actor"] = actor
          entry["via"] = via
        end
        @pending << entry
        @events << [EventLog::WORK_QUEUE_ITEM_FINISHED, {"id" => id, "outcome" => outcome, "reason" => reason, "run_id" => result["run_id"]}]
        entry
      end

      # Finishes every item, whatever its state, and lifts the pause, so the digest's re-read on
      # `work_queue_item_finished` sees both.
      #
      # @param outcome [String] as {#finish}
      # @param reason [String, nil]
      # @param actor [String, nil] as {#finish}
      # @param via [String, nil] as {#finish}
      # @return [Array<Hash>] the history entries, in queue order
      def finish_all(outcome:, reason:, actor: nil, via: nil)
        entries = items.map { |i| i["id"] }.filter_map { |id| finish(id, outcome: outcome, reason: reason, actor: actor, via: via) }
        resume
        entries
      end

      private

      def stamp(actor, via)
        {"actor" => actor, "via" => via, "at" => @store.now}
      end

      def stored_needs(needs)
        found = {}
        needs.each do |need|
          level = need["until"]
          unless level == WorkQueueNeeds::COMPLETED || level == WorkQueueNeeds::MERGED
            raise ArgumentError, "a need's until is completed or merged, not #{level.inspect}"
          end
          id, source = needed_item(need["item"])
          entry = found[id] ||= {"item" => id, "until" => level}
          entry["until"] = WorkQueueNeeds::MERGED if level == WorkQueueNeeds::MERGED
          list, task = source&.values_at("list", "task")
          if list && task
            entry["list"] = list
            entry["task"] = task
          end
        end
        found.values
      end

      # The id and `source` of the one pending or finished item the prefix names. A pending item and entries of the
      # same id are one match.
      def needed_item(prefix)
        entries = items + finished
        found = prefix.to_s.empty? ? [] : entries.select { |i| i["id"].to_s.start_with?(prefix) }
        ids = found.map { |i| i["id"] }.uniq
        ids = [prefix] if ids.include?(prefix)
        if ids.empty?
          raise Workspace::Error.new("No queued or finished item has an id starting with #{prefix.inspect}.",
            code: "unknown_queue_item", details: {id: prefix})
        end
        if ids.size > 1
          raise Workspace::Error.new("#{prefix.inspect} starts more than one queued or finished item; give more of the id.",
            code: "ambiguous_queue_item", details: {id: prefix, matches: ids})
        end
        id = ids.first
        match = items.find { |i| i["id"] == id } || finished.reverse_each.find { |i| i["id"] == id }
        [id, match["source"]]
      end

      def activate(item, run_id)
        CLAIM_KEYS.each { |key| item.delete(key) }
        item["state"] = "active"
        item["result"] = (item["result"] || {}).merge("run_id" => run_id)
        count_run(run_id, started_at: item["started_at"])
        @events << [EventLog::WORK_QUEUE_ITEM_STARTED, {"id" => item["id"], "kind" => item["kind"], "what" => WorkQueueItem.summary(item)[0, EVENT_WHAT_LENGTH], "run_id" => run_id}]
      end

      def insertion_index(position)
        @store.index_in(items, position, current: current)
      end

      def check_revision(if_revision)
        return unless if_revision && if_revision != revision
        raise Workspace::Error.new("The work queue is at revision #{revision}, not #{if_revision}.",
          code: "stale_revision", details: {revision: revision, path: @store.path})
      end

      def refuse_unless_queued(item, verb)
        case item["state"]
        when "queued" then nil
        when "starting"
          raise Workspace::Error.new("Item #{item["id"]} is starting; retry #{verb} once its start has landed.",
            code: "item_starting", details: {id: item["id"]})
        when "held"
          raise Workspace::Error.new("Item #{item["id"]} is held: its run waits for a person, which is not the same as on hold. Use work-queue cancel to stop it.",
            code: "item_active", details: {id: item["id"], state: item["state"]})
        else
          raise Workspace::Error.new("Item #{item["id"]} is #{item["state"]}; use work-queue cancel to stop it.",
            code: "item_active", details: {id: item["id"], state: item["state"]})
        end
      end
    end

    # @param path [String] the workspace's `work-queue.json`
    # @param history [WorkQueueHistory] where finished items go
    # @param clock [#now] time source
    # @param id_generator [#call] returns a new item id
    # @param max_items [Integer] most items the queue may hold
    # @param workspace [String, nil] the queue's owner name, the `project` field of its {EventLog#record} calls
    # @param project [String, nil] the project queue's project, when this is one: stamped onto every history
    #   entry and carried as the `data.project` of its events instead of a `data.workspace`, so a per-workspace
    #   reader never claims them
    # @param event_log [Workspace::EventLog, nil] where transitions are recorded; nil records none
    def initialize(path:, history:, clock: Time, id_generator: -> { SecureRandom.hex(4) }, max_items: MAX_ITEMS, workspace: nil, project: nil, event_log: nil)
      @path = path
      @workspace = workspace
      @project = project
      @event_log = event_log
      @history = history
      @clock = clock
      @id_generator = id_generator
      @max_items = max_items
      @file = LockedJsonFile.new(path, parse: method(:parse_data), tag: -> { Thread.current.object_id },
        fingerprint: JSON.method(:generate), access_error: lambda { |e|
          Workspace::Error.new("Could not access the work queue at #{path} (#{e.class}: errno #{e.errno})")
        })
    end

    # @return [String] the queue file
    attr_reader :path

    # @return [Integer] the item cap
    attr_reader :max_items

    # @return [WorkQueueHistory]
    attr_reader :history

    # Runs a block under the queue's exclusive lock. When the block changed
    # the queue the revision is bumped and the file written, then the entries
    # the block's `finish` calls made go to the history and old history is
    # pruned, still under the lock; a block that raises writes neither.
    #
    # @yieldparam queue [Transaction]
    # @return [Object] the block's result
    # @raise [Workspace::Error] when the file can't be read; the block's own error leaves the file as it was
    def transaction
      pending = []
      events = []
      changed = false
      after = lambda do |_|
        pending.each { |entry| @history.append_locked(@project ? entry.merge("project" => @project) : entry) }
        @history.prune if changed
        identity = @project ? {"project" => @project} : {"workspace" => @workspace}
        events.each { |type, data| @event_log&.record(type: type, project: @project || @workspace, data: data.merge(identity)) }
      end
      @file.exclusive(write: :if_changed, after: after) do |data|
        before = JSON.generate(data)
        result = yield Transaction.new(data, self, pending, events)
        if JSON.generate(data) != before
          data["revision"] += 1
          changed = true
        end
        result
      end
    end

    # @return [Hash] `"revision"`, `"enabled"` (nil when never set), `"paused"` and `"items"`; an empty queue when there is no file
    def snapshot
      return parse_data(nil) unless File.exist?(@path)
      @file.shared { |data| Marshal.load(Marshal.dump(data)) }
    end

    # {#snapshot} read with no lock and no lock file made. A missing file is an empty queue;
    # anything else that can't be read raises.
    #
    # @return [Hash] as {#snapshot}
    # @raise [Workspace::Error] for a corrupt or unreadable file
    def peek
      @file.peek { |data| Marshal.load(Marshal.dump(data)) }
    end

    # @param prefix [String] an item id or a unique prefix of one
    # @return [Hash] the item
    # @raise [Workspace::Error] `unknown_queue_item` or `ambiguous_queue_item`
    def find(prefix)
      resolve(snapshot["items"], prefix)
    end

    # @see Transaction#add
    def add(**options)
      transaction { |queue| queue.add(**options) }
    end

    # @see Transaction#remove
    def remove(ids)
      transaction { |queue| queue.remove(ids) }
    end

    # @see Transaction#move
    def move(id, **options)
      transaction { |queue| queue.move(id, **options) }
    end

    # @see Transaction#edit
    def edit(id, **options)
      transaction { |queue| queue.edit(id, **options) }
    end

    # @see Transaction#put_on_hold
    def put_on_hold(id, **options)
      transaction { |queue| queue.put_on_hold(id, **options) }
    end

    # @see Transaction#release
    def release(id, **options)
      transaction { |queue| queue.release(id, **options) }
    end

    # @see Transaction#set_enabled
    def set_enabled(value)
      transaction { |queue| queue.set_enabled(value) }
    end

    # @see Transaction#pause
    def pause(reason, detail: nil)
      transaction { |queue| queue.pause(reason, detail: detail) }
    end

    # @see Transaction#resume
    def resume
      transaction(&:resume)
    end

    # @api private
    def now
      @clock.now.utc.iso8601(3)
    end

    # @api private
    def claim_token
      SecureRandom.hex(8)
    end

    # @api private
    def unused_id(items)
      taken = items.map { |i| i["id"] }
      loop do
        id = @id_generator.call
        return id unless taken.include?(id)
      end
    end

    # @api private
    def resolve(items, prefix)
      if prefix.to_s.empty?
        raise Workspace::Error.new("Give an item id, or the start of one.",
          code: "unknown_queue_item", details: {id: prefix})
      end
      found = items.select { |i| i["id"].start_with?(prefix) }
      exact = found.select { |i| i["id"] == prefix }
      found = exact if exact.size == 1
      if found.empty?
        raise Workspace::Error.new("No queued item has an id starting with #{prefix.inspect}.",
          code: "unknown_queue_item", details: {id: prefix})
      end
      if found.size > 1
        raise Workspace::Error.new("#{prefix.inspect} starts more than one queued item; give more of the id.",
          code: "ambiguous_queue_item", details: {id: prefix, matches: found.map { |i| i["id"] }})
      end
      found.first
    end

    # @api private
    def index_in(list, position, current:)
      first_queued = list.index { |i| i["state"] == "queued" } || list.size
      case position
      when :bottom then list.size
      when :top, :after_current then first_queued
      when Hash
        if position[:before]
          target = resolve(list, position[:before])
          return list.index(target) if target["state"] == "queued"
          raise Workspace::Error.new("Item #{target["id"]} is #{target["state"]}; nothing goes before it.",
            code: (target["state"] == "starting") ? "item_starting" : "item_active",
            details: {id: target["id"], state: target["state"]})
        end
        list.index(resolve(list, position[:after])) + 1
      else raise ArgumentError, "unknown position #{position.inspect}"
      end
    end

    private

    def parse_data(content)
      return empty if content.nil? || content.strip.empty?
      parsed = JSON.parse(content)
      valid = parsed.is_a?(Hash) && parsed["items"].is_a?(Array) && parsed["items"].all?(Hash) &&
        parsed.fetch("revision", 0).is_a?(Integer) && [nil, true, false].include?(parsed["enabled"]) &&
        (parsed["paused"].nil? || parsed["paused"].is_a?(Hash)) && valid_limits?(parsed["limits"])
      unreadable("it is not a work queue document") unless valid
      data = {"revision" => parsed.fetch("revision", 0), "paused" => parsed["paused"], "items" => parsed["items"]}
      data["enabled"] = parsed["enabled"] if parsed.key?("enabled")
      data["limits"] = parsed["limits"] if parsed["limits"]
      data
    rescue JSON::ParserError, ArgumentError, EncodingError
      unreadable("it is not valid JSON")
    end

    def valid_limits?(limits)
      return true if limits.nil?
      return false unless limits.is_a?(Hash)
      allowed = limits.values_at("max_runs", "max_tokens").compact
      allowed.any? && allowed.all? { |max| max.is_a?(Integer) && max > 0 } &&
        limits["set_at"].is_a?(String) && limits["set_at"].match?(TIME_PATTERN) && limits["runs"].is_a?(Array) &&
        limits["runs"].all? { |run| valid_counted_run?(run) }
    end

    def valid_counted_run?(run)
      run.is_a?(Hash) && run["run_id"].is_a?(String) &&
        run.values_at("tokens", "uncounted").compact.all? { |figure| figure.is_a?(Integer) && figure >= 0 }
    end

    def empty
      {"revision" => 0, "paused" => nil, "items" => []}
    end

    def unreadable(reason)
      raise Workspace::Error, "The work queue #{@path} can't be read (#{reason}); " \
        "nothing was changed. Fix or move it aside and retry."
    end
  end
end
