require "spec_helper"
require "stringio"

# A queue pass over a run that gave up under `--on-fail continue`, with a real repository, engine, guard and check.
# The panes, the composer and the daemon's snapshot are fakes.
RSpec.describe "a work queue going on past a failed run" do
  include MoveRepos

  let(:workspace) { "app" }
  let(:state) { File.join(@dir, "state") }
  let(:lock_dir) { File.join(state, "locks") }
  let(:evidence_dir) { File.join(state, "evidence") }
  let(:now) { [Time.now.utc.round] }
  let(:clock) { -> { now.first } }
  let(:queue_clock) { Struct.new(:times) { def now = times.first }.new(now) }
  let(:git) { Workspace::Git.new(output: StringIO.new, input: StringIO.new) }
  let(:guard) { Workspace::WorkflowGuard.new }
  let(:run_ids) { %w[wr_1 wr_2] }
  let(:runs) { Workspace::WorkflowRunStore.new(dir: File.join(state, "runs"), archive_dir: File.join(state, "archive"), clock: clock, id_generator: -> { run_ids.shift }) }
  let(:liveness) { RunFileLiveness.new(File.join(state, "runs")) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "api", dir: lock_dir}) }
  let(:panes) { FakeWorkflowPanes.new }
  let(:gate_note) { Workspace::WorkflowGateNote.new(notes: instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")})) }
  let(:engine) do
    Workspace.build_workflow_engine(store: runs, resources: Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: liveness), composer: FakeStepComposer.new,
      panes: panes, checker: Workspace::WorkflowCheck.new, commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "echo two examples failed; exit 1", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "api")), git: git, guard: guard,
      attempt_record: Workspace::WorkflowAttemptRecord.new(guard: guard, clock: clock, evidence: Workspace::WorkflowEvidence.new(dir: evidence_dir, clock: clock)),
      excludes: Workspace::GitExclude.new(git: git), gate_note: gate_note, clock: clock)
  end
  let(:definition) do
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
      steps:
        build:
          prompt: Build it.
          uses: [test-db]
        verify:
          prompt: Verify it.
          uses: [test-db]
          status: {command: test, timeout: 1m}
          on_fail: {goto: build, max: 1}
    YAML
  end
  let(:starter) do
    lambda do |_item, workspace:, checkout:, note:|
      engine.start(actor: "person", definition: definition, workspace: workspace, worktree: checkout.path, inputs: {}, pane: "%5", note: note)["id"]
    end
  end
  let(:status) do
    Workspace::WorkflowStatus.new(store: runs, panes: panes, snapshot_client: instance_double(Workspace::AgentSnapshotClient, fetch: {"panes" => [{"pane_id" => "%5", "kind" => "claude", "state" => "working"}]}),
      ask_store_for: ->(_) { instance_double(Workspace::AskStore, list: []) }, gate_note: gate_note, clock: clock)
  end
  let(:look) do
    Workspace::WorkQueueLook.new(run_store: runs, status: status, needs_me: Workspace::WorkflowNeedsMe.new(clock: clock), engine: engine,
      branch_check: Workspace::WorkQueueBranchCheck.new(git: git, guard: guard), daemon_running: ->(_) { true }, default_stall: -> { 600 }, downtime: nil, clock: clock)
  end
  let(:history) { Workspace::WorkQueueHistory.new(path: File.join(state, "history.jsonl"), clock: queue_clock) }
  let(:item_ids) { %w[aaaa1111 bbbb2222] }
  let(:store) { Workspace::WorkQueueStore.new(path: File.join(state, "queue.json"), history: history, clock: queue_clock, id_generator: -> { item_ids.shift }) }
  let(:shared) { {store_factory: ->(_name) { store }, run_store: runs, starters: {"workflow" => starter}, worktrees: instance_double(Workspace::WorkQueueWorktree), lock_holder: liveness, status: status, look: look, branch_of: ->(path) { git.head_name(path) }, clock: queue_clock} }
  let(:here) { Workspace::Commands::WorkflowStart::Here.new(workspace: workspace, path: repo, caller_pane: nil) }
  # A project's item runs only in a linked worktree off the default branch, so there the main checkout holds the default
  # branch `trunk`, and `repo` is a worktree on `main`.
  let(:kind) { "workspace" }
  let(:main_path) { File.join(@dir, "api") }
  let(:repo) { (kind == "project") ? File.join(@dir, "linked") : main_path }
  let(:member) { Workspace::ProjectCatalog::Member.new(workspace: workspace, path: repo, kind: "worktree", configured: true, exists: true) }
  let(:project) { Workspace::ProjectCatalog::Project.new(name: "api", id: @dir, path: main_path, vcs: "git", members: [member]) }
  let(:passes) do
    workspace_pass = Workspace::WorkQueueAdvance.new(**shared)
    project_pass = Workspace::WorkQueueProjectAdvance.new(**shared, catalog: instance_double(Workspace::ProjectCatalog, member_at: nil), lock_namespace: lock_namespace,
      member_rule: Workspace::WorkQueueMemberRule.new(git: git, protected_branch: Workspace::ProtectedBranch.new(git: git)),
      workflow_catalog: nil, agent_running: ->(_) { true }, here: ->(_member) { here }, lock_names: ->(*) { [] })
    {"workspace" => -> { workspace_pass.call(workspace: workspace, checkout: here) }, "project" => -> { project_pass.call(project: project, members: [member]) }}
  end

  before do
    FileUtils.mkdir_p(state)
    link_repo if kind == "project"
    2.times { store.add(kind: "workflow", spec: {"workflow" => "flow"}, on_fail: "continue") }
    store.set_enabled(true)
  end

  def link_repo
    sh("switch", "-q", "-c", "trunk", dir: main_path)
    sh("push", "-q", "origin", "trunk", dir: main_path)
    sh("remote", "set-head", "origin", "trunk", dir: main_path)
    sh("worktree", "add", "-q", repo, "main", dir: main_path)
  end

  def turn_ends
    now[0] += 60
    engine.turn_ended("wr_1", actor: "agent", pane: "%5")
  end

  # Both attempts of build and verify, with the block's work done in the first build.
  def use_up_attempts
    yield if block_given?
    4.times { turn_ends }
    expect(stored_run(runs, "wr_1")).to include("state" => "waiting", "current" => "verify", "reason" => include("code" => "failed_check"))
  end

  def lock_holder_run = Workspace::LockStore.new(dir: lock_dir, liveness: liveness).status("test-db").dig("test-db", "holder", "run_id")

  %w[workspace project].each do |kind|
    context "in a #{kind} pass" do
      let(:kind) { kind }
      let(:pass) { passes.fetch(kind) }

      before { expect(pass.call.first).to include("outcome" => "started", "run_id" => "wr_1") }

      it "ends the run and the item as failed with no commit made, and starts the next item, with the evidence kept" do
        use_up_attempts
        before = fingerprint

        expect(pass.call.map { |row| row.values_at("outcome", "id", "run_id") }).to eq([%w[failed aaaa1111 wr_1], %w[started bbbb2222 wr_2]])

        ended = stored_run(runs, "wr_1")
        expect(ended).to include("state" => "failed", "failure" => include("step" => "verify", "cause" => "check"))
        expect(runs.going.map(&:id)).to eq(["wr_2"])
        # The failed run holds neither the lock nor the pane; the next one took both.
        expect(lock_holder_run).to eq("wr_2")
        expect(panes.bound.transform_values { |entry| entry[:run_id] }).to eq("%5" => "wr_2")
        expect(history.entries.map { |entry| [entry["id"], entry["outcome"], entry.dig("result", "error")] }).to eq([["aaaa1111", "failed", "verify failed: check"]])
        expect(store.snapshot["paused"]).to be_nil
        logs = ended["steps"]["verify"]["attempts"].flat_map { |attempt| attempt["evidence"] }.select { |each| each["kind"] == "check_log" }
        expect(logs.map { |log| File.read(File.join(evidence_dir, "wr_1", log["name"])) }).to eq(["two examples failed\n"] * 2)
        expect(status.run("wr_1")["runs"].first).to include("state" => "failed")
        expect(fingerprint.except(:files)).to eq(before.except(:files))
      end

      it "holds the item and pauses with commits made, leaves the run to be resumed, and changes nothing in the checkout" do
        use_up_attempts { commit_file("half.rb", "x\n", "half the task") }
        write("notes.txt", "left over\n")
        before = fingerprint

        expect(pass.call.map { |row| row.values_at("outcome", "id", "reason", "run_id") }).to eq([%w[held aaaa1111 failed_work_on_branch wr_1]])

        held = store.snapshot["items"].first
        expect(held).to include("state" => "held", "start_branch" => "main",
          "detail" => include("problem" => "commits", "commits" => [include("subject" => "half the task")], "paths" => ["notes.txt"]))
        expect(Workspace::WorkQueueItem.detail_text(held)).to include("1 commit since the run began", "half the task", "notes.txt")
        expect(store.snapshot["paused"]).to include("reason" => "failed_work_on_branch")
        expect(store.snapshot["items"].last["state"]).to eq("queued")
        expect(fingerprint).to eq(before)
        expect(stored_run(runs, "wr_1")["state"]).to eq("waiting")

        expect(engine.resume("wr_1", actor: "person")["state"]).to eq("running")
        expect(pass.call.first).to include("outcome" => "active", "id" => "aaaa1111")
      end

      it "holds for a merge resolved to ours and left uncommitted, so the next item can't commit it" do
        sh("switch", "-q", "-c", "side")
        commit_file("app.rb", "theirs\n", "theirs")
        sh("switch", "-q", "main")
        use_up_attempts do
          sh("merge", "--no-ff", "--no-commit", "side")
          sh("checkout", "HEAD", "--", "app.rb")
        end
        expect(sh("status", "--porcelain")).to eq("")

        expect(pass.call.map { |row| row.values_at("outcome", "reason") }).to eq([%w[held failed_work_on_branch]])
        held = store.snapshot["items"].first
        expect(held["detail"]).to include("problem" => "operation", "operation" => "merge")
        expect(Workspace::WorkQueueItem.detail_text(held)).to eq("A merge is unfinished in the checkout.")
        expect(stored_run(runs, "wr_1")["state"]).to eq("waiting")
        expect(store.snapshot["items"].last["state"]).to eq("queued")
      end

      it "holds for an uncommitted change alone" do
        use_up_attempts { write("app.rb", "changed\n") }

        expect(pass.call.first).to include("outcome" => "held", "reason" => "failed_work_on_branch")
        expect(store.snapshot["items"].first["detail"]).to include("problem" => "dirty", "paths" => ["app.rb"])
        expect(stored_run(runs, "wr_1")["state"]).to eq("waiting")
      end
    end
  end
end
