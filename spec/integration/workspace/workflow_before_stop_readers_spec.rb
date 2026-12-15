require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

# A run a `before:` check stopped, so its step is `failed` with no attempt, as the readers of a stopped run see it:
# the sweep, a tick and `workflow recover` leave it alone, and `workflow status --json` and `workflow graph --run --json`
# show it waiting on failed_check with cause before and the check's own words. A real engine over a tmpdir store, fake
# panes and a scripted checker, so nothing spawns.
RSpec.describe "a run a before: check stopped, as its readers see it" do
  around do |example|
    Dir.mktmpdir("wf-before-readers") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  after { EventKeysCheck.verify!(runs_dir, archive_dir) }

  let(:worktree) { File.join(@dir, "app") }
  let(:runs_dir) { File.join(@dir, "state", ".workflows", "runs") }
  let(:archive_dir) { File.join(@dir, "state", ".workflows", "archive") }
  let(:lock_dir) { File.join(@dir, "state", "locks", "ns") }
  let(:now) { [Time.utc(2026, 10, 4, 12, 0, 0)] }
  let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }, id_generator: -> { "wr_1" }) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace) }
  let(:resources) { Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: RunFileLiveness.new(runs_dir), wall_clock: -> { now.first.to_i }) }
  let(:panes) { FakeWorkflowPanes.new }
  let(:interrupter) { ->(*) {} }
  # `bin/ready` exits 4; every other program passes.
  let(:checker) { ->(argv: nil, **) { {exit_code: (argv&.first == "bin/ready") ? 4 : 0, timed_out: false} } }
  let(:git) { FakeGit.new(worktree_branch: "feature/x") }
  let(:notes) { instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")}) }
  let(:engine) do
    Workspace.build_workflow_engine(store: store, resources: resources, composer: FakeStepComposer.new, panes: panes, checker: checker,
      commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "true", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")), git: git,
      guard: instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40),
      excludes: Workspace::GitExclude.new(git: git), gate_note: Workspace::WorkflowGateNote.new(notes: notes), env_stopper: ->(**) {},
      workspace_known: ->(_name) { false }, event_log: instance_double(Workspace::EventLog, record: nil),
      task_store: instance_double(Workspace::TaskStore, active_for: {"id" => "t1"}), exec_program: Class.new { def self.problem(*, **) = nil },
      interrupter: interrupter, clock: -> { now.first })
  end
  let(:sweep) do
    reviews = Workspace::WorkflowReviewSweep.new(engine: engine, panes: panes, interrupter: interrupter, clock: -> { now.first })
    Workspace::WorkflowSweep.new(store: store, engine: engine, panes: panes, interrupter: interrupter, reviews: reviews,
      infra_retry_max: -> { 2 }, clock: -> { now.first })
  end
  let(:status) do
    Workspace::WorkflowStatus.new(store: store, panes: panes,
      snapshot_client: instance_double(Workspace::AgentSnapshotClient, fetch: {"panes" => [{"pane_id" => "%5", "kind" => "claude", "state" => "idle"}]}),
      ask_store_for: ->(_workspace) { instance_double(Workspace::AskStore, list: []) }, gate_note: Workspace::WorkflowGateNote.new(notes: notes),
      clock: -> { now.first }, recovery_entry: ->(_workspace, _pane) {}, live_usage: instance_double(Workspace::WorkflowLiveUsage, reading: nil))
  end
  let(:printed) { StringIO.new }
  let(:command) do
    Workspace::Commands::Workflow.new(lint: nil, catalog: nil, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
      process_tree: nil, lock_holder: nil, sweep: sweep, trace: Workspace::WorkflowTrace.new, clock: -> { now.first }, output: printed, error_output: StringIO.new)
  end
  let(:workflow_recover) do
    Workspace::WorkflowRecover.new(store: store, engine: engine, restore: double("restore"), readiness: double("readiness"), panes: panes,
      liveness: ->(names) { names.to_h { |name| [name, true] } }, project_config: instance_double(Workspace::ProjectConfig, project_root_for: worktree),
      config: instance_double(Workspace::WorkflowConfig, recover_max_per_run: 2), session_name: ->(name) { name }, sleeper: ->(_) {}, clock: -> { now.first })
  end

  let(:flow) do
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
      steps:
        build:
          prompt: Build it.
          context: continue
        verify:
          prompt: Verify it.
          context: continue
          before:
            - exec: "bin/ready {{run}}"
    YAML
  end

  before do
    FileUtils.mkdir_p(worktree)
    allow(lock_namespace).to receive(:resolve).and_return(key: "ns", display: "app", dir: lock_dir)
    engine.start(actor: "person", definition: flow, workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
    engine.turn_ended("wr_1", actor: "agent", pane: "%5")
    now[0] += 3600
  end

  def run_bytes = File.read(File.join(runs_dir, "wr_1.json"))

  def printed_document
    document = JSON.parse(printed.string)
    printed.truncate(0)
    printed.rewind
    document
  end

  it "is the zero-attempt stop the readers are asked about" do
    run = stored_run(store, "wr_1")
    expect(run).to include("state" => "waiting", "current" => "verify")
    expect(run["steps"]["verify"]).to include("state" => "failed", "attempts" => [])
    expect(run["reason"]).to include("code" => "failed_check")
    expect(run["reason"]["details"]).to include("cause" => "before", "code" => "before_failed", "entry" => 1, "exit_code" => 4)
  end

  it "is left unchanged by the sweep, a tick and workflow recover, which says it waits for a person" do
    bytes = run_bytes

    rows = sweep.call
    expect(rows.map { |row| row.values_at("run_id", "outcome", "reason", "step", "attempt") }).to eq([["wr_1", "nothing", "not_running", "verify", nil]])
    expect(engine.tick("wr_1", actor: "sweep")).to be_nil
    recovered = workflow_recover.call(dry_run: false) { {} }
    expect(recovered[:results].map { |row| row.values_at("run_id", "outcome", "reason") }).to eq([%w[wr_1 skipped reason]])

    expect(run_bytes).to eq(bytes)
  end

  it "shows in workflow status --json waiting on failed_check with cause before and no attempt" do
    command.status(run: "wr_1", json: true)

    current = printed_document["runs"].first["current"]
    expect(current).to include("step" => "verify", "attempt" => nil)
    expect(current["reason"]).to include("code" => "failed_check")
    expect(current["reason"]["details"]).to include("cause" => "before", "code" => "before_failed", "entry" => 1, "program" => "bin/ready", "exit_code" => 4)
    expect(current["reason"]["details"]).not_to have_key("attempt")
  end

  it "shows in workflow graph --run --json a person to wait on and the before check's words" do
    command.graph(id: "flow", run: "wr_1", json: true)

    now_block = printed_document["graph"]["nodes"].find { |node| node["id"] == "verify" }["now"]
    expect(now_block["reason"]).to eq("code" => "failed_check", "text" => "The step was not started: its before check 1 (bin/ready) failed.")
    expect(now_block).to include("waiting_on" => "person", "attempt" => nil)
  end

  it "prints the before check's words in workflow status" do
    command.status(run: "wr_1")

    expect(printed.string).to include("failed_check: step verify was not started: its before check 1 (bin/ready) exited 4 (log: ")
  end
end
