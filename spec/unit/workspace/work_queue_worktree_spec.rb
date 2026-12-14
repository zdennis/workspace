RSpec.describe Workspace::WorkQueueWorktree do
  around { |example| Dir.mktmpdir { |dir| (@root = dir) && example.run } }

  let(:root) { @root }
  let(:here) { Workspace::Commands::WorkflowStart::Here.new(workspace: "api-w", path: "/repo/queue", caller_pane: nil) }
  let(:project) { Workspace::StartRef::Project.new(root: root, name: "api", from_worktree: true) }
  let(:commits) { %w[origin/main main] }
  let(:git) do
    double("git", remote_names: ["origin"], fetch: [true, ""], default_branch_name: "main", branch_exists?: false, local_branch_exists?: false,
      worktree_exists?: false, worktree_locked?: false, find_worktree_by_branch: nil).tap do |git|
      allow(git).to receive(:rev_parse) { |_, ref| "a" * 40 if commits.include?(ref) }
      allow(git).to receive(:sanitize_for_filesystem) { |name| name.tr("/", "-") }
    end
  end
  let(:start_ref) do
    double("start_ref", project: project).tap do |start_ref|
      allow(start_ref).to receive(:call) { |ref, root:| Workspace::StartRef::Ref.new(input: ref, branch: ref) }
    end
  end
  let(:would_create) { true }
  let(:workflow_start) do
    double("workflow_start", locate_project: {project_workspace: "api"}).tap do |workflow_start|
      allow(workflow_start).to receive(:call) do |id:, dry_run: false, ref: nil, own_branch: nil, **|
        dry_run ? dry_row(ref || own_branch, id) : {"run" => {"id" => "run-1"}}
      end
    end
  end
  let(:go_ref) { nil }
  let(:go) do
    double("go").tap do |go|
      allow(go).to receive(:call) { |branch:, **| dry_row(go_ref || branch, "bugfix").merge("decision" => {"ref" => go_ref}) }
    end
  end
  let(:protected_branch) { double("protected_branch", call: nil) }
  let(:launch_mode) { double("launch_mode", resolve: Workspace::LaunchMode::Decision.new(headless: true, reason: "config")) }
  let(:recorded) { [] }
  let(:answer) { :recorded }
  let(:store) do
    queue = double("queue")
    allow(queue).to receive(:record_checkout) do |id, claim:, checkout:|
      recorded << [id, claim, checkout]
      answer
    end
    double("store").tap { |store| allow(store).to receive(:transaction) { |&block| block.call(queue) } }
  end
  let(:worktree) do
    described_class.new(git: git, start_ref: start_ref, workflow_start: workflow_start, go: go, protected_branch: protected_branch, launch_mode: launch_mode)
  end

  def dry_row(branch, workflow)
    {"branch" => branch, "path" => File.join(root, ".worktrees", branch.tr("/", "-")), "would_create" => would_create, "workflow" => workflow}
  end

  def item(kind: "workflow", checkout: nil, **spec)
    spec = {workflow: "rpiv"}.merge(spec) if kind == "workflow"
    {"id" => "ab12", "claim" => "token", "kind" => kind, "spec" => spec.transform_keys(&:to_s), "headless" => false, "worktree" => true, "checkout" => checkout}.compact
  end

  def run(item)
    worktree.call(store, item, checkout: here, note: "the note")
  end

  def refusal(item)
    run(item)
    raise "nothing was refused"
  rescue Workspace::Error => e
    expect(workflow_start).not_to have_received(:call).with(hash_excluding(dry_run: true))
    e
  end

  def stored(**fields)
    {"branch" => "fix-it-ab12", "workspace" => "api.worktree-fix-it-ab12", "path" => File.join(root, ".worktrees", "fix-it-ab12"),
     "base" => "origin/main", "workflow" => "rpiv", "ref" => nil}.merge(fields.transform_keys(&:to_s))
  end

  describe "an item with no checkout yet" do
    it "fetches, makes the dry run, stores the checkout, then starts the run" do
      steps = []
      allow(git).to receive(:fetch) { steps << :fetch and [true, ""] }
      allow(workflow_start).to receive(:call) do |own_branch:, dry_run: false, **|
        steps << (dry_run ? :dry_run : [:start, recorded.size])
        dry_run ? dry_row(own_branch, "rpiv") : {"run" => {"id" => "run-1"}}
      end

      expect(run(item(prompt: "Fix it"))).to eq("run-1")
      expect(steps).to eq([:fetch, :dry_run, [:start, 1]])
      expect(git).to have_received(:fetch).with(root)
    end

    it "stores what the dry run answered under the claim and on the item" do
      queued = item(prompt: "Fix it")
      run(queued)

      checkout = stored(workspace: Workspace::WorkspaceName.join("api", "fix-it-ab12"))
      expect(recorded).to eq([["ab12", "token", checkout]])
      expect(queued["checkout"]).to eq(checkout)
    end

    context "when the claim is gone" do
      let(:answer) { :lost }

      it "starts nothing" do
        expect(refusal(item(prompt: "Fix it"))).to have_attributes(code: "claim_lost", details: {"id" => "ab12"})
      end
    end

    it "starts with the stored branch, the prompt, inputs, base and note" do
      run(item(prompt: "Fix it", inputs: {"a" => "b"}))

      shared = {id: "rpiv", own_branch: "fix-it-ab12", prompt: "Fix it", inputs: {"a" => "b"}, base: "origin/main", root: "/repo/queue"}
      expect(workflow_start).to have_received(:call).with(**shared, dry_run: true)
      expect(workflow_start).to have_received(:call).with(**shared, note: "the note", headless: true)
    end

    it "keeps a prompt that names a ticket as text" do
      run(item(prompt: "fix PROJ-1 login"))

      expect(workflow_start).to have_received(:call).with(hash_including(own_branch: "fix-proj-1-login-ab12", prompt: "fix PROJ-1 login")).twice
    end

    it "names the branch from the workflow without usable text, and from a fixed word without either" do
      run(item)
      run(item(prompt: "! !"))
      run(item(workflow: "--", prompt: "! !"))

      expect(recorded.map { |_, _, checkout| checkout["branch"] }).to eq(%w[rpiv-ab12 rpiv-ab12 item-ab12])
    end

    it "starts a ref item by its ref, on the ref's branch" do
      run(item(ref: "PROJ-1", prompt: "only the API"))

      expect(recorded.last.last).to include("branch" => "PROJ-1", "ref" => "PROJ-1")
      expect(workflow_start).to have_received(:call).with(hash_including(ref: "PROJ-1", prompt: "only the API", note: "the note"))
      expect(workflow_start).not_to have_received(:call).with(hash_including(own_branch: anything))
    end

    it "lets a ref's own branch exist when it has no worktree" do
      allow(git).to receive(:branch_exists?).and_return(true)

      expect(run(item(ref: "PROJ-1"))).to eq("run-1")
    end
  end

  describe "a go item" do
    it "asks go for a dry run only and starts its workflow on the branch" do
      run(item(kind: "go", argument: "fix the bug", text: true))

      expect(go).to have_received(:call).once.with(argument: "fix the bug", text: true, workflow: nil, inputs: {}, base: "origin/main",
        project: "/repo/queue", branch: "fix-the-bug-ab12", dry_run: true)
      expect(workflow_start).to have_received(:call).once.with(hash_including(id: "bugfix", own_branch: "fix-the-bug-ab12", prompt: "fix the bug"))
    end

    context "with a sentence that names a ticket" do
      let(:go_ref) { "PROJ-9" }

      it "stores go's ref and branch, and starts by the ref with the sentence" do
        run(item(kind: "go", argument: "fix PROJ-9 login"))

        expect(recorded.last.last).to include("branch" => "PROJ-9", "ref" => "PROJ-9", "workflow" => "bugfix", "path" => File.join(root, ".worktrees", "PROJ-9"))
        expect(workflow_start).to have_received(:call).once.with(hash_including(ref: "PROJ-9", prompt: "fix PROJ-9 login"))
      end
    end

    context "with a lone lowercase key" do
      let(:go_ref) { "PROJ-101" }

      it "starts by the ref go settled on, with no prompt" do
        run(item(kind: "go", argument: "proj-101"))

        expect(recorded.last.last).to include("ref" => "PROJ-101")
        expect(workflow_start).to have_received(:call).once.with(hash_including(ref: "PROJ-101", prompt: nil))
      end
    end
  end

  describe "the fetch" do
    it "is skipped without an origin remote, and the local default branch is the base" do
      allow(git).to receive(:remote_names).and_return(["upstream"])
      run(item(prompt: "Fix it"))

      expect(git).not_to have_received(:fetch)
      expect(recorded.last.last["base"]).to eq("main")
    end

    it "refuses with fetch_failed when it fails" do
      allow(git).to receive(:fetch).and_return([false, "fatal: no route\nmore"])

      expect(refusal(item(prompt: "Fix it"))).to have_attributes(code: "fetch_failed", details: {"remote" => "origin", "detail" => "fatal: no route"})
      expect(recorded).to be_empty
    end

    it "refuses with fetch_failed when it runs out of time" do
      allow(git).to receive(:fetch).and_raise(Workspace::Error, "git fetch did not finish within 60 seconds.")

      expect(refusal(item(prompt: "Fix it"))).to have_attributes(code: "fetch_failed", message: /did not finish/)
    end

    it "is still tried when git can't list the remotes" do
      allow(git).to receive_messages(remote_names: nil, fetch: [false, "fatal: broken"])

      expect(refusal(item(prompt: "Fix it")).code).to eq("fetch_failed")
    end
  end

  describe "the base" do
    let(:commits) { %w[origin/main main release-1 origin/release-2] }

    def base_for(base)
      run(item(prompt: "Fix it").merge("base" => base))
      recorded.last.last["base"]
    end

    it "is the ref as given when it is a commit, else origin's" do
      expect(base_for("release-1")).to eq("release-1")
      expect(base_for("main")).to eq("main")
      expect(base_for("release-2")).to eq("origin/release-2")
      expect(workflow_start).to have_received(:call).with(hash_including(base: "origin/release-2", dry_run: true))
    end

    it "refuses one that is neither, or that git would read as an option" do
      commits << "-f"

      expect(refusal(item(prompt: "Fix it").merge("base" => "nope"))).to have_attributes(code: "unknown_base", details: {"base" => "nope"})
      expect(refusal(item(prompt: "Fix it").merge("base" => "-f")).code).to eq("unknown_base")
    end

    it "refuses an exclusion, which rev-parse answers but is no commit" do
      allow(git).to receive(:rev_parse).and_return("^#{"a" * 40}")

      expect(refusal(item(prompt: "Fix it").merge("base" => "^main")).code).to eq("unknown_base")
    end

    it "refuses when the default branch can't be found" do
      allow(git).to receive(:default_branch_name).and_return(nil)
      expect(refusal(item(prompt: "Fix it"))).to have_attributes(code: "unknown_base", details: {"base" => nil})

      allow(git).to receive(:default_branch_name).and_return("trunk")
      expect(refusal(item(prompt: "Fix it")).details).to eq("base" => "origin/trunk")
    end
  end

  describe "a branch the item may not have" do
    it "refuses a protected ref before the dry run" do
      allow(protected_branch).to receive(:call).with("main", project).and_return({reason: "default_branch", path: root})

      expect(refusal(item(ref: "main"))).to have_attributes(code: "branch_not_allowed", details: {"branch" => "main", "path" => root, "reason" => "default_branch"})
      expect(workflow_start).not_to have_received(:call)
    end

    context "with a ref go found on a protected branch" do
      let(:go_ref) { "PROJ-9" }
      let(:would_create) { false }

      it "refuses it as protected, not as taken" do
        allow(protected_branch).to receive(:call).with("PROJ-9", project).and_return({reason: "main_checkout", path: root})

        expect(refusal(item(kind: "go", argument: "fix PROJ-9 login")).code).to eq("branch_not_allowed")
        expect(recorded).to be_empty
      end
    end

    context "when the dry run would reuse a worktree" do
      let(:would_create) { false }

      it "refuses" do
        path = File.join(root, ".worktrees", "PROJ-1")

        expect(refusal(item(ref: "PROJ-1"))).to have_attributes(code: "branch_exists", details: {"branch" => "PROJ-1", "path" => path, "worktree" => true})
        expect(recorded).to be_empty
      end
    end

    it "refuses a worktree with changes as taken, not as dirty" do
      allow(workflow_start).to receive(:call).and_raise(Workspace::Error.new("dirty", code: "dirty_worktree", details: {"path" => "/w"}))
      allow(git).to receive(:worktree_branch).with("/w").and_return("PROJ-1")

      expect(refusal(item(ref: "PROJ-1"))).to have_attributes(code: "branch_exists", details: {"branch" => "PROJ-1", "path" => "/w", "worktree" => true})
    end

    it "names no branch when the worktree with changes has none checked out" do
      allow(workflow_start).to receive(:call).and_raise(Workspace::Error.new("dirty", code: "dirty_worktree", details: {"path" => "/w"}))
      allow(git).to receive(:worktree_branch).with("/w").and_return(nil)

      expect(refusal(item(ref: "PROJ-1"))).to have_attributes(code: "branch_exists", message: /\AThere is already a worktree at \/w, with no branch checked out,/, details: hash_including("branch" => nil))
    end

    context "with a pull request" do
      before do
        allow(start_ref).to receive(:call) { |ref, root:| Workspace::StartRef::Ref.new(input: ref, branch: "pr-5", pr: {number: "5"}) }
        allow(workflow_start).to receive(:call) { |dry_run: false, **| dry_run ? dry_row("pr-5", "rpiv") : {"run" => {"id" => "run-1"}} }
      end

      it "refuses a local branch of it left without a worktree, before storing anything" do
        allow(git).to receive(:local_branch_exists?).with("pr-5", repo: root).and_return(true)

        expect(refusal(item(ref: "#5"))).to have_attributes(code: "branch_exists", details: hash_including("branch" => "pr-5", "worktree" => false))
        expect(recorded).to be_empty
      end

      it "starts when there is none" do
        expect(run(item(ref: "#5"))).to eq("run-1")
      end
    end

    it "passes any other refusal of the dry run on" do
      allow(workflow_start).to receive(:call).and_raise(Workspace::Error.new("no", code: "input_required"))

      expect(refusal(item(prompt: "Fix it")).code).to eq("input_required")
      expect(recorded).to be_empty
    end

    it "refuses a name made from text when the branch exists" do
      allow(git).to receive(:branch_exists?).with("fix-it-ab12", repo: root).and_return(true)

      expect(refusal(item(prompt: "Fix it"))).to have_attributes(code: "branch_exists", details: hash_including("worktree" => false))
    end

    it "refuses a name made from text when the path exists" do
      FileUtils.mkdir_p(File.join(root, ".worktrees", "fix-it-ab12"))

      expect(refusal(item(prompt: "Fix it")).code).to eq("branch_exists")
    end
  end

  describe "an item with a stored checkout" do
    it "skips choosing and starts on it, fetching because its branch is missing" do
      expect(run(item(prompt: "Fix it", checkout: stored))).to eq("run-1")

      expect(git).to have_received(:fetch)
      expect(store).not_to have_received(:transaction)
      expect(workflow_start).to have_received(:call).once.with(hash_including(id: "rpiv", own_branch: "fix-it-ab12", base: "origin/main", note: "the note"))
    end

    it "does not fetch when its branch exists" do
      allow(git).to receive(:local_branch_exists?).with("fix-it-ab12", repo: root).and_return(true)
      run(item(prompt: "Fix it", checkout: stored))

      expect(git).not_to have_received(:fetch)
    end

    it "starts by the stored ref without asking go again" do
      run(item(kind: "go", argument: "fix proj-9 login", checkout: stored(branch: "PROJ-9", ref: "PROJ-9", workflow: "bugfix")))

      expect(go).not_to have_received(:call)
      expect(workflow_start).to have_received(:call).once.with(hash_including(id: "bugfix", ref: "PROJ-9", prompt: "fix proj-9 login"))
    end

    it "reuses its worktree while that holds the branch" do
      allow(git).to receive_messages(worktree_exists?: true, worktree_branch: "fix-it-ab12")

      expect(run(item(prompt: "Fix it", checkout: stored))).to eq("run-1")
    end

    it "refuses when its worktree holds another branch, or none" do
      allow(git).to receive_messages(worktree_exists?: true, worktree_branch: "other")
      expect(refusal(item(prompt: "Fix it", checkout: stored))).to have_attributes(code: "branch_exists", details: hash_including("held" => "other", "worktree" => true))

      allow(git).to receive(:worktree_branch).and_return(nil)
      expect(refusal(item(prompt: "Fix it", checkout: stored)).details).to include("held" => nil)
    end

    it "refuses a worktree git still has locked" do
      allow(git).to receive_messages(worktree_exists?: true, worktree_branch: "fix-it-ab12")
      allow(git).to receive(:worktree_locked?).with(root, stored["path"]).and_return(true)

      expect(refusal(item(prompt: "Fix it", checkout: stored))).to have_attributes(code: "branch_exists", message: /git worktree remove --force --force/, details: hash_including("locked" => true))
    end

    it "refuses a ref that now names another branch, read after the fetch" do
      fetched = false
      allow(git).to receive(:fetch) { (fetched = true) && [true, ""] }
      allow(start_ref).to receive(:call) { |ref, root:| Workspace::StartRef::Ref.new(input: ref, branch: fetched ? "proj-1" : "PROJ-1") }

      expect(refusal(item(ref: "PROJ-1", checkout: stored(branch: "PROJ-1", ref: "PROJ-1")))).to have_attributes(code: "branch_exists", details: hash_including("branch" => "PROJ-1", "ref_branch" => "proj-1"))
    end

    it "refuses when its branch is checked out somewhere else" do
      allow(git).to receive(:find_worktree_by_branch).with("fix-it-ab12", repo: root).and_return("/elsewhere")

      expect(refusal(item(prompt: "Fix it", checkout: stored)).details).to include("path" => "/elsewhere")
    end

    it "refuses a branch that has become protected" do
      allow(protected_branch).to receive(:call).with("fix-it-ab12", project).and_return({reason: "main_checkout", path: root})

      expect(refusal(item(prompt: "Fix it", checkout: stored)).code).to eq("branch_not_allowed")
    end
  end

  describe "the launch mode" do
    it "is asked with nothing when the item does not say headless" do
      run(item(prompt: "Fix it"))

      expect(launch_mode).to have_received(:resolve).with(nil)
    end

    it "is asked with the item's headless" do
      run(item(prompt: "Fix it").merge("headless" => true))

      expect(launch_mode).to have_received(:resolve).with(true)
    end
  end
end
