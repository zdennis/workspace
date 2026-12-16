require "fileutils"
require "shellwords"

module Workspace
  module Commands
    # `workflow start`: makes a workspace from a ref or a prompt, then runs a workflow in it.
    # This part reads the ref and the ticket, derives the branch, seeds the definition's
    # inputs and runs every check `workflow run` would make against the project's main
    # checkout, so a refusal leaves nothing behind. `dry_run` stops there. The creating
    # half is {#start_workspace}.
    #
    # An agent that starts in a checkout loads that checkout's CLAUDE.md and hooks, so a
    # fork's code is refused (`fork_pull_request`) before anything is made: a pull request
    # unless `gh` says it is not from another repository, and a reused or adopted branch that
    # tracks another repository or is a `pr-N` checkout of a fork's pull request.
    class WorkflowStart
      # Where a ticket's body goes in the new checkout, under the checkout.
      TICKET_DIR = File.join(".workflow", "tickets").freeze

      # What the checks settled on, which the creating half works from.
      #
      # @!attribute definition [Workspace::WorkflowDefinition]
      # @!attribute ref [Workspace::StartRef::Ref, nil] the resolved ref; nil for a prompt
      # @!attribute branch [String] the branch the workspace works on
      # @!attribute project [Workspace::StartRef::Project] the project and its main checkout
      # @!attribute path [String] where the checkout is (or would be)
      # @!attribute would_create [Boolean] false when an existing workspace is reused
      # @!attribute inputs [Hash{String=>String}] the inputs, seeded; +spec+ names the file the creating half writes
      # @!attribute ticket [Hash, nil] +key+, +title+, +url+ and +body+ of the ticket read
      # @!attribute spec_path [String, nil] the file the ticket body is written to
      # @!attribute checked [Hash] {Workspace::WorkflowEngine#preflight}'s answer
      # @!attribute warnings [Array<String>]
      # @!attribute prompt [String, nil] the --prompt text
      # @!attribute checkout [String, nil] the ref `start` is given; a bare `#N` names the repository `gh pr view` read
      Plan = Struct.new(:definition, :catalog_project, :ref, :branch, :project, :path, :would_create, :inputs, :ticket, :spec_path, :checked, :warnings, :prompt, :checkout, keyword_init: true)

      # Where `workflow start` was called from, when the ref is to run in that checkout.
      #
      # @!attribute workspace [String] the workspace of the checkout
      # @!attribute path [String] the checkout's path
      # @!attribute caller_pane [String, nil] the pane the command runs in (`$TMUX_PANE`)
      Here = Struct.new(:workspace, :path, :caller_pane, keyword_init: true)

      # @param catalog [Workspace::WorkflowCatalog]
      # @param workflow_defaults [Workspace::WorkflowDefaults] the id to use when none is named
      # @param engine [Workspace::WorkflowEngine] checks the run would pass, through #preflight
      # @param start_ref [Workspace::StartRef]
      # @param ticket_source [Workspace::TicketSource]
      # @param git [Workspace::Git]
      # @param project_config [Workspace::ProjectConfig] names the project's and its worktrees' workspaces, as `start` does
      # @param workflow_project [Workspace::WorkflowProject] says which project's workflow definitions a checkout reads
      # @param start [Workspace::Commands::Start] makes the workspace, through #payload
      # @param workflow [Workspace::Commands::Workflow] starts the run
      # @param readiness [Workspace::AgentReadiness] waits for the new workspace's agent
      # @param tmux [Workspace::Tmux] names the workspace's session
      # @param agent_commands [Workspace::AgentCommands] finds the agent in a pane
      # @param excludes [Workspace::GitExclude] keeps `.workflow/` out of `git status`
      # @param ssh_hosts [Workspace::SshHostResolver] names the real host behind an ssh remote's host alias
      # @param router [Workspace::WorkflowRouter] picks the workflow for `--ref`
      # @param repo_remote [Workspace::RepoRemote, nil] reads remote URLs; built over +ssh_hosts+ when nil
      # @param new_checkout_commit [Workspace::NewCheckoutCommit] names the commit a worktree still to be made will hold, where a workflow's needed files are judged
      # @param start_file_copies [Workspace::StartFileCopies] lists the files `start` will copy into the worktree
      # @param output [IO]
      def initialize(catalog:, workflow_defaults:, engine:, start_ref:, ticket_source:, git:, project_config:, workflow_project:, start:, workflow:, readiness:, tmux:, agent_commands:, excludes:, ssh_hosts:, router:, new_checkout_commit:, start_file_copies:, repo_remote: nil, output: $stdout)
        @catalog = catalog
        @workflow_defaults = workflow_defaults
        @engine = engine
        @start_ref = start_ref
        @ticket_source = ticket_source
        @git = git
        @project_config = project_config
        @workflow_project = workflow_project
        @start = start
        @workflow = workflow
        @readiness = readiness
        @tmux = tmux
        @agent_commands = agent_commands
        @excludes = excludes
        @repo_remote = repo_remote || RepoRemote.new(ssh_hosts: ssh_hosts)
        @router = router
        @new_checkout_commit = new_checkout_commit
        @start_file_copies = start_file_copies
        @output = output
      end

      # @param id [String, nil] the workflow; nil takes it from config (`workflows.by_ref.<kind>`, then `workflows.default`), or from the router with +route+
      # @param ref [String, nil] a JIRA key or URL, pull request, issue or branch; with a nil +id+ it is never read as an id
      # @param positional [String, nil] the lone argument whose meaning is not settled: a known workflow id is the id,
      #   else it is the ref (a branch-shaped one with a prompt stays an unknown id)
      # @param prompt [String, nil] free text: the task, and the branch's name when there is no ref
      # @param branch [String, nil] the branch to use with a prompt and no ref
      # @param slug [Boolean] add the ticket title's words to a JIRA or issue branch, as `start --slug`
      # @param inputs [Hash{String=>String}] values from `--input`; they win over anything seeded
      # @param note [String, nil] added to every step's instructions
      # @param base [String, nil] the branch a new branch starts from
      # @param headless [Boolean]
      # @param agent_kind [String, nil]
      # @param prompt_timeout [Numeric, nil] seconds to wait for the agent
      # @param dry_run [Boolean] check everything and create nothing
      # @param here [Here, nil] run in this checkout instead of making one; the ref's checkout must be the same directory
      # @param force [Boolean] start although the workflow's `applies_to:` leaves out the ref's kind
      # @param derived_branch [String, nil] the branch name for a prompt start, picked by the caller (`go`); unlike +branch+ it is still a derived name, so an existing branch of that name is refused with `branch_exists`
      # @param own_branch [String, nil] a branch the caller names for a prompt start (the work queue's worktree items, through `go` or directly): used like +branch+, an existing branch or worktree of that name is reused, but the prompt is never read for a ref and it needs no prompt or inputs; with +ref+ it is a usage error
      # @param file [String, nil] a workflow definition file to run instead of an installed one (`--file`); read through
      #   {Workspace::WorkflowCatalog#load_file}, so it names no id, ref router or positional workflow
      # @param root [String, nil] the checkout to read the project, catalog and branches from; nil reads the process's own (`@git.root`)
      # @param route [Boolean] +id+ is not given: {Workspace::WorkflowRouter} picks it from the ref's kind (`--ref`); the row
      #   then has "routed" ("ref", "kind", "workflow", "source", "scope", "key")
      # @return [Hash{String=>Object}] the action row: outcome "dry_run" with "workflow", "step", "project",
      #   "branch", "path", "would_create", "inputs", "packs", "warnings" and, "ticket" (nil when none was read)
      # @raise [Workspace::UsageError] no ref and no prompt, both a ref and a branch, an empty slug, an invalid branch name,
      #   a +file+ that can't be read, or a +file+ given with an id, a positional or +route+
      # @raise [Workspace::Error] code `unknown_workflow`, `no_default_workflow`, `invalid_workflow_default` (`--ref`), `workflow_not_for_ref`, `ticket_not_found`, `ticket_source_unavailable` (always for a pull
      #   request), `fork_pull_request`, `branch_exists`, or {Workspace::WorkflowEngine#preflight}'s (`input_required`,
      #   `workflow_needs_unmet`, `workflow_command_unset`, `invalid_input`, and `dirty_worktree` for a reused or adopted checkout); with +here+,
      #   `branch_exists` when the ref's checkout is not the one it runs in; for a workflow that needs files and a new
      #   branch, `unknown_base` when git can't find +base+ or the default branch
      def call(id: nil, ref: nil, positional: nil, prompt: nil, branch: nil, slug: false, inputs: {}, note: nil, base: nil, headless: false,
        agent_kind: nil, prompt_timeout: nil, dry_run: false, here: nil, force: false, route: false, derived_branch: nil, own_branch: nil, file: nil, root: nil)
        prompt = prompt.to_s.strip
        prompt = nil if prompt.empty?
        root ||= @git.root
        project = catalog_project(root)
        raise Workspace::UsageError, "--file takes the place of the workflow ID: use `workflow start --file PATH REF`." if file && (id || positional || route)
        id, ref = split(id, ref, positional, prompt, project) unless file
        raise Workspace::UsageError, "own_branch names the branch for a prompt; with a REF the branch comes from the ref." if ref && own_branch
        branch ||= own_branch
        warnings = []
        routed = nil
        ref = ref_from_prompt(prompt, root, warnings, id: id, file: file) if ref.nil? && prompt && !own_branch
        # A named id's unknown_workflow outranks the usage errors of the chain below; a default is
        # read only after they pass. The prompt's own refusals above (two refs) outrank it all.
        if file
          definition = load_file!(file, project, warnings)
          id = definition.id
          check_usage!(ref, prompt, branch, definition: definition, inputs: inputs, own: own_branch)
          where = locate_project(root)
        elsif route
          check_usage!(ref, prompt, branch, own: own_branch)
          where = locate_project(root)
          id, routed = route_ref(ref, root: root, force: force, dry_run: dry_run)
          definition = @catalog.find(id, project: project)
        elsif id
          definition = @catalog.resolve(id, project: project)
          # A file path positional names the workflow its definition does, as `--file` does, and
          # carries the same warning when an installed definition of that id shadows it.
          shadow = file_shadow(definition, project) if definition.source == "file"
          warnings << shadow if shadow
          id = definition.id
          check_usage!(ref, prompt, branch, definition: definition, inputs: inputs, own: own_branch)
          where = locate_project(root)
        else
          check_usage!(ref, prompt, branch, own: own_branch)
          where = locate_project(root)
          id = default_id(ref, project)
          definition = @catalog.find(id, project: project)
          warnings = read_as_branch(ref, id, project) if positional
        end
        plan = keeping_warnings(warnings) { plan(definition, ref: ref, prompt: prompt, branch: branch, slug: slug, inputs: inputs, agent_kind: agent_kind, warnings: warnings, here: here, force: force, catalog_project: project, derived_branch: derived_branch, base: base, **where) }
        row = if here
          run_here(plan, here, note: note, dry_run: dry_run)
        elsif dry_run
          dry_run_row(id, plan)
        else
          start_workspace(plan, root: root, note: note, base: base, headless: headless, agent_kind: agent_kind, prompt_timeout: prompt_timeout, slug: slug)
        end
        routed ? row.merge("routed" => routed) : row
      end

      # The project whose definitions and project config keys are read: the one the checkout joins, the same answer every
      # other `workflow` reader gets (see {Workspace::WorkflowProject}). nil outside a git checkout (the later checks refuse that).
      #
      # @param root [String, nil] the checkout to read
      # @return [String, nil]
      def catalog_project(root)
        return nil unless root
        @workflow_project.for_directory(root)&.project
      end

      # The checkout's root, the project it belongs to and the project's workspace name.
      #
      # @param root [String, nil] the checkout to read
      # @return [Hash{Symbol=>Object}] +root+, +project+ ({Workspace::StartRef::Project}) and +project_workspace+
      # @raise [Workspace::Error] outside a git repository
      def locate_project(root)
        root or raise Workspace::Error, "workflow start must run inside a git repository."
        project = @start_ref.project(root)
        project_workspace = @project_config.existing_name(project.name) || WorkspaceName.normalize(project.name)
        {root: root, project: project, project_workspace: project_workspace}
      end

      # Refuses a workspace whose agent is not Claude Code: a run's steps have nowhere else to go.
      #
      # @param workspace [String]
      # @param project [String] the project's workspace, whose settings the workspace inherits
      # @return [void]
      # @raise [Workspace::Error] code `workflow_needs_claude`
      def check_agent!(workspace, project:)
        require_claude!(@agent_commands.kind(workspace, project: project))
      end

      # Whether +repo+ (`owner/repo`, any case) on github.com is a repository the project at +root+
      # tracks as origin or upstream. Reads git config only, no network.
      #
      # @param root [String] the project checkout
      # @param repo [String] `owner/repo`
      # @return [Boolean]
      def tracks_repository?(root, repo)
        tracked_repositories(root).include?("github.com/#{repo}".downcase)
      end

      # Refuses a project whose agent is not Claude Code, for a start that makes a new workspace. `go` calls it
      # before it asks for a branch name, so a start that cannot run never waits for one.
      #
      # @param agent_kind [String, nil] the `--agent-kind` override
      # @param project_workspace [String] the project's workspace, whose `agent.kind` is read
      # @return [void]
      # @raise [Workspace::Error] code `workflow_needs_claude`
      def check_agent_kind!(agent_kind, project_workspace:)
        require_claude!(agent_kind || @agent_commands.kind(project_workspace))
      end

      private

      # Runs the workflow in the checkout the command was called from. `plan` has made every
      # check; nothing is made and no agent is waited for.
      def run_here(plan, here, note:, dry_run:)
        refuse_other_checkout!(plan, here) unless same_checkout?(plan.path, here.path)
        write_ticket(plan, plan.spec_path, here.path) unless dry_run
        row = @workflow.run(id: plan.definition.to_h["id"], workspace: here.workspace, worktree: here.path, inputs: plan.inputs, note: note, dry_run: dry_run, caller_pane: here.caller_pane, project: plan.catalog_project, **run_definition(plan))
        row.merge("project" => plan.project.name, "branch" => plan.branch, "path" => here.path, "would_create" => false,
          "ticket" => plan.ticket&.slice("key", "title", "url"), "warnings" => plan.warnings)
      end

      # A path that can't be read counts as a different one.
      def same_checkout?(planned, here)
        planned && File.realpath(planned) == File.realpath(here)
      rescue SystemCallError
        false
      end

      def refuse_other_checkout!(plan, here)
        raise Workspace::Error.new("The checkout for the branch #{plan.branch} is at #{plan.path}, not the one this runs in (#{here.path}).",
          code: "branch_exists", details: {"branch" => plan.branch, "path" => plan.path, "worktree" => @git.worktree_exists?(plan.path)})
      end

      # The definition in a `--file`, read through {WorkflowCatalog#load_file!}, which refuses a file that names
      # no id. An installed definition of the same id is said so in +warnings+ (see {#file_shadow}), since
      # `workflow run ID` and the run's recovery lines read that one, not this file.
      def load_file!(file, project, warnings)
        definition = @catalog.load_file!(file, project: project)
        shadow = file_shadow(definition, project)
        warnings << shadow if shadow
        definition
      end

      # The line saying an installed definition of the id a file names is shadowed by the file: the run
      # uses the file, but `workflow run ID` and the run's recovery lines read the installed one.
      #
      # @param definition [Workspace::WorkflowDefinition] one read from a file
      # @param project [String, nil] the project whose definitions are searched for the id
      # @return [String, nil]
      def file_shadow(definition, project)
        installed = @catalog.locate(definition.id, project: project)
        return unless installed && File.expand_path(installed.last) != definition.path

        "A #{installed.first} definition of #{definition.id} (#{installed.last}) is installed; this run uses #{definition.path} instead, and `workflow run #{definition.id}` would read the installed one."
      end

      # What a run of a file's definition is handed, so `workflow run` does not look the id up again.
      def run_definition(plan)
        (plan.definition.source == "file") ? {definition: plan.definition} : {}
      end

      # A lone positional that names an existing definition file, or is a known workflow, is the
      # workflow argument (an existing file wins over an id lookup, the way every workflow command
      # reads it). Otherwise it is the ref, except that a branch-shaped one beside a prompt stays an
      # id (a mistyped one, `unknown_workflow`).
      def split(id, ref, positional, prompt, project)
        return [id, ref] unless positional
        return [positional, nil] if @catalog.file_argument?(positional)
        return [positional, nil] if @catalog.known?(positional, project: project)
        return [nil, positional] if prompt.nil? || @start_ref.kind(positional) != "branch"

        [positional, nil]
      end

      # The workflow for a ref's kind, and the line saying so. The line goes through the output gate, so
      # `--json` keeps it off stdout; the same facts are the row's "routed".
      def route_ref(ref, root:, force:, dry_run:)
        root or raise Workspace::Error, "workflow start must run inside a git repository."
        resolved = @workflow_project.for_directory(root)
        kind = @start_ref.kind(ref)
        route = @router.route(kind: kind, workspace: resolved&.project, ref: ref, force: force, registered: !resolved.nil?)
        from = (route["definition_source"] == "project") ? " (this project's definition)" : ""
        why = if route["source"] != "default" then "the only workflow that fits #{kind}"
        elsif route["scope"] == "global" then "your global default for #{kind}"
        else "this project's default for #{kind}"
        end
        @output.puts "Routing #{TerminalText.escape(ref)} (#{kind}) to #{route["workflow"]}#{from}, #{why}.#{" Use --dry-run to see the steps." unless dry_run}"
        [route["workflow"], route.merge("ref" => ref).slice("ref", "kind", "workflow", "source", "scope", "key", "definition_source")]
      end

      def check_usage!(ref, prompt, branch, definition: nil, inputs: {}, own: nil)
        # An input-only start (no REF, no prompt) is the person's intent when they named the
        # workflow and passed inputs; the required ones are judged later, by preflight, whose
        # `input_required` names what is missing. Without a named workflow there is no kind to
        # route by, so the bare shape keeps today's refusal.
        raise Workspace::UsageError, "workflow start needs a REF (a ticket, pull request, issue or branch) or --prompt TEXT." if !ref && !prompt && !(definition && !inputs.empty?) && !own
        raise Workspace::UsageError, "--branch names the branch for a --prompt; with a REF, even one the prompt names, the branch comes from the ref." if ref && branch
      end

      # A prompt that names exactly one ref — a GitHub pull request or issue URL, an Atlassian
      # ticket URL or a bare JIRA key, per {RefInText.scan} — starts that ref, the way `go` reads
      # text: a mention of a repository the project does not track is dropped, links beat bare
      # keys, and the whole sentence stays the prompt, so the seeded `task` keeps it. No ref
      # leaves the prompt free text; more than one is refused with the start line that picks one.
      #
      # @param prompt [String]
      # @param root [String, nil] the checkout whose tracked repositories decide a mention
      # @param warnings [Array<String>] the warnings gathered so far, added to
      # @param id [String, nil] the workflow named so far, for the refusal's command
      # @param file [String, nil] the `--file` definition, for the refusal's command
      # @return [String, nil] the ref token, nil when the prompt stays free text
      # @raise [Workspace::UsageError] the prompt names two or more distinct refs
      def ref_from_prompt(prompt, root, warnings, id: nil, file: nil)
        found = RefInText.scan(prompt).reject do |hit|
          next false if hit.repo.nil? || root.nil? || tracks_repository?(root, hit.repo)

          warnings << "#{hit.token} is a repository this project does not track, so it is read as a mention."
          true
        end
        links = found.select(&:link)
        found = links unless links.empty?
        if found.size > 1
          pick = +"workspace workflow start"
          pick << " --file #{Shellwords.escape(file)}" if file
          pick << " #{id}" if id
          pick << " #{Shellwords.escape(found.first.token)} --prompt #{Shellwords.escape(prompt)}"
          details = {"refs" => found.map(&:token), "next" => [pick]}
          details["warnings"] = warnings if warnings.any?
          raise Workspace::UsageError.new("The prompt names #{found.map(&:token).join(" and ")}. Start one of them, with the whole sentence as the prompt: `#{pick}`.",
            details: details)
        end
        found.first&.token
      end

      # The workflow config names for this kind of ref, read for the project's workspace (the
      # worktree isn't known yet).
      # Config is read from the project the checkout is tied to, as `--ref` does: a clone that only shares a
      # project's directory name gets the global keys.
      def default_id(ref, project)
        kind = ref ? @start_ref.kind(ref) : "prompt"
        @workflow_defaults.id_for(kind, workspace: project) || raise_no_default(kind, ref, project)
      end

      # A word that names no workflow reads as a branch, so a mistyped id would otherwise start the
      # configured workflow on a new branch with nothing said.
      def read_as_branch(ref, id, project)
        return [] unless @start_ref.kind(ref) == "branch"

        ["#{ref.inspect} is not a known workflow, so it was read as a branch and #{id} comes from config. Known: #{@catalog.known_ids(project: project).join(", ")}."]
      end

      def raise_no_default(kind, ref, project)
        known = @catalog.known_ids(project: project)
        read_as = ref ? "#{ref.inspect} is not a known workflow, so it was read as a #{kind} ref. " : ""
        raise Workspace::Error.new("#{read_as}No default workflow is set for a #{kind} start. Name one (workspace workflow start ID ...), " \
          "or set one with `workspace config set workflows.default ID` (#{"add `--scope project --name #{project}` for this project only; " if project}" \
          "`workflows.by_ref.#{kind}` sets it for #{kind} starts alone). Known: #{known.join(", ")}.",
          code: "no_default_workflow", details: {"kind" => kind, "ref" => ref, "known" => known}.merge(@router.unrouted(kind, workspace: project)))
      end

      def plan(definition, ref:, prompt:, branch:, slug:, inputs:, agent_kind:, warnings:, here:, root:, project:, project_workspace:, force: false, catalog_project: nil, derived_branch: nil, base: nil)
        if here && !agent_kind
          check_agent!(here.workspace, project: project_workspace)
        else
          check_agent_kind!(agent_kind, project_workspace: project_workspace)
        end
        resolved = ref && @start_ref.call(ref, root: root)
        check_applies_to!(definition, resolved, ref, warnings, force: force)
        ticket = read_ticket(resolved, root, definition, inputs: inputs, prompt: prompt, slug: slug, warnings: warnings)
        allowed = tracked_repositories(root)
        checked = check_pull_request!(definition, resolved, ticket, allowed, "'#{resolved.key}'") if resolved&.kind == "github_pr"
        name = branch_for(resolved, ticket, root, prompt: prompt, branch: branch, slug: slug, derived_branch: derived_branch, definition: definition, inputs: inputs)
        path = File.join(project.root, ".worktrees", @git.sanitize_for_filesystem(name))
        derived = resolved.nil? && branch.nil?
        exists = @git.worktree_exists?(path)
        refuse_existing(name, path, exists) if derived && (exists || File.exist?(path) || @git.branch_exists?(name, repo: project.root))
        # `start` adopts a branch that is checked out in another worktree.
        adopted = (exists || derived) ? nil : @git.find_worktree_by_branch(name, repo: project.root)
        path = adopted if adopted
        exists ||= !adopted.nil?
        # A reused or adopted worktree can have an agent kind of its own; +here+ was checked by its real name above.
        require_claude!(@agent_commands.kind(WorkspaceName.join(project_workspace, @git.sanitize_for_filesystem(File.basename(path))))) if exists && !agent_kind && !here
        # A local branch with no worktree is the one `start` would check out.
        if exists || @git.local_branch_exists?(name, repo: project.root)
          refuse_foreign_branch!(definition, name, exists ? path : root, root, checked, allowed)
        end

        spec_path = spec_file(definition, resolved, ticket, path, inputs)
        seeded = seed(definition, ticket, prompt, inputs, spec_path, resolved)
        place = if needs_files?(definition)
          pull_request = {number: resolved.pr[:number], repo: checked.split("#").first} if checked
          files_place(here, exists ? path : slug_worktree(resolved, ticket, project.root, slug), project.root, project_workspace: project_workspace, branch: name, base: base, pull_request: pull_request)
        end
        # A checkout that is already there is the one the agent starts in, so its tree is checked; a new one starts clean.
        checked =
          begin
            @engine.preflight(definition: definition, workspace: here&.workspace || project.name, worktree: here&.path || project.root, inputs: seeded, pane: nil, tree: exists ? path : nil, checkout: path, **{place: place}.compact)
          rescue Workspace::Error => e
            raise unless e.code == "input_required"

            # The spec file this start plans to write is not there yet, so the suggested
            # command leaves it out (the way `with_next` does); one the person passed with
            # `--input` exists already and stays.
            raise input_required_next(e, definition, spec_path ? seeded.except("spec") : seeded)
          end
        Plan.new(definition: definition, catalog_project: catalog_project, ref: resolved, branch: name, project: project, path: path, would_create: !exists, inputs: checked["inputs"],
          ticket: ticket, spec_path: spec_path, checked: checked, warnings: warnings, prompt: prompt, checkout: checkout_ref(resolved, ticket))
      end

      def needs_files?(definition)
        WorkflowDefinition.needs(definition.to_h)["files"].to_a.any?
      end

      # The worktree `start --slug` reuses for a ticket when its branch is not the freshly slugged one planned here
      # (the plain key, or an older title's words).
      def slug_worktree(resolved, ticket, root, slug)
        return unless slug && resolved && ticket

        branch = @start_ref.reused_slug_branch(resolved, ticket["title"], @git.worktree_branches(repo: root))
        branch && @git.find_worktree_by_branch(branch, repo: root)
      end

      # Where the workflow's needed files are judged: the checkout it runs in, or what the worktree will hold once
      # `start` has made or reused it, which is its files (or the commit it will check out) and the ones `start` copies in.
      # Naming that commit can fetch, so this is asked only for a workflow that needs files, after the fork checks.
      #
      # @param existing [String, nil] the reused or adopted worktree; nil when it is still to be made
      # @param root [String] the project's main checkout
      # @param pull_request [Hash, nil] `:number` and `:repo` (`host/owner/repo`) as the fork check read them
      # @return [Workspace::WorkflowNeeds::Place]
      def files_place(here, existing, root, project_workspace:, branch:, base:, pull_request:)
        return WorkflowNeeds::Place.in_directory(here.path) if here

        copied = @start_file_copies.available(project_name: project_workspace, source_root: root)
        return WorkflowNeeds::Place.in_directory(existing, copied: copied) if existing

        answer = @new_checkout_commit.call(root, branch: branch, base: base, pull_request: pull_request)
        return WorkflowNeeds::Place.unreadable(answer.unreadable, label: answer.label, copied: copied) unless answer.commit

        WorkflowNeeds::Place.in_commit(repo: root, commit: answer.commit, label: answer.label, copied: copied)
      end

      # Refuses a ref of a kind the definition's `applies_to` does not list, unless +force+ (then a
      # warning). Checked from the ref's text alone, before the ticket is read, so a mismatch costs no
      # `gh` or `jira` call and nothing is made. A prompt has no ref kind and is not checked.
      def check_applies_to!(definition, resolved, ref, warnings, force:)
        return unless resolved

        applies = WorkflowDefinition.applies_to(definition.to_h)
        return if applies.empty? || applies.include?(resolved.kind)

        id = definition.to_h["id"]
        message = "#{id} applies to #{applies.join(", ")}, not #{resolved.kind}."
        if force
          warnings << "#{message} Continuing because of --force."
          return
        end
        raise Workspace::Error.new("#{message} Pass --force to continue.", code: "workflow_not_for_ref",
          details: {"workflow" => id, "kind" => resolved.kind, "applies_to" => applies})
      end

      # The ticket's fields, nil for a prompt or a plain branch; a pull request's also has
      # +cross_repository+. A failed read is refused for a pull request, which can't be checked
      # for a fork without it, and when the ticket was the only source of the declared +task+;
      # else it is a warning.
      def read_ticket(resolved, root, definition, inputs:, prompt:, slug:, warnings:)
        return nil unless resolved && %w[jira github_pr github_issue].include?(resolved.kind)

        fetched = @ticket_source.fetch(resolved, chdir: root)
        ticket = {"key" => resolved.key, "title" => fetched["title"], "url" => fetched["url"], "body" => fetched["body"]}
        ticket["cross_repository"] = fetched["cross_repository"] if resolved.kind == "github_pr"
        ticket
      rescue Workspace::Error => e
        raise unless %w[ticket_not_found ticket_source_unavailable].include?(e.code)
        raise if resolved.kind == "github_pr"
        raise if WorkflowSeed.fillable?(definition, "task", inputs) && prompt.nil?

        warnings << "Could not read #{resolved.key}: #{e.message}"
        warnings << "--slug ignored: ticket unreadable" if slug
        nil
      end

      def branch_for(resolved, ticket, project_root, prompt:, branch:, slug:, derived_branch: nil, definition: nil, inputs: {})
        if resolved
          resolved = @start_ref.slugged(resolved, ticket&.fetch("title")) if slug && ticket
          name = resolved.branch
        else
          name = branch || derived_branch || StartRef.slug(prompt)
          if name.empty? && prompt.nil?
            # An input-only start has no prompt to slug; the task input names the branch, and an
            # explicit --branch always wins over it.
            name = StartRef.slug(inputs["task"])
            raise input_branch_refusal(definition, inputs) if name.empty?
          elsif name.empty?
            raise Workspace::UsageError, "The prompt has no letters or digits to name a branch from. Pass --branch NAME."
          end
        end
        unless resolved&.pr || @git.valid_branch_name?(project_root, name)
          raise Workspace::UsageError, "#{name.inspect} is not a valid branch name."
        end
        name
      end

      # An input-only start with nothing to name the branch from is refused with the exact start
      # line that runs: the same one with `--branch` and the workflow id's slug added.
      def input_branch_refusal(definition, inputs)
        line = +"workspace workflow start"
        line << ((definition.source == "file") ? " --file #{Shellwords.escape(definition.path)}" : " #{definition.to_h["id"]}")
        inputs.each { |name, value| line << " --input #{name}=#{Shellwords.escape(value)}" unless value.to_s.empty? }
        line << " --branch #{StartRef.slug(definition.to_h["id"])}"
        Workspace::UsageError.new("Name the branch an input-only start works on: `#{line}`.", details: {"next" => [line]})
      end

      # The run's steps go to the workspace's Claude Code pane, so another agent has nowhere to run.
      def require_claude!(kind)
        return if kind == "claude"

        raise Workspace::Error.new("workflow start needs Claude Code as the workspace's agent, and the agent kind is #{kind}. " \
          "Use --agent-kind claude, or run the workflow in a workspace with `workflow run`.",
          code: "workflow_needs_claude", details: {"agent_kind" => kind})
      end

      # The remotes a pull request may belong to: origin's and upstream's repository, as
      # `host/owner/repo`. Read from the project's git config, no network.
      def tracked_repositories(root)
        %w[origin upstream].filter_map { |remote| @repo_remote.repository_id(@git.remote_effective_url(root, remote)) }
      end

      # Passes only a pull request whose base is a repository the project tracks and that `gh`
      # says is not from another repository (nil, a missing or odd field, is refused too).
      #
      # @return [String] the pull request as `host/owner/repo#N`
      def check_pull_request!(definition, ref, ticket, allowed, start_arg, details = {})
        number = ref.pr[:number].to_i
        base = pull_request_base(ticket["url"], number)
        reason, what =
          if ticket["cross_repository"].nil?
            ["unknown_cross_repository", "Could not tell whether the pull request #{ref.key} comes from a fork"]
          elsif ticket["cross_repository"]
            ["cross_repository", "The pull request #{ref.key} comes from a fork"]
          elsif !base || !allowed.include?(base)
            ["other_base_repository", "The pull request #{ref.key} belongs to #{base || "a repository it can't name"}, not this project's origin or upstream"]
          end
        return "#{base}##{number}" unless reason

        refuse_fork("#{what}; workflow start does not check out its code or start an agent in it.", definition, start_arg,
          {"pr" => number, "url" => ticket["url"], "cross_repository" => ticket["cross_repository"], "reason" => reason}.merge(details))
      end

      # A reused or adopted checkout, or a local branch `start` would check out, runs another
      # repository's code when it tracks a pull request ref, a URL, or a remote of a repository
      # the project doesn't track (git config, no network; a proxy, not proof of what the branch
      # holds). A `pr-N` branch, or one tracking a local `pr-N`, must hold the pull request being
      # started, by the `workspace-pr` that `start` recorded; with none it is looked up as pull
      # request #N (`start '#N'` drops a fork's upstream, so git config can't tell), as `push` does.
      def refuse_foreign_branch!(definition, name, path, root, checked, allowed)
        tracking = @git.branch_tracking(path, name)
        details = {"branch" => name, "path" => path}
        reason = foreign_tracking(path, tracking, allowed)
        if reason
          refuse_fork("The branch #{name} at #{path} tracks another repository (#{reason.tr("_", " ")}); workflow start does not start an agent in another repository's code.",
            definition, Shellwords.escape(name), details.merge("reason" => reason))
        end

        local = tracking["merge"].to_s[%r{\Arefs/heads/(pr-\d+)\z}, 1] if tracking["remote"] == "."
        number = (Push::PR_BRANCH.match(name) || (local && Push::PR_BRANCH.match(local)))&.[](1)
        return unless number

        recorded = tracking["pr"] if tracking["pr"].to_s.match?(/\A[\w.-]+\/[\w.-]+##{number}\z/)
        if checked && recorded
          return if checked.split("/", 2).last.casecmp?(recorded)
          refuse_other_pull_request(definition, name, recorded, checked, details)
        end
        pr_ref = @start_ref.call(recorded || "##{number}")
        begin
          fetched = @ticket_source.fetch(pr_ref, chdir: root)
        rescue Workspace::Error => e
          raise Workspace::Error.new("Could not read pull request #{pr_ref.key} for the branch #{name}, so workflow start can't tell whether it comes from a fork: #{e.message}",
            code: e.code, details: e.details.merge(details))
        end
        found = check_pull_request!(definition, pr_ref, fetched, allowed, Shellwords.escape(name), details)
        refuse_other_pull_request(definition, name, found, checked, details) if checked && found != checked
      end

      def refuse_other_pull_request(definition, name, held, checked, details)
        refuse_fork("The branch #{name} holds pull request #{held}, not #{checked}; workflow start does not start an agent in it.",
          definition, Shellwords.escape(name), details.merge("reason" => "other_pull_request"))
      end

      def foreign_tracking(path, tracking, allowed)
        remote, merge = tracking.values_at("remote", "merge")
        return "pull_ref" if merge.to_s.start_with?("refs/pull/")
        return nil if remote.nil? || remote == "." || remote == "origin"

        url = @git.remote_config_url(path, remote)
        return remote.match?(%r{://|\A[^/\s]+@[^/\s]+:|\A[/.~]}) ? "url_remote" : "unknown_remote" unless url

        allowed.include?(@repo_remote.repository_id(@git.remote_effective_url(path, remote))) ? nil : "other_repository"
      end

      # `host/owner/repo` of a pull request's base, from its URL; nil unless the URL is that pull request's.
      def pull_request_base(url, number)
        match = url.to_s.match(%r{\Ahttps://([^/\s]+)/([\w.-]+/[\w.-]+)/pull/(\d+)\z})
        (match && match[3].to_i == number) ? "#{match[1]}/#{match[2]}".downcase : nil
      end

      def refuse_fork(message, definition, start_arg, details)
        start = "workspace start #{start_arg}"
        raise Workspace::Error.new("#{message} If you trust the code, run `#{start}`, then `workspace workflow run #{definition.to_h["id"]}` in that workspace; " \
          "its agent starts in that code and loads its CLAUDE.md and .claude/settings.json hooks.",
          code: "fork_pull_request", details: details.merge("next" => [start]))
      end

      # A bare `#N` is checked out from the repository whose pull request `gh pr view` read, so
      # the checkout can't resolve to another remote's pull request than the one checked for a
      # fork. `start` reads only github.com repositories, so another host keeps `#N`, which `gh`
      # resolves from the same repository config as the read.
      def checkout_ref(resolved, ticket)
        return nil unless resolved
        return resolved.input unless resolved.kind == "github_pr" && resolved.pr[:repo].nil?

        number = resolved.pr[:number]
        repo = ticket["url"].to_s[%r{\Ahttps://github\.com/([\w.-]+/[\w.-]+)/pull/#{number}\z}, 1]
        repo ? "#{repo}##{number}" : resolved.input
      end

      def refuse_existing(name, path, worktree)
        what = worktree ? "A workspace already exists at #{path}" : "The branch #{name} already exists"
        raise Workspace::Error.new("#{what}. Pass --branch #{name} to use it, or --branch NAME for another.",
          code: "branch_exists", details: {"branch" => name, "path" => path, "worktree" => worktree})
      end

      def spec_file(definition, resolved, ticket, path, inputs)
        return nil unless ticket && ticket["body"].to_s.strip != "" && WorkflowSeed.fillable?(definition, "spec", inputs)

        File.join(path, TICKET_DIR, "#{resolved.key.gsub(/[^A-Za-z0-9._-]+/, "-").gsub(/\A-|-\z/, "")}.md")
      end

      # Only declared inputs, and never one --input set. `pr` is a pull request ref's number.
      def seed(definition, ticket, prompt, inputs, spec_path, resolved)
        seeded = inputs.dup
        task = WorkflowSeed.task_text(ticket, prompt)
        seeded["task"] = task if task && WorkflowSeed.fillable?(definition, "task", inputs)
        seeded["spec"] = spec_path if spec_path
        seeded["pr"] = resolved.pr[:number].to_s if resolved&.pr && WorkflowSeed.fillable?(definition, "pr", inputs)
        seeded
      end

      def dry_run_row(id, plan)
        checked = plan.checked
        message = "Would #{plan.would_create ? "create" : "reuse"} the workspace for #{plan.branch} in #{plan.project.name} " \
          "and start #{id} at step #{checked["step"]}."
        @output.puts message
        {"workspace" => nil, "outcome" => "dry_run", "reason" => nil, "message" => message, "workflow" => id,
         "step" => checked["step"], "project" => plan.project.name, "branch" => plan.branch, "path" => plan.path,
         "would_create" => plan.would_create, "inputs" => plan.inputs, "packs" => checked["packs"], "warnings" => plan.warnings,
         "ticket" => plan.ticket&.slice("key", "title", "url")}
      end

      # Makes the workspace, writes the ticket file, waits for the agent and starts the run. Once
      # `start` has made the workspace any failure keeps it and names the command that runs the
      # workflow in it by hand.
      def start_workspace(plan, root:, note:, base:, headless:, agent_kind:, prompt_timeout:, slug:)
        options = {yes: true, base: base, headless: headless, spine: false, no_packs: true, root: root}
        options[:agent_kind] = agent_kind if agent_kind
        options[:slug] = true if slug && plan.ticket
        title = plan.ticket&.fetch("title") || plan.prompt&.lines&.first&.strip
        options[:title] = title if title
        # The ref, not the branch: `start` resolves it again to check out a pull request or an issue.
        begin
          result = @start.payload(plan.checkout || plan.branch, **options)
        rescue => e
          raise unless plan.would_create && @git.worktree_exists?(plan.path)
          raise with_next(e, plan, plan.spec_path ? plan.inputs.except("spec") : plan.inputs, note, nil, plan.path, plan.warnings)
        end
        started = result.fetch(:json)
        if started["ok"] == false || !started["workspace"] || !started["path"]
          raise Workspace::Error.new(started["error"] || "start returned no workspace", code: started["code"] || "start_failed")
        end
        workspace = started.fetch("workspace")
        path = started.fetch("path")
        warnings = plan.warnings + Array(started["warnings"])
        inputs = plan.inputs
        spec_file = nil
        if plan.spec_path
          spec_file = File.join(path, TICKET_DIR, File.basename(plan.spec_path))
          inputs = inputs.merge("spec" => spec_file)
        end
        begin
          if result[:exit_code].to_i != 0 || started["launched"] == false
            raise Workspace::Error.new(started["error"] || "The workspace session did not start.", code: "start_failed")
          end
          write_ticket(plan, spec_file, path)
          pane_id = wait_for_agent(workspace, prompt_timeout)
          row = @workflow.run(id: plan.definition.to_h["id"], workspace: workspace, worktree: path, inputs: inputs, note: note, pane: pane_id, project: plan.catalog_project, **run_definition(plan))
        rescue => e
          raise with_next(e, plan, inputs, note, workspace, path, warnings)
        end
        row.merge("branch" => started["branch"], "path" => path, "created" => started["created"], "task" => started["task"],
          "ticket" => plan.ticket&.slice("key", "title", "url"), "warnings" => warnings)
      end

      # The ticket body goes under the new checkout, where git does not list it.
      def write_ticket(plan, file, path)
        return unless file

        FileUtils.mkdir_p(File.dirname(file))
        File.write(file, plan.ticket["body"])
        @excludes.add(path, "/.workflow/")
      end

      def wait_for_agent(workspace, prompt_timeout)
        seconds = prompt_timeout || AgentReadiness::DEFAULT_TIMEOUT
        ready = @readiness.wait(@tmux.session_name_for(workspace), deadline: @readiness.deadline_in(seconds), detector: @agent_commands.detector(workspace))
        return ready.pane_id if ready.ready?

        raise Workspace::Error.new("The coding agent in #{workspace} was not ready: #{ready.reason} (waited up to #{seconds}s).", code: "agent_not_ready")
      end

      # A UsageError stays one; any other class becomes a plain Workspace::Error, as in promote, because
      # the subclasses do not share a constructor.
      # A refusal from the checks keeps the warnings gathered so far, so a mistyped id still gets said.
      def keeping_warnings(warnings)
        yield
      rescue Workspace::Error => e
        raise if warnings.empty?
        klass = e.is_a?(Workspace::UsageError) ? Workspace::UsageError : Workspace::Error
        raise klass.new(e.message, code: e.code, details: e.details.merge("warnings" => warnings), retry_with: e.retry)
      end

      def with_next(error, plan, inputs, note, workspace, path, warnings)
        # A refusal that already names its own next command (checkout_has_run's cancel) keeps it and its message.
        return error if error.respond_to?(:details) && error.details.is_a?(Hash) && error.details["next"]

        run = run_command(plan.definition, inputs, workspace: workspace, note: note)
        command = workspace ? run.join(" ") : "cd #{Shellwords.escape(path)} && #{run.join(" ")}"
        details = ((error.respond_to?(:details) && error.details) || {}).merge("path" => path, "next" => [command])
        details["workspace"] = workspace if workspace
        details["warnings"] = warnings if warnings.any?
        klass = error.is_a?(Workspace::UsageError) ? Workspace::UsageError : Workspace::Error
        klass.new("#{error.message} The workspace #{workspace || "checkout"} #{plan.would_create ? "was made" : "is"} at #{path}; run `#{command}` to start the workflow in it.",
          code: (error.respond_to?(:code) && error.code) || "error", details: details, retry_with: (error.retry if error.respond_to?(:retry)))
      end

      # The `workflow run` line that starts a definition with the inputs it was given, as
      # `with_next` and the input_required refusal name it.
      def run_command(definition, inputs, workspace: nil, note: nil)
        run = ["workspace workflow run"]
        if definition.source == "file"
          run.push("--file", Shellwords.escape(definition.path))
        else
          run.push(Shellwords.escape(definition.to_h["id"]))
        end
        run.push("--name", Shellwords.escape(workspace)) if workspace
        inputs.each { |name, value| run.push("--input", "#{name}=#{Shellwords.escape(value)}") unless value.to_s.empty? }
        run.push("--note", Shellwords.escape(note)) if note
        run
      end

      # An `input_required` refusal out of preflight keeps its message — the shared
      # {WorkflowInputs} template, and the `--recipe` rewrite reads it — and gains the exact
      # `workflow run` command that fills what is missing from a branch's own pull request
      # (`task` and `pr` are the inputs a run fills from the branch); the person runs it in
      # the checkout whose branch holds that pull request. A spec file the start itself plans
      # to write is left out by its caller; one given with `--input` stays.
      def input_required_next(error, definition, inputs)
        command = run_command(definition, inputs).join(" ")
        Workspace::Error.new(error.message, code: error.code, details: (error.details || {}).merge("next" => [command]), retry_with: error.retry)
      end
    end
  end
end
