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
  let(:engine) do
    Workspace.build_workflow_engine(store: store, resources: resources, composer: FakeStepComposer.new, panes: panes, checker: checker,
      commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "bin/test", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")), git: git,
      guard: guard, attempt_record: Workspace::WorkflowAttemptRecord.new(guard: guard, clock: clock, evidence: evidence), excludes: Workspace::GitExclude.new(git: git), gate_note: gate_note, env_stopper: ->(**) {},
      workspace_known: ->(_name) { false }, event_log: instance_double(Workspace::EventLog, record: nil),
      task_store: instance_double(Workspace::TaskStore, active_for: {"id" => "t1"}), transcript: transcript, review_round: review_round,
      review_tally: RecordingReviewTally.new(outcome: :rejected, reviews: [{"reviewer" => "skeptic", "verdict" => "rejected"}]), clock: clock)
  end

  let(:definitions) do
    {
      "gated" => <<~YAML,
        inputs:
          task: {description: What the run is about., required: true}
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
    end.new
  end

  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:gate) { Workspace::OutputGate.new(out) }
  let(:snapshot_client) { instance_double(Workspace::AgentSnapshotClient) }
  let(:asks) { [] }
  let(:ask_store) { instance_double(Workspace::AskStore) }
  let(:status) do
    Workspace::WorkflowStatus.new(store: store, panes: panes, snapshot_client: snapshot_client, ask_store_for: ->(_workspace) { ask_store },
      gate_note: gate_note, clock: clock)
  end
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
  let(:look) do
    Workspace::WorkQueueLook.new(run_store: store, status: status, needs_me: Workspace::WorkflowNeedsMe.new(clock: clock),
      engine: engine, branch_check: Workspace::WorkQueueBranchCheck.new(git: checkout_git, guard: guard),
      daemon_running: ->(_workspace) { true }, default_stall: -> { 600 }, downtime: nil, clock: clock)
  end
  let(:advance) do
    Workspace::WorkQueueAdvance.new(store_factory: store_for, run_store: store, starters: starters.to_h, lock_holder: lock_holder, status: status,
      look: look, branch_of: ->(path) { checkout_git.head_name(path) }, clock: queue_clock)
  end
  let(:project_config) { instance_double(Workspace::ProjectConfig) }
  let(:checkout) do
    Workspace::WorkspaceCheckout.new(git: git, project_config: project_config, project_detector: instance_double(Workspace::ProjectDetector, detect: nil))
  end
  let(:queue_command) do
    Workspace::Commands::WorkQueue.new(store_factory: store_for, history_factory: history_for, advance: advance, decisions: engine, run_store: store,
      checkout: checkout, go: go, status_scope: instance_double(Workspace::StatusScope), agent_ensurer: ->(name:) { Workspace::Commands::EnsureAgent::Result.new(:running) },
      agent_running: ->(_workspace) { false }, clock: queue_clock, working_dir: elsewhere, output: gate, error_output: err)
  end
  let(:cli) { Workspace::CLI::WorkQueue.new(work_queue_command: queue_command, common: Workspace::CLI::Common.new) }

  before do
    FileUtils.mkdir_p([File.join(worktree, ".git"), elsewhere, notes_dir, state_dir])
    allow(project_config).to receive(:project_root_for).with(workspace).and_return(worktree)
    allow(snapshot_client).to receive(:fetch) { {"panes" => panes.rows.values} }
    allow(ask_store).to receive(:list).with(open_only: true) { asks }
    allow(transcript).to receive(:last_assistant_message) { {"text" => last_message.first} }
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
end
