require "spec_helper"

# WorkQueueBranchCheck against a real repository.
RSpec.describe Workspace::WorkQueueBranchCheck do
  include MoveRepos

  let(:runner) { ->(*args, **kw) { Workspace::TimedProcess.run(*args, **kw) } }
  let(:git) { Workspace::Git.new(output: StringIO.new, input: StringIO.new, runner: runner) }
  let(:start) { sh("rev-parse", "HEAD").strip }
  let(:run) do
    Workspace::WorkflowRun.new("worktree" => repo, "base_sha" => "moved",
      "steps" => {"s1" => {"attempts" => [{"n" => 1, "started_at" => "2026-12-13T10:00:00Z", "head" => {"before" => start, "after" => nil}}]}})
  end

  subject(:check) { described_class.new(git: git, guard: Workspace::WorkflowGuard.new) }

  def result(branch: "main") = check.call(run, branch: branch)

  it "is safe for an untouched checkout, and changes nothing" do
    start
    before = fingerprint

    expect(result).to be_safe
    expect(fingerprint).to eq(before)
  end

  it "names one commit" do
    start
    commit_file("new.rb", "x\n", "add new")

    expect(result.detail).to include("problem" => "commits", "commits" => [include("subject" => "add new")])
  end

  it "is switched on another branch at the same commit" do
    start
    sh("switch", "-q", "-c", "side")

    expect(result.detail).to include("problem" => "switched", "branch" => "side", "start_branch" => "main")
  end

  it "is switched on a detached HEAD at the same commit" do
    start
    sh("switch", "-q", "--detach")

    expect(result.detail).to include("problem" => "switched", "branch" => "HEAD")
    expect(result(branch: "HEAD")).to be_safe
  end

  it "is moved after a commit and a reset to an older commit" do
    commit_file("one.rb", "1\n", "one")
    older = sh("rev-parse", "HEAD").strip
    start
    commit_file("two.rb", "2\n", "two")
    sh("reset", "-q", "--hard", older)
    sh("reset", "-q", "--hard", "HEAD~1")

    expect(result.detail["problem"]).to eq("moved")
  end

  it "is dirty with a modified file" do
    start
    write("app.rb", "changed\n")

    expect(result.detail).to include("problem" => "dirty", "paths" => ["app.rb"])
  end

  it "is dirty with an untracked file" do
    start
    write("scratch.txt", "x\n")

    expect(result.detail).to include("problem" => "dirty", "paths" => ["scratch.txt"])
  end

  it "is safe with only an ignored file" do
    start
    write("debug.log", "ignored\n")

    expect(result).to be_safe
  end

  describe "with an operation left unfinished and a clean tree" do
    # `side` and `main` both change app.rb, so bringing one into the other conflicts.
    before do
      sh("switch", "-q", "-c", "side")
      commit_file("app.rb", "theirs\n", "theirs")
      sh("switch", "-q", "main")
      commit_file("app.rb", "ours\n", "ours")
      commit_file("app.rb", "ours again\n", "ours again")
      start
    end

    def keep_ours
      sh("checkout", "--ours", "app.rb")
      sh("add", "app.rb")
      expect(sh("status", "--porcelain")).to eq("")
      expect(rev("HEAD")).to eq(start)
    end

    it "names a merge resolved to ours and not committed, and a revert and a cherry-pick left the same way" do
      {"merge" => %w[merge side], "cherry_pick" => %w[cherry-pick side], "revert" => %w[revert --no-edit HEAD~1]}.each do |name, command|
        _, finished = sh_status(*command)
        expect(finished).to be(false)
        keep_ours

        expect(result).not_to be_safe
        expect(result.detail).to include("problem" => "operation", "operation" => name, "commits" => [], "paths" => [])
        sh(name.tr("_", "-"), "--abort")
        expect(result).to be_safe
      end
    end

    it "names a bisect that was started and not reset" do
      sh("bisect", "start")

      expect(result.detail).to include("problem" => "operation", "operation" => "bisect")
    end

    it "names a stopped rebase, ahead of the detached HEAD it leaves" do
      sh_status("rebase", "side")

      expect(result.detail).to include("problem" => "operation", "operation" => "rebase", "branch" => "HEAD")
    end
  end

  it "is unreadable when the directory is gone" do
    start
    FileUtils.rm_rf(repo)

    expect(result.detail["problem"]).to eq("unreadable")
  end
end
