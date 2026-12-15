require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

# A step's `before:` checks through a real engine over fake panes and a scripted checker: a failing check types
# nothing, spends no attempt and stops the run on failed_check, a resume runs it again, a restart does not, and a
# `before_failed` route loops.
RSpec.describe "a workflow step with before: checks" do
  around do |example|
    Dir.mktmpdir("wf-before") do |dir|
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
  let(:ids) { %w[wr_1 wr_2] }
  let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }, id_generator: -> { ids.shift }) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace) }
  let(:resources) { Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: RunFileLiveness.new(runs_dir), wall_clock: -> { now.first.to_i }) }
  let(:panes) { FakeWorkflowPanes.new }
  # The exit code each run of `bin/ready` answers, in order; 0 once they run out. Every other program passes.
  let(:ready_codes) { [] }
  let(:ready_runs) { [] }
  let(:checker) do
    lambda do |argv: nil, log: nil, timeout: nil, **|
      next {exit_code: 0, timed_out: false} unless argv&.first == "bin/ready"
      ready_runs << {argv: argv, log: log, timeout: timeout}
      {exit_code: ready_codes.empty? ? 0 : ready_codes.shift, timed_out: false}
    end
  end
  let(:git) do
    Class.new do
      def worktree_branch(_path) = "feature/x"

      def common_dir_from_files(_path) = nil
    end.new
  end
  let(:notes) { instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@dir, "notes")}) }
  let(:engine) do
    Workspace.build_workflow_engine(store: store, resources: resources, composer: FakeStepComposer.new, panes: panes, checker: checker,
      commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "true", lint: nil}),
      lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")), git: git,
      guard: instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40),
      excludes: Workspace::GitExclude.new(git: git), gate_note: Workspace::WorkflowGateNote.new(notes: notes), env_stopper: ->(**) {},
      workspace_known: ->(_name) { false }, event_log: instance_double(Workspace::EventLog, record: nil),
      task_store: instance_double(Workspace::TaskStore, active_for: {"id" => "t1"}), exec_program: Class.new { def self.problem(*, **) = nil },
      clock: -> { now.first })
  end

  before do
    FileUtils.mkdir_p(worktree)
    allow(lock_namespace).to receive(:resolve).and_return(key: "ns", display: "app", dir: lock_dir)
  end

  def flow(verify = "")
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
      max_attempts: 10
      steps:
        build:
          prompt: Build it.
          context: continue
        verify:
          prompt: Verify it.
          context: continue
          before:
            - exec: "bin/ready {{run}}"
              timeout: 30s
      #{verify}
    YAML
  end

  def begin_run(definition)
    engine.start(actor: "person", definition: definition, workspace: "app.worktree-x", worktree: worktree, inputs: {}, pane: "%5")
  end

  def end_turn = engine.turn_ended("wr_1", actor: "agent", pane: "%5")

  def events = File.readlines(store.events_path("wr_1")).map { |line| JSON.parse(line) }

  def typed(type) = events.select { |each| each["type"] == type }

  def run_file = stored_run(store, "wr_1")

  def kicked_steps = panes.kicks.map { |kick| kick[:text][%r{steps/(\w+)\.\d+\.prompt\.md}, 1] }

  context "when the check fails" do
    let(:ready_codes) { [4] }

    it "types nothing, spends no attempt and stops the run on failed_check with code before_failed and cause before" do
      begin_run(flow)
      end_turn

      expect(ready_runs.map { |each| each.slice(:argv, :timeout) }).to eq([{argv: ["bin/ready", "wr_1"], timeout: 30}])
      expect(ready_runs.first[:log]).to match(%r{/\.workflow/wr_1/steps/verify\.before-1\.\h{8}\.log\z})
      expect(run_file).to include("state" => "waiting", "current" => "verify")
      expect(run_file["steps"]["verify"]).to include("state" => "failed", "attempts" => [])
      reason = run_file["reason"]
      expect(reason["code"]).to eq("failed_check")
      expect(reason["details"]).to include("step" => "verify", "code" => "before_failed", "code_source" => "engine", "cause" => "before",
        "entry" => 1, "program" => "bin/ready", "exit_code" => 4, "timed_out" => false, "log" => ready_runs.first[:log])
      expect(reason["details"]).not_to have_key("attempt")
      expect(run_file).not_to have_key("before_failure")
      expect(kicked_steps).to eq(%w[build])
      expect(typed("before_failed").map { |each| each.slice("step", "entry", "exit_code") }).to eq([{"step" => "verify", "entry" => 1, "exit_code" => 4}])
      expect(typed("step_failed")).to eq([])
      expect(typed("step_dispatching").map { |each| each["step"] }).to eq(%w[build])
    end

    context "and again on the first resume" do
      let(:ready_codes) { [4, 5] }

      it "runs the check again on each resume, starting the step once it passes" do
        begin_run(flow)
        end_turn

        engine.resume("wr_1", actor: "person")
        expect(run_file["reason"]["details"]).to include("code" => "before_failed", "exit_code" => 5)
        expect(run_file["steps"]["verify"]["attempts"]).to eq([])
        expect(kicked_steps).to eq(%w[build])

        engine.resume("wr_1", actor: "person")
        expect(ready_runs.size).to eq(3)
        expect(run_file).to include("state" => "running", "current" => "verify", "reason" => nil)
        expect(run_file["steps"]["verify"]["attempts"].map { |each| each["n"] }).to eq([1])
        expect(kicked_steps).to eq(%w[build verify])
        expect(typed("step_dispatching").map { |each| [each["step"], each["cause"]] }).to eq([%w[build first], %w[verify resume]])
      end
    end
  end

  it "does not run the check again for a restart of the step's attempt" do
    begin_run(flow)
    end_turn
    expect(ready_runs.size).to eq(1)

    engine.resume("wr_1", actor: "person", restart_step: true, bound: "idle")

    expect(ready_runs.size).to eq(1)
    expect(run_file["steps"]["verify"]["attempts"].map { |each| each["n"] }).to eq([1, 2])
  end

  context "with a retry: step route on before_failed" do
    let(:ready_codes) { [4] }

    it "runs the check once more and starts the step when it passes, with no attempt spent on the failure" do
      begin_run(flow("    on_fail: {routes: {before_failed: {retry: step, max: 1}}}"))
      end_turn

      expect(ready_runs.size).to eq(2)
      expect(run_file).to include("state" => "running", "current" => "verify", "loops" => {"verify->verify#before_failed" => 1})
      expect(run_file["steps"]["verify"]["attempts"].map { |each| each["n"] }).to eq([1])
      expect(typed("step_looped").map { |each| each.slice("from", "to", "route") }).to eq([{"from" => "verify", "to" => "verify", "route" => "before_failed"}])
      expect(kicked_steps).to eq(%w[build verify])
    end
  end
end
