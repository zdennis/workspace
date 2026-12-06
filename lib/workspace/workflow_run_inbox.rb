module Workspace
  # Resolves the inbox items a workflow run raised (`review_request` and `alert`
  # items linking its `run_id`) once the run has ended, so a finished run leaves
  # nothing waiting for a person. Every resolved item is logged as an
  # `inbox_changed` event with `done_reason` `run_ended`. A problem is one
  # stderr line, never an error: the run's own change has already happened.
  class WorkflowRunInbox
    # The item types a run raises and an ended run resolves.
    TYPES = %w[review_request alert].freeze

    # The `resolved_by` and `done_reason` an ended run's items carry.
    REASON = "run_ended".freeze

    # @param inbox_for [#call] given a workspace name, returns its {InboxStore}
    # @param event_log [#record, nil] where `inbox_changed` events are written
    # @param inbox_dir [String, nil] the inbox directory {#backfill} walks
    # @param store_factory [#call] builds a store from `path:`, `scope:` and `error_output:` keywords
    # @param error_output [IO] where a problem is reported, one line each
    def initialize(inbox_for:, event_log:, error_output:, inbox_dir: nil, store_factory: InboxStore.method(:new))
      @inbox_for = inbox_for
      @event_log = event_log
      @inbox_dir = inbox_dir
      @store_factory = store_factory
      @error_output = error_output
    end

    # Resolves the run's live review requests and alerts when the run has ended.
    #
    # @param run [WorkflowRun]
    # @return [Array<Hash>] the records that changed; empty when the run is going or on any error
    def resolve(run)
      return [] unless RunLiveness::TERMINAL_STATES.include?(run.state)
      return [] if run.workspace.to_s.empty?
      changed = @inbox_for.call(run.workspace).resolve_all(by: resolver, done_reason: REASON) do |record|
        raised_by?(record) && run_id_of(record) == run.id
      end
      changed.each { |record| log(record) }
      changed
    rescue => e
      @error_output.puts "workspace: could not resolve the inbox items of run #{run.id} (#{e.class})"
      []
    end

    # Resolves the live review requests and alerts of every run that has ended,
    # across every scope file under the inbox directory.
    #
    # @param ended [#call] given a run id, whether that run has ended (the caller memoizes)
    # @param dry_run [Boolean] list the matches without writing or logging
    # @return [Hash] `:resolved`, a `{record:, scope_label:}` per item resolved (or, on a dry run, that would be), and
    #   `:skipped`, the labels of the scopes that could not be read (one stderr line each); both empty when no inbox
    #   directory was given
    def backfill(ended:, dry_run: false)
      result = {resolved: [], skipped: []}
      return result if @inbox_dir.nil?
      InboxStore.scope_files(@inbox_dir).each do |file|
        result[:resolved].concat(backfill_scope(file, ended, dry_run))
      rescue => e
        @error_output.puts "workspace: skipped inbox #{file[:label]} (#{e.class})"
        result[:skipped] << file[:label]
      end
      result
    end

    private

    def backfill_scope(file, ended, dry_run)
      store = @store_factory.call(path: file[:path], scope: file[:label], error_output: @error_output)
      matches = ->(record) { raised_by?(record) && (id = run_id_of(record)) && ended.call(id) }
      records = if dry_run
        store.list.select { |record| %w[open snoozed].include?(record["state"]) && matches.call(record) }
      else
        store.resolve_all(by: resolver, done_reason: REASON) { |record| matches.call(record) }.each { |record| log(record) }
      end
      records.map { |record| {record: record, scope_label: file[:label]} }
    end

    def resolver
      {"kind" => REASON}
    end

    def raised_by?(record)
      TYPES.include?(record["type"])
    end

    def run_id_of(record)
      links = record["links"]
      id = links["run_id"] if links.is_a?(Hash)
      id unless id.to_s.empty?
    end

    # The same event {Commands::Inbox} writes for a change, with the reason added.
    def log(record)
      scope = record["scope"].is_a?(Hash) ? record["scope"] : {}
      @event_log&.record(type: "inbox_changed", project: scope["name"] || "",
        data: {"id" => record["id"], "scope" => scope["kind"], "scope_key" => scope["key"],
               "state" => record["state"], "change" => "resolved", "done_reason" => REASON})
    rescue => e
      @error_output.puts "workspace: could not log the resolution of inbox item #{record["id"]} (#{e.class})"
    end
  end
end
