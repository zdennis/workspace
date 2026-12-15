require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

# A `before_failed` route that sends a step round again starts no attempt in between, so the step's first attempt
# reads one loop text, not one per time round.
RSpec.describe "a workflow step whose before: check retries itself" do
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

  context "with a retry: step route that fails twice before passing" do
    let(:ready_codes) { [4, 4] }

    it "hands the attempt one loop text, the last time round's" do
      begin_run(flow("    on_fail: {routes: {before_failed: {retry: step, max: 2}}}"))
      end_turn

      expect(ready_runs.size).to eq(3)
      context = run_file["steps"]["verify"]["attempts"].first["context"].select { |line| line.include?("before check failed") }
      expect(context.size).to eq(1)
      expect(context.first).to include("time 2 of 2")
    end
  end
end
