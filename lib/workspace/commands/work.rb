require "json"
require "time"

module Workspace
  module Commands
    # `workspace work`: every piece of work in progress as one list of items ({WorkItems}), read through
    # {WorkReader}. It takes the digest's counts from the saved file without the lock and never folds, and
    # runs no git.
    #
    # Scope: with a project, its members' workspaces and the workspaces of going runs that belong to it
    # ({WorkflowStatus#in_project?}), plus that project's own work queue. Without one, every workspace that has a going run, a work queue file,
    # an active task or a plan file, and every project's work queue; it is not narrowed to the current workspace.
    #
    # `dormant` items are counted in `dormant` and left out of `items`. `since` filters the listed items only,
    # by `reason.since`: it keeps an item at or after it, so a person-waiting item older than the cutoff is
    # left out, and `dormant` is not affected. An item with no `reason.since` (a goal with no run and no plan file carries
    # none), or one whose time can't be read, is kept, so work is never hidden for lack of a timestamp.
    #
    # `warnings` lists what could not be read: a source of one workspace (`workspace`, `source`), a project's queue (`project`, `source`), a source
    # every workspace shares (`source` only, once) or the digest file (`source: "digest"`). `complete` is
    # false when there is any.
    class Work
      # Version of the `--json` document.
      SCHEMA_VERSION = 1

      # @param window [String] a look-back window (`Duration.parse_window`: `90s`, `5m`, `2h`, `3d`, `1w`) or an ISO-8601 time
      # @param now [Time] what a window counts back from
      # @return [Time] the cutoff
      # @raise [Workspace::UsageError] when +window+ is neither
      def self.parse_since(window, now: Time.now)
        now - Duration.parse_window(window)
      rescue ArgumentError
        begin
          Time.iso8601(window.to_s.strip)
        rescue ArgumentError
          raise UsageError, "--since #{window.to_s.inspect} is neither a window like 90s, 5m, 2h, 3d or 1w nor an ISO-8601 time like 2026-12-06T09:00:00Z."
        end
      end

      # @param reader [Workspace::WorkReader] gives each workspace's items
      # @param run_store [#going] {WorkflowRunStore}
      # @param status [#in_project?] {WorkflowStatus}
      # @param scope [Workspace::StatusScope] resolves a project name
      # @param task_store [#latest_by_workspace] {TaskStore}
      # @param queue_workspaces [#call] gives the names of the workspaces that have a work queue file
      # @param plan_workspaces [#call] gives the names of the workspaces that have a plan file
      # @param digest_store [#read] {DigestStore}
      # @param output [IO]
      def initialize(reader:, run_store:, status:, scope:, task_store:, queue_workspaces:, plan_workspaces:, digest_store:, output: $stdout)
        @reader = reader
        @run_store = run_store
        @status = status
        @scope = scope
        @task_store = task_store
        @queue_workspaces = queue_workspaces
        @plan_workspaces = plan_workspaces
        @digest_store = digest_store
        @output = output
      end

      # Prints the work document or its table.
      #
      # @param json [Boolean]
      # @param since [Time, nil] already parsed ({.parse_since})
      # @param project [String, nil] a project name
      # @param working_dir [String, nil] the caller's directory, for resolving a project
      # @return [void]
      # @raise [Workspace::UsageError] for an empty project name
      # @raise [Workspace::Error] `unknown_workspace` for an unknown project
      def call(json: false, since: nil, project: nil, working_dir: nil)
        document = document(since: since, project: project, working_dir: working_dir)
        json ? @output.puts(JSON.generate(document)) : print_table(document)
      end

      # @param since [Time, nil]
      # @param project [String, nil]
      # @param working_dir [String, nil]
      # @return [Hash] `schema_version`, `ok` (true), `items`, `dormant`, `digest` (`cursor`, `counts`), `warnings` and
      #   `complete` (false when `warnings` is not empty)
      # @raise [Workspace::UsageError] for an empty project name
      def document(since: nil, project: nil, working_dir: nil)
        raise UsageError, "--project needs a project name." if project == ""
        found = project && @scope.resolve(name: nil, project: project, all: nil, working_dir: working_dir).project
        results = @reader.items_for(workspaces(found))
        all = results.values.flat_map(&:items)
        project_results = @reader.project_items_for(found ? [found.name] : nil, listed: all.filter_map { |item| item.dig("run", "id") })
        all += project_results.values.flat_map(&:items)
        listed, dormant = all.partition { |item| item["state"] != "dormant" }
        listed = listed.select { |item| since_ok?(item, since) } if since
        order = WorkItems::STATES
        listed = listed.sort_by { |item| [order.index(item["state"]) || order.size, item["workspace"].to_s, item["id"].to_s] }
        warnings = warnings(results) + project_results.select { |_name, result| result.skipped.any? }.map { |name, result| {"project" => name, "source" => result.skipped.first} }
        warnings << {"source" => "digest"} if @digest_store.damaged?
        {"schema_version" => SCHEMA_VERSION, "ok" => true, "items" => listed, "dormant" => dormant.size, "digest" => digest,
         "warnings" => warnings, "complete" => warnings.empty?}
      end

      private

      SHARED_SOURCES = %w[runs marks].freeze

      def warnings(results)
        shared = results.values.flat_map(&:skipped).select { |source| SHARED_SOURCES.include?(source) }.uniq
        own = results.flat_map { |workspace, result| (result.skipped - SHARED_SOURCES).map { |source| {"workspace" => workspace, "source" => source} } }
        shared.map { |source| {"source" => source} } + own
      end

      def workspaces(found)
        return default_workspaces unless found
        members = found.members.filter_map(&:workspace)
        (members + @run_store.going.select { |run| @status.in_project?(run, found) }.map(&:workspace)).uniq.sort
      end

      def default_workspaces
        active = @task_store.latest_by_workspace.select { |_name, record| record["outcome"].nil? }.keys
        (@run_store.going.map(&:workspace) + Array(@queue_workspaces.call) + active + Array(@plan_workspaces.call)).uniq.sort
      end

      def since_ok?(item, cutoff)
        stamp = item.dig("reason", "since")
        return true if stamp.nil?
        Time.iso8601(stamp.to_s) >= cutoff
      rescue ArgumentError
        true
      end

      def digest
        document = DigestDocument.new(@digest_store.read)
        {"cursor" => document.cursor, "counts" => document.counts}
      end

      def print_table(document)
        @output.puts("No work in progress.") if document["items"].empty?
        document["items"].each do |item|
          @output.puts([item["state"].ljust(9), item["id"], item["title"], item.dig("reason", "code")].map { |text| TerminalText.escape(text) }.join("  "))
        end
        document["warnings"].each do |warning|
          where = warning["workspace"] ? "#{TerminalText.escape(warning["workspace"])}: " : ""
          where = "project #{TerminalText.escape(warning["project"])}: " if warning["project"]
          @output.puts("Warning: #{where}could not read #{warning["source"]}; its work may be missing or partial.")
        end
        digest = document["digest"]
        counts = digest["counts"].select { |_name, count| count > 0 }.map { |name, count| "#{count} #{name}" }
        broken = document["warnings"].any? { |warning| warning["source"] == "digest" }
        summary = if broken then "unreadable"
        elsif counts.empty? then "all clear"
        else counts.join(", ")
        end
        @output.puts("#{document["dormant"]} dormant. Digest #{digest["cursor"]}: #{summary}.")
      end
    end
  end
end
