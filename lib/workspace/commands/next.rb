require "json"

module Workspace
  module Commands
    # `workspace next`: a cross-workspace rollup of what to do next, as one document over the same reads
    # {Commands::Work} uses. It builds the items only through {WorkReader#items_for} and {WorkItems} — it never
    # re-derives a state or an action — and runs no git.
    #
    # Scope ({StatusScope#resolve}, with `project: true` when no flag is given so the default is the current
    # workspace's project): `--name` one workspace; `--project` that project's members' workspaces plus the
    # workspaces of its going runs ({WorkflowStatus#in_project?}); `--all` every project's members and
    # in-project going-run workspaces plus every going run's workspace, even one whose workspace belongs to no
    # project, so a run waiting on a person cannot vanish.
    #
    # Each workspace entry lists its items with `needs_you` first, then by {WorkItems::STATES} order, and each
    # item's `actions` array is its suggested next actions, the first entry the next one; an item with none
    # lists `actions: []`. Items whose state is `dormant` are counted in `dormant` and left out of the entries.
    # `warnings` and `complete` follow {Commands::Work}: a source a workspace's read skipped yields a warning
    # and `complete: false`, never a crash. The text table prints one block per workspace in the same order,
    # each row its state, id, title, reason code and first action's command line, all through {TerminalText};
    # a workspace with nothing in flight gets one clear line rather than being dropped.
    class Next
      # Version of the `--json` document.
      SCHEMA_VERSION = 1

      # @param reader [Workspace::WorkReader] gives each workspace's items
      # @param run_store [#going] {WorkflowRunStore}
      # @param status [#in_project?] {WorkflowStatus}
      # @param scope [Workspace::StatusScope] resolves the scope
      # @param catalog [Workspace::ProjectCatalog] groups workspaces into projects
      # @param output [IO]
      def initialize(reader:, run_store:, status:, scope:, catalog:, output: $stdout)
        @reader = reader
        @run_store = run_store
        @status = status
        @scope = scope
        @catalog = catalog
        @output = output
      end

      # Prints the rollup as one JSON line, or as its table: one block per workspace, its name on its own
      # line and its rows indented, its items that wait for the person first and marked as such, each row's
      # next action rendered from its `argv` and `needs`.
      #
      # @param json [Boolean]
      # @param project [String, nil] a project name
      # @param name [String, nil] a workspace name
      # @param all [Boolean, nil] the --all flag
      # @param working_dir [String, nil] the caller's directory, for resolving the current workspace
      # @return [void]
      # @raise [Workspace::UsageError] for an empty project name or more than one scope flag
      # @raise [Workspace::Error] `unknown_workspace` for an unknown project or workspace
      def call(json:, project: nil, name: nil, all: nil, working_dir: nil)
        document = document(project: project, name: name, all: all, working_dir: working_dir)
        json ? @output.puts(JSON.generate(document)) : print_table(document)
      end

      # @param project [String, nil]
      # @param name [String, nil]
      # @param all [Boolean, nil]
      # @param working_dir [String, nil]
      # @return [Hash] `schema_version`, `ok` (true), `workspaces` (`workspace`, `project`, `items` each),
      #   `dormant`, `warnings` and `complete` (false when `warnings` is not empty)
      # @raise [Workspace::UsageError] for an empty project name or more than one scope flag
      def document(project: nil, name: nil, all: nil, working_dir: nil)
        raise UsageError, "--project needs a project name." if project == ""
        scope = @scope.resolve(name: name, project: project || default_project?(name, all), all: all, working_dir: working_dir)
        names = workspaces(scope)
        results = @reader.items_for(names)
        warnings = self.warnings(results)
        entries, dormant = rollup(names, results)
        {"schema_version" => SCHEMA_VERSION, "ok" => true, "workspaces" => entries, "dormant" => dormant,
         "warnings" => warnings, "complete" => warnings.empty?}
      end

      private

      def default_project?(name, all)
        ((name.nil? || name == "") && !all) || nil
      end

      def workspaces(scope)
        case scope.kind
        when :workspace then [scope.workspace]
        when :project then project_workspaces(scope.project)
        when :all then (@catalog.all.flat_map { |project| project_workspaces(project) } + @run_store.going.map(&:workspace)).uniq.sort
        end
      end

      def project_workspaces(project)
        (project.members.filter_map(&:workspace) +
          @run_store.going.select { |run| @status.in_project?(run, project) }.map(&:workspace)).uniq.sort
      end

      def rollup(names, results)
        order = WorkItems::STATES
        dormant = 0
        entries = names.sort.map do |workspace|
          items = results[workspace].items
          listed = items.reject { |item| item["state"] == "dormant" }
          dormant += items.size - listed.size
          listed = listed.sort_by { |item| [order.index(item["state"]) || order.size, item["id"].to_s] }
          {"workspace" => workspace, "project" => project_of(workspace), "items" => listed}
        end
        [entries, dormant]
      end

      # The project of a workspace, from the catalog: the first project with a member of that name, nil for
      # none — the same map `build_cli` hands {WorkReader} as `project_of`.
      def project_of(workspace)
        @project_names ||= @catalog.all.each_with_object({}) do |project, names|
          project.members.each { |member| names[member.workspace] = project.name if member.workspace }
        end
        @project_names[workspace]
      end

      SHARED_SOURCES = %w[runs marks].freeze

      STATE_WIDTH = 9

      def warnings(results)
        shared = results.values.flat_map(&:skipped).select { |source| SHARED_SOURCES.include?(source) }.uniq
        own = results.flat_map { |workspace, result| (result.skipped - SHARED_SOURCES).map { |source| {"workspace" => workspace, "source" => source} } }
        shared.map { |source| {"source" => source} } + own
      end

      def print_table(document)
        print_blocks(document)
        document["warnings"].each do |warning|
          where = warning["workspace"] ? "#{TerminalText.escape(warning["workspace"])}: " : ""
          @output.puts("Warning: #{where}could not read #{warning["source"]}; its work may be missing or partial.")
        end
        summary = document["complete"] ? "all clear" : "the listing is incomplete"
        @output.puts("#{document["dormant"]} dormant. #{summary}.")
      end

      def print_blocks(document)
        if document["workspaces"].all? { |entry| entry["items"].empty? }
          @output.puts("Nothing in flight.")
          return
        end
        document["workspaces"].each do |entry|
          if entry["items"].empty?
            @output.puts("#{TerminalText.escape(entry["workspace"])}: nothing in flight.")
          else
            @output.puts(TerminalText.escape(entry["workspace"]))
            entry["items"].each { |item| @output.puts(item_line(item)) }
          end
        end
      end

      # One indented row: the state (`needs_you` reads `needs you`, so a person-waiting row stands out), the
      # id and title, the reason code and the first action's command line, each need shown as the flag a
      # person supplies and an upper-case placeholder where its value goes.
      def item_line(item)
        state = (item["state"] == "needs_you") ? "needs you" : item["state"]
        cells = [state.ljust(STATE_WIDTH), item["id"], item["title"], item.dig("reason", "code"), action_line(item)]
        "  " + cells.map { |text| TerminalText.escape(text) }.join("  ")
      end

      def action_line(item)
        action = item["actions"].first
        return "-" unless action
        (Array(action["argv"]) + action["needs"].flat_map { |need| [need["flag"] || "--", need["name"].to_s.upcase] }).join(" ")
      end
    end
  end
end
