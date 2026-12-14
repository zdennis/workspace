module Workspace
  # Names the commit a worktree that `start` has not made yet will hold, so its files can be judged first.
  # It follows {Commands::Start}'s `resolve_or_create_branch` and {Git#create_worktree} step by step, and makes the
  # same fetch; a change in one belongs in the other (`spec/system/workspace/new_checkout_commit_spec.rb` compares them).
  class NewCheckoutCommit
    # @!attribute commit
    #   @return [String, nil] the resolved commit id; nil when it could not be read
    # @!attribute label
    #   @return [String] how messages name the commit, such as `origin/main`
    # @!attribute unreadable
    #   @return [String, nil] why there is no commit id
    Answer = Data.define(:commit, :label, :unreadable)

    # The remotes a pull request may belong to.
    PULL_REQUEST_REMOTES = %w[origin upstream].freeze

    # @param git [Workspace::Git]
    # @param repo_remote [Workspace::RepoRemote] reads which repository a remote's URL names
    def initialize(git:, repo_remote:)
      @git = git
      @repo_remote = repo_remote
    end

    # @param root [String] the project's main checkout, where `git worktree add` runs
    # @param branch [String] the branch the new worktree is for; it has no worktree yet
    # @param base [String, nil] `--base`, read in +root+; used only when the branch is new
    # @param pull_request [Hash, nil] `:number` and `:repo` of the pull request the worktree is for. `:repo` is
    #   `owner/repo` on github.com or `host/owner/repo`; nil is read as the repository of the only remote there is
    #   of origin and upstream, and is unreadable when there are both
    # @return [Answer]
    # @raise [Workspace::Error] code `unknown_base` when the branch is new and git can't find the base or default branch
    def call(root, branch:, base: nil, pull_request: nil)
      return existing(root, "refs/heads/#{branch}", branch) if @git.local_branch_exists?(branch, repo: root)
      return pull_request_head(root, pull_request) if pull_request
      return on_origin(root, branch) if @git.remote_branch_exists?(branch, repo: root)

      # Fetches, and goes on with what is there when the fetch fails.
      matches = @git.find_matching_branches(branch, repo: root)
      return on_origin(root, branch) if @git.remote_branch_exists?(branch, repo: root)

      # A name that is another remote's branch as `git branch -r` lists it (`upstream/topic`) gets no base from
      # `start`, so git makes the branch at the main checkout's HEAD.
      return new_branch(root, "HEAD", "The main checkout's HEAD") if matches == [branch]
      return new_branch(root, base, "--base #{base.inspect}") if base

      default = @git.default_branch(repo: root)
      new_branch(root, default, "The default branch #{default.inspect}")
    end

    private

    def on_origin(root, branch)
      existing(root, "refs/remotes/origin/#{branch}", "origin/#{branch}")
    end

    # The full ref name keeps a tag of the same name from being read instead.
    def existing(root, ref, label)
      id = commit_id(root, ref)
      Answer.new(commit: id, label: label, unreadable: id ? nil : "git could not read #{ref}")
    end

    # The start point stays as written, since `git worktree add` gets it that way.
    def new_branch(root, start_point, name)
      id = commit_id(root, start_point) unless start_point.start_with?("-")
      return Answer.new(commit: id, label: start_point, unreadable: nil) if id

      raise Workspace::Error.new("#{name} is not a branch, tag or commit of this repository, so nothing was started. A branch on origin may need `git fetch`.",
        code: "unknown_base", details: {"base" => start_point})
    end

    # `rev-parse` also answers a range or `^REF`, which are not a commit to start from.
    def commit_id(root, rev)
      id = @git.rev_parse(root, rev)
      id if id&.match?(/\A\h{40,64}\z/)
    end

    def pull_request_head(root, pull_request)
      number, repo = pull_request.values_at(:number, :repo)
      label = "pull request ##{number}"
      remote = pull_request_remote(root, repo)
      unless remote
        reason = repo ? "neither origin nor upstream is #{repo}, which #{label} belongs to" : "it is not known which repository #{label} belongs to"
        return Answer.new(commit: nil, label: label, unreadable: reason)
      end

      id = @git.fetch_commit(root, remote, "refs/pull/#{number}/head")
      Answer.new(commit: id, label: label, unreadable: id ? nil : "#{label} could not be fetched from #{remote}")
    end

    def pull_request_remote(root, repo)
      urls = PULL_REQUEST_REMOTES.to_h { |remote| [remote, @git.remote_effective_url(root, remote)] }.compact
      return (urls.keys.first if urls.size == 1) unless repo

      wanted = [repo, "github.com/#{repo}"].map(&:downcase)
      urls.keys.find { |remote| wanted.include?(@repo_remote.repository_id(urls[remote])) }
    end
  end
end
