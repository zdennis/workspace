require "shellwords"

module Workspace
  module Commands
    # `go`: the shortest way to start a workflow. Reads the argument, picks the workflow, says
    # which and why, then calls `workflow run` in this checkout or {WorkflowStart} for a
    # worktree workspace. It adds its own refusals about branches and leaves {WorkflowStart}'s
    # checks where they are: every ref goes through {WorkflowStart#call}, so `fork_pull_request`
    # holds whichever way the ref ends up running.
    #
    # Free text always makes a new worktree workspace off the default branch, even from inside a
    # linked worktree workspace; `--here` runs it in this checkout instead. A sentence that
    # names exactly one pull request, issue or ticket (a link, else a bare JIRA key whose ticket
    # reads) is that ref with the sentence as its prompt, checked like a ref typed alone; two,
    # none, or a ticket that can't be read keep it free text, with a warning when it matters.
    # With `--here` or `--text` nothing is extracted. Bare `go` and a ref for the current
    # branch run in place without `--here`. In place means only a linked worktree
    # that is the detected workspace, off the default branch ({#checkout_here}); `go` never puts
    # a run on the default branch or the main checkout's branch.
    #
    # `--here` with free text while a run is already going on the checkout adds the text to the
    # plan as a task instead ({GoTask}), and types nothing.
    class Go
      # The workflow when neither `--workflow` nor config names one.
      BUILT_IN = {"github_pr" => "pr-feedback"}.freeze
      BUILT_IN_OTHERWISE = "rpiv"

      # How a failed branch pick reads in the warning.
      PICK_REASONS = {no_agent: "no agent to ask", timeout: "timed out", output_too_large: "output too large", failed: "the call failed", empty: "no usable name"}.freeze

      # What the argument was read as.
      #
      # @!attribute kind [String] the kind the workflow is chosen for: a {StartRef::Ref} kind, or "prompt"
      # @!attribute text [String, nil] the free text; set with +ref+ when a ref was read out of it
      # @!attribute ref [Workspace::StartRef::Ref, nil] the ref typed alone or read out of the text; both it and +text+ are nil for no argument
      # @!attribute extracted [String, nil] the token read out of the text (a canonical URL or an uppercase key); nil otherwise
      # @!attribute warnings [Array<String>] why a sentence stayed free text, or which mention was dropped
      # @!attribute combined_branch [String, nil] +KEY-N-pr-M+ when the text holds exactly one JIRA link and one pull request link;
      #   the new branch's name, so the namer is not asked. Nil otherwise.
      Reading = Struct.new(:kind, :text, :ref, :extracted, :warnings, :combined_branch, keyword_init: true) do
        def initialize(warnings: [], **rest)
          super
        end
      end

      # @param workflow_start [Workspace::Commands::WorkflowStart]
      # @param workflow [Workspace::Commands::Workflow]
      # @param workflow_defaults [Workspace::WorkflowDefaults]
      # @param catalog [Workspace::WorkflowCatalog]
      # @param start_ref [Workspace::StartRef]
      # @param git [Workspace::Git]
      # @param project_detector [Workspace::ProjectDetector]
      # @param project_config [Workspace::ProjectConfig]
      # @param go_task [Workspace::Commands::GoTask] adds `--here` text to the plan of a run already going
      # @param ticket_source [Workspace::TicketSource] reads a bare key found in text, to know it is a ticket
      # @param protected_branch [Workspace::ProtectedBranch]
      # @param branch_name_picker [Workspace::BranchNamePicker] names the branch for free text that starts a new workspace
      # @param project_catalog [Workspace::ProjectCatalog] resolves `--project`
      # @param output [IO]
      # @param working_dir [String] the directory the command runs in
      def initialize(workflow_start:, workflow:, workflow_defaults:, catalog:, start_ref:, git:, project_detector:, project_config:, go_task:, ticket_source:, protected_branch:, branch_name_picker:, project_catalog:, output: $stdout, working_dir: Dir.pwd)
        @project_catalog = project_catalog
        @workflow_start = workflow_start
        @workflow = workflow
        @workflow_defaults = workflow_defaults
        @catalog = catalog
        @start_ref = start_ref
        @git = git
        @project_detector = project_detector
        @project_config = project_config
        @go_task = go_task
        @ticket_source = ticket_source
        @protected_branch = protected_branch
        @branch_name_picker = branch_name_picker
        @output = output
        @working_dir = working_dir
      end

      # @param argument [String, nil] a ticket, pull request, issue or branch; a sentence (any whitespace inside it) that is free text, or holds one pull request, issue or ticket that is then the ref; nil for none
      # @param workflow [String, nil] the workflow, from `--workflow`: an id, or a path to a definition file, which takes the +file+ path below (an existing file wins over an id lookup)
      # @param file [String, nil] a workflow definition file to run (`--file`, or a `--workflow` that named an existing file); it outranks config and the built-in choice,
      #   and is refused with +workflow+ (the CLI refuses that pair at parse time too)
      # @param inputs [Hash{String=>String}] values from `--input`
      # @param headless [Boolean]
      # @param dry_run [Boolean] check everything and create nothing
      # @param caller_pane [String, nil] the pane the command runs in (`$TMUX_PANE`)
      # @param here [Boolean] run free text in this checkout (`--here`) instead of a new workspace
      # @param base [String, nil] the ref a new branch starts from (`--base`); refused when go runs in place
      # @param text [Boolean] read the argument as plain text (`--text`): no identifier is taken out of it
      # @param checkout [WorkflowStart::Here, nil] the checkout to run in, given outright: it replaces the process's directory
      #   (no `@git.root`, no detection from the working directory) and implies +here+. The caller vouches for it:
      #   {#in_place_checkout}'s checks (linked worktree, configured root, unprotected branch) are not run again
      # @param note [String, nil] added to every step's instructions of the run `go` starts
      # @param project [String, nil] a project name, member workspace name or path (`--project`), read as `projects show` reads it: go starts a
      #   new worktree workspace in that project's main checkout, whatever the working directory. It needs a ref or free text, and is refused with +here+ or +checkout+
      # @param branch [String, nil] the branch a new workspace started from free text works on; it takes the place of the branch namer and the combined name,
      #   goes through {#refuse_slug!} and reaches {WorkflowStart#call} as +own_branch+, so the text is never read for a ref there. A ref read out of the text still wins, with its own branch
      # @return [Hash{String=>Object}] the row of `workflow run` or `workflow start` (of `plan task add` on the task path, route `task`), plus "decision" (+workflow+, +source+,
      #   +kind+, +route+, +reason+, +extracted+: the token read out of the text, else nil, +ref+: the ref go settled on, such as `PROJ-101` for `proj-101`, nil for free text) and "warnings"
      # @raise [Workspace::UsageError] an empty argument, +project+ with +here+, +checkout+ or no argument, an ambiguous +project+, no argument where `go` can't run in place, `--here` with a ref for another branch, or free text with no letters or digits for a new branch, or `--text` with no argument or one holding no whitespace
      # @raise [Workspace::Error] outside a git repository; code `go_here_unavailable` (`--here` where this checkout can't run in place), `unknown_project`, `unknown_ref`, `unknown_base`, `branch_not_allowed`, `branch_exists`, `workflow_needs_claude`, or any of {WorkflowStart#call} and {Workflow#run}
      def call(argument: nil, workflow: nil, inputs: {}, headless: false, dry_run: false, caller_pane: nil, here: false, base: nil, text: false, file: nil, checkout: nil, note: nil, project: nil, branch: nil)
        raise Workspace::UsageError, "--file takes the place of --workflow: use one." if file && workflow
        # A --workflow that names an existing definition file is that file, the resolution every
        # workflow command applies (an existing file wins over an id lookup): it takes the --file
        # path from here on, which hands the loaded definition to the run and warns when an
        # installed definition of the same id shadows it.
        if file.nil? && workflow && @catalog.file_argument?(workflow)
          file = workflow
          file_flag = "--workflow"
          workflow = nil
        end
        argument = argument&.gsub(/\A[[:space:]]+|[[:space:]]+\z/, "")
        raise Workspace::UsageError, "go was given an empty argument. Name a ref, or quote free text." if argument == ""
        if text && (argument.nil? || !argument.match?(/[[:space:]]/))
          raise Workspace::UsageError, argument ? "--text needs a quoted sentence with a space in it (got #{argument.inspect}). Quote the sentence, or drop --text." : "--text needs a quoted sentence; none was given."
        end

        if project
          root = named_project_root(project, here: here, checkout: checkout, argument: argument)
          project_ref = @start_ref.project(root)
          checkout = nil
        elsif checkout
          root = checkout.path
          here = true
          project_ref = @start_ref.project(root)
        else
          root = @git.root
          project_ref = root && @start_ref.project(root)
          checkout = checkout_here(root, project_ref, caller_pane)
        end
        if argument.nil? && checkout.nil? && !here
          raise Workspace::UsageError, "go needs a ref or free text here: it runs in place only in a linked worktree workspace off the default branch."
        end
        raise Workspace::Error, "go must run inside a git repository." unless root
        if here && checkout.nil?
          raise Workspace::Error.new("--here runs go in place, and that works only in a linked worktree workspace off the default branch. This directory is not one, so nothing was started. Drop --here to make a new worktree workspace.",
            code: "go_here_unavailable", details: {"path" => root})
        end

        reading = classify(argument, root, workflow || file, here || text)
        if reading.ref
          naming(reading.extracted) do
            refuse_protected!(reading.ref.branch, project_ref)
            refuse_other_branch!(reading.ref.branch, project_ref)
          end
        end

        same_branch = reading.ref && checkout && @protected_branch.same?(reading.ref.branch, @git.worktree_branch(root), project_ref)
        if here && reading.ref && !same_branch
          raise Workspace::UsageError, "--here runs in this checkout, and #{reading.ref.input} is another branch. Drop --here to make or reuse its worktree workspace."
        end
        in_place = checkout && (reading.ref ? same_branch : (reading.text.nil? || here))
        if reading.text && here && (run = @go_task.run_for(checkout))
          return @go_task.add(run, reading.text, checkout, flags: {workflow: workflow, file: file, file_flag: file_flag, inputs: inputs, base: base}, dry_run: dry_run)
        end
        check_base!(base, root, in_place)
        # In place the worktree is known, so its own setting counts; a new checkout has none yet.
        project_workspace = @workflow_start.locate_project(root)[:project_workspace]
        # A project's keys count only where the user's config ties it to this checkout, as for `workflow start`.
        tied = @workflow_start.catalog_project(root)
        id, source, definition = choose(workflow, file, reading.kind, tied && (in_place ? checkout.workspace : tied), tied)
        # Only free text that starts a new workspace asks for a name, and only once every cheap
        # refusal has had its say: the slug of the text is checked first, so text that could never
        # name a branch never pays the namer's latency.
        derived_branch, pick_warnings = nil, []
        if reading.text && !reading.ref && !in_place
          @workflow_start.check_agent_kind!(nil, project_workspace: project_workspace)
          if branch
            refuse_slug!(branch, project_ref)
          else
            refuse_slug!(StartRef.slug(reading.text), project_ref)
            if reading.combined_branch
              derived_branch = reading.combined_branch
            else
              derived_branch, pick_warnings = pick_branch(reading.text, project_ref, project_workspace, root)
            end
            refuse_slug!(derived_branch || StartRef.slug(reading.text), project_ref)
          end
        end
        route = in_place ? "run" : "start"
        reason = reason_for(source, reading.kind)
        warnings = reading.warnings + unused_text_warnings(reading, definition, inputs, id, route)
        @output.puts "go: #{id} (#{reason}), #{route_words(route, reading)}."
        warnings.each { |warning| @output.puts "Warning: #{warning}" }

        # A file is read once more by WorkflowStart, which also warns when an installed definition shadows it; run_here is handed the loaded one.
        shared = file ? {file: file, inputs: inputs, dry_run: dry_run} : {id: id, inputs: inputs, dry_run: dry_run}
        shared[:note] = note
        shared[:base] = base if base
        shared[:prompt] = reading.text if reading.ref && reading.text
        row = if reading.ref
          naming(reading.extracted) { @workflow_start.call(ref: reading.ref.input, headless: headless, here: in_place ? checkout : nil, root: root, **shared) }
        elsif in_place
          run_here(reading.text, definition, checkout, project_workspace, root, **shared)
        else
          start_from_text(reading.text, project_ref, definition, headless: headless, derived_branch: derived_branch, own_branch: branch, root: root, project_name: project, **shared)
        end
        decision = {"workflow" => id, "source" => source, "kind" => reading.kind, "route" => route, "reason" => reason, "extracted" => reading.extracted, "ref" => reading.ref&.input}
        row.merge("decision" => decision, "warnings" => Array(row["warnings"]) + warnings + pick_warnings)
      end

      # The one test for running in place and the one source of the checkout. The workspace
      # must be this very checkout, a linked worktree on a branch other than the
      # default: a main checkout, a linked worktree with no marker of its own (which detects as
      # the main workspace), a detached HEAD and a rebase in progress all answer nil.
      #
      # @param root [String] the checkout's root
      # @param workspace [String, nil] the workspace detected for it
      # @param caller_pane [String, nil] the pane the command runs in
      # @return [WorkflowStart::Here, nil]
      def in_place_checkout(root, workspace:, caller_pane: nil)
        project = root && @start_ref.project(root)
        return nil unless project&.from_worktree && workspace

        configured = @project_config.project_root_for(workspace)
        return nil unless configured && File.realpath(File.expand_path(configured)) == File.realpath(root)

        branch = @git.worktree_branch(root)
        return nil if branch.nil? || @protected_branch.call(branch, project)

        WorkflowStart::Here.new(workspace: workspace, path: root, caller_pane: caller_pane)
      rescue SystemCallError
        nil
      end

      private

      # The main checkout of the project `--project` names. Such a go can only start a new worktree workspace.
      def named_project_root(name, here:, checkout:, argument:)
        raise Workspace::UsageError, "--project starts a new worktree workspace in that project; drop --here." if here
        raise Workspace::UsageError, "--project starts a new worktree workspace in that project; it can't be given a checkout to run in." if checkout
        raise Workspace::UsageError, "go --project needs a ref or free text: it starts a new worktree workspace in that project." if argument.nil?

        found = begin
          @project_catalog.find(name)
        rescue Workspace::Error => e
          raise unless e.code == "unknown_workspace"

          raise Workspace::Error.new("Unknown project '#{name}'. `workspace projects` lists the projects workspace knows.", code: "unknown_project", details: {"name" => name})
        end
        raise Workspace::Error, "go --project needs a git project; #{found.name} at #{found.path} is not one." unless found.vcs == "git"

        found.path
      end

      # A run in place starts from where the checkout is, so a base would be ignored. A value
      # starting with `-` would be read by git as an option, so it is refused before any lookup.
      # The value is read in the checkout go runs in, because `git worktree add` runs there too.
      def check_base!(base, root, in_place)
        return unless base

        raise Workspace::UsageError, "--base would be ignored: go runs in this checkout, which starts from where it is now. Drop --base, or drop --here to make a new workspace." if in_place

        return if !base.start_with?("-") && @git.rev_parse(root, base)

        raise Workspace::Error.new("--base #{base.inspect} is not a branch, tag or commit of this repository, so nothing was started. A branch on origin may need `git fetch`.",
          code: "unknown_base", details: {"base" => base})
      end

      # The checkout of the working directory, when go can run there in place.
      def checkout_here(root, project, caller_pane)
        return nil unless project&.from_worktree

        workspace = @project_detector.detect(@working_dir)
        in_place_checkout(root, workspace: workspace, caller_pane: caller_pane)
      end

      # A refusal of a ref read out of a sentence names the way out. The refusal is a copy of the
      # same error (class, code, details, retry and any attributes kept) with the sentence added to its
      # message. One that already names a next command is left alone: the workspace exists, and --text
      # would make a second. A nil token (a ref the person typed) changes nothing.
      def naming(token)
        yield
      rescue Workspace::Error => e
        raise if token.nil? || (e.details.is_a?(Hash) && e.details["next"])

        message = "#{e.message} The text contains #{token}, which go read as a ref. Pass --text to treat the whole text as plain text."
        copy = e.dup
        copy.define_singleton_method(:to_s) { message }
        raise copy
      end

      # The whitespace test comes first, so a lone word is never read as a sentence. A sentence
      # is read for an identifier unless `--here` or `--text` says it is the task as written.
      def classify(argument, root, workflow, here)
        return Reading.new(kind: "prompt") if argument.nil?
        return read_text(argument, root, workflow) if argument.match?(/[[:space:]]/) && !here
        return Reading.new(kind: "prompt", text: argument) if argument.match?(/[[:space:]]/)

        ref = @start_ref.call(argument, root: root)
        ref = ticket_for_word(argument, ref, root, workflow) || ref
        check_name!(ref, root, workflow)
        Reading.new(kind: ref.kind, ref: ref)
      end

      # A lone lowercase key is a ticket only once its ticket is found, so an input refused today
      # stays refused: an exact branch of that name, a name for a workflow and any miss leave the word as it was.
      def ticket_for_word(word, ref, root, workflow)
        return nil unless ref.kind == "branch" && workflow.nil?
        return nil if @git.branch_names(root).include?(word)

        key = RefInText.word_key(word) or return nil
        ticket = @start_ref.call(key, root: root)
        begin
          @ticket_source.fetch(ticket, chdir: root)
        rescue Workspace::Error => e
          raise unless %w[ticket_not_found ticket_source_unavailable].include?(e.code)

          failed = e.code == "ticket_source_unavailable" && e.details["reason"] != "missing"
          @output.puts "Warning: #{key} could not be read as a ticket: #{TerminalText.escape(e.message)}" if failed
          return nil
        end
        ticket
      end

      # Looks for the one pull request, issue or ticket a sentence names. A mention of another
      # repository is dropped; links beat bare keys; more than one identifier, or none, is free
      # text. A link is proof enough, a bare key needs its ticket to read.
      def read_text(text, root, workflow)
        warnings = []
        found = RefInText.scan(text).reject do |hit|
          next false if hit.repo.nil? || @workflow_start.tracks_repository?(root, hit.repo)

          warnings << "#{hit.token} is a repository this project does not track, so it is read as a mention."
          true
        end
        links = found.select(&:link)
        found = links unless links.empty?
        if found.size > 1
          warnings << "The text names #{found.map(&:token).join(" and ")}, so it is read as free text. To use one, run `workspace go ID --input task=TEXT`."
          combined = combined_branch(found)
          return Reading.new(kind: "prompt", text: text, warnings: warnings, combined_branch: combined, extracted: (found.map(&:token).join(" and ") if combined))
        end
        return Reading.new(kind: "prompt", text: text, warnings: warnings) if found.empty?

        hit = found.first
        ref = @start_ref.call(hit.token, root: root)
        unless hit.link
          begin
            @ticket_source.fetch(ref, chdir: root)
          rescue Workspace::Error => e
            raise unless %w[ticket_not_found ticket_source_unavailable].include?(e.code)

            warnings << "#{hit.token} in the text was not read as a ticket, so the text is free text: #{TerminalText.escape(e.message)}"
            return Reading.new(kind: "prompt", text: text, warnings: warnings)
          end
        end
        naming(hit.token) { check_name!(ref, root, workflow) }
        Reading.new(kind: ref.kind, text: text, ref: ref, extracted: hit.token, warnings: warnings)
      end

      # The branch name for a sentence that names exactly one JIRA link and one pull request link:
      # the key as the scan read it, its number, then +pr-+ and the pull request's number. A bare key
      # beside a pull request link never gets here (links beat bare keys, and the pull request's own
      # +pr-N+ branch carries push and guard behavior), and neither do two pull requests or two keys.
      #
      # @param found [Array<RefInText::Found>] the hits left after the untracked-repository drop
      # @return [String, nil]
      def combined_branch(found)
        jira = found.select { |hit| hit.repo.nil? }
        prs = found.select { |hit| hit.id.start_with?("github_pr:") }
        return nil unless found.size == 2 && jira.size == 1 && prs.size == 1 && jira.first.link

        "#{jira.first.token}-pr-#{prs.first.token[%r{/(\d+)\z}, 1]}"
      end

      # `Git#branch_exists?` asks the filesystem, where on macOS `MAIN` opens `main`, so names are
      # looked up exactly. The branch a ticket or pull request names counts too: `PR-12` would open
      # `pr-12` and pass the fork check under a name git config knows nothing of. Local names decide
      # first, because `git worktree add` opens a local branch that differs only in case from an
      # origin name. A ticket with no such branch stays a ticket. `origin/main` is no branch either:
      # `start` would make a local branch of that name.
      def check_name!(ref, root, workflow)
        match = case_clash(ref.branch, root)
        refuse_case_variant(ref, match, workflow, root) if match
        return unless ref.kind == "branch"

        names = @git.branch_names(root)
        return if names.include?(ref.branch)

        remote = case_variant(names, ref.branch.delete_prefix("origin/")) if ref.branch.start_with?("origin/")
        refuse_remote_name(ref, remote, root) if remote
        refuse_unknown_word(ref, root) unless workflow
      end

      # The real branch this name differs from only in case, local names first; nil for an exact name or no match.
      def case_clash(branch, root)
        locals = @git.local_branch_names(root)
        return nil if locals.include?(branch)

        match = case_variant(locals, branch)
        return match if match

        names = @git.branch_names(root)
        names.include?(branch) ? nil : case_variant(names, branch)
      end

      def case_variant(names, branch)
        names.find { |name| name.casecmp?(branch) }
      end

      def refuse_case_variant(ref, match, workflow, root)
        message = if ref.kind == "branch"
          advice = workflow ? "Free text needs a space." : "A word naming a workflow needs --workflow, and free text needs a space."
          "#{ref.input.inspect} differs only in case from the branch #{match}. Use that name. #{advice}"
        else
          "#{ref.input} names the branch #{ref.branch}, which differs only in case from the branch #{match}."
        end
        raise_unknown_ref(message, ref, root, "did_you_mean" => match)
      end

      def refuse_remote_name(ref, match, root)
        raise_unknown_ref("#{ref.input} is origin's name for the branch #{match}. Use #{match}.", ref, root, "did_you_mean" => match)
      end

      def refuse_unknown_word(ref, root)
        raise_unknown_ref("#{ref.input.inspect} is not a branch of this repository. A word naming a workflow needs --workflow, " \
          "free text needs a space, and a branch on origin may need `git fetch`.", ref, root)
      end

      def raise_unknown_ref(message, ref, root, extra = {})
        raise Workspace::Error.new(message, code: "unknown_ref", details: {"ref" => ref.input, "known" => @catalog.known_ids(project: @workflow_start.catalog_project(root))}.merge(extra))
      end

      # `start` would adopt the main checkout, or put the run on the default branch in a worktree.
      def refuse_protected!(branch, project, advice: "Name a new branch, or use free text.")
        protection = protection_of(branch, project) or return

        raise Workspace::Error.new("go does not run on #{protection[:branch]} (#{protection[:reason].tr("_", " ")})#{" at #{protection[:path]}" if protection[:path]}. #{advice}",
          code: "branch_not_allowed", details: {"branch" => protection[:branch], "path" => protection[:path], "reason" => protection[:reason]})
      end

      # `start` and `WorkflowStart#plan` reuse this checkout whatever it holds now, so the fork
      # check would have read the ref's branch and the run land on another (or on a detached HEAD).
      def refuse_other_branch!(branch, project)
        path, held = other_checkout(branch, project)
        return unless path

        raise Workspace::Error.new("The checkout at #{path} holds #{held || "no branch"}, not #{branch}. Switch it back, or name another ref.",
          code: "branch_exists", details: {"branch" => branch, "path" => path, "worktree" => true, "held" => held})
      end

      # @return [Array, nil] the path and what it holds, when the reused checkout holds anything but the branch
      def other_checkout(branch, project)
        path = reused_checkout(branch, project) or return
        held = @git.worktree_branch(path)
        # Exact on purpose: the fork check reads the name given, so even a symref to what the checkout holds is another branch.
        [path, held] unless held == branch
      end

      # The branch's own protection, else that of what the checkout `start` would reuse holds,
      # because `WorkflowStart#plan` trusts that path.
      def protection_of(branch, project)
        own = @protected_branch.call(branch, project)
        return own.merge(branch: branch) if own

        path = reused_checkout(branch, project) or return
        held = @git.worktree_branch(path)
        reused = @protected_branch.call(held, project)
        reused&.merge(branch: held, path: path)
      end

      # `.worktrees/<sanitized>` when it is a worktree, the first place `plan` and `start` look.
      # A branch checked out anywhere else is adopted at its own path, holding that branch.
      def reused_checkout(branch, project)
        path = worktree_path(branch, project)
        path if @git.worktree_exists?(path)
      end

      def worktree_path(branch, project)
        File.join(project.root, ".worktrees", @git.sanitize_for_filesystem(branch))
      end

      # Asks the branch namer for a name and answers it with the warnings a failed pick earns.
      #
      # @return [Array(String, nil, Array<String>)] the agent's pick (nil: the slug of the text is used) and the
      #   warnings for a pick that failed; those are also printed
      def pick_branch(text, project, project_workspace, root)
        picked = @branch_name_picker.call(text: text, project: project_workspace, root: root)
        return [picked.name, []] if picked.ok?
        return [nil, []] if picked.reason == :disabled

        fallback = StartRef.slug(text)

        message = "The branch namer failed (#{PICK_REASONS.fetch(picked.reason, picked.reason)}); using #{TerminalText.escape(fallback)} from the text instead."
        Warn.puts(@output, "Warning: #{message}")
        [nil, [message]]
      end

      # Free text never passes through a ref's checks, and `WorkflowStart` asks the filesystem,
      # which sees nothing of a packed branch, so the new branch could be a case alias of one.
      def refuse_slug!(slug, project)
        raise Workspace::UsageError, "The text has no letters or digits to name a branch from. Run `workspace workflow start ID --prompt TEXT --branch NAME`." if slug.empty?

        refuse_protected!(slug, project, advice: "Reword the text.")
        match = case_clash(slug, project.root) or return

        path = worktree_path(match, project)
        raise Workspace::Error.new("The text makes the branch name #{slug}, which differs only in case from the branch #{match}. Reword the text.",
          code: "branch_exists", details: {"branch" => match, "path" => path, "worktree" => @git.worktree_exists?(path)})
      end

      # @return [Array] the id, its source and the definition; `Catalog#resolve` refuses before anything prints
      def choose(flag, file, kind, workspace, tied)
        return choose_file(file, tied) if file

        found = @workflow_defaults.lookup(kind, workspace: workspace, project: tied) unless flag
        id = flag || found&.fetch(:id) || BUILT_IN.fetch(kind, BUILT_IN_OTHERWISE)
        source = flag ? "flag" : found&.fetch(:key) || "built_in"
        [id, source, @catalog.resolve(id, project: tied)]
      end

      # A file (`--file`, or a `--workflow` that named an existing file) skips the id lookup: the
      # definition names its own id, read through {WorkflowCatalog#load_file!}, which refuses a file
      # that names none.
      def choose_file(file, tied)
        definition = @catalog.load_file!(file, project: tied)
        [definition.id, "file", definition]
      end

      def reason_for(source, kind)
        case source
        when "flag" then "named with --workflow"
        when "file" then "read from a definition file"
        when "built_in" then "built in for #{kind}"
        else "set by #{source}"
        end
      end

      def route_words(route, reading)
        return "runs in this worktree#{" (from #{reading.extracted} in the text)" if reading.extracted}" if route == "run"

        words = reading.ref ? "makes or reuses the worktree workspace for #{reading.ref.branch}" : "makes a new worktree workspace"
        reading.extracted ? "#{words} (from #{reading.extracted} in the text)" : words
      end

      def unused_text_warnings(reading, definition, inputs, id, route)
        return [] unless reading.text

        why = if inputs.key?("task")
          "--input task was given"
        elsif !declares_task?(definition)
          "#{id} declares no task input"
        end
        return [] unless why

        ["The text is not the task: #{why}.#{" The text still names the new branch." if route == "start" && !reading.ref}"]
      end

      def declares_task?(definition)
        definition.to_h["inputs"].key?("task")
      end

      def run_here(text, definition, here, project_workspace, root, inputs:, dry_run:, id: nil, file: nil, note: nil)
        @workflow_start.check_agent!(here.workspace, project: project_workspace)
        inputs = inputs.merge("task" => text) if text && declares_task?(definition) && !inputs.key?("task")
        @workflow.run(**(file ? {definition: definition} : {id: id}), workspace: here.workspace, worktree: here.path, inputs: inputs, dry_run: dry_run, caller_pane: here.caller_pane, note: note, project: @workflow_start.catalog_project(root))
      end

      def start_from_text(text, project, definition, derived_branch: nil, own_branch: nil, project_name: nil, **options)
        @workflow_start.call(prompt: text, derived_branch: derived_branch, **{own_branch: own_branch}.compact, **options)
      rescue Workspace::Error => e
        raise unless e.code == "branch_exists"

        raise Workspace::Error.new(existing_message(e.details, project, options[:id], definition, options[:file], project_name), code: e.code, details: e.details, retry_with: e.retry)
      end

      # `go BRANCH` only helps when that command would work: not when the checkout for it holds
      # another branch, and not when no branch has that name, where it would be `unknown_ref`.
      def existing_message(details, project, id, definition, file = nil, project_name = nil)
        name, path = details.values_at("branch", "path")
        if (other = other_checkout(name, project))
          "The text makes the branch name #{name}, but the checkout at #{other[0]} holds #{other[1] || "no branch"}. Reword the text."
        elsif @git.branch_names(project.root).include?(name)
          "The text makes the branch name #{name}, which already exists. To work on it, run `#{go_command(name, id, definition, file, project_name)}`; for a new branch, reword the text."
        else
          "The text makes the branch name #{name}, but #{path} is already there with no such branch. Reword the text, or move that path."
        end
      end

      def go_command(name, id, definition, file = nil, project_name = nil)
        parts = ["workspace go", name]
        parts.push(*(file ? ["--file", file] : ["--workflow", id]))
        parts.push("--input", "task=TEXT") if declares_task?(definition)
        parts.push("--project", Shellwords.escape(project_name)) if project_name
        parts.join(" ")
      end
    end
  end
end
