require "shellwords"

module Workspace
  # Starts a work queue item in a worktree of its own: chooses the checkout, stores it on the item under its
  # claim, and only then makes anything, so a later pass finds the same checkout when this start's process dies.
  # The branch stored is the one the dry run answers: `go` reads a ref out of the text and then works on the
  # ref's branch, not on the name given here. `go` is asked once; the start is always {Commands::WorkflowStart},
  # so a retry can't read the text another way.
  #
  # Runs outside the queue's lock and takes it only for the one write. Everything it refuses, it refuses
  # before the start. It deletes nothing, a half-made checkout included.
  class WorkQueueWorktree
    # Names a branch when neither the item's text nor its workflow has a letter or digit.
    FALLBACK_NAME = "item"

    # A character, whitespace, another character: what `go` reads as a sentence and not as a ref.
    SENTENCE = /[^[:space:]][[:space:]]+[^[:space:]]/

    # @param git [Workspace::Git]
    # @param start_ref [Workspace::StartRef] finds the main checkout and a ref's branch
    # @param workflow_start [Workspace::Commands::WorkflowStart] checks and starts the run
    # @param go [Workspace::Commands::Go] reads a `go` item's argument, as a dry run only
    # @param protected_branch [Workspace::ProtectedBranch]
    # @param launch_mode [Workspace::LaunchMode] whether the workspace opens a window when the item does not say
    def initialize(git:, start_ref:, workflow_start:, go:, protected_branch:, launch_mode:)
      @git = git
      @start_ref = start_ref
      @workflow_start = workflow_start
      @go = go
      @protected_branch = protected_branch
      @launch_mode = launch_mode
    end

    # @param store [Workspace::WorkQueueStore] the item's queue
    # @param item [Hash] the claimed item; a newly chosen checkout is put on it too, as `checkout`
    #   (`branch`, `workspace`, `path`, `base`, `workflow` and `ref`, nil for free text)
    # @param checkout [Workspace::Commands::WorkflowStart::Here] a checkout of the project
    # @param note [String] the run's note
    # @return [String] the run id
    # @raise [Workspace::Error] code `fetch_failed`, `unknown_base`, `branch_not_allowed`, `branch_exists` or
    #   `claim_lost`, or whatever the dry run or the start refuses with
    def call(store, item, checkout:, note:)
      project = @start_ref.project(checkout.path)
      if (stored = item["checkout"])
        check_stored!(stored, project)
        fetch!(project.root) unless @git.local_branch_exists?(stored["branch"], repo: project.root)
        check_ref!(stored, project)
      else
        fetch!(project.root)
        record!(store, item, choose(item, checkout.path, project))
      end
      start(item, checkout.path, note)
    end

    private

    def fetch!(root)
      return unless origin?(root)

      fetched, detail = begin
        @git.fetch(root)
      rescue Workspace::Error => e
        [false, e.message]
      end
      return if fetched

      detail = detail.to_s.scrub.lines.first.to_s.strip
      raise Workspace::Error.new("Could not fetch from origin: #{detail}", code: "fetch_failed", details: {"remote" => "origin", "detail" => detail})
    end

    # Remotes git can't list count as an origin, so the fetch fails and says why.
    def origin?(root)
      names = @git.remote_names(root)
      names.nil? || names.include?("origin")
    end

    def choose(item, path, project)
      base = settle_base(item["base"], project.root)
      ref = item.dig("spec", "ref")
      # Before the dry run, which could refuse the main checkout's uncommitted changes first.
      refuse_protected!(resolve(ref, project).branch, project) if ref
      row = dry_run(item, base, path)
      ref = row.dig("decision", "ref") if item["kind"] == "go"
      branch = row["branch"]
      refuse_protected!(branch, project)
      refuse_taken!(branch, row["path"], worktree: true) unless row["would_create"]
      refuse_taken!(branch, row["path"], worktree: false) if ref.nil? && (@git.branch_exists?(branch, repo: project.root) || File.exist?(row["path"]))
      # `start` checks a pull request out itself and refuses one whose local branch was left without a worktree.
      refuse_taken!(branch, row["path"], worktree: false) if ref && resolve(ref, project).pr && @git.local_branch_exists?(branch, repo: project.root)

      project_workspace = @workflow_start.locate_project(path)[:project_workspace]
      {"branch" => branch, "workspace" => WorkspaceName.join(project_workspace, @git.sanitize_for_filesystem(File.basename(row["path"]))),
       "path" => row["path"], "base" => base, "workflow" => row["workflow"], "ref" => ref}
    end

    def resolve(ref, project) = @start_ref.call(ref, root: project.root)

    # The start point as `git worktree add` takes it, judged in the main checkout, where that runs.
    def settle_base(base, root)
      if base
        found = [base, "origin/#{base}"].find { |ref| commit?(root, ref) }
        return found if found

        raise unknown_base("--base #{base.inspect} is not a branch, tag or commit of this repository, nor a branch on origin", base)
      end

      default = @git.default_branch_name(root)
      ref = origin?(root) ? "origin/#{default}" : default if default
      return ref if ref && commit?(root, ref)

      raise unknown_base("The default branch#{" #{ref}" if ref} could not be found", ref)
    end

    def unknown_base(problem, base)
      Workspace::Error.new("#{problem}, so nothing was started.", code: "unknown_base", details: {"base" => base})
    end

    # `rev-parse` also answers `^REF`, which is not a commit to start from.
    def commit?(root, ref)
      !ref.start_with?("-") && @git.rev_parse(root, ref).to_s.match?(/\A\h{40,64}\z/)
    end

    # A reused worktree with changes is refused by the dry run itself; here that worktree is the problem, not its changes.
    def dry_run(item, base, path)
      spec = item["spec"]
      if item["kind"] == "go"
        @go.call(argument: spec["argument"], text: spec["text"] || false, workflow: spec["workflow"], inputs: spec["inputs"] || {},
          base: base, project: path, branch: branch_name(item), dry_run: true)
      else
        @workflow_start.call(id: spec["workflow"], prompt: prompt(item), inputs: spec["inputs"] || {}, base: base, root: path, dry_run: true,
          **work_on(spec["ref"], branch_name(item)))
      end
    rescue Workspace::Error => e
      raise unless e.code == "dirty_worktree"

      taken = e.details["path"]
      refuse_taken!(@git.worktree_branch(taken), taken, worktree: true)
    end

    # The item's id makes the name its own, so the same text queued again gets another branch.
    def branch_name(item)
      words = [prompt(item), item.dig("spec", "argument"), item.dig("spec", "workflow")].map { |text| StartRef.slug(text) }
      "#{words.find { |word| !word.empty? } || FALLBACK_NAME}-#{item["id"]}"
    end

    # A `go` argument is the prompt when it is a sentence, also one a ref was read out of.
    def prompt(item)
      return item.dig("spec", "prompt") unless item["kind"] == "go"

      argument = item.dig("spec", "argument")
      argument if argument&.match?(SENTENCE)
    end

    def work_on(ref, branch) = ref ? {ref: ref} : {own_branch: branch}

    def record!(store, item, chosen)
      answer = store.transaction { |queue| queue.record_checkout(item["id"], claim: item["claim"], checkout: chosen) }
      if answer == :lost
        raise Workspace::Error.new("Work-queue item #{item["id"]} is no longer claimed by this start, so nothing was started.",
          code: "claim_lost", details: {"id" => item["id"]})
      end
      item["checkout"] = chosen
    end

    # The stored checkout was free when it was chosen; a person may have used its branch or directory since.
    def check_stored!(stored, project)
      branch, path = stored.values_at("branch", "path")
      refuse_protected!(branch, project)
      real = real_path(path)
      unless @git.worktree_exists?(real)
        other = @git.find_worktree_by_branch(branch, repo: project.root)
        refuse_taken!(branch, other, worktree: true) if other && real_path(other) != real
        return
      end

      refuse_half_made!(branch, path) if @git.worktree_locked?(project.root, path)
      held = @git.worktree_branch(path)
      return if held == branch

      raise Workspace::Error.new("The checkout at #{path} holds #{held || "no branch"}, not #{branch}, which this item was to work on, so nothing was started.",
        code: "branch_exists", details: {"branch" => branch, "path" => path, "worktree" => true, "held" => held})
    end

    # Git lists worktrees by their real path, and a project reached through a symlink stores another one. The part
    # of a path that does not exist yet stays as written.
    def real_path(path)
      File.realpath(path)
    rescue SystemCallError
      parent = File.dirname(path)
      (parent == path) ? path : File.join(real_path(parent), File.basename(path))
    end

    # The start reads the ref again, and a JIRA key takes the name of a branch that matches it without case, so
    # one made or fetched since the checkout was stored could take the run elsewhere.
    def check_ref!(stored, project)
      ref, branch, path = stored.values_at("ref", "branch", "path")
      return unless ref

      now = resolve(ref, project).branch
      return if now == branch

      raise Workspace::Error.new("#{ref} now names the branch #{now}, not #{branch}, which this item was to work on, so nothing was started. Rename or delete one of the two, then add the item again.",
        code: "branch_exists", details: {"branch" => branch, "path" => path, "worktree" => @git.worktree_exists?(real_path(path)), "ref_branch" => now})
    end

    # Git locks a worktree while it fills it, so one whose `git worktree add` was killed stays locked. The lock's
    # reason is in the user's language, so any lock counts.
    def refuse_half_made!(branch, path)
      raise Workspace::Error.new("The worktree at #{path} is locked: git was most likely stopped while making it, so its files may be incomplete, and nothing was started. " \
        "If it holds nothing you need, remove it with `git worktree remove --force --force #{Shellwords.escape(path)}`, then add the item again.",
        code: "branch_exists", details: {"branch" => branch, "path" => path, "worktree" => true, "locked" => true})
    end

    def refuse_protected!(branch, project)
      protection = @protected_branch.call(branch, project) or return

      raise Workspace::Error.new("A work-queue item with its own worktree does not run on #{branch} (#{protection[:reason].tr("_", " ")}), so nothing was started.",
        code: "branch_not_allowed", details: {"branch" => branch, "path" => protection[:path], "reason" => protection[:reason]})
    end

    def refuse_taken!(branch, path, worktree:)
      problem = if !worktree then "The branch #{branch} or the path #{path} already exists"
      elsif branch then "The branch #{branch} already has a worktree at #{path}"
      else "There is already a worktree at #{path}, with no branch checked out"
      end
      advice = worktree ? "Finish or kill that workspace" : "Rename or delete what is there"
      raise Workspace::Error.new("#{problem}, and this item needs one of its own, so nothing was started. #{advice}, then add the item again.",
        code: "branch_exists", details: {"branch" => branch, "path" => path, "worktree" => worktree})
    end

    def start(item, path, note)
      stored = item["checkout"]
      row = @workflow_start.call(id: stored["workflow"], prompt: prompt(item), inputs: item.dig("spec", "inputs") || {}, base: stored["base"], note: note,
        headless: @launch_mode.resolve(item["headless"] || nil).headless, root: path, **work_on(stored["ref"], stored["branch"]))
      row.dig("run", "id")
    end
  end
end
