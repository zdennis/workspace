require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkflowStarter do
  around do |example|
    Dir.mktmpdir("wf-starter") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:store) { RecordingRunStore.new(on_checkout: occupied) }
  let(:occupied) { {} }
  let(:change) { RecordingRunChange.new(store.runs) }
  let(:prompt) { RecordingWorkflowPrompt.new(text: "the instructions", packs: ["play/binding", "play/commits"]) }
  let(:dispatch) { RecordingDispatch.new }
  let(:progress) { RecordingProgress.new(dispatch: dispatch) }
  let(:lineage) { instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app", git_common_dir: File.join(@dir, ".git"))) }
  let(:commands) { {test: "rake test"} }
  let(:commands_config) { instance_double(Workspace::CommandsConfig, for_project: commands, test_files: []) }
  let(:guard) { instance_double(Workspace::WorkflowGuard, head: "abc123", base: {"base_sha" => "abc123", "base_guard" => {"config_sha256" => "c"}}, check: nil) }
  let(:gate_note) { instance_double(Workspace::WorkflowGateNote, notes_dir_of: File.join(@dir, "notes")) }
  let(:task_store) { instance_double(Workspace::TaskStore, active_for: {"id" => "task_1"}) }
  let(:known) { [] }
  let(:clock) { -> { Time.utc(2026, 11, 10, 12, 0, 0) } }

  subject(:starter) do
    described_class.new(change: change, store: store, prompt: prompt, dispatch: dispatch, progress: progress, lineage: lineage,
      commands_config: commands_config, guard: guard, gate_note: gate_note, task_store: task_store,
      workspace_known: ->(name) { known.include?(name) }, clock: clock)
  end

  let(:yaml) { "title: Flow\ninputs:\n  task:\n    required: true\nsteps:\n  plan:\n    prompt: Plan {{inputs.task}}.\n    produces: [plan.md]\n  build:\n    prompt: Build.\n    status: {command: test}\n" }
  let(:definition) { Workspace::WorkflowDefinition.parse(yaml, id: "flow", source: "global", path: "/defs/flow.yml") }
  let(:worktree) { @dir }

  def refusal
    yield
    nil
  rescue Workspace::Error => e
    e
  end

  describe "#preflight" do
    it "answers the run it would start and composes the first step under the preview run, changing nothing" do
      checked = starter.preflight(definition: definition, workspace: "app", worktree: worktree, inputs: {"task" => "x"}, pane: "%3")

      expect(checked).to eq("workflow" => "flow", "workspace" => "app", "project" => "app", "step" => "plan", "pane" => "%3",
        "inputs" => {"task" => "x"}, "packs" => ["play/binding", "play/commits"])
      composed = prompt.calls.first
      expect(composed[1].id).to eq(described_class::PREVIEW_RUN_ID)
      expect(composed[1].artifacts_dir).to eq(File.join(worktree, ".workflow", "wr_preview"))
      expect(composed[2..]).to eq(["plan", [], nil])
      expect(dispatch.calls).to eq([[:check_pane, "%3", {run_id: nil}]])
      expect(store.calls).to eq([[:on_checkout, worktree]])
      expect(store.runs).to be_empty
    end

    it "refuses a checkout another run is going on, naming the cancel command" do
      occupied[worktree] = {"id" => "wr_9", "current" => "plan", "state" => "running", "worktree" => worktree}

      error = refusal { starter.preflight(definition: definition, workspace: "app", worktree: worktree, inputs: {"task" => "x"}) }

      expect(error.code).to eq("checkout_has_run")
      expect(error.details).to include("worktree" => File.realpath(worktree), "run_id" => "wr_9", "step" => "plan", "state" => "running",
        "next" => ["workspace workflow cancel wr_9"])
    end

    it "lets the pane check refuse a pane another run holds" do
      starter = described_class.new(change: change, store: store, prompt: prompt, dispatch: RecordingDispatch.new(busy: ["%3"]), progress: progress, lineage: lineage,
        commands_config: commands_config, guard: guard, gate_note: gate_note)

      expect(refusal { starter.preflight(definition: definition, workspace: "app", worktree: worktree, inputs: {"task" => "x"}, pane: "%3") }.code).to eq("pane_has_run")
    end

    it "refuses a missing input, an unset command, a path unsafe in shell commands and a dirty checkout for a guarded step" do
      expect(refusal { starter.preflight(definition: definition, workspace: "app", worktree: worktree, inputs: {}) }.code).to eq("input_required")
      expect(refusal { starter.preflight(definition: definition, workspace: "app", worktree: worktree, inputs: {"task" => "x"}, checkout: "/src/a'b") }.code).to eq("unsafe_checkout_path")

      commands.clear
      unset = refusal { starter.preflight(definition: definition, workspace: "app", worktree: worktree, inputs: {"task" => "x"}) }
      expect(unset.code).to eq("workflow_command_unset")
      expect(unset.details).to include("project" => "app", "commands" => ["test"])

      guarded = Workspace::WorkflowDefinition.parse("steps:\n  look:\n    prompt: Look.\n    guard: unchanged\n", id: "look", source: "global", path: "/defs/look.yml")
      allow(guard).to receive(:check).and_return({"code" => "tracked_changed", "paths" => ["a.txt"]})
      dirty = refusal { starter.preflight(definition: guarded, workspace: "app", worktree: worktree, inputs: {}) }
      expect(dirty.code).to eq("dirty_worktree")
      expect(dirty.details).to eq("path" => worktree, "guard" => "tracked_changed", "files" => ["a.txt"])
    end

    describe "commands set at workspace scope" do
      let(:lineage) { instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app", worktree: "app.wt", git_common_dir: File.join(@dir, ".git"))) }

      before do
        allow(commands_config).to receive(:for_project).with("app.wt").and_return({test: "rake wt"})
        allow(commands_config).to receive(:for_project).with("app").and_return({})
      end

      it "passes when only the workspace has the command" do
        checked = starter.preflight(definition: definition, workspace: "app.wt", worktree: worktree, inputs: {"task" => "x"})
        expect(checked).to include("workspace" => "app.wt", "project" => "app")
      end

      it "refuses naming the workspace when it has none, though the lineage's project could" do
        allow(commands_config).to receive(:for_project).with("app.other").and_return({})
        known << "app"
        error = refusal { starter.preflight(definition: definition, workspace: "app.other", worktree: worktree, inputs: {"task" => "x"}) }
        expect(error.code).to eq("workflow_command_unset")
        expect(error.message).to include("app.other has none", "--name app.other", "once for the whole project", "--name app")
        expect(error.details).to include("project" => "app", "workspace" => "app.other")
      end
    end

    describe "subagents execution mode" do
      let(:fan_yaml) do
        "steps:\n  checks:\n    execution_mode: subagents\n" \
          "    fan_out:\n      lint:\n        prompt: L\n        produces: [lint.md]\n"
      end
      let(:fan_definition) { Workspace::WorkflowDefinition.parse(fan_yaml, id: "fan", source: "global", path: "/defs/fan.yml") }

      def starter_with_agent(kind)
        agent = instance_double(Workspace::MainAgent, kind: kind)
        described_class.new(change: change, store: store, prompt: prompt, dispatch: dispatch, progress: progress, lineage: lineage,
          commands_config: commands_config, guard: guard, gate_note: gate_note, main_agent: agent, clock: clock)
      end

      it "refuses a subagents group when the project's main agent is not claude, naming the opt-out" do
        error = refusal { starter_with_agent("codex").preflight(definition: fan_definition, workspace: "app", worktree: worktree, inputs: {}) }

        expect(error.code).to eq("subagents_needs_claude")
        expect(error.details).to include("workflow" => "fan", "project" => "app", "agent_kind" => "codex", "steps" => %w[lint])
        expect(error.message).to include("Set execution_mode: process_separation")
      end

      it "lets a process_separation group pass for any agent kind, and refuses a keyless group for a non-Claude agent since the default is subagents" do
        keyed = fan_yaml.sub("execution_mode: subagents", "execution_mode: process_separation")
        process = Workspace::WorkflowDefinition.parse(keyed, id: "fan", source: "global", path: "/defs/fan.yml")
        keyless = Workspace::WorkflowDefinition.parse(fan_yaml.sub("    execution_mode: subagents\n", ""), id: "fan", source: "global", path: "/defs/fan.yml")

        expect(refusal { starter_with_agent("codex").preflight(definition: process, workspace: "app", worktree: worktree, inputs: {}) }).to be_nil
        error = refusal { starter_with_agent("none").preflight(definition: keyless, workspace: "app", worktree: worktree, inputs: {}) }
        expect(error.code).to eq("subagents_needs_claude")
        expect(error.message).to include("Set execution_mode: process_separation")
        expect(refusal { starter_with_agent("claude").preflight(definition: fan_definition, workspace: "app", worktree: worktree, inputs: {}) }).to be_nil
      end

      it "skips the check when no main agent was wired" do
        expect(refusal { starter.preflight(definition: fan_definition, workspace: "app", worktree: worktree, inputs: {}) }).to be_nil
      end
    end
  end

  describe "#render" do
    it "answers the first attempt's instructions under the preview run, with the strict produces marker" do
      rendered = starter.render(definition: definition, step: "plan", workspace: "app", worktree: worktree, inputs: {"task" => "x"})

      path = File.join(worktree, ".workflow", "wr_preview", "steps", "plan.1.prompt.md")
      expect(rendered).to eq("workflow" => "flow", "step" => "plan", "workspace" => "app", "worktree" => worktree, "inputs" => {"task" => "x"},
        "gate" => nil, "text" => "the instructions", "packs" => ["play/binding", "play/commits"], "run" => "wr_preview",
        "artifacts_dir" => File.join(worktree, ".workflow", "wr_preview"), "instructions" => path, "in_checkout" => true)
      composed = prompt.calls.first
      expect(Workspace::WorkflowProduced.strict?(composed[1].definition)).to be true
      expect(composed[4]).to include("id" => "wr_preview", "step" => "plan", "attempt" => 1, "instructions" => path)
    end

    it "refuses a step the workflow lacks" do
      error = refusal { starter.render(definition: definition, step: "ship", workspace: "app", worktree: worktree, inputs: {"task" => "x"}) }

      expect(error.code).to eq("unknown_step")
      expect(error.details).to eq("workflow" => "flow", "step" => "ship", "steps" => %w[plan build])
    end
  end

  describe "#check_plan" do
    it "answers the step's command, time limit and HEAD" do
      plan = starter.check_plan(definition: definition, step: "build", worktree: worktree)

      expect(plan).to eq("workflow" => "flow", "step" => "build", "command" => "rake test",
        "timeout" => Workspace::WorkflowDefinition::DEFAULT_CHECK_TIMEOUT.to_i, "base_sha" => "abc123", "run" => "wr_preview", "in_checkout" => true)
    end

    it "refuses a step with no status: command, and an unset project command with the config hint for a known workspace" do
      expect(refusal { starter.check_plan(definition: definition, step: "plan", worktree: worktree) }.code).to eq("step_without_status")

      commands.clear
      known << "app"
      error = refusal { starter.check_plan(definition: definition, step: "build", worktree: worktree) }
      expect(error.code).to eq("workflow_command_unset")
      expect(error.message).to include("workspace config set commands.test \"<test command>\" --name app")
    end
  end

  describe "#check_plan with a worktree" do
    let(:lineage) { instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app", worktree: "app.wt", git_common_dir: File.join(@dir, ".git"))) }

    it "reads the command of the worktree's workspace, which may be set only there" do
      allow(commands_config).to receive(:for_project).with("app.wt").and_return({test: "rake wt"})
      expect(starter.check_plan(definition: definition, step: "build", worktree: worktree)["command"]).to eq("rake wt")
    end

    it "names the workspace in the refusal and the --name hint when it has none" do
      allow(commands_config).to receive(:for_project).with("app.wt").and_return({})
      known.push("app.wt", "app")
      error = refusal { starter.check_plan(definition: definition, step: "build", worktree: worktree) }
      expect(error.code).to eq("workflow_command_unset")
      expect(error.message).to include("app.wt has none", "--name app.wt", "once for the whole project", "--name app")
      expect(error.details).to include("project" => "app", "workspace" => "app.wt")
    end
  end

  describe "#start" do
    it "stores the run waiting, writes run_started, dispatches its first step and returns the run as a WorkflowRun" do
      run = starter.start(definition: definition, actor: "person", workspace: "app", worktree: worktree, inputs: {"task" => "x"}, pane: "%3", note: "Be brief.")

      expect(run).to be_a(Workspace::WorkflowRun)
      expect(run.id).to eq("wr_1")
      expect(run.to_h).to include("schema_version" => 1, "workflow" => "flow", "title" => "Flow", "definition_source" => "global",
        "definition_path" => "/defs/flow.yml", "workspace" => "app", "project" => "app", "worktree" => worktree, "base_sha" => "abc123",
        "base_guard" => {"config_sha256" => "c"}, "task" => "task_1", "inputs" => {"task" => "x"}, "note" => "Be brief.", "state" => "waiting",
        "created_at" => "2026-11-10T12:00:00Z", "current" => "plan", "pane" => "%3", "artifacts_dir" => File.join(worktree, ".workflow", "wr_1"))
      expect(run.reason).to include("code" => "waiting_you", "since" => "2026-11-10T12:00:00Z")
      expect(run.reason["details"]).to include("kind" => "dispatch", "error" => "not_started")
      expect(Workspace::WorkflowProduced.strict?(run.definition)).to be true
      expect(run.steps.transform_values(&:state)).to eq("plan" => "pending", "build" => "pending")
      expect(change.events).to eq([["wr_1", "run_started", {"workflow" => "flow", "workspace" => "app"}]])
      expect(dispatch.calls.select { |call| call.first == :dispatch }.map { |call| call[1] }).to eq(["wr_1"])
      expect(change.deliveries).to eq([{"step" => "plan"}])
      expect(dispatch.calls.select { |call| call.first == :check_pane }.map { |call| call[1] }).to eq(["%3", "%3"])
      expect(store.calls.map(&:first)).to eq(%i[on_checkout create on_checkout])
    end

    it "with dispatch: false makes one change that starts nothing" do
      run = starter.start(definition: definition, actor: "person", workspace: "app", worktree: worktree, inputs: {"task" => "x"}, pane: "%3", dispatch: false)

      expect(run.state).to eq("waiting")
      expect(change.calls).to eq([[:call, "wr_1", {nonblocking: false, actor: "person", cause: "start"}]])
      expect(dispatch.calls.map(&:first)).not_to include(:dispatch)
    end

    it "keeps a run whose task store can't be read, with no task" do
      allow(task_store).to receive(:active_for).and_raise(Workspace::Error, "unreadable")

      expect(starter.start(definition: definition, actor: "person", workspace: "app", worktree: worktree, inputs: {"task" => "x"}, pane: "%3").task).to be_nil
    end
  end

  describe "exec programs" do
    let(:yaml) { "title: Flow\nsteps:\n  one:\n    prompt: Go.\n    require:\n      - exec: \"nosuchprog_zz --flag\"\n" }

    it "refuses a program that is not on PATH with workflow_program_missing by default" do
      error = refusal { starter.preflight(definition: definition, workspace: "app", worktree: worktree, inputs: {}, pane: "%3") }

      expect(error.code).to eq("workflow_program_missing")
      expect(error.details["program"]).to eq("nosuchprog_zz")
    end

    it "refuses a before program that is not on PATH too" do
      before_yaml = "title: Flow\nsteps:\n  one:\n    prompt: Go.\n    before:\n      - exec: \"nosuchprog_zz --flag\"\n"
      before_def = Workspace::WorkflowDefinition.parse(before_yaml, id: "flow", source: "global", path: "/defs/flow.yml")
      error = refusal { starter.preflight(definition: before_def, workspace: "app", worktree: worktree, inputs: {}, pane: "%3") }

      expect(error.code).to eq("workflow_program_missing")
      expect(error.details["steps"].map { |each| each["step"] }).to eq(["one"])
    end

    it "asks only the injected checker" do
      checker = double("exec program")
      allow(checker).to receive(:problem).and_return(nil)
      lenient = described_class.new(change: change, store: store, prompt: prompt, dispatch: dispatch, progress: progress, lineage: lineage,
        commands_config: commands_config, guard: guard, gate_note: gate_note, exec_program: checker, clock: clock)

      expect(refusal { lenient.preflight(definition: definition, workspace: "app", worktree: worktree, inputs: {}, pane: "%3") }).to be_nil
      expect(checker).to have_received(:problem).with("nosuchprog_zz", anything)
    end
  end

  describe "needs" do
    let(:yaml) { "title: Flow\nneeds:\n  files: [docs/x.md]\n  programs: [nosuchprog_zz]\n  remotes: [origin]\n  workspace: {nonesuch: 1}\nsteps:\n  one:\n    prompt: Go.\n    require:\n      - exec: \"nosuchprog_zz --flag\"\n" }
    let(:git) { instance_double(Workspace::Git, remote_names: []) }
    let(:library) { instance_double(Workspace::Library) }
    let(:needs) { Workspace::WorkflowNeeds.new(git: git, library: library, features: {"workflow" => 5}, exec_program: Workspace::WorkflowExecProgram) }

    def build(needs:)
      described_class.new(change: change, store: store, prompt: prompt, dispatch: dispatch, progress: progress, lineage: lineage,
        commands_config: commands_config, guard: guard, gate_note: gate_note, needs: needs, clock: clock)
    end

    it "refuses with every unmet need in one error, judged before the exec programs and the pane" do
      error = refusal { build(needs: needs).preflight(definition: definition, workspace: "app", worktree: worktree, inputs: {}, pane: "%3") }

      expect(error.code).to eq("workflow_needs_unmet")
      expect(error.details.slice("workflow", "workspace", "project")).to eq("workflow" => "flow", "workspace" => "app", "project" => "app")
      expect(error.details["missing"].map { |item| item["kind"] }).to eq(%w[file program remote workspace])
      expect(error.message).to start_with("Workflow flow needs things this project lacks:\n")
      expect(error.message).to include("file docs/x.md: is not in #{worktree}", "remote origin:", "workspace nonesuch:")
      expect(dispatch.calls).to be_empty
    end

    it "judges a revision above this one's" do
      yml = "title: Flow\nneeds:\n  workspace: {workflow: 9}\nsteps:\n  one:\n    prompt: Go.\n"
      defn = Workspace::WorkflowDefinition.parse(yml, id: "flow", source: "global", path: "/defs/flow.yml")
      error = refusal { build(needs: needs).preflight(definition: defn, workspace: "app", worktree: worktree, inputs: {}) }

      expect(error.details["missing"].first).to include("kind" => "workspace", "wanted" => 9, "found" => 5)
    end

    it "judges files in the given place, else in the tree, and leaves them unjudged with neither" do
      yml = "title: Flow\nneeds:\n  files: [docs/x.md]\nsteps:\n  one:\n    prompt: Go.\n"
      defn = Workspace::WorkflowDefinition.parse(yml, id: "flow", source: "global", path: "/defs/flow.yml")
      place = Workspace::WorkflowNeeds::Place.in_directory(worktree, copied: ["docs/x.md"])

      expect(refusal { build(needs: needs).preflight(definition: defn, workspace: "app", worktree: worktree, inputs: {}, place: place) }).to be_nil
      expect(refusal { build(needs: needs).preflight(definition: defn, workspace: "app", worktree: worktree, inputs: {}, tree: nil) }).to be_nil
      expect(refusal { build(needs: needs).preflight(definition: defn, workspace: "app", worktree: worktree, inputs: {}) }.code).to eq("workflow_needs_unmet")
    end

    it "never calls the checker for a definition with no needs, and skips it with no checker" do
      checker = instance_double(Workspace::WorkflowNeeds)
      plain = Workspace::WorkflowDefinition.parse("title: Flow\nsteps:\n  one:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")

      expect(refusal { build(needs: checker).preflight(definition: plain, workspace: "app", worktree: worktree, inputs: {}) }).to be_nil
      expect(refusal { build(needs: nil).preflight(definition: definition, workspace: "app", worktree: worktree, inputs: {}) }.code).to eq("workflow_program_missing")
    end
  end
end
