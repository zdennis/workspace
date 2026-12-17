# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"

# A task list from `work-queue add --from` or `--from-run` to the queue and its history, through the whole CLI over the
# real command, list source, workflow catalog, store, history, advance pass, starters, engine, run store and evidence in
# a temporary directory. The panes, guard, check and composer are fakes, so nothing starts a process. The queue's
# checkout is named with `--name` from a directory that is not in it.
RSpec.describe "a work queue filled from a task list" do
  around do |example|
    Dir.mktmpdir("wq-list-flow") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  after { EventKeysCheck.verify!(runs_dir, archive_dir) }

  # The engine's panes, plus the one pane `workflow run` picks when it is given none.
  let(:panes_class) do
    Class.new(FakeWorkflowPanes) do
      def default_pane(_workspace, start_daemon: true) = "%5"
    end
  end

  let(:workspace) { "app.worktree-x" }
  let(:worktree) { File.join(@dir, "app") }
  let(:elsewhere) { File.join(@dir, "elsewhere") }
  let(:state_dir) { File.join(@dir, "state") }
  let(:runs_dir) { File.join(state_dir, ".workflows", "runs") }
  let(:archive_dir) { File.join(state_dir, ".workflows", "archive") }
  let(:evidence_dir) { File.join(state_dir, ".workflows", "evidence") }
  let(:workflows_dir) { File.join(@dir, "workflows") }
  let(:queue_file) { File.join(state_dir, workspace, "work-queue.json") }
  let(:now) { [Time.utc(2026, 11, 20, 12, 0, 0)] }
  let(:clock) { -> { now.first } }
  # The queue classes read time as `Time` does, through `#now`.
  let(:queue_clock) { Struct.new(:times) { def now = times.first }.new(now) }

  let(:run_ids) { ("wr_1".."wr_9").each }
  let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: clock, id_generator: -> { run_ids.next }) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "app", dir: File.join(state_dir, "locks", "ns")}) }
  let(:liveness) { RunFileLiveness.new(runs_dir) }
  let(:resources) { Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: liveness, wall_clock: -> { now.first.to_i }) }
  let(:panes) { panes_class.new }
  let(:check_results) { [] }
  let(:checker) { ->(**) { check_results.shift || {exit_code: 0, timed_out: false} } }
  let(:git) { FakeGit.new(worktree_branch: "feature/x") }
  let(:guard) do
    instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40, check: nil, config_change: nil, operation_state: :none)
  end
  let(:gate_note) { Workspace::WorkflowGateNote.new(notes: instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")})) }
  let(:evidence) { Workspace::WorkflowEvidence.new(dir: evidence_dir, clock: clock) }
  let(:engine) do
    Workspace.build_workflow_engine(store: store, resources: resources, composer: FakeStepComposer.new, panes: panes, checker: checker,
      commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "bin/test", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")), git: git, guard: guard,
      attempt_record: Workspace::WorkflowAttemptRecord.new(guard: guard, clock: clock, evidence: evidence), excludes: Workspace::GitExclude.new(git: git),
      gate_note: gate_note, clock: clock)
  end

  let(:definitions) do
    {
      "checked" => <<~YAML,
        inputs:
          task: {description: What the run is about., required: true}
        steps:
          verify:
            prompt: Test {{inputs.task}}.
            status: {command: test, timeout: 5m}
      YAML
      "deliver" => <<~YAML
        steps:
          split:
            prompt: Split.
            produces: [tasks.json]
          judge:
            prompt: Judge.
            status: {command: test, timeout: 5m}
            on_fail: stop
      YAML
    }
  end
  let(:catalog) do
    Workspace::WorkflowCatalog.new(config: instance_double(Workspace::Config, workflows_dir: workflows_dir, builtin_workflows_dir: File.join(@dir, "builtin"), project_workflows_dir: nil))
  end
  let(:workflow_project) { instance_double(Workspace::WorkflowProject, for_directory: nil) }

  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:gate) { Workspace::OutputGate.new(out) }
  let(:snapshot_client) { instance_double(Workspace::AgentSnapshotClient) }
  let(:status) do
    Workspace::WorkflowStatus.new(store: store, panes: panes, snapshot_client: snapshot_client,
      ask_store_for: ->(_workspace) { instance_double(Workspace::AskStore, list: []) }, gate_note: gate_note, clock: clock)
  end
  let(:go) { instance_double(Workspace::Commands::Go) }
  let(:starters) do
    workflow = Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
      attempts: Workspace::WorkflowAttempts.new, trace: Workspace::WorkflowTrace.new, process_tree: nil, lock_holder: liveness, clock: clock, output: gate, error_output: err)
    Workspace::WorkQueueStarters.new(workflow: workflow, go: go, workflow_project: workflow_project, catalog: catalog,
      workflow_start: instance_double(Workspace::Commands::WorkflowStart, locate_project: {project_workspace: "app"}, check_agent!: nil))
  end
  let(:item_ids) { ("aaaa0001".."aaaa0009").each }
  let(:history_for) { ->(name) { Workspace::WorkQueueHistory.new(path: File.join(state_dir, name, "work-queue-history.jsonl"), clock: queue_clock) } }
  let(:store_for) do
    ->(name) { Workspace::WorkQueueStore.new(path: File.join(state_dir, name, "work-queue.json"), history: history_for.call(name), clock: queue_clock, id_generator: -> { item_ids.next }) }
  end
  # The queue's checkout as the branch check reads it: untouched, at the head the engine's guard records.
  let(:checkout_git) { instance_double(Workspace::Git, rev_parse: "1" * 40, head_name: "feature/x", status_entries: {}, commits_since: []) }
  let(:project_config) { instance_double(Workspace::ProjectConfig) }
  let(:command) do
    look = Workspace::WorkQueueLook.new(run_store: store, status: status, needs_me: Workspace::WorkflowNeedsMe.new(clock: clock), engine: engine,
      branch_check: Workspace::WorkQueueBranchCheck.new(git: checkout_git, guard: guard), daemon_running: ->(_workspace) { true }, default_stall: -> { 600 }, downtime: nil, clock: clock)
    advance = Workspace::WorkQueueAdvance.new(store_factory: store_for, run_store: store, starters: starters.to_h, worktrees: instance_double(Workspace::WorkQueueWorktree), status: status, look: look,
      lock_holder: instance_double(Workspace::LockHolder, holder_alive?: false, start_time: "start-1"), branch_of: ->(path) { checkout_git.head_name(path) }, clock: queue_clock)
    Workspace::Commands::WorkQueue.new(store_factory: store_for, history_factory: history_for, advance: advance, decisions: engine, run_store: store,
      task_lists: Workspace::WorkQueueTaskListSource.new(catalog: catalog, workflow_project: workflow_project, run_store: store, evidence: evidence),
      checkout: Workspace::WorkspaceCheckout.new(git: git, project_config: project_config, project_detector: instance_double(Workspace::ProjectDetector, detect: nil)),
      go: go, status_scope: instance_double(Workspace::StatusScope), agent_ensurer: ->(name:) { Workspace::Commands::EnsureAgent::Result.new(:running) },
      agent_running: ->(_workspace) { true }, clock: queue_clock, working_dir: elsewhere, output: gate, error_output: err,
      workflow_catalog: catalog, workflow_project: workflow_project)
  end
  # The whole CLI, so a refusal is read as the error document and exit code a caller gets. No other verb has a command.
  let(:cli) do
    unused = %i[start_command launch_command kill_command finish_command remove_command stop_command focus_command tile_command resize_command layout_command
      init_command repair_command cleanup_command prune_command claude_command lookup_command update_pane_command run_command run_result_store
      run_and_report_command capture_command wait_until_content_command lock_command dev_command parent_command session_event_command
      config_command statusline_command ask_command].to_h { |key| [key, nil] }
    CLITestHelpers.build_cli(config: Workspace::Config.new, state: CLITestHelpers::FakeState.new, project_config: CLITestHelpers::FakeProjectConfig.new({}), git: FakeGit.new,
      window_manager: CLITestHelpers::FakeWindowManager.new, doctor: CLITestHelpers::FakeDoctor.new, project_settings: CLITestHelpers::FakeProjectSettings.new,
      hook_runner: CLITestHelpers::FakeHookRunner.new, project_detector: instance_double(Workspace::ProjectDetector, detect: nil), lineage: CLITestHelpers::FakeLineage.new,
      logger: Workspace::Logger.new(output: err), output: gate, error_output: err, exit_handler: FakeExitHandler, input: StringIO.new, working_dir: elsewhere,
      launch_mode: CLITestHelpers.launch_mode(headless: false), env: {}, work_queue_command: command, **unused)
  end

  before do
    FileUtils.mkdir_p([File.join(worktree, ".git"), elsewhere, workflows_dir, state_dir])
    definitions.each { |id, yaml| File.write(File.join(workflows_dir, "#{id}.yml"), yaml) }
    allow(project_config).to receive(:project_root_for).with(workspace).and_return(worktree)
    allow(snapshot_client).to receive(:fetch) { {"panes" => panes.rows.values} }
  end

  # Runs one `work-queue` command line; returns what it printed and its exit status.
  def wq(*args)
    out.truncate(0)
    out.rewind
    code = begin
      cli.run(["work-queue", *args])
      0
    rescue FakeSystemExit => e
      e.status
    end
    [out.string.dup, code]
  end

  # The same line for the workspace with --json: its document, after checking its exit status.
  def wq_json(*args, exit: 0)
    args += ["--name", workspace] unless args.include?("--name")
    text, code = wq(*args, "--json")
    expect(code).to eq(exit), "work-queue #{args.join(" ")} exited #{code}: #{text}#{err.string}"
    JSON.parse(text)
  end

  def task(id, **rest) = {"id" => id, "title" => "Title of #{id}", "text" => "Do #{id}"}.merge(rest.transform_keys(&:to_s))

  def list_text(*tasks) = JSON.generate("schema_version" => 1, "id" => "export-csv", "workflow" => "checked", "tasks" => tasks)

  # Writes tasks.json in the directory the commands run from, so `--from tasks.json` finds it.
  def write_list(*tasks) = File.write(File.join(elsewhere, "tasks.json"), list_text(*tasks))

  def add(*flags) = wq_json("add", "--from", "tasks.json", *flags)

  def rows(document, *keys) = document["results"].map { |row| [row.dig("source", "task"), *row.values_at(*keys)] }

  def queue = wq_json("list").fetch("queues").first

  def queued = queue["items"].map { |item| [item.dig("source", "task"), item["state"]] }

  def end_turn(run_id, pane: "%5")
    now[0] += 60
    engine.turn_ended(run_id, actor: "agent", pane: pane)
  end

  def fail_check(run_id, **rest)
    check_results << {exit_code: 1, timed_out: false}
    expect(end_turn(run_id, **rest)).to include("state" => "waiting", "reason" => include("code" => "failed_check"))
  end

  it "adds three tasks written out of order after the ones they need, and leaves all three alone the second time" do
    write_list(task("T3", needs: ["T2"]), task("T1"), task("T2", needs: ["T1"]))

    first = add
    expect(first).to include("action" => "work-queue add", "status" => "ok", "queue" => workspace)
    expect(rows(first, "outcome", "position")).to eq([["T1", "added", 1], ["T2", "added", 2], ["T3", "added", 3]])
    expect(queued).to eq([%w[T1 queued], %w[T2 queued], %w[T3 queued]])

    before = File.binread(queue_file)
    second = add
    expect(second["status"]).to eq("ok")
    expect(rows(second, "outcome", "position", "id")).to eq(first["results"].map { |row| [row["source"]["task"], "unchanged", row["position"], row["id"]] })
    expect(File.binread(queue_file)).to eq(before)
  end

  it "refuses a list with a cycle, a repeated id, an unknown workflow and a missing text, naming each, and writes nothing" do
    bad = [task("T1", needs: ["T2"]), task("T2", needs: ["T1"]), task("T3"), task("T3"), task("T4", workflow: "nope"), task("T5").except("text")]
    refused = lambda do
      write_list(*bad)
      document = wq_json("add", "--from", "tasks.json", exit: 1)
      expect(document).to include("ok" => false, "code" => "invalid_task_list")
      expect(document["details"]).to include("count" => 4, "source" => {"type" => "file", "path" => File.join(elsewhere, "tasks.json")})
      expect(document["details"]["problems"]).to contain_exactly(
        "needs form a cycle: T1 -> T2 -> T1", a_string_starting_with("T3: the id is given to 2 tasks"),
        a_string_starting_with('T4: No workflow named "nope"'), a_string_starting_with("T5: text is missing or blank")
      )
    end

    refused.call
    expect(File.exist?(queue_file)).to be(false)

    write_list(task("T9"))
    add
    before = File.binread(queue_file)
    refused.call
    expect(File.binread(queue_file)).to eq(before)
  end

  describe "with --from-run" do
    # The run that writes the list has a checkout of its own, so deleting it leaves the queue's alone.
    let(:split_checkout) { File.join(@dir, "split") }

    # Starts `deliver` and ends its split step's turn with a list written: the run is at judge.
    def split
      FileUtils.mkdir_p(File.join(split_checkout, ".git"))
      engine.start(actor: "person", definition: catalog.find("deliver"), workspace: "app.worktree-split", worktree: split_checkout, inputs: {}, pane: "%7")
      path = File.join(split_checkout, ".workflow", "wr_1", "tasks.json")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, list_text(task("T2", needs: ["T1"]), task("T1")))
      File.utime(now.first, now.first, path)
      expect(end_turn("wr_1", pane: "%7")).to include("state" => "running", "current" => "judge")
    end

    it "queues the list of a run whose whole checkout is gone, and refuses it once its copy has one byte changed" do
      split
      expect(end_turn("wr_1", pane: "%7")["state"]).to eq("completed")
      FileUtils.rm_rf(split_checkout)

      added = wq_json("add", "--from-run", "wr_1")
      expect(rows(added, "outcome", "position")).to eq([["T1", "added", 1], ["T2", "added", 2]])
      expect(added["results"].first["source"]).to include("type" => "run", "run_id" => "wr_1", "step" => "split", "attempt" => 1, "list" => "export-csv")
      expect(added["warnings"]).to eq([])
      wq_json("enable")
      expect(wq_json("advance").dig("results", 0)).to include("outcome" => "started", "id" => added.dig("results", 0, "id"), "run_id" => "wr_2")
      expect(stored_run(store, "wr_2")).to include("workflow" => "checked", "worktree" => worktree, "inputs" => include("task" => "Do T1"))

      copies = Dir.glob(File.join(evidence_dir, "wr_1", "*tasks.json"))
      expect(copies.size).to eq(1)
      # Still a good list, so only the hash of the copy tells.
      bytes = File.binread(copies.first)
      File.binwrite(copies.first, bytes.sub("Do T2", "Do T3"))
      before = File.binread(queue_file)
      refused = wq_json("add", "--from-run", "wr_1", exit: 1)
      expect(refused).to include("ok" => false, "code" => "task_list_unavailable")
      expect(refused["details"]).to include("run_id" => "wr_1", "step" => "split", "reason" => "changed")
      expect(File.binread(queue_file)).to eq(before)
    end

    it "refuses a list that a later step failed, with the checkout still there, and queues nothing" do
      split
      fail_check("wr_1", pane: "%7")
      expect(File.exist?(File.join(split_checkout, ".workflow", "wr_1", "tasks.json"))).to be(true)

      refused = wq_json("add", "--from-run", "wr_1", exit: 1)
      expect(refused).to include("ok" => false, "code" => "task_list_unavailable")
      expect(refused["details"]).to include("run_id" => "wr_1", "step" => "split", "reason" => "later_step_failed")
      expect(File.exist?(queue_file)).to be(false)
    end
  end

  it "prints each item's task id in work-queue list" do
    write_list(task("T1"), task("T2"))
    ids = add["results"].map { |row| row["id"] }

    text, code = wq("list", "--name", workspace)
    expect(code).to eq(0)
    lines = text.lines.map(&:split)
    expect(lines.first).to include("TASK")
    expect(lines.filter_map { |cells| [cells[1], cells[4]] if ids.include?(cells[1]) }).to eq(ids.zip(%w[export-csv/T1 export-csv/T2]))
    expect(queue["items"].map { |item| item["source"].values_at("list", "task") }).to eq([%w[export-csv T1], %w[export-csv T2]])
  end

  describe "added again after its tasks ended" do
    # Queues T1 and T2, runs T1 to success and starts T2.
    def run_first(*flags)
      write_list(task("T1"), task("T2"))
      add(*flags)
      wq_json("enable")
      wq_json("advance")
      expect(end_turn("wr_1")["state"]).to eq("completed")
      expect(wq_json("advance")["results"].map { |row| row.values_at("outcome", "run_id") }).to eq([%w[succeeded wr_1], %w[started wr_2]])
    end

    def fail_second
      run_first("--on-fail", "continue")
      fail_check("wr_2")
      expect(wq_json("advance").dig("results", 0)).to include("outcome" => "failed", "run_id" => "wr_2")
    end

    def cancel_second
      run_first
      expect(wq_json("cancel").dig("results", 0, "outcome")).to eq("cancelled")
      expect(stored_run(store, "wr_2")["state"]).to eq("cancelled")
    end

    def skip_second
      run_first
      fail_check("wr_2")
      expect(wq_json("advance").dig("results", 0, "outcome")).to eq("held")
      expect(wq_json("skip").dig("results", 0, "outcome")).to eq("skipped")
    end

    # Adds the list again, then runs the command its row offers for T2, which must be the only task queued.
    def expect_only_second_retried(ended, *flags)
      before = File.binread(queue_file)
      again = add(*flags)
      expect(again["status"]).to eq("ok")
      expect(rows(again, "outcome", "last_outcome", "run_id")).to eq([["T1", "unchanged", "succeeded", "wr_1"], ["T2", "not_queued", ended, "wr_2"]])
      expect(File.binread(queue_file)).to eq(before)
      expect(queued).to eq([])

      offered = again["results"].last["next_actions"]
      expect(offered).to match([include("action" => "work-queue add", "args" => include("--retry-failed"))])
      retried = wq_json("add", *offered.first["args"])
      expect(rows(retried, "outcome")).to eq([%w[T1 unchanged], %w[T2 added]])
      expect(queued).to eq([%w[T2 queued]])
    end

    it "queues nothing and names the failed task, queues only it with --retry-failed, and leaves it alone once it succeeds" do
      fail_second
      expect_only_second_retried("failed", "--on-fail", "continue")

      expect(wq_json("advance").dig("results", 0)).to include("outcome" => "started", "run_id" => "wr_3")
      expect(end_turn("wr_3")["state"]).to eq("completed")
      wq_json("advance")
      expect(rows(add("--retry-failed"), "outcome", "run_id")).to eq([%w[T1 unchanged wr_1], %w[T2 unchanged wr_3]])
      expect(queued).to eq([])
    end

    it "does the same for a task whose run was cancelled" do
      cancel_second
      expect_only_second_retried("cancelled")
    end

    it "does the same for a task that was skipped" do
      skip_second
      expect_only_second_retried("skipped")
    end
  end

  it "holds a task back as need_failed while the one it needs has failed, and starts it once --retry-failed has that one succeed" do
    write_list(task("T1"), task("T2", needs: ["T1"]))
    first, second = add("--on-fail", "continue")["results"].map { |row| row["id"] }
    wq_json("enable")
    wq_json("advance")
    fail_check("wr_1")
    blocked = ->(id, state) { [include("item" => id, "title" => "Title of T1", "until" => "completed", "state" => state)] }
    rows = wq_json("advance")["results"]
    expect(rows.map { |row| row.values_at("outcome", "id", "reason") }).to eq([["failed", first, "failed"], ["unchanged", second, "need_failed"]])
    expect(rows.last["blocked_by"]).to match(blocked.call(first, "failed"))
    expect(queue["items"]).to match([include("id" => second, "state" => "queued", "reason" => "need_failed", "blocked_by" => blocked.call(first, "failed"))])

    retried = add("--retry-failed", "--on-fail", "continue")
    expect(rows(retried, "outcome")).to eq([%w[T1 added], %w[T2 unchanged]])
    again = retried.dig("results", 0, "id")
    expect(again).not_to eq(first)
    expect(queue["items"].find { |item| item["id"] == second }).to include("reason" => "need_waiting", "blocked_by" => blocked.call(again, "queued"))

    expect(wq_json("advance")["results"].map { |row| row.values_at("outcome", "id", "run_id") }).to eq([["started", again, "wr_2"]])
    expect(wq_json("advance")["results"].map { |row| row.values_at("outcome", "id") }).to eq([["active", again]])
    expect(end_turn("wr_2")["state"]).to eq("completed")
    expect(wq_json("advance")["results"].map { |row| row.values_at("outcome", "id", "run_id") }).to eq([["succeeded", again, "wr_2"], ["started", second, "wr_3"]])
    expect(stored_run(store, "wr_3")["inputs"]).to include("task" => "Do T2")
  end

  it "leaves a failed task still held in the queue unchanged, with --retry-failed too" do
    write_list(task("T1"))
    id = add.dig("results", 0, "id")
    wq_json("enable")
    wq_json("advance")
    fail_check("wr_1")
    expect(wq_json("advance").dig("results", 0)).to include("outcome" => "held", "reason" => "failed_check")

    before = File.binread(queue_file)
    [[], ["--retry-failed"]].each do |flags|
      expect(rows(add(*flags), "outcome", "id", "position")).to eq([["T1", "unchanged", id, 1]])
    end
    expect(File.binread(queue_file)).to eq(before)
    expect(queued).to eq([%w[T1 held]])
  end
end
