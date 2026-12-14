RSpec.describe Workspace::WorkQueueWorktree do
  around { |example| Dir.mktmpdir { |dir| (@dir = File.realpath(dir)) && example.run } }

  let(:root) { File.join(@dir, "api") }
  let(:origin) { File.join(@dir, "origin.git") }
  let(:git) { Workspace::Git.new(output: StringIO.new) }
  let(:start_ref) { Workspace::StartRef.new(git: git, lineage: Workspace::WorkspaceLineage.new(rev_parse: ->(dir, what) { git.path_of(dir, what) })) }
  let(:started) { [] }
  let(:workflow_start) do
    double("workflow_start", locate_project: {project_workspace: "api"}).tap do |workflow_start|
      allow(workflow_start).to receive(:call) do |root:, ref: nil, own_branch: nil, dry_run: false, **|
        branch = ref ? start_ref.call(ref, root: root).branch : own_branch
        next {"branch" => branch, "path" => File.join(root, ".worktrees", branch), "would_create" => true, "workflow" => "rpiv"} if dry_run

        started << branch
        {"run" => {"id" => "run-1"}}
      end
    end
  end
  let(:store) do
    queue = double("queue", record_checkout: :recorded)
    double("store").tap { |store| allow(store).to receive(:transaction) { |&block| block.call(queue) } }
  end
  let(:worktree) do
    described_class.new(git: git, start_ref: start_ref, workflow_start: workflow_start, go: double("go"),
      protected_branch: Workspace::ProtectedBranch.new(git: git), launch_mode: double("launch_mode", resolve: double(headless: true)))
  end

  before do
    sh("init", "-q", "--bare", "-b", "main", origin)
    sh("init", "-q", "-b", "main", root)
    sh("-C", root, "commit", "-q", "--allow-empty", "-m", "one")
    sh("-C", root, "remote", "add", "origin", origin)
    sh("-C", root, "push", "-q", "origin", "main")
  end

  def sh(*args)
    system("git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args, exception: true)
  end

  def run(item, path: root)
    worktree.call(store, item, checkout: Workspace::Commands::WorkflowStart::Here.new(workspace: "api", path: path), note: "note")
  end

  def refusal(...)
    before = started.dup
    run(...)
    raise "nothing was refused"
  rescue Workspace::Error => e
    expect(started).to eq(before)
    e
  end

  def item(**spec)
    {"id" => "ab12", "claim" => "token", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}.merge(spec.transform_keys(&:to_s)), "worktree" => true}
  end

  describe "a second start in a project reached through a symlink" do
    let(:link) { File.join(@dir, "link") }
    let(:queued) { item(prompt: "Fix it") }
    let(:path) { queued["checkout"]["path"] }

    before do
      File.symlink(root, link)
      run(queued, path: link)
    end

    it "starts again before the worktree is made" do
      expect(path).to eq(File.join(link, ".worktrees", "fix-it-ab12"))
      expect(run(queued, path: link)).to eq("run-1")
    end

    it "starts again in the item's own worktree" do
      sh("-C", root, "worktree", "add", "-q", "-b", "fix-it-ab12", path)

      expect(run(queued, path: link)).to eq("run-1")
      expect(started).to eq(%w[fix-it-ab12 fix-it-ab12])
    end

    it "refuses that worktree when it is locked" do
      sh("-C", root, "worktree", "add", "-q", "--lock", "-b", "fix-it-ab12", path)

      expect(refusal(queued, path: link)).to have_attributes(code: "branch_exists", details: hash_including("locked" => true))
    end

    it "refuses that worktree when it holds another branch" do
      sh("-C", root, "worktree", "add", "-q", "-b", "other", path)

      expect(refusal(queued, path: link)).to have_attributes(code: "branch_exists", details: hash_including("held" => "other"))
    end

    it "refuses when the branch is checked out somewhere else" do
      elsewhere = File.join(@dir, "elsewhere")
      sh("-C", root, "worktree", "add", "-q", "-b", "fix-it-ab12", elsewhere)

      expect(refusal(queued, path: link).details).to include("path" => elsewhere)
    end
  end

  describe "a second start by a ref" do
    let(:queued) { item(ref: "PROJ-1") }

    before { run(queued) }

    it "starts while the ref names the stored branch" do
      expect(run(queued)).to eq("run-1")
      expect(started).to eq(%w[PROJ-1 PROJ-1])
    end

    it "refuses when a branch that matches the key was made" do
      sh("-C", root, "branch", "proj-1")

      expect(refusal(queued)).to have_attributes(code: "branch_exists", details: hash_including("branch" => "PROJ-1", "ref_branch" => "proj-1"))
    end

    it "refuses when the retry's own fetch brings one in" do
      sh("-C", origin, "branch", "proj-1", "main")

      expect(git.branch_names(root)).not_to include("proj-1")
      expect(refusal(queued)).to have_attributes(code: "branch_exists", details: hash_including("ref_branch" => "proj-1"))
    end
  end
end
