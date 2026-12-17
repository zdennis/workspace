require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"

# The work queue's done-when flow through `CLI::WorkQueue` over the real `Commands::WorkQueue`, store, history,
# advance pass and starters, and a real `Commands::Workflow` over a real engine and run store in a temporary
# directory. The panes, guard, check and composer are fakes and `WorkflowStart` and `Go` are doubles, so nothing
# starts a process. The queue's checkout is named with `--name` from a directory that is not in it.
RSpec.describe "a work queue from add to history over real runs" do
  around do |example|
    Dir.mktmpdir("wq-flow") do |dir|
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
  let(:notes_dir) { File.join(@dir, "notes") }
  let(:now) { [Time.utc(2026, 11, 20, 12, 0, 0)] }
  let(:clock) { -> { now.first } }
  # The queue classes read time as `Time` does, through `#now`.
  let(:queue_clock) { Struct.new(:times) { def now = times.first }.new(now) }
  let(:run_ids) { %w[wr_1 wr_2 wr_3] }
  let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: clock, id_generator: -> { run_ids.shift }) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "app", dir: File.join(state_dir, "locks", "ns")}) }
  let(:liveness) { RunFileLiveness.new(runs_dir) }
  let(:resources) { Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: liveness, wall_clock: -> { now.first.to_i }) }
  let(:panes) { panes_class.new }
  let(:check_results) { [] }
  let(:checker) { ->(**) { check_results.shift || {exit_code: 0, timed_out: false} } }
  let(:git) { FakeGit.new(worktree_branch: "feature/x") }
  let(:guard) do
    instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40, check: nil, config_change: nil, operation_state: :none,
      round_snapshot: {"head" => "1" * 40, "tree_sha256" => "t" * 64}, round_check: nil)
  end
  let(:notes) { instance_double(Workspace::Commands::Notes, info: {"dir" => notes_dir}) }
  let(:gate_note) { Workspace::WorkflowGateNote.new(notes: notes) }
  # The last message of every turn that names a transcript.
  let(:last_message) { ["Done."] }
  let(:transcript) { instance_double(Workspace::TranscriptSummary) }
  # Stands in for a review round's delivery: it records the review pane on the round, as the real one does.
  let(:review_round) do
    lambda do |run_id, _review|
      edit_run(store, run_id) { |run| run["steps"][run["current"]]["review"].merge!("pane" => "%9", "delivery" => nil) }
    end
  end
  let(:evidence) { Workspace::WorkflowEvidence.new(dir: File.join(state_dir, ".workflows", "evidence"), clock: clock) }
  let(:attempt_record) { Workspace::WorkflowAttemptRecord.new(guard: guard, clock: clock, evidence: evidence) }
  let(:engine) do
    Workspace.build_workflow_engine(store: store, resources: resources, composer: FakeStepComposer.new, panes: panes, checker: checker,
      commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "bin/test", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")), git: git,
      guard: guard, attempt_record: attempt_record, excludes: Workspace::GitExclude.new(git: git), gate_note: gate_note, env_stopper: ->(**) {},
      workspace_known: ->(_name) { false }, event_log: instance_double(Workspace::EventLog, record: nil),
      task_store: instance_double(Workspace::TaskStore, active_for: {"id" => "t1"}), transcript: transcript, review_round: review_round,
      review_tally: RecordingReviewTally.new(outcome: :rejected, reviews: [{"reviewer" => "skeptic", "verdict" => "rejected"}]), clock: clock)
  end

  let(:definitions) do
    {
      "gated" => <<~YAML,
        inputs:
          task: {description: What the run is about., required: true}
          extra: {description: An optional extra.}
        steps:
          plan:
            prompt: Plan {{inputs.task}}.
            gate: approve
          build:
            prompt: Build {{inputs.task}}.
      YAML
      "checked" => <<~YAML,
        inputs:
          task: {description: What the run is about., required: true}
        steps:
          verify:
            prompt: Test {{inputs.task}}.
            status: {command: test, timeout: 5m}
      YAML
      "refusing" => <<~YAML,
        inputs:
          task: {description: What the run is about., required: true}
        steps:
          verify:
            prompt: Test {{inputs.task}}.
            status: {command: test, timeout: 5m}
            on_fail: stop
      YAML
      "filed" => <<~YAML,
        inputs:
          task: {description: What the run is about., required: true}
        steps:
          build:
            prompt: Build {{inputs.task}}.
            produces: [build.md]
      YAML
      "reviewed" => <<~YAML,
        inputs:
          task: {description: What the run is about., required: true}
        reviewers:
          skeptic: {prompt: Find what is wrong.}
        steps:
          plan:
            prompt: Plan {{inputs.task}}.
            produces: [plan.md]
            review: {from: [skeptic], max_rounds: 1}
      YAML
      "grouped" => <<~YAML
        inputs:
          task: {description: What the run is about., required: true}
        steps:
          checks:
            checkout: shared
            execution_mode: process_separation
            fan_out:
              lint:
                prompt: Lint {{inputs.task}}.
                produces: [lint.md]
                gate: approve
              test:
                prompt: Test {{inputs.task}}.
                produces: [test.md]
      YAML
    }
  end
  let(:catalog) do
    texts = definitions
    Class.new do
      define_method(:find) do |id, project: nil|
        Workspace::WorkflowDefinition.parse(texts.fetch(id), id: id, source: "global", path: "/defs/#{id}.yml")
      end
      define_method(:resolve) { |id, project: nil| find(id, project: project) }
    end.new
  end

  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:gate) { Workspace::OutputGate.new(out) }
  let(:snapshot_client) { instance_double(Workspace::AgentSnapshotClient) }
  let(:asks) { [] }
  let(:ask_store) { instance_double(Workspace::AskStore) }
  let(:status) { status_over(store) }
  let(:workflow_command) do
    Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
      attempts: Workspace::WorkflowAttempts.new, trace: Workspace::WorkflowTrace.new,
      process_tree: nil, lock_holder: liveness, clock: clock, output: gate, error_output: err)
  end
  let(:workflow_start) { instance_double(Workspace::Commands::WorkflowStart, locate_project: {project_workspace: "app"}, check_agent!: nil) }
  let(:go) { instance_double(Workspace::Commands::Go) }
  let(:starters) do
    Workspace::WorkQueueStarters.new(workflow: workflow_command, workflow_start: workflow_start, go: go,
      workflow_project: instance_double(Workspace::WorkflowProject, for_directory: nil), catalog: catalog)
  end
  let(:lock_holder) { instance_double(Workspace::LockHolder, holder_alive?: false, start_time: "start-1") }
  let(:history_for) { ->(name) { Workspace::WorkQueueHistory.new(path: File.join(state_dir, name, "work-queue-history.jsonl"), clock: queue_clock) } }
  let(:item_ids) { %w[aaaa1111 bbbb2222 cccc3333] }
  let(:store_for) do
    ids = item_ids
    ->(name) { Workspace::WorkQueueStore.new(path: File.join(state_dir, name, "work-queue.json"), history: history_for.call(name), clock: queue_clock, id_generator: -> { ids.shift }) }
  end
  # The queue's checkout as the branch check reads it: untouched, at the head the engine's guard records, until a spec changes it.
  let(:checkout_git) { instance_double(Workspace::Git, rev_parse: "1" * 40, head_name: "feature/x", status_entries: {}, commits_since: []) }
  let(:project_config) { instance_double(Workspace::ProjectConfig) }
  let(:checkout) do
    Workspace::WorkspaceCheckout.new(git: git, project_config: project_config, project_detector: instance_double(Workspace::ProjectDetector, detect: nil))
  end
  let(:cli) { queue_cli_over(store, status) }

  before do
    FileUtils.mkdir_p([File.join(worktree, ".git"), elsewhere, notes_dir, state_dir])
    allow(project_config).to receive(:project_root_for).with(workspace).and_return(worktree)
    allow(snapshot_client).to receive(:fetch) { {"panes" => panes.rows.values} }
    allow(ask_store).to receive(:list).with(open_only: true) { asks }
    allow(transcript).to receive(:last_assistant_message) { {"text" => last_message.first} }
  end

  def status_over(runs)
    Workspace::WorkflowStatus.new(store: runs, panes: panes, snapshot_client: snapshot_client, ask_store_for: ->(_workspace) { ask_store },
      gate_note: gate_note, clock: clock)
  end

  # The `work-queue` family over its command and pass, which read runs from +runs+.
  def queue_cli_over(runs, status)
    look = Workspace::WorkQueueLook.new(run_store: runs, status: status, needs_me: Workspace::WorkflowNeedsMe.new(clock: clock),
      engine: engine, branch_check: Workspace::WorkQueueBranchCheck.new(git: checkout_git, guard: guard),
      daemon_running: ->(_workspace) { true }, default_stall: -> { 600 }, downtime: nil, clock: clock)
    advance = Workspace::WorkQueueAdvance.new(store_factory: store_for, run_store: runs, starters: starters.to_h, worktrees: instance_double(Workspace::WorkQueueWorktree), lock_holder: lock_holder, status: status,
      look: look, branch_of: ->(path) { checkout_git.head_name(path) }, clock: queue_clock)
    command = Workspace::Commands::WorkQueue.new(store_factory: store_for, history_factory: history_for, advance: advance, decisions: engine, run_store: runs,
      checkout: checkout, go: go, status_scope: instance_double(Workspace::StatusScope), agent_ensurer: ->(name:) { Workspace::Commands::EnsureAgent::Result.new(:running) },
      agent_running: ->(_workspace) { false }, clock: queue_clock, working_dir: elsewhere, output: gate, error_output: err,
      # A catalog that resolves nothing, so the add-time input check warns and every item queues as before.
      workflow_catalog: double("workflow_catalog").tap { |catalog| allow(catalog).to receive(:find).and_raise(Workspace::Error, "no definitions are wired here") },
      workflow_project: double("workflow_project", for_directory: nil))
    Workspace::CLI::WorkQueue.new(work_queue_command: command, common: Workspace::CLI::Common.new)
  end

  # Runs one `wq` command line for the workspace; returns what it printed and its exit status.
  def wq(*args)
    out.truncate(0)
    out.rewind
    invocation = Workspace::CLI::Invocation.new(output: gate, error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: args.include?("--json"), env: {})
    code = begin
      cli.call("wq", [*args, "--name", workspace], invocation)
      0
    rescue FakeSystemExit => e
      e.status
    end
    [out.string, code]
  end

  # The same line with --json: its document, after checking it exited 0 unless +exit+ says otherwise.
  def wq_json(*args, exit: 0)
    text, code = wq(*args, "--json")
    expect(code).to eq(exit), "wq #{args.join(" ")} exited #{code}: #{text}"
    JSON.parse(text)
  end

  def queue = wq_json("list").fetch("queues").first

  def run(id) = stored_run(store, id)

  def turn_ended(id)
    now[0] += 60
    engine.turn_ended(id, actor: "agent", pane: "%5")
  end

  def add_two
    first = wq_json("add", "workflow", "gated", "--prompt", "First task")
    second = wq_json("add", "workflow", "gated", "--input", "task=Second task")
    [first.dig("results", 0, "id"), second.dig("results", 0, "id")]
  end

  it "adds two items, reorders them, and runs each through its gate to history, by hand and in JSON" do
    first = wq_json("add", "workflow", "gated", "--prompt", "First task")
    expect(first).to include("action" => "work-queue add", "status" => "ok", "queue" => workspace)
    expect(first["results"]).to eq([{"workspace" => workspace, "outcome" => "added", "id" => "aaaa1111", "position" => 1, "kind" => "workflow"}])
    second = wq_json("add", "workflow", "gated", "--input", "task=Second task")
    expect(second.dig("results", 0)).to include("outcome" => "added", "id" => "bbbb2222", "position" => 2)

    text, code = wq("list")
    expect(code).to eq(0)
    expect(text).to include("aaaa1111", "bbbb2222")
    expect(queue).to include("workspace" => workspace, "state" => "off")
    expect(queue["items"].map { |item| item["id"] }).to eq(%w[aaaa1111 bbbb2222])
    expect(queue["items"].map { |item| item.values_at("position", "state", "what") }).to eq([[1, "queued", "gated First task"], [2, "queued", "gated"]])
    expect(wq_json("show", "bbbb2222")["item"]).to include("spec" => {"workflow" => "gated", "inputs" => {"task" => "Second task"}}, "position" => 2)

    moved = wq_json("move", "bbbb2222", "--top")
    expect(moved.dig("results", 0)).to include("outcome" => "moved", "id" => "bbbb2222", "position" => 1)
    expect(queue["items"].map { |item| item["id"] }).to eq(%w[bbbb2222 aaaa1111])

    expect(wq_json("enable").dig("results", 0, "outcome")).to eq("enabled")
    expect(queue["state"]).to eq("on")

    started = wq_json("advance")
    expect(started["status"]).to eq("ok")
    expect(started["results"]).to contain_exactly(include("outcome" => "started", "id" => "bbbb2222", "run_id" => "wr_1"))
    expect(run("wr_1")).to include("workspace" => workspace, "worktree" => worktree, "workflow" => "gated", "current" => "plan")
    expect(run("wr_1")["inputs"]).to include("task" => "Second task")
    expect(run("wr_1")["note"]).to match(/\AStarted by work-queue item bbbb2222 \(claim \h+\)\z/)
    active = wq_json("active")
    expect(active["item"]).to include("id" => "bbbb2222", "state" => "active", "run_id" => "wr_1", "position" => 1)
    expect(active["waiting_on"]).to include("run_id" => "wr_1", "step" => "plan")

    expect(turn_ended("wr_1")["reason"]).to include("code" => "waiting_you", "details" => include("kind" => "gate"))
    held = wq_json("advance")
    expect(held["results"]).to contain_exactly(include("outcome" => "held", "id" => "bbbb2222", "reason" => "gate", "run_id" => "wr_1"))
    expect(held.dig("results", 0, "next_actions")).to include(include("action" => "workflow approve", "args" => %w[wr_1 --step plan --attempt 1]))
    expect(queue["items"].first).to include("id" => "bbbb2222", "state" => "held")

    engine.approve("wr_1", actor: "person")
    expect(turn_ended("wr_1")["state"]).to eq("completed")

    passed = wq_json("advance")
    expect(passed["status"]).to eq("ok")
    expect(passed["results"].map { |row| row.values_at("outcome", "id", "run_id") }).to eq([["succeeded", "bbbb2222", "wr_1"], ["started", "aaaa1111", "wr_2"]])
    # The item queued with only --prompt gets it as the definition's task input.
    expect(run("wr_2")["inputs"]).to include("task" => "First task")
    expect(queue["items"].map { |item| item.values_at("id", "state") }).to eq([%w[aaaa1111 active]])

    expect(turn_ended("wr_2")["reason"]).to include("code" => "waiting_you", "details" => include("kind" => "gate"))
    engine.approve("wr_2", actor: "person")
    expect(turn_ended("wr_2")["state"]).to eq("completed")
    done = wq_json("advance")
    expect(done["results"].map { |row| row.values_at("outcome", "id", "reason") }).to eq([["succeeded", "aaaa1111", nil], ["unchanged", nil, "empty"]])

    text, code = wq("history", "list")
    expect(code).to eq(0)
    expect(text).to include("aaaa1111", "bbbb2222")
    entries = wq_json("history", "list").fetch("entries")
    expect(entries.map { |entry| entry.values_at("id", "outcome") }).to eq([%w[bbbb2222 succeeded], %w[aaaa1111 succeeded]])
    expect(entries.map { |entry| entry.dig("result", "run_id") }).to eq(%w[wr_1 wr_2])
    expect(queue["items"]).to be_empty
  end

  it "passes over a held item and runs it in its old place once it is released" do
    %w[First Second Third].each { |name| wq_json("add", "workflow", "gated", "--prompt", "#{name} task") }
    held = wq_json("hold", "aaaa1111")
    expect(held["results"]).to eq([{"workspace" => workspace, "outcome" => "on_hold", "id" => "aaaa1111", "position" => 1, "kind" => "workflow"}])
    expect(wq_json("hold", "aaaa1111").dig("results", 0, "outcome")).to eq("unchanged")
    first = queue["items"].first
    expect(first).to include("id" => "aaaa1111", "state" => "queued", "reason" => "on_hold", "on_hold" => include("at"))
    expect(wq("list").first).to include("on_hold")
    expect(wq_json("show", "aaaa1111").dig("next_actions", 0)).to include("action" => "work-queue release")
    expect(wq_json("status")["queues"].first).to include("queued" => 3, "on_hold" => 1)
    expect(wq("status").first).to include("3 queued (1 on hold)")

    wq_json("enable")
    expect(wq_json("advance").dig("results", 0)).to include("outcome" => "started", "id" => "bbbb2222", "run_id" => "wr_1")

    released = wq_json("release", "aaaa1111")
    expect(released.dig("results", 0)).to include("outcome" => "released", "id" => "aaaa1111", "position" => 1)
    expect(wq_json("release", "aaaa1111").dig("results", 0, "outcome")).to eq("unchanged")
    expect { wq("hold", "bbbb2222") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_active") }

    turn_ended("wr_1")
    engine.approve("wr_1", actor: "person")
    turn_ended("wr_1")
    passed = wq_json("advance")
    expect(passed["results"].map { |row| row.values_at("outcome", "id") }).to eq([%w[succeeded bbbb2222], %w[started aaaa1111]])
  end

  it "starts an edited workflow item with its new text and inputs, and refuses to edit a started one" do
    wq_json("add", "workflow", "gated", "--prompt", "Old task", "--input", "extra=1")
    edited = wq_json("edit", "aaaa1111", "--prompt", "New task", "--input", "extra=2", "--on-fail", "continue")
    expect(edited.dig("results", 0)).to include("outcome" => "edited", "id" => "aaaa1111", "position" => 1)
    expect(wq_json("edit", "aaaa1111", "--prompt", "New task").dig("results", 0, "outcome")).to eq("unchanged")
    expect(wq_json("show", "aaaa1111")["item"]).to include("on_fail" => "continue", "spec" => {"workflow" => "gated", "prompt" => "New task", "inputs" => {"extra" => "2"}})

    wq_json("enable")
    wq_json("advance")
    expect(run("wr_1")["inputs"]).to include("task" => "New task", "extra" => "2")

    expect(wq_json("show", "aaaa1111")["item"]["spec"]).to include("prompt" => "New task")
    expect { cli.call("wq", ["edit", "aaaa1111", "--prompt", "Too late", "--name", workspace], Workspace::CLI::Invocation.new(output: gate, error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: false, env: {})) }
      .to raise_error(Workspace::Error) { |e| expect(e.code).to eq("item_active") }
  end

  it "starts an edited go sentence added without --text with the new text, and refuses a single word" do
    allow(go).to receive(:in_place_checkout).and_return(true)
    allow(go).to receive(:call).and_return({"run" => {"id" => "wr_9"}, "decision" => {"route" => "workflow"}})
    wq_json("add", "go", "Fix the login page")
    wq_json("add", "go", "PROJ-7")
    expect(wq_json("edit", "aaaa1111", "--prompt", "Fix the signup page", "--input", "a=1").dig("results", 0, "outcome")).to eq("edited")
    expect { cli.call("wq", ["edit", "bbbb2222", "--prompt", "Another sentence", "--name", workspace], Workspace::CLI::Invocation.new(output: gate, error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: false, env: {})) }
      .to raise_error(Workspace::Error) { |e| expect([e.code, e.details[:reason]]).to eq(["item_not_editable", "ref"]) }

    wq_json("enable")
    expect(wq_json("advance").dig("results", 0)).to include("outcome" => "started", "id" => "aaaa1111", "run_id" => "wr_9")
    expect(go).to have_received(:call).with(hash_including(argument: "Fix the signup page", text: false, inputs: {"a" => "1"}))
  end

  it "pauses the queue when its running item is cancelled, and starts the next one after resume" do
    add_two
    wq_json("enable")
    expect(wq_json("advance").dig("results", 0)).to include("outcome" => "started", "id" => "aaaa1111", "run_id" => "wr_1")

    cancelled = wq_json("cancel")
    expect(cancelled.dig("results", 0)).to include("outcome" => "cancelled", "id" => "aaaa1111", "run_id" => "wr_1")
    expect(run("wr_1")["state"]).to eq("cancelled")
    expect(queue).to include("state" => "paused", "paused_reason" => "cancelled")
    expect(queue["items"].map { |item| item.values_at("id", "state") }).to eq([%w[bbbb2222 queued]])
    expect(wq_json("history", "show", "aaaa1111")["entry"]).to include("outcome" => "cancelled")

    refused = wq_json("advance")
    expect(refused["results"]).to contain_exactly(include("outcome" => "unchanged", "reason" => "paused"))
    expect(refused.dig("results", 0, "next_actions")).to include(include("action" => "work-queue resume"))

    wq_json("resume")
    expect(wq_json("advance").dig("results", 0)).to include("outcome" => "started", "id" => "bbbb2222", "run_id" => "wr_2")
  end

  it "holds and pauses on a failed check, finishes the item once workflow resume completes its run, and starts the next after wq resume" do
    wq_json("add", "workflow", "checked", "--prompt", "Checked task")
    wq_json("add", "workflow", "gated", "--prompt", "Next task")
    wq_json("enable")
    expect(wq_json("advance").dig("results", 0)).to include("outcome" => "started", "id" => "aaaa1111", "run_id" => "wr_1")

    check_results << {exit_code: 1, timed_out: false}
    expect(turn_ended("wr_1")["reason"]).to include("code" => "failed_check")
    held = wq_json("advance")
    expect(held["results"]).to contain_exactly(include("outcome" => "held", "id" => "aaaa1111", "reason" => "failed_check", "run_id" => "wr_1"))
    expect(held.dig("results", 0, "next_actions").map { |action| action["action"] }).to eq(["workflow resume", "workflow resume", "workflow cancel", "work-queue skip"])
    expect(queue).to include("state" => "paused", "paused_reason" => "failed_check")

    engine.resume("wr_1", actor: "person")
    expect(turn_ended("wr_1")["state"]).to eq("completed")

    finished = wq_json("advance")
    expect(finished["results"].map { |row| row.values_at("outcome", "id", "reason") }).to eq([["succeeded", "aaaa1111", nil], ["unchanged", nil, "paused"]])
    expect(wq_json("history", "list")["entries"].map { |entry| entry.values_at("id", "outcome") }).to eq([%w[aaaa1111 succeeded]])

    wq_json("resume")
    expect(queue["state"]).to eq("on")
    expect(wq_json("advance").dig("results", 0)).to include("outcome" => "started", "id" => "bbbb2222", "run_id" => "wr_2")
  end

  it "holds the item and pauses when its run stops on a check that fails the same way twice, with retries left" do
    definitions["retried"] = <<~YAML
      max_attempts: 20
      inputs:
        task: {description: What the run is about., required: true}
      steps:
        build:
          prompt: Build {{inputs.task}}.
        verify:
          prompt: Test {{inputs.task}}.
          status: {command: test, timeout: 5m}
    YAML
    allow(checker).to receive(:call) do |log:, **|
      FileUtils.mkdir_p(File.dirname(log))
      File.write(log, "1 failure\n")
      {exit_code: 1, timed_out: false}
    end
    wq_json("add", "workflow", "retried", "--prompt", "Retried task")
    wq_json("add", "workflow", "gated", "--prompt", "Next task")
    wq_json("enable")
    wq_json("advance")

    2.times { turn_ended("wr_1") }
    expect(run("wr_1")).to include("state" => "running", "current" => "build")
    2.times { turn_ended("wr_1") }
    expect(run("wr_1")["reason"]).to include("code" => "failed_check", "details" => include("repeated" => true))

    expect(wq_json("advance")["results"]).to contain_exactly(include("outcome" => "held", "id" => "aaaa1111", "reason" => "failed_check", "run_id" => "wr_1"))
    expect(queue).to include("state" => "paused", "paused_reason" => "failed_check")
    expect(queue["items"].map { |item| item.values_at("id", "state") }).to eq([%w[aaaa1111 held], %w[bbbb2222 queued]])
  end

  describe "a run that stops for a person" do
    # Puts a pane in the daemon's snapshot, in its state since now.
    def pane(state, id: "%5")
      panes.rows[id] = {"pane_id" => id, "kind" => "claude", "state" => state}
      panes.rows[id]["main_turn_over_since"] = now.first.iso8601 if state == "idle"
      panes.rows[id].merge!("waiting_since" => now.first.iso8601, "waiting_reason" => "waiting_permission", "waiting_message" => "Run rm?") if state == "waiting"
    end

    def ask
      asks << {"id" => "a1", "question" => "Which?", "asked_at" => now.first.iso8601, "status" => "open", "pane" => "%5"}
    end

    def start_one(workflow, mode)
      wq_json("add", "workflow", workflow, "--prompt", "First task", "--on-fail", mode)
      wq_json("add", "workflow", "gated", "--prompt", "Next task")
      wq_json("enable")
      expect(wq_json("advance").dig("results", 0)).to include("outcome" => "started", "id" => "aaaa1111", "run_id" => "wr_1")
      pane("working")
    end

    def artifact(name, run_id: "wr_1")
      path = File.join(worktree, ".workflow", run_id, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "done\n")
      File.utime(now.first, now.first, path)
    end

    # The main agent's turn in +id+ ends and its pane goes idle.
    def end_turn(id = "%5", run_id: "wr_1", **rest)
      now[0] += 60
      pane("idle", id: id)
      engine.turn_ended(run_id, actor: "agent", pane: id, **rest)
    end

    def advance_row = wq_json("advance")["results"].then { |rows| expect(rows.size).to(eq(1)) && rows.first }

    def current = queue["items"].first

    def expect_held(reason, id: "aaaa1111", run_id: "wr_1")
      expect(advance_row).to include("outcome" => "held", "id" => id, "reason" => reason, "run_id" => run_id)
      expect(current).to include("id" => id, "state" => "held", "reason" => reason)
    end

    def expect_held_and_paused(reason, **at)
      expect_held(reason, **at)
      expect(queue).to include("state" => "paused", "paused_reason" => reason)
    end

    def expect_active(id: "aaaa1111")
      expect(advance_row).to include("outcome" => "active", "id" => id, "reason" => nil)
      expect(current).to include("id" => id, "state" => "active", "reason" => nil)
      expect(queue["state"]).to eq("on")
    end

    %w[stop continue].each do |mode|
      context "with --on-fail #{mode}" do
        it "holds and pauses for review_rounds_spent" do
          start_one("reviewed", mode)
          artifact("plan.md")
          end_turn
          end_turn("%9")
          engine.resume("wr_1", actor: "person", from: "plan")
          artifact("plan.md")
          expect(end_turn["reason"]).to include("code" => "review_rounds_spent")

          expect_held_and_paused("review_rounds_spent")
        end

        it "holds and pauses for waiting_agent_input" do
          start_one("filed", mode)
          last_message[0] = "WORKFLOW_STATUS: needs_input — which database?"
          expect(end_turn(transcript_path: "/t.jsonl")["reason"]).to include("code" => "waiting_agent_input")

          expect_held_and_paused("waiting_agent_input")
          expect(run("wr_1")["state"]).to eq("waiting")
        end

        it "holds and pauses for turn_ended_incomplete once its 10 seconds are up, and not before" do
          start_one("filed", mode)
          expect(end_turn["reason"]).to include("code" => "turn_ended_incomplete")
          now[0] += 9
          expect_active

          now[0] += 1
          expect_held_and_paused("turn_ended_incomplete")
        end

        it "neither holds nor pauses for an incomplete turn that clears in time" do
          start_one("filed", mode)
          end_turn
          now[0] += 5
          expect_active

          pane("working")
          now[0] += 60
          expect_active

          artifact("build.md")
          expect(end_turn["state"]).to eq("completed")
          expect(wq_json("advance")["results"].map { |row| row["outcome"] }).to eq(%w[succeeded started])
        end

        it "holds at a gate and goes on once it is approved, with the queue never paused" do
          start_one("gated", mode)
          end_turn
          expect_held("gate")
          expect(queue["state"]).to eq("on")

          engine.approve("wr_1", actor: "person")
          pane("working")
          expect_active
        end

        it "holds a run a person paused without pausing the queue, and takes it back once it is unpaused" do
          start_one("filed", mode)
          engine.pause("wr_1", actor: "person")
          row = advance_row
          expect(row).to include("outcome" => "held", "reason" => "paused")
          expect(row["next_actions"].map { |action| action.values_at("action", "args") }).to eq([["workflow unpause", ["wr_1"]], ["workflow cancel", ["wr_1"]]])
          expect(current).to include("state" => "held", "reason" => "paused")
          expect(queue["state"]).to eq("on")

          engine.unpause("wr_1", actor: "person")
          expect_active
        end

        describe "in a group" do
          before do
            start_one("grouped", mode)
            pane("working", id: "%101")
          end

          it "holds at one step's gate while the other works, and goes on by the approve its row offers" do
            artifact("lint.md")
            end_turn
            expect(run("wr_1")["current"]).to eq("test")

            row = advance_row
            expect(row).to include("outcome" => "held", "reason" => "gate")
            expect(current).to include("state" => "held", "reason" => "gate", "detail" => {"step" => "lint"})
            expect(queue["state"]).to eq("on")
            shown = wq_json("active")["next_actions"].first
            expect(shown).to include("action" => "workflow approve", "args" => %w[wr_1 --step lint])
            offered = row["next_actions"].first
            expect(offered).to include("action" => "workflow approve", "args" => %w[wr_1 --step lint --attempt 1])

            engine.approve("wr_1", actor: "person", step: offered["args"][2], attempt: offered["args"][4].to_i)
            expect_active
            expect(current).not_to have_key("detail")

            artifact("test.md")
            expect(end_turn("%101")["state"]).to eq("completed")
            expect(wq_json("advance")["results"].map { |each| each["outcome"] }).to eq(%w[succeeded started])
            expect(queue["state"]).to eq("on")
          end

          %w[lint test].each do |cursor|
            it "holds and pauses for the other step's turn_ended_incomplete over the gate, with the cursor on #{cursor}" do
              artifact("lint.md")
              end_turn
              end_turn("%101")
              edit_run(store, "wr_1") { |run| run["current"] = cursor }
              now[0] += 10

              expect_held_and_paused("turn_ended_incomplete")
            end
          end
        end
      end
    end

    describe "because it gave up" do
      def give_up(mode = "continue")
        start_one("checked", mode)
        check_results << {exit_code: 1, timed_out: false}
        expect(end_turn["reason"]).to include("code" => "failed_check")
      end

      def commit(subject = "half done")
        allow(checkout_git).to receive_messages(rev_parse: "2" * 40, commits_since: [{"sha" => "2222222", "subject" => subject}])
      end

      def clean = allow(checkout_git).to(receive_messages(rev_parse: "1" * 40, commits_since: []))

      it "ends the run and the item as failed and starts the next item in one pass, when the checkout is untouched" do
        give_up
        attempts = -> { run("wr_1").dig("steps", "verify", "attempts").map { |attempt| attempt.except("reasons") } }
        before = attempts.call

        expect(wq_json("advance")["results"].map { |row| row.values_at("outcome", "id", "reason", "run_id") })
          .to eq([%w[failed aaaa1111 failed wr_1], ["started", "bbbb2222", nil, "wr_2"]])
        expect(run("wr_1")).to include("state" => "failed", "failure" => include("step" => "verify", "cause" => "check"))
        expect(attempts.call).to eq(before)
        expect(panes.bound["%5"]).to include(run_id: "wr_2")
        expect(queue["state"]).to eq("on")
        expect(wq_json("history", "show", "aaaa1111")["entry"]).to include("outcome" => "failed", "result" => include("run_id" => "wr_1", "error" => "verify failed: check"))
      end

      it "leaves the failed run to be read through status, attempts and trace, with its evidence" do
        give_up
        wq_json("advance")

        expect(status.run("wr_1")["runs"].first).to include("id" => "wr_1", "state" => "failed", "failure" => include("step" => "verify", "attempt" => 1, "cause" => "check"))
        out.truncate(0)
        out.rewind
        workflow_command.attempts(run: "wr_1", json: true)
        attempt = JSON.parse(out.string)["attempts"].first
        expect(attempt).to include("step" => "verify", "attempt" => 1, "outcome" => "failed")
        prompt = run("wr_1").dig("steps", "verify", "attempts", 0, "evidence").find { |each| each["kind"] == "prompt" }
        expect(File.read(File.join(state_dir, ".workflows", "evidence", "wr_1", prompt["name"]))).to include("Test First task.")
        out.truncate(0)
        out.rewind
        workflow_command.trace(run: "wr_1", json: true)
        expect(JSON.parse(out.string)["transitions"].last).to include("type" => "run_failed", "to" => "failed", "step" => "verify", "attempt" => 1, "cause" => "check", "actor" => "daemon")
      end

      it "holds and pauses naming the commits made, leaves the run waiting, and takes the item back once the run is resumed" do
        give_up
        commit

        row = advance_row
        expect(row).to include("outcome" => "held", "id" => "aaaa1111", "reason" => "failed_work_on_branch", "run_id" => "wr_1")
        expect(row["next_actions"].map { |action| [action["action"], *action["args"]] }).to eq([["workflow status", "wr_1"], ["work-queue skip", "aaaa1111", "--name", workspace]])
        expect(current).to include("state" => "held", "detail" => include("problem" => "commits", "commits" => [{"sha" => "2222222", "subject" => "half done"}]))
        expect(queue).to include("state" => "paused", "paused_reason" => "failed_work_on_branch")
        expect(run("wr_1")["state"]).to eq("waiting")

        engine.resume("wr_1", actor: "person")
        pane("working")
        expect(advance_row).to include("outcome" => "active", "id" => "aaaa1111")
        expect(current).to include("state" => "active", "reason" => nil)
        expect(current).not_to have_key("detail")
        expect(end_turn["state"]).to eq("completed")
        expect(wq_json("advance")["results"].map { |each| each["outcome"] }).to eq(%w[succeeded unchanged])
      end

      it "holds and pauses naming the branch when another is checked out with no commit" do
        give_up
        allow(checkout_git).to receive(:head_name).and_return("other")

        expect_held_and_paused("failed_work_on_branch")
        expect(current["detail"]).to include("problem" => "switched", "branch" => "other", "start_branch" => "feature/x")
        expect(run("wr_1")["state"]).to eq("waiting")
      end

      it "writes nothing on a second pass over an unchanged hold" do
        give_up
        commit
        expect_held_and_paused("failed_work_on_branch")
        before = store_for.call(workspace).snapshot

        expect_held_and_paused("failed_work_on_branch")
        expect(store_for.call(workspace).snapshot).to eq(before)
      end

      it "waits for the queue to be resumed once the checkout is clear, then goes on" do
        give_up
        commit
        expect_held_and_paused("failed_work_on_branch")
        clean
        expect(advance_row["next_actions"].map { |action| [action["action"], *action["args"]] })
          .to eq([["work-queue resume", "--name", workspace], ["workflow status", "wr_1"], ["work-queue skip", "aaaa1111", "--name", workspace]])
        expect(wq_json("active")["next_actions"].first).to include("action" => "work-queue resume", "args" => ["--name", workspace])
        expect(queue).to include("state" => "paused", "paused_reason" => "failed_work_on_branch")
        expect(current["detail"]).to eq("problem" => "cleared")
        expect(run("wr_1")["state"]).to eq("waiting")

        wq_json("resume")
        expect(wq_json("advance")["results"].map { |row| row["outcome"] }).to eq(%w[failed started])
        expect(run("wr_1")["state"]).to eq("failed")
      end

      it "stays held, starts nothing and does not pause again when the queue is resumed with the work still there" do
        give_up
        commit
        expect_held_and_paused("failed_work_on_branch")
        wq_json("resume")
        commit("more")

        expect_held("failed_work_on_branch")
        expect(current["detail"]["commits"]).to eq([{"sha" => "2222222", "subject" => "more"}])
        expect(queue["state"]).to eq("on")
        expect(store.going.map(&:id)).to eq(["wr_1"])
      end

      it "holds under the run's next stop when a resumed run stops for another reason" do
        give_up
        commit
        expect_held_and_paused("failed_work_on_branch")
        engine.resume("wr_1", actor: "person")
        last_message[0] = "WORKFLOW_STATUS: needs_input — which database?"
        end_turn(transcript_path: "/t.jsonl")

        expect_held("waiting_agent_input")
        expect(current).not_to have_key("detail")
      end

      {"off" => "disable", "paused for another reason" => "pause"}.each do |how, verb|
        it "ends the run and the item and starts nothing while the queue is #{how}" do
          give_up
          (verb == "pause") ? store_for.call(workspace).pause("person") : wq_json(verb)

          expect(wq_json("advance")["results"].map { |row| row["outcome"] }).to eq(%w[failed unchanged])
          expect(run("wr_1")["state"]).to eq("failed")
          expect(store.going).to be_empty
        end
      end

      it "holds and pauses as failed_check for a step whose workflow says on_fail: stop, and leaves the run to be resumed" do
        start_one("refusing", "continue")
        check_results << {exit_code: 1, timed_out: false}
        end_turn

        expect_held_and_paused("failed_check")
        expect(run("wr_1")["state"]).to eq("waiting")
        expect(engine.resume("wr_1", actor: "person")["state"]).to eq("running")
      end

      it "holds as failed_check under --on-fail stop, and looks at no checkout" do
        give_up("stop")

        expect_held_and_paused("failed_check")
        expect(run("wr_1")["state"]).to eq("waiting")
        %i[rev_parse status_entries commits_since].each { |read| expect(checkout_git).not_to have_received(read) }
      end

      {"a guard" => ["failed_check", {"cause" => "guard", "guard" => "head_moved"}], "a step's timeout" => ["failed_check", {"cause" => "timeout"}],
       "a spent budget" => ["budget_spent", {}], "the run's timeout" => ["run_timed_out", {}]}.each do |what, (code, details)|
        it "holds and pauses under its own name for a stop by #{what}" do
          give_up
          edit_run(store, "wr_1") { |run| run["reason"].merge!("code" => code, "details" => {"step" => "verify"}.merge(details)) }

          expect_held_and_paused(code)
          expect(run("wr_1")["state"]).to eq("waiting")
        end
      end
    end

    describe "with a question open from the run's pane for ten minutes" do
      before do
        start_one("filed", "stop")
        ask
        now[0] += 600
      end

      it "keeps the item active while nothing stops the run" do
        expect(status.run("wr_1")["runs"].first["current"]["reason"]["details"]).to include("kind" => "ask")
        expect_active
      end

      it "holds and pauses for turn_ended_incomplete only past its 10 seconds" do
        end_turn
        expect_active

        now[0] += 10
        expect_held_and_paused("turn_ended_incomplete")
      end

      it "keeps the item active for an incomplete turn whose agent works again" do
        end_turn
        now[0] += 60
        pane("working")

        expect_active
      end

      it "keeps the item active while background tasks hold the turn" do
        expect(end_turn(background: [{"id" => "t1", "type" => "shell"}])["reason"]).to include("code" => "turn_ended_background")
        now[0] += 60

        expect_active
      end

      it "holds and pauses for waiting_agent_input under that name" do
        last_message[0] = "WORKFLOW_STATUS: needs_input — which database?"
        end_turn(transcript_path: "/t.jsonl")

        expect_held_and_paused("waiting_agent_input")
      end

      %w[agent_gone turn_failed].each do |cause|
        it "holds and pauses for a recorded #{cause} stall as stalled" do
          pane("idle")
          expect(engine.note_stall("wr_1", actor: "sweep", step: "build", attempt: 1, cause: cause)).to eq(:recorded)

          expect_held_and_paused("stalled")
        end
      end
    end

    it "holds at a gate and goes on once it is approved, with a question open and the queue never paused" do
      start_one("gated", "continue")
      ask
      now[0] += 600
      end_turn
      expect_held("gate")
      expect(queue["state"]).to eq("on")

      engine.approve("wr_1", actor: "person")
      pane("working")
      expect_active
    end

    it "is not held by a question an earlier item's run left open in the same pane, nor does it hide a stop" do
      start_one("filed", "stop")
      wq_json("add", "workflow", "filed", "--prompt", "Third task", "--after-current")
      ask
      artifact("build.md")
      end_turn
      expect(wq_json("advance")["results"].map { |row| row.values_at("outcome", "id") }).to eq([%w[succeeded aaaa1111], %w[started cccc3333]])
      pane("working")
      expect_active(id: "cccc3333")

      end_turn(run_id: "wr_2")
      now[0] += 10
      expect_held_and_paused("turn_ended_incomplete", id: "cccc3333", run_id: "wr_2")
    end

    it "keeps a hold and a resumed queue through a pass the daemon does not answer" do
      start_one("filed", "stop")
      pane("waiting")
      now[0] += 10
      expect_held_and_paused("waiting_you")
      wq_json("resume")

      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::Error.new("down", code: "connection_failed"))
      expect_held("waiting_you")
      expect(queue["state"]).to eq("on")

      allow(snapshot_client).to receive(:fetch) { {"panes" => panes.rows.values} }
      expect_held("waiting_you")
      expect(queue["state"]).to eq("on")

      pane("working")
      expect_active
    end
  end

  describe "a queue with limits" do
    let(:usages) { [] }
    let(:attempt_record) { UsageAttemptRecord.new(usages: usages, guard: guard, clock: clock, evidence: evidence) }
    let(:event_file) { File.join(state_dir, "events.jsonl") }
    let(:event_log) { Workspace::EventLog.new(config: instance_double(Workspace::Config, event_log_file: event_file), clock: queue_clock, error_output: err) }
    let(:store_for) do
      ids = item_ids
      lambda do |name|
        Workspace::WorkQueueStore.new(path: File.join(state_dir, name, "work-queue.json"), history: history_for.call(name), clock: queue_clock,
          id_generator: -> { ids.shift }, workspace: name, event_log: event_log)
      end
    end

    # The CLI in use: the shared one until {#restart_daemon} builds another.
    def cli = @restarted || super

    # New run store, queue store, pass and command objects, which know only what the files say.
    def restart_daemon
      runs = Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: clock)
      @restarted = queue_cli_over(runs, status_over(runs))
    end

    def add_items(count)
      count.times { |n| wq_json("add", "workflow", "checked", "--prompt", "Task #{n + 1}") }
    end

    def advance_rows = wq_json("advance")["results"]

    def outcomes(rows) = rows.map { |row| row.values_at("outcome", "id", "reason") }

    def finish(run_id) = expect(turn_ended(run_id)["state"]).to(eq("completed"))

    def queue_file = JSON.parse(File.read(File.join(state_dir, workspace, "work-queue.json")))

    def counted = queue_file.dig("limits", "runs").map { |entry| entry["run_id"] }

    def waiting_items = queue["items"].map { |item| item.values_at("id", "state") }

    def finished = wq_json("history", "list")["entries"].map { |entry| entry.values_at("id", "outcome") }

    def tokens(count) = {"input_tokens" => count - 10, "output_tokens" => 10, "cache_read_input_tokens" => 50_000}

    def pause_events
      File.readlines(event_file).map { |line| JSON.parse(line) }.select { |event| event["type"] == "work_queue_paused" }
    end

    # Every `work-queue enable` action anywhere in the --json documents of `status` and `advance`, by verb.
    def offered_enables
      %w[status advance].to_h { |verb| [verb, enables_in(wq_json(verb))] }
    end

    def enables_in(value)
      case value
      when Array then value.flat_map { |each| enables_in(each) }
      when Hash then ((value["action"] == "work-queue enable") ? [value] : []) + enables_in(value.values)
      else []
      end
    end

    it "starts two items with --max-runs 2, then pauses with the third still queued until a new limit is given" do
      add_items(3)
      wq_json("enable", "--max-runs", "2")
      expect(outcomes(advance_rows)).to eq([["started", "aaaa1111", nil]])
      finish("wr_1")
      expect(outcomes(advance_rows)).to eq([["succeeded", "aaaa1111", nil], ["started", "bbbb2222", nil]])
      expect(outcomes(advance_rows)).to eq([["active", "bbbb2222", nil]])
      expect(queue["state"]).to eq("on")
      finish("wr_2")

      rows = advance_rows
      expect(outcomes(rows)).to eq([["succeeded", "bbbb2222", nil], ["unchanged", nil, "queue_limit_reached"]])
      expect(rows.last["limits"]).to include("runs" => {"used" => 2, "allowed" => 2}, "reached" => true)
      expect(queue).to include("state" => "paused", "paused_reason" => "queue_limit_reached")
      expect(waiting_items).to eq([%w[cccc3333 queued]])
      expect(finished).to eq([%w[aaaa1111 succeeded], %w[bbbb2222 succeeded]])
      expect(store.going).to be_empty

      before = queue_file
      expect { wq("resume") }.to raise_error(Workspace::Error, /--max-runs N/) { |e| expect(e.code).to eq("queue_limit_reached") }
      expect(outcomes(advance_rows)).to eq([["unchanged", nil, "queue_limit_reached"]])
      expect(queue_file).to eq(before)

      wq_json("enable", "--max-runs", "1")
      expect(outcomes(advance_rows)).to eq([["started", "cccc3333", nil]])
    end

    describe "with --max-tokens 1000" do
      before do
        add_items(3)
        wq_json("enable", "--max-tokens", "1000")
        advance_rows
      end

      it "pauses before the next start once the stored total reaches the limit" do
        usages.push(tokens(600), tokens(400))
        finish("wr_1")
        expect(outcomes(advance_rows).last).to eq(["started", "bbbb2222", nil])
        finish("wr_2")

        rows = advance_rows
        expect(outcomes(rows)).to eq([["succeeded", "bbbb2222", nil], ["unchanged", nil, "queue_limit_reached"]])
        expect(rows.last["limits"]).to include("tokens" => {"used" => 1000, "allowed" => 1000, "uncounted" => 0}, "reached" => true)
        expect(queue).to include("state" => "paused", "paused_reason" => "queue_limit_reached")
        expect(waiting_items).to eq([%w[cccc3333 queued]])
      end

      it "starts the next item while the stored total is one token below the limit" do
        usages.push(tokens(600), tokens(399))
        finish("wr_1")
        advance_rows
        finish("wr_2")

        expect(outcomes(advance_rows)).to eq([["succeeded", "bbbb2222", nil], ["started", "cccc3333", nil]])
        expect(queue["state"]).to eq("on")
      end

      it "shows how many attempts recorded no tokens beside the total" do
        usages.push(nil, tokens(1000))
        finish("wr_1")
        expect(outcomes(advance_rows).last).to eq(["started", "bbbb2222", nil])
        finish("wr_2")

        expect(advance_rows.last["limits"]["tokens"]).to eq("used" => 1000, "allowed" => 1000, "uncounted" => 1)
        expect(wq("advance").first).to include("at least 1000 of 1000 tokens (1 attempt with no recorded tokens)")
      end
    end

    it "keeps the count of runs and tokens over a daemon restart" do
      usages.push(tokens(600), tokens(300))
      add_items(3)
      wq_json("enable", "--max-runs", "2", "--max-tokens", "5000")
      advance_rows
      finish("wr_1")
      advance_rows
      restart_daemon
      expect(counted).to eq(%w[wr_1 wr_2])
      finish("wr_2")

      rows = advance_rows
      expect(outcomes(rows)).to eq([["succeeded", "bbbb2222", nil], ["unchanged", nil, "queue_limit_reached"]])
      expect(rows.last["limits"]).to include("runs" => {"used" => 2, "allowed" => 2}, "tokens" => {"used" => 900, "allowed" => 5000, "uncounted" => 0})
      restart_daemon
      expect(outcomes(advance_rows)).to eq([["unchanged", nil, "queue_limit_reached"]])
      expect(waiting_items).to eq([%w[cccc3333 queued]])
    end

    it "records a limit pause as the event a failure pause records, plus detail, after a daemon restart" do
      add_items(2)
      wq_json("enable", "--max-runs", "1")
      advance_rows
      check_results << {exit_code: 1, timed_out: false}
      expect(turn_ended("wr_1")["reason"]).to include("code" => "failed_check")
      expect(outcomes(advance_rows)).to eq([%w[held aaaa1111 failed_check]])
      engine.resume("wr_1", actor: "person")
      finish("wr_1")
      wq_json("resume")
      restart_daemon
      limited = advance_rows.last
      expect(limited["reason"]).to eq("queue_limit_reached")
      advance_rows

      expect(pause_events.size).to eq(2)
      failure, limit = pause_events
      expect(failure["data"]).to include("reason" => "failed_check", "id" => "aaaa1111")
      expect(limit.keys).to eq(failure.keys)
      expect(limit.values_at("type", "project")).to eq(failure.values_at("type", "project"))
      expect(limit["data"].keys).to match_array(failure["data"].keys + ["detail"])
      expect(limit["data"]).to eq("reason" => "queue_limit_reached", "id" => nil, "workspace" => failure["data"]["workspace"], "detail" => limited["limits"])
    end

    it "runs every item and stores no limits when enabled without any" do
      add_items(3)
      files = []
      note = -> { files << queue_file }
      wq_json("enable")
      note.call
      %w[wr_1 wr_2 wr_3].each do |run_id|
        expect(advance_rows.last).to include("outcome" => "started", "run_id" => run_id)
        note.call
        finish(run_id)
      end
      expect(outcomes(advance_rows)).to eq([["succeeded", "cccc3333", nil], ["unchanged", nil, "empty"]])
      note.call

      expect(files).to all(satisfy("have no limits key") { |file| !file.key?("limits") })
      expect(finished).to eq([%w[aaaa1111 succeeded], %w[bbbb2222 succeeded], %w[cccc3333 succeeded]])
      expect(pause_events).to be_empty
    end

    it "keeps its limits and count when enabled again without flags while it is on" do
      add_items(3)
      wq_json("enable", "--max-runs", "2")
      advance_rows
      finish("wr_1")
      advance_rows
      before = queue_file

      now[0] += 60
      expect(wq_json("enable").dig("results", 0)).to include("outcome" => "unchanged", "limits" => include("runs" => {"used" => 2, "allowed" => 2}))
      expect(queue_file).to eq(before)
      finish("wr_2")
      expect(outcomes(advance_rows).last).to eq(["unchanged", nil, "queue_limit_reached"])

      expect(wq_json("enable").dig("results", 0, "outcome")).to eq("unchanged")
      expect(outcomes(advance_rows)).to eq([["unchanged", nil, "queue_limit_reached"]])
      expect(waiting_items).to eq([%w[cccc3333 queued]])
    end

    it "has no limits after disable and then enable without flags, and runs every item" do
      add_items(3)
      wq_json("enable", "--max-runs", "1")
      advance_rows
      finish("wr_1")
      expect(outcomes(advance_rows).last).to eq(["unchanged", nil, "queue_limit_reached"])

      wq_json("disable")
      expect(wq_json("enable").dig("results", 0)).to include("outcome" => "enabled", "limits_removed" => {"max_runs" => 1, "max_tokens" => nil})
      expect(queue_file).not_to have_key("limits")
      expect(outcomes(advance_rows)).to eq([["started", "bbbb2222", nil]])
      finish("wr_2")
      expect(outcomes(advance_rows).last).to eq(["started", "cccc3333", nil])
      finish("wr_3")
      expect(outcomes(advance_rows)).to eq([["succeeded", "cccc3333", nil], ["unchanged", nil, "empty"]])
    end

    it "asks for a number in every enable it offers while it has limits, on or off, below its limit or at it" do
      add_items(2)
      plain = offered_enables
      expect(plain.values).to all(contain_exactly(include("needs" => [])))
      wq_json("enable", "--max-runs", "1", "--max-tokens", "1000")
      wq_json("disable")
      off = offered_enables
      wq_json("enable", "--max-runs", "1", "--max-tokens", "1000")
      on = offered_enables
      finish("wr_1")
      advance_rows
      at_limit = offered_enables
      wq_json("disable")
      off_at_limit = offered_enables

      expect(on.values).to all(be_empty)
      [off, at_limit, off_at_limit].flat_map(&:values).each do |actions|
        expect(actions.map { |action| action["needs"].map { |need| need["flag"] } }).to eq([%w[--max-runs --max-tokens]])
      end
    end
  end
end
