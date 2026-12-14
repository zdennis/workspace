# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

# Which run's task list `work-queue add --from-run` takes, over what a real engine, run store and evidence directory
# store as a run loops, waits, is resumed and is cancelled. The panes, guard, check and composer are fakes, so nothing
# starts a process.
RSpec.describe Workspace::WorkQueueTaskListSource, "over runs of a real engine" do
  around do |example|
    Dir.mktmpdir("wq-list-runs") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  after { EventKeysCheck.verify!(runs_dir, archive_dir) }

  let(:worktree) { File.join(@dir, "app") }
  let(:state_dir) { File.join(@dir, "state") }
  let(:runs_dir) { File.join(state_dir, ".workflows", "runs") }
  let(:archive_dir) { File.join(state_dir, ".workflows", "archive") }
  let(:now) { [Time.utc(2026, 11, 20, 12, 0, 0)] }
  let(:clock) { -> { now.first } }
  let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: clock, id_generator: -> { "wr_1" }) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "app", dir: File.join(state_dir, "locks", "ns")}) }
  let(:resources) { Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: RunFileLiveness.new(runs_dir), wall_clock: -> { now.first.to_i }) }
  let(:check_results) { [] }
  let(:checker) { ->(**) { check_results.shift || {exit_code: 0, timed_out: false} } }
  let(:git) { FakeGit.new(worktree_branch: "feature/x") }
  let(:guard) { instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}, "unread" => []}, head: "1" * 40, check: nil, config_change: nil, operation_state: :none) }
  let(:evidence) { Workspace::WorkflowEvidence.new(dir: File.join(state_dir, ".workflows", "evidence"), clock: clock) }
  let(:engine) do
    Workspace.build_workflow_engine(store: store, resources: resources, composer: FakeStepComposer.new, panes: FakeWorkflowPanes.new, checker: checker,
      commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "bin/test", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")), git: git, guard: guard,
      attempt_record: Workspace::WorkflowAttemptRecord.new(guard: guard, clock: clock, evidence: evidence), excludes: Workspace::GitExclude.new(git: git),
      gate_note: Workspace::WorkflowGateNote.new(notes: instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")})), clock: clock)
  end
  let(:rpiv) { Workspace::WorkflowDefinition.parse("inputs:\n  task: {required: true}\nsteps:\n  build:\n    prompt: B\n", id: "rpiv", source: "global", path: nil) }
  subject(:source) do
    described_class.new(catalog: instance_double(Workspace::WorkflowCatalog, find: rpiv), workflow_project: instance_double(Workspace::WorkflowProject, for_directory: nil),
      run_store: store, evidence: evidence)
  end

  before { FileUtils.mkdir_p(worktree) }

  # research, split (writes the list), judge (a check that can fail the list), ship.
  def start(split: "", judge: "", ship: "", on_fail: "{goto: research, max: 1}")
    definition = Workspace::WorkflowDefinition.parse(<<~YAML, id: "deliver", source: "global", path: "/defs/deliver.yml")
      steps:
        research:
          prompt: Research.
        split:
          prompt: Split.
          produces: [tasks.json]
          #{split}
        judge:
          prompt: Judge.
          status: {command: test, timeout: 5m}
          on_fail: #{on_fail}
          #{judge}
        ship:
          prompt: Ship.
          #{ship}
    YAML
    engine.start(actor: "person", definition: definition, workspace: "app", worktree: worktree, inputs: {}, pane: "%5")
  end

  def list_path = File.join(worktree, ".workflow", "wr_1", "tasks.json")

  def write_list(id = "export-csv")
    FileUtils.mkdir_p(File.dirname(list_path))
    File.write(list_path, JSON.generate("schema_version" => 1, "id" => id, "workflow" => "rpiv", "tasks" => [{"id" => "T1", "text" => "Add it"}]))
    File.utime(now.first, now.first, list_path)
  end

  def end_turn
    now[0] += 60
    engine.turn_ended("wr_1", actor: "agent", pane: "%5")
  end

  def to_judge
    end_turn
    write_list
    expect(end_turn).to include("current" => "judge", "state" => "running")
  end

  def fail_check
    check_results << {exit_code: 1, timed_out: false}
    end_turn
  end

  def take = source.from_run("wr_1", checkout: worktree)

  def refusal
    take
    raise "the list was not refused"
  rescue Workspace::Error => e
    expect(e.code).to eq("task_list_unavailable")
    e.details
  end

  it "refuses a list the judge failed once research runs again, and takes the new one after split and judge pass" do
    start
    to_judge
    expect(fail_check).to include("current" => "research", "state" => "running")
    expect(refusal).to include("reason" => "run_not_past_step", "step" => "split")

    end_turn
    write_list("export-json")
    end_turn
    expect(end_turn["current"]).to eq("ship")
    list, warnings = take
    expect(list.id).to eq("export-json")
    expect(list.tasks.first.source).to include("run_id" => "wr_1", "step" => "split", "attempt" => 2)
    expect(warnings.map { |each| each["code"] }).to eq(["run_not_completed"])

    expect(end_turn["state"]).to eq("completed")
    expect(take.last).to eq([])
  end

  it "refuses the list while the judge's retry waits out its backoff" do
    start(on_fail: "{goto: research, max: 1, backoff: 2m}")
    to_judge
    expect(fail_check["reason"]).to include("code" => "retry_backoff")
    expect(refusal).to include("reason" => "later_step_failed")
  end

  it "refuses the list when the judge has no loops left, and after the run is cancelled there" do
    start
    to_judge
    fail_check
    to_judge
    expect(fail_check).to include("state" => "waiting", "current" => "judge", "reason" => include("code" => "failed_check"))
    expect(refusal).to include("reason" => "later_step_failed")

    engine.cancel("wr_1", actor: "person")
    expect(stored_run(store, "wr_1")["state"]).to eq("cancelled")
    expect(refusal).to include("reason" => "later_step_failed")
  end

  describe "a judge that failed the list for good and is resumed" do
    before do
      start(on_fail: "stop")
      to_judge
      expect(fail_check).to include("state" => "waiting", "current" => "judge")
      now[0] += 60
    end

    def judge = stored_run(store, "wr_1")["steps"]["judge"]

    def outcomes = judge["attempts"].map { |each| each["outcome"] }

    it "can take the list while it runs, and is refused once it is cancelled with no new answer" do
      expect(engine.resume("wr_1", actor: "person")).to include("state" => "running", "current" => "judge")
      list, warnings = take
      expect(list.id).to eq("export-csv")
      expect(warnings.map { |each| each["code"] }).to eq(["run_not_completed"])

      now[0] += 60
      engine.cancel("wr_1", actor: "person")
      expect(outcomes).to eq(%w[failed cancelled])
      expect(refusal).to include("reason" => "later_step_failed")
    end

    it "is refused when the checkout is gone so it can't start, and after that run is cancelled" do
      FileUtils.rm_rf(worktree)
      expect(engine.resume("wr_1", actor: "person")["state"]).to eq("waiting")
      expect(judge["state"]).to eq("waiting")
      expect(outcomes).to eq(["failed"])
      expect(refusal).to include("reason" => "later_step_failed")

      engine.cancel("wr_1", actor: "person")
      expect(outcomes).to eq(["failed"])
      expect(refusal).to include("reason" => "later_step_failed")
    end

    it "is taken with a warning once a person resumes the run from the step after it" do
      engine.resume("wr_1", actor: "person", from: "ship")
      expect(take.last.map { |each| each["code"] }).to eq(%w[run_not_completed failed_step_passed_over])
    end
  end

  it "refuses a list whose later step was rejected at its gate, once the new try is cancelled" do
    start(judge: "gate: approve")
    to_judge
    expect(end_turn["reason"]).to include("code" => "waiting_you")
    now[0] += 60
    expect(engine.reject("wr_1", actor: "person", step: "judge", note: "No.")).to include("state" => "running", "current" => "judge")
    expect(take.last.map { |each| each["code"] }).to eq(["run_not_completed"])

    now[0] += 60
    engine.cancel("wr_1", actor: "person")
    expect(refusal).to include("reason" => "later_step_failed")
  end

  describe "a run sent back to a step still after the list's, by a step further on" do
    def expect_taken_then_refused
      expect(stored_run(store, "wr_1")).to include("state" => "running", "current" => "judge")
      expect(take.last).to match([include("code" => "run_not_completed", "turned_down_by" => ["ship"])])
      now[0] += 60
      engine.cancel("wr_1", actor: "person")
      expect(refusal).to include("reason" => "later_step_failed")
    end

    it "takes the list while judge runs again and refuses it once cancelled, after ship failed for good" do
      start(ship: "status: bin/ship\n    on_fail: stop")
      to_judge
      expect(end_turn["current"]).to eq("ship")
      expect(fail_check).to include("state" => "waiting", "current" => "ship")
      now[0] += 60
      engine.resume("wr_1", actor: "person", from: "judge")
      expect_taken_then_refused
    end

    it "does the same after ship's gate was rejected back to judge" do
      start(ship: "gate: approve")
      to_judge
      end_turn
      expect(end_turn["reason"]).to include("code" => "waiting_you")
      now[0] += 60
      engine.reject("wr_1", actor: "person", step: "ship", to: "judge", note: "No.")
      expect_taken_then_refused
    end
  end

  it "refuses a list whose later gate sent the run back to split, and takes the new one split writes" do
    now[0] += 0.299
    start(judge: "gate: approve")
    to_judge
    end_turn
    now[0] += 60
    engine.reject("wr_1", actor: "person", step: "judge", to: "split", note: "Split it finer.")
    expect(refusal).to include("reason" => "step_not_passed")

    write_list("finer")
    expect(end_turn).to include("current" => "judge", "state" => "running")
    expect(take.first.id).to eq("finer")
    now[0] += 60
    engine.cancel("wr_1", actor: "person")
    list, warnings = take
    expect(list.id).to eq("finer")
    expect(warnings).to match([include("code" => "run_not_completed", "state" => "cancelled")])
    expect(warnings.first).not_to have_key("turned_down_by")
  end

  it "warns when the run completed past a rejected gate whose record a later try dropped" do
    start(judge: "gate: approve")
    to_judge
    end_turn
    now[0] += 60
    engine.reject("wr_1", actor: "person", step: "judge", note: "No.")
    now[0] += 60
    engine.resume("wr_1", actor: "person", from: "judge")
    judge = stored_run(store, "wr_1")["steps"]["judge"]
    expect(judge["attempts"].size).to eq(3)
    expect(judge).not_to have_key("gate")

    now[0] += 60
    engine.resume("wr_1", actor: "person", from: "ship")
    expect(end_turn["state"]).to eq("completed")
    expect(take.last).to match([include("code" => "gate_passed_over", "gated_steps" => ["judge"])])
  end

  it "warns when the run completed past a step that was still running" do
    start
    to_judge
    now[0] += 60
    engine.resume("wr_1", actor: "person", from: "ship")
    expect(end_turn["state"]).to eq("completed")
    expect(take.last).to match([include("code" => "unanswered_step_passed_over", "unanswered_steps" => ["judge"])])
  end

  it "warns about a later gate left waiting by a resume from the step after it" do
    start(judge: "gate: approve")
    to_judge
    end_turn
    now[0] += 60
    engine.resume("wr_1", actor: "person", from: "ship")
    expect(take.last).to match([include("code" => "run_not_completed"), include("code" => "gate_passed_over", "gated_steps" => ["judge"])])
  end

  it "refuses the list after a resume from research, and after a resume that then skips split" do
    start
    to_judge
    now[0] += 60
    engine.resume("wr_1", actor: "person", from: "research")
    expect(refusal).to include("reason" => "run_not_past_step")

    now[0] += 60
    engine.resume("wr_1", actor: "person", from: "judge")
    expect(stored_run(store, "wr_1")["current"]).to eq("judge")
    expect(refusal).to include("reason" => "earlier_step_ran_again")
  end

  it "refuses a list whose guard stop a person accepted after it was corrected" do
    start(split: "guard: unchanged")
    end_turn
    write_list("first")
    allow(guard).to receive(:check).and_return({"code" => "head_moved", "base_sha" => "0" * 40, "head" => "2" * 40})
    expect(end_turn["reason"]).to include("code" => "failed_check")
    write_list("corrected")
    allow(guard).to receive(:check).and_return(nil)
    run = engine.resume("wr_1", actor: "person", accept_guard: true, note: "Fine.")

    expect(run["current"]).to eq("judge")
    expect(refusal).to include("reason" => "attempt_overridden")
  end

  it "refuses a list edited at its gate, and takes the copy once the checkout is gone" do
    start(split: "gate: approve")
    end_turn
    write_list("as-written")
    end_turn
    expect(refusal).to eq("run_id" => "wr_1", "step" => "split", "reason" => "gate_waiting")

    write_list("edited")
    engine.approve("wr_1", actor: "person", step: "split")
    details = refusal
    expect(details).to include("reason" => "checkout_differs", "file" => list_path)
    expect(JSON.parse(File.read(details["copy"]))["id"]).to eq("as-written")

    FileUtils.rm_rf(worktree)
    expect(take.first.id).to eq("as-written")
  end

  it "gives the step after split the list of its own run, with the warning" do
    start
    to_judge
    list, warnings = take
    expect(list.id).to eq("export-csv")
    expect(warnings).to match([include("code" => "run_not_completed", "run_id" => "wr_1", "step" => "split", "state" => "running")])
  end
end
