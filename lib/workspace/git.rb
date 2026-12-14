require "open3"
require "fileutils"
require "timeout"

module Workspace
  # Git and worktree operations for the workspace CLI.
  class Git
    REV_PARSE_FLAGS = {git_dir: "--git-dir", common_dir: "--git-common-dir", toplevel: "--show-toplevel"}.freeze

    # Clears the variables git sets for a hook or a `!` alias, which would otherwise make `git -C PATH`
    # answer for the caller's repository instead of the one at PATH.
    NO_INHERITED_REPO = {"GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_COMMON_DIR" => nil}.freeze

    # @param output [IO] output stream for user-facing messages
    # @param input [IO] input stream for interactive prompts
    # @param logger [Workspace::Logger] debug logger
    # @param runner [#call] `(argv, chdir:, timeout:)` (and `env:` for {#push}) returning `[stdout, stderr, success]`; runs the
    #   time-limited, prompt-free git calls of {#push}, {#fetch}, {#rebase} and the other write operations
    # @param gh_runner [#call] `(env, *argv, chdir:)` returning `[stdout, stderr, status]` as `Open3.capture3` does;
    #   runs the `gh pr checkout` of {#checkout_pr_worktree}, with no time limit
    def initialize(output: $stdout, input: $stdin, logger: Workspace::Logger.new, runner: TimedProcess.method(:run),
      gh_runner: ->(env, *cmd, chdir:) { Open3.capture3(env, *cmd, chdir: chdir) })
      @output = output
      @input = input
      @logger = logger
      @runner = runner
      @gh_runner = gh_runner
    end

    # Seconds `git push` may take.
    PUSH_TIMEOUT = 120

    # Makes git's messages English, which {PushFailure} reads.
    ENGLISH = {"LC_ALL" => "C", "LANGUAGE" => "C"}.freeze

    # Seconds `git fetch` may take.
    FETCH_TIMEOUT = 60

    # Seconds `git rebase` may take.
    REBASE_TIMEOUT = 300

    # Seconds any other git call that changes a checkout may take.
    QUICK_TIMEOUT = 30

    # Seconds a stash push or apply, a switch or a `worktree add` may take: each writes
    # the whole set of changed files, or the whole tree, and may run a hook.
    MOVE_TIMEOUT = 600

    # The file git keeps while each operation is stopped, and the name {#operation_in_progress} gives it.
    OPERATION_FILES = {"MERGE_HEAD" => "merge", "CHERRY_PICK_HEAD" => "cherry_pick", "REVERT_HEAD" => "revert", "BISECT_LOG" => "bisect"}.freeze

    # Pushes a branch to origin. The source is always the full `refs/heads/<branch>`, so a branch
    # named like `+x` can't turn into a forced refspec and a tag of the same name is never sent.
    #
    # @param path [String] the checkout
    # @param branch [String]
    # @param set_upstream [Boolean] pass `-u`
    # @param dest [String, nil] the branch on origin; nil pushes to the branch's own name
    # @param lease [String, nil] a commit id: pass `--force-with-lease=refs/heads/<dest>:<lease>`, which
    #   overwrites the remote branch only while it still points at that commit
    # @return [Array(Boolean, String)] success and git's stderr
    # @raise [Workspace::Error] git is not installed (uncoded), or the push ran past {PUSH_TIMEOUT} seconds (`push_timeout`)
    def push(path, branch, set_upstream: false, dest: nil, lease: nil)
      argv = ["push"]
      argv << "-u" if set_upstream
      argv << "--force-with-lease=refs/heads/#{dest || branch}:#{lease}" if lease
      argv.push("origin", "refs/heads/#{branch}:refs/heads/#{dest || branch}")
      _, stderr, success = @runner.call(["git", *argv], chdir: path, timeout: PUSH_TIMEOUT, env: ENGLISH)
      [success, stderr]
    rescue Errno::ENOENT
      raise Workspace::Error, "git is not installed."
    rescue Timeout::Error
      raise PushFailure.timeout_error(branch, PUSH_TIMEOUT)
    end

    # Fetches from origin.
    #
    # @param path [String] the checkout
    # @param refs [Array<String>] branches to fetch; none fetches everything origin has
    # @param remote [String]
    # @return [Array(Boolean, String)] success and git's stderr
    def fetch(path, *refs, remote: "origin")
      _, stderr, success = run_git(path, "fetch", remote, *refs, timeout: FETCH_TIMEOUT)
      [success, stderr]
    end

    # Whether +remote+ still has +ref+, asked with `ls-remote` so the answer
    # does not depend on the wording of git's messages in the user's locale.
    #
    # @param path [String] the checkout
    # @param remote [String]
    # @param ref [String] a full ref, such as `refs/heads/main`
    # @return [Boolean, nil] nil when the remote could not be asked
    def remote_ref_exists?(path, remote, ref)
      stdout, _, success = run_git(path, "ls-remote", remote, ref, timeout: FETCH_TIMEOUT)
      return nil unless success

      !stdout.strip.empty?
    end

    # The name of the repository's default branch as a local branch: what
    # `origin/HEAD` points at, else the first of `main` and `master` that exists.
    #
    # What `git rev-parse` reports for a directory.
    #
    # @param dir [String] a directory in a checkout
    # @param what [Symbol] :git_dir, :common_dir or :toplevel
    # @return [String, nil] git's stripped answer, nil when git fails or is not installed
    def path_of(dir, what)
      stdout, _, status = capture_git("-C", dir, "rev-parse", REV_PARSE_FLAGS.fetch(what))
      status.success? ? stdout.strip : nil
    rescue Errno::ENOENT
      nil
    end

    # @param dir [String] a directory in a checkout
    # @return [String, nil] `git rev-parse --abbrev-ref HEAD`, stripped: the branch, `HEAD` when detached;
    #   nil when git fails (an unborn branch, no repository) or is not installed
    def head_name(dir)
      stdout, _, status = capture_git("-C", dir, "rev-parse", "--abbrev-ref", "HEAD")
      status.success? ? stdout.strip : nil
    rescue Errno::ENOENT
      nil
    end

    # @param dir [String] a directory in a checkout
    # @return [String, nil] the checked-out branch, nil when HEAD is detached or git fails
    def current_branch_name(dir)
      stdout, _, status = capture_git("-C", dir, "branch", "--show-current")
      return nil unless status.success?
      name = stdout.strip
      name.empty? ? nil : name
    rescue Errno::ENOENT
      nil
    end

    # @param path [String] any checkout of the repository
    # @return [String, nil]
    def default_branch_name(path)
      stdout, _, status = capture_git("-C", path, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD")
      head = stdout.scrub.strip.delete_prefix("origin/")
      exists = ->(name) { ref_exists?(path, "refs/heads/#{name}") || ref_exists?(path, "refs/remotes/origin/#{name}") }
      return head if status.success? && !head.empty? && exists.call(head)
      %w[main master].find(&exists)
    end

    # @param path [String] the checkout
    # @param ref [String]
    # @return [Boolean] whether +ref+ names a commit
    def commit_exists?(path, ref)
      ref_exists?(path, ref)
    end

    # @param path [String] the checkout
    # @param ancestor [String] a ref
    # @param descendant [String] a ref
    # @return [Boolean] whether +ancestor+ is reachable from +descendant+ (a ref is its own ancestor)
    def ancestor?(path, ancestor, descendant)
      _, _, status = capture_git("-C", path, "merge-base", "--is-ancestor", ancestor, descendant)
      status.success?
    end

    # @param path [String] the checkout
    # @return [Array<String>, nil] tracked files with staged or unstaged changes (untracked files do not
    #   count), or nil if git could not answer
    def dirty_tracked_files(path)
      stdout, _, status = capture_git("-C", path, "status", "--porcelain", "--untracked-files=no", "--no-renames", "-z")
      return nil unless status.success?
      stdout.scrub.split("\0").reject(&:empty?).map { |entry| entry[3..] }
    end

    # @param path [String] the checkout
    # @return [Boolean] whether a rebase has stopped in it
    def rebase_in_progress?(path)
      %w[rebase-merge rebase-apply].any? do |dir|
        stdout, _, status = capture_git("-C", path, "rev-parse", "--git-path", dir)
        status.success? && File.exist?(File.expand_path(stdout.strip, path))
      end
    end

    # Whether a linked worktree is locked, which makes `git worktree move` refuse it: `git worktree lock` was run on
    # it, or `git worktree add` is still making it or was killed while it did.
    #
    # @param repo [String] any checkout of the repository
    # @param worktree [String] the worktree to look up
    # @return [Boolean] false for a worktree git does not list, or when git cannot answer
    def worktree_locked?(repo, worktree)
      stdout, _, status = capture_git("-C", repo, "worktree", "list", "--porcelain")
      return false unless status.success?
      target = File.realpath(worktree)
      stdout.scrub.split(/\n\n+/).any? do |block|
        lines = block.lines.map(&:strip)
        listed = lines.find { |line| line.start_with?("worktree ") }&.delete_prefix("worktree ")
        # Git goes on listing a worktree whose directory was deleted.
        listed && File.exist?(listed) && File.realpath(listed) == target && lines.any? { |line| line == "locked" || line.start_with?("locked ") }
      end
    rescue SystemCallError
      false
    end

    # `git worktree move OLD NEW`; git refuses a locked worktree.
    #
    # @param path [String] the main checkout (where git runs)
    # @param old_path [String] the worktree today
    # @param new_path [String] where it goes
    # @return [Array(Boolean, String)] success and git's stderr
    def move_worktree(path, old_path, new_path)
      _, stderr, success = run_git(path, "worktree", "move", old_path, new_path, timeout: QUICK_TIMEOUT)
      [success, stderr]
    end

    # `git branch -m OLD NEW` in +path+; git carries the `branch.OLD.*` config
    # keys to the new name and refuses a name that is taken.
    #
    # @param path [String] a checkout of the repository
    # @param old_name [String]
    # @param new_name [String]
    # @return [Array(Boolean, String)] success and git's stderr
    def rename_branch(path, old_name, new_name)
      _, stderr, success = run_git(path, "branch", "-m", old_name, new_name, timeout: QUICK_TIMEOUT)
      [success, stderr]
    end

    # @param path [String] the checkout
    # @param onto [String] a ref
    # @return [Array(Boolean, String)] success and git's stderr
    def rebase(path, onto)
      _, stderr, success = run_git(path, "rebase", onto, timeout: REBASE_TIMEOUT)
      [success, stderr]
    end

    # @param path [String] the checkout
    # @return [Boolean] whether `git rebase --abort` worked
    def rebase_abort(path)
      _, _, success = run_git(path, "rebase", "--abort", timeout: QUICK_TIMEOUT)
      success
    end

    # @param path [String] the checkout
    # @return [Array<String>] the files a stopped rebase has unmerged
    def conflicted_files(path)
      stdout, _, status = capture_git("-C", path, "diff", "--name-only", "--diff-filter=U", "-z")
      status.success? ? stdout.scrub.split("\0").reject(&:empty?) : []
    end

    # Moves a local branch that is not checked out anywhere to +target+. The
    # caller has checked that it is a fast-forward.
    #
    # @param path [String] any checkout of the repository
    # @param branch [String]
    # @param target [String] a ref
    # @return [Boolean]
    def advance_branch(path, branch, target)
      _, _, success = run_git(path, "update-ref", "refs/heads/#{branch}", target, timeout: QUICK_TIMEOUT)
      success
    end

    # `git merge --ff-only` in a checkout of the branch to move.
    #
    # @param path [String] a checkout whose current branch is the one to move
    # @param target [String] a ref
    # @return [Boolean]
    def fast_forward(path, target)
      _, _, success = run_git(path, "merge", "--ff-only", "--quiet", target, timeout: QUICK_TIMEOUT)
      success
    end

    # Whether the branch's own history once held every commit that +upstream+
    # has and +branch+ lacks, judged by the branch's reflog: true after a
    # rebase of commits already pushed, false when someone else added commits.
    #
    # @param path [String] the checkout
    # @param branch [String] the local branch
    # @param upstream [String] its upstream ref
    # @return [Boolean]
    def upstream_commits_replaced?(path, branch, upstream)
      stdout, _, status = capture_git("-C", path, "reflog", "show", "--format=%H", "-n", "200", "refs/heads/#{branch}")
      return false unless status.success?
      old_tips = stdout.lines.map(&:strip).reject(&:empty?).uniq
      stdout, _, status = capture_git("-C", path, "rev-list", upstream, "--not", "refs/heads/#{branch}", *old_tips)
      status.success? && stdout.strip.empty?
    end

    # @param path [String] the checkout
    # @param upstream [String] a ref
    # @return [Array(Integer, Integer), nil] commits only upstream has, then commits only HEAD has; nil if git could not answer
    def behind_ahead(path, upstream)
      stdout, _, status = capture_git("-C", path, "rev-list", "--left-right", "--count", "#{upstream}...HEAD")
      return nil unless status.success?
      behind, ahead = stdout.split.map(&:to_i)
      [behind, ahead]
    end

    # @return [String, nil] the root of the current git repository
    def root
      stdout, _, status = Open3.capture3("git", "rev-parse", "--show-toplevel")
      status.success? ? stdout.strip : nil
    end

    # @param repo [String, nil] a checkout of the repository to ask (`git -C`); nil asks the process's own
    # @return [String] the default branch name (main or master)
    def default_branch(repo: nil)
      stdout, _, status = Open3.capture3(*in_repo(repo), "symbolic-ref", "refs/remotes/origin/HEAD")
      return stdout.strip.sub("refs/remotes/origin/", "") if status.success? && !stdout.strip.empty?
      system(*in_repo(repo), "show-ref", "--verify", "--quiet", "refs/heads/main") ? "main" : "master"
    end

    # @return [String] the current branch name
    def current_branch
      stdout, _, status = Open3.capture3("git", "rev-parse", "--abbrev-ref", "HEAD")
      status.success? ? stdout.strip : ""
    end

    # @param name [String] branch name
    # @param repo [String, nil] a checkout of the repository to ask (`git -C`); nil asks the process's own
    # @return [Boolean] true if branch exists locally or remotely
    def branch_exists?(name, repo: nil)
      local_branch_exists?(name, repo: repo) || remote_branch_exists?(name, repo: repo)
    end

    # @param name [String] branch name
    # @param repo [String, nil] a checkout of the repository to ask (`git -C`); nil asks the process's own
    # @return [Boolean] true if branch exists locally
    def local_branch_exists?(name, repo: nil)
      system(*in_repo(repo), "show-ref", "--verify", "--quiet", "refs/heads/#{name}")
    end

    # @param name [String] branch name
    # @param repo [String, nil] a checkout of the repository to ask (`git -C`); nil asks the process's own
    # @return [Boolean] true if branch exists on origin
    def remote_branch_exists?(name, repo: nil)
      system(*in_repo(repo), "show-ref", "--verify", "--quiet", "refs/remotes/origin/#{name}")
    end

    # The exact branch names of the repository, read from git's refs, so unlike
    # {#branch_exists?} a name that differs only in case never matches on a
    # case-insensitive filesystem. `origin/HEAD` is a pointer, not a branch.
    #
    # @param path [String] any checkout of the repository
    # @return [Array<String>] local and origin branch names, sorted, each once; empty if git could not answer
    def branch_names(path)
      names_under(path, "refs/heads", "refs/remotes/origin")
    end

    # The exact names of the local branches, which are what a name resolves to first.
    #
    # @param path [String] any checkout of the repository
    # @return [Array<String>] sorted; empty if git could not answer
    def local_branch_names(path)
      names_under(path, "refs/heads")
    end

    # @param repo [String, nil] a checkout of the repository to ask (`git -C`); nil asks the process's own
    # @return [Array<String>] list of remote branch names (without origin/ prefix)
    def fetch_remote_branches(repo: nil)
      Open3.capture3(*in_repo(repo), "fetch", "--prune")
      stdout, _ = Open3.capture3(*in_repo(repo), "branch", "-r")
      stdout.lines.map { |l| l.strip.sub("origin/", "") }.reject { |b| b.include?("->") }
    end

    # @param pattern [String] search pattern
    # @param branches [Array<String>, nil] optional branch list (falls back to fetch_remote_branches)
    # @param repo [String, nil] a checkout of the repository to ask (`git -C`); nil asks the process's own
    # @return [Array<String>] matching branches ordered by priority (exact > contains > case-insensitive)
    def find_matching_branches(pattern, branches: nil, repo: nil)
      remote_branches = branches || fetch_remote_branches(repo: repo)

      exact = remote_branches.select { |b| b == pattern }
      return exact unless exact.empty?

      contains = remote_branches.select { |b| b.include?(pattern) }
      return contains unless contains.empty?

      remote_branches.select { |b| b.downcase.include?(pattern.downcase) }
    end

    # Returns the origin remote URL for a git repository at the given path.
    # Works for both main worktrees and linked worktrees.
    #
    # @param path [String] directory path of the git repository
    # @return [String, nil] the remote URL, or nil if not a git repo or no origin remote
    def remote_url(path)
      stdout, _, status = Open3.capture3("git", "-C", path, "remote", "get-url", "origin")
      status.success? ? stdout.strip : nil
    rescue
      nil
    end

    # Every URL a push to origin goes to: each `remote.origin.pushurl`, else the fetch URL.
    #
    # @param path [String] the checkout
    # @return [Array<String>, nil] nil when git could not say
    def push_urls(path)
      stdout, _, status = capture_git("-C", path, "remote", "get-url", "--push", "--all", "origin")
      status.success? ? stdout.scrub.lines.map(&:strip).reject(&:empty?) : nil
    end

    # Returns true if the given path is a linked git worktree (not the main worktree).
    # Linked worktrees have a `.git` file (not directory) starting with "gitdir:".
    #
    # @param path [String] directory path to check
    # @return [Boolean] true if path is a linked git worktree
    def linked_worktree?(path)
      gitdir = File.join(path, ".git")
      File.file?(gitdir) && File.read(gitdir).start_with?("gitdir:")
    rescue
      false
    end

    # Describes the git checkout containing +path+ by reading `.git` files
    # directly, with no subprocess. Walks up from +path+ to the first `.git`:
    # a directory is a main checkout; a file holds `gitdir: X`, and when
    # `X/commondir` exists the checkout is a linked worktree whose common dir
    # is that `commondir` resolved against X (otherwise, as for a submodule,
    # X itself is the common dir). When a `.git` file can't be parsed, falls
    # back to `git rev-parse`.
    #
    # @param path [String] a directory inside (or at the root of) a checkout
    # @return [Hash, nil] `{toplevel:, common_dir:, linked:}` with absolute
    #   paths, or nil when +path+ isn't inside a git checkout. A `.git` file
    #   whose `gitdir:` target is missing (a broken checkout) gives
    #   `{toplevel:, common_dir: nil, linked: true, broken: true}`.
    def checkout_layout(path)
      dir = File.expand_path(path)
      loop do
        dot_git = File.join(dir, ".git")
        return {toplevel: dir, common_dir: dot_git, linked: false} if File.directory?(dot_git)
        return layout_from_git_file(dir, dot_git) if File.file?(dot_git)
        parent = File.dirname(dir)
        return nil if parent == dir
        dir = parent
      end
    end

    # @param path [String] a directory inside (or at the root of) a checkout
    # @return [String, nil] the absolute shared git directory, or nil when
    #   +path+ isn't inside a git checkout or its checkout is broken; see {#checkout_layout}
    def common_dir_from_files(path)
      checkout_layout(path)&.fetch(:common_dir)
    end

    # Whether the index of the checkout at +dir+ holds +path+, or any file
    # under it when +path+ is a directory, whether or not it is on disk.
    # Case is ignored, so it errs toward "tracked".
    #
    # @param dir [String] the checkout
    # @param path [String] relative to +dir+
    # @return [Boolean]
    # @raise [Workspace::Error] when git can't answer, so a caller never overwrites a file on a guess
    def tracked?(dir, path)
      # A case-insensitive volume (the macOS default) puts `Reviewer.md` at
      # the path of `reviewer.md`, so match the way the file system does.
      # GIT_LITERAL_PATHSPECS=1 in the environment would read `:(icase)` as part of
      # the file name and answer "not tracked" for every path.
      stdout, stderr, status = capture_git("--no-literal-pathspecs", "-C", dir, "ls-files", "-z", "--", ":(icase)#{path}")
      raise Workspace::Error, "Can't tell whether git tracks #{path} in #{dir}: #{stderr.strip}" unless status.success?
      !stdout.empty?
    end

    # Returns the current branch name for a worktree directory.
    # Returns nil if the HEAD is detached, the branch has no commit yet, or an error
    # occurs. Asks for HEAD's full name, so a tag of the same name does not turn the
    # answer into `heads/<name>`, and a branch that is a symref answers its target.
    #
    # @param path [String] worktree directory path
    # @return [String, nil] the branch name, or nil if detached (a rebase in progress too), unborn or error
    def worktree_branch(path)
      stdout, _, status = capture_git("-C", path, "rev-parse", "--symbolic-full-name", "HEAD")
      return nil unless status.success?
      ref = stdout.scrub.strip
      ref.start_with?("refs/heads/") ? ref.delete_prefix("refs/heads/") : nil
    end

    # The branch a name really is: a symref under `refs/heads` answers its target, any
    # other name answers itself.
    #
    # @param path [String] any checkout of the repository
    # @param name [String] branch name
    # @return [String]
    def branch_target(path, name)
      stdout, _, status = capture_git("-C", path, "symbolic-ref", "--quiet", "refs/heads/#{name}")
      status.success? ? stdout.scrub.strip.delete_prefix("refs/heads/") : name
    end

    # @param path [String] worktree path
    # @return [Boolean] true if a worktree exists at the given path
    def worktree_exists?(path)
      stdout, _ = Open3.capture3("git", "-C", path, "worktree", "list", "--porcelain")
      stdout.each_line.any? { |line| line.chomp == "worktree #{path}" }
    end

    # Lists every worktree of the repository containing +repo+, including the
    # main one.
    #
    # @param repo [String] path to any directory inside the repo (defaults to Dir.pwd)
    # @param strict [Boolean] raise when git fails instead of listing nothing
    # @return [Array<String>] absolute worktree paths; a bare repository's own
    #   entry is not a worktree and is left out
    # @raise [Workspace::Error] when +strict+ and git exits non-zero
    def list_worktrees(repo: Dir.pwd, strict: false)
      stdout, stderr, status = capture_git("-C", repo, "worktree", "list", "--porcelain", env: NO_INHERITED_REPO)
      if strict && !status.success?
        detail = stderr.to_s.strip
        raise Workspace::Error, "git worktree list failed in #{repo}#{": #{detail}" unless detail.empty?}"
      end
      stdout.split(/\n\n+/).filter_map do |block|
        lines = block.lines.map(&:strip)
        next if lines.include?("bare")
        lines.find { |line| line.start_with?("worktree ") }&.delete_prefix("worktree ")
      end
    end

    # @param repo [String] path to any directory inside the repo (defaults to Dir.pwd)
    # @return [Array<String>] the branch each worktree has checked out, the main one included; a detached one has none
    def worktree_branches(repo: Dir.pwd)
      stdout, _ = capture_git("-C", repo, "worktree", "list", "--porcelain")
      stdout.each_line.filter_map { |line| line.strip.delete_prefix("branch refs/heads/") if line.start_with?("branch refs/heads/") }
    end

    # Returns the worktree path for a branch, if one exists anywhere.
    #
    # @param branch_name [String] the branch name to search for
    # @param repo [String] path to any directory inside the owning repo (defaults to Dir.pwd)
    # @return [String, nil] the worktree path or nil if no worktree exists for that branch
    def find_worktree_by_branch(branch_name, repo: Dir.pwd)
      stdout, _ = Open3.capture3("git", "-C", repo, "worktree", "list", "--porcelain")
      current_path = nil
      stdout.each_line do |line|
        if line.start_with?("worktree ")
          current_path = line.sub("worktree ", "").strip
        elsif line.strip == "branch refs/heads/#{branch_name}"
          return current_path
        end
      end
      nil
    end

    # @param name [String] input to sanitize
    # @return [String] filesystem-safe version of the name
    def sanitize_for_filesystem(name)
      name.gsub(%r{[/\\:*?"<>|]}, "-").gsub(/-{2,}/, "-").gsub(/^-|-$/, "")
    end

    # @param input [String] user input (JIRA URL, PR URL, +#n+ or +owner/repo#n+ PR ref, JIRA key, or branch name)
    # @return [Hash] parsed result with :type and :value keys; a +:pr_url+ or +:issue_url+ result also has
    #   +:repo+ (+"owner/repo"+, or nil for a bare +#n+) and +:number+
    def parse_start_input(input)
      if (match = input.match(%r{https?://.*atlassian\.net/browse/([A-Za-z]+-\d+)}))
        return {type: :jira_key, value: match[1].upcase}
      end

      if (match = input.match(%r{https?://github\.com/([^/]+/[^/]+)/pull/(\d+)}))
        return {type: :pr_url, value: input, repo: match[1], number: match[2]}
      end

      if (match = input.match(/\A([\w.-]+\/[\w.-]+)?#(\d+)\z/))
        return {type: :pr_url, value: input, repo: match[1], number: match[2]}
      end

      if (match = input.match(%r{https?://github\.com/.+/.+/issues/(\d+)}))
        repo = input.match(%r{https?://github\.com/([^/]+/[^/]+)/issues/})&.[](1)
        return {type: :issue_url, value: "issue-#{match[1]}", repo: repo, number: match[1]}
      end

      if input.match?(/\A[A-Z]+-\d+\z/)
        return {type: :jira_key, value: input}
      end

      {type: :branch, value: input}
    end

    # Checks a pull request out into a new worktree with `gh pr checkout`, which
    # fetches the PR's own head, so it works for PRs from forks as well as
    # same-repo branches. With a +repo+, the branch's `workspace-pr` config records
    # `owner/repo#N`, which `workflow start` compares when it reuses the branch.
    #
    # @param path [String] directory for the new worktree
    # @param number [String] pull request number
    # @param repo [String, nil] "owner/repo" the PR belongs to; nil lets gh use the repo in +chdir+
    # @param branch [String] local branch name for the checkout
    # @param chdir [String] directory gh runs in (the repo the worktree is added to)
    # @param quiet [Boolean] suppress the echoed command
    # @return [void] (gh never prompts: GH_PROMPT_DISABLED is set)
    # @raise [Workspace::Error] if gh is missing, too old for `--worktree`, or the checkout fails
    def checkout_pr_worktree(path, number:, repo:, branch:, chdir:, quiet: false)
      cmd = ["gh", "pr", "checkout", number]
      cmd += ["--repo", repo] if repo
      cmd += ["--worktree", path, "--branch", branch]

      @logger.debug { "git: #{cmd.join(" ")} (in #{chdir})" }
      @output.puts "Running: #{cmd.join(" ")}" unless quiet
      begin
        _, stderr, status = @gh_runner.call({"GH_PROMPT_DISABLED" => "1"}, *cmd, chdir: chdir)
      rescue Errno::ENOENT
        raise Workspace::Error, "`gh` is not installed, but is required to check out a PR. " \
          "Install it, or pass the branch name directly instead of the PR."
      end
      if status.success?
        record_pull_request(chdir, branch, "#{repo}##{number}") if repo
        return
      end

      if stderr.include?("unknown flag: --worktree")
        raise Workspace::Error, "Your `gh` is too old: it has no `gh pr checkout --worktree`. " \
          "Upgrade it (brew upgrade gh)."
      end
      raise Workspace::Error, "Could not check out PR ##{number}#{" from #{repo}" if repo}\n#{stderr.strip}\n" \
        "Make sure you have access and `gh` is authenticated."
    end

    # @param matches [Array<String>] matching branch names
    # @param pattern [String] the original search pattern
    # @return [String, nil] the selected branch or nil if user chose "none"
    def prompt_branch_selection(matches, pattern)
      @output.puts ""
      @output.puts "Multiple remote branches match '#{pattern}':"
      @output.puts ""
      matches.each_with_index do |branch, i|
        @output.puts "  #{i + 1}) #{branch}"
      end
      @output.puts "  0) None — create a new branch instead"
      @output.puts ""
      choice = Prompt.ask(@input, @output, "Choose [1-#{matches.size}, 0]: ")&.strip&.to_i
      if choice && choice > 0 && choice <= matches.size
        matches[choice - 1]
      end
    end

    # @return [String, nil] the chosen base branch or nil if cancelled
    def prompt_base_branch
      db = default_branch
      cur = current_branch

      if cur == db
        return db
      end

      @output.puts ""
      @output.puts "Branch does not exist. Create from:"
      @output.puts ""
      @output.puts "  1) #{db} (default branch)"
      @output.puts "  2) #{cur} (current branch)"
      @output.puts "  3) Cancel"
      @output.puts ""
      choice = Prompt.ask(@input, @output, "Choose [1/2/3]: ")&.strip
      case choice
      when "1", ""
        db
      when "2"
        cur
      end
    end

    # @param path [String] worktree directory path
    # @return [Integer, nil] count of changed tracked files (staged or
    #   unstaged); untracked files are never counted, or nil if git could not answer
    def changed_files_count(path)
      stdout, _, status = capture_git("-C", path, "status", "--porcelain", "--untracked-files=no")
      return nil unless status.success?
      stdout.lines.count { |l| !l.strip.empty? }
    end

    # @param path [String] worktree directory path
    # @return [Array<String>, nil] the names of the repository's remotes, or nil if git could not answer
    def remote_names(path)
      stdout, _, status = capture_git("-C", path, "remote")
      return nil unless status.success?
      stdout.scrub.lines(chomp: true).map(&:strip).reject(&:empty?)
    end

    # @param path [String] worktree directory path
    # @return [Boolean, nil] true if the repository has any remotes, or nil if
    #   git could not answer
    def remotes?(path)
      names = remote_names(path)
      names && !names.empty?
    end

    # Whether +file+ is in +commit+, following symlinks inside the repository (a committed symlinked
    # directory included) as `git cat-file --batch-check --follow-symlinks` does. `cat-file -e` is not
    # used: it does not follow a symlinked directory. A submodule counts as present. A link to an absolute
    # path is judged on this machine; one that leaves the repository by a relative path counts as present,
    # since its target depends on where the checkout will be.
    #
    # @param path [String] any checkout of the repository
    # @param commit [String] a commit id or full ref
    # @param file [String] a path relative to the commit's root
    # @return [Boolean, nil] nil when git could not answer or ran past {QUICK_TIMEOUT}
    def path_in_commit?(path, commit, file)
      request = "#{commit}:#{file}"
      # The request goes in one per line, so a name with a line break is sent NUL-ended with `-z`.
      split = request.match?(/[\r\n]/)
      return nil if split && request.include?("\0")
      argv = ["git", "-C", path, "cat-file", "--batch-check", "--follow-symlinks"]
      argv << "-z" if split
      answer = batch_check(argv, split ? "#{request}\0" : "#{request}\n")
      return nil unless answer
      answer = answer.chomp
      return nil if answer.empty?
      return false if answer.start_with?("dangling", "loop", "notdir")
      # A link that leaves the repository is answered `symlink SIZE` and its target on the next line.
      if answer.start_with?("symlink ")
        target = answer.split("\n", 2).last
        return !target.start_with?("/") || File.exist?(target)
      end
      return true unless answer.end_with?(" missing")
      # A submodule is an entry of the tree, but its commit is in another repository, so it is answered `missing`.
      _, _, status = capture_git("-C", path, "rev-parse", "--verify", "--quiet", request)
      status.success?
    end

    # Brings +ref+ of +remote+ in and gives its commit id, asked of the remote first so the answer does
    # not depend on `FETCH_HEAD`, which another process may overwrite.
    #
    # @param path [String] the checkout
    # @param remote [String]
    # @param ref [String] a full ref, such as `refs/pull/12/head`
    # @return [String, nil] the commit id once it is in the repository, or nil when the remote has no
    #   such ref, could not be asked, or the commit did not arrive
    def fetch_commit(path, remote, ref)
      stdout, _, success = run_git(path, "ls-remote", remote, ref, timeout: FETCH_TIMEOUT)
      return nil unless success
      rows = stdout.scrub.lines.map { |line| line.strip.split(/\s+/, 2) }
      row = rows.find { |_, name| name == ref }
      id = row&.first
      return nil unless id&.match?(/\A\h{40,64}\z/)
      fetch(path, ref, remote: remote)
      fetch(path, id, remote: remote) unless ref_exists?(path, id)
      ref_exists?(path, id) ? id : nil
    rescue Workspace::Error
      nil
    end

    # Counts commits reachable from the worktree's HEAD that are not pushed
    # anywhere: not reachable from any remote-tracking ref, or (when the
    # repository has no remotes) not reachable from any other local branch.
    #
    # @param path [String] worktree directory path
    # @return [Integer, nil] unpushed commit count, or nil if git could not answer
    def unpushed_commit_count(path)
      has_remotes = remotes?(path)
      return nil if has_remotes.nil?

      if has_remotes
        stdout, _, status = capture_git("-C", path, "rev-list", "--count", "HEAD", "--not", "--remotes")
      else
        # --exclude takes the name without refs/heads/ when it applies to --branches.
        exclude = (branch = worktree_branch(path)) ? ["--exclude=#{branch}"] : []
        stdout, _, status = capture_git("-C", path, "rev-list", "--count", "HEAD", "--not", *exclude, "--branches")
      end
      return nil unless status.success?
      stdout.strip.to_i
    rescue SystemCallError
      nil
    end

    # Checks whether a worktree has unsaved work: uncommitted changes to
    # tracked files (untracked files don't count), or commits not pushed anywhere.
    # A worktree whose directory no longer exists has nothing to check for
    # (git can't answer for a path that isn't there) and is treated as having
    # no unsaved work.
    #
    # @param path [String] worktree directory path
    # @return [Hash, Symbol, nil] nil if there is nothing unsaved, :unknown if
    #   git could not answer, or a hash with :changed_files, :unpushed_commits,
    #   and :branch when there is unsaved work
    def unsaved_work(path)
      return nil unless File.directory?(path)

      changed = changed_files_count(path)
      return :unknown if changed.nil?

      unpushed = unpushed_commit_count(path)
      return :unknown if unpushed.nil?

      return nil if changed.zero? && unpushed.zero?

      {changed_files: changed, unpushed_commits: unpushed, branch: worktree_branch(path)}
    end

    # @param path [String] worktree directory path
    # @return [String, nil] the upstream branch's full name (e.g. "origin/main"),
    #   or nil if there is none
    def upstream_branch(path)
      stdout, _, status = capture_git("-C", path, "rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}")
      status.success? ? stdout.strip : nil
    end

    # The upstream a branch is configured with, whether or not its remote branch still exists.
    #
    # @param path [String] the checkout
    # @param branch [String]
    # @return [Array(String, String), nil] the remote name (or ".") and the full ref on it
    #   (`refs/heads/x`), or nil when the branch has no upstream configured
    def upstream_config(path, branch)
      remote, _, remote_status = capture_git("-C", path, "config", "--get", "branch.#{branch}.remote")
      merge, _, merge_status = capture_git("-C", path, "config", "--get", "branch.#{branch}.merge")
      return nil unless remote_status.success? && merge_status.success?

      [remote.strip, merge.strip]
    end

    # A branch's `remote`, `merge` and `workspace-pr` config, each read on its own, with no network.
    #
    # @param path [String] the checkout, or the repository the branch is in
    # @param branch [String]
    # @return [Hash{String=>String, nil}] `"remote"`, `"merge"` and `"pr"` (the `owner/repo#N` that
    #   {#checkout_pr_worktree} recorded), each nil when unset
    def branch_tracking(path, branch)
      {"remote" => "remote", "merge" => "merge", "pr" => "workspace-pr"}.transform_values do |key|
        stdout, _, status = capture_git("-C", path, "config", "--get", "branch.#{branch}.#{key}")
        status.success? ? stdout.strip : nil
      end
    end

    # The URL configured for a remote (`remote.<name>.url`), as written, with no network.
    #
    # @param path [String] the checkout
    # @param name [String] the remote
    # @return [String, nil] nil when the remote has no URL
    def remote_config_url(path, name)
      stdout, _, status = capture_git("-C", path, "config", "--get", "remote.#{name}.url")
      status.success? ? stdout.strip : nil
    end

    # The URL a remote really uses: `remote.<name>.url` with `url.<base>.insteadOf` applied by git, with
    # no network.
    #
    # @param path [String] the checkout
    # @param name [String] the remote
    # @return [String, nil] nil when the remote has no URL, or git failed or ran past {QUICK_TIMEOUT}
    def remote_effective_url(path, name)
      return nil unless remote_config_url(path, name)

      stdout, _, success = run_git(path, "ls-remote", "--get-url", name, timeout: QUICK_TIMEOUT)
      success ? stdout.strip : nil
    rescue Workspace::Error
      nil
    end

    # Removes a branch's upstream config when git cannot resolve it, as `gh pr checkout
    # --worktree` leaves for fork PRs (a URL remote, or a `refs/pull/N/head` merge ref),
    # along with its `pushRemote`. A resolving upstream is left alone. A failed git call
    # is only logged.
    #
    # @param path [String] the checkout
    # @param branch [String]
    # @return [Boolean] true when an unresolved upstream was removed, false when there was
    #   nothing to remove or it could not be removed
    def drop_unresolved_upstream(path, branch)
      _, _, resolved = capture_git("-C", path, "rev-parse", "--verify", "--quiet", "#{branch}@{u}")
      return false if resolved.success?
      return false unless upstream_config(path, branch)

      _, stderr, status = capture_git("-C", path, "branch", "--unset-upstream", branch)
      unless status.success?
        @logger.debug { "git: could not unset the upstream of #{branch}: #{stderr.to_s.strip}" }
        return false
      end

      _, stderr, status = capture_git("-C", path, "config", "--unset", "branch.#{branch}.pushRemote")
      unless status.success? || status.exitstatus == 5
        @logger.debug { "git: could not unset pushRemote of #{branch}: #{stderr.to_s.strip}" }
      end
      true
    rescue SystemCallError => e
      @logger.debug { "git: could not drop the upstream of #{branch}: #{e.message}" }
      false
    end

    # @param path [String] worktree directory path
    # @return [Integer, nil] number of commits on HEAD not in its upstream, or
    #   nil if there is no upstream or git could not answer
    def commits_ahead_of_upstream(path)
      stdout, _, status = capture_git("-C", path, "rev-list", "--count", "@{u}..HEAD")
      status.success? ? stdout.strip.to_i : nil
    end

    # The ref a checkout is measured against for review: the remote default
    # branch (`origin/HEAD`), else the first of `origin/main`, `main`,
    # `origin/master`, `master` that exists.
    #
    # @param path [String] worktree directory path
    # @return [String, nil] a ref name such as "origin/main", or nil when none exists
    def base_ref(path)
      origin_head_ref(path) || %w[origin/main main origin/master master].find { |ref| ref_exists?(path, ref) }
    end

    # @param path [String] worktree directory path
    # @param base [String] a ref, see {#base_ref}
    # @return [Integer, nil] commits on HEAD that are not on +base+, or nil if git could not answer
    def commits_ahead_of(path, base)
      stdout, _, status = capture_git("-C", path, "rev-list", "--count", "#{base}..HEAD")
      status.success? ? stdout.strip.to_i : nil
    end

    # Where a branch's commits stand against the default branch, from local refs only: the one
    # merged rule. With an `origin` remote, merged means on `origin/<default>` (`origin/HEAD`, else
    # `origin/main`, `origin/master`); an origin whose default branch was never fetched reads as
    # not merged. Only with no remote does the local `main` or `master` count.
    #
    # @param path [String] a checkout of the repository
    # @param branch [String] a local branch name
    # @return [Hash, nil] `base` (nil when an origin has no fetched default branch), `ahead` (the
    #   branch's commits the base lacks; nil then), `merged`; nil when the branch or a local base
    #   does not exist or git could not answer
    def branch_vs_base(path, branch)
      return nil unless ref_exists?(path, "refs/heads/#{branch}")
      remote, base = merge_base_choice(path)
      return {"base" => nil, "ahead" => nil, "merged" => false} if base.nil? && remote
      return nil unless base
      stdout, _, status = capture_git("-C", path, "rev-list", "--count", "#{base}..refs/heads/#{branch}")
      return nil unless status.success?
      ahead = stdout.strip.to_i
      {"base" => base, "ahead" => ahead, "merged" => ahead.zero?}
    end

    # Where one commit stands against the default branch, by the same base rule as {#branch_vs_base}.
    #
    # @param path [String] a checkout of the repository
    # @param commit [String] a full commit id; a branch name or a short id is not looked up, since it could name another commit later
    # @return [Hash] `base` (nil when an origin has no fetched default branch) and `merged`: true
    #   when the commit is reachable from the base, false when it is not or an origin has no fetched
    #   default branch; `merged` is nil when the commit is not a full id in the repository or, with no remote,
    #   no local default branch exists
    def commit_vs_base(path, commit)
      remote, base = merge_base_choice(path)
      return {"base" => base, "merged" => nil} unless commit.to_s.match?(/\A\h{40,64}\z/) && commit_exists?(path, commit)
      return {"base" => nil, "merged" => remote ? false : nil} if base.nil?
      {"base" => base, "merged" => ancestor?(path, commit, base)}
    end

    # @param path [String] a checkout of the repository
    # @param branch [String] a local branch name
    # @return [Boolean, nil] whether the branch's commits are on the default branch (see {#branch_vs_base}); nil when unknown
    def merged_into_base?(path, branch)
      branch_vs_base(path, branch)&.fetch("merged")
    end

    # Like {#commits_ahead_of_upstream} but for a named branch: it is qualified by +branch+, not
    # tied to HEAD, because the goal's checkout may have another branch checked out.
    # The upstream side keeps the bare name, since git does not accept `refs/heads/<branch>@{upstream}`.
    #
    # @param path [String] a checkout of the repository
    # @param branch [String] a local branch name
    # @return [Integer, nil] commits the branch has that its upstream lacks; nil with no upstream, a missing upstream ref or a missing branch
    def commits_unpushed(path, branch)
      stdout, _, status = capture_git("-C", path, "rev-list", "--count", "#{branch}@{upstream}..refs/heads/#{branch}")
      status.success? ? stdout.strip.to_i : nil
    end

    # @param path [String] worktree directory path
    # @param base [String] a ref, see {#base_ref}
    # @param limit [Integer] most commits returned
    # @return [Array<Hash>, nil] newest first, each `{"sha" =>, "subject" =>}`, or nil if git could not answer
    def commits_since(path, base, limit:)
      stdout, _, status = capture_git("-C", path, "log", "--no-color", "--format=%h%x09%s", "-n", limit.to_s, "#{base}..HEAD")
      return nil unless status.success?
      stdout.scrub.lines.map { |line| line.chomp.split("\t", 2) }.map { |sha, subject| {"sha" => sha, "subject" => subject.to_s} }
    end

    # Per-file changes from the merge base of +base+ and HEAD to HEAD (what a
    # pull request shows). Committed work only.
    #
    # @param path [String] worktree directory path
    # @param base [String] a ref, see {#base_ref}
    # @return [Array<Hash>, nil] `{"path" =>, "added" =>, "removed" =>}` per file, the counts nil for a
    #   binary file; nil if git could not answer
    def diff_stat(path, base)
      stdout, _, status = capture_git("-C", path, "diff", "--numstat", "--no-renames", "-z", "#{base}...HEAD")
      return nil unless status.success?
      stdout.scrub.split("\0").filter_map do |entry|
        added, removed, file = entry.split("\t", 3)
        next unless file
        {"path" => file, "added" => count_or_nil(added), "removed" => count_or_nil(removed)}
      end
    end

    # Seconds {#diff_patch} may take.
    PATCH_TIMEOUT = 20

    # The unified patch of the range {#diff_stat} summarizes, cut to at most +max_bytes+: at the
    # last line end inside the cap when there is one, else on a UTF-8 character boundary. Colors,
    # external diff drivers and rename detection are off; a binary file shows as git shows it.
    #
    # @param path [String] checkout
    # @param base [String] a ref, see {#base_ref}
    # @param max_bytes [Integer] most bytes of patch text to return
    # @return [Hash, nil] `"text"` (UTF-8, invalid bytes scrubbed), `"bytes"` (the full patch size)
    #   and `"truncated"`; nil if git could not answer or ran past {PATCH_TIMEOUT}
    def diff_patch(path, base, max_bytes:)
      stdout, _, success = @runner.call(
        ["git", "diff", "--no-color", "--no-ext-diff", "--no-renames", "#{base}...HEAD"], chdir: path, timeout: PATCH_TIMEOUT
      )
      return nil unless success
      raw = stdout.b
      if raw.bytesize <= max_bytes
        return {"text" => raw.dup.force_encoding(Encoding::UTF_8).scrub, "bytes" => raw.bytesize, "truncated" => false}
      end

      head = raw.byteslice(0, max_bytes)
      newline = head.rindex("\n".b)
      head = head.byteslice(0, newline + 1) if newline
      head.force_encoding(Encoding::UTF_8)
      # No line end inside the cap: drop a character cut in half at the end (at most 3 bytes).
      3.times { head = head.byteslice(0, head.bytesize - 1).force_encoding(Encoding::UTF_8) unless head.valid_encoding? || head.empty? }
      {"text" => head.scrub, "bytes" => raw.bytesize, "truncated" => true}
    rescue Errno::ENOENT, Timeout::Error
      nil
    end

    # Removes a worktree, untracked files included. Unless force is set, it
    # first re-checks for unsaved work (see #unsaved_work) and refuses, so the
    # check sits right next to the removal rather than minutes before it.
    #
    # @param path [String] worktree path
    # @param force [Boolean] skip workspace's own unsaved-work re-check; git's
    #   own `--force` is passed to `worktree remove` either way
    # @return [void]
    # @raise [Workspace::UnsavedWorkError] if force is false and the worktree has
    #   unsaved work, or git couldn't tell
    # @raise [Workspace::Error] if worktree removal fails
    def remove_worktree(path, force: false)
      unless force
        unsaved = unsaved_work(path)
        if unsaved
          raise UnsavedWorkError.new("Not removing #{path}: #{UnsavedWorkError.describe(unsaved)}.", unsaved: unsaved)
        end
      end

      cmd = ["git", "-C", path, "worktree", "remove", "--force", path]

      @logger.debug { "git: #{cmd.join(" ")}" }
      _, stderr, status = Open3.capture3(*cmd)
      unless status.success?
        raise Workspace::Error, "Error removing worktree: #{stderr.strip}"
      end
    end

    # @param path [String] worktree path
    # @param branch [String] branch name
    # @param base [String, nil] base branch for new branch creation
    # @param repo [String, nil] a checkout of the repository to add the worktree to (`git -C`); nil uses the process's own
    # @return [void]
    # @raise [Workspace::Error] if worktree creation fails
    # @note A branch that exists only on origin is created locally tracking
    #   +origin/<branch>+. A new branch gets no upstream, whatever its base, until
    #   the first push sets one, so a push with no destination can't land on
    #   the base under +push.default=upstream+.
    def create_worktree(path, branch, base: nil, quiet: false, repo: nil)
      cmd = [*in_repo(repo), "worktree", "add"]
      created_branch = false
      if local_branch_exists?(branch, repo: repo)
        cmd += [path, branch]
      elsif remote_branch_exists?(branch, repo: repo)
        # Named outright: git only guesses the upstream when exactly one remote
        # has the branch, and refuses the checkout when several do.
        cmd += ["--track", "-b", branch, path, "origin/#{branch}"]
      else
        cmd += ["--no-track", "-b", branch, path]
        cmd << base if base
        created_branch = true
      end

      @logger.debug { "git: #{cmd.join(" ")}" }
      @output.puts "Running: #{cmd.join(" ")}" unless quiet
      _, stderr, status = Open3.capture3(*cmd)
      unless status.success?
        raise Workspace::Error, "Error creating worktree: #{stderr}"
      end

      mark_workspace_created(path, branch) if created_branch
    end

    # Whether `start` made +branch+ itself (a new branch made with `-b`), as
    # recorded by the `branch.<branch>.workspace-created` marker in +repo+. The marker
    # lives in the shared repository config and goes with the branch on `branch -d`,
    # `-D` and `-m`. A branch whose marker could not be written reads false, and is kept.
    #
    # @param repo [String] a checkout of the repository, or its git directory
    # @param branch [String]
    # @return [Boolean] true only when the marker is set to `true`
    def workspace_created_branch?(repo, branch)
      stdout, _, success = run_git(repo, "config", "--get", "branch.#{branch}.workspace-created", timeout: QUICK_TIMEOUT)
      success && stdout.strip == "true"
    end

    # Deletes a local branch.
    #
    # @param repo [String] a checkout of the repository, or its git directory
    # @param branch [String]
    # @param force [Boolean] `-D` (even when unmerged) instead of `-d`
    # @return [Array(Boolean, String)] success and git's stderr (a missing branch is false)
    def delete_branch(repo, branch, force: false)
      _, stderr, success = run_git(repo, "branch", force ? "-D" : "-d", branch, timeout: QUICK_TIMEOUT, env: ENGLISH)
      [success, stderr]
    end

    # Deletes a branch on a remote with `git push <remote> --delete`.
    #
    # @param repo [String] a checkout of the repository
    # @param remote [String]
    # @param branch [String]
    # @return [Array(Symbol, String)] the outcome and a message (git's stderr, empty when deleted):
    #   `:deleted`, `:not_found` (the remote has no such branch), `:error` (git failed), or
    #   `:timeout` (past {PUSH_TIMEOUT} seconds)
    # @raise [Workspace::Error] git is not installed
    def delete_remote_branch(repo, remote, branch)
      _, stderr, success = @runner.call(["git", "push", remote, "--delete", branch], chdir: repo, timeout: PUSH_TIMEOUT, env: ENGLISH)
      return [:deleted, ""] if success
      return [:not_found, stderr] if stderr.match?(/remote ref does not exist/i)
      [:error, stderr]
    rescue Errno::ENOENT
      raise Workspace::Error, "git is not installed."
    rescue Timeout::Error
      [:timeout, "git push --delete of '#{branch}' did not finish within #{PUSH_TIMEOUT} seconds."]
    end

    # @param path [String] the checkout
    # @return [String, nil] the git operation stopped in it: `merge`, `cherry_pick`, `revert` or `bisect`
    #   (a rebase is {#rebase_in_progress?}); nil when none is, or git could not answer
    def operation_in_progress(path)
      stdout, _, status = capture_git("-C", path, "rev-parse", *OPERATION_FILES.keys.flat_map { |name| ["--git-path", name] })
      return nil unless status.success?
      files = stdout.lines.map(&:chomp)
      OPERATION_FILES.values.zip(files).find { |_, file| file && File.exist?(File.expand_path(file, path)) }&.first
    end

    # The checkout's changes from `git status --porcelain=v2 -z`, every untracked file
    # listed on its own. A staged rename is listed by its new path. An untracked
    # directory that is a repository of its own is listed once, with a trailing `/`.
    #
    # @param path [String] the checkout
    # @return [Hash{Symbol => Array<String>}, nil] `:staged`, `:unstaged`, `:untracked`, `:unmerged`,
    #   `:intent_to_add` (`git add -N` files), `:submodule` (a submodule with any change) and `:deleted`
    #   (tracked paths deleted in the index or the working tree, a rename's old path among them), paths
    #   relative to the checkout root; nil when git could not answer
    def status_entries(path)
      stdout, _, status = capture_git("-C", path, "status", "--porcelain=v2", "-z", "--untracked-files=all", "--ignore-submodules=none")
      return nil unless status.success?
      entries = {staged: [], unstaged: [], untracked: [], unmerged: [], intent_to_add: [], submodule: [], deleted: []}
      tokens = stdout.scrub.split("\0")
      until tokens.empty?
        entry = tokens.shift
        case entry[0]
        when "1", "2"
          fields = entry.split(" ", (entry[0] == "1") ? 9 : 10)
          entries[:deleted] << tokens.shift if entry[0] == "2"
          classify_change(entries, fields[1], fields[2], fields.last)
        when "u" then entries[:unmerged] << entry.split(" ", 11).last
        when "?" then entries[:untracked] << entry[2..]
        end
      end
      entries
    end

    # Tracked files git is told not to look at: marked `--assume-unchanged`, or
    # `--skip-worktree` and on disk (a sparse checkout's skipped files are not).
    # `git status` and `git stash` pass over their changes, and the stash's reset
    # can overwrite them.
    #
    # @param path [String] the checkout root
    # @return [Array<String>, nil] paths relative to the root; nil when git could not answer
    def hidden_files(path)
      stdout, _, status = capture_git("-C", path, "ls-files", "-v", "-z")
      return nil unless status.success?
      stdout.scrub.split("\0").filter_map do |entry|
        tag, file = entry.split(" ", 2)
        next unless file
        file if tag.match?(/\A[a-z]\z/) || (tag == "S" && (File.exist?(File.join(path, file)) || File.symlink?(File.join(path, file))))
      end
    end

    # Two trees that record a checkout's state without changing it: the index as
    # `git write-tree` writes it, and the working tree with untracked files, from
    # `git add -A` into a copy of the index (ignored files are in neither).
    #
    # @param path [String] the checkout root
    # @param skip [Array<String>] directories (relative, such as untracked nested repositories) left out
    #   of the working tree
    # @return [Hash{Symbol => String}, nil] `:index` and `:worktree` tree ids; nil when git could not
    #   write either (an unmerged index, an unreadable file)
    def snapshot_trees(path, skip: [])
      index, _, status = capture_git("-C", path, "write-tree")
      return nil unless status.success?
      index_file, _, status = capture_git("-C", path, "rev-parse", "--git-path", "index")
      return nil unless status.success?
      index_file = File.expand_path(index_file.chomp, path)
      require "tmpdir"
      Dir.mktmpdir("workspace-snapshot") do |dir|
        env = {"GIT_INDEX_FILE" => File.join(dir, "index")}
        FileUtils.cp(index_file, env["GIT_INDEX_FILE"]) if File.file?(index_file)
        excludes = skip.map { |skipped| ":(top,exclude)#{skipped.chomp("/")}" }
        _, _, status = capture_git("--no-literal-pathspecs", "-C", path, "add", "-A", "--", ":/", *excludes, env: env)
        return nil unless status.success?
        worktree, _, status = capture_git("-C", path, "write-tree", env: env)
        return nil unless status.success?
        {index: index.strip, worktree: worktree.strip}
      end
    rescue SystemCallError
      nil
    end

    # @param path [String] any checkout of the repository
    # @param from [String] a tree id
    # @param to [String] a tree id
    # @return [Array<Array(String, String)>, nil] `[status, path]` for each file that differs (`A` only in
    #   +to+, `D` only in +from+, `M` changed, `T` changed type), renames not detected; nil when git could not answer
    def tree_diff(path, from, to)
      stdout, _, status = capture_git("-C", path, "diff-tree", "-r", "-z", "--no-renames", from, to)
      return nil unless status.success?
      stdout.scrub.split("\0").each_slice(2).filter_map { |meta, file| [meta.split(" ").last, file] if file }
    end

    # @param path [String] the checkout
    # @param rev [String] anything `rev-parse` takes
    # @return [String, nil] the commit id it names, or nil when it names none
    def rev_parse(path, rev)
      # All of `:/TEXT` is a search for a commit message, so a suffix would be searched for too.
      named = rev.start_with?(":/") ? rev : "#{rev}^{commit}"
      stdout, _, status = capture_git("-C", path, "rev-parse", "--verify", "--quiet", named)
      status.success? ? stdout.strip : nil
    end

    # @param path [String] any checkout of the repository
    # @param name [String] a would-be branch name
    # @return [Boolean] whether git accepts +name+ as a new branch's name
    def valid_branch_name?(path, name)
      return false if name.empty? || name.start_with?("-")
      _, _, status = capture_git("-C", path, "check-ref-format", "refs/heads/#{name}")
      status.success?
    end

    # The stash entries, newest first.
    #
    # @param path [String] any checkout of the repository
    # @return [Array<Hash>, nil] `{sha:, message:}` each (`message` is the reflog subject, such as
    #   `On main: <message>`); nil when git could not answer
    def stash_list(path)
      stdout, _, status = capture_git("-C", path, "stash", "list", "--format=%H %gs")
      return nil unless status.success?
      stdout.scrub.lines.filter_map do |line|
        sha, message = line.chomp.split(" ", 2)
        {sha: sha, message: message.to_s} if sha
      end
    end

    # A stash entry this process made: its commit and the unique message (tag) it was pushed under.
    Stash = Struct.new(:sha, :tag)

    # Runs `git stash push -m TAG` and finds the entry by its tag, never by its
    # position on the list, which other sessions change. The exit status alone
    # says nothing: git exits 0 when it had nothing to save, and can fail after
    # storing the entry (removing the untracked files failed).
    #
    # @param path [String] the checkout
    # @param tag [String] a message no other entry has
    # @param include_untracked [Boolean] pass `--include-untracked`
    # @return [Array(Stash, Boolean, String)] the entry (nil when no entry has the tag),
    #   whether git succeeded, and git's stderr
    def stash_push(path, tag, include_untracked: false)
      flags = include_untracked ? ["--include-untracked"] : []
      begin
        _, stderr, success = run_git(path, "stash", "push", *flags, "--quiet", "-m", tag, timeout: MOVE_TIMEOUT)
      rescue Workspace::Error => e
        stderr = e.message
        success = false
      end
      entry = stash_list(path)&.find { |candidate| candidate[:message].end_with?(": #{tag}") }
      [entry && Stash.new(entry[:sha], tag), success, stderr]
    end

    # Takes the stash's entry off the list. It is found again by its tag and its
    # commit, and checked with `rev-parse stash@{n}` just before the drop (git refuses
    # `git stash drop <sha>`). If an entry pushed in that instant was dropped instead,
    # it is stored back, so another session's entry is never lost.
    #
    # @param path [String] the checkout
    # @param stash [Stash]
    # @return [Boolean] whether the entry is off the list now (also true when it was never on it)
    def stash_drop(path, stash)
      3.times do
        before = stash_list(path) or return false
        index = before.index { |entry| entry[:sha] == stash.sha && entry[:message].end_with?(": #{stash.tag}") }
        return true unless index
        named, _, status = capture_git("-C", path, "rev-parse", "--verify", "--quiet", "stash@{#{index}}")
        next unless status.success? && named.strip == stash.sha
        # git prints "Dropped stash@{n} (<id>)", in any language with the id in parentheses.
        stdout, = run_git(path, "stash", "drop", "stash@{#{index}}", timeout: QUICK_TIMEOUT)
        dropped = stdout.to_s[/\((\h{40,64})\)/, 1]
        after = stash_list(path) or return false
        return true if dropped == stash.sha || (dropped.nil? && after.none? { |entry| entry[:sha] == stash.sha })
        restore = dropped ? [dropped] : before.map { |entry| entry[:sha] } - after.map { |entry| entry[:sha] } - [stash.sha]
        restore.each { |other| stash_store(path, other) }
      end
      false
    end

    # Applies a stash commit; an entry for it stays on the list.
    #
    # @param path [String] the checkout
    # @param sha [String] a stash commit, on the stash list or not
    # @param index [Boolean] pass `--index`, keeping staged changes apart
    # @return [Array(Boolean, String)] whether `git stash apply` worked, and git's stderr
    def stash_apply(path, sha, index: false)
      flags = index ? ["--index"] : []
      _, stderr, success = run_git(path, "stash", "apply", *flags, "--quiet", sha, timeout: MOVE_TIMEOUT)
      [success, stderr]
    end

    # Points +ref+ at +sha+, only when +ref+ does not exist yet.
    #
    # @param path [String] any checkout of the repository
    # @param ref [String] a full ref name
    # @param sha [String]
    # @return [Boolean]
    def pin_ref(path, ref, sha)
      _, _, success = run_git(path, "update-ref", ref, sha, "", timeout: QUICK_TIMEOUT)
      success
    end

    # The refs under +prefix+, oldest first.
    #
    # @param path [String] any checkout of the repository
    # @param prefix [String] a ref prefix ending in `/`
    # @return [Array<Hash>, nil] `{ref:, sha:, date:}` each (`date` is the commit's ISO date);
    #   nil when git could not answer
    def refs_under(path, prefix)
      stdout, _, status = capture_git("-C", path, "for-each-ref", "--sort=creatordate",
        "--format=%(refname) %(objectname) %(creatordate:iso-strict)", prefix)
      return nil unless status.success?
      stdout.scrub.lines.filter_map do |line|
        ref, sha, date = line.chomp.split(" ", 3)
        {ref: ref, sha: sha, date: date} if ref && sha
      end
    end

    # Deletes +ref+, only while it still points at +sha+.
    #
    # @param path [String] any checkout of the repository
    # @param ref [String] a full ref name
    # @param sha [String]
    # @return [Boolean]
    def delete_ref(path, ref, sha)
      _, _, success = run_git(path, "update-ref", "-d", ref, sha, timeout: QUICK_TIMEOUT)
      success
    end

    # `git switch --no-overwrite-ignore`: without the flag git silently replaces an
    # ignored file that +branch+ tracks. The repository's `post-checkout` hook runs,
    # and its exit status becomes git's, so judge the result by {#worktree_branch}.
    #
    # @param path [String] the checkout
    # @param branch [String] an existing local branch
    # @return [Array(Boolean, String)] git's success and stderr
    def switch(path, branch)
      _, stderr, success = run_git(path, "switch", "--no-overwrite-ignore", "--quiet", branch, timeout: MOVE_TIMEOUT)
      [success, stderr]
    end

    # `git worktree add` at +worktree+: the existing local +branch+, or, with
    # +start_point+, a new branch made there. The `post-checkout` hook runs, so
    # judge the result by the worktree's state, not the exit status.
    #
    # @param repo [String] any checkout of the repository
    # @param worktree [String] the new worktree's absolute path
    # @param branch [String]
    # @param start_point [String, nil] a commit to make +branch+ at; nil checks out the existing branch
    # @return [Array(Boolean, String)] git's success and stderr
    def create_worktree_at(repo, worktree, branch, start_point: nil)
      argv = start_point ? ["-b", branch, worktree, start_point] : [worktree, branch]
      _, stderr, success = run_git(repo, "worktree", "add", "--quiet", *argv, timeout: MOVE_TIMEOUT)
      [success, stderr]
    end

    private

    # The one choice of base for the merged rule: the origin's default branch when a remote exists
    # (nil when never fetched), else the local main or master.
    #
    # @return [Array] `[remote present, base ref or nil]`
    def merge_base_choice(path)
      remote = !remote_url(path).nil?
      base = remote ? remote_default_ref(path) : %w[main master].find { |name| ref_exists?(path, "refs/heads/#{name}") }
      [remote, base]
    end

    def in_repo(repo)
      repo ? ["git", "-C", repo] : ["git"]
    end

    # Puts a stash commit back on the list under its own subject, which is the
    # message `git stash list` showed for it ("On main: ...").
    def stash_store(path, sha)
      subject, _, status = capture_git("-C", path, "log", "-1", "--format=%s", sha)
      message = status.success? ? subject.scrub.strip : "restored #{sha}"
      run_git(path, "stash", "store", "-m", message, sha, timeout: QUICK_TIMEOUT)
    end

    def classify_change(entries, xy, submodule, file)
      if xy == ".A"
        entries[:intent_to_add] << file
      elsif submodule.start_with?("S")
        entries[:submodule] << file
      else
        entries[:staged] << file unless xy[0] == "."
        entries[:unstaged] << file unless xy[1] == "."
        entries[:deleted] << file if xy.include?("D")
      end
    end

    # Records which pull request +branch+ holds; a failure is only logged.
    def record_pull_request(path, branch, pr)
      _, stderr, status = capture_git("-C", path, "config", "branch.#{branch}.workspace-pr", pr)
      @logger.debug { "git: could not record the pull request of #{branch}: #{stderr.to_s.strip}" } unless status.success?
    rescue SystemCallError => e
      @logger.debug { "git: could not record the pull request of #{branch}: #{e.message}" }
    end

    # Records that workspace created +branch+; a failure is only logged.
    def mark_workspace_created(path, branch)
      _, stderr, status = capture_git("-C", path, "config", "branch.#{branch}.workspace-created", "true")
      @logger.debug { "git: could not mark #{branch} as workspace-created: #{stderr.to_s.strip}" } unless status.success?
    rescue SystemCallError => e
      @logger.debug { "git: could not mark #{branch} as workspace-created: #{e.message}" }
    end

    # Runs git in +path+ through the runner, turning a missing git and a
    # timeout into errors.
    def run_git(path, *args, timeout:, env: nil)
      return @runner.call(["git", *args], chdir: path, timeout: timeout, env: env) if env
      @runner.call(["git", *args], chdir: path, timeout: timeout)
    rescue Errno::ENOENT
      raise Workspace::Error, "git is not installed."
    rescue Timeout::Error
      raise Workspace::Error, "git #{args.first} did not finish within #{timeout} seconds."
    end

    # Runs a git call that reads +input+ on standard input, in a process group stopped at {QUICK_TIMEOUT}.
    #
    # @return [String, nil] stdout, or nil when git failed, is missing or ran out of time
    def batch_check(argv, input)
      Open3.popen3(*argv, pgroup: true) do |stdin, stdout, stderr, waiter|
        reader = Thread.new { stdout.read }
        errors = Thread.new { stderr.read }
        [reader, errors].each { |thread| thread.report_on_exception = false }
        begin
          stdin.write(input)
        rescue Errno::EPIPE
          nil
        ensure
          stdin.close
        end
        unless waiter.join(QUICK_TIMEOUT)
          stop_group(waiter)
          return nil
        end
        errors.join
        waiter.value.success? ? reader.value.scrub : nil
      end
    rescue SystemCallError
      nil
    end

    def origin_head_ref(path)
      stdout, _, status = capture_git("-C", path, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD")
      head = stdout.scrub.strip
      head if status.success? && !head.empty? && ref_exists?(path, head)
    end

    def remote_default_ref(path)
      origin_head_ref(path) || %w[origin/main origin/master].find { |ref| ref_exists?(path, ref) }
    end

    def ref_exists?(path, ref)
      _, _, status = capture_git("-C", path, "rev-parse", "--verify", "--quiet", "#{ref}^{commit}")
      status.success?
    end

    # numstat prints "-" for a binary file.
    def count_or_nil(text)
      text.match?(/\A\d+\z/) ? text.to_i : nil
    end

    def layout_from_git_file(dir, dot_git)
      gitdir = File.read(dot_git)[/\Agitdir:\s*(.+?)\s*\z/, 1]
      return layout_from_rev_parse(dir) unless gitdir
      gitdir = File.expand_path(gitdir, dir)
      return {toplevel: dir, common_dir: nil, linked: true, broken: true} unless File.directory?(gitdir)
      commondir_file = File.join(gitdir, "commondir")
      if File.file?(commondir_file)
        common = File.expand_path(File.read(commondir_file).strip, gitdir)
        {toplevel: dir, common_dir: common, linked: true}
      else
        {toplevel: dir, common_dir: gitdir, linked: false}
      end
    rescue SystemCallError
      layout_from_rev_parse(dir)
    end

    # The branch names under the given ref prefixes, with those prefixes taken off.
    # `origin/HEAD` is left out, being a pointer and no branch.
    #
    # @param path [String] any checkout of the repository
    # @param prefixes [Array<String>] `refs/heads`, `refs/remotes/origin`
    # @return [Array<String>] sorted, each once; empty if git could not answer
    def names_under(path, *prefixes)
      stdout, _, status = capture_git("-C", path, "for-each-ref", "--format=%(refname)", *prefixes)
      return [] unless status.success?

      refs = stdout.scrub.lines(chomp: true) - ["refs/remotes/origin/HEAD"]
      refs.map { |ref| ref.delete_prefix("refs/heads/").delete_prefix("refs/remotes/origin/") }.uniq.sort
    end

    # Runs git in a process group of its own and, if the calling thread is
    # killed while waiting (a read that ran out of time), stops that group:
    # SIGTERM, then SIGKILL after a second.
    #
    # @return [Array(String, String, Process::Status)] stdout, stderr, status
    def capture_git(*args, env: {})
      Open3.popen3(env, "git", *args, pgroup: true) do |stdin, stdout, stderr, waiter|
        stdin.close
        errors = Thread.new { stderr.read }
        begin
          [stdout.read, errors.value, waiter.value]
        ensure
          stop_group(waiter) if waiter.alive?
        end
      end
    end

    def stop_group(waiter)
      Process.kill("TERM", -waiter.pid)
      Process.kill("KILL", -waiter.pid) unless waiter.join(1)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end

    def layout_from_rev_parse(dir)
      stdout, _, status = capture_git("-C", dir, "rev-parse", "--show-toplevel", "--git-common-dir", "--absolute-git-dir", env: NO_INHERITED_REPO)
      return nil unless status.success?
      toplevel, common, git_dir = stdout.lines.map(&:strip)
      return nil unless toplevel && common && git_dir
      common = File.expand_path(common, dir)
      {toplevel: toplevel, common_dir: common, linked: File.realpath(common) != File.realpath(git_dir)}
    rescue SystemCallError
      nil
    end
  end
end
