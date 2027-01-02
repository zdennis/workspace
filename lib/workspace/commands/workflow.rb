require "json"

module Workspace
  module Commands
    # The `workflow` and `step` subcommands: shows definitions, starts a run
    # in a workspace's agent pane, shows where runs stand, and lets a person
    # move one (resume, cancel, approve, reject) or the run's own agent report
    # on its step. {Workspace::WorkflowEngine} makes every transition.
    #
    # Reads print one JSON document with `json: true`. Mutations return the
    # row the CLI puts in its action document, and print a line for a person.
    class Workflow
      # Bumped whenever a `--json` document's shape changes incompatibly.
      JSON_SCHEMA_VERSION = 1

      # Lines of a check's output `check` prints.
      CHECK_TAIL_LINES = 40

      # The workspace name `render` shows when the working directory is in no workspace.
      RENDER_WORKSPACE = "<workspace>".freeze

      # What `step done --status` accepts.
      REPORT_STATUSES = (%w[pass fail] + WorkflowReportedStatus::STATES).freeze

      # The drawings `graph` makes, by `--format`; json prints the model itself.
      GRAPH_FORMATS = %w[mermaid dot ascii json line].freeze

      # The renderers `graph` uses unless it is given others.
      DEFAULT_GRAPH_RENDERERS = {"mermaid" => WorkflowGraphMermaid, "dot" => WorkflowGraphDot, "ascii" => WorkflowGraphAscii, "line" => WorkflowGraphLine}.freeze

      # @param catalog [Workspace::WorkflowCatalog]
      # @param graph_renderers [Hash{String=>#render}] draws a graph model as text, by format (`graph`)
      # @param engine [Workspace::WorkflowEngine]
      # @param status [Workspace::WorkflowStatus]
      # @param workspace_facts [Workspace::WorkflowWorkspaceFacts, nil] reads the workspace facts `status --table` shows
      # @param trace [Workspace::WorkflowTrace, nil] reads one run into transition rows, spans and totals (`trace`)
      # @param downtime [Workspace::WorkflowDowntime, nil] the machine downtime the trace subtracts; only `#spans` is called
      # @param store [Workspace::WorkflowRunStore]
      # @param panes [Workspace::WorkflowPanes]
      # @param files [Workspace::WorkflowFiles] writes a user's definitions (`add`)
      # @param run_files [Workspace::WorkflowRunFiles] lists a run's files (`files`)
      # @param attempts [Workspace::WorkflowAttempts, nil] reads a run's recorded attempts (`attempts`)
      # @param audit [Workspace::WorkflowAudit, nil] checks a run's evidence copies against their hashes (`audit`)
      # @param sweep [Workspace::WorkflowSweep, nil] looks at the runs still going and acts on the stopped ones (`sweep`)
      # @param recover [Workspace::WorkflowRecover, nil] brings going runs back after a reboot (`recover`)
      # @param sweep_actions [Workspace::WorkflowSweepActions, nil] turns the sweep's rows into `next_actions` (`sweep --json`)
      # @param needs_me [Workspace::WorkflowNeedsMe, nil] narrows the runs to the ones that wait for a person (`status --needs-me`)
      # @param stats [Workspace::WorkflowStats, nil] reads a workflow's runs into per-step figures (`stats`)
      # @param compare [Workspace::WorkflowCompare, nil] sets a workflow's runs side by side by definition or pack (`compare`)
      # @param insights [Workspace::WorkflowInsights, nil] reads a workflow's newest runs into hot steps, themes, failures, holds and effects (`insights`)
      # @param simulator [Workspace::WorkflowSimulator, nil] plays a workflow with a scripted fake agent (`simulate`)
      # @param expect_fail [Workspace::WorkflowExpectFail, nil] runs the fail-first check (`step expect-fail`)
      # @param check_ids [Workspace::WorkflowCheckIds, nil] runs the ID-coverage check (`step check-ids`)
      # @param source_installer [Workspace::WorkflowSourceInstaller, nil] fetches, checks and caches the `workflows.sources` entries (`install`)
      # @param workflow_config [Workspace::WorkflowConfig, nil] reads `workflows.default_stall`, for the stall `show` reports
      # @param infra_retry [Workspace::WorkflowInfraRetry, nil] restarts a step whose infra retry is due (`advance`'s timer look); nil leaves it to `tick`
      # @param process_tree [Workspace::ProcessTree] says whether this process runs under that pane
      # @param lock_holder [Workspace::LockHolder] names the agent a refusal was made for
      # @param lint [Workspace::WorkflowLint] the checks `validate` makes against the library and the project's commands
      # @param pid [Integer] this process
      # @param clock [#call] returns the current Time
      # @param columns [#call] returns the terminal width the text `show` wraps its prose to
      # @param watch_loop [Workspace::WatchLoop, nil] redraws the frames of `graph --watch`; nil builds one over +output+ and +sleeper+
      # @param output [IO]
      # @param input [IO] read for `validate -` and `add ID -`
      # @param error_output [IO] gets the problems `show --source` finds in a file's text
      # @param env [Hash] the environment; a non-empty `NO_COLOR` turns graph color off
      def initialize(lint:, catalog:, engine:, status:, store:, panes:, files:, run_files:, process_tree:, lock_holder:, workspace_facts: nil, caller_identity: CallerIdentity::Person.new, attempts: nil, trace: nil, downtime: nil, audit: nil, sweep: nil, recover: nil, sweep_actions: nil, schedule: nil, needs_me: nil, branch_inputs: nil, stats: nil, compare: nil, insights: nil, step_check: nil, simulator: nil, expect_fail: nil, check_ids: nil, source_installer: nil, workflow_config: nil, infra_retry: nil, archive_keeper: nil, graph_renderers: DEFAULT_GRAPH_RENDERERS, pid: Process.pid,
        clock: -> { Time.now }, columns: -> { ENV.fetch("COLUMNS", "100").to_i }, sleeper: ->(seconds) { sleep(seconds) }, watch_loop: nil, output: $stdout, input: $stdin, error_output: $stderr, env: ENV)
        @process_tree = process_tree
        @lock_holder = lock_holder
        @caller_identity = caller_identity
        @pid = pid
        @catalog = catalog
        @files = files
        @run_files = run_files
        @lint = lint
        @attempts = attempts
        @trace = trace
        @downtime = downtime
        @audit = audit
        @sweep = sweep
        @recover = recover
        @sweep_actions = sweep_actions
        @schedule = schedule
        @needs_me = needs_me
        @branch_inputs = branch_inputs
        @stats = stats
        @compare = compare
        @insights = insights
        @step_check = step_check
        @simulator = simulator
        @expect_fail = expect_fail
        @check_ids = check_ids
        @source_installer = source_installer
        @workflow_config = workflow_config
        @infra_retry = infra_retry
        @archive_keeper = archive_keeper
        @graph_renderers = graph_renderers
        @engine = engine
        @status = status
        @workspace_facts = workspace_facts
        @store = store
        @panes = panes
        @clock = clock
        @columns = columns
        @sleeper = sleeper
        @watch_loop = watch_loop || WatchLoop.new(output: output, sleeper: sleeper)
        @output = output
        @input = input
        @error_output = error_output
        @env = env
      end

      # Prints one definition, or every definition when +id+ is nil.
      # With +source:+ it answers the definition's file as it is, valid or not: the
      # text (nil when the bytes are not UTF-8), the sha256 of the raw bytes and
      # every problem. The definition's own fields are added only when there are
      # no problems. A file with problems is still an answer (exit 0).
      #
      # @param id [String, nil]
      # @param json [Boolean]
      # @param source [Boolean] answer the file's text instead of the parsed definition
      # @param project [String, nil] the project whose definitions come first (see {Workspace::WorkflowCatalog})
      # @return [void]
      # @raise [Workspace::Error] code `unknown_workflow`; without +source:+ also `invalid_workflow`
      def show(id: nil, json: false, source: false, project: nil)
        return list(json: json, project: project) unless id
        return show_source(id, json, project) if source
        definition = @catalog.resolve(id, project: project)
        data = definition.to_h
        if json
          return document("workflow" => with_branch_fills(data).merge(stall_fields(data)).merge("source" => definition.source, "path" => definition.path, "sha256" => definition.sha256, "resolved_sha256" => definition.resolved_sha256).merge("project" => (definition.source == "project") ? project : nil).merge(extends_field(definition)).merge(imports_field(definition)))
        end
        print_show_body(definition, data)
      end

      # Resolves the file a definition id names the way the catalog does (project, then user, then
      # source, then preset) and hands its path to +opener+. The file is never parsed or written, so
      # one with broken YAML or failed checks still opens.
      #
      # @param id [String]
      # @param project [String, nil] the project whose definitions come first (see {Workspace::WorkflowCatalog})
      # @param opener [#call, nil] called with the file's path
      # @return [Hash{Symbol=>Object}] +workflow+ (the id), +path+ and +source+ (the catalog's file read), the `--json` action row
      # @raise [Workspace::Error] code `unknown_workflow` when no file has that id
      def edit(id:, project: nil, opener: nil)
        source = @catalog.source(id, project: project)
        opener&.call(source["path"])
        {workflow: id, path: source["path"], source: source}
      end

      # Draws one definition's steps, gates, reviews and loops. The default format is ascii; `json: true`
      # is `format: "json"` and prints the model under `graph` in one document, with the definition's
      # `source` and `path` beside it (absent for a run's stored definition). With +run+ it draws the
      # definition that run stored, marked with where the run stands ({WorkflowGraphStates}).
      #
      # @param id [String]
      # @param format [String, nil] one of {GRAPH_FORMATS}
      # @param json [Boolean]
      # @param project [String, nil] the project whose definitions come first (see {Workspace::WorkflowCatalog})
      # @param run [String, nil] a run id of workflow +id+
      # @param watch [Boolean] with +run+: redraw the ascii graph every +interval+ seconds until the run finishes or Ctrl-C ({WatchLoop})
      # @param interval [Numeric] seconds between redraws
      # @param no_color [Boolean] draw the graph uncolored, even on a terminal
      # @return [void, Hash] `{exit_code: 0}` when +watch+
      # @raise [Workspace::UsageError] for an unknown format, --json with a format other than json, or a run of another workflow; --watch without a run, or with json or a format other than ascii
      # @raise [Workspace::Error] code `unknown_workflow` or `unknown_run`
      def graph(id:, format: nil, json: false, project: nil, run: nil, watch: false, interval: 2, no_color: false)
        return watch_graph(id, run: run, format: format, json: json, interval: interval, color: graph_color?(run, format || "ascii", no_color)) if watch
        raise UsageError, "Unknown graph format #{format.inspect}: use #{GRAPH_FORMATS.join(", ")} (default ascii)." if format && !GRAPH_FORMATS.include?(format)
        raise UsageError, "--json prints the graph as json: drop --format #{format}, or use --format json." if json && format && format != "json"
        format ||= json ? "json" : "ascii"
        definition = nil
        model = if run
          stored = @store.run(run)
          run_graph(id, stored, now: format == "json")
        else
          definition = @catalog.resolve(id, project: project)
          WorkflowGraph.build(definition.to_h, origins: definition.origins).to_h
        end
        if format == "json"
          return document({"graph" => model}) unless definition
          return document("graph" => model, "source" => definition.source, "path" => definition.path)
        end
        color = graph_color?(run, format, no_color)
        marks = color ? @graph_renderers.fetch(format).render(model, color: true) : @graph_renderers.fetch(format).render(model)
        @output.puts((format == "line") ? "#{TerminalText.escape(id)} #{marks}" : marks)
      end

      LIST_TABLE_HEADER = ["ID", "SOURCE", "DESCRIPTION"].freeze

      # Lists every workflow definition the catalog can find: each id on its own line
      # (the catalog already returns them sorted by id), or with `table:` a grid of
      # id, source (project, global, source:N, bundle:ID or builtin) and a description (the
      # definition's `description:`, else its title). An unusable definition's
      # description names its first problem instead.
      #
      # @param json [Boolean] one document; wins over `table:`
      # @param table [Boolean] the three-column grid instead of bare ids
      # @param project [String, nil] the project whose definitions come first
      # @return [void]
      def list(json: false, table: false, project: nil)
        entries = @catalog.list(project: project)
        return document("workflows" => entries) if json
        return @output.puts "No workflows." if entries.empty?

        unless table
          entries.each { |entry| @output.puts TerminalText.escape(entry["id"]) }
          return
        end

        rows = entries.map do |entry|
          description = if entry["problems"].any?
            "INVALID: #{entry["problems"].first}"
          else
            entry["description"] || entry["title"] || ""
          end
          [entry["id"], entry["source"], description]
        end
        print_grid(LIST_TABLE_HEADER, rows)
      end

      # Checks a definition's text with the checks a definition on disk gets, and
      # writes nothing. +prompt_file:+ resolves against the file's directory for a
      # PATH and against the current directory for stdin.
      #
      # @param path [String] a file, or "-" for stdin
      # @param id [String, nil] the id to check it as; else a string `id:` in the text, else the file's name, else "stdin" for `-` or "file"
      # @param json [Boolean]
      # @param project [String, nil] the project whose definitions come first; `scope` and a `shadowed` warning say where PATH sits
      # @return [void]
      # @raise [Workspace::UsageError] when PATH can't be read
      # @raise [Workspace::Error] code `invalid_workflow`, with `details.problems` listing every problem; `invalid_step_library` for a library PATH
      #
      # A valid definition also prints its +warnings+ (text lines, or the `warnings` array in JSON) and what it could not check
      # (+not_checked+); neither changes the exit code.
      #
      # A PATH in a layer's `steps/` directory ({WorkflowCatalog#library_scope_of}) is checked as a step library instead,
      # and every workflow whose import reaches it ({WorkflowCatalog#importers_of}) is checked again, each printed
      # with its result; see {#validate_library}. A file with a library's shape anywhere else is read as a workflow,
      # and its error names the `steps/` rule.
      def validate(path:, id: nil, json: false, project: nil)
        stdin = path == "-"
        text = read_text(path, stdin)
        library = !stdin && @catalog.library_scope_of(path, project: project)
        return validate_library(path, text, library, json) if library
        id ||= IdPatterns.claimed_id(text) || (stdin ? STDIN_ID : IdPatterns.file_id(path))
        lookup, chain = draft_lookup(id, text, project)
        layer = stdin ? nil : @catalog.scope_of(path, project: project)
        definition = begin
          WorkflowDefinition.parse(text, id: id, source: stdin ? "stdin" : "file",
            path: stdin ? nil : File.expand_path(path), base_dir: stdin ? Dir.pwd : nil, parent_lookup: lookup, chain: chain,
            import_lookup: @catalog.import_lookup(project, file_layer: layer), confine_dir: layer && @catalog.confine_dir(layer, project))
        rescue Workspace::Error => e
          raise unless e.code == "invalid_workflow" && e.details["problems"] && WorkflowImports.library_problems(text, dir: nil).empty?
          problems = e.details["problems"] + [LIBRARY_OUTSIDE_STEPS]
          raise Workspace::Error.new(e.message + "\n  - #{LIBRARY_OUTSIDE_STEPS}", code: e.code, details: e.details.merge("problems" => problems))
        end
        found = @lint.call(definition, cwd: Dir.pwd)
        scope = layer
        warnings = definition.warnings + found["warnings"] + shadow_warnings(definition.id, scope, project)
        if json
          document("workflow" => definition.to_h.merge("source" => definition.source, "scope" => scope, "path" => definition.path, "sha256" => definition.sha256, "resolved_sha256" => definition.resolved_sha256).merge(extends_field(definition)).merge(imports_field(definition)),
            "warnings" => warnings, "not_checked" => found["not_checked"])
        else
          @output.puts "#{definition.to_h["id"]}: valid (#{definition.steps.size} steps)#{", in the #{scope} definitions" if scope}"
          print_imports(definition.imports)
          warnings.each { |warning| @output.puts "warning: #{TerminalText.escape(warning["message"])}" }
          found["not_checked"].each { |each| @output.puts "not checked: #{TerminalText.escape(each["message"])}" }
        end
      end

      LIBRARY_OUTSIDE_STEPS = "this file has only a step library's keys (schema_version, description, reviewers, steps), so it was read " \
        "as a workflow: a step library is checked as one only inside a layer's steps/ directory, such as " \
        "~/.config/workspace/workflows/steps/NAME.yml"

      # Checks a step library file (PATH in a layer's `steps/` directory) by {WorkflowImports.library_problems}, then every
      # workflow, in every layer and every project, whose import reaches it, each parsed from its own file and layer.
      # Prints one result for the library and one per importer; writes nothing.
      #
      # @param path [String]
      # @param text [String]
      # @param scope [String] the layer whose steps/ directory PATH is in
      # @param json [Boolean]
      # @return [void]
      # @raise [Workspace::Error] code `invalid_step_library` when the library or any importer fails, with the
      #   document's "library" and "importers" in `details` (text: the results are printed first)
      def validate_library(path, text, scope, json)
        full = File.expand_path(path)
        steps, _reviewers, problems = WorkflowImports.read_library(text, dir: File.dirname(full))
        importers = @catalog.importers_of(full).map { |importer| importer_result(importer) }
        body = {"library" => {"path" => full, "scope" => scope, "valid" => problems.empty?, "steps" => steps.keys, "problems" => problems},
                "importers" => importers}
        failed = importers.reject { |each| each["valid"] }
        return (json ? document(body) : print_library_result(body)) if problems.empty? && failed.empty?
        print_library_result(body) unless json
        why = []
        why << "the library is not valid" if problems.any?
        why << "#{failed.size} of #{importers.size} workflows that import it are not valid (#{failed.map { |each| importer_name(each) }.join(", ")})" if failed.any?
        raise Workspace::Error.new("Step library #{full}: #{why.join("; ")}.", code: "invalid_step_library", details: body)
      end

      # Prints the instructions a step's agent would be sent for its first attempt, composed
      # by {Workspace::WorkflowEngine#render}, and writes nothing. A missing required input is
      # refused as `start` refuses it (`input_required`): a prompt with its placeholders left
      # unfilled would read as a prompt that works.
      #
      # Text: the instructions on the output, byte for byte when it is not a terminal; on a
      # terminal control, bidi and zero-width characters (from a pack, a definition or an
      # input) are escaped through {Workspace::TerminalText}, line by line. Warnings and the
      # values that are previews go to the error output. With +json+ one document carries them all.
      #
      # @param id [String] a workflow id
      # @param step [String] a step id
      # @param workspace [String] the workspace the run would be in, or nil outside any
      # @param worktree [String] the checkout the packs and commands are read from
      # @param inputs [Hash{String=>String}]
      # @param json [Boolean]
      # @param project [String, nil] the project whose definitions are read first
      # @return [void]
      # @raise [Workspace::Error] code `unknown_workflow`, `invalid_workflow`, `unknown_step`, `input_required`, `invalid_input`, or a pack's
      def render(id:, step:, workspace:, worktree:, inputs: {}, json: false, project: nil)
        definition = @catalog.resolve(id, project: project)
        preview_workspace = workspace.nil?
        result = @engine.render(definition: definition, step: step, workspace: workspace || RENDER_WORKSPACE, worktree: worktree, inputs: inputs)
        previews = [{"name" => "run", "value" => result["run"]}, {"name" => "artifacts", "value" => result["artifacts_dir"]}]
        previews.insert(1, {"name" => "workspace", "value" => result["workspace"]}) if preview_workspace
        warnings = []
        warnings << {"code" => "not_in_checkout", "message" => "#{worktree} is not in a git checkout: the project's own packs and commands.test/commands.lint were not read."} unless result["in_checkout"]
        if json
          return document("workflow" => result["workflow"], "step" => result["step"], "workspace" => result["workspace"], "worktree" => result["worktree"],
            "inputs" => result["inputs"], "gate" => result["gate"], "packs" => result["packs"], "instructions_path" => result["instructions"],
            "previews" => previews, "warnings" => warnings, "text" => result["text"])
        end
        write_text(result["text"])
        warnings.each { |warning| @error_output.puts "warning: #{TerminalText.escape(warning["message"])}" }
        shown = previews.map { |each| "{{#{each["name"]}}} = #{TerminalText.escape(each["value"])}" }.join(", ")
        @error_output.puts "preview values, not a run's: #{shown}; the instructions file would be #{TerminalText.escape(result["instructions"])}."
        @error_output.puts "step #{TerminalText.escape(result["step"])} has gate: #{TerminalText.escape(result["gate"])}: the run waits for `workflow approve` after its turn ends." if result["gate"]
      end

      # Runs the `status:` command of a step once, outside any run (see {Workspace::WorkflowStepCheck}), in
      # +worktree+ with the environment a run gives it. The command comes from a catalog definition, so this
      # runs a shell command with the same trust as a run does. It takes no lock (the step's `uses:` is not
      # held) and writes no run file, event or binding.
      #
      # Text: the last {CHECK_TAIL_LINES} lines of the check's output on the output (escaped through
      # {Workspace::TerminalText} on a terminal), then one summary line on the error output. With +json+ one
      # document: `ok: true` (the check ran) and `passed`, the exit code, `timed_out`, the log and artifacts.
      #
      # @param id [String] a workflow id
      # @param step [String] a step id
      # @param worktree [String] the checkout the command runs in
      # @param artifacts [String, nil] an existing directory standing for the run's artifacts
      # @param json [Boolean]
      # @param project [String, nil] the project whose definitions are read first
      # @return [Hash{Symbol=>Integer}] `exit_code`: 0 when the check passed, 1 when it failed, timed out or could not start
      # @raise [Workspace::Error] code `unknown_workflow`, `invalid_workflow`, `unknown_step`,
      #   `step_without_status`, `workflow_command_unset`, `artifacts_not_directory`
      def check(id:, step:, worktree:, artifacts: nil, json: false, project: nil)
        raise Workspace::Error, "workflow check is not available: no step check was wired" unless @step_check
        result = @step_check.call(definition: @catalog.resolve(id, project: project), step: step, worktree: worktree, artifacts: artifacts)
        tail = log_tail(result["log"])
        if json
          document("workflow" => result["workflow"], "step" => result["step"], "worktree" => worktree, "passed" => result["passed"], "command" => result["command"],
            "exit_code" => result["exit_code"], "timed_out" => result["timed_out"], "error" => result["error"], "timeout" => result["timeout"],
            "duration" => result["duration"], "log" => result["log"], "artifacts" => result["artifacts"], "artifacts_created" => result["artifacts_created"],
            "base_sha" => result["base_sha"], "tail" => tail,
            "warnings" => result["in_checkout"] ? [] : [{"code" => "not_in_checkout", "message" => "#{worktree} is not in a git checkout."}])
        else
          write_text(tail)
          @error_output.puts "warning: #{TerminalText.escape(worktree)} is not in a git checkout." unless result["in_checkout"]
          @error_output.puts check_summary(result)
        end
        {exit_code: result["passed"] ? 0 : 1}
      end

      # Plays a workflow through the real engine with the scripted fake agent in +script+ and prints the
      # transitions (see {Workspace::WorkflowSimulator}). It makes no real run, pane, lock, inbox item or
      # notification, and writes only to a temporary directory it removes. A simulated stop (a failed check,
      # a spent budget) is the answer, not an error: the exit code is 0.
      #
      # @param id [String] a workflow id
      # @param script [String] the path of the script file
      # @param inputs [Hash{String=>String}] input values; they win over the script's `inputs:`
      # @param json [Boolean]
      # @param project [String, nil] the project whose definitions are read first
      # @return [void]
      # @raise [Workspace::Error] code `unknown_workflow`, `invalid_workflow`, `invalid_script`, `input_required`, `invalid_input`
      # @raise [Workspace::UsageError] when the script can't be read
      def simulate(id:, script:, inputs: {}, json: false, project: nil)
        raise Workspace::Error, "workflow simulate is not available: no simulator was wired" unless @simulator
        definition = @catalog.resolve(id, project: project)
        parsed = WorkflowSimScript.parse(read_script(script), definition: definition.to_h, source: script)
        result = @simulator.call(definition: definition, script: parsed, inputs: inputs)
        return document(result.merge("script" => script)) if json
        print_simulation(result, script)
      end

      # Saves a definition as a user's file, `ID.yml` in the workflows directory, after
      # the checks `validate` runs. A relative `prompt_file:` is read from that directory,
      # where the file will be loaded. A preset of the same id is allowed: the copy shadows it.
      #
      # @param id [String] the workflow's id; a string `id:` in the text must match it
      # @param path [String] a file, or "-" for stdin
      # @param dry_run [Boolean] run every check (the file's existence under its lock) and write no definition; the directory and lock file may be created
      # @param project [String, nil] the project the caller is in (see {Workspace::WorkflowProject}); definitions stay in the user's config and these write only its workflows directory
      # @return [Hash{String=>Object}] the action row: outcome "added" or "dry_run", with "workflow", "path" and "sha256"
      # @raise [Workspace::UsageError] when PATH can't be read
      # @raise [Workspace::Error] code `invalid_workflow` (a bad id, or text that doesn't pass), `workflow_exists`
      def add(id:, path:, dry_run: false, project: nil)
        @files.path(id)
        stdin = path == "-"
        text = read_text(path, stdin)
        lookup, chain = draft_lookup(id, text, project)
        WorkflowDefinition.parse(text, id: id, source: stdin ? "stdin" : "file", path: stdin ? nil : File.expand_path(path), base_dir: @files.dir, parent_lookup: lookup, chain: chain,
          import_lookup: @catalog.import_lookup(project, file_layer: "global"))
        found = @catalog.locate(id, project: project)
        written = @files.add(id, text, dry_run: dry_run)
        note = if found&.first == "project"
          "; the project definition at #{found.last} hides it in #{project}"
        elsif found&.first&.start_with?("source:", "bundle:")
          "; it shadows the #{found.first} definition at #{found.last}"
        elsif found&.first == "builtin"
          "; it shadows the preset of the same id"
        end
        message = "#{dry_run ? "Would add" : "Added"} workflow #{id} at #{written["path"]}#{note}."
        @output.puts message
        {"workspace" => nil, "outcome" => dry_run ? "dry_run" : "added", "reason" => nil, "message" => message, "workflow" => id}.merge(written).merge(extended_by(id))
      end

      # Replaces a user's definition file when it is still the one the caller read. The new
      # text gets the checks `add` runs (a relative `prompt_file:` from the workflows directory);
      # the current file is only hashed, so a broken one can be replaced.
      #
      # @param id [String] the workflow's id
      # @param path [String] a file, or "-" for stdin
      # @param if_sha256 [String] the sha256 of the file's raw bytes, from `show ID --source --json` or `show --json`
      # @param dry_run [Boolean] run every check and write no definition
      # @param project [String, nil] the project the caller is in (see {Workspace::WorkflowProject}); definitions stay in the user's config and these write only its workflows directory
      # @return [Hash{String=>Object}] the action row: outcome "updated" or "dry_run", with "workflow", "path" and "sha256"
      # @raise [Workspace::UsageError] when PATH can't be read
      # @raise [Workspace::Error] code `invalid_workflow`, `unknown_workflow`, `builtin_workflow`, `stale_workflow`
      def update(id:, path:, if_sha256:, dry_run: false, project: nil)
        @files.path(id)
        stdin = path == "-"
        text = read_text(path, stdin)
        lookup, chain = draft_lookup(id, text, project)
        WorkflowDefinition.parse(text, id: id, source: stdin ? "stdin" : "file", path: stdin ? nil : File.expand_path(path), base_dir: @files.dir, parent_lookup: lookup, chain: chain,
          import_lookup: @catalog.import_lookup(project, file_layer: "global"))
        written = @files.update(id, text, if_sha256: if_sha256, dry_run: dry_run, project: project)
        hidden = @catalog.locate(id, project: project)
        note = "; the project definition at #{hidden.last} hides it in #{project}" if hidden&.first == "project"
        message = "#{dry_run ? "Would update" : "Updated"} workflow #{id} at #{written["path"]}#{note}."
        @output.puts message
        {"workspace" => nil, "outcome" => dry_run ? "dry_run" : "updated", "reason" => nil, "message" => message, "workflow" => id}.merge(written).merge(extended_by(id))
      end

      # Fetches the `workflows.sources` entries, checks every definition in each against the
      # lookup a run will use, and caches the GitHub ones under the state directory (a local
      # source is checked in place and never copied). A source with one invalid file is
      # refused whole and its cache keeps the version it had; the others still install.
      # Re-running updates: it reports what is new, changed or gone since the cached version.
      # Writes nothing to the user's workflows directory. To drop a source, unset it from
      # `workflows.sources` and delete its cache directory (the report prints the hint).
      #
      # @param source [Integer, nil] the 1-based position in `workflows.sources` of the one source to install; nil installs all
      # @return [Hash{String=>Object}] the action row: outcome "installed", "unchanged" or "failed" (a source was refused),
      #   with "sources" (a row each) and "warnings"
      # @raise [Workspace::UsageError] when +source+ is not a position in the list
      # @raise [Workspace::Error] code `workflow_source_invalid`, `workflow_source_local_missing`, `workflow_source_gh_missing`, `workflow_source_failed`
      def install(source: nil)
        raise Workspace::Error, "workflow install is not available: no source installer was wired" unless @source_installer
        result = @source_installer.install(only: source)
        rows = result["sources"]
        outcome = if result["failed"]
          "failed"
        elsif rows.any? { |row| row["outcome"] == "installed" }
          "installed"
        else
          "unchanged"
        end
        if rows.empty?
          message = "No workflows.sources are set; add one with `workspace config add workflows.sources ENTRY`."
          @output.puts message
        else
          rows.each { |row| print_install_row(row) }
          cached = rows.reject { |row| row["kind"] == "local" }.map { |row| row["path"] }
          @output.puts "To stop using a source, remove it from workflows.sources (`workspace config remove workflows.sources ENTRY`) and delete #{cached.map { |each| TerminalText.escape(each) }.join(", ")}." if cached.any?
          message = "#{rows.count { |row| row["outcome"] != "refused" }} of #{rows.size} workflow sources installed."
        end
        result["warnings"].each { |warning| @error_output.puts "warning: #{TerminalText.escape(warning["message"])}" }
        {"workspace" => nil, "outcome" => outcome, "reason" => nil, "message" => message, "sources" => rows, "warnings" => result["warnings"]}
      end

      # Deletes every workflow installed from the `workflows.sources` entries (a GitHub
      # source's cache directory), leaving the presets and the user's own files in place. A
      # local source is only reported: it is read where it is, so there is nothing to
      # remove. The entries stay listed in `workflows.sources`; the report says how to drop
      # them too. Without +yes+ (and not a dry run) it asks first; "y" confirms.
      #
      # @param yes [Boolean] skip the prompt
      # @param dry_run [Boolean] report and delete nothing; needs no +yes+
      # @param json [Boolean]
      # @return [Hash{String=>Object}, nil] the action row: outcome "uninstalled",
      #   "dry_run", "unchanged" or "failed" (the config can't be read, or a cache directory
      #   could not be deleted; the reason names it), with "sources" (a row each); nil when the
      #   prompt was declined
      def uninstall(yes: false, dry_run: false, json: false)
        unless yes || dry_run
          answer = Prompt.ask(@input, @output, "Uninstall every workflow installed from workflows.sources? [y/N] ", retry_flags: ["--yes"], destructive: true)
          unless answer.to_s.strip.casecmp?("y")
            @output.puts "Cancelled."
            return nil
          end
        end
        result = @source_installer.uninstall(dry_run: dry_run)
        rows = result["sources"]
        removed = result["removed"]
        effective = dry_run ? rows.count { |row| row["outcome"] == "dry_run" } : removed
        outcome = if result["unreadable"] || rows.any? { |row| row["outcome"] == "failed" }
          "failed"
        elsif dry_run
          "dry_run"
        elsif removed.zero?
          "unchanged"
        else
          "uninstalled"
        end
        caches = rows.count { |row| row["kind"] == "github" }
        stuck = rows.count { |row| row["outcome"] == "failed" }
        message = if result["unreadable"]
          "workflows.sources can't be read, so nothing was removed; fix the list with `workspace config edit --scope global`."
        elsif rows.empty?
          "No workflows.sources are set; nothing is installed from a source."
        elsif stuck.positive?
          "#{stuck} of #{caches} source caches could not be removed; check the directory's permissions."
        elsif effective.positive?
          "#{dry_run ? "Would remove" : "Removed"} #{effective} of #{caches} source caches. The entries stay in workflows.sources; unset them with `workspace config unset workflows.sources`."
        else
          suffix = dry_run ? " (dry run)" : ""
          "Nothing to remove#{suffix}: no GitHub source has a cache."
        end
        @output.puts message
        rows.each do |row|
          note = {"local" => "read in place; nothing to remove", "absent" => "no cache", "invalid" => "not a usable source", "dry_run" => "would remove", "removed" => "removed", "failed" => "could not be removed"}.fetch(row["outcome"], row["outcome"])
          @output.puts "  source:#{row["index"]} #{TerminalText.escape(row["source"])}: #{note}"
        end
        reason = if result["unreadable"]
          "workflows_sources_unreadable"
        elsif stuck.positive?
          "cache_not_removed"
        end
        {"workspace" => nil, "outcome" => outcome, "reason" => reason, "message" => message, "sources" => rows}
      end

      # Refuses, before anyone is asked anything, an id that has no file of the user's.
      #
      # @param id [String]
      # @param project [String, nil] the project the caller is in
      # @return [void]
      # @raise [Workspace::Error] code `invalid_workflow`, `builtin_workflow`, `unknown_workflow`
      def check_removable(id:, project: nil)
        @files.ensure_present(id, project: project)
      end

      # Deletes a user's definition file. Without +yes+ (and not a dry run) it asks first,
      # before the file's lock is taken; "y" confirms, anything else answers nothing. A preset of
      # the same id is untouched and is in effect again, unless the project (+project+) has its own definition of the id.
      #
      # @param id [String] the workflow's id
      # @param yes [Boolean] skip the prompt
      # @param dry_run [Boolean] run every check and delete nothing; needs no +yes+
      # @param project [String, nil] the project the caller is in (see {Workspace::WorkflowProject}); definitions stay in the user's config and these write only its workflows directory
      # @return [Hash{String=>Object}, nil] the action row: outcome "removed" or "dry_run", with "workflow" and "path"; nil when the prompt was declined
      # @raise [Workspace::Error] code `invalid_workflow`, `unknown_workflow`, `builtin_workflow`, `confirmation_required` (input is off)
      def remove(id:, yes: false, dry_run: false, project: nil)
        check_removable(id: id, project: project)
        target = @files.path(id)
        affected = extended_by(id)
        unless yes || dry_run
          answer = Prompt.ask(@input, @output, "Remove workflow #{id} (#{target})? [y/N] ", retry_flags: ["--yes"], destructive: true)
          unless answer.to_s.strip.casecmp?("y")
            @output.puts "Cancelled."
            return nil
          end
        end
        removed = @files.remove(id, dry_run: dry_run, project: project)
        after = if removed["project_path"]
          "; the project definition at #{removed["project_path"]} stays in effect in #{project}"
        elsif removed["preset"]
          "; the preset of the same id is in effect again"
        end
        message = "#{dry_run ? "Would remove" : "Removed"} workflow #{id} at #{removed["path"]}#{after}."
        @output.puts message
        {"workspace" => nil, "outcome" => dry_run ? "dry_run" : "removed", "reason" => nil, "message" => message, "workflow" => id, "path" => removed["path"]}.merge(affected)
      end

      # Starts a run of a workflow in a workspace.
      #
      # @param id [String] the workflow
      # @param workspace [String]
      # @param worktree [String] the workspace's checkout
      # @param inputs [Hash{String=>String}]
      # @param pane [String, nil] the pane to run in (a pane id or `window.pane`); nil for the workspace's Claude pane
      # @param note [String, nil] added to every step's instructions
      # @param dry_run [Boolean] check everything and start nothing
      # @param project [String, nil] the project whose definitions are read first
      # @param caller_pane [String, nil] the pane this command runs in (`$TMUX_PANE`); a run for that pane is
      #   created and parked, so nothing is typed into the caller
      # @param fill_from_branch [Boolean] fill +task+ and +pr+ from the branch checked out at +worktree+ when not
      #   given; only the CLI's `workflow run` passes true, and only for a checkout it resolved
      # @param definition [Workspace::WorkflowDefinition, nil] a definition already resolved (for example loaded from a file);
      #   when given, +id+ names it and the catalog is not asked
      # @param file [String, nil] a definition file to run instead of an installed +id+; loaded through
      #   {Workspace::WorkflowCatalog#load_file}, and the definition's own id then names the run
      # @param find_pane [Boolean] false: a dry run with no +pane+ does not ask for the Claude pane
      #   (`workflow run --headless` finds or starts it itself)
      # @return [Hash{String=>Object}] the action row, with `inputs_from` (which inputs the branch filled);
      #   `outcome` is "parked" for a run parked from its own pane
      # @raise [Workspace::Error] see {Workspace::WorkflowEngine#preflight}
      def run(workspace:, worktree:, id: nil, inputs: {}, pane: nil, note: nil, dry_run: false, caller_pane: nil, project: nil, fill_from_branch: false, definition: nil, file: nil, find_pane: true)
        definition ||= file ? @catalog.load_file!(file, project: project) : @catalog.resolve(id, project: project)
        id ||= definition.to_h["id"]
        warn_sweep_missing(definition)
        filled, from = (fill_from_branch && @branch_inputs) ? @branch_inputs.call(definition, worktree, inputs) : [inputs, {}]
        if dry_run
          pane_id = if pane
            @panes.locate(workspace, pane)
          elsif find_pane
            @panes.default_pane(workspace, start_daemon: false)
          end
          checked = @engine.preflight(definition: definition, workspace: workspace, worktree: worktree, inputs: filled, pane: pane_id)
          line = "Would start #{id} in #{workspace} at step #{checked["step"]}" \
            "#{dry_run_pane_words(pane_id, find_pane)}." \
            "#{fill_sentence(filled, from)}"
          @output.puts line
          return {"workspace" => workspace, "outcome" => "dry_run", "reason" => nil, "message" => line, "workflow" => id,
                  "step" => checked["step"], "pane" => pane_id, "inputs" => checked["inputs"], "packs" => checked["packs"], "inputs_from" => from}
        end
        pane_id = pane ? @panes.locate(workspace, pane) : @panes.default_pane(workspace)
        if caller_in_pane?(workspace, caller_pane, pane_id) && @panes.parkable?(workspace, pane_id)
          created = @engine.start(definition: definition, workspace: workspace, worktree: worktree, inputs: filled, pane: pane_id, **acting, note: note, dispatch: false)
          return park_resume(WorkflowRun.from_h(created), from: nil, note: nil, pane: nil, target: pane_id, turn_over: nil).merge("inputs_from" => from)
        end
        row(@engine.start(definition: definition, workspace: workspace, worktree: worktree, inputs: filled, pane: pane_id, **acting, note: note), "started").merge("inputs_from" => from)
      end

      # Prints where runs stand: one run, or the runs of a scope.
      #
      # @param run [String, nil] a run id
      # @param scope [Workspace::StatusScope::Scope, nil] `:workspace` lists that workspace's
      #   runs still going, `:project` all of a project's runs, `:all` every run; nil is `:all`
      # @param json [Boolean]
      # @param hint [Boolean] when a workspace has no run going, say where finished runs are
      # @param table [Boolean] one row per run with its workspace's status and what exists, finished runs at every scope
      # @param going [Boolean] leave out finished runs, even those `since` would add
      # @param since [Integer, nil] seconds: also show runs that ended within this long ago, at every scope
      # @return [void]
      # @raise [Workspace::Error] code `unknown_run`
      def status(run: nil, scope: nil, json: false, hint: true, table: false, going: false, since: nil)
        cutoff = since && @clock.call - since
        return needs_me(scope, json) if scope&.kind == :needs_me
        result = if run
          @status.run(run)
        elsif scope&.kind == :workspace
          @status.runs(workspace: scope.workspace, all: table, going: going, since: cutoff)
        elsif scope&.kind == :project
          @status.in_project(scope.project, going: going, since: cutoff)
        else
          @status.runs(workspace: nil, all: true, going: going, since: cutoff)
        end
        return status_table(result, scope, run, json) if table
        return document("generated_at" => @clock.call.utc.iso8601, "runs" => result["runs"], "warnings" => result["warnings"]) if json
        @output.puts status_empty_text(scope, hint, going || since) if result["runs"].empty? && !run
        @output.puts status_header(result["runs"]) if !run && !result["runs"].empty?
        result["runs"].each { |each| describe(each) }
        result["warnings"].each { |warning| @output.puts "Warning: #{warning}" }
      end

      # Prints a run's history, oldest first, going or finished.
      #
      # With +follow+ it keeps reading from where the last read ended, printing each
      # event as it is appended, and returns once the run has finished (its state file
      # is in the archive) and its history is drained, after one last line. If moving the
      # finished run to the archive fails, it keeps waiting until a later change archives
      # it; Ctrl-C ends the wait. With +json+ each event is one JSON line.
      #
      # @param run [String] a run id
      # @param since [Integer] only events on lines after this line number
      # @param json [Boolean]
      # @param follow [Boolean] keep reading until the run finishes
      # @param max_polls [Integer, nil] stop following after this many reads (for tests)
      # @param types [Array<String>, nil] print only events of these types (follow_started, follow_ended and gap always print)
      # @param timeout [Numeric, nil] seconds; with +follow+, stop waiting after this long
      # @return [Hash] `exit_code`: 1 when a followed run ended cancelled, killed or failed, 75 when the timeout ended the wait, else 0
      # @raise [Workspace::Error] code `unknown_run`
      def events(run:, since: 0, json: false, follow: false, max_polls: nil, types: nil, timeout: nil)
        return follow_events(run, since, json, max_polls, types, timeout) if follow
        result = @store.events(run, since: since)
        shown = events_of_types(result["events"], types)
        if json
          document("run" => run, "events" => shown, "truncated" => result["truncated"], "next_since" => result["next_since"], "warnings" => result["warnings"])
          return {exit_code: 0}
        end
        @output.puts "No events#{" after line #{since}" if since.positive?} for #{run}." if shown.empty?
        shown.each { |event| @output.puts event_line(event) }
        @output.puts "More events follow: pass --since #{result["next_since"]}." if result["truncated"]
        result["warnings"].each { |warning| @output.puts "Warning: #{warning}" }
        {exit_code: 0}
      end

      # Prints the files a run keeps (each attempt's prompt and check log, each
      # step's `produces` entries) and whether each exists. Reads file metadata
      # only; a symlink is reported as a link and never followed.
      #
      # @param run [String] a run id
      # @param json [Boolean]
      # @return [void]
      # @raise [Workspace::Error] code `unknown_run`
      def files(run:, json: false)
        record = @store.run(run)
        rows = @run_files.list(record)
        return document("run" => run, "artifacts_dir" => @run_files.artifacts_dir(record), "files" => rows) if json
        @output.puts "No files recorded for #{run}." if rows.empty?
        rows.each do |file|
          state = if file["link"]
            "link"
          else
            (file["exists"] ? "#{file["bytes"]} bytes" : "missing")
          end
          @output.puts [file["kind"].ljust(9), file["step"], file["attempt"] ? "attempt #{file["attempt"]}" : "-", state, file["path"]].join("  ")
        end
      end

      # Prints the attempts a run recorded, going or finished, oldest first. Reads the
      # run file and writes nothing; a key an old run never recorded is `null`.
      #
      # @param run [String] a run id
      # @param step [String, nil] only this step's attempts
      # @param json [Boolean]
      # @return [void]
      # @raise [Workspace::Error] code `unknown_run`, or `unknown_step` for a +step+ the run doesn't have
      def attempts(run:, step: nil, json: false)
        raise Workspace::Error, "workflow attempts is not available: no attempts reader was wired" unless @attempts
        result = @attempts.read(@store.run(run), step: step)
        return document("run" => run, "attempts" => result["attempts"], "unowned_reasons" => result["unowned_reasons"]) if json
        @output.puts "No attempts recorded for #{run}#{" step #{TerminalText.escape(step)}" if step}." if result["attempts"].empty?
        unless result["attempts"].empty?
          reviewed = result["attempts"].any? { |each| each["review"] }
          table = [%w[STEP ATTEMPT OUTCOME CODE HEAD DURATION TOKENS] + (reviewed ? %w[REVIEW] : [])] +
            result["attempts"].map { |each| attempt_cells(each) + (reviewed ? [TerminalText.escape(each["review"] || "-")] : []) }
          widths = table.transpose.map { |column| column.map(&:length).max }
          table.each_with_index do |cells, index|
            @output.puts cells.each_with_index.map { |cell, at| cell.ljust(widths[at]) }.join("  ").rstrip
            reported = (index > 0) && WorkflowReportedStatus.words(result["attempts"][index - 1]["status_report"])
            @output.puts "  reported: #{TerminalText.escape(reported)}" if reported
            refusal = (index > 0) && result["attempts"][index - 1]["refusal"]
            @output.puts "  refused: #{refusal_text(refusal)}" if refusal
          end
        end
        result["unowned_reasons"].each do |reason|
          @output.puts "Reason outside any attempt: #{[reason["step"], reason["code"], reason["since"], reason["until"] || "now"].map { |each| TerminalText.escape(each) }.join("  ")}"
        end
      end

      # Prints the trace of one run: its events as transition rows, the waits between them and the totals (see
      # {Workspace::WorkflowTrace}). Reads the run, its whole history and the downtime record, and writes nothing.
      #
      # @param run [String] a run id
      # @param json [Boolean] the document: `run`, `trace_id`, `transitions`, `spans`, `totals`, `warnings`
      # @param table [Boolean] one grid row per transition row
      # @return [void]
      # @raise [Workspace::Error] code `unknown_run`
      def trace(run:, json: false, table: false)
        raise Workspace::Error, "workflow trace is not available: no trace reader was wired" unless @trace
        stored = @store.run(run).to_h
        events, warnings = trace_events(run)
        pruned_at = @store.evidence_pruned_at(run)
        if pruned_at
          warnings << {code: "evidence_pruned", message: "The run's evidence was pruned at #{pruned_at}; workflows.archive.keep_evidence sets how many runs keep theirs. The trace reads only the run and its events, so nothing is missing from it."}
        end
        now = @clock.call
        stops = @downtime ? @downtime.spans(now) : []
        result = @trace.read(stored, events, now: now, event_errors: @store.event_errors(run), stops: stops, warnings: warnings)
        if json
          return document("run" => run, "trace_id" => result[:trace_id], "transitions" => result[:transitions], "spans" => result[:spans],
            "totals" => result[:totals], "warnings" => result[:warnings])
        end
        if table
          print_grid(WorkflowTrace::TABLE_HEADER, WorkflowTrace.table_rows(result))
        else
          @output.puts TerminalText.escape("Run #{stored["id"] || run}  workflow #{stored["workflow"] || "-"}  state #{stored["state"] || "-"}  (times are UTC)")
          WorkflowTrace.text_lines(result).each { |line| @output.puts TerminalText.escape(line) }
        end
        result[:warnings].each { |warning| @output.puts TerminalText.escape("Warning: #{warning[:message]}") }
      end

      STATS_HEADER = %w[STEP ATTEMPTS PASSED FAILED MEDIAN RESUMES TOKENS/RUN].freeze

      # Prints how each step of a workflow went across its runs, going and finished (see {Workspace::WorkflowStats}
      # for what every figure means). Reads the run files and their histories and writes nothing.
      #
      # @param workflow [String] a definition id; it need not exist now, only the runs matter
      # @param last [Numeric, nil] only runs started in the last this many seconds
      # @param last_text [String, nil] the `--last` text, to say the window back
      # @param scope [Workspace::StatusScope::Scope, nil] narrows to one workspace or project; nil is every workspace
      #   (and the definition is looked up with no project)
      # @param json [Boolean]
      # @return [Hash] `exit_code` 3 when a run file could not be read (the figures are then incomplete), else 0
      def stats(workflow:, last: nil, last_text: nil, scope: nil, json: false)
        raise Workspace::Error, "workflow stats is not available: no stats reader was wired" unless @stats
        include = scope_filter(scope)
        result = @stats.read(workflow: workflow, last: last, include: include)
        partial = result["unreadable"].positive?
        definition = current_definition(workflow, scope)
        if json
          document("workflow" => workflow, "status" => partial ? "partial" : "ok", "last" => last_text,
            "since" => last && (@clock.call - last).utc.iso8601, "workspace" => scope&.workspace, "project" => scope&.project&.name,
            "definition" => definition, "runs" => result["runs"], "unreadable" => result["unreadable"], "undated" => result["undated"],
            "unattributed_resumes" => result["unattributed_resumes"], "steps" => result["steps"])
        else
          print_stats(workflow, last_text, result)
          @output.puts "The definition now in effect is a project definition (#{TerminalText.escape(definition["path"])})." if definition && definition["source"] == "project"
        end
        {exit_code: partial ? 3 : 0}
      end

      INSIGHTS_STORE_NOTE = "The store as a whole keeps only the newest finished runs (`workflows.archive.keep_runs`), so older ones are gone."

      # Prints what recurs across a workflow's newest runs: steps that retry or resume, reviewer rejections that
      # recur, failures, holds and the effect of definition or pack changes (see {Workspace::WorkflowInsights}).
      # Prints counts, run ids, step ids, reviewer names and codes only, never a reviewer's or an agent's own words.
      # Reads the run files and writes nothing.
      #
      # @param workflow [String] a definition id; it need not exist now
      # @param runs [Integer] how many of the newest runs to read
      # @param last [Numeric, nil] only runs started in the last this many seconds
      # @param last_text [String, nil] the `--last` text
      # @param scope [Workspace::StatusScope::Scope, nil] narrows to one workspace or project
      # @param json [Boolean]
      # @return [Hash] `exit_code` 3 when a run file could not be read (the figures are then incomplete), else 0
      def insights(workflow:, runs:, last: nil, last_text: nil, scope: nil, json: false)
        raise Workspace::Error, "workflow insights is not available: no insights reader was wired" unless @insights
        result = @insights.read(workflow: workflow, runs: runs, last: last, include: scope_filter(scope))
        partial = result["unreadable"].positive?
        if json
          document("workflow" => workflow, "status" => partial ? "partial" : "ok", "runs" => result["runs"], "last" => last_text,
            "since" => last && (@clock.call - last).utc.iso8601, "workspace" => scope&.workspace, "project" => scope&.project&.name,
            **result.except("runs"), "next_actions" => insights_actions(workflow, result, last_text, scope))
        else
          print_insights(workflow, last_text, scope, result)
        end
        {exit_code: partial ? 3 : 0}
      end

      COMPARE_HEADER = %w[SHA RUNS PASS-1ST RESUMES/RUN].freeze

      # Prints the runs of a workflow in groups by definition or pack text, side by side (see
      # {Workspace::WorkflowCompare} for what a run counts under and what PASS-1ST means), and always the
      # warning that this shows a direction and proves nothing. Reads the run files and writes nothing.
      #
      # @param workflow [String] a definition id; it need not exist now
      # @param by [String] "definition" or "pack:NAME"
      # @param last [Numeric, nil] only runs started in the last this many seconds
      # @param last_text [String, nil] the `--last` text
      # @param scope [Workspace::StatusScope::Scope, nil] narrows to one workspace or project
      # @param json [Boolean]
      # @return [Hash] `exit_code` 3 when a run file could not be read, else 0
      # @raise [Workspace::UsageError] for a `by` that is not `definition` or `pack:NAME`
      def compare(workflow:, by: "definition", last: nil, last_text: nil, scope: nil, json: false)
        raise Workspace::Error, "workflow compare is not available: no compare reader was wired" unless @compare
        result = @compare.read(workflow: workflow, by: by, last: last, include: scope_filter(scope))
        partial = result["unreadable"].positive?
        if json
          document("workflow" => workflow, "status" => partial ? "partial" : "ok", "last" => last_text,
            "since" => last && (@clock.call - last).utc.iso8601, "workspace" => scope&.workspace, "project" => scope&.project&.name,
            **result)
        else
          print_compare(workflow, last_text, result)
        end
        {exit_code: partial ? 3 : 0}
      end

      # Checks the evidence copies a run kept against the hashes recorded for them, going or
      # finished. Reads the run file and the evidence directory and writes nothing.
      #
      # @param run [String] a run id
      # @param step [String, nil] only this step's attempts
      # @param json [Boolean]
      # @return [Hash] `exit_code`: 0 when no copy mismatched, 1 when one is changed, missing or replaced
      # @raise [Workspace::Error] code `unknown_run`, or `unknown_step` for a +step+ the run doesn't have
      def audit(run:, step: nil, json: false)
        raise Workspace::Error, "workflow audit is not available: no audit reader was wired" unless @audit
        result = @audit.read(@store.run(run).to_h, step: step, evidence_pruned_at: @store.evidence_pruned_at(run))
        event_errors = @store.event_errors(run)
        if json
          document("run" => run, "step" => step, "clean" => result["clean"], "counts" => result["counts"], "directory" => result["directory"],
            "evidence_pruned_at" => result["evidence_pruned_at"], "files" => result["files"], "without_evidence" => result["without_evidence"], "event_errors" => {"count" => event_errors.size, "entries" => event_errors}, "next_actions" => audit_next_actions(run, result))
        else
          print_audit(run, step, result, event_errors)
        end
        {exit_code: result["clean"] ? 0 : 1}
      end

      # `workflow learn backfill`: gives every archived run that has none a line in the runs summary file, and
      # deletes nothing. Prints the counts, or one JSON document.
      #
      # @param json [Boolean]
      # @return [Hash{Symbol=>Object}] `exit_code` (3 when a run could not be summarised), `status` (`ok` or `partial`),
      #   `added`, `present`, `unreadable`, `failed`, `unsummarised` (run ids) and `path`
      # @raise [Workspace::Error] when the summary file can't be written
      def backfill_summaries(json: false)
        raise Workspace::Error, "workflow learn backfill is not available: no archive keeper was wired" unless @archive_keeper
        counts = @archive_keeper.backfill
        path = @archive_keeper.summary_path
        partial = counts[:unreadable].positive? || counts[:failed].positive?
        status = partial ? "partial" : "ok"
        if json
          document({"status" => status}.merge(counts.transform_keys(&:to_s)).merge("path" => path))
        else
          print_backfill(counts, path)
        end
        {exit_code: partial ? 3 : 0, status: status, path: path, **counts}
      end

      # One pass over the runs still going (see {Workspace::WorkflowSweep}): records the ones whose pane or
      # agent is gone, starts a workspace's agent daemon that is not running, decides a step whose agent ended
      # its turn unseen, and applies `on_timeout` to a step past its `timeout`. Prints a line for each run it
      # acted on or noted. Needs no agent daemon, and leaves a run alone when this process runs in its pane.
      #
      # @param run [String, nil] only this run
      # @param name [String, nil] only this workspace's runs
      # @param dry_run [Boolean] say what would be done and do nothing
      # @param json [Boolean] the caller prints the action document, so no count line is written
      # @param caller_pane [String, nil] the pane this command runs in (`$TMUX_PANE`)
      # @param budget_only [Boolean] look only at token budgets with `action: interrupt` ({WorkflowSweep#call})
      # @param scheduled [Boolean] the launchd entry's pass: leave a run whose workspace's agent daemon is running to it ({WorkflowSweep#call})
      # @return [Hash{Symbol=>Object}] `exit_code` (1 when a result is `failed`: the action document turns that into 3 or 1),
      #   `results` (the rows) and, for a dry run, `status`
      # @raise [Workspace::Error] code `unknown_run`
      def sweep(run: nil, name: nil, dry_run: false, json: false, caller_pane: nil, budget_only: false, scheduled: false)
        raise Workspace::Error, "workflow sweep is not available: no sweep was wired" unless @sweep
        allow = lambda do |stored|
          refuse_caller!(WorkflowRun.from_h(stored), caller_pane, "workflow sweep", "A run is moved by a person or the sweep, not by its own agent")
          nil
        rescue Workspace::Error => e
          raise unless e.code == "bound_pane"
          e.message.lines.first.to_s.strip
        end
        rows = @sweep.call(run: run, workspace: name, dry_run: dry_run, allow: allow, budget_only: budget_only, scheduled: scheduled)
        print_sweep(rows, summary: !json, budget_only: budget_only)
        extra = json ? {"next_actions" => @sweep_actions.call(rows, run: run, name: name)} : {}
        extra["budget_only"] = true if json && budget_only
        {exit_code: ((rows.any? { |each| each["outcome"] == "failed" }) ? 1 : 0), results: rows, status: (dry_run ? "dry_run" : nil), extra: extra}
      end

      # `workflow recover`: after a reboot, restores the workspaces that have going runs and restarts or wakes those
      # runs (see {Workspace::WorkflowRecover}). Prints a line for each run.
      #
      # @param dry_run [Boolean] say what would be done and do nothing
      # @yieldparam missing [Array<String>] workspaces with no tmux session, to launch
      # @yieldreturn [Hash{String=>String}] workspace => why it could not be launched
      # @return [Hash{Symbol=>Object}] `exit_code` (0, 3 or 1), `results`, `status` and `extra`
      # @raise [Workspace::Error] when no recover was wired
      def recover(dry_run: false, &launch)
        raise Workspace::Error, "workflow recover is not available: no recover was wired" unless @recover
        outcome = @recover.call(dry_run: dry_run, &launch)
        print_recover(outcome[:results], dry_run: dry_run)
        outcome
      end

      # `workflow sweep --install`, `--uninstall` or `--installed`: the opt-in launchd
      # entry that runs the sweep every five minutes. Changes nothing unless asked.
      # A running agent daemon also runs the sweep for its own workspace every five minutes.
      #
      # @param action [Symbol] `:install`, `:uninstall` or `:status`
      # @param dry_run [Boolean] say what would be done and change nothing
      # @return [Hash] the outcome for `run_action`: `exit_code` and `results` (one row)
      # @raise [Workspace::Error] see {Workspace::SweepSchedule}
      def schedule(action, dry_run: false)
        raise Workspace::Error, "workflow sweep --install is not available: no schedule was wired" unless @schedule
        row = case action
        when :install then @schedule.install(dry_run: dry_run)
        when :uninstall then @schedule.uninstall(dry_run: dry_run)
        else @schedule.status
        end
        @output.puts row["message"]
        {exit_code: 0, results: [row], status: ((row["outcome"] == "dry_run") ? "dry_run" : nil)}
      end

      # Gets a run going again. Everything the engine would refuse is refused
      # first; only then is a daemon started or a pane picked.
      #
      # @param run [String] a run id
      # @param from [String, nil] start again at this step
      # @param note [String, nil] added to the next attempt's instructions
      # @param pane [String, nil] move the run to this pane of its workspace
      # @param extra_attempts [Integer, nil] add this to the run's attempt allowance
      # @param extra_tokens [Integer, nil] add this to the run's token budget (see {Workspace::WorkflowEngine#resume})
      # @param extra_seconds [Integer, nil] add this many seconds to the run's timeout
      # @param extra_rounds [Integer, nil] add this to the review rounds the step may spend (its `review.max_rounds`)
      # @param caller_pane [String, nil] the pane this command runs in (`$TMUX_PANE`)
      # @param accept_guard [Boolean] accept the guard stop the run waits on: the checkout as it is now becomes the
      #   run's base, and the step passes once its other checks do (see {Workspace::WorkflowDecisions#resume}); needs +note+
      # @param guard_retry [Boolean] with +accept_guard+, run the stopped step again instead of passing it
      # @param restart_step [Boolean] close the step's interrupted attempt and start it again in a fresh conversation (see
      #   {Workspace::WorkflowDecisions#resume}); refused from the run's own pane, and with a pane from {Workspace::WorkflowPanes#restart_target}
      # @return [Hash{String=>Object}] the action row, with `hint` when a plain resume could have been a restart; `outcome` is "unchanged" when an agent
      #   is working on the step or its check is still running
      # @raise [Workspace::Error] code `bound_pane` for `--from` at a waiting gate, or `--accept-guard`, from a pane
      #   bound to a run (and `--accept-guard` from a process under the run's own pane), or see {Workspace::WorkflowEngine#resume}
      def resume(run:, from: nil, note: nil, pane: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, caller_pane: nil,
        accept_guard: false, guard_retry: false, restart_step: false)
        stored = @store.run(run)
        pane_id = nil
        turn_over = nil
        bound_fact = nil
        hint = nil
        unless WorkflowRunStore::TERMINAL_STATES.include?(stored.state)
          state = stored.steps.fetch(stored.current)
          refuse_bound_pane!(caller_pane, "workflow resume --from") if from && state.gate_waiting?
          refuse_caller!(stored, caller_pane, "workflow resume --accept-guard", "A guard stop is accepted by a person") if accept_guard
          refuse_caller!(stored, caller_pane, "workspace workflow resume #{stored.id} --restart-step", "A step is restarted by a person, from another pane") if restart_step
          refuse_caller!(stored, caller_pane, "workflow resume", "A guarded or checked step is resumed by a person") if from.nil? && !accept_guard && !restart_step && checked_step?(stored, caller_step(caller_pane))
          @engine.refuse_resume(stored.to_h, from: from, note: note, accept_guard: accept_guard, guard_retry: guard_retry)
          if restart_step
            target = @panes.restart_target(stored.workspace, stored.id, bound: @panes.pane_of(run) || stored.pane, named: (@panes.locate(stored.workspace, pane) if pane), caller: caller_pane)
            pane_id = target["pane"]
            bound_fact = target["bound"]
          else
            pane_id = resume_pane(stored, pane)
          end
          hint = restart_hint(stored) if from.nil? && !accept_guard && !restart_step && restart_hint?(stored)
          if !restart_step && pane_id.nil? && from.nil? && state.state == "running" && stored.reason_for(stored.current).nil? &&
              @panes.idle?(stored.workspace, @panes.pane_of(run) || stored.pane)
            turn_over = {"step" => stored.current, "attempt" => state.last_attempt&.n}
          end
        end
        target = pane_id || @panes.pane_of(run) || stored.pane
        # A round is delivered to the review pane, so a resume of it types nothing into the caller's pane and needs no park.
        reviewing = from.nil? && stored.current_step&.state == "reviewing"
        # An accepted guard stop is never parked: it is refused from the run's own pane above.
        if !accept_guard && !restart_step && !WorkflowRunStore::TERMINAL_STATES.include?(stored.state) && !reviewing && caller_in_pane?(stored.workspace, caller_pane, target) &&
            @panes.parkable?(stored.workspace, target)
          return park_resume(stored, from: from, note: note, pane: pane_id, target: target, turn_over: turn_over, extra_attempts: extra_attempts, extra_tokens: extra_tokens, extra_seconds: extra_seconds, extra_rounds: extra_rounds)
        end
        resumed = @engine.resume(run, **acting, from: from, note: note, pane: pane_id, turn_over: turn_over, extra_attempts: extra_attempts, extra_tokens: extra_tokens, extra_seconds: extra_seconds, extra_rounds: extra_rounds,
          accept_guard: accept_guard, guard_retry: guard_retry, caller_pane: caller_pane, **(restart_step ? {restart_step: true, bound: bound_fact} : {}))
        result = row(resumed, resumed["unchanged"] ? "unchanged" : "resumed", message: resumed["unchanged"] && "Nothing was done: #{resumed["unchanged"]}.", waits: true)
        return result unless hint
        Warn.puts(@error_output, hint)
        result.merge("hint" => hint)
      end

      # @param run [String] a run id
      # @param reason [String, nil] why the run is cancelled; an agent caller must give one
      # @return [Hash{String=>Object}] the action row
      # @raise [Workspace::UsageError] an agent caller gave no reason
      # @raise [Workspace::Error] code `unknown_run` or `run_not_active`
      def cancel(run:, reason: nil)
        if reason.nil? && acting[:actor] == "agent"
          raise Workspace::UsageError, "workflow cancel from an agent needs --reason TEXT: say why the run is cancelled, e.g. workspace workflow cancel #{run} --reason \"the plan changed\""
        end
        row(@engine.cancel(run, **acting, reason: reason), "cancelled")
      end

      # Stops a run from starting anything new until {#unpause}.
      #
      # @param run [String] a run id
      # @param interrupt [Boolean] also press the agent's interrupt keys in the run's pane while it works
      # @param reason [String, nil] why, shown with the pause
      # @param caller_pane [String, nil] the pane this command runs in (`$TMUX_PANE`)
      # @return [Hash{String=>Object}] the action row, with `interrupted` (true when the keys were pressed) and, when
      #   the press was tried and failed, `warning`
      # @raise [Workspace::Error] code `already_paused`, `unknown_run` or `run_not_active`; `bound_pane` for
      #   `--interrupt` from a pane bound to a run or a process under the run's own pane
      def pause(run:, interrupt: false, reason: nil, caller_pane: nil)
        refuse_pause_caller!(run, caller_pane, "workflow pause --interrupt", "An agent is interrupted by a person") if interrupt
        paused = @engine.pause(run, **acting, text: reason, interrupt: interrupt)
        warning = paused["interrupt_warning"]
        extra = {"interrupted" => paused["interrupted"] == true}
        extra["warning"] = warning if warning
        row(paused.except("interrupt_warning"), "paused", message: pause_message(run, paused["interrupted"], interrupt, reason, warning)).merge(extra)
      end

      # Ends a pause and does what it held.
      #
      # @param run [String] a run id
      # @param caller_pane [String, nil] the pane this command runs in (`$TMUX_PANE`)
      # @return [Hash{String=>Object}] the action row, with `unpaused` (`action`, `held`, and `continued` or `warning` when they apply)
      # @raise [Workspace::Error] code `not_paused`, `unknown_run` or `run_not_active`; `bound_pane` from a pane bound
      #   to a run or a process under the run's own pane, so an agent doesn't lift a person's hold
      def unpause(run:, caller_pane: nil)
        refuse_pause_caller!(run, caller_pane, "workflow unpause", "A pause is lifted by a person")
        unpaused = @engine.unpause(run, **acting)
        row(unpaused, "unpaused", message: unpause_message(unpaused["unpaused"])).merge("unpaused" => unpaused["unpaused"])
      end

      UNPAUSE_ACTIONS = {
        "dispatch" => "Started the step that was held.",
        "round" => "Started the review round that was held.",
        "rerun" => "Ran the review round again, as it was held.",
        "deliver" => "Typed the held line again.",
        "continue" => "Typed a line telling the agent to continue.",
        "continue_pending" => "A line telling the agent to continue will be typed once its pane is idle.",
        "pane_gone" => "The run's pane is gone.",
        "evaluate" => "Looked at the turn that ended while paused.",
        "none" => "Nothing was held; the run goes on as before."
      }.freeze
      private_constant :UNPAUSE_ACTIONS

      # Passes a gate. Refused from a pane a run is bound to, and from a
      # process under the run's own pane, so an agent can't pass its own gate.
      #
      # @param run [String] a run id
      # @param note [String, nil] added to the next step's instructions
      # @param step [String, nil] the gated step the caller saw
      # @param attempt [Integer, nil] that step's attempt the caller saw
      # @param note_sha256 [String, nil] the sha256 of the gate's note the caller read
      # @param caller_pane [String, nil] the pane this command runs in (`$TMUX_PANE`)
      # @return [Hash{String=>Object}] the action row
      # @raise [Workspace::Error] code `bound_pane`, or see {Workspace::WorkflowEngine#approve}
      def approve(run:, note: nil, step: nil, attempt: nil, note_sha256: nil, caller_pane: nil)
        guard = ->(stored) { refuse_caller!(WorkflowRun.from_h(stored), caller_pane, "workflow approve") }
        row(@engine.approve(run, **acting, note: note, step: step, attempt: attempt, note_sha256: note_sha256, guard: guard), "approved")
      end

      # Turns a gate down, refused where {#approve} is.
      #
      # @param run [String] a run id
      # @param note [String] why
      # @param to [String, nil] the step to run again
      # @param step [String, nil] the gated step the caller saw
      # @param attempt [Integer, nil] that step's attempt the caller saw
      # @param extra_attempts [Integer, nil] add this to the run's attempt allowance
      # @param extra_tokens [Integer, nil] add this to the run's token budget
      # @param extra_seconds [Integer, nil] add this many seconds to the run's timeout
      # @param caller_pane [String, nil] the pane this command runs in (`$TMUX_PANE`)
      # @return [Hash{String=>Object}] the action row
      # @raise [Workspace::Error] code `bound_pane`, or see {Workspace::WorkflowEngine#reject}
      def reject(run:, note:, to: nil, step: nil, attempt: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, caller_pane: nil)
        guard = ->(stored) { refuse_caller!(WorkflowRun.from_h(stored), caller_pane, "workflow reject") }
        row(@engine.reject(run, **acting, note: note, to: to, step: step, attempt: attempt, guard: guard, extra_attempts: extra_attempts, extra_tokens: extra_tokens, extra_seconds: extra_seconds), "rejected")
      end

      # What the agent daemon runs when a turn ends in a bound pane, and on
      # its timer for a run nothing else would wake. A parked resume is looked at
      # here, by either: it is carried out once the turn in its pane is proven over,
      # and ended when the pane or its agent is gone or its time is up. On the timer's
      # look, a run whose infra retry is due goes to {WorkflowInfraRetry#call} instead of
      # the engine's tick. Prints nothing.
      #
      # @param run [String] a run id
      # @param turn_ended [Boolean] a turn ended; false is the timer's look
      # @param pane [String, nil] the pane the turn ended in
      # @param turn_started [Time, nil] when the turn that ended began, when the daemon knows
      # @param stopped_at [Time, nil] when the daemon saw the turn end
      # @param background [Array<Hash>, nil] the tasks (`"id"`, `"type"`) the Stop listed as still going
      # @param transcript_path [String, nil] the agent's transcript, for the status line its last message ends with
      # @param caller_pane [String, nil] the pane this command runs in (`$TMUX_PANE`)
      # @param step [String, nil] the step the pane was bound for (a fan_out sibling's); the engine decides that step
      # @return [void]
      # @raise [Workspace::Error] code `bound_pane` for a step with a guard or a status check, from a pane
      #   bound to the run or a process under it
      def advance(run:, turn_ended: false, pane: nil, turn_started: nil, stopped_at: nil, background: nil, transcript_path: nil, caller_pane: nil, step: nil, group: nil)
        stored = begin
          @store.run(run)
        rescue Workspace::Error
          nil
        end
        # The agent daemon runs this as a process of its own. Run from the agent's pane, it would let
        # the agent decide its own step, with a fake `git` first on PATH for the guard.
        if stored && checked_step?(stored, step)
          refuse_caller!(stored, caller_pane, "workflow advance", "A guarded or checked step is decided by the agent daemon")
        end
        return release_parked(stored, caller_pane) if stored&.parked
        # A due infra retry splits a pane and restarts the agent, outside the run lock that tick holds.
        if !turn_ended && infra_retry_due?(stored)
          @infra_retry.call(stored)
          return nil
        end
        if turn_ended
          @engine.turn_ended(run, actor: "daemon", pane: pane, turn_started: turn_started, stopped_at: stopped_at, background: background || [], transcript_path: transcript_path, **step_kwarg(step), **(group ? {group: group} : {}))
        else
          @engine.tick(run, actor: "daemon")
        end
        nil
      end

      # The agent's own report on its step (`step done`).
      #
      # @param pane [String, nil] the pane the agent runs in (`$TMUX_PANE`)
      # @param run_id [String, nil] the run to report on, instead of the pane's binding; for a process
      #   with no `$TMUX_PANE` (a subagent or background run)
      # @param cwd [String, nil] the working directory, for the run a checkout fallback resolves when
      #   the pane binding is missing (see {#report_run!})
      # @param status [String] "pass" or "fail", or "done", "running", "needs_input" or "stuck" (stored as the step's stated status)
      # @param summary [String, nil]
      # @param code [String, nil] a word for why, matching {WorkflowDefinition::CODE_PATTERN} (`usage` otherwise)
      # @param step [String, nil] the fan_out sibling to report on, when this pane is bound to its group; nil
      #   reports the pane's own bound step
      # @return [Hash{String=>Object}] the action row
      # @raise [Workspace::Error] code `not_bound` outside a run's pane with no resolvable run, `review_pane_bound` in a review pane, `step_not_running`
      def step_done(pane:, run_id: nil, cwd: nil, status: "pass", summary: nil, code: nil, step: nil)
        raise UsageError, "--status must be one of #{REPORT_STATUSES.join(", ")}, got #{status.to_s[0, 40].inspect}." unless REPORT_STATUSES.include?(status)
        raise UsageError, "--code applies to pass/fail reports, not to --status #{status}." if code && WorkflowReportedStatus::STATES.include?(status)
        raise UsageError, "--code must be a lowercase word that starts with a letter, then letters, digits and underscores (at most 40), got #{code.to_s[0, 60].inspect}." unless code.nil? || WorkflowDefinition::CODE_PATTERN.match?(code)
        if (refusal = WorkflowDefinition.engine_code_refusal(code))
          raise UsageError, "--code #{refusal}"
        end
        run_id = report_run!(run_id, pane, cwd)
        reported = @engine.report(run_id, actor: "agent", status: status, summary: summary, code: code, **step_kwarg(report_step(run_id, pane, step)))
        @output.puts "Recorded #{status} for step #{reported["step"]} (attempt #{reported["attempt"]}) of run #{run_id}. " \
          "End your turn now; the step is decided when the turn ends."
        row = reported["reported"]
        row = {"status" => row["state"], "summary" => row["detail"]} if row.key?("state")
        {"workspace" => @store.run(run_id).workspace, "outcome" => "recorded", "reason" => nil, "message" => nil, "run_id" => run_id,
         "step" => reported["step"], "attempt" => reported["attempt"], "reported" => row.slice("status", "summary", "code")}
      end

      # The fail-first check (`step expect-fail`), run by a `require: exec:` proof from no pane: the
      # tests' output, then one `expect-fail:` line (stdout when they failed as expected, stderr otherwise).
      #
      # @param cwd [String] the checkout
      # @param files [Array<String>] the test files
      # @param match_file [String, nil] a file whose trimmed text the output must hold
      # @param timeout [Integer] seconds the tests may run
      # @return [Hash{Symbol=>Integer}] `exit_code`: 0 when the tests failed as expected, 126 when they gave no verdict (timed out, could not start, `commands.test` unset), else 1
      def step_expect_fail(cwd:, files:, match_file: nil, timeout: WorkflowExpectFail::DEFAULT_TIMEOUT)
        raise Workspace::Error, "step expect-fail is not available: no check was wired" unless @expect_fail
        result = @expect_fail.call(cwd: cwd, files: files, match_file: match_file, timeout: timeout)
        unless result.output.to_s.empty?
          @output.puts "expect-fail: output cut; its last #{result.output.bytesize} bytes follow" if result.cut
          text = result.output.dup.force_encoding(Encoding::UTF_8).scrub
          write_text(text.end_with?("\n") ? text : "#{text}\n")
          @output.flush
        end
        (result.passed ? @output : @error_output).puts TerminalText.escape(result.message)
        {exit_code: step_exit_code(result)}
      end

      # The ID-coverage check (`step check-ids`): one `check-ids:` line (stdout when every ID is covered,
      # stderr otherwise), or with +json+ one document on stdout.
      #
      # @param prefixes [Array<String>] letters only, such as `R`
      # @param defined [String] the file whose lines start with the IDs
      # @param covered [String, nil] the file that must name them
      # @param plan_details_for [String, nil] the workspace whose plan's Task details must name them, instead of +covered+
      # @param line_regex [Regexp, nil] an ID counts only on a line of +covered+ that matches
      # @param allow_missing [Boolean] a missing +defined+ file passes
      # @param base_dir [String] what relative paths resolve against
      # @param json [Boolean]
      # @return [Hash{Symbol=>Integer}] `exit_code`: 0 when every ID is covered, 126 when a file exists but could not be read, else 1
      def step_check_ids(prefixes:, defined:, base_dir:, covered: nil, plan_details_for: nil, line_regex: nil, allow_missing: false, json: false)
        raise Workspace::Error, "step check-ids is not available: no check was wired" unless @check_ids
        result = @check_ids.call(prefixes: prefixes, defined: defined, covered: covered, plan_details_for: plan_details_for, line_regex: line_regex, allow_missing: allow_missing, base_dir: base_dir)
        if json
          document("ok" => result.passed, "prefixes" => prefixes, "defined" => result.defined, "covered" => result.covered, "missing" => result.missing,
            "reason" => result.reason, "undecided" => result.undecided == true, "defined_path" => result.defined_path, "covered_path" => result.covered_path)
        else
          (result.passed ? @output : @error_output).puts TerminalText.escape(result.message)
        end
        {exit_code: step_exit_code(result)}
      end

      # Prints the step the calling pane is on (`step status`).
      #
      # @param pane [String, nil] the pane the agent runs in (`$TMUX_PANE`)
      # @param run_id [String, nil] the run to read, instead of the pane's binding; for a process
      #   with no `$TMUX_PANE` (a subagent or background run)
      # @param cwd [String, nil] the working directory, for the run a checkout fallback resolves when
      #   the pane binding is missing (see {#report_run!})
      # @param json [Boolean]
      # @return [void]
      # @raise [Workspace::Error] code `not_bound` outside a run's pane with no resolvable run, `review_pane_bound` in a review pane
      def step_status(pane:, run_id: nil, cwd: nil, json: false)
        run = @store.run(report_run!(run_id, pane, cwd))
        step_id = (caller_step(pane) if WorkflowRun.step_scoped?(run.to_h, caller_step(pane))) || run.current
        step = run.definition["steps"].find { |each| each["id"] == step_id }
        state = run.steps.fetch(step_id)
        attempt = state.last_attempt || WorkflowRun::Attempt.from_h({})
        started = attempt.started_at && Time.iso8601(attempt.started_at)
        strict = Workspace::WorkflowProduced.strict?(run.definition)
        produces = step["produces"].map { |file| File.join(run.artifacts_dir, file) }.map do |path|
          # A file an earlier attempt left has to be written again to count.
          found = Workspace::WorkflowProduced.inspect_file(path, strict: strict)
          {"path" => path, "exists" => found.exists, "problem" => found.rule, "current" => found.current?(started) == true}
        end
        info = {"run_id" => run.id, "workflow" => run.workflow, "workspace" => run.workspace, "step" => step_id,
                "attempt" => attempt.n, "state" => state.state, "instructions" => attempt.prompt_file,
                "artifacts_dir" => run.artifacts_dir, "produces" => produces, "check" => !step["status"].nil?,
                "reported" => attempt.reported&.slice("status", "summary")}
        info["proofs"] = attempt.proofs if attempt.proofs
        return document("step" => info) if json
        @output.puts "Step #{info["step"]} (attempt #{info["attempt"]}, #{info["state"]}) of workflow run #{info["run_id"]} (#{info["workflow"]}) in #{info["workspace"]}."
        @output.puts "Instructions: #{info["instructions"]}" if info["instructions"]
        produces.each do |file|
          found = if file["current"]
            "there"
          elsif file["problem"]
            PRODUCES_PROBLEMS.fetch(file["problem"], file["problem"])
          else
            file["exists"] ? "left by an earlier attempt; write it again" : "missing"
          end
          @output.puts "Must be written by the time your turn ends: #{file["path"]} (#{found})"
        end
        @output.puts "When your turn ends, the runner runs the step's check." if info["check"]
        @output.puts "Reported: #{info["reported"]["status"]}#{" (#{info["reported"]["summary"]})" if info["reported"]["summary"]}" if info["reported"]
      end

      # The run a verb with no RUN id defaults to: the run the calling pane is bound to (either
      # role for a read verb, the author's role only for a mutating one), else the one going run
      # on the named workspace (the checkout the command runs in). A mutating verb on a review
      # pane resolves nothing, so the pane can never reach the run it reviews through a default.
      #
      # @param caller_pane [String, nil] `$TMUX_PANE` of the calling pane
      # @param workspace [String, nil] the workspace the command runs in (the checkout match key)
      # @param author_only [Boolean] whether a reviewer binding counts
      # @return [String, nil] the run id, or nil when nothing resolves (the caller's usage error stands)
      # @raise [Workspace::Error] code `ambiguous_run` when several going runs sit on the workspace
      def default_run(caller_pane:, workspace:, author_only:)
        bound = caller_pane.to_s.empty? ? nil : @panes.bound_on(caller_pane)
        if bound
          return bound[:run_id] if bound[:role] == "author" || !author_only
          return nil
        end
        return nil unless workspace
        going = @store.going.select { |run| run.workspace == workspace }
        return nil if going.empty?
        raise ambiguous_run_error(workspace, going) if going.size > 1
        going.first.id
      end

      # The workflow id the definition-id verbs (`stats`, `compare`) default to:
      # the resolved run's `workflow` field. Nil when no run resolves.
      #
      # @param caller_pane [String, nil] `$TMUX_PANE` of the calling pane
      # @param workspace [String, nil] the workspace the command runs in
      # @return [String, nil] the workflow id, or nil when nothing resolves
      # @raise [Workspace::Error] code `ambiguous_run` when several going runs sit on the workspace
      def default_workflow(caller_pane:, workspace:)
        id = default_run(caller_pane: caller_pane, workspace: workspace, author_only: false)
        id && workflow_of_run(id)
      end

      # The workflow id of one stored run, for `graph --run RUN` with the ID left out.
      #
      # @param id [String] a run id
      # @return [String] the run's `workflow` field
      # @raise [Workspace::Error] code `unknown_run` when no run is stored under the id
      def workflow_of_run(id)
        @store.run(id).workflow
      end

      private

      # The act keywords of a command: who runs it and, for an agent, the agent's kind, pane and session.
      def acting
        caller = @caller_identity.current
        {actor: caller.actor, via: caller.via}
      end

      # 0 for a pass, 126 for an undecided result (a person looks at it), else 1.
      def step_exit_code(result)
        return 0 if result.passed
        result.undecided ? 126 : 1
      end

      def ambiguous_run_error(workspace, going)
        Workspace::Error.new("Several workflow runs are going in workspace #{workspace}: #{ambiguous_run_rows(going).map { |each| each["id"] }.join(", ")}. " \
          "Pass the RUN id to name one.",
          code: "ambiguous_run", details: {"workspace" => workspace, "runs" => ambiguous_run_rows(going)})
      end

      # The rows of {#ambiguous_run_error}'s `details.runs`, newest first.
      def ambiguous_run_rows(going)
        going.sort_by { |run| run.to_h["created_at"].to_s }.reverse
          .map { |run| {"id" => run.id, "workflow" => run.workflow, "state" => run.state, "created_at" => run.to_h["created_at"]} }
      end

      # Redraws the run until a frame shows it finished; an `unknown_run` on a later read (the run was pruned) ends the watch as that error.
      def watch_graph(id, run:, format:, json:, interval:, color:)
        raise UsageError, "--watch needs --run RUN: it redraws where a run stands." unless run
        raise UsageError, "--watch redraws a screen and cannot be combined with --json. Drop one of them." if json || format == "json"
        raise UsageError, "--watch draws ascii: drop --format #{format}." if format && format != "ascii"
        @watch_loop.run(interval: interval) do |io|
          stored = @store.run(run)
          io.puts(color ? @graph_renderers.fetch("ascii").render(run_graph(id, stored), color: true) : @graph_renderers.fetch("ascii").render(run_graph(id, stored)))
          WorkflowRunStore::TERMINAL_STATES.include?(stored.state)
        end
      end

      # The one decision of whether `graph` colorizes its render: only a run's graph (a definition has no
      # states to color), only the terminal-text formats (`json` is returned before any render, and mermaid
      # and dot are text other tools read), only when --no-color is left off, only on a tty with `NO_COLOR`
      # unset or empty — doctor's rule.
      def graph_color?(run, format, no_color)
        !run.nil? && %w[ascii line].include?(format) && !no_color && @output.tty? && @env["NO_COLOR"].to_s.empty?
      end

      # The run's `now` block for `graph --run --json`; nil when status cannot read the run, so the graph still draws.
      def graph_now(stored)
        row = @status.run(stored.id)["runs"].first
        row && WorkflowGraphNow.build(row: row, run: stored)
      rescue Workspace::Error
        nil
      end

      # @param now [Boolean] whether to read the run's `now` block, once the run is known to be of workflow +id+
      def run_graph(id, stored, now: false)
        definition = stored.definition.is_a?(Hash) ? stored.definition : {}
        workflow = stored.workflow || definition["id"]
        unless workflow == id
          raise UsageError, "Run #{stored.id} is of workflow #{workflow.to_s[0, 60].inspect}, not #{id.to_s[0, 60].inspect}: use `workspace workflow graph #{TerminalText.escape(workflow.to_s[0, 60])} --run #{stored.id}`."
        end
        WorkflowGraphStates.mark(WorkflowGraph.build(definition).to_h, stored, now: now ? graph_now(stored) : nil)
      end

      # The text body of `show`: the header block, then the inputs, the stall (only when the
      # definition's own differs from the default) and the steps, a blank line between sections.
      def print_show_body(definition, data)
        print_show_header(definition, data)
        @output.puts ""
        if data["inputs"].any?
          print_show_inputs(data)
          @output.puts ""
        end
        stall = stall_line(data)
        if stall
          @output.puts stall
          @output.puts ""
        end
        print_show_steps(data)
      end

      # The first section of `show`'s text: the id and title, where the definition came from,
      # then the description and use_when wrapped to the width, the version, the parents, the
      # imports and what it applies to.
      def print_show_header(definition, data)
        @output.puts "#{data["id"]} — #{data["title"]}"
        @output.puts "(#{definition.source}, #{definition.path})"
        print_wrapped(data["description"], prefix: "") if data["description"]
        print_wrapped(data["use_when"], prefix: "Use when: ") if data["use_when"]
        @output.puts "Version: #{data["version"]}" if data["version"]
        definition.parents.each { |parent| @output.puts "Extends: #{parent["id"]} (#{parent["source"]}, #{parent["path"]})" }
        print_imports(definition.imports)
        @output.puts "Applies to: #{data["applies_to"].join(", ")}" if data["applies_to"].any?
        needs = WorkflowDefinition.needs(data)
        @output.puts "Needs: #{TerminalText.escape(needs_summary(needs))}" if needs.any?
      end

      # One line of what a definition needs: each kind and its entries.
      def needs_summary(needs)
        needs.map { |kind, wanted|
          entries = wanted.is_a?(Hash) ? wanted.map { |name, revision| "#{name} #{revision}" } : wanted
          "#{kind} #{entries.join(", ")}"
        }.join("; ")
      end

      # The `Inputs` section: the names in one column sized to the longest visible name (a
      # required input's `*` counts), each description wrapped so its continuation lines hang
      # under the description column.
      def print_show_inputs(data)
        @output.puts "Inputs"
        names = data["inputs"].map { |name, spec| show_input_name(name, spec) }
        column = names.map(&:length).max
        data["inputs"].each_with_index do |(name, spec), index|
          prefix = "  #{names[index].ljust(column)} "
          if spec["description"]
            print_wrapped(spec["description"], prefix: prefix)
          else
            @output.puts prefix.rstrip
          end
        end
      end

      # An input's visible name: a `*` after a required one.
      def show_input_name(name, spec)
        spec["required"] ? "#{name} *" : name.to_s
      end

      # The `Steps` section: each step's name in its column, its traits joined with ` · ` and
      # wrapped so continuation lines hang under the traits column.
      def print_show_steps(data)
        @output.puts "Steps"
        data["steps"].each { |step| print_wrapped(step_traits(step), prefix: "  #{step["id"].ljust(12)} ") }
      end

      # Prints one wrapped paragraph: +prefix+ before the first line, every later line indented
      # to +prefix+'s width so the text hangs under its own first column. With no text, the
      # prefix alone prints, trimmed.
      def print_wrapped(text, prefix:)
        lines = wrap_words(text.to_s, width: @columns.call - prefix.length)
        if lines.empty?
          @output.puts prefix.rstrip
          return
        end
        indent = " " * prefix.length
        lines.each_with_index { |line, index| @output.puts "#{index.zero? ? prefix : indent}#{line}" }
      end

      # Word-wraps +text+ into lines of at most +width+ columns, breaking between words; a
      # single word wider than +width+ keeps its own line, however long it is.
      def wrap_words(text, width:)
        lines = []
        line = nil
        text.split(" ").each do |word|
          if line && line.length + 1 + word.length <= width
            line << " " << word
          else
            lines << line if line
            line = +word
          end
        end
        lines << line if line
        lines
      end

      # The stall `show` reports: the definition's own, else the global default (read now, not at build time).
      def stall_fields(data)
        return {"effective_stall" => data["stall"], "stall_source" => "definition"} if data["stall"]
        {"effective_stall" => default_stall, "stall_source" => "default"}
      end

      # The `Stall:` line `show` prints, or nil when the definition's effective stall is the
      # default: the line appears only when the definition sets its own stall and it differs
      # from the global default (which may be off).
      def stall_line(data)
        stall = data["stall"]
        return nil if stall.nil? || stall == default_stall
        "Stall: #{Duration.humanize(stall)}"
      end

      def default_stall
        @workflow_config ? @workflow_config.default_stall : WorkflowConfig::DEFAULT_STALL
      end

      # Says on stderr that no sweep will check a time limit when the definition has a run `timeout` or a step
      # `timeout` and the sweep schedule is not installed. Reads the schedule's state only; with no schedule wired
      # or one that cannot answer it says nothing.
      def warn_sweep_missing(definition)
        return unless @schedule
        data = definition.to_h
        return unless data["timeout"] || Array(data["steps"]).any? { |step| step["timeout"] }
        return if @schedule.status["installed"]
        @error_output.puts "Warning: #{data["id"]} sets a timeout, but the scheduled workflow sweep is not installed, so the timeout is enforced only while the workspace's agent daemon is running. Run `workspace workflow sweep --install` to install it."
      rescue Workspace::Error
        nil
      end

      # The last {CHECK_TAIL_LINES} lines of a check log, read from its last 64 KiB.
      def log_tail(path)
        text = File.open(path, "rb") do |file|
          file.seek([file.size - 65_536, 0].max)
          file.read
        end.to_s.dup.force_encoding(Encoding::UTF_8).scrub
        text.lines.last(CHECK_TAIL_LINES).join
      rescue SystemCallError
        ""
      end

      def check_summary(result)
        how = if result["timed_out"] then "timed out after #{result["timeout"]}s"
        elsif result["error"] then TerminalText.escape(result["error"])
        else "exit #{result["exit_code"]}"
        end
        made = result["artifacts_created"] ? " (made for this check, empty)" : ""
        "step #{TerminalText.escape(result["step"])} check #{result["passed"] ? "passed" : "failed"}: #{how}, #{result["duration"]}s; log #{TerminalText.escape(result["log"])}; " \
          "artifacts #{TerminalText.escape(result["artifacts"])}#{made}"
      end

      # The script's text, read as bytes so that a file that is not UTF-8 is a problem the script check lists.
      def read_script(path)
        raise UsageError, "Can't read #{path}: not a regular file" unless File.stat(path).file?
        File.binread(path, WorkflowSimScript::MAX_BYTES + 1).to_s.dup.force_encoding(Encoding::UTF_8)
      rescue SystemCallError => e
        raise UsageError, "Can't read #{path}: #{e.message.sub(/ (@ .*)?- .*\z/, "")}"
      end

      # The text of `simulate`: the outcome, the history as it happened, then each step's attempts and the budget.
      def print_simulation(result, script)
        @output.puts "Simulated #{TerminalText.escape(result["workflow"])} with #{TerminalText.escape(script)}: #{result["actions"]} actions, outcome #{result["outcome"]}."
        if result["capped"]
          @output.puts "The simulation was cut off after #{result["max_actions"]} actions (the cap) with the run still going; the history below is what happened before that."
        elsif (stopped = result["stopped"])
          at = "step #{TerminalText.escape(stopped["step"])}#{", attempt #{stopped["attempt"]}" if stopped["attempt"]}"
          @output.puts "The run stopped at #{at}, waiting for a person: #{TerminalText.escape(stopped["reason"] || "no reason stored")}."
        end
        @output.puts ""
        result["transitions"].each do |event|
          details = event.except("n", "at", "type").map { |key, value| "#{key}=#{TerminalText.escape(value.is_a?(String) ? value : JSON.generate(value))}" }
          @output.puts "  #{format("%3d", event["n"])}  +#{event["at"]}s  #{TerminalText.escape(event["type"])}#{"  #{details.join(" ")}" unless details.empty?}"
        end
        @output.puts ""
        result["steps"].each do |step|
          outcomes = step["attempts"].map { |each| "#{each["outcome"] || "unfinished"}#{" (#{each["code"]})" if each["code"]}" }
          @output.puts "#{TerminalText.escape(step["id"])}: #{step["attempts"].size} attempt#{"s" unless step["attempts"].size == 1}#{": #{outcomes.join(", ")}" unless outcomes.empty?}"
        end
        if (budget = result["budget"])
          @output.puts "tokens: #{budget["used"]} of #{budget["allowance"]} used#{" (spent)" if budget["spent"]}"
        end
        @output.puts "Nothing ran: status checks and require proofs came from the script, and no real run, pane, lock or inbox item was made."
      end

      # The instructions to the output: as they are to a pipe or file, with each line escaped on a terminal.
      def write_text(text)
        return @output.write(text) unless @output.respond_to?(:tty?) && @output.tty?
        text.each_line { |line| @output.write(TerminalText.escape(line.chomp, keep_tabs: true) + (line.end_with?("\n") ? "\n" : "")) }
      end

      # The text of `audit`: one row per recorded file, then the attempts with no evidence and where the copies are.
      def print_audit(run, step, result, event_errors = [])
        files = result["files"]
        if files.empty? && result["without_evidence"].empty?
          @output.puts "No attempts recorded for #{run}#{" step #{TerminalText.escape(step)}" if step}."
          print_audit_event_errors(event_errors)
          return
        end
        unless files.empty?
          table = [%w[STEP ATTEMPT KIND STATUS NAME DETAIL]] + files.map { |each| audit_cells(each) }
          widths = table.transpose.map { |column| column.map(&:length).max }
          table.each { |cells| @output.puts cells.each_with_index.map { |cell, index| cell.ljust(widths[index]) }.join("  ").rstrip }
        end
        unless result["without_evidence"].empty?
          list = result["without_evidence"].map { |each| "#{TerminalText.escape(each["step"])} #{TerminalText.escape(each["attempt"])}" }.join(", ")
          @output.puts "No evidence recorded (the attempt predates it): #{list}"
        end
        counts = result["counts"].map { |status, count| "#{count} #{status}" }.join(", ")
        @output.puts "#{files.size} #{(files.size == 1) ? "file" : "files"}#{": " + counts unless counts.empty?}. #{audit_verdict(result)}"
        if result["evidence_pruned_at"]
          @output.puts "The evidence was pruned at #{TerminalText.escape(result["evidence_pruned_at"])}; workflows.archive.keep_evidence sets how many runs keep theirs."
        elsif result["directory"]
          @output.puts "Evidence kept in #{TerminalText.escape(result["directory"].to_s)}/"
        end
        @output.puts "See where the copies are: workspace workflow files #{TerminalText.escape(run)}" unless result["clean"]
        print_audit_event_errors(event_errors)
      end

      # The verdict sentence of `audit`. A pruned run's copies are gone, so it claims nothing about them.
      def audit_verdict(result)
        return "A copy differs from its record." unless result["clean"]
        result["evidence_pruned_at"] ? "No copy that is left differs from its record." : "No copy differs from its record."
      end

      # The one line of `audit` about history lines the run lost; nothing when there are none.
      def print_audit_event_errors(event_errors)
        return if event_errors.empty?
        @output.puts "#{event_errors.size} history #{(event_errors.size == 1) ? "line" : "lines"} could not be written (see event-errors.log in the workflow state directory; check the disk)."
      end

      # What to run after a mismatch: the run's files, then each mismatched step's attempts. Empty when clean.
      def audit_next_actions(run, result)
        mismatched = result["files"].select { |each| WorkflowAudit::MISMATCHES.include?(each["status"]) }
        return [] if mismatched.empty?
        describe = ->(rows) { rows.map { |each| each["status"] }.tally.map { |status, count| "#{count} #{status}" }.join(", ") }
        actions = [NextAction.build("workflow files", run, why: "#{describe.call(mismatched)}; shows where the copies are")]
        mismatched.group_by { |each| each["step"] }.each do |step, rows|
          actions << NextAction.build("workflow attempts", run, "--attempt-of", step, why: "step #{step}: #{describe.call(rows)}")
        end
        actions
      end

      # One text row of `audit`: step, attempt, kind, status, name, detail.
      def audit_cells(row)
        short = ->(sha) { sha&.[](0, 12) }
        detail = case row["status"]
        when "changed"
          if row["now_sha256"]
            "recorded #{short.call(row["recorded_sha256"])}, now #{short.call(row["now_sha256"])}"
          else
            row["reason"]
          end
        when "replaced", "not_copied", "too_large", "missing", "pruned" then row["reason"]
        end
        detail = [detail, ("checkout copy differs" if row["source_status"] == "differs")].compact.join("; ")
        [row["step"], row["attempt"] || "-", row["kind"] || "-", row["status"].upcase.tr("_", " "), row["name"] || "-", detail.empty? ? "-" : detail].map { |cell| TerminalText.escape(cell) }
      end

      # One text row of `attempts`: step, attempt, outcome, code, head, duration, tokens.
      def attempt_cells(row)
        head = row["head"].is_a?(Hash) ? row["head"] : {}
        heads = [head["before"], head["after"]].map { |sha| sha.is_a?(String) ? sha[0, 7] : "-" }
        usage = row["usage"].is_a?(Hash) ? row["usage"] : nil
        tokens = usage ? "#{usage["input_tokens"]}/#{usage["output_tokens"]}" : "-"
        [row["step"], row["attempt"] || "-", (row["outcome"] || "-") + ((row["redelivered"] == true) ? " (retried)" : ""), attempt_code(row["code"]), heads.join(">"), attempt_duration(row), tokens].map { |cell| TerminalText.escape(cell) }
      end

      # The code as the table shows it: an agent-reported code has no length limit.
      def attempt_code(code)
        return "-" if code.nil?
        text = TerminalText.escape(code)
        (text.length > 40) ? "#{text[0, 39]}~" : text
      end

      def attempt_duration(row)
        seconds = Time.iso8601(row["ended_at"].to_s) - Time.iso8601(row["started_at"].to_s)
        (seconds >= 0) ? "#{seconds.round}s" : "-"
      rescue ArgumentError
        "-"
      end

      QUIET_SWEEP_REASONS = %w[healthy parked paused checking reviewing not_running finished held idle delivering prompt timed_out backoff pane_busy already_recorded].freeze

      def print_sweep(rows, summary:, budget_only: false)
        shown = rows.reject { |each| each["outcome"] == "nothing" && QUIET_SWEEP_REASONS.include?(each["reason"]) }
        shown.each do |each|
          label = (each["outcome"] == "nothing") ? "left alone (#{each["reason"]})" : each["outcome"].tr("_", " ")
          @output.puts "#{each["run_id"]}  #{each["workspace"]}  #{"step #{each["step"]}  " unless each["step"].to_s.empty?}#{label}#{": #{TerminalText.escape(each["message"])}" if each["message"]}"
        end
        return unless summary
        @output.puts "#{budget_only ? "Budget-only pass: looked" : "Looked"} at #{rows.size} run#{"s" unless rows.size == 1}; #{shown.empty? ? "nothing to report" : "#{shown.size} reported above"}."
      end

      def print_recover(rows, dry_run:)
        return @output.puts("No going runs to recover.") if rows.empty?
        rows.each do |each|
          text = TerminalText.escape(each["message"] || [each["outcome"], each["reason"]].compact.join(" ").tr("_", " "))
          manual = recover_manual_command(each)
          @output.puts "#{each["run_id"]}  #{each["workspace"]}  step #{each["step"]}  #{manual ? "#{text.chomp(".")}. Run: #{manual}" : text}"
        end
        @output.puts "#{recover_counts(rows)}."
        @output.puts "Dry run: nothing was changed. Run `workspace workflow recover` to do it." if dry_run
      end

      # The command a person runs for a refused or failed row: its first next action, else `workflow status RUN`.
      def recover_manual_command(row)
        return nil unless %w[refused failed].include?(row["outcome"]) && row["run_id"]
        actions = (row["next_actions"] || []).select { |each| each["needs"].to_a.empty? }
        return "`workspace workflow status #{row["run_id"]}`" if actions.empty?
        actions.map { |each| "`workspace #{[each["action"], *each["args"]].join(" ")}`" }.join(" or ")
      end

      def recover_counts(rows)
        counts = rows.group_by { |each| %w[refused failed].include?(each["outcome"]) ? "needs you" : each["outcome"].tr("_", " ") }
        counts.map do |label, found|
          label = "need you" if label == "needs you" && found.size != 1
          "#{found.size} #{label}"
        end.join(", ")
      end

      def scope_filter(scope)
        if scope&.workspace
          ->(run) { run.workspace == scope.workspace }
        elsif scope&.project
          ->(run) { @status.in_project?(run, scope.project) }
        end
      end

      def insights_actions(workflow, result, last_text, scope)
        flags = []
        flags += ["--last", last_text] if last_text
        if scope&.workspace
          flags += ["--name", scope.workspace]
        elsif scope&.project
          flags += ["--project", scope.project.name]
        end
        actions = [NextAction.build("workflow stats", workflow, *flags, why: "per-step figures for the same workflow and scope; every matching run, not only the --limit newest"),
          NextAction.build("workflow compare", workflow, "--by", "definition", *flags, why: "the same workflow and scope by definition; every matching run, not only the --limit newest")]
        hot = Array(result["hot_steps"])
        newest = result["enough"] && (hot.find { |row| !Array(row["retry_run_ids"]).empty? }&.dig("retry_run_ids")&.first ||
          hot.find { |row| !Array(row["resume_run_ids"]).empty? }&.dig("resume_run_ids")&.first ||
          result["themes"].first&.dig("run_ids")&.first)
        actions << NextAction.build("workflow trace", newest, why: "the newest run behind the top finding") if newest
        actions
      end

      def print_insights(workflow, last_text, scope, result)
        name = TerminalText.escape(workflow)
        window = last_text ? " started in the last #{TerminalText.escape(last_text)}" : ""
        read_window = last_text && " (in the last #{TerminalText.escape(last_text)})"
        where = if scope&.workspace then " in workspace #{TerminalText.escape(scope.workspace)}"
        elsif scope&.project then " in project #{TerminalText.escape(scope.project.name)}"
        else
          ""
        end
        if result["stored"].zero?
          @output.puts "No runs of #{name}#{window}#{where}."
        else
          @output.puts "Insights for #{name}: #{result["runs"]} #{(result["runs"] == 1) ? "run" : "runs"} read#{read_window}#{where}, of #{result["stored"]} matching runs stored. #{INSIGHTS_STORE_NOTE}"
        end
        if result["enough"]
          print_insight_sections(result)
        else
          @output.puts "Not enough runs (#{result["runs"]}; insights needs #{WorkflowInsights::MIN_RUNS})."
          @output.puts "More runs are stored (#{result["stored"]}); raise --limit to read them." if result["runs"] < result["stored"]
        end
        if result["evidence_pruned"].to_i.positive?
          @output.puts "#{result["evidence_pruned"]} of these runs had their evidence pruned; workflows.archive.keep_evidence sets how many runs keep theirs. The figures do not use it."
        end
        warnings = result["effects"].values.map { |each| each["warning"] }.compact.uniq
        warnings.each { |text| @output.puts text }
        @output.puts "Warning: #{result["undated"]} run#{"s" unless result["undated"] == 1} with no start time left out of the window." if result["undated"].positive?
        @output.puts "Warning: #{result["unreadable"]} run file#{"s" unless result["unreadable"] == 1} in the store (the whole store, not only these runs) could not be read; the figures are incomplete." if result["unreadable"].positive?
      end

      def print_insight_sections(result)
        steps = result["hot_steps"].select { |row| !Array(row["retry_run_ids"]).empty? || !Array(row["resume_run_ids"]).empty? }
        section("Hot steps (retried or resumed)", steps) do |row|
          parts = []
          parts << "retried in #{ids(row["retry_run_ids"])}" unless Array(row["retry_run_ids"]).empty?
          parts << "resumed in #{ids(row["resume_run_ids"])}" unless Array(row["resume_run_ids"]).empty?
          median = row["median_seconds"] ? ", median #{Duration.humanize(row["median_seconds"])}" : ""
          tokens = row.dig("tokens", "mean") ? ", tokens/run #{format_tokens(row.dig("tokens", "mean"))} (recorded in #{ids(row["token_run_ids"])})" : ""
          "#{TerminalText.escape(row["step"])}: #{row["attempts"]} attempts#{median}#{tokens}; #{parts.join("; ")}"
        end
        section("Recurring rejections", result["themes"]) { |row| rejection_line(row) }
        section("Single observations", result["observations"]) { |row| rejection_line(row) }
        section("Failures", result["failures"]) { |row| coded_line(row) }
        section("Holds", result["holds"]) { |row| coded_line(row) }
        section("Resumes by actor", result["resumes_by_actor"] || []) do |row|
          who = (row["actor"] == "reboot_recovery") ? "reboot recovery" : TerminalText.escape(row["actor"])
          "#{who}: #{row["count"]} #{(row["count"] == 1) ? "resume" : "resumes"} in #{ids(row["run_ids"])}"
        end
        section("Effects of definition and pack changes", result["effects"].flat_map { |by, each| each["groups"].map { |group| [by, group] } }) do |(by, group)|
          key = TerminalText.escape(by.start_with?("pack:") ? "#{by}=#{group["key"]}" : "#{by} #{group["key"].to_s[0, 8]}")
          percent = group["pass_first_percent"] ? "#{group["pass_first_percent"]}% first try" : "no settled runs"
          "#{key}: #{percent}, #{format("%.1f", group["resumes_per_run"])} resumes/run (#{ids(group["run_ids"])})"
        end
      end

      def section(title, rows)
        return if rows.empty?
        @output.puts "#{title}:"
        rows.each { |row| @output.puts "  #{yield(row)}" }
      end

      def ids(list)
        runs = Array(list).map { |id| TerminalText.escape(id.to_s) }
        "#{runs.size} #{(runs.size == 1) ? "run" : "runs"}: #{runs.join(", ")}"
      end

      def rejection_line(row)
        what = row["problem"] ? "problem #{TerminalText.escape(row["problem"])}" : "verdict #{TerminalText.escape(row["verdict"].to_s)}"
        "#{TerminalText.escape(row["step"])} / #{TerminalText.escape(row["reviewer"])}: #{what}, #{row["count"]} #{(row["count"] == 1) ? "time" : "times"} in #{ids(row["run_ids"])}"
      end

      def coded_line(row)
        "#{TerminalText.escape(row["step"])} #{TerminalText.escape(row["code"])}: #{row["count"]} #{(row["count"] == 1) ? "time" : "times"} in #{ids(row["run_ids"])}"
      end

      def print_compare(workflow, last_text, result)
        window = last_text ? " started in the last #{TerminalText.escape(last_text)}" : ""
        name = TerminalText.escape(workflow)
        by = TerminalText.escape(result["by"])
        groups = result["groups"]
        if groups.empty?
          what = result["by"].start_with?("pack:") ? "run of #{name}#{window} used #{by.sub("pack:", "pack ")}" : "run of #{name}#{window}"
          @output.puts "No #{what}."
        else
          by_version = result["by"] == "version"
          header = by_version ? ["VERSION"] + COMPARE_HEADER.drop(1) : COMPARE_HEADER
          rows = [header] + groups.map { |each| compare_cells(each, version: by_version).map { |cell| TerminalText.escape(cell) } }
          widths = rows.transpose.map { |column| column.map(&:length).max }
          rows.each { |line| @output.puts line.each_with_index.map { |cell, i| i.zero? ? cell.ljust(widths[i]) : cell.rjust(widths[i]) }.join("  ") }
          @output.puts "#{result["matched"]} #{(result["matched"] == 1) ? "run" : "runs"} of #{name}#{window}, grouped by #{by}."
        end
        running = groups.sum { |each| each["running"] }
        cancelled = groups.sum { |each| each["cancelled"] }
        @output.puts "PASS-1ST is the share of settled runs that completed with every step passing on its one delivered attempt. Settled: completed, ended as failed, or cancelled or stuck after a miss (a stuck run counts as a miss while it waits)." if groups.any?
        @output.puts "#{running} run#{"s" unless running == 1} still going and #{cancelled} cancelled with no miss, left out of PASS-1ST." if running.positive? || cancelled.positive?
        @output.puts "#{result["without_pack"]} run#{"s" unless result["without_pack"] == 1} did not use #{by.sub("pack:", "pack ")} and #{(result["without_pack"] == 1) ? "is" : "are"} in no group." if result["without_pack"].positive?
        @output.puts "#{result["no_attempts"]} run#{"s" unless result["no_attempts"] == 1} never delivered an attempt and #{(result["no_attempts"] == 1) ? "is" : "are"} in no group." if result["no_attempts"].positive?
        if result["by"] == "version"
          @output.puts "unknown: runs whose stored definition has no version." if groups.any? { |each| each["key"] == "unknown" }
        elsif groups.any? { |each| %w[unknown mixed].include?(each["key"]) }
          @output.puts "unknown: runs stored without the hash; mixed: runs that saw more than one."
        end
        @output.puts result["warning"]
        @output.puts "Warning: #{result["undated"]} run#{"s" unless result["undated"] == 1} with no start time left out of the window." if result["undated"].positive?
        @output.puts "Warning: #{result["unreadable"]} run file#{"s" unless result["unreadable"] == 1} could not be read; the figures are incomplete." if result["unreadable"].positive?
      end

      def compare_cells(group, version: false)
        percent = group["pass_first_percent"] ? "#{group["pass_first_percent"]}%" : "-"
        [version ? group["key"].to_s : group["sha"].to_s[0, 8], group["runs"], percent, format("%.1f", group["resumes_per_run"])].map(&:to_s)
      end

      def print_stats(workflow, last_text, result)
        window = last_text ? " started in the last #{TerminalText.escape(last_text)}" : ""
        name = TerminalText.escape(workflow)
        steps = result["steps"]
        if result["runs"].zero?
          @output.puts "No runs of #{name}#{window}."
        else
          rows = [STATS_HEADER] + steps.map { |each| stats_cells(each).map { |cell| TerminalText.escape(cell) } }
          widths = rows.transpose.map { |column| column.map(&:length).max }
          rows.each { |line| @output.puts line.each_with_index.map { |cell, i| cell.ljust(widths[i]) }.join("  ").rstrip }
          @output.puts "#{result["runs"]} #{(result["runs"] == 1) ? "run" : "runs"} of #{name}#{window}."
          undelivered = steps.sum { |each| each["not_delivered"] }
          @output.puts "#{undelivered} attempt#{"s" unless undelivered == 1} never reached the agent and #{(undelivered == 1) ? "is" : "are"} left out." if undelivered.positive?
          unfinished = steps.sum { |each| each["unfinished"] }
          @output.puts "#{unfinished} attempt#{"s" unless unfinished == 1} had not ended and #{(unfinished == 1) ? "is" : "are"} left out." if unfinished.positive?
          @output.puts "#{result["unattributed_resumes"]} resume#{"s" unless result["unattributed_resumes"] == 1} named no step and #{(result["unattributed_resumes"] == 1) ? "is" : "are"} not in the table." if result["unattributed_resumes"].positive?
          counted_unfinished = steps.sum { |each| each["tokens_from_unfinished"] }
          @output.puts "TOKENS/RUN also counts the tokens of #{counted_unfinished} attempt#{"s" unless counted_unfinished == 1} that ended with no result (cancelled, or restarted by a resume), which is why a step can show tokens with no finished attempts." if counted_unfinished.positive?
          partial_tokens = steps.any? { |each| each["tokens"]["runs_uncounted"].positive? }
          @output.puts "TOKENS/RUN is the mean over the runs that recorded tokens; * marks a step where some runs recorded none, - where none did." if partial_tokens
        end
        @output.puts "Warning: #{result["undated"]} run#{"s" unless result["undated"] == 1} with no start time left out of the window." if result["undated"].positive?
        @output.puts "Warning: #{result["unreadable"]} run file#{"s" unless result["unreadable"] == 1} could not be read; the figures are incomplete." if result["unreadable"].positive?
      end

      def stats_cells(row)
        tokens = row["tokens"]
        mean = if tokens["mean"].nil? then "-"
        else
          text = format_tokens(tokens["mean"])
          tokens["runs_uncounted"].positive? ? "#{text}*" : text
        end
        median = row["median_seconds"] ? Duration.humanize(row["median_seconds"]) : "-"
        [row["step"], row["attempts"], row["passed"], row["failed"], median, row["resumes"], mean].map(&:to_s)
      end

      def format_tokens(count)
        WorkflowTrace.format_tokens(count)
      end

      NEEDS_ME_HEADER = %w[RUN WORKSPACE STEP WAITING WHY DO].freeze

      # `status --needs-me`: the runs still going that wait for a person, longest wait first.
      #
      # @return [Hash] `exit_code` 3 when a run file could not be read (the list is then incomplete), else 0
      def needs_me(scope, json)
        raise Workspace::Error, "workflow status --needs-me is not available: no reader was wired" unless @needs_me
        result = if scope.workspace
          @status.runs(workspace: scope.workspace)
        elsif scope.project
          @status.in_project(scope.project, going: true)
        else
          @status.runs
        end
        rows = @needs_me.rows(result["runs"])
        unreadable = result["unreadable"].to_i
        partial = unreadable.positive?
        if json
          document("generated_at" => @clock.call.utc.iso8601, "status" => partial ? "partial" : "ok", "unreadable" => unreadable, "runs" => rows, "warnings" => result["warnings"])
        else
          if rows.empty?
            @output.puts partial ? "No readable workflow run needs you; #{unreadable} could not be read." : "No workflow runs need you."
          else
            lines = [NEEDS_ME_HEADER] + rows.map { |each| needs_me_cells(each).map { |cell| TerminalText.escape(cell) } }
            widths = lines.transpose.map { |column| column.map(&:length).max }
            lines.each { |line| @output.puts line.each_with_index.map { |cell, i| cell.ljust(widths[i]) }.join("  ").rstrip }
          end
          result["warnings"].each { |warning| @output.puts "Warning: #{warning}" }
        end
        {exit_code: partial ? 3 : 0}
      end

      def needs_me_cells(row)
        why = row["kind"] || row["code"]
        note = row["gate_file"]&.fetch("name", nil)
        why = "#{why} (#{row["detail"] || note})" if row["detail"] || note
        again = WorkflowTransitions.repeat_words(row["repeated_attempts"]) if row["repeated"]
        why = "#{why}: #{again}" if again
        action = row["next_action"]
        command = action ? ([action["action"]] + action["args"] + needed(action)).join(" ") : "-"
        [row["run"], row["workspace"], row["step"].to_s, wait_text(row["waiting_seconds"]), why, command]
      end

      def status_header(runs)
        going = runs.count { |each| !WorkflowRunStore::TERMINAL_STATES.include?(each["state"]) }
        header = "#{going} going"
        rows = @needs_me ? @needs_me.rows(runs) : []
        return header if rows.empty?
        oldest = rows.first["waiting_seconds"]
        "#{header}, #{rows.size} waiting you#{" (oldest #{wait_text(oldest)})" if oldest}"
      end

      def wait_text(seconds)
        return "-" unless seconds
        days, rest = seconds.divmod(86_400)
        hours, rest = rest.divmod(3600)
        minutes = rest / 60
        return "#{days}d #{hours}h" if days.positive?
        return "#{hours}h #{minutes}m" if hours.positive?
        return "#{minutes}m" if minutes.positive?
        "#{seconds}s"
      end

      PRODUCES_PROBLEMS = {"symlink" => "a link; write a regular file", "not_regular_file" => "not a regular file", "empty" => "empty; write its content"}.freeze

      TABLE_HEADER = ["Run", "State", "Workspace", "Status", "Config", "tmux session", "Worktree", "State dir"].freeze

      def status_table(result, scope, run, json)
        runs = result["runs"]
        facts = @workspace_facts.call(runs.map { |each| each["workspace"] })
        rows = runs.map { |each| table_row(each, facts.fetch(each["workspace"], {}), worktree_exists?(each["worktree"])) }
        if json
          return document("generated_at" => @clock.call.utc.iso8601, "rows" => rows.map { |row| table_json(row) }, "warnings" => result["warnings"])
        end
        @output.puts table_empty_text(scope) if rows.empty? && !run
        print_table(rows) unless rows.empty?
        result["warnings"].each { |warning| @output.puts "Warning: #{warning}" }
      end

      def worktree_exists?(path)
        File.directory?(path) if path.is_a?(String)
      rescue ArgumentError
        nil
      end

      def table_row(run, facts, worktree)
        finished = WorkflowRunStore::TERMINAL_STATES.include?(run["state"])
        {"run" => run, "facts" => facts, "worktree" => worktree, "finished" => finished}
      end

      def table_json(row)
        run = row["run"]
        facts = row["facts"]
        {"id" => run["id"], "workflow" => run["workflow"], "state" => run["state"], "step" => (row["finished"] ? nil : run.dig("current", "step")),
         "workspace" => run["workspace"], "workspace_status" => facts["status"] || "unknown", "agent" => facts["agent"],
         "has_config" => facts["config"], "has_tmux_session" => facts["tmux_session"], "has_worktree" => row["worktree"], "has_state_dir" => facts["state_dir"]}
      end

      def print_table(rows)
        lines = rows.map do |row|
          run = row["run"]
          facts = row["facts"]
          state = row["finished"] ? run["state"] : "#{run["state"]} (#{run.dig("current", "step")})"
          [run["id"], state, run["workspace"], workspace_status_text(facts), *[facts["config"], facts["tmux_session"], row["worktree"], facts["state_dir"]].map { |value| yes_no(value) }]
        end
        print_grid(TABLE_HEADER, lines)
      end

      # One grid: the header, then one row per line, each column as wide as its widest
      # cell. Every cell goes through TerminalText.escape.
      def print_grid(header, lines)
        widths = header.each_index.map { |i| ([header[i]] + lines.map { |line| line[i].to_s }).map { |cell| TerminalText.escape(cell).length }.max }
        ([header] + lines).each do |line|
          @output.puts line.each_with_index.map { |cell, i| TerminalText.escape(cell.to_s).ljust(widths[i]) }.join("  ").rstrip
        end
      end

      def workspace_status_text(facts)
        case facts["status"]
        when "live" then "Live, agent #{facts["agent"] || "unknown"}"
        when "stopped" then "Stopped"
        when "gone" then "Gone"
        else "Unknown"
        end
      end

      def yes_no(value)
        {true => "yes", false => "no"}.fetch(value, "?")
      end

      def table_empty_text(scope)
        case scope&.kind
        when :workspace then "No workflow runs in #{scope.workspace}."
        else status_empty_text(scope, false)
        end
      end

      def status_empty_text(scope, hint, filtered = false)
        return "No workflow runs matched the filter." if filtered
        case scope&.kind
        when :workspace
          text = "No workflow runs in #{scope.workspace} still going."
          hint ? "#{text}\nFinished runs show with --project or --all. Runs waiting for you show with --needs-me." : text
        when :project then "No workflow runs in project #{scope.project.name}."
        else "No workflow runs."
        end
      end

      # The id a text with no --id is checked as when it names none.
      STDIN_ID = IdPatterns::STDIN_ID

      # A run that has ended: its park is gone with it, and there is nothing to record.
      RUN_ENDED_CODES = %w[run_not_active unknown_run].freeze

      def read_text(path, stdin)
        (stdin ? @input.read : File.binread(path)).to_s.dup.force_encoding(Encoding::UTF_8)
      rescue SystemCallError => e
        raise UsageError, "Can't read #{path}: #{e.message.sub(/ (@ .*)?- .*\z/, "")}"
      end

      # How a definition being read finds the workflow its `extends:` names.
      def parent_lookup(project: nil)
        ->(id, below: nil) { @catalog.parent(id, below: below, project: project) }
      end

      # The definition document with +fills_from_branch+ on each declared input `workflow run` fills from the branch.
      def with_branch_fills(data)
        return data unless data["inputs"]

        inputs = data["inputs"].dup
        WorkflowBranchInputs::FILLABLE.each do |name|
          inputs[name] = (inputs[name] || {}).merge("fills_from_branch" => true) if inputs.key?(name)
        end
        data.merge("inputs" => inputs)
      end

      # The `extends` field of a definition document: the parents nearest first, left out when there are none.
      def extends_field(definition)
        parents = definition.parents
        parents.empty? ? {} : {"extends" => parents.map { |parent| parent.slice("id", "source", "path", "sha256") }}
      end

      # The `imports` field of a definition document: one entry per imported step ({WorkflowDefinition#imports}), left
      # out when there are none, as `extends` is, so a definition with no import reads as before.
      def imports_field(definition)
        definition.imports.empty? ? {} : {"imports" => definition.imports}
      end

      # One importer of a step library, checked from its own file as its own layer reads it.
      def importer_result(importer)
        project = importer["project"]
        source = importer["source"]
        WorkflowDefinition.parse(File.binread(importer["path"]).force_encoding(Encoding::UTF_8), id: importer["id"], source: source,
          path: importer["path"], parent_lookup: parent_lookup(project: project),
          import_lookup: @catalog.import_lookup(project), confine_dir: @catalog.confine_dir(source, project))
        importer.merge("valid" => true, "problems" => [])
      rescue Workspace::Error => e
        importer.merge("valid" => false, "problems" => e.details["problems"] || [e.message])
      rescue SystemCallError => e
        importer.merge("valid" => false, "problems" => ["can't be read (#{e.class})"])
      end

      def importer_name(importer)
        importer["project"] ? "#{importer["id"]} (project #{importer["project"]})" : importer["id"]
      end

      def print_library_result(body)
        library = body["library"]
        verdict = library["valid"] ? "valid step library (#{library["steps"].size} steps: #{library["steps"].join(", ")})" : "not a valid step library"
        @output.puts TerminalText.escape("#{library["path"]}: #{verdict}, in the #{library["scope"]} definitions")
        library["problems"].each { |problem| @output.puts TerminalText.escape("  - #{problem}") }
        return @output.puts "No workflow imports it." if body["importers"].empty?
        @output.puts "Imported by:"
        body["importers"].each do |each|
          where = each["project"] ? "project #{each["project"]}" : each["source"]
          @output.puts TerminalText.escape("  #{each["id"]} (#{where}, #{each["path"]}): #{each["valid"] ? "valid" : "not valid"}")
          each["problems"].each { |problem| @output.puts TerminalText.escape("    - #{problem}") }
        end
      end

      # The `Imports:` block: each imported step, its reference and where it resolved, then the keys the host set, the
      # library keys gone from the result, the reviewers the library brought in or the host's own replaced, and the
      # lower-layer files of the same name it shadows.
      def print_imports(imports)
        return if imports.empty?
        @output.puts "Imports:"
        imports.each do |each|
          @output.puts TerminalText.escape("  #{each["step"]}: #{each["import"]} (#{[each["layer"], each["path"]].compact.join(", ")})")
          @output.puts TerminalText.escape("    overrides: #{each["overrides"].join(", ")}") if each["overrides"].any?
          @output.puts TerminalText.escape("    removes: #{each["removes"].join(", ")}") if each["removes"].any?
          @output.puts TerminalText.escape("    reviewers: #{each["reviewers"].join(", ")}") if each["reviewers"].any?
          @output.puts TerminalText.escape("    reviewer overrides: #{each["reviewer_overrides"].join(", ")}") if each["reviewer_overrides"].any?
          each["shadows"].each { |path| @output.puts TerminalText.escape("    shadows: #{path}") }
        end
      end

      # The parent lookup and chain for a draft that will be installed as +id+: the draft stands in for the installed file, so a
      # cycle through it is found now and not when the next definition is read. Without a files directory, the plain lookup.
      def draft_lookup(id, text, project = nil)
        installed = begin
          @files&.path(id)
        rescue Workspace::Error
          nil
        end
        base = parent_lookup(project: project)
        return [base, nil] unless installed
        lookup = ->(parent_id, below: nil) { (parent_id == id && below.nil?) ? {"text" => text, "path" => installed, "source" => "global"} : base.call(parent_id, below: below) }
        [lookup, [[id, installed]]]
      end

      def print_install_row(row)
        @output.puts "source:#{row["index"]} #{TerminalText.escape(row["source"])}: #{row["outcome"]}#{" at #{row["commit"][0, 12]}" if row["commit"]}"
        if row["outcome"] == "refused"
          row["problems"].each { |problem| @output.puts "  #{TerminalText.escape(problem["file"])}: #{TerminalText.escape(problem["message"])} (#{problem["code"]})" }
          @output.puts "  nothing from this source was installed; the cache keeps its previous version."
          return
        end
        {"installed" => "new", "changed" => "changed", "removed" => "removed"}.each do |key, label|
          row[key].each { |id| @output.puts "  #{label}: #{TerminalText.escape(id)} (source:#{row["index"]})" }
        end
        {"steps_installed" => "new step", "steps_changed" => "changed step", "steps_removed" => "removed step"}.each do |key, label|
          row[key].each { |name| @output.puts "  #{label}: #{TerminalText.escape(name)} (source:#{row["index"]})" }
        end
        {"aux_installed" => "new file", "aux_changed" => "changed file", "aux_removed" => "removed file"}.each do |key, label|
          row[key].each { |path| @output.puts "  #{label}: #{TerminalText.escape(path)} (source:#{row["index"]})" }
        end
        @output.puts "  workflows: #{row["workflows"].map { |id| TerminalText.escape(id) }.join(", ")}" if row["workflows"].any? && row["outcome"] != "installed"
      end

      # Warns on stderr of the definitions that extend +id+, which a change to it reaches, and answers the row field naming them (empty when none).
      def extended_by(id)
        children = @catalog.extended_by(id)
        return {} if children.empty?
        @error_output.puts "warning: #{children.join(", ")} #{(children.size == 1) ? "extends" : "extend"} #{id}, directly or through another workflow, so this change affects #{(children.size == 1) ? "it" : "them"}."
        {"extended_by" => children}
      end

      # A definition file in a directory a lookup reaches later than another file of its id is never the one a
      # run reads; say so, with where the one that wins is.
      def shadow_warnings(id, scope, project)
        return [] unless scope
        winner = @catalog.locate(id.to_s, project: project)
        order = @catalog.ordered_sources(project)
        return [] if winner.nil? || winner.first == scope || order.index(winner.first) > order.index(scope)
        [{"code" => "shadowed", "message" => "A #{winner.first} definition of #{id} (#{winner.last}) is found first, so this file is not the one a run reads."}]
      end

      # Where a lookup of the id finds its definition now, for the project the scope names (nil for every workspace);
      # the runs counted may have run an earlier or another definition. nil when none has the id.
      def current_definition(id, scope)
        project = scope&.project&.name || WorkflowCatalog.project_of(scope&.workspace)
        found = @catalog.locate(id, project: project)
        found && {"source" => found.first, "project" => (found.first == "project") ? project : nil, "path" => found.last}
      end

      # Seconds between reads while following a run's history.
      EVENTS_POLL_INTERVAL = 0.25

      def follow_events(run, since, json, max_polls, types, timeout)
        started = @store.run(run)
        if json
          @output.puts JSON.generate("type" => "follow_started", "run" => run, "since" => since, "state" => started.state, "current" => started.current,
            "definition_sha256" => started.definition_sha256)
        end
        cursor = since
        polls = 0
        deadline = timeout && @clock.call + timeout
        loop do
          polls += 1
          # The state alone is not enough: a finishing change writes it before its history lines.
          archived = @store.archived?(run)
          begin
            result = @store.events(run, since: cursor)
          rescue Workspace::Error => e
            raise unless e.code == "unknown_run"
            print_gap(run, "not_retained", cursor, json)
            return print_follow_ended(run, "finished", "pruned", cursor, json)
          end
          last_n = result["last_n"]
          shorter = !result["truncated"] && last_n && last_n < cursor
          print_gap(run, "history_shorter", last_n, json) if shorter
          events_of_types(result["events"], types).each { |event| @output.puts(json ? JSON.generate(event) : event_line(event)) }
          result["warnings"].each { |warning| @error_output.puts "Warning: #{warning}" }
          @output.flush
          cursor = shorter ? last_n : result["next_since"]
          if archived && !result["truncated"]
            state = finished_state(run)
            return print_follow_ended(run, state, end_reason(run, state), cursor, json)
          end
          return print_follow_timeout(run, timeout, cursor, json) if deadline && !archived && @clock.call >= deadline
          break if max_polls && polls >= max_polls
          @sleeper.call(EVENTS_POLL_INTERVAL) unless result["truncated"]
        end
        {exit_code: 0}
      rescue Errno::EPIPE, Interrupt
        {exit_code: 0}
      end

      def events_of_types(events, types)
        (types.nil? || types.empty?) ? events : events.select { |event| types.include?(event["type"]) }
      end

      def print_follow_timeout(run, timeout, cursor, json)
        state = finished_state(run)
        @output.puts(json ? JSON.generate("type" => "follow_ended", "run" => run, "state" => state, "reason" => "timeout", "next_since" => cursor) :
          "Stopped following #{run} after #{timeout_text(timeout)}; run is #{state}.")
        @output.flush
        {exit_code: 75}
      end

      def timeout_text(seconds)
        whole = ((seconds % 1).zero? ? seconds.to_i : seconds)
        return "#{whole / 3600}h" if whole.is_a?(Integer) && (whole % 3600).zero?
        return "#{whole / 60}m" if whole.is_a?(Integer) && (whole % 60).zero?
        "#{whole}s"
      end

      def print_gap(run, reason, next_since, json)
        @output.puts(json ? JSON.generate("type" => "gap", "at" => @clock.call.utc.iso8601(3), "run" => run, "reason" => reason, "next_since" => next_since) :
          "Gap in #{run}'s history (#{reason}); continuing from line #{next_since}.")
      end

      def print_follow_ended(run, state, reason, cursor, json)
        @output.puts(json ? JSON.generate("type" => "follow_ended", "run" => run, "state" => state, "reason" => reason, "next_since" => cursor) :
          "Run #{run} #{state}#{" (#{reason})" unless reason == state}; no more events.")
        @output.flush
        {exit_code: %w[cancelled killed failed].include?(reason) ? 1 : 0}
      end

      # Why the follow ended: how the run finished, with a cancel by a killed workspace named apart.
      def end_reason(run, state)
        return "pruned" if state == "finished"
        return state unless state == "cancelled"
        %w[kill workspace_killed].include?(@store.run(run).cancelled_by) ? "killed" : "cancelled"
      rescue Workspace::Error => e
        raise unless e.code == "unknown_run"
        "pruned"
      end

      # The archive may prune the run between the two reads; it had finished by then.
      def finished_state(run)
        @store.run(run).state
      rescue Workspace::Error => e
        raise unless e.code == "unknown_run"
        "finished"
      end

      def event_line(event)
        rest = event.except("n", "ts", "type").map { |key, value| "#{key}=#{(value.is_a?(String) && !value.match?(/[[:cntrl:]]/)) ? value : JSON.generate(value)}" }
        [event["n"].to_s.rjust(4), event["ts"], event["type"], *rest].join("  ")
      end

      # Every event of a run, read a page at a time; stops when a page does not move the cursor on.
      def trace_events(run)
        events = []
        warnings = []
        since = 0
        loop do
          page = @store.events(run, since: since)
          events.concat(page["events"])
          warnings.concat(page["warnings"])
          break unless page["truncated"]
          break unless page["next_since"].is_a?(Integer) && page["next_since"] > since
          since = page["next_since"]
        end
        [events, warnings]
      end

      def some_ids(ids)
        ids.first(5).join(", ") + ((ids.size > 5) ? " and #{ids.size - 5} more (--json lists them all)" : "")
      end

      def print_backfill(counts, path)
        runs = ->(count) { "#{count} finished #{(count == 1) ? "run" : "runs"}" }
        @output.puts "Run summaries: #{counts[:added]} added, #{counts[:present]} already there. File: #{TerminalText.escape(path)}"
        @output.puts "#{runs.call(counts[:unreadable]).capitalize} could not be read, so #{(counts[:unreadable] == 1) ? "it has" : "they have"} no summary line. Delete or repair #{(counts[:unreadable] == 1) ? "its file" : "their files"} in archive/ next to that file." if counts[:unreadable].positive?
        @output.puts "#{runs.call(counts[:failed]).capitalize} could not be summarised: the line could not be built, or only a damaged line is in the file (delete that line, then run this again)." if counts[:failed].positive?
        @output.puts "Not summarised: #{some_ids(counts[:unsummarised])}" if counts[:unsummarised].any?
      end

      def document(body)
        @output.puts JSON.generate({"schema_version" => JSON_SCHEMA_VERSION, "ok" => true}.merge(body))
      end

      def show_source(id, json, project)
        found = @catalog.source(id, project: project)
        shown_id = found["id"] || id
        data = {"id" => shown_id}.merge(found)
        if found["problems"].empty?
          definition = (found["source"] == "file") ? @catalog.load_file(id, project: project) : WorkflowDefinition.parse(found["text"], id: shown_id, source: found["source"], path: found["path"], parent_lookup: parent_lookup,
            import_lookup: @catalog.import_lookup(project), confine_dir: @catalog.confine_dir(found["source"], project))
          data = definition.to_h.merge(data)
        end
        return document("workflow" => data) if json
        @output.print found["text"] if found["text"]
        found["problems"].each { |problem| @error_output.puts TerminalText.escape("#{shown_id}: #{problem}") }
      end

      # A step's facts, joined with ` · ` for `show`'s steps section.
      def step_traits(step)
        traits = []
        traits << "produces #{step["produces"].join(", ")}" if step["produces"].any?
        traits << "uses #{step["uses"].join(", ")}" if step["uses"].any?
        traits << "check" if step["status"]
        traits << "gate: #{step["gate"]}" if step["gate"]
        case step["on_fail"]
        when Hash then traits << "on fail: back to #{step["on_fail"]["goto"]}, #{step["on_fail"]["max"]} time(s)"
        when "stop" then traits << "on fail: stop"
        end
        traits << "continues the conversation" if step["context"] == "continue"
        traits << "on repeat: continue" if step["on_repeat"] == "continue"
        traits.join(" · ")
      end

      # The run the step's pane is bound to keeps the pane it has unless that pane is gone:
      # only then is the workspace's Claude pane looked up (which starts its agent daemon).
      # Whether the run's current step has a `guard:`, a `status:` check or a `command` proof. An agent that
      # re-ran its own check from a shell could put a fake `git` first on PATH.
      def checked_step?(run, step_id = nil)
        step_id = run.current unless step_id && WorkflowRun.step_scoped?(run.to_h, step_id)
        step = Array(run.definition&.dig("steps")).find { |each| each["id"] == step_id }
        !!(step && (step["guard"] || step["status"] || Array(step["require"]).any? { |entry| entry.key?("command") || entry.key?("exec") }))
      end

      # The caller is in the pane the resume would type into, so nothing is typed:
      # the resume is stored and the daemon carries it out once this turn ends.
      def park_resume(stored, from:, note:, pane:, target:, turn_over:, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil)
        existing = WorkflowEngine.parked(stored.to_h, @clock.call) == :waiting
        parked = @engine.park(stored.id, **acting, from: from, note: note, pane: pane, turn_over: turn_over, extra_attempts: extra_attempts, extra_tokens: extra_tokens, extra_seconds: extra_seconds, extra_rounds: extra_rounds)
        if parked["unchanged"]
          message = "Nothing was done: #{existing ? parked["unchanged"].sub(/ for pane \S+/, "") : parked["unchanged"]}."
          if existing
            message += " End your turn now."
            message += " The --from, --note or --pane given to this call was not kept." if from || note || pane
          end
          return row(parked, "unchanged", message: message, waits: true)
        end
        message = "Run from the run's own pane, so nothing was typed. Once this turn ends, the agent daemon will carry out " \
          "the resume. End your turn now; a sub-agent should finish and let " \
          "the main agent end its turn."
        row(parked, "parked", message: message, waits: true).merge("parked" => {"pane" => target, "expires_at" => parked.dig("parked", "expires_at")})
      end

      # A plain resume of a step with an open attempt whose agent or pane is gone: the one where --restart-step is the better fit.
      def restart_hint(stored)
        "This step's agent looks gone. To close its attempt and start it again in a fresh conversation, run `workspace workflow resume #{stored.id} --restart-step`."
      end

      # The timer's look at a run whose infra retry is due ({WorkflowTransitions.wakeable?} `:infra_retry`).
      # A fan_out sibling off the cursor whose infra retry is due counts too ({WorkflowTransitions.step_wake}).
      def infra_retry_due?(stored)
        @infra_retry && stored && WorkflowTransitions.step_wake(stored.to_h, @clock.call)&.first == :infra_retry
      end

      def restart_hint?(stored)
        return true if WorkflowStatus.restartable?(stored.to_h)
        last = stored.current_step&.last_attempt
        stored.current_step&.state == "running" && !last.nil? && last.to_h["ended_at"].nil? &&
          !@panes.pane_of(stored.id).nil? && !@panes.alive?(stored.id)
      end

      def resume_pane(stored, pane)
        return @panes.locate(stored.workspace, pane) if pane
        gone = stored.reason_for(stored.current)&.dig("code") == "pane_gone" || (@panes.pane_of(stored.id) && !@panes.alive?(stored.id))
        gone ? @panes.default_pane(stored.workspace) : nil
      end

      # A gate is passed by a person. The check guards against an agent's mistake and is not
      # a boundary: an agent can clear `$TMUX_PANE`.
      def refuse_bound_pane!(caller_pane, verb, subject = "A gate is passed by a person")
        bound = caller_pane && @panes.bound_on(caller_pane)&.fetch(:run_id)
        return unless bound
        raise Workspace::Error.new("#{subject}: this pane (#{caller_pane}) is bound to workflow run #{bound}, " \
          "so `#{verb}` is refused here. Run it from another terminal.",
          code: "bound_pane", details: {"pane" => caller_pane, "run_id" => bound})
      end

      # Both checks guard against an agent's mistake: `$TMUX_PANE` names a bound pane,
      # or this process runs under the run's own pane (with `$TMUX_PANE` unset or another
      # pane's). When tmux or the process table can't be read, only the first runs.
      # `$TMUX_PANE` is not compared with the run's pane: a stored id can name another
      # session's pane after tmux restarts, which is what the binding check tells apart.
      def refuse_caller!(run, caller_pane, verb, subject = "A gate is passed by a person")
        refuse_bound_pane!(caller_pane, verb, subject)
        pane = @panes.pane_of(run.id) || run.pane
        return unless caller_in_pane?(run.workspace, nil, pane)
        agent = calling_agent
        raise Workspace::Error.new("#{subject}: this process runs under pane #{pane}, which workflow run #{run.id} " \
          "is bound to, so `#{verb}` is refused here. Run it from another terminal.",
          code: "bound_pane", details: {"pane" => pane, "run_id" => run.id, "agent" => agent})
      end

      # Whether this process is in the pane: `$TMUX_PANE` names it, or the process
      # runs under the pane's own process. Takes the workspace because a caller can
      # ask before any run exists.
      def caller_in_pane?(workspace, caller_pane, target)
        return false unless target
        return true if caller_pane == target
        pid = @panes.pane_pid(workspace, target)
        !pid.nil? && under?(pid)
      end

      # Proof comes before expiry, so a turn that ended just past the limit still runs.
      # From inside the target pane only the expiry is looked at: a turn there can't be
      # over, and its own process must not start what follows it. Everything here is read
      # outside the run's lock; the park's id settles two processes that both saw the proof.
      def release_parked(run, caller_pane)
        workspace = run.workspace
        target = run.parked["pane"] || @panes.pane_of(run.id) || run.pane
        unless caller_in_pane?(workspace, caller_pane, target)
          return release_park(run) if @panes.main_turn_over?(workspace, target)
          return end_park(run, "pane_gone", "pane #{target} of '#{workspace}' is gone, so nothing was typed") if @panes.pane_gone?(target, workspace: workspace)
          return end_park(run, "not_an_agent", "the agent in pane #{target} has exited, so nothing was typed") if @panes.agent_gone?(workspace, target)
        end
        return unless WorkflowEngine.parked(run.to_h, @clock.call) == :expired
        checking = run.current_step&.state == "checking"
        end_park(run, "parked_timeout", WorkflowEngine.park_timeout_message(target, checking: checking))
      end

      # A release that raised would raise again on every tick, and with proof ahead of
      # expiry would never reach the limit, so any failure ends the park.
      def release_park(run)
        released = @engine.release_park(run.id, run.parked["id"], actor: "daemon")
        unchanged = released && released["unchanged"]
        @error_output.puts "workflow: the parked resume of run #{run.id} did nothing: #{unchanged}" if unchanged
        nil
      rescue Workspace::Error => e
        unless RUN_ENDED_CODES.include?(e.code)
          @error_output.puts "workflow: the parked resume of run #{run.id} failed: #{first_line(e)}"
          end_park(run, e.code.to_s, first_line(e), **gone_answer(run, e.code.to_s))
        end
      rescue => e
        @error_output.puts "workflow: the parked resume of run #{run.id} failed: #{first_line(e)}"
        end_park(run, "error", first_line(e))
      end

      # A no_such_pane is asked of tmux again, outside the run lock, before it reads as pane_gone.
      def gone_answer(run, code)
        return {} unless code == "no_such_pane"
        target = run.parked["pane"] || @panes.pane_of(run.id) || run.pane
        {gone: @panes.pane_gone?(target, workspace: run.workspace)}
      end

      def end_park(run, code, message, **gone)
        @engine.park_failed(run.id, run.parked["id"], code: code, message: message, actor: "daemon", **gone)
        nil
      rescue Workspace::Error => e
        park_not_ended(run, e) unless RUN_ENDED_CODES.include?(e.code)
      rescue => e
        park_not_ended(run, e)
      end

      def park_not_ended(run, error)
        @error_output.puts "workflow: could not end the parked resume of run #{run.id}: #{first_line(error)}"
        nil
      end

      def first_line(error)
        error.message.lines.first.to_s.scrub.strip
      end

      def under?(pane_pid)
        @process_tree.snapshot.ancestors(@pid).any? { |process| process[:pid] == pane_pid }
      rescue Workspace::Error, SystemCallError
        false
      end

      def calling_agent
        holder = @lock_holder.current
        holder && {"pid" => holder[:pid], "started" => holder[:started]}
      rescue Workspace::Error
        nil
      end

      # The step a pane's binding was made for, when it records one; the caller of a verb that acts on a step reads it
      # so a fan_out sibling's pane acts on its own step. Nil for an unbound pane or no pane.
      def step_kwarg(step) = step ? {step: step} : {}

      # The step a `step done` report is about: the sibling --step names, when this pane is bound to a fan_out
      # group whole; else the pane's own bound step (today's reading), or --step when the pane is bound to no
      # step. A group-bound pane must name a sibling of its own group — missing or out of group is the same
      # refusal, because the pane has no step of its own to fall back to.
      def report_step(run_id, pane, step)
        bound_group = @panes.respond_to?(:group_on) ? @panes.group_on(pane) : nil
        return caller_step(pane) || step if bound_group.nil?
        siblings = WorkflowDefinition.group_steps(@store.run(run_id).definition)[bound_group] || []
        return step if siblings.include?(step)
        named = siblings.any? ? " (one of #{siblings.join(", ")})" : ""
        raise UsageError, "This pane is bound to the fan_out group #{bound_group} of run #{run_id}, not to one step. " \
          "Report a sibling of the group with --step SIBLING#{named}, and end your turn once every sibling is reported."
      end

      def caller_step(pane)
        return nil if pane.nil? || pane.to_s.empty? || !@panes.respond_to?(:step_on)
        @panes.step_on(pane)
      end

      # The run a step report or `step status` works on: the one +run_id+ names, else the calling
      # pane's binding, else — for a process the binding can't name, a subagent's or background
      # run's shell with no `$TMUX_PANE` — the one going run whose worktree is +cwd+. Several going
      # runs in the checkout is {#ambiguous_run_error}; none keeps the `not_bound` refusal. The
      # pane's binding is read whatever +run_id+ is, so a review pane is refused and a step-scoped
      # (fan-out) pane keeps its own step.
      def report_run!(run_id, pane, cwd)
        bound = pane && !pane.empty? && @panes.bound_on(pane)
        refuse_review_pane!(pane, bound)
        return run_id if run_id && !run_id.empty?
        return bound[:run_id] if bound
        going = cwd.to_s.empty? ? [] : @store.going.select { |run| same_path?(run.worktree, cwd) }
        if going.length > 1
          raise Workspace::Error.new("Several workflow runs are going in this checkout (#{cwd}): #{ambiguous_run_rows(going).map { |each| each["id"] }.join(", ")}. " \
            "Pass the RUN id to name one.",
            code: "ambiguous_run", details: {"workspace" => cwd, "runs" => ambiguous_run_rows(going)})
        end
        return going.first.id if going.length == 1
        raise Workspace::Error.new("This pane is not bound to a workflow run#{" (not inside tmux)" if pane.nil? || pane.empty?}.",
          code: "not_bound", details: {"pane" => pane})
      end

      def refuse_review_pane!(pane, bound)
        return unless bound && bound[:role] == "reviewer"
        raise Workspace::Error.new("This pane reviews run #{bound[:run_id]}; the step is the author\x27s, so a review pane has no step to report or read. Write your verdict file for this round and end your turn.",
          code: "review_pane_bound", details: {"pane" => pane, "run_id" => bound[:run_id]})
      end

      def same_path?(first, second)
        return false if first.nil? || first.empty? || second.nil? || second.empty?
        File.realpath(first) == File.realpath(second)
      rescue SystemCallError
        false
      end

      # Where the dry-run line says the run would start.
      def dry_run_pane_words(pane_id, find_pane)
        return " in pane #{pane_id}" if pane_id
        return ", in the Claude pane --headless finds or starts" unless find_pane
        " (its agent daemon is not running; starting the run starts it and picks the Claude pane)"
      end

      # The dry-run line's note of what the branch filled, empty when it filled nothing.
      def fill_sentence(filled, from)
        return "" if from.empty?
        pull = from.select { |_, source| source == "pull_request" }.keys
        if pull.any?
          number = from["pr"] ? filled["pr"] : filled["task"].to_s[/\A#(\d+)/, 1]
          " Fills #{(WorkflowBranchInputs::FILLABLE & pull).join(" and ")} from pull request ##{number}."
        else
          " Fills #{from.keys.join(" and ")} from branch #{filled["task"].to_s.delete_prefix("Branch ")}."
        end
      end

      # The action row for a run after a transition. A step that could not be
      # started is a failed action, though the run exists and can be resumed.
      def row(run, verb, message: nil, waits: false)
        shown = @status.run(run["id"])["runs"].first
        reason = shown.dig("current", "reason")
        undelivered = reason && reason.dig("details", "kind") == "dispatch"
        wait = waits_for(shown, verb) if waits
        describe(shown, wait_kind: wait&.fetch("kind"))
        @output.puts message if message
        result = {"workspace" => run["workspace"], "outcome" => (undelivered && verb != "unchanged") ? "failed" : verb, "reason" => reason&.fetch("code"),
                  "message" => (undelivered && verb != "unchanged") ? reason.dig("details", "message") : message, "run" => shown}
        return result unless waits
        @output.puts wait["text"] if wait && wait["kind"] != "nothing"
        result.merge("waits" => wait)
      end

      # What a run waits for after a resume, as one plain sentence: a park (with its expiry), a retry backoff, a pane that
      # looked busy, or, when the resume did nothing and nothing else is pending, nothing. nil when the resume went through.
      def waits_for(shown, verb)
        current = shown["current"]
        if (parked = current["parked"])
          {"kind" => "parked", "pane" => parked["pane"], "expires_at" => parked["expires_at"],
           "text" => "The run waits for the turn in pane #{parked["pane"]} to end, then the agent daemon carries out the resume; the park expires at #{clock_time(parked["expires_at"])}."}
        elsif current.dig("reason", "code") == "retry_backoff"
          details = current["reason"]["details"]
          {"kind" => "backoff", "until" => details["until"],
           "text" => "The run waits out its retry backoff: step #{TerminalText.escape(details["to"].to_s)} starts again at #{clock_time(details["until"])}."}
        elsif current["refusal"]
          {"kind" => "pane_busy", "pane" => shown["pane"], "text" => "The run waits for its pane: #{refusal_text(current["refusal"], pane: shown["pane"])}."}
        elsif verb == "unchanged"
          {"kind" => "nothing", "text" => "The run waits for nothing, so there is nothing for a resume to do."}
        end
      end

      # Refuses a pause verb from where the run's own agent runs. A finished run is left for the engine to refuse.
      def refuse_pause_caller!(run, caller_pane, verb, subject)
        stored = @store.run(run)
        refuse_caller!(stored, caller_pane, verb, subject) unless WorkflowRunStore::TERMINAL_STATES.include?(stored.state)
      end

      def pause_message(run, interrupted, interrupt, reason, warning = nil)
        lines = ["Paused. Nothing new starts; a turn under way goes on and the run holds when it ends."]
        lines[0] = "Paused and interrupted the agent. Nothing new starts." if interrupted
        lines[0] = "Paused, but the agent was not interrupted: no working agent was found in the run's own pane. Nothing new starts." if interrupt && !interrupted
        lines[0] = "Paused, but the interrupt keys could not be pressed. Nothing new starts." if interrupt && !interrupted && warning
        lines << "warning: #{TerminalText.escape(warning)}" if warning
        lines << "Reason: #{TerminalText.escape(reason)}" unless reason.to_s.strip.empty?
        lines << "Run `workspace workflow unpause #{run}` to let it go on."
        lines.join("\n")
      end

      def unpause_message(unpaused)
        lines = [UNPAUSE_ACTIONS.fetch(unpaused["action"], "Unpaused.")]
        lines << "warning: #{TerminalText.escape(unpaused["warning"])}" if unpaused["warning"]
        lines.join("\n")
      end

      # +wait_kind+ names the wait sentence printed after it, so its facts are not printed twice.
      def describe(run, wait_kind: nil)
        current = run["current"]
        where = %w[completed cancelled failed].include?(run["state"]) ? "" : "  step #{current["step"]}#{" (attempt #{current["attempt"]})" if current["attempt"]}, #{current["state"]}"
        @output.puts "#{run["id"]}  #{run["workflow"]}  #{run["workspace"]}  #{run["state"]}#{where}"
        describe_siblings(run, current["step"]) unless where.empty?
        if run["definition_path"]
          source = run["definition_source"] ? "#{TerminalText.escape(run["definition_source"])}, " : ""
          @output.puts "  definition: #{source}#{TerminalText.escape(run["definition_path"])}"
        end
        reason = current["reason"]
        @output.puts "  #{reason["code"]}: #{reason_text(reason)}" if reason && !(reason["code"] == "retry_backoff" && wait_kind == "backoff")
        current["flags"].each { |flag| @output.puts "  flag: #{flag}" }
        @output.puts "  cancel reason: #{TerminalText.escape(run["cancel_reason"])}" if run["state"] == "cancelled" && run["cancel_reason"]
        # A hold for the agent's input already says what it reported; any other reason gets the report on its own line.
        reported = WorkflowReportedStatus.words(current["status_report"])
        @output.puts "  reported: #{TerminalText.escape(reported)}" if reported && !(reason && reason["code"] == "waiting_agent_input")
        @output.puts "  #{infra_retry_text(current["infra_retry"], paused: reason&.fetch("code", nil) == "paused")}" if current["infra_retry"]
        if (deadline = run["deadline"])
          @output.puts "  time: #{deadline["clock"]} #{Duration.humanize(deadline["used"].to_f)} of #{Duration.humanize(deadline["limit"].to_f)}"
        end
        if (budget = run["budget"])
          live = budget["live"]
          spent = budget["used"] + (live || 0)
          @output.puts "  tokens: spent #{format_tokens(spent).sub(".0M", "M")} of #{format_tokens(budget["allowance"]).sub(".0M", "M")}#{" (live)" if live}"
        end
        describe_turn_failed(current["turn_failed"]) if current["turn_failed"]
        describe_turn_stuck(current)
        @output.puts "  refused: #{refused_text(current, run["pane"])}" if current["refusal"] && wait_kind != "pane_busy"
        describe_review(current["review"]) if current["review"]
        parked = current["parked"]
        @output.puts "  parked: pane #{parked["pane"]} until #{parked["expires_at"]}; carried out once that pane's turn ends" if parked && wait_kind != "parked"
        @output.puts "  recovery: #{TerminalText.escape(reason["recovery"])}" if reason && reason["recovery"]
        puts_actions(reason["actions"]) if reason
        Array(run["guard_warnings"]).each { |each| @output.puts "  warning: #{each["code"]} at step #{each["step"]} (attempt #{each["attempt"]}): #{each["message"]}" }
      end

      # One line for each fan_out sibling under way that is not the cursor's step, from its `steps` entry ({WorkflowStatus}
      # gives a sibling under way its own `attempt`, `reason` and `flags`): `sibling ID (attempt N), STATE`, then its
      # reason in words and its flags. A run with no group prints none.
      def describe_siblings(run, cursor)
        Array(run["steps"]).each do |entry|
          next unless entry.is_a?(Hash) && entry["group"] && entry.key?("flags") && entry["id"] != cursor
          reason = entry["reason"]
          said = reason ? ": #{reason["code"]}: #{reason_text(reason)}" : ""
          @output.puts "  sibling #{entry["id"]}#{" (attempt #{entry["attempt"]})" if entry["attempt"]}, #{entry["state"]}#{said}"
          Array(entry["flags"]).each { |flag| @output.puts "    flag: #{flag}" }
          describe_turn_stuck(entry, indent: "    ")
        end
      end

      def puts_actions(actions)
        actions.each { |action| @output.puts "    workspace #{action["action"]} #{(action["args"] + needed(action)).join(" ")}" }
      end

      # The hung turn of a step that waits on its agent, and the commands that help. A step held by a reason has the hang
      # in {#reason_text} and its commands after the reason.
      def describe_turn_stuck(current, indent: "  ")
        hang = WorkflowStatus.hung_turn(current) unless current["reason"]
        return unless hang
        @output.puts "#{indent}turn hung: #{hung_text(hang)}"
        puts_actions(hang["actions"])
      end

      def hung_text(hang) = TerminalText.escape(WorkflowStatus.hung_advice(hang))

      # A refused continue line. When the hang it was refused for is printed already, only that the line waits.
      def refused_text(current, pane)
        return "the next line was not typed" if WorkflowStatus.hung_turn(current) && current["refusal"]["reason"] == WorkflowTurnStuck::CAUSE
        refusal_text(current["refusal"], pane: pane)
      end

      # The automatic restart of a stalled step in words, from the status row's `infra_retry`: `step restarts on its own:
      # restart 1 of 2 in 4m` (`due now` once its time has come), `step restart held (run paused): restart 1 of 2; ...`,
      # `restarting the step now (restart 1 of 2)`, and once given up `automatic restarts used up (agent exited): ...`
      # (`automatic restart stopped (agent exited): WHY` for any other reason).
      def infra_retry_text(info, paused: false)
        count = "restart #{info["n"]} of #{info["max"]}"
        case info["state"]
        when "restarting" then "restarting the step now (#{count})"
        when "exhausted"
          cause = WorkflowStatus.infra_cause_words(info["cause"])
          if info["reason"] == "retries_spent"
            "automatic restarts used up (#{cause}): resume, resume --restart-step, or cancel"
          else
            "automatic restart stopped (#{cause}): #{WorkflowStatus.infra_reason_words(info["reason"])}"
          end
        else
          due = begin
            Time.iso8601(info["due"].to_s)
          rescue ArgumentError
            nil
          end
          left = due ? (due - @clock.call).ceil : 0
          if paused then "step restart held (run paused): #{count}; unpause the run to continue"
          elsif left > 0 then "step restarts on its own: #{count} in #{Duration.humanize(left)}"
          else "step restarts on its own: #{count} due now"
          end
        end
      end

      # The failed agent turn of a running step: how long ago and how far recovery has got, all from the status row.
      def describe_turn_failed(failed)
        since = begin
          Time.iso8601(failed["since"].to_s)
        rescue ArgumentError
          nil
        end
        ago = since ? " #{Duration.humanize([@clock.call - since, 0].max)} ago" : ""
        recovery = if failed["gave_up"] then "recovery gave up"
        elsif failed["attempts"] then "recovery #{failed["attempts"]} of #{failed["max_attempts"]}"
        else "no recovery"
        end
        @output.puts "  turn failed#{ago} (#{recovery})"
      end

      # The round of a step being reviewed: which round of how many, the verdicts so far, who is still out, and where.
      # Everything comes from the run file, so each value is escaped for a terminal.
      def describe_review(review)
        escape = ->(value) { TerminalText.escape(value.to_s) }
        round = "round #{review["round"]} of #{review["max_rounds"]}"
        if review["rounds_spent"]
          round += ", every round spent; no further round starts"
        else
          round += ", stopped; a resume starts round #{review["next_round"]}" if review["stopped"]
          round += ", held (#{escape.call(review["held"])}); it starts as round #{review["next_round"]}" if review["held"]
        end
        round += ", running again for #{review["rerun"].map(&escape).join(", ")}" if review["rerun"].is_a?(Array) && !review["rerun"].empty?
        pending = review["pending"].empty? ? "" : ", waiting for #{review["pending"].map(&escape).join(", ")}"
        where = review["pane"] ? ", review pane #{escape.call(review["pane"])}" : ""
        @output.puts "  review: #{round}; #{review["approvals"]} of #{review["need"]} approvals#{pending}#{where}"
        @output.puts "    refused: #{refusal_text(review["refusal"], pane: review["pane"])}" if review["refusal"]
        review["reviews"].each do |row|
          @output.puts "    #{escape.call(row["reviewer"])}: #{escape.call(row["verdict"] || "no verdict#{" (#{row["problem"]})" if row["problem"]}")}#{" [#{escape.call(row["isolation"])}]" if row["isolation"]}"
        end
      end

      CHANGED_BY_WORDS = {"screen" => "judged from the pane's screen", "restore" => "read back after a daemon restart",
                          "turn_failed" => "its last turn failed"}.freeze

      # A pane_busy refusal in plain words, the same in attempts and status:
      # `the next line was not typed because pane %3 looked busy: working since 12:01:02, judged from the pane's screen`.
      # A pane whose turn was marked as hung (reason `turn_stuck`) `looked hung` instead.
      # Every value comes from a stored run, so the text is escaped for a terminal.
      def refusal_text(refusal, pane: nil)
        facts = refusal_facts(refusal)
        head = "the next line was not typed because #{pane ? "pane #{pane}" : "the pane"} looked #{(refusal["reason"] == "turn_stuck") ? "hung" : "busy"}"
        TerminalText.escape(facts ? "#{head}: #{facts}" : head)
      end

      # What the pane showed, without the sentence around it; nil when nothing was recorded.
      def refusal_facts(refusal)
        seen = refusal["seen"].is_a?(Hash) ? refusal["seen"] : {}
        facts = []
        facts << [seen["state"], ("since #{clock_time(seen["state_since"])}" if seen["state_since"])].compact.join(" ") if seen["state"]
        facts << (CHANGED_BY_WORDS[seen["changed_by"]] || "reported by the agent's #{seen["changed_by"]} hook") if seen["changed_by"]
        facts << "its last turn failed#{" (#{seen["turn_failed_kind"]})" if seen["turn_failed_kind"]}" if seen["turn_failed"]
        if seen["turn_stuck"]
          facts << "marked as hung#{" at #{clock_time(seen["turn_stuck_since"])}" if seen["turn_stuck_since"]}"
          facts << "no events since #{clock_time(seen["last_event_at"])}" if seen["last_event_at"]
        end
        facts << "read after the refusal" if seen["read_after"]
        facts << refusal["reason"].to_s if facts.empty? && refusal["reason"]
        facts.uniq.join(", ") unless facts.empty?
      end

      def clock_time(iso)
        Duration.clock_time(iso)
      end

      # What a person has to supply, shown as an upper-case placeholder where it goes.
      def needed(action)
        action["needs"].flat_map { |need| [need["flag"] || "--", need["name"].upcase] }
      end

      def budget_sentence(details)
        minimum = details["uncounted"].to_i.positive? ? " (at least; #{details["uncounted"]} ended attempt#{"s" unless details["uncounted"] == 1} or review round#{"s" unless details["uncounted"] == 1} not counted)" : ""
        "#{delimit(details["used"])} of #{delimit(details["allowance"])} tokens#{minimum}  (resume --extra-tokens #{details["suggested"]}#{" --extra-time #{Duration.flag(details["run_timed_out"]["suggested"])}" if details["run_timed_out"].is_a?(Hash)})"
      end

      def deadline_sentence(details)
        "the run has used #{Duration.humanize(details["used"].to_f)} of its #{Duration.humanize(details["limit"].to_f)} time limit  (resume --extra-time #{Duration.flag(details["suggested"])})"
      end

      def delimit(number)
        number.to_s.reverse.scan(/\d{1,3}/).join(",").reverse
      end

      # A reason in words. With a hung turn in the pane its line goes to, that leads and the stored failure follows,
      # without its message when that says the same.
      def reason_text(reason)
        hang = WorkflowStatus.hung_turn("reason" => reason)
        return stored_reason_text(reason) unless hang
        stored = hang["said"] ? "step #{reason["details"]["step"]} could not be started (#{reason["details"]["error"]})" : stored_reason_text(reason)
        "#{hung_text(hang)} #{stored.sub(/\A[a-z]/, &:upcase)}"
      end

      def stored_reason_text(reason)
        details = reason["details"]
        case reason["code"]
        when "waiting_lock"
          holder = details["holder"]
          who = if holder["run_id"]
            "run #{holder["run_id"]}#{" (step #{holder["step"]})" if holder["step"]}#{" in #{holder["workspace"]}" if holder["workspace"]}"
          else
            "#{(holder["kind"] == "process") ? "the dev environment" : "an agent"}#{" in #{holder["worktree"]}" if holder["worktree"]} (pid #{holder["pid"]})"
          end
          "queued for #{details["resource"]}, #{details["position"]} of #{details["total"]}, held by #{who}"
        when "waiting_you"
          case details["kind"]
          when "gate" then "step #{details["step"]} passed and waits for approval#{" (#{details["artifacts"].join(", ")})" if details["artifacts"].any?}"
          when "prompt" then "#{"review " if details["role"] == "reviewer"}pane #{details["pane"]} is waiting for an answer#{": #{details["message"]}" if details["message"]}"
          when "permission"
            asked = [details["tool"], details["summary"]].compact.reject { |each| each.to_s.empty? }.join(" ")
            asked = details["message"].to_s if asked.empty?
            "#{"review " if details["role"] == "reviewer"}pane #{details["pane"]} is waiting for a permission answer#{": #{TerminalText.escape(asked)}" unless asked.empty?}"
          when "ask" then "open question #{details["ask"]}: #{details["question"]}"
          when "delivery" then "step #{details["step"]}'s line was on its way to pane #{details["pane"]} when the process typing it stopped; the agent may not have it"
          else "step #{details["step"]} could not be started (#{details["error"]}): #{details["message"]}#{"; the pane showed #{refusal_facts(details)}" if details["seen"].is_a?(Hash) && refusal_facts(details)}"
          end
        when "waiting_agent_input"
          "step #{details["step"]}'s agent says it #{(details["state"] == "stuck") ? "is stuck" : "needs input"}#{": #{TerminalText.escape(details["detail"].to_s)}" unless details["detail"].to_s.empty?}"
        when "turn_ended_incomplete"
          stale = Array(details["stale"])
          # Task types and ids come from a stored run, so they are escaped like any text printed to a terminal.
          tasks = Array(details["background_tasks"]).grep(Hash).map { |task| TerminalText.escape("#{task["type"]} #{task["id"]}") }
          ["the turn ended", ("without #{details["missing"].join(", ")}" if details["missing"].any?),
            ("with #{stale.join(", ")} left by an earlier attempt and not written again" if stale.any?),
            ("with #{Array(details["invalid"]).map { |each| "#{each["file"]} (#{PRODUCES_PROBLEMS.fetch(each["rule"], each["rule"])})" }.join(", ")}" if Array(details["invalid"]).any?),
            ("and background tasks were still listed after 90 minutes: #{tasks.join(", ")}" if tasks.any?)].compact.join(" ")
        when "failed_check"
          text = failed_check_text(details)
          again = repeat_text(details)
          # An agent's summary often ends its own sentence.
          again ? "#{text}#{"." unless text.match?(/[.?!]\s*\z/)} #{again}" : text
        when "budget_spent"
          "step #{details["step"]} was not started: #{budget_sentence(details)}"
        when "run_timed_out"
          "step #{details["step"]} was not started: #{deadline_sentence(details)}"
        when "retry_backoff"
          "step #{details["step"]} failed; step #{details["to"]} starts again at #{details["until"]} (after #{details["seconds"].to_f.round} seconds), or sooner with a resume"
        when "pane_gone" then "pane #{details["pane"]} of #{details["workspace"]} is not running#{": #{details["message"]}" if details["message"]}"
        when "review_no_change"
          "step #{details["step"]}'s review round #{details["round"]} was not delivered: the retry changed nothing the review reads since round #{details["rejected_round"]} rejected it; " \
            "resume to review it as it is, or resume --from #{details["step"]} to run the step again"
        when *WorkflowTransitions::REVIEW_STOPS then "step #{details["step"]}'s review round #{details["round"]} stopped#{": #{TerminalText.escape(details["problem"].to_s)}" if details["problem"]}"
        else details.to_s
        end
      end

      # "This is the same failure twice: attempt 1 (log PATH), attempt 2 (log PATH)" for a stop on a repeat, else nil.
      def repeat_text(details)
        return nil unless details["repeated"] == true
        again = WorkflowTransitions.repeat_words(details["repeated_attempts"])
        return nil unless again
        each = details["repeated_attempts"].grep(Hash).map do |entry|
          "attempt #{TerminalText.escape(entry["attempt"].to_s)}#{" (log #{TerminalText.escape(entry["log"].to_s)})" if entry["log"]}"
        end
        "This is #{again}: #{each.join(", ")}"
      end

      def failed_check_text(details)
        if details["cause"] == "reported"
          "step #{details["step"]} was reported failed#{": #{details["summary"]}" if details["summary"]}"
        elsif details["cause"] == "timeout"
          "step #{details["step"]} ran past its #{details["timeout"]} second time limit and was failed by the sweep"
        elsif details["cause"] == "permission_wait"
          "step #{details["step"]} was failed by the sweep: pane #{details["pane"]} waited at #{details["screen"] ? "a waiting screen" : "a permission dialog"} nobody answered#{" for #{details["waited"]} seconds" if details["waited"]}. Deny or close it (or stop the agent) before you resume the run: allowed, the old attempt carries on without the run's locks and its work is ignored"
        elsif details["cause"] == "require"
          "step #{details["step"]} failed #{details["code"]}: #{TerminalText.escape(details["detail"].to_s)}"
        elsif details["cause"] == "before"
          "step #{details["step"]} was not started: its #{TerminalText.escape(WorkflowTransitions.before_check_text(details))}"
        else
          "step #{details["step"]}'s check #{details["timed_out"] ? "ran past its time limit" : "exited #{details["exit_code"].inspect}"}; log: #{details["log"]}"
        end
      end
    end
  end
end
