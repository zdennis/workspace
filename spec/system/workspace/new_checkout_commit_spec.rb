require "spec_helper"
require "fileutils"
require "open3"
require "stringio"
require "tmpdir"

# Guards against drift: each row names the commit first, then runs the real `start` and compares the
# new worktree's HEAD. When a row fails, NewCheckoutCommit no longer follows `start`: fix the class.
RSpec.describe Workspace::NewCheckoutCommit do
  let(:git) { Workspace::Git.new(output: StringIO.new, input: StringIO.new) }
  let(:repo_remote) { Workspace::RepoRemote.new(ssh_hosts: instance_double(Workspace::SshHostResolver, hostname: nil)) }
  subject(:namer) { described_class.new(git: git, repo_remote: repo_remote) }

  let(:main) { File.join(@dir, "proj") }
  let(:origin) { File.join(@dir, "origin.git") }
  let(:other) { File.join(@dir, "other") }

  around do |example|
    Dir.mktmpdir("new-checkout") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  def sh(path, *args)
    out, status = Open3.capture2e("git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-C", path, *args)
    raise "git #{args.join(" ")} failed: #{out}" unless status.success?
    out.strip
  end

  def commit(path, message)
    sh(path, "commit", "-q", "--allow-empty", "-m", message)
    sh(path, "rev-parse", "HEAD")
  end

  # Commits on +branch+ in the second clone and pushes it, which the main checkout does not know until it fetches.
  def push_from_other(branch)
    sh(other, "checkout", "-q", "-B", branch)
    commit(other, "#{branch} elsewhere").tap { sh(other, "push", "-q", "origin", branch) }
  end

  # The main checkout ends on main, one unpushed commit ahead of origin/main, so the two can't be mixed up.
  before do
    sh(@dir, "init", "-q", "--bare", "-b", "main", origin)
    sh(@dir, "init", "-q", "-b", "main", main)
    @first = commit(main, "first")
    sh(main, "remote", "add", "origin", origin)
    sh(main, "push", "-q", "origin", "main")
    sh(main, "fetch", "-q", "origin")
    sh(main, "remote", "set-head", "origin", "main")
    sh(@dir, "clone", "-q", origin, other)
    @ahead = commit(main, "ahead of origin")
  end

  def start(branch, base: nil)
    settings = CLITestHelpers::FakeProjectSettings.new
    project_config = instance_double(Workspace::ProjectConfig, existing_name: nil, create_worktree: "proj.worktree-x", settle_worktree_name: "proj.worktree-x")
    launch = instance_double(Workspace::Commands::Launch)
    command = Workspace::Commands::Start.new(git: git, lineage: LineageSupport.lineage, project_config: project_config, project_settings: settings,
      launch_command: launch, which: ->(_) { false }, output: StringIO.new, input: StringIO.new, error_output: StringIO.new)
    command.payload(branch, base: base, yes: true, no_launch: true, root: main)
  end

  def expect_start_to_hold(expected, branch, base: nil, label: nil)
    named = namer.call(main, branch: branch, base: base)
    started = start(branch, base: base)

    expect(started.dig(:json, "created")).to be(true)
    expect(sh(started.dig(:json, "path"), "rev-parse", "HEAD")).to eq(named.commit)
    expect(named.commit).to eq(expected)
    expect(named.label).to eq(label) if label
  end

  it "names a local branch, not a tag of the same name, and ignores the base" do
    sh(main, "checkout", "-q", "-b", "topic")
    tip = commit(main, "topic")
    sh(main, "checkout", "-q", "main")
    sh(main, "tag", "topic", @first)

    expect_start_to_hold(tip, "topic", base: "origin/main", label: "topic")
  end

  it "names a branch known only on origin" do
    tip = push_from_other("topic")
    sh(main, "fetch", "-q", "origin")

    expect_start_to_hold(tip, "topic", base: "main", label: "origin/topic")
  end

  it "names a branch pushed to origin after the last fetch" do
    tip = push_from_other("topic")

    expect_start_to_hold(tip, "topic", base: "main", label: "origin/topic")
  end

  it "names origin/main for a new branch with that base" do
    expect_start_to_hold(@first, "topic", base: "origin/main", label: "origin/main")
  end

  it "names the local default branch for a new branch with no base" do
    sh(main, "checkout", "-q", "-b", "elsewhere", @first)

    expect_start_to_hold(@ahead, "topic", label: "main")
  end

  it "names where origin/main is now when it moved since the last fetch" do
    moved = push_from_other("main")
    expect(sh(main, "rev-parse", "origin/main")).to eq(@first)

    expect_start_to_hold(moved, "topic", base: "origin/main", label: "origin/main")
  end

  it "names the base when origin has only branches with similar names" do
    push_from_other("topic-2")

    expect_start_to_hold(@first, "topic", base: "origin/main")
  end

  it "names what origin/main was when origin can't be fetched" do
    push_from_other("main")
    FileUtils.mv(origin, "#{origin}.away")

    expect_start_to_hold(@first, "topic", base: "origin/main")
  end

  it "fetches what start fetches when the main checkout's branch tracks another remote" do
    upstream = File.join(@dir, "upstream.git")
    sh(@dir, "clone", "-q", "--bare", origin, upstream)
    sh(main, "remote", "add", "upstream", upstream)
    sh(main, "fetch", "-q", "upstream")
    sh(main, "branch", "-q", "--set-upstream-to", "upstream/main")
    sh(other, "remote", "set-url", "origin", upstream)
    moved = push_from_other("main")

    expect_start_to_hold(moved, "topic", base: "upstream/main")
  end

  it "names the main checkout's HEAD for a name that is another remote's branch" do
    sh(main, "remote", "add", "upstream", origin)
    push_from_other("topic")
    sh(main, "fetch", "-q", "upstream")

    expect_start_to_hold(@ahead, "upstream/topic", base: "origin/main", label: "HEAD")
  end

  {"an annotated tag" => "v1", "HEAD" => "HEAD~1", "a commit message search" => ":/first"}.each do |what, base|
    it "reads #{what} as the base the way git worktree add does" do
      sh(main, "tag", "-a", "-m", "one", "v1", @first)

      expect_start_to_hold(@first, "topic", base: base)
    end
  end

  ["nope", "^main", "main...origin/main", "main^{tree}", ""].each do |base|
    it "refuses the base #{base.inspect}, which start can't use either" do
      expect { namer.call(main, branch: "topic", base: base) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_base") }
      expect { start("topic", base: base) }.to raise_error(Workspace::Error, /invalid reference/)
    end
  end

  it "refuses a default branch that is only on origin, which start can't use either" do
    sh(main, "checkout", "-q", "-b", "elsewhere")
    sh(main, "branch", "-q", "-D", "main")

    expect { namer.call(main, branch: "topic") }.to raise_error(Workspace::Error) { |e| expect(e.details).to eq("base" => "main") }
    expect { start("topic") }.to raise_error(Workspace::Error, /invalid reference/)
  end

  it "names a pull request's head, fetched from the remote that is its repository" do
    sh(other, "checkout", "-q", "-b", "change")
    head = commit(other, "change")
    sh(other, "push", "-q", "origin", "change:refs/pull/7/head")
    allow(git).to receive(:remote_effective_url) { |_, remote| "https://github.com/team/app.git" if remote == "origin" }

    named = namer.call(main, branch: "pr-7", pull_request: {number: "7", repo: "team/app"})

    expect(named.commit).to eq(head)
    expect(git.commit_exists?(main, head)).to be(true)
    expect(namer.call(main, branch: "pr-8", pull_request: {number: "8", repo: "team/app"}))
      .to have_attributes(commit: nil, unreadable: "pull request #8 could not be fetched from origin")
  end
end
