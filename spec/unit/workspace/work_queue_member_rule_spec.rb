# frozen_string_literal: true

require "spec_helper"

RSpec.describe Workspace::WorkQueueMemberRule do
  let(:branches) { {"/repo/main" => "main", "/repo/a" => "topic-a", "/repo/b" => "topic-b"} }
  let(:git) { instance_double(Workspace::Git).tap { |git| allow(git).to receive(:worktree_branch) { |path| branches[path] } } }
  let(:protected_branch) do
    instance_double(Workspace::ProtectedBranch).tap do |protected_branch|
      allow(protected_branch).to receive(:call) { |branch, project| {reason: "default_branch", path: nil} if branch == "main" && project.root == "/repo/main" }
    end
  end
  let(:main) { member("app", "/repo/main", "main") }
  let(:a) { member("app.a", "/repo/a") }
  let(:b) { member("app.b", "/repo/b") }
  let(:members) { [main, a, b] }
  let(:vcs) { "git" }
  let(:project) { Workspace::ProjectCatalog::Project.new(name: "app", id: "/repo/main/.git", path: "/repo/main", vcs: vcs, members: members) }
  let(:made_names) { [] }
  let(:made_calls) { [] }
  let(:made) { -> { (made_calls << true) && made_names } }
  let(:reading) { described_class.new(git: git, protected_branch: protected_branch).for(project, members) }

  def member(workspace, path, kind = "worktree", exists: true)
    Workspace::ProjectCatalog::Member.new(workspace: workspace, path: path, kind: kind, configured: true, exists: exists)
  end

  def item(**fields) = {"id" => "aaaa1111", "target" => "any"}.merge(fields.transform_keys(&:to_s))

  def refusal(member, **fields) = reading.refusal(member, item(**fields), made: made)

  def standing(**fields) = reading.standing(item(**fields), made: made).map(&:workspace)

  it "lets an item run in a linked worktree on a branch of its own" do
    expect(refusal(a)).to be_nil
    expect(standing).to eq(%w[app.a app.b])
  end

  it "refuses the main checkout, whatever branch it is on, and asks git nothing" do
    branches["/repo/main"] = "topic"
    expect(refusal(main)).to eq("main_checkout")
    expect(refusal(main, target: "app")).to eq("main_checkout")
    expect(git).not_to have_received(:worktree_branch)
    expect(made_calls).to be_empty
  end

  it "refuses a member on a protected branch, also for an item pinned to it" do
    branches["/repo/a"] = "main"
    expect(refusal(a)).to eq("default_branch")
    expect(refusal(a, target: "app.a")).to eq("default_branch")
    expect(standing(target: "app.a")).to be_empty
  end

  it "refuses a member with no branch, or whose git can't be run" do
    branches.delete("/repo/a")
    allow(git).to receive(:worktree_branch).with("/repo/b").and_raise(Errno::ENOENT)
    expect([refusal(a), refusal(b)]).to eq(%w[no_branch no_branch])
  end

  it "refuses a worktree made for another item, unless the item is pinned to it" do
    made_names << "app.a"
    expect(refusal(a)).to eq("item_worktree")
    expect(refusal(a, target: "app.a")).to be_nil
    expect(standing).to eq(%w[app.b])
    expect(standing(target: "app.a")).to eq(%w[app.a])
  end

  it "refuses a member whose directory is gone, for every item" do
    a.exists = false
    expect(refusal(a)).to eq("gone")
    expect(refusal(a, worktree: true)).to eq("gone")
  end

  it "gives the first reason that applies" do
    made_names.push("app", "app.a")
    branches["/repo/a"] = "main"
    expect(refusal(a)).to eq("item_worktree")
    expect(refusal(main)).to eq("main_checkout")
    main.exists = false
    expect(refusal(main)).to eq("gone")
  end

  it "lets an item with a worktree of its own start from any member there is, main first" do
    made_names << "app.a"
    branches.clear
    expect(standing(worktree: true)).to eq(%w[app app.a app.b])
    expect(standing(worktree: true, target: "app.b")).to eq(%w[app.b])
    expect(git).not_to have_received(:worktree_branch)
    expect(made_calls).to be_empty
  end

  it "takes a blank or missing target as any member" do
    expect([standing(target: nil), standing(target: " ")]).to all(eq(%w[app.a app.b]))
  end

  it "gives each member an item may use with its reason" do
    branches.delete("/repo/b")
    expect(reading.refusals(item, made: made)).to eq([[main, "main_checkout"], [a, nil], [b, "no_branch"]])
    expect(reading.refusals(item(target: "app.b"), made: made)).to eq([[b, "no_branch"]])
    expect(reading.refusals(item(target: "other"), made: made)).to eq([])
  end

  it "reads each member's branch once, one without a branch included" do
    branches.delete("/repo/b")
    reading.read_ahead([item, item(target: "app.a")])
    2.times { standing }
    expect(git).to have_received(:worktree_branch).with("/repo/a").once
    expect(git).to have_received(:worktree_branch).with("/repo/b").once
    expect(git).not_to have_received(:worktree_branch).with("/repo/main")
  end

  it "reads ahead only the members the items can use that are there" do
    b.exists = false
    reading.read_ahead([item(worktree: true), item(target: "app.b")])
    expect(git).not_to have_received(:worktree_branch)
  end

  context "when the project is not a git repository" do
    let(:vcs) { "none" }

    it "refuses only a member that is gone or made for another item" do
      made_names << "app.b"
      reading.read_ahead([item])
      expect(standing).to eq(%w[app app.a])
      a.exists = false
      expect(standing).to eq(%w[app])
      expect(git).not_to have_received(:worktree_branch)
    end
  end
end
