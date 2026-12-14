module Workspace
  # Closes what a gone workspace left behind for a person: its open and snoozed
  # inbox items (resolved with the caller's reason), its open questions
  # (withdrawn) and, when asked, its work queue items (cancelled). Each store is
  # logged as one event per record, ids only for questions, never their text. A
  # broken store is a warning sentence, never an error, and does not stop the others.
  #
  # For a command that is about to remove a workspace it also says which work queue items stand in the way
  # ({#queued_work}) and ends them once the worktree is gone ({#cancel_queued}): the items of the workspace's own queue,
  # and those of any project's queue that are pinned to it. Both go by the one table in {#fate}.
  class WorkspaceLeftovers
    # The reason of an item that ended because its workspace went.
    GONE = "workspace_gone"

    # What becomes of one item when its workspace goes; see {#fate}.
    Fate = Data.define(:kind, :run, :run_id) do
      def initialize(kind:, run: nil, run_id: run&.id) = super
    end
    private_constant :Fate

    # The fates that make a command refuse, other than a live start.
    REFUSED = %i[queued going unreadable].freeze
    private_constant :REFUSED

    # @param queue [Hash] the `"queue"` of an item {#queued_work} or {#cancel_queued} gives
    # @return [Array<String>] the flags that address it in a `work-queue` command
    def self.queue_flags(queue)
      queue["project"] ? ["--project", queue["project"]] : ["--name", queue["workspace"]]
    end

    # @param inbox_for [#call] given a workspace name, returns its {InboxStore}
    # @param ask_store_for [#call] given a workspace name, returns its {AskStore}
    # @param queue_store_for [#call, nil] given a workspace name, returns its {WorkQueueStore}; nil leaves queues alone
    # @param event_log [#record, nil] where `inbox_changed` and `ask_withdrawn` events are written
    # @param error_output [#puts] where a line goes when an event cannot be written
    # @param project_queues [#call, nil] gives every project's {WorkQueueStore} by project name; nil looks at none
    # @param reconcile [WorkQueueReconcile, nil] judges a claim and finishes an item whose run ended; only {#queued_work}
    #   and {#cancel_queued} need it
    # @param run_store [WorkflowRunStore, nil] reads the run of a current item, for the same two
    def initialize(inbox_for:, ask_store_for:, queue_store_for: nil, event_log: nil, error_output: $stderr, project_queues: nil, reconcile: nil, run_store: nil)
      @project_queues = project_queues
      @reconcile = reconcile
      @run_store = run_store
      @inbox_for = inbox_for
      @ask_store_for = ask_store_for
      @queue_store_for = queue_store_for
      @event_log = event_log
      @error_output = error_output
    end

    # @param name [String] the workspace that is gone
    # @param reason [String] the `resolved_by` kind and `done_reason` the inbox items carry
    # @param queue [Boolean] also cancel the workspace's work queue items, with `reason`
    # @param actor [String, nil] who ended the queue items, recorded on their history entries; nil records none
    # @param via [String, nil] how the actor reached the command
    # @return [Hash] `:inbox` and `:asks`, the counts closed, `:queue` (only when `queue` is true) the items cancelled,
    #   and `:warnings`, one sentence per store that failed
    def clear(name, reason:, queue: false, actor: nil, via: nil)
      warnings = []
      inbox = guarded(warnings, "Could not resolve the inbox items of #{name}") { clear_inbox(name, reason) }
      asks = guarded(warnings, "Could not withdraw questions for #{name}") { clear_asks(name) }
      return {inbox: inbox, asks: asks, warnings: warnings} unless queue
      cancelled = guarded(warnings, "Could not cancel the queue items of #{name}") { clear_queue(name, reason, actor, via) }
      {inbox: inbox, asks: asks, queue: cancelled, warnings: warnings}
    end

    # The queue items that stand in the way of removing a workspace. It takes no lock and changes nothing.
    #
    # An item is `"id"`, `"state"`, `"what"` (its summary, cut short and not escaped) and `"queue"`
    # (`{"workspace" => NAME}` or `{"project" => NAME}`, see {.queue_flags}), and for one with a run `"run_id"` and
    # `"run_workspace"`: where the run is still going, or nil when the run can't be read.
    #
    # @param name [String] the workspace to be removed
    # @param ends_runs [Boolean] whether the command cancels the runs that are going in the workspace
    # @return [Hash] `:items`, the items that refuse; `:starting`, those whose start is under way, which nothing may
    #   override; `:unreadable`, a `{"queue", "path", "message"}` for each queue that can't be read
    def queued_work(name, ends_runs:)
      found = {items: [], starting: [], unreadable: []}
      queues_of(name).each do |queue, store|
        judged = items_for(store.peek["items"], queue, name).map { |item| [item, fate(item, name, ends_runs)] }
        judged.each do |item, fate|
          found[:starting] << refusal(item, fate, queue) if fate.kind == :starting
          found[:items] << refusal(item, fate, queue) if REFUSED.include?(fate.kind)
        end
      rescue => e
        found[:unreadable] << {"queue" => queue, "path" => store.path, "message" => e.message}
      end
      found
    end

    # Ends the queue items of a workspace whose worktree is gone, each judged again under its queue's lock. The
    # workspace's own queue has its pause lifted. A project's queue goes on for its other items: it pauses when an
    # item ended as a pass would have paused for it, and has a pause lifted that the ended item's own hold caused. An
    # item whose start is under way stays where it is, with a warning.
    #
    # @param name [String] the workspace that is gone
    # @param ends_runs [Boolean] whether the command cancels the runs that are going in the workspace, right after this
    # @param actor [String, nil] who ends the items, recorded on their history entries; nil records none
    # @param via [String, nil] how the actor reached the command
    # @return [Hash] `:items`, a `{"id", "what", "outcome", "reason", "run_id", "queue"}` for each item ended;
    #   `:runs_going`, a `{"run_id", "workspace", "id", "queue"}` for each run left going, `"id"` being its item's;
    #   `:warnings`, sentences. Items that left a queue but could not be written to its history are only in `:warnings`,
    #   with their ids and the runs left going.
    def cancel_queued(name, ends_runs:, actor: nil, via: nil)
      result = {items: [], runs_going: [], warnings: []}
      who = {actor: actor, via: via}
      queues_of(name).each do |queue, store|
        ended = []
        # A look with no lock first, so that no project's queue is locked for nothing.
        next if queue["project"] && items_for(store.peek["items"], queue, name).empty?
        store.transaction do |transaction|
          items_for(transaction.items, queue, name).each { |item| ended << end_item(transaction, item, fate(item, name, ends_runs), queue, who) }
          transaction.resume if queue["workspace"]
        end
        ended.each { |entry, fate| tell_ended(result, entry, fate, queue) }
      rescue => e
        told = told_after_error(name, queue, store, ended, e) || {warnings: ["Could not end the items of #{name} in #{label(queue)}: #{e.message}"]}
        told.each { |key, values| result[key].concat(values) }
      end
      result
    end

    private

    # Each queue that may hold items of the workspace, and its store.
    def queues_of(name)
      own = @queue_store_for&.call(name)
      queues = (own && File.exist?(own.path)) ? [[{"workspace" => name}, own]] : []
      queues + (@project_queues&.call || {}).map { |project, store| [{"project" => project}, store] }
    end

    # A new Array, since ending an item takes it out of the queue's.
    def items_for(items, queue, name)
      queue["project"] ? items.select { |item| item["target"] == name } : items.dup
    end

    # The one rule for what becomes of an item when its workspace goes.
    #
    #   kind         the item                                                a command  once the workspace is gone
    #   :queued      queued, or its start died without making a run          refuses    cancelled, workspace_gone
    #   :starting    its start is under way                                  refuses    stays
    #   :ended       its run has ended                                       goes on    as the run ended
    #   :ending      its run is going here and the command ends it           goes on    cancelled, workspace_gone
    #   :going       its run is going and the command does not end it        refuses    skipped, workspace_gone
    #   :missing     it has no run, or the run's file is gone                goes on    interrupted, unknown_run
    #   :unreadable  its run's file can't be read                            refuses    skipped, workspace_gone
    #
    # A start that died after it made a run is judged by that run. While some run file can't be read, one that seems to
    # have made none is :unreadable, with no run id.
    def fate(item, name, ends_runs)
      run_id = item.dig("result", "run_id")
      case item["state"]
      when "active", "held" then run = run_id && @run_store.run(run_id)
      when "starting"
        return Fate.new(kind: :starting) if @reconcile.holder_alive?(item["claimed_by"])
        run = @reconcile.claimed_run(item)
        # Its run may be in one of the files that can't be read, which the search for the claim passes over.
        return Fate.new(kind: @run_store.unreadable.any? ? :unreadable : :queued) unless run
      else return Fate.new(kind: :queued)
      end
      return Fate.new(kind: :missing) unless run
      kind = if WorkflowRunStore::TERMINAL_STATES.include?(run.state) then :ended
      elsif ends_runs && run.workspace == name then :ending
      else :going
      end
      Fate.new(kind: kind, run: run)
    rescue Workspace::Error => e
      # The store names the path only of a run file that is there.
      Fate.new(kind: (e.code == "unknown_run" && !e.details["path"]) ? :missing : :unreadable, run_id: run_id)
    end

    def refusal(item, fate, queue)
      row = {"id" => item["id"], "state" => item["state"], "what" => what(item), "queue" => queue}
      fate.run_id ? row.merge("run_id" => fate.run_id, "run_workspace" => fate.run&.workspace) : row
    end

    def what(item) = WorkQueueItem.summary(item)[0, WorkQueueStore::EVENT_WHAT_LENGTH]

    # @return [Array(Hash, Fate)] the history entry, or the item itself when it stays
    def end_item(transaction, item, fate, queue, who)
      return [item, fate] if fate.kind == :starting
      transaction.adopt(item["id"], run_id: fate.run_id) if item["state"] == "starting" && fate.run
      own_pause = item["state"] == "held" && transaction.paused&.dig("reason") == item["reason"]
      entry = case fate.kind
      # The run itself ended the item, so its entry names no caller.
      when :ended then @reconcile.finish_ended(transaction, item, fate.run)
      when :missing then transaction.finish(item["id"], outcome: "interrupted", reason: "unknown_run", **who)
      when :going, :unreadable then transaction.finish(item["id"], outcome: "skipped", reason: GONE, **who)
      else transaction.finish(item["id"], outcome: "cancelled", reason: GONE, **who)
      end
      if queue["project"]
        transaction.resume if own_pause
        @reconcile.pause_after(transaction, entry) if %i[ended missing].include?(fate.kind)
      end
      [entry, fate]
    end

    def tell_ended(result, entry, fate, queue)
      id = entry["id"]
      if fate.kind == :starting
        result[:warnings] << starting_warning(id, queue)
        return
      end
      result[:items] << {"id" => id, "what" => what(entry), "outcome" => entry["outcome"], "reason" => entry["reason"],
                         "run_id" => entry.dig("result", "run_id"), "queue" => queue}
      case fate.kind
      when :going then result[:runs_going] << {"run_id" => fate.run_id, "workspace" => fate.run.workspace, "id" => id, "queue" => queue}
      when :unreadable then result[:warnings] << unreadable_warning(id, fate, queue)
      end
    end

    def starting_warning(id, queue) = "Item #{id} is still being started by another process, so it was left in #{label(queue)}."

    def unreadable_warning(id, fate, queue) = "#{unreadable_run(id, fate, queue)}; the item is recorded as skipped."

    def unreadable_run(id, fate, queue)
      return "Run #{fate.run_id} of item #{id} in #{label(queue)} can't be read, so it may still be going" if fate.run_id
      "Item #{id} in #{label(queue)} was being started by a process that is gone, and any run it made can't be told, as these run files can't be read: " \
        "#{@run_store.unreadable.join(", ")}. Such a run may still be going"
    end

    # The store writes the queue, then the history an entry at a time, so an error may come once the items have left the
    # queue and some or all of them are in the history. Its message then speaks of the queue file, and its cause names
    # what failed.
    #
    # @param ended [Array<Array(Hash, Fate)>] what {#end_item} gave before the error
    # @return [Hash, nil] as {#cancel_queued}: the items that are in the history as ended, and those in neither file in
    #   `:warnings`; nil when they are still in the queue
    def told_after_error(name, queue, store, ended, error)
      ids = ended.reject { |_entry, fate| fate.kind == :starting }.map { |entry, _fate| entry["id"] }
      return if ids.empty? || store.peek["items"].any? { |item| ids.include?(item["id"]) }
      lost = ids - saved_ids(store)
      message = (error.cause || error).message
      first = lost.empty? ? "A step after #{label(queue)} and its history were written failed: #{message}" : lost_sentence(name, queue, lost, message)
      told = {items: [], runs_going: [], warnings: [first]}
      ended.each do |entry, fate|
        if lost.include?(entry["id"]) then told[:warnings].concat(lost_detail(entry["id"], fate, queue))
        else tell_ended(told, entry, fate, queue)
        end
      end
      told
    rescue
      nil
    end

    # None when the history can't be read.
    def saved_ids(store)
      store.history.entries(prune: false).map { |entry| entry["id"] }
    rescue
      []
    end

    def lost_sentence(name, queue, ids, message)
      one = ids.size == 1
      "#{one ? "Item" : "Items"} #{ids.join(", ")} of #{name} #{one ? "was" : "were"} taken out of #{label(queue)}, but could not be written to its history: #{message}"
    end

    def lost_detail(id, fate, queue)
      case fate.kind
      when :going then ["Run #{fate.run_id} of item #{id} was left going in '#{fate.run.workspace}'."]
      when :unreadable then ["#{unreadable_run(id, fate, queue)}."]
      else []
      end
    end

    def label(queue)
      queue["project"] ? "the queue of project #{queue["project"]}" : "the queue of #{queue["workspace"]}"
    end

    # Any error, since a record of an odd shape raises what its store never meant to, and what the
    # other halves closed must still be told.
    def guarded(warnings, prefix)
      yield
    rescue => e
      warnings << "#{prefix}: #{e.message}"
      0
    end

    def clear_inbox(name, reason)
      changed = @inbox_for.call(name).resolve_all(by: {"kind" => reason}, done_reason: reason) { true }
      changed.each { |record| log_inbox(record, reason) }
      changed.size
    end

    def clear_queue(name, reason, actor, via)
      store = @queue_store_for&.call(name)
      return 0 unless store && File.exist?(store.path)
      store.transaction { |q| q.finish_all(outcome: "cancelled", reason: reason, actor: actor, via: via) }.size
    end

    def clear_asks(name)
      withdrawn = @ask_store_for.call(name).withdraw_all
      withdrawn.each do |record|
        @event_log&.record(type: "ask_withdrawn", project: name,
          data: {"id" => record["id"], "workspace" => name, "pane_id" => record["pane"]})
      rescue => e
        @error_output.puts "workspace: could not log the withdrawal of a question of #{name} (#{e.class})"
      end
      withdrawn.size
    end

    def log_inbox(record, reason)
      scope = record["scope"].is_a?(Hash) ? record["scope"] : {}
      @event_log&.record(type: "inbox_changed", project: scope["name"] || "",
        data: {"id" => record["id"], "scope" => scope["kind"], "scope_key" => scope["key"],
               "state" => record["state"], "change" => "resolved", "done_reason" => reason})
    rescue => e
      @error_output.puts "workspace: could not log the resolution of an inbox item of #{scope_name(record)} (#{e.class})"
    end

    def scope_name(record)
      record["scope"].is_a?(Hash) ? record["scope"]["name"] : nil
    end
  end
end
