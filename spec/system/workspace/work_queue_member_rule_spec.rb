require "spec_helper"
require "stringio"

# The member rule and a project pass over a real repository with a main checkout on `main` and one linked worktree.
RSpec.describe Workspace::WorkQueueMemberRule do
  include MoveRepos

  let(:git) { Workspace::Git.new(output: StringIO.new, input: StringIO.new) }
  let(:rule) { described_class.new(git: git, protected_branch: Workspace::ProtectedBranch.new(git: git)) }
  let(:topic_path) { File.join(@dir, "topic") }
  let(:main) { member("api", repo, "main") }
  let(:topic) { member("api.topic", topic_path, "worktree") }
  let(:members) { [main, topic] }
  let(:project) { Workspace::ProjectCatalog::Project.new(name: "api", id: File.join(repo, ".git"), path: repo, vcs: "git", members: members) }

  before { sh("worktree", "add", "-q", "-b", "topic", topic_path) }

  def member(workspace, path, kind) = Workspace::ProjectCatalog::Member.new(workspace: workspace, path: path, kind: kind, configured: true, exists: true)

  def reason = rule.for(project, members).refusal(topic, {"target" => "any"}, made: -> { [] })

  it "lets an item run on a branch of its own, and not once that worktree is on the default branch" do
    expect(reason).to be_nil
    sh("switch", "-q", "-c", "elsewhere")
    expect(reason).to be_nil
    sh("switch", "-q", "main", dir: topic_path)
    expect(reason).to eq("default_branch")
  end

  it "refuses a symref to the default branch" do
    sh("switch", "-q", "-c", "elsewhere")
    sh("symbolic-ref", "refs/heads/trunk", "refs/heads/main")
    sh("symbolic-ref", "HEAD", "refs/heads/trunk", dir: topic_path)
    expect(reason).to eq("default_branch")
  end

  it "refuses a detached HEAD, a branch with no commit and a checkout git can't read" do
    sh("switch", "-q", "--detach", dir: topic_path)
    expect(reason).to eq("no_branch")
    sh("switch", "-q", "--orphan", "fresh", dir: topic_path)
    expect(reason).to eq("no_branch")
    File.delete(File.join(topic_path, ".git"))
    expect(reason).to eq("no_branch")
  end

  describe "in a project pass" do
    let(:started) { [] }
    let(:history) { Workspace::WorkQueueHistory.new(path: File.join(@dir, "history.jsonl")) }
    let(:store) { Workspace::WorkQueueStore.new(path: File.join(@dir, "queue.json"), history: history) }
    let(:pass) do
      runs = instance_double(Workspace::WorkflowRunStore, going: [])
      starter = ->(_item, workspace:, **) { (started << workspace) && "wr_1" }
      Workspace::WorkQueueProjectAdvance.new(store_factory: ->(_name) { store }, run_store: runs, starters: {"workflow" => starter},
        worktrees: instance_double(Workspace::WorkQueueWorktree, call: "wr_2"), lock_holder: instance_double(Workspace::LockHolder, start_time: "then"),
        status: instance_double(Workspace::WorkflowStatus), look: instance_double(Workspace::WorkQueueLook, call: nil),
        catalog: instance_double(Workspace::ProjectCatalog), member_rule: rule, lock_namespace: instance_double(Workspace::LockNamespace), workflow_catalog: nil,
        agent_running: ->(_name) { true }, lock_names: ->(*) { [] }, branch_of: ->(path) { git.head_name(path) },
        here: ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) })
    end

    def add(**options) = store.add(kind: "workflow", spec: {"workflow" => "plain"}, **options)[1]["id"]

    before { store.set_enabled(true) }

    it "starts an item pinned to no member in the linked worktree while the main checkout is free" do
      id = add

      expect(pass.call(project: project, members: members)).to match([include("outcome" => "started", "id" => id, "workspace" => "api.topic")])
      expect(started).to eq(["api.topic"])
      expect(store.find(id)).to include("start_branch" => "topic")
    end

    it "goes on to an item with a worktree of its own when the only linked worktree was made for another item" do
      made = add(worktree: true)
      store.transaction do |queue|
        claim = queue.claim_next(claimed_by: {"pid" => 1, "started" => "then"})["claim"]
        queue.record_checkout(made, claim: claim, checkout: {"workspace" => "api.topic", "path" => topic_path, "branch" => "topic"})
        queue.finish(made, outcome: "succeeded", claim: claim)
      end
      add
      own = add(worktree: true)

      expect(pass.call(project: project, members: members)).to match([include("outcome" => "started", "id" => own, "workspace" => "api", "run_id" => "wr_2")])
      expect(started).to be_empty
    end
  end
end
