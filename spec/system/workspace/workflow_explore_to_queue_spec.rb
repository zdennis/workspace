require "spec_helper"
require "tmpdir"
require "open3"
require "json"
require "rbconfig"
require "shellwords"
require "socket"

# Runs the checks of explore-to-queue, and the commands its prompts name, over the real CLI in a throwaway HOME: the
# simulator fakes every check and runs no command, so only this spec shows that the ones in the YAML work.
RSpec.describe "the checks and commands of the explore-to-queue preset" do
  let(:config) { Workspace::Config.new }
  # Short, since the HOME in it holds a Unix socket.
  let(:dir) { File.realpath(Dir.mktmpdir("wsetq", "/tmp")) }
  let(:catalog) { Workspace::WorkflowCatalog.new(config: config) }
  let(:artifacts) { File.join(dir, "artifacts") }
  let(:bin) { File.join(dir, "bin") }
  let(:home) { File.join(dir, "home") }
  let(:checkout) { File.join(home, "app") }

  before do
    allow(config).to receive(:workflows_dir).and_return(File.join(dir, "none"))
    FileUtils.mkdir_p([artifacts, bin, checkout, File.join(home, ".config", "tmuxinator")])
    add_workspace("app", checkout)
    add_workspace("other", File.join(home, "other"))
    File.symlink(RbConfig.ruby, File.join(bin, "ruby"))
    File.write(File.join(bin, "workspace"), "#!/bin/sh\nexec '#{RbConfig.ruby}' '#{File.join(PROJECT_ROOT, "bin", "workspace")}' \"$@\"\n")
    File.chmod(0o755, File.join(bin, "workspace"))
  end

  after { FileUtils.remove_entry(dir) }

  def add_workspace(name, root)
    FileUtils.mkdir_p(root)
    File.write(File.join(home, ".config", "tmuxinator", "workspace.#{name}.yml"), "name: #{name}\nroot: #{root}\nwindows: []\n")
  end

  def task(id, **rest) = {"id" => id, "title" => "Title of #{id}", "text" => "Do #{id}"}.merge(rest.transform_keys(&:to_s))

  def write_list(*tasks)
    File.write(File.join(artifacts, "tasks.json"), JSON.generate("schema_version" => 1, "id" => "wr_1", "workflow" => "rpiv-auto-approve-v2", "tasks" => tasks))
  end

  # Queues a task of the list without the CLI, whose add would start an agent daemon. With an outcome, the task has
  # also ended and is in the history instead.
  def know_task(workspace, id, outcome: nil)
    state = File.join(home, ".local", "state", "workspace", workspace)
    FileUtils.mkdir_p(state)
    history = Workspace::WorkQueueHistory.new(path: File.join(state, "work-queue-history.jsonl"))
    item = {kind: "workflow", spec: {"workflow" => "rpiv-auto-approve-v2", "prompt" => "Do #{id}"}, dedupe_key: "task-list:wr_1/#{id}"}
    return history.append(item.transform_keys(&:to_s).merge("id" => "aaaa0001", "outcome" => outcome)) if outcome
    Workspace::WorkQueueStore.new(path: File.join(state, "work-queue.json"), history: history).transaction { |queue| queue.add(**item) }
  end

  # @return [Array(Hash, Integer)] the document the step's exec proof printed, and its exit status
  def run_check(step_id, queue: "")
    step = catalog.find("explore-to-queue").to_h["steps"].find { |each| each["id"] == step_id }
    template = step["require"].filter_map { |entry| entry["exec"] }.first
    argv = Workspace::WorkflowArgv.render(template, lists: {},
      scalars: {"artifacts" => artifacts, "inputs.queue" => queue, "workspace" => "app", "run" => "wr_1"})
    out, code = run_program(argv)
    [JSON.parse(out), code]
  end

  # @return [Array(String, Integer)] what the program printed in the throwaway HOME, and its exit status
  def run_program(argv)
    env = {"PATH" => "#{bin}:#{ENV.fetch("PATH")}", "HOME" => home, "TMPDIR" => home, "TMUX_TMPDIR" => home,
           "TMUX" => nil, "TMUX_PANE" => nil, "XDG_CONFIG_HOME" => nil, "XDG_STATE_HOME" => nil}
    out, err, status = Open3.capture3(env, *argv, chdir: checkout)
    # The CLI says the same in words there; a Ruby error of the check itself would name its -e program.
    expect(err).not_to include("-e:")
    [out, status.exitstatus]
  end

  describe "tasks" do
    it "passes a list every task of which would be added to the named queue, and queues nothing" do
      write_list(task("T2", needs: ["T1"]), task("T1"))

      document, code = run_check("tasks", queue: "other")

      expect(code).to eq(0)
      expect(document).to include("status" => "dry_run", "queue" => "other")
      expect(document["results"].map { |row| [row.dig("source", "task"), row["outcome"]] }).to eq([%w[T1 would_add], %w[T2 would_add]])
      expect(Dir.glob(File.join(home, "**", "work-queue.json"), File::FNM_DOTMATCH)).to eq([])
    end

    it "checks the list against the run's own workspace when no queue was named" do
      write_list(task("T1"))

      document, code = run_check("tasks")

      expect([code, document["queue"]]).to eq([0, "app"])
    end

    it "fails a list with a cycle and says which tasks" do
      write_list(task("T1", needs: ["T2"]), task("T2", needs: ["T1"]))

      document, code = run_check("tasks", queue: "other")

      expect([code, document["code"]]).to eq([1, "invalid_task_list"])
      expect(document["details"]["problems"]).to eq(["needs form a cycle: T1 -> T2 -> T1"])
    end

    it "fails a list that names an unknown workflow and says which" do
      write_list(task("T1", workflow: "nope"))

      document, code = run_check("tasks", queue: "other")

      expect([code, document["code"]]).to eq([1, "invalid_task_list"])
      expect(document["details"]["problems"]).to contain_exactly(a_string_starting_with('T1: No workflow named "nope"'))
    end

    it "fails when tasks.json was never written, and says which file" do
      document, code = run_check("tasks", queue: "other")

      expect(code).to eq(1)
      expect(document["error"]).to include(File.join(artifacts, "tasks.json"))
    end

    it "fails when the queue's workspace is unknown, and names it" do
      write_list(task("T1"))

      document, code = run_check("tasks", queue: "gone")

      expect([code, document["code"], document["error"]]).to eq([1, "unknown_workspace", "Unknown workspace 'gone'"])
    end

    {"is still queued" => [nil, "unchanged"], "succeeded" => %w[succeeded unchanged], "failed" => %w[failed not_queued]}.each do |state, (ended, outcome)|
      it "fails a list whose id was used before when one of its tasks #{state}, though the rest would be added" do
        write_list(task("T1"), task("T2"))
        know_task("other", "T1", outcome: ended)

        document, code = run_check("tasks", queue: "other")

        expect(document["ok"]).to be(true)
        expect(document["results"].map { |row| row["outcome"] }).to eq([outcome, "would_add"])
        expect(code).to eq(1)
      end
    end
  end

  # A run of the preset over the real engine, run store and evidence in the throwaway HOME, where the commands find it.
  # Its exec proofs really run. The panes, the guard and the inbox are fakes, and this spec does the agent's part.
  describe "enqueue" do
    let(:state_dir) { File.join(home, ".local", "state", "workspace") }
    let(:workflows_state) { File.join(state_dir, ".workflows") }
    let(:store) do
      Workspace::WorkflowRunStore.new(dir: File.join(workflows_state, "runs"), archive_dir: File.join(workflows_state, "archive"), id_generator: -> { "wr_1" })
    end
    let(:artifacts) { File.join(checkout, ".workflow", "wr_1") }
    let(:guard) do
      instance_double(Workspace::WorkflowGuard, base: {"base_sha" => "0" * 40, "base_guard" => {}}, head: "1" * 40, check: nil, config_change: nil, operation_state: :none, changed_paths: [])
    end
    let(:checks) { [] }
    let(:checker) do
      lambda do |argv:, **|
        checks << run_program(argv)
        {exit_code: checks.last.last, timed_out: false}
      end
    end
    let(:engine) do
      git = FakeGit.new(worktree_branch: "feature/x")
      inbox = instance_double(Workspace::InboxStore)
      allow(inbox).to receive(:list) { %w[explore explore-report explore-tasks].map { |key| {"dedupe_key" => "#{key}:wr_1", "updated_at" => Time.now.utc.iso8601} } }
      commands = instance_double(Workspace::CommandsConfig, for_project: {test: nil, lint: nil}, test_files: [])
      Workspace.build_workflow_engine(store: store, composer: FakeStepComposer.new, panes: FakeWorkflowPanes.new, checker: checker, commands_config: commands,
        resources: Workspace::RunResources.new(lock_namespace: instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "app", dir: File.join(dir, "locks")}), lock_holder: RunFileLiveness.new(File.join(workflows_state, "runs"))),
        lineage: instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")), git: git, guard: guard,
        attempt_record: Workspace::WorkflowAttemptRecord.new(guard: guard, evidence: Workspace::WorkflowEvidence.new(dir: File.join(workflows_state, "evidence"))),
        require_check: Workspace::WorkflowRequire.new(guard: guard, notes_dir_of: ->(_) {}, commands_config: commands, checker: checker, inbox_for: ->(_) { inbox }),
        excludes: Workspace::GitExclude.new(git: git), gate_note: Workspace::WorkflowGateNote.new(notes: instance_double(Workspace::Commands::Notes, info: {"dir" => dir})))
    end

    # `add` starts an agent daemon unless one answers on the workspace's socket, so something answers there.
    before do
      run_dir = File.join(home, ".local", "workspace", "run")
      FileUtils.mkdir_p(run_dir)
      @daemon = UNIXServer.new(File.join(run_dir, "workspace-other.sock"))
    end

    after do
      @daemon.close
      # A daemon that was started after all would have opened its log there.
      expect(Dir.children(File.join(home, ".local", "workspace", "run"))).to eq(["workspace-other.sock"])
      EventKeysCheck.verify!(File.join(workflows_state, "runs"), File.join(workflows_state, "archive"))
    end

    def end_turn(file, text = "done\n")
      File.write(File.join(artifacts, file), text)
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
    end

    # Starts a run and takes it to the gate of `tasks`, with T2 written before the T1 it needs.
    def run_to_list(queue:)
      engine.start(actor: "person", definition: catalog.find("explore-to-queue"), workspace: "app", worktree: checkout,
        inputs: {"task" => "x", "queue" => queue}.reject { |_, value| value.empty? }, pane: "%5")
      end_turn("survey.md")
      engine.approve("wr_1", actor: "person")
      end_turn("report.md")
      write_list(task("T2", needs: ["T1"]), task("T1"))
      expect(end_turn("tasks.md")).to include("state" => "waiting", "current" => "tasks"), checks.inspect
      expect(store.run("wr_1").step("tasks").gate).to include("state" => "waiting")
    end

    def run_to_enqueue
      run_to_list(queue: "other")
      expect(engine.approve("wr_1", actor: "person")).to include("state" => "running", "current" => "enqueue")
    end

    # @return [Array<String>] the argv of the `add --from-run` command the instructions of a step's first attempt name
    def add_command(step_id)
      prompt = File.read(File.join(artifacts, "steps", "#{step_id}.1.prompt.md"))
      Shellwords.split(prompt[/`(workspace work-queue add --from-run [^`]*)`/, 1])
    end

    # @return [Hash] the workspace's queue file; an empty queue when there is none
    def queue(name)
      path = File.join(state_dir, name, "work-queue.json")
      File.exist?(path) ? JSON.parse(File.read(path)) : {"items" => []}
    end

    def queued(name) = queue(name)["items"].map { |item| item.dig("source", "task") }

    def outcomes(document) = document["results"].map { |row| [row.dig("source", "task"), row["outcome"]] }

    it "puts the approved list on the named queue with the prompt's command, in order and with the queue off, and completes the run" do
      run_to_enqueue

      out, code = run_program(add_command("enqueue"))

      expect(code).to eq(0), out
      document = JSON.parse(out)
      expect(outcomes(document)).to eq([%w[T1 added], %w[T2 added]])
      expect(document["warnings"].map { |warning| warning["code"] }).to eq(["run_not_completed"])
      expect(queued("other")).to eq(%w[T1 T2])
      expect(queue("other")["enabled"]).not_to be(true)
      expect(queued("app")).to eq([])

      expect(end_turn("enqueue.json", out)["state"]).to eq("completed"), checks.inspect
      expect(outcomes(JSON.parse(checks.last.first))).to eq([%w[T1 unchanged], %w[T2 unchanged]])
    end

    it "stops the run when nothing was queued, with no second list, and completes it once a resumed attempt adds the list" do
      run_to_enqueue

      expect(end_turn("enqueue.json")).to include("state" => "waiting", "current" => "enqueue", "reason" => include("code" => "failed_check"))
      expect(outcomes(JSON.parse(checks.last.first))).to eq([%w[T1 would_add], %w[T2 would_add]])
      expect(store.run("wr_1").step("tasks").attempts.size).to eq(1)

      engine.resume("wr_1", actor: "person")
      out, code = run_program(add_command("enqueue"))
      expect(code).to eq(0), out
      expect(end_turn("enqueue.json", out)["state"]).to eq("completed"), checks.inspect
    end

    {
      "fails when one task is missing" => [{"T1" => nil}, %w[unchanged would_add], 1],
      "fails when one task ended badly" => [{"T1" => nil, "T2" => "failed"}, %w[unchanged not_queued], 1],
      "passes when one task is queued and the other has succeeded" => [{"T1" => "succeeded", "T2" => nil}, %w[unchanged unchanged], 0]
    }.each do |title, (known, expected, exit_code)|
      it title do
        run_to_enqueue
        known.each { |id, outcome| know_task("other", id, outcome: outcome) }

        document, code = run_check("enqueue", queue: "other")

        expect(document["results"].map { |row| row["outcome"] }).to eq(expected)
        expect(code).to eq(exit_code)
      end
    end

    it "refuses a list edited at the gate, queues nothing and fails the check" do
      run_to_list(queue: "other")
      write_list(task("T1"))
      expect(engine.approve("wr_1", actor: "person")["current"]).to eq("enqueue")

      out, code = run_program(add_command("enqueue"))

      expect([code, JSON.parse(out)]).to match([1, include("code" => "task_list_unavailable", "details" => include("reason" => "checkout_differs", "step" => "tasks"))])
      expect(queued("other")).to eq([])
      document, code = run_check("enqueue", queue: "other")
      expect([code, document.dig("details", "reason")]).to eq([1, "checkout_differs"])
    end

    it "holds the run when tasks reports stuck, and starts the step again only on a resume from it" do
      engine.start(actor: "person", definition: catalog.find("explore-to-queue"), workspace: "app", worktree: checkout, inputs: {"task" => "x", "queue" => "other"}, pane: "%5")
      end_turn("survey.md")
      engine.approve("wr_1", actor: "person")
      end_turn("report.md")
      engine.report("wr_1", actor: "agent", status: "stuck", summary: "the queue is full")
      engine.turn_ended("wr_1", actor: "agent", pane: "%5")
      expect(store.run("wr_1").to_h).to include("state" => "waiting", "current" => "tasks", "reason" => include("code" => "waiting_agent_input"))

      engine.resume("wr_1", actor: "person")
      expect(store.run("wr_1").step("tasks").attempts.size).to eq(1)

      engine.resume("wr_1", actor: "person", from: "tasks")
      expect(store.run("wr_1").to_h).to include("state" => "running", "current" => "tasks")
      expect(store.run("wr_1").step("tasks").attempts.size).to eq(2)
    end

    it "ends the run after the gate when no queue was named, and the approval text's command then queues the list" do
      run_to_list(queue: "")
      expect(engine.approve("wr_1", actor: "person")["state"]).to eq("completed")
      expect(store.run("wr_1").step("enqueue").state).to eq("skipped")
      expect([queued("app"), queued("other")]).to eq([[], []])

      out, code = run_program(add_command("tasks").map { |arg| (arg == "QUEUE") ? "other" : arg })

      expect(code).to eq(0), out
      expect(queued("other")).to eq(%w[T1 T2])
    end
  end
end
