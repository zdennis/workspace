require "tmpdir"

RSpec.describe Workspace::WorkQueueBranchCheck do
  let(:dir) { Dir.mktmpdir }
  let(:clean) { {staged: [], unstaged: [], untracked: [], unmerged: [], intent_to_add: [], submodule: [], deleted: []} }
  let(:git) { double("git", head_name: "feature", rev_parse: "bbb", status_entries: clean, commits_since: [], operation_in_progress: nil, rebase_in_progress?: false) }
  let(:run) { run_with(dir, [["s1", 1, "2026-12-13T10:00:00Z", "bbb"]]) }

  subject(:check) { described_class.new(git: git, guard: guard) }
  let(:guard) { instance_double(Workspace::WorkflowGuard, operation_state: :none) }

  after { FileUtils.remove_entry(dir) if File.exist?(dir) }

  def run_with(worktree, attempts)
    steps = {}
    attempts.each do |step, n, started, before|
      (steps[step] ||= {"attempts" => []})["attempts"] << {"n" => n, "started_at" => started, "head" => {"before" => before, "after" => nil}}
    end
    Workspace::WorkflowRun.new("worktree" => worktree, "base_sha" => "moved", "steps" => steps)
  end

  it "is safe when the branch, the commit and the files are as the item found them" do
    result = check.call(run, branch: "feature")

    expect(result).to be_safe
    expect(result.detail).to eq({})
    expect(result).to be_frozen
  end

  it "reads the whole checkout through the run's worktree" do
    check.call(run, branch: "feature")

    expect(git).to have_received(:rev_parse).with(dir, "HEAD")
    expect(git).to have_received(:head_name).with(dir)
    expect(git).to have_received(:status_entries).with(dir)
  end

  it "is unreadable when git gives no HEAD" do
    allow(git).to receive(:rev_parse).and_return(nil)

    result = check.call(run, branch: "feature")

    expect(result).not_to be_safe
    expect(result.detail).to include("problem" => "unreadable", "start" => "bbb")
  end

  it "is unreadable when git gives no branch name" do
    allow(git).to receive(:head_name).and_return(nil)

    expect(check.call(run, branch: "feature").detail["problem"]).to eq("unreadable")
  end

  it "is unreadable when git gives no status" do
    allow(git).to receive(:status_entries).and_return(nil)

    expect(check.call(run, branch: "feature").detail["problem"]).to eq("unreadable")
  end

  it "is unreadable when the worktree is gone" do
    result = check.call(run_with(File.join(dir, "gone"), [["s1", 1, "2026-12-13T10:00:00Z", "bbb"]]), branch: "feature")

    expect(result.detail).to include("problem" => "unreadable", "commits" => [], "paths" => [])
    expect(git).not_to have_received(:rev_parse)
  end

  it "is unreadable when the run has no worktree" do
    expect(check.call(Workspace::WorkflowRun.new({}), branch: "feature").detail["problem"]).to eq("unreadable")
  end

  it "has an unknown start when the run recorded no commit" do
    result = check.call(run_with(dir, [["s1", 1, "2026-12-13T10:00:00Z", nil]]), branch: "feature")

    expect(result).not_to be_safe
    expect(result.detail["problem"]).to eq("unknown_start")
  end

  it "has an unknown start when the run has no attempts" do
    expect(check.call(run_with(dir, []), branch: "feature").detail["problem"]).to eq("unknown_start")
  end

  it "has an unknown start when the item recorded no branch" do
    expect(check.call(run, branch: nil).detail["problem"]).to eq("unknown_start")
  end

  it "does not fall back to base_sha" do
    run = Workspace::WorkflowRun.new("worktree" => dir, "base_sha" => "bbb")

    expect(check.call(run, branch: "feature").detail["problem"]).to eq("unknown_start")
  end

  it "takes the start from the earliest attempt by started_at across steps, not the first listed" do
    run = run_with(dir, [["s2", 1, "2026-12-13T11:00:00Z", "later"], ["s1", 1, "2026-12-13T10:00:00Z", "bbb"], ["s1", 2, "2026-12-13T12:00:00Z", "latest"]])

    expect(check.call(run, branch: "feature")).to be_safe
  end

  [nil, "not a time"].each do |started|
    it "has an unknown start when the first attempt's time is #{started.inspect}, though a later attempt began at HEAD" do
      run = run_with(dir, [["s1", 1, started, "aaa"], ["s1", 2, "2026-12-13T11:00:00Z", "bbb"]])

      expect(check.call(run, branch: "feature").detail["problem"]).to eq("unknown_start")
    end
  end

  it "has an unknown start, and never hands git the value, when the recorded commit is not a commit id" do
    result = check.call(run_with(dir, [["s1", 1, "2026-12-13T10:00:00Z", "--output=x"]]), branch: "feature")

    expect(result.detail["problem"]).to eq("unknown_start")
    expect(git).not_to have_received(:commits_since)
  end

  it "is switched when another branch is checked out, and still names the commits and paths" do
    allow(git).to receive(:head_name).and_return("other")
    allow(git).to receive(:commits_since).and_return([{"sha" => "abc", "subject" => "work"}])
    allow(git).to receive(:status_entries).and_return(clean.merge(untracked: ["new.rb"]))

    result = check.call(run, branch: "feature")

    expect(result.detail).to include("problem" => "switched", "branch" => "other", "start_branch" => "feature",
      "commits" => [{"sha" => "abc", "subject" => "work"}], "paths" => ["new.rb"], "paths_total" => 1)
  end

  it "is switched for a detached HEAD when the item started on a branch" do
    allow(git).to receive(:head_name).and_return("HEAD")

    expect(check.call(run, branch: "feature").detail["problem"]).to eq("switched")
  end

  it "is safe on a detached HEAD when the item started detached" do
    allow(git).to receive(:head_name).and_return("HEAD")

    expect(check.call(run, branch: "HEAD")).to be_safe
  end

  it "names the commits on top of the start" do
    allow(git).to receive(:rev_parse).and_return("ccc")
    allow(git).to receive(:commits_since).and_return([{"sha" => "abc", "subject" => "work"}])

    result = check.call(run, branch: "feature")

    expect(result.detail).to include("problem" => "commits", "start" => "bbb", "head" => "ccc")
    expect(git).to have_received(:commits_since).with(dir, "bbb", limit: 20)
  end

  it "is moved when HEAD changed with no commits on top of the start" do
    allow(git).to receive(:rev_parse).and_return("aaa")

    expect(check.call(run, branch: "feature").detail["problem"]).to eq("moved")
  end

  it "is dirty for each kind of change, untracked files included, and limits the paths" do
    paths = (1..25).map { |n| "f#{n}.rb" }
    allow(git).to receive(:status_entries).and_return(clean.merge(unstaged: ["a.rb"], untracked: paths))

    result = check.call(run, branch: "feature")

    expect(result.detail).to include("problem" => "dirty", "paths_total" => 26)
    expect(result.detail["paths"].size).to eq(20)
  end

  it "is unsafe for an operation git has no name for, and names none" do
    allow(guard).to receive(:operation_state).with(dir).and_return(:found)

    result = check.call(run, branch: "feature")
    expect(result).not_to be_safe
    expect(result.detail).to include("problem" => "operation")
    expect(result.detail).not_to have_key("operation")
  end

  it "is unreadable when git can't say whether an operation is under way" do
    allow(guard).to receive(:operation_state).and_return(:unknown)

    result = check.call(run, branch: "feature")
    expect(result).not_to be_safe
    expect(result.detail["problem"]).to eq("unreadable")
  end

  it "counts a path listed twice once" do
    allow(git).to receive(:status_entries).and_return(clean.merge(staged: ["a.rb"], unstaged: ["a.rb"]))

    expect(check.call(run, branch: "feature").detail["paths_total"]).to eq(1)
  end
end
