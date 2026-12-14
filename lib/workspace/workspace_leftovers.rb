module Workspace
  # Closes what a gone workspace left behind for a person: its open and snoozed
  # inbox items (resolved with the caller's reason), its open questions
  # (withdrawn) and, when asked, its work queue items (cancelled). Each store is
  # logged as one event per record, ids only for questions, never their text. A
  # broken store is a warning sentence, never an error, and does not stop the others.
  class WorkspaceLeftovers
    # @param inbox_for [#call] given a workspace name, returns its {InboxStore}
    # @param ask_store_for [#call] given a workspace name, returns its {AskStore}
    # @param queue_store_for [#call, nil] given a workspace name, returns its {WorkQueueStore}; nil leaves queues alone
    # @param event_log [#record, nil] where `inbox_changed` and `ask_withdrawn` events are written
    # @param error_output [#puts] where a line goes when an event cannot be written
    def initialize(inbox_for:, ask_store_for:, queue_store_for: nil, event_log: nil, error_output: $stderr)
      @inbox_for = inbox_for
      @ask_store_for = ask_store_for
      @queue_store_for = queue_store_for
      @event_log = event_log
      @error_output = error_output
    end

    # @param name [String] the workspace that is gone
    # @param reason [String] the `resolved_by` kind and `done_reason` the inbox items carry
    # @param queue [Boolean] also cancel the workspace's work queue items, with `reason`
    # @return [Hash] `:inbox` and `:asks`, the counts closed, `:queue` (only when `queue` is true) the items cancelled,
    #   and `:warnings`, one sentence per store that failed
    def clear(name, reason:, queue: false)
      warnings = []
      inbox = guarded(warnings, "Could not resolve the inbox items of #{name}") { clear_inbox(name, reason) }
      asks = guarded(warnings, "Could not withdraw questions for #{name}") { clear_asks(name) }
      return {inbox: inbox, asks: asks, warnings: warnings} unless queue
      cancelled = guarded(warnings, "Could not cancel the queue items of #{name}") { clear_queue(name, reason) }
      {inbox: inbox, asks: asks, queue: cancelled, warnings: warnings}
    end

    private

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

    def clear_queue(name, reason)
      store = @queue_store_for&.call(name)
      return 0 unless store && File.exist?(store.path)
      store.transaction { |q| q.finish_all(outcome: "cancelled", reason: reason) }.size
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
