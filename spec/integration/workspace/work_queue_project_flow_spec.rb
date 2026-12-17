require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"

# One pass of a project work queue over the real `WorkQueueStore`, `WorkQueueHistory`,
# `WorkQueueReconcile` and `WorkflowRunStore` in a temporary directory, with starter fakes that
# write real run files — nothing starts a process.
RSpec.describe Workspace::WorkQueueProjectAdvance do
  around do |example|
    Dir.mktmpdir("wq-project") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  let(:state_dir) { File.join(@dir, "state") }
  let(:runs_dir) { File.join(state_dir, ".workflows", "runs") }
  let(:archive_dir) { File.join(state_dir, ".workflows", "archive") }
  let(:main_path) { File.join(@dir, "main") }
  let(:app_path) { File.join(@dir, "app") }
  let(:worktree_path) { File.join(@dir, "app.wt") }
  let(:now) { [Time.utc(2026, 11, 20, 12, 0, 0)] }
  let(:clock) { -> { now.first } }
  let(:queue_clock) { Struct.new(:times) { def now = times.first }.new(now) }
  let(:run_ids) { %w[wr_1 wr_2 wr_3].each }
  let(:run_store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: clock, id_generator: -> { run_ids.next }) }
  let(:item_ids) { %w[aaaa1111 bbbb2222 cccc3333].each }
  let(:history) { Workspace::WorkQueueHistory.new(path: File.join(state_dir, "app", "work-queue-history.jsonl"), clock: queue_clock) }
  let(:store) do
    Workspace::WorkQueueStore.new(path: File.join(state_dir, "app", "work-queue.json"), history: history, clock: queue_clock,
      id_generator: -> { item_ids.next }, workspace: "app")
  end
  let(:members) do
    [
      Workspace::ProjectCatalog::Member.new(workspace: "app.main", path: main_path, kind: "main", configured: true, exists: true),
      Workspace::ProjectCatalog::Member.new(workspace: "app", path: app_path, kind: "worktree", configured: true, exists: true),
      Workspace::ProjectCatalog::Member.new(workspace: "app.wt", path: worktree_path, kind: "worktree", configured: true, exists: true)
    ]
  end
  let(:project) { Workspace::ProjectCatalog::Project.new(name: "app", id: @dir, path: main_path, vcs: "git", members: members) }
  let(:catalog) { instance_double(Workspace::ProjectCatalog, member_at: nil) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "app", dir: File.join(state_dir, "locks", "ns")}) }
  let(:lock_holder) { instance_double(Workspace::LockHolder, holder_alive?: true, start_time: "start-1") }
  let(:status) { double("status", run: {"runs" => [{"current" => {"reason" => {"actions" => [{"action" => "workflow resume", "args" => ["wr_1"], "needs" => []}]}}}]}) }
  let(:panes) { FakeWorkflowPanes.new }
  let(:snapshot_client) { instance_double(Workspace::AgentSnapshotClient) }
  let(:notes) { instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")}) }
  let(:engine) { instance_double(Workspace::WorkflowEngine) }
  # The checkout each run's worktree is in, untouched since its run began unless a spec changes it.
  let(:checkout_git) { instance_double(Workspace::Git, rev_parse: "a" * 40, head_name: "feature/x", worktree_branch: "feature/x", status_entries: {}, commits_since: []) }
  let(:look) do
    real = Workspace::WorkflowStatus.new(store: run_store, panes: panes, snapshot_client: snapshot_client, ask_store_for: ->(_) { raise "the look reads no questions" },
      gate_note: Workspace::WorkflowGateNote.new(notes: notes), clock: clock)
    Workspace::WorkQueueLook.new(run_store: run_store, status: real, needs_me: Workspace::WorkflowNeedsMe.new(clock: clock),
      engine: engine, branch_check: Workspace::WorkQueueBranchCheck.new(git: checkout_git, guard: instance_double(Workspace::WorkflowGuard, operation_state: :none)),
      daemon_running: ->(name) { daemons_up.include?(name) }, default_stall: -> { 600 }, downtime: nil, clock: clock)
  end
  let(:daemons_up) { %w[app.main app app.wt] }
  let(:started) { [] }
  let(:starter) do
    runs = run_store
    record = started
    lambda do |item, workspace:, checkout:, note:|
      record << {item: item, workspace: workspace, checkout: checkout, note: note}
      runs.create(run_hash(workspace: workspace, worktree: checkout.path, note: note))["id"]
    end
  end
  let(:starters) { {"workflow" => starter, "go" => starter} }
  let(:worktrees) { instance_double(Workspace::WorkQueueWorktree) }
  let(:member_rule) { Workspace::WorkQueueMemberRule.new(git: checkout_git, protected_branch: instance_double(Workspace::ProtectedBranch, call: nil)) }
  let(:lock_names) { ->(_item, _project) { [] } }
  let(:advance) do
    described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder, status: status, look: look,
      catalog: catalog, member_rule: member_rule, lock_namespace: lock_namespace, workflow_catalog: nil, agent_running: ->(name) { daemons_up.include?(name) },
      here: ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) },
      lock_names: lock_names, branch_of: ->(path) { checkout_git.head_name(path) }, clock: queue_clock)
  end

  before { FileUtils.mkdir_p([main_path, app_path, worktree_path, state_dir]) }

  # A run hash `WorkflowRunStore` reads back as whole: every definition step has a state with attempts.
  def run_hash(workspace:, worktree:, note:, state: "running", current: "build")
    {"state" => state, "workspace" => workspace, "worktree" => worktree, "note" => note,
     "created_at" => queue_clock.now.utc.iso8601(3), "current" => current,
     "definition" => {"steps" => [{"id" => "build"}]},
     "steps" => {"build" => {"state" => "running", "attempts" => []}}}
  end

  def pass
    advance.call(project: project, members: members)
  end

  def add(target: "any")
    store.add(kind: "workflow", spec: {"workflow" => "gated"}, target: target)[1]["id"]
  end

  def item(id)
    store.snapshot["items"].find { |i| i["id"] == id }
  end

  it "claims an any-target item, starts it in the first linked member, past the free main checkout, and records the run" do
    first = add
    store.set_enabled(true)
    rows = pass
    expect(rows).to eq([{"outcome" => "started", "id" => first, "kind" => "workflow", "workspace" => "app", "reason" => nil, "run_id" => "wr_1",
                         "next_actions" => [{"action" => "workflow status", "args" => ["wr_1"], "needs" => []}]}])
    call = started.first
    expect(call[:workspace]).to eq("app")
    expect(call[:checkout]).to eq(Workspace::Commands::WorkflowStart::Here.new(workspace: "app", path: app_path, caller_pane: nil))
    expect(call[:note]).to eq("Started by work-queue item #{first} (claim #{call[:item]["claim"]}) in app")
    expect(item(first)).to include("state" => "active", "result" => include("run_id" => "wr_1"))
    expect(item(first).keys).not_to include("claim", "claimed_at", "claimed_by")
    expect(run_store.run("wr_1").to_h).to include("workspace" => "app", "note" => call[:note])
    expect(history.entries).to be_empty
  end

  it "starts in the next member when the first member's daemon is down" do
    add
    store.set_enabled(true)
    daemons_up.replace(%w[app.wt])
    expect(pass.first).to include("outcome" => "started", "workspace" => "app.wt", "run_id" => "wr_1")
    expect(started.first[:checkout].path).to eq(worktree_path)
  end

  it "waits with no_destination when no member qualifies, and starts a pinned item in its member alone" do
    pinned = add(target: "app.wt")
    stranded = add(target: "other-ws")
    store.set_enabled(true)
    daemons_up.replace(%w[app])
    expect(pass).to eq([{"outcome" => "unchanged", "id" => pinned, "kind" => "workflow", "workspace" => nil, "reason" => "no_destination",
                         "run_id" => nil, "next_actions" => []}])
    expect(item(pinned)["state"]).to eq("queued")
    expect(item(stranded)["state"]).to eq("queued")
    expect(started).to be_empty

    daemons_up.replace(%w[app app.wt])
    expect(pass.first).to include("outcome" => "started", "id" => pinned, "workspace" => "app.wt", "run_id" => "wr_1")
    expect(item(stranded)["state"]).to eq("queued")
  end

  it "records claim_lost when the item is gone by the time the start's run is recorded" do
    first = add
    store.set_enabled(true)
    queue = store
    runs = run_store
    starters["workflow"] = lambda do |item, workspace:, checkout:, note:|
      queue.transaction { |q| q.finish(item["id"], outcome: "skipped") }
      runs.create(run_hash(workspace: workspace, worktree: checkout.path, note: note))["id"]
    end
    rows = pass
    expect(rows).to eq([{"outcome" => "claim_lost", "id" => first, "kind" => "workflow", "workspace" => "app", "reason" => "claim_lost", "run_id" => "wr_1",
                         "next_actions" => [{"action" => "workflow status", "args" => ["wr_1"], "needs" => []},
                           {"action" => "work-queue resume", "args" => ["--project", "app"], "needs" => []}]}])
    expect(store.snapshot["paused"]).to include("reason" => "claim_lost")
    expect(store.snapshot["items"]).to be_empty
  end

  it "reconciles the current item through the real run store and goes on to the next" do
    first = add
    second = add
    store.set_enabled(true)
    expect(pass.first).to include("outcome" => "started", "id" => first, "run_id" => "wr_1")

    now[0] += 60
    run_store.change("wr_1") { |run| Workspace::WorkflowRun.from_h(run.to_h.merge("state" => "completed")) }
    rows = pass
    expect(rows.map { |row| [row["outcome"], row["id"], row["workspace"]] }).to eq([["succeeded", first, nil], ["started", second, "app"]])
    expect(history.entries.map { |entry| entry.values_at("id", "outcome") }).to eq([[first, "succeeded"]])
    expect(run_store.run("wr_1").state).to eq("completed")
  end

  describe "a run in a member that gave up under --on-fail continue" do
    before do
      store.add(kind: "workflow", spec: {"workflow" => "gated"}, target: "app.wt", on_fail: "continue")
      add
      store.set_enabled(true)
      pass
      edit_run(run_store, "wr_1") do |run|
        run["state"] = "waiting"
        run["reason"] = {"code" => "failed_check", "since" => now.first.iso8601, "details" => {"cause" => "check", "exit_code" => 1}}
        run["steps"]["build"] = {"state" => "failed", "attempts" => [{"n" => 1, "started_at" => now.first.iso8601, "ended_at" => now.first.iso8601, "head" => {"before" => "a" * 40}}]}
      end
      allow(engine).to receive(:fail_run) do |id, step:, attempt:, **|
        edit_run(run_store, id) { |run| run.merge!("state" => "failed", "reason" => nil, "ended_at" => now.first.iso8601, "failure" => {"step" => step, "attempt" => attempt, "cause" => "check"}) }
      end
    end

    it "reads the run's own worktree, ends the run and starts the next item in the same pass" do
      allow(checkout_git).to receive(:head_name).with(app_path).and_return("main")

      expect(pass.map { |row| row.values_at("outcome", "id", "reason") }).to eq([%w[failed aaaa1111 failed], ["started", "bbbb2222", nil]])
      expect(checkout_git).to have_received(:rev_parse).with(worktree_path, "HEAD").once
      expect(checkout_git).to have_received(:status_entries).with(worktree_path).once
      expect(engine).to have_received(:fail_run).with("wr_1", step: "build", attempt: 1, since: now.first.iso8601, actor: "daemon").once
      expect(history.entries.first).to include("outcome" => "failed", "result" => include("error" => "build failed: check"))
      expect(store.snapshot["paused"]).to be_nil
    end

    it "holds the item and pauses the project's queue for changes in that worktree, and offers commands a project queue takes" do
      allow(checkout_git).to receive(:status_entries).with(worktree_path).and_return({unstaged: ["a.rb"]})

      rows = pass
      expect(rows.map { |row| row.values_at("outcome", "id", "reason", "run_id") }).to eq([%w[held aaaa1111 failed_work_on_branch wr_1]])
      expect(rows.first["next_actions"].map { |each| [each["action"], *each["args"]] }).to eq([["workflow status", "wr_1"], ["work-queue skip", "aaaa1111", "--project", "app"]])
      expect(item("aaaa1111")["detail"]).to include("problem" => "dirty", "paths" => ["a.rb"], "branch" => "feature/x")
      expect(store.snapshot["paused"]).to include("reason" => "failed_work_on_branch")
      expect(engine).not_to have_received(:fail_run)
      expect(started.size).to eq(1)

      allow(checkout_git).to receive(:status_entries).with(worktree_path).and_return({})
      expect(pass.first["next_actions"].map { |each| [each["action"], *each["args"]] })
        .to eq([["work-queue resume", "--project", "app"], ["workflow status", "wr_1"], ["work-queue skip", "aaaa1111", "--project", "app"]])
    end
  end

  describe "a run in a member that waits for a person" do
    let(:pane) { {"pane_id" => "%7", "kind" => "claude", "state" => "working"} }

    before do
      allow(snapshot_client).to receive(:fetch).with("app.wt", timeout: anything) { {"panes" => [pane]} }
      add(target: "app.wt")
      add
      store.set_enabled(true)
      pass
      panes.bind(workspace: "app.wt", pane: "%7", run_id: "wr_1")
      edit_run(run_store, "wr_1") do |run|
        run["definition"]["steps"][0]["title"] = "Build"
        run["steps"]["build"]["attempts"] = [{"n" => 1, "started_at" => now.first.iso8601}]
      end
    end

    def stop(code, state: "running", gate: nil, **details)
      edit_run(run_store, "wr_1") do |run|
        run["state"] = "waiting"
        run["reason"] = {"code" => code, "since" => now.first.iso8601, "details" => {"step" => "build"}.merge(details.transform_keys(&:to_s))}
        run["steps"]["build"].merge!({"state" => state, "gate" => gate}.compact)
      end
    end

    def argv(row) = row["next_actions"].map { |each| [each["action"], *each["args"]] }

    it "holds the project's item under the stop's name, pauses the project's queue and starts nothing elsewhere" do
      stop("waiting_agent_input")
      pane["state"] = "idle"

      rows = pass
      expect(rows.map { |row| row.values_at("outcome", "reason", "run_id", "workspace") }).to eq([["held", "waiting_agent_input", "wr_1", nil]])
      expect(argv(rows.first).last).to eq(["work-queue skip", "aaaa1111", "--project", "app"])
      expect(item("aaaa1111")).to include("state" => "held", "reason" => "waiting_agent_input")
      expect(store.snapshot["paused"]).to include("reason" => "waiting_agent_input")
      expect(started.size).to eq(1)
    end

    it "holds at a gate without pausing, and goes on once it is approved" do
      stop("waiting_you", state: "passed", gate: {"state" => "waiting"}, kind: "gate")
      row = pass.first
      expect(row).to include("outcome" => "held", "reason" => "gate", "run_id" => "wr_1")
      expect(argv(row).first).to eq(%w[workflow\ approve wr_1 --step build --attempt 1])
      expect(item("aaaa1111")).to include("state" => "held", "reason" => "gate")
      expect(store.snapshot["paused"]).to be_nil

      edit_run(run_store, "wr_1") do |run|
        run["state"] = "running"
        run["reason"] = nil
        run["steps"]["build"].merge!("state" => "running", "gate" => nil)
      end
      expect(pass.first).to include("outcome" => "active")
      expect(item("aaaa1111")["state"]).to eq("active")
      expect(store.snapshot["paused"]).to be_nil
    end

    it "holds a run a person paused without pausing, and goes on once it is unpaused" do
      edit_run(run_store, "wr_1") { |run| run["paused"] = {"since" => now.first.iso8601, "by" => "zach"} }
      row = pass.first
      expect(row).to include("outcome" => "held", "reason" => "paused", "run_id" => "wr_1")
      expect(argv(row)).to eq([["workflow unpause", "wr_1"], ["workflow cancel", "wr_1"]])
      expect(item("aaaa1111")).to include("state" => "held", "reason" => "paused")
      expect(store.snapshot["paused"]).to be_nil

      edit_run(run_store, "wr_1") { |run| run.delete("paused") }
      expect(pass.first).to include("outcome" => "active")
      expect(item("aaaa1111")["state"]).to eq("active")
      expect(store.snapshot["paused"]).to be_nil
    end

    describe "the actions a held row offers" do
      let(:command) { instance_double(Workspace::Commands::WorkQueue, skip: [{"outcome" => "skipped"}]) }
      let(:workflow) { instance_double(Workspace::Commands::Workflow, resume: {"outcome" => "resumed"}, cancel: {"outcome" => "cancelled"}, status: {}) }
      let(:focus) { instance_double(Workspace::Commands::Focus).as_null_object }
      # Only the commands a held row can name are wired; every other collaborator the CLI requires is nil.
      let(:cli) do
        unwired = Workspace::CLI.instance_method(:initialize).parameters.filter_map { |kind, name| [name, nil] if kind == :keyreq }.to_h
        CLITestHelpers.build_cli(**unwired.except(:common, :names, :launcher, :relauncher, :families), config: instance_double(Workspace::Config, workflows_dir: "/w", workspace_projects_dir: "/p"), project_settings: instance_double(Workspace::ProjectSettings),
          project_config: instance_double(Workspace::ProjectConfig, exists?: true), project_detector: instance_double(Workspace::ProjectDetector, detect: "app.wt"),
          work_queue_command: command, workflow_command: workflow, focus_command: focus, hook_runner: hook_runner, working_dir: @dir, exit_handler: FakeExitHandler,
          output: StringIO.new, error_output: errors)
      end
      let(:hook_runner) { instance_double(Workspace::HookRunner, run: nil) }
      let(:errors) { StringIO.new }

      # A command line the CLI refuses exits 2 and says why on the error stream.
      def expect_accepted(action)
        values = action["needs"].flat_map { |need| [need["flag"], need.fetch("min", "1").to_s].compact }
        line = [*action["action"].split, *action["args"], *values]
        begin
          cli.run(line)
        rescue FakeSystemExit => e
          expect(e.status).to eq(0), "#{line.join(" ")}: #{errors.string}"
        end
      end

      it "are all commands the CLI takes, with one that gives up on the item" do
        prompt = {"state" => "waiting", "waiting_reason" => "waiting_permission", "waiting_since" => (now.first - 60).iso8601}
        holds = {
          "waiting_agent_input" => -> { stop("waiting_agent_input") },
          "failed_check" => -> { stop("failed_check", state: "failed") },
          "waiting_you" => lambda {
            edit_run(run_store, "wr_1") { |run| run.merge!("reason" => nil) && run["steps"]["build"].merge!("state" => "running") }
            pane.merge!(prompt)
          },
          "unread" => -> { allow(snapshot_client).to receive(:fetch).and_raise(Workspace::Error.new("down")) }
        }
        holds.each do |name, hold|
          hold.call
          row = pass.first
          expect(row).to include("outcome" => "held", "reason" => (name == "unread") ? "waiting_you" : name)
          row["next_actions"].each { |action| expect_accepted(action) }
          expect(argv(row).count(["work-queue skip", "aaaa1111", "--project", "app"])).to eq(1), "#{name}: #{argv(row)}"
        end
      end

      it "end the item when the run is cancelled as offered, and the queue goes on once it is resumed" do
        stop("waiting_agent_input")
        expect(argv(pass.first)).to include(["workflow cancel", "wr_1"])

        edit_run(run_store, "wr_1") { |run| run.merge!("state" => "cancelled", "reason" => nil, "ended_at" => now.first.iso8601) }
        expect(pass.map { |row| row.values_at("outcome", "reason") }).to eq([%w[cancelled cancelled], %w[unchanged paused]])
        store.resume
        expect(pass.first).to include("outcome" => "started", "id" => "bbbb2222")
      end
    end
  end

  describe "with limits, through the CLI" do
    let(:event_file) { File.join(state_dir, "events.jsonl") }
    let(:event_log) { Workspace::EventLog.new(config: instance_double(Workspace::Config, event_log_file: event_file), clock: queue_clock, error_output: err) }
    let(:store) do
      Workspace::WorkQueueStore.new(path: File.join(state_dir, "app", "project-queue.json"), history: history, clock: queue_clock,
        id_generator: -> { item_ids.next }, project: "app", event_log: event_log)
    end
    # The members' own queues, which `status --project` lists beside the project's.
    let(:member_store) do
      lambda do |name|
        Workspace::WorkQueueStore.new(path: File.join(state_dir, name, "work-queue.json"), clock: queue_clock, workspace: name,
          history: Workspace::WorkQueueHistory.new(path: File.join(state_dir, name, "member-history.jsonl"), clock: queue_clock))
      end
    end
    let(:out) { StringIO.new }
    let(:err) { StringIO.new }
    let(:gate) { Workspace::OutputGate.new(out) }
    let(:cli) do
      command = Workspace::Commands::WorkQueue.new(store_factory: member_store, history_factory: ->(name) { member_store.call(name).history },
        advance: instance_double(Workspace::WorkQueueAdvance), project_advance: advance, project_store_factory: ->(_name) { store }, member_rule: member_rule, decisions: engine, run_store: run_store,
        checkout: instance_double(Workspace::WorkspaceCheckout), go: instance_double(Workspace::Commands::Go),
        status_scope: Workspace::StatusScope.new(project_detector: instance_double(Workspace::ProjectDetector), catalog: catalog),
        agent_ensurer: instance_double(Workspace::Commands::EnsureAgent), agent_running: ->(name) { daemons_up.include?(name) },
        clock: queue_clock, working_dir: @dir, output: gate, error_output: err,
        workflow_catalog: instance_double(Workspace::WorkflowCatalog), workflow_project: instance_double(Workspace::WorkflowProject, for_directory: nil))
      Workspace::CLI::WorkQueue.new(work_queue_command: command, common: Workspace::CLI::Common.new)
    end

    before do
      allow(catalog).to receive(:find).with("app").and_return(project)
      2.times { wq_json("add", "workflow", "gated") }
    end

    # One `wq` command line for the project's own queue with --json; its document.
    def wq_json(*args)
      out.truncate(0)
      out.rewind
      invocation = Workspace::CLI::Invocation.new(output: gate, error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: true, env: {})
      cli.call("wq", [*args, "--project", "app", "--json"], invocation)
      JSON.parse(out.string)
    end

    def advance_rows = wq_json("advance")["results"]

    def outcomes(rows) = rows.map { |row| row.values_at("outcome", "id", "reason") }

    def finish(run_id)
      now[0] += 60
      edit_run(run_store, run_id) { |run| run.merge!("state" => "completed", "ended_at" => now.first.iso8601) }
    end

    def project_row = wq_json("status")["queues"].find { |row| row["scope"] == "project" }

    def enables(actions) = actions.select { |action| action["action"] == "work-queue enable" }

    it "skips a held item with the action its pass printed, and the next item starts" do
      wq_json("enable")
      expect(outcomes(advance_rows)).to eq([["started", "aaaa1111", nil]])
      edit_run(run_store, "wr_1") do |run|
        run["state"] = "waiting"
        run["reason"] = {"code" => "waiting_agent_input", "since" => now.first.iso8601, "details" => {"step" => "build"}}
      end
      held = advance_rows.first
      expect(held).to include("outcome" => "held", "id" => "aaaa1111")
      action = held["next_actions"].find { |each| each["action"] == "work-queue skip" }
      expect(action["args"]).to eq(["aaaa1111", "--project", "app"])

      out.truncate(0)
      out.rewind
      invocation = Workspace::CLI::Invocation.new(output: gate, error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: true, env: {})
      cli.call("wq", [*action["action"].split.drop(1), *action["args"], "--json"], invocation)
      expect(JSON.parse(out.string)["results"].first).to include("outcome" => "skipped", "id" => "aaaa1111", "project" => "app")

      expect(outcomes(advance_rows)).to eq([["started", "bbbb2222", nil]])
    end

    it "pauses after one run with --max-runs 1, with the second item still queued" do
      wq_json("enable", "--max-runs", "1")
      expect(outcomes(advance_rows)).to eq([["started", "aaaa1111", nil]])
      finish("wr_1")

      rows = advance_rows
      expect(outcomes(rows)).to eq([["succeeded", "aaaa1111", nil], ["unchanged", nil, "queue_limit_reached"]])
      expect(rows.last["limits"]).to include("runs" => {"used" => 1, "allowed" => 1}, "reached" => true)
      expect(project_row).to include("state" => "paused", "paused_reason" => "queue_limit_reached", "queued" => 1)
      expect(item("bbbb2222")["state"]).to eq("queued")
      expect(started.size).to eq(1)
      expect { wq_json("resume") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("queue_limit_reached") }
    end

    it "records a limit pause as the event a failure pause records, plus detail" do
      wq_json("enable", "--max-runs", "1")
      working = starters["workflow"]
      starters["workflow"] = ->(*, **) { raise Workspace::Error.new("No such workflow.", code: "unknown_workflow") }
      expect(pass.first).to include("outcome" => "launch_failed")
      starters["workflow"] = working
      wq_json("add", "workflow", "gated")
      wq_json("resume")
      advance_rows
      finish("wr_1")
      limited = advance_rows.last

      events = File.readlines(event_file).map { |line| JSON.parse(line) }.select { |event| event["type"] == "work_queue_paused" }
      expect(events.map { |event| event["data"]["reason"] }).to eq(%w[launch_failed queue_limit_reached])
      failure, limit = events
      expect(limit.keys).to eq(failure.keys)
      expect(limit["project"]).to eq(failure["project"])
      expect(limit["data"]).to eq(failure["data"].merge("reason" => "queue_limit_reached", "detail" => limited["limits"]))
    end

    it "asks for a number in every enable it offers while it has limits, on or off, at its limit or below it" do
      offered = -> { [enables(project_row["next_actions"]), enables(advance_rows.flat_map { |row| row["next_actions"] })] }
      wq_json("enable", "--max-runs", "1")
      wq_json("disable")
      off = offered.call
      wq_json("enable", "--max-runs", "1")
      on = offered.call
      finish("wr_1")
      advance_rows
      at_limit = offered.call
      wq_json("disable")
      off_at_limit = offered.call

      expect(on).to all(be_empty)
      [*off, *at_limit, *off_at_limit].each do |actions|
        expect(actions.map { |action| [action["args"], action["needs"].map { |need| need["flag"] }] }).to eq([[%w[--project app], %w[--max-runs]]])
      end
    end
  end
end
