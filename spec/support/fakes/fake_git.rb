# frozen_string_literal: true

# The shared fake of the questions callers ask Workspace::Git about a checkout. Each answer is a
# String (given for every path) or a Hash from the path or directory asked about; nothing starts a
# process, and an unknown path answers nil as real git does on failure. `fake_contract_spec` checks
# that it accepts every call the real class accepts.
#
#   FakeGit.new(remote_url: "git@h:o/r.git")
#   FakeGit.new(paths: {"/repo" => {git_dir: ".git"}}, head_name: {"/repo" => "main"})
class FakeGit
  CONTROL_METHODS = %i[calls].freeze

  # @return [Array<Array>] each call as `[method, *arguments]`
  attr_reader :calls

  # @param remote_url [String, Hash, nil] origin's url per path
  # @param paths [Hash{String=>Hash{Symbol=>String}}] `path_of` answers per directory, then `:git_dir`, `:common_dir`, `:toplevel`
  # @param head_name [String, Hash, nil] `head_name` per directory
  # @param current_branch_name [String, Hash, nil] `current_branch_name` per directory
  # @param worktree_branch [String, Hash, nil] `worktree_branch` per checkout
  # @param common_dir_from_files [String, Hash, nil] `common_dir_from_files` per checkout
  # @param root [String, nil] what `root` answers
  # @param remote_names [Array<String>, Hash, nil] `remote_names` per checkout
  # @param path_in_commit [Boolean, Hash, nil] `path_in_commit?`, per `[commit, file]` when a Hash
  # @param fetch_commit [String, Hash, nil] `fetch_commit`, per `[remote, ref]` when a Hash
  # @param commit_vs_base [Hash, Proc, nil] `commit_vs_base` per commit when a Hash; a Proc is called with `(path, commit)`
  # @param fetch [Array, Proc, nil] `fetch`'s `[success, stderr]`; a Proc is called with `(path, *refs)`; a Proc may raise
  def initialize(remote_url: nil, paths: {}, head_name: nil, current_branch_name: nil, worktree_branch: nil, common_dir_from_files: nil, root: nil, remote_names: nil, path_in_commit: nil, fetch_commit: nil, commit_vs_base: nil, fetch: nil)
    @remote_url = remote_url
    @paths = paths
    @head_name = head_name
    @current_branch_name = current_branch_name
    @worktree_branch = worktree_branch
    @common_dir_from_files = common_dir_from_files
    @root = root
    @remote_names = remote_names
    @path_in_commit = path_in_commit
    @fetch_commit = fetch_commit
    @commit_vs_base = commit_vs_base
    @fetch = fetch
    @calls = []
  end

  def remote_url(path) = answer(:remote_url, @remote_url, path)

  def path_of(dir, what)
    @calls << [:path_of, dir, what]
    @paths.fetch(dir, {})[what]
  end

  def head_name(dir) = answer(:head_name, @head_name, dir)

  def current_branch_name(dir) = answer(:current_branch_name, @current_branch_name, dir)

  def worktree_branch(path) = answer(:worktree_branch, @worktree_branch, path)

  def common_dir_from_files(path) = answer(:common_dir_from_files, @common_dir_from_files, path)

  def remote_names(path) = answer(:remote_names, @remote_names, path)

  def path_in_commit?(path, commit, file)
    @calls << [:path_in_commit?, path, commit, file]
    @path_in_commit.is_a?(Hash) ? @path_in_commit[[commit, file]] : @path_in_commit
  end

  def fetch_commit(path, remote, ref)
    @calls << [:fetch_commit, path, remote, ref]
    @fetch_commit.is_a?(Hash) ? @fetch_commit[[remote, ref]] : @fetch_commit
  end

  def commit_vs_base(path, commit)
    @calls << [:commit_vs_base, path, commit]
    return @commit_vs_base.call(path, commit) if @commit_vs_base.respond_to?(:call)
    @commit_vs_base.is_a?(Hash) ? @commit_vs_base[commit] : @commit_vs_base
  end

  def fetch(path, *refs, remote: "origin")
    @calls << [:fetch, path, *refs]
    return @fetch.call(path, *refs) if @fetch.respond_to?(:call)
    @fetch || [true, ""]
  end

  def root = answer(:root, @root, nil)

  private

  def answer(method, scripted, argument)
    @calls << [method, argument]
    scripted.is_a?(Hash) ? scripted[argument] : scripted
  end
end
