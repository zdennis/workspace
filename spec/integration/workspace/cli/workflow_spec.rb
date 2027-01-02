require "spec_helper"
require "stringio"
require "tmpdir"
require "json"
require "digest"
require "fileutils"

# The workflow family through CLI#run: its rescue funnel, the help pages and the scope rules a
# real StatusScope applies, and real Commands::Workflow objects over temporary directories.
RSpec.describe Workspace::CLI do
  include CLITestHelpers::EnvStub
  include CLITestHelpers::WorkflowFamilyCli

  describe "#run with workflow" do
    let(:workflow_command) { CLITestHelpers::FakeWorkflowCommand.new }
    let(:project_config) { CLITestHelpers::FakeProjectConfig.new("api" => "/work/api") }
    let(:detector) { instance_double(Workspace::ProjectDetector, detect: "detected-ws") }
    let(:built) { build_test_cli(workflow_command: workflow_command, project_config: project_config, project_detector: detector, working_dir: "/some/dir") }
    let(:cli) { built[0] }
    let(:output) { built[1] }
    let(:error_output) { built[2] }

    before { stub_env("TMUX_PANE" => nil) }

    it "answers an invalid global file with --source --json and exit 0, end to end" do
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "global"))
        bad = "title: Flow\nbogus: 1\nsteps:\n  plan:\n    nope: 1\n"
        File.write(File.join(dir, "global", "bad.yml"), bad)
        catalog = Workspace::WorkflowCatalog.new(config: instance_double(Workspace::Config, workflows_dir: File.join(dir, "global"), builtin_workflows_dir: File.join(dir, "none")))
        out = StringIO.new
        real_cli = build_test_cli(workflow_command: Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, engine: nil, status: nil, store: nil, panes: nil, files: nil, run_files: nil, process_tree: nil, lock_holder: nil, output: out))[0]

        real_cli.run(["workflow", "show", "bad", "--source", "--json"])
        doc = JSON.parse(out.string)
        expect(doc["workflow"]).to include("text" => bad, "sha256" => Digest::SHA256.hexdigest(bad))
        expect(doc["workflow"]["problems"]).not_to be_empty

        expect { real_cli.run(["workflow", "show", "bad"]) }.to raise_error(FakeSystemExit)
      end
    end

    context "graph" do
      let(:out) { StringIO.new }
      let(:err) { StringIO.new }
      let(:real_cli) do
        catalog = Workspace::WorkflowCatalog.new(config: instance_double(Workspace::Config, workflows_dir: "/nonexistent/workflows", builtin_workflows_dir: Workspace::Config.new.builtin_workflows_dir))
        command = Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, engine: nil, status: nil, store: nil, panes: nil, files: nil, run_files: nil, process_tree: nil, lock_holder: nil, output: out)
        build_test_cli(workflow_command: command, output: out, error_output: err)[0]
      end

      it "draws rpiv as mermaid exactly like the golden" do
        real_cli.run(["workflow", "graph", "rpiv", "--format", "mermaid"])

        expect(out.string).to eq(File.read(File.join(PROJECT_ROOT, "spec/fixtures/workflow_graph_golden/rpiv.mmd")))
      end

      it "prints the same document for --json and --format json" do
        real_cli.run(["workflow", "graph", "rpiv", "--json"])
        first = out.string.dup
        out.truncate(0)
        out.rewind
        real_cli.run(["workflow", "graph", "rpiv", "--format", "json"])

        expect(out.string).to eq(first)
        expect(JSON.parse(first)["graph"].keys).to eq(%w[nodes edges legend])
      end

      it "names where the definition came from beside the graph" do
        real_cli.run(["workflow", "graph", "rpiv", "--json"])

        expect(JSON.parse(out.string)).to include("source" => "builtin", "path" => File.join(Workspace::Config.new.builtin_workflows_dir, "rpiv.yml"))

        Dir.mktmpdir do |dir|
          path = File.join(dir, "mine.yml")
          File.write(path, "id: mine\nsteps:\n  a:\n    prompt: Do it.\n")
          out.truncate(0)
          out.rewind

          real_cli.run(["workflow", "graph", path, "--json"])

          expect(JSON.parse(out.string)).to include("source" => "file", "path" => path)
        end
      end

      it "tags the steps an extending preset inherited with the parent's id" do
        real_cli.run(["workflow", "graph", "rpiv-auto-approve-v2", "--json"])
        origins = JSON.parse(out.string)["graph"]["nodes"].to_h { |node| [node["id"], node["annotations"]["origin"]] }

        expect(origins).to include("research" => "rpiv", "plan" => nil)
      end

      it "exits 1 with unknown_workflow for an unknown id" do
        expect { real_cli.run(["workflow", "graph", "nope", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(out.string + err.string).to include("unknown_workflow")
      end

      it "refuses --json with --format dot" do
        expect { real_cli.run(["workflow", "graph", "rpiv", "--json", "--format", "dot"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(out.string + err.string).to include("usage")
      end

      it "draws the same graph under --no-color as without it, on a non-tty stream" do
        real_cli.run(["workflow", "graph", "rpiv"])
        plain = out.string.dup
        out.truncate(0)
        out.rewind

        real_cli.run(["workflow", "graph", "rpiv", "--no-color"])

        expect(out.string).to eq(plain)
        expect(out.string).not_to include("\e")
      end

      it "draws a definition read from a file path in place of the id" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, "mine.yml")
          File.write(path, "id: mine\ntitle: Mine\nsteps:\n  a:\n    prompt: Do it.\n")

          real_cli.run(["workflow", "graph", path, "--json"])

          expect(JSON.parse(out.string)["graph"]["nodes"].map { |node| node["id"] }).to eq([".start", "a", ".end"])
        end
      end

      it "keeps reading the catalog for an id-shaped argument beside a same-named file nowhere" do
        real_cli.run(["workflow", "graph", "rpiv", "--format", "mermaid"])

        expect(out.string).to eq(File.read(File.join(PROJECT_ROOT, "spec/fixtures/workflow_graph_golden/rpiv.mmd")))
      end
    end

    context "a definition file in place of an id" do
      let(:out) { StringIO.new }
      let(:err) { StringIO.new }
      let(:real_cli) do
        catalog = Workspace::WorkflowCatalog.new(config: instance_double(Workspace::Config, workflows_dir: "/nonexistent/workflows", builtin_workflows_dir: Workspace::Config.new.builtin_workflows_dir))
        command = Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, engine: nil, status: nil, store: nil, panes: nil, files: nil, run_files: nil, process_tree: nil, lock_holder: nil, output: out, error_output: err)
        build_test_cli(workflow_command: command, output: out, error_output: err)[0]
      end

      it "show reads a file argument with source file and the expanded path, and an id from its catalog layer" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, "mine.yml")
          File.write(path, "id: mine\ntitle: Mine\nsteps:\n  a:\n    prompt: Do it.\n")

          real_cli.run(["workflow", "show", path, "--json"])
          doc = JSON.parse(out.string)
          expect(doc["workflow"]).to include("id" => "mine", "title" => "Mine", "source" => "file", "path" => path)

          out.truncate(0)
          out.rewind
          real_cli.run(["workflow", "show", "rpiv", "--json"])
          doc = JSON.parse(out.string)
          expect(doc["workflow"]["source"]).to eq("builtin")
        end
      end

      it "show --source reads a file argument as the bytes say, valid or not" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, "mine.yml")
          File.write(path, "id: mine\ntitle: Mine\nsteps:\n  a:\n    prompt: Do it.\n")

          real_cli.run(["workflow", "show", path, "--source", "--json"])
          doc = JSON.parse(out.string)
          expect(doc["workflow"]).to include("id" => "mine", "source" => "file", "path" => path, "text" => File.read(path), "problems" => [])

          out.truncate(0)
          out.rewind
          err.truncate(0)
          err.rewind
          File.write(path, "extends: no-such-parent\nsteps:\n  a:\n    prompt: Do it.\n")
          real_cli.run(["workflow", "show", path, "--source"])
          expect(out.string).to eq(File.read(path))
          expect(err.string).to include("extends no-such-parent: no workflow has that id")
        end
      end

      it "never reads - or a step import as a file argument" do
        expect { real_cli.run(["workflow", "show", "-"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(out.string + err.string).to include('No workflow named "-"')

        out.truncate(0)
        out.rewind
        expect { real_cli.run(["workflow", "show", "steps/verify.yml#verify"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(out.string + err.string).to include('No workflow named "steps/verify.yml#verify"')
      end

      it "render reads a file argument through the resolver, not a catalog id" do
        Dir.mktmpdir do |dir|
          path = File.join(dir, "mine.yml")
          File.write(path, "id: mine\ntitle: Mine\nsteps:\n  a:\n    prompt: Do it.\n")
          engine = instance_double(Workspace::WorkflowEngine, render: {"workflow" => "mine", "step" => "a", "workspace" => nil, "worktree" => "/w", "inputs" => {}, "gate" => nil, "packs" => [], "instructions" => "/i", "in_checkout" => true, "text" => "Do it.\n", "run" => "wr_1", "artifacts_dir" => "/a"})
          command = Workspace::Commands::Workflow.new(lint: nil, catalog: Workspace::WorkflowCatalog.new(config: instance_double(Workspace::Config, workflows_dir: "/nonexistent/workflows", builtin_workflows_dir: Workspace::Config.new.builtin_workflows_dir)), engine: engine, status: nil, store: nil, panes: nil, files: nil, run_files: nil, process_tree: nil, lock_holder: nil, output: out)
          cli = build_test_cli(workflow_command: command, output: out, error_output: err)[0]

          cli.run(["workflow", "render", path, "a", "--json"])

          doc = JSON.parse(out.string)
          expect(doc).to include("workflow" => "mine", "step" => "a", "text" => "Do it.\n")
        end
      end
    end

    context "graph --run" do
      let(:out) { StringIO.new }
      let(:err) { StringIO.new }
      let(:root) { Dir.mktmpdir }
      let(:snapshot_client) { instance_double(Workspace::AgentSnapshotClient, fetch: {"panes" => []}) }
      let(:looped_text) { File.read(File.join(PROJECT_ROOT, "spec/fixtures/workflow_runs/looped_twice.json")) }
      let(:real_cli) do
        FileUtils.mkdir_p(File.join(root, "global"))
        File.write(File.join(root, "global", "rpiv.yml"), "title: Changed since\nsteps:\n  only:\n    prompt: Do it.\n")
        FileUtils.mkdir_p(File.join(root, "runs"))
        File.write(File.join(root, "runs", "wr_simulated.json"), looped_text)
        store = Workspace::WorkflowRunStore.new(dir: File.join(root, "runs"), archive_dir: File.join(root, "archive"))
        catalog = Workspace::WorkflowCatalog.new(config: instance_double(Workspace::Config, workflows_dir: File.join(root, "global"), builtin_workflows_dir: Workspace::Config.new.builtin_workflows_dir))
        status = Workspace::WorkflowStatus.new(store: store, panes: instance_double(Workspace::WorkflowPanes, pane_of: "%sim", alive?: true, daemon_running?: true), snapshot_client: snapshot_client,
          ask_store_for: ->(_) { instance_double(Workspace::AskStore, list: []) }, gate_note: instance_double(Workspace::WorkflowGateNote, find: nil))
        command = Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, engine: nil, status: status, store: store, panes: nil, files: nil, run_files: nil, process_tree: nil, lock_holder: nil, output: out)
        build_test_cli(workflow_command: command, output: out, error_output: err)[0]
      end

      after { FileUtils.remove_entry(root) }

      it "prints one line of marks starting with the workflow id for --format line" do
        real_cli.run(["workflow", "graph", "rpiv", "--run", "wr_simulated", "--format", "line"])

        expect(out.string.lines.size).to eq(1)
        expect(out.string).to eq("rpiv ✓ ✓ ✓ ✓ ▶\n")
      end

      it "refuses --format line with --watch, with usage" do
        expect { real_cli.run(["workflow", "graph", "rpiv", "--run", "wr_simulated", "--format", "line", "--watch"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(out.string + err.string).to include("--watch draws ascii")
      end

      it "refuses --json with --format line" do
        expect { real_cli.run(["workflow", "graph", "rpiv", "--run", "wr_simulated", "--json", "--format", "line"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(out.string + err.string).to include("--json prints the graph as json")
      end

      it "draws the looped run as mermaid exactly like the golden" do
        real_cli.run(["workflow", "graph", "rpiv", "--run", "wr_simulated", "--format", "mermaid"])

        expect(out.string).to eq(File.read(File.join(PROJECT_ROOT, "spec/fixtures/workflow_graph_golden/rpiv-looped.mmd")))
      end

      it "draws the stored definition even when the catalog's file now differs" do
        real_cli.run(["workflow", "graph", "rpiv", "--json"])
        expect(JSON.parse(out.string)["graph"]["nodes"].map { |node| node["id"] }).to eq(%w[.start only .end])
        out.truncate(0)
        out.rewind

        real_cli.run(["workflow", "graph", "rpiv", "--run", "wr_simulated", "--json"])

        nodes = JSON.parse(out.string)["graph"]["nodes"]
        expect(nodes.map { |node| node["id"] }).to eq(%w[.start research plan plan.gate implement verify .end])
        expect(nodes.find { |node| node["id"] == "implement" }).to include("state" => "passed", "passes" => 3, "attempts" => 3)
        expect(JSON.parse(out.string).keys).to eq(%w[schema_version ok graph])
      end

      describe "now, over the run fixtures the engine wrote" do
        # Pairs of (node mark, now.waiting_on) the plan allows; see the plan's open questions.
        let(:pairs) do
          {"current" => %w[agent ci person], "waiting" => %w[lock agent person]}
        end

        def now_nodes(fixture)
          cli = real_cli
          text = File.read(File.join(PROJECT_ROOT, "spec/fixtures/workflow_runs/#{fixture}.json"))
          File.write(File.join(root, "runs", "wr_simulated.json"), text)
          cli.run(["workflow", "graph", "demo", "--run", "wr_simulated", "--json"])
          JSON.parse(out.string)["graph"]["nodes"].select { |node| node.key?("now") }
        end

        {"retry_backoff" => ["test", "waiting"], "reviewing" => ["build", "current"], "running_attempt" => ["build", "current"]}.each do |fixture, (step, mark)|
          it "puts now on step #{step}, marked #{mark}, for #{fixture}.json, with a waiting_on the mark allows" do
            carriers = now_nodes(fixture)

            expect(carriers.map { |node| node["id"] }).to eq([step])
            expect(carriers.first["state"]).to eq(mark)
            expect(pairs.fetch(mark)).to include(carriers.first["now"]["waiting_on"])
          end
        end

        it "puts now on the passed step node build, not its waiting gate node, with person and waiting_you, for waiting_gate.json" do
          carriers = now_nodes("waiting_gate")
          now = carriers.first["now"]

          expect(carriers.map { |node| [node["id"], node["state"]] }).to eq([["build", "passed"]])
          expect(now).to include("waiting_on" => "person")
          expect(now["reason"]["code"]).to eq("waiting_you")
        end

        it "names the backoff's agent for retry_backoff.json" do
          now = now_nodes("retry_backoff").first["now"]

          expect(now).to include("waiting_on" => "agent")
          expect(now["reason"]["code"]).to eq("retry_backoff")
        end

        %w[completed cancelled].each do |fixture|
          it "puts now on no node for #{fixture}.json" do
            expect(now_nodes(fixture)).to eq([])
          end
        end
      end

      it "exits 1 with unknown_run for an unknown run" do
        expect { real_cli.run(["workflow", "graph", "rpiv", "--run", "wr_nope", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(out.string + err.string).to include("unknown_run")
      end

      it "exits 1 with usage for a run of another workflow" do
        expect { real_cli.run(["workflow", "graph", "demo", "--run", "wr_simulated", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(out.string + err.string).to include("usage").and include("rpiv")
      end
    end

    context "trace" do
      let(:root) { Dir.mktmpdir }
      let(:out) { StringIO.new }
      let(:err) { StringIO.new }
      let(:real_cli) do
        FileUtils.mkdir_p(File.join(root, "runs"))
        File.write(File.join(root, "runs", "wr_simulated.json"), File.read(File.join(PROJECT_ROOT, "spec/fixtures/workflow_runs/looped_twice.json")))
        store = Workspace::WorkflowRunStore.new(dir: File.join(root, "runs"), archive_dir: File.join(root, "archive"))
        command = Workspace::Commands::Workflow.new(lint: nil, catalog: nil, engine: nil, status: nil, store: store, panes: nil, files: nil, run_files: nil, process_tree: nil, lock_holder: nil,
          trace: Workspace::WorkflowTrace.new, output: out)
        build_test_cli(workflow_command: command, output: out, error_output: err)[0]
      end

      after { FileUtils.remove_entry(root) }

      it "prints the trace document with --json" do
        real_cli.run(["workflow", "trace", "wr_simulated", "--json"])

        doc = JSON.parse(out.string)
        expect(doc).to include("ok" => true, "run" => "wr_simulated")
        expect(doc.keys).to include("trace_id", "transitions", "spans", "totals", "warnings")
      end

      it "prints text and a table without a process" do
        real_cli.run(["workflow", "trace", "wr_simulated"])
        expect(out.string).to include("Run wr_simulated")
        out.truncate(0)
        out.rewind

        real_cli.run(["workflow", "trace", "wr_simulated", "--table"])
        expect(out.string.lines.first.split).to eq(%w[N TS KIND STEP#ATTEMPT FROM TO ACTOR VIA CAUSE REASON DURATION TOKENS])
      end

      it "exits 1 with unknown_run for an unknown run" do
        expect { real_cli.run(["workflow", "trace", "wr_nope", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(out.string + err.string).to include("unknown_run")
      end
    end

    context "recover" do
      it "routes to the command with dry_run and a launch block, and prints one action document" do
        cli.run(["workflow", "recover", "--dry-run", "--json"])

        name, kw = workflow_command.calls.last
        expect(name).to eq(:recover)
        expect(kw).to include(dry_run: true)
        expect(kw[:launch]).to respond_to(:call)
        expect(JSON.parse(output.string)).to include("action" => "workflow recover", "status" => "dry_run", "results" => [])
      end
    end

    context "start" do
      let(:start_command) { CLITestHelpers::FakeWorkflowStartCommand.new }
      let(:built) { build_test_cli(workflow_command: workflow_command, workflow_start_command: start_command, project_config: project_config, project_detector: detector, working_dir: "/some/dir") }

      it "routes --ref with no ID, and refuses it beside an ID, a REF or --prompt" do
        cli.run(["workflow", "start", "--ref", "#123", "--dry-run", "--force"])
        expect(start_command.calls.last).to include(id: nil, ref: "#123", route: true, dry_run: true, force: true)

        [["rpiv", "--ref", "PROJ-1"], ["--ref", "PROJ-1", "rpiv"], ["--ref", "PROJ-1", "--prompt", "x"], ["--ref", " "]].each do |args|
          expect { cli.run(["workflow", "start", *args]) }.to raise_error(FakeSystemExit)
        end
        expect(start_command.calls.size).to eq(1)
        expect(error_output.string).to include("--ref takes the place of", "--prompt has no kind", "--ref needs a REF")
      end

      it "keeps the routing line off stdout under --ref --json: one document" do
        raw = StringIO.new
        gate = Workspace::OutputGate.new(raw)
        err = StringIO.new
        routing = AnnouncingWorkflowStartCommand.new(gate, "Routing PROJ-1 (jira) to rpiv, this project's default for jira.")
        routing.row = {"workspace" => nil, "outcome" => "dry_run", "reason" => nil, "message" => "Would.", "routed" => {"ref" => "PROJ-1", "kind" => "jira", "workflow" => "rpiv", "source" => "default", "scope" => "project", "key" => "workflows.by_ref.jira"}}
        json_cli, = build_test_cli(workflow_command: workflow_command, workflow_start_command: routing, project_config: project_config, project_detector: detector, working_dir: "/some/dir", output: gate, error_output: err)

        json_cli.run(["workflow", "start", "--ref", "PROJ-1", "--dry-run", "--json"])

        doc = JSON.parse(raw.string)
        expect(doc["results"].first["routed"]).to include("workflow" => "rpiv", "scope" => "project")
        expect(err.string).to include("Routing PROJ-1")
      end

      it "refuses --ref with another subcommand" do
        expect { cli.run(["workflow", "run", "rpiv", "--ref", "PROJ-1"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).to include("--ref is for `workflow start")
      end

      it "refuses --project after --prompt TEXT as a flag of another subcommand" do
        expect { cli.run(["workflow", "start", "rpiv", "--prompt", "add a script", "--project"]) }.to raise_error(FakeSystemExit)

        expect(error_output.string).to include("--project is for `workflow status`, `workflow stats`, `workflow compare` and `workflow insights`.")
        expect(start_command.calls).to be_empty
      end

      it "needs a REF or --prompt" do
        expect { cli.run(["workflow", "start"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).to match(/needs a REF.*--prompt/)
        expect(start_command.calls).to be_empty
      end

      it "passes an input-only start with the workflow named through to the start command" do
        cli.run(["workflow", "start", "rpiv", "--input", "pr=12", "--dry-run"])

        expect(start_command.calls.size).to eq(1)
        expect(start_command.calls.last).to include(positional: "rpiv", inputs: {"pr" => "12"})
      end

      it "passes an input-only start from a --file definition through to the start command" do
        cli.run(["workflow", "start", "--file", "./rpiv.yml", "--input", "pr=12", "--dry-run"])

        expect(start_command.calls.size).to eq(1)
        expect(start_command.calls.last).to include(file: "./rpiv.yml", inputs: {"pr" => "12"})
      end

      it "refuses --name and --pane" do
        expect { cli.run(["workflow", "start", "rpiv", "PROJ-1", "--name", "ws"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).to include("--name is for `workflow run`")
        expect { cli.run(["workflow", "start", "rpiv", "PROJ-1", "--pane", "%1"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).to include("--pane is for `workflow run`")
        expect(start_command.calls).to be_empty
      end

      it "refuses a start-only flag with workflow run" do
        expect { cli.run(["workflow", "run", "rpiv", "--prompt", "x"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).to include("--prompt is for `workflow start")
        expect { cli.run(["workflow", "run", "rpiv", "--slug"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).to include("--slug is for `workflow start")
        expect(workflow_command.calls).to be_empty
      end

      it "no longer refuses --headless and --prompt-timeout on workflow run, but still --agent-kind" do
        expect { cli.run(["workflow", "run", "rpiv", "--headless"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).to include("no workflow run command was wired")
        expect(error_output.string).not_to include("is for `workflow start")
        error_output.truncate(0)
        expect { cli.run(["workflow", "run", "rpiv", "--headless", "--agent-kind", "codex"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).to include("--agent-kind is for `workflow start")
        expect(workflow_command.calls).to be_empty
      end

      it "refuses --force with workflow run and remove" do
        expect { cli.run(["workflow", "run", "rpiv", "--force"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).to include("--force is for `workflow start")
        expect { cli.run(["workflow", "remove", "rpiv", "--force"]) }.to raise_error(FakeSystemExit)
        expect(workflow_command.calls).to be_empty
      end

      it "prints a refusal's warnings once on stderr in text mode, and leaves them to the document under --json" do
        start_command.error = Workspace::Error.new("Needs task.", code: "input_required", details: {"warnings" => ["\"rpvi\" is not a known workflow"]})

        expect { cli.run(["workflow", "start", "rpvi", "--dry-run"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string.scan("Warning: \"rpvi\" is not a known workflow").size).to eq(1)

        error_output.truncate(0)
        expect { cli.run(["workflow", "start", "rpvi", "--dry-run", "--json"]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).not_to include("Warning:")
      end
    end

    it "adds a definition from stdin end to end, then refuses a second add with workflow_exists" do
      Dir.mktmpdir do |dir|
        config = instance_double(Workspace::Config, workflows_dir: File.join(dir, "home", "workflows"), builtin_workflows_dir: File.join(dir, "builtin"), workspace_projects_dir: File.join(dir, "no-projects"))
        catalog = Workspace::WorkflowCatalog.new(config: config)
        text = "title: Ship\nsteps:\n  plan:\n    prompt: Plan.\n"
        command = Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, files: Workspace::WorkflowFiles.new(config: config, catalog: catalog),
          engine: nil, status: nil, store: nil, panes: nil, run_files: nil, process_tree: nil, lock_holder: nil, output: StringIO.new, input: StringIO.new(text))
        real_cli, out = build_test_cli(workflow_command: command)

        real_cli.run(["workflow", "add", "ship", "-", "--json"])
        row = JSON.parse(out.string)["results"].first
        expect(row).to include("outcome" => "added", "workflow" => "ship", "path" => File.join(dir, "home", "workflows", "ship.yml"),
          "sha256" => Digest::SHA256.hexdigest(text))
        expect(File.read(row["path"])).to eq(text)

        out.truncate(0)
        out.rewind
        File.write(File.join(dir, "again.yml"), text)
        expect { real_cli.run(["workflow", "add", "ship", File.join(dir, "again.yml"), "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(JSON.parse(out.string.lines.last)).to include("ok" => false, "code" => "workflow_exists")
      end
    end

    it "updates a definition end to end, then answers stale_workflow with the current sha256 for a second update from the old one" do
      Dir.mktmpdir do |dir|
        home = File.join(dir, "home", "workflows")
        FileUtils.mkdir_p(home)
        old_text = "title: Old\nsteps:\n  plan:\n    prompt: Old.\n"
        text = "title: Ship\nsteps:\n  plan:\n    prompt: Plan.\n"
        File.write(File.join(home, "ship.yml"), old_text)
        config = instance_double(Workspace::Config, workflows_dir: home, builtin_workflows_dir: File.join(dir, "builtin"), workspace_projects_dir: File.join(dir, "no-projects"))
        catalog = Workspace::WorkflowCatalog.new(config: config)
        command = Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, files: Workspace::WorkflowFiles.new(config: config, catalog: catalog),
          engine: nil, status: nil, store: nil, panes: nil, run_files: nil, process_tree: nil, lock_holder: nil, output: StringIO.new, input: StringIO.new(text))
        real_cli, out = build_test_cli(workflow_command: command)
        old_sha = Digest::SHA256.hexdigest(old_text)

        real_cli.run(["workflow", "update", "ship", "-", "--if-sha256", old_sha, "--json"])
        row = JSON.parse(out.string)["results"].first
        expect(row).to include("outcome" => "updated", "workflow" => "ship", "sha256" => Digest::SHA256.hexdigest(text))
        expect(File.read(File.join(home, "ship.yml"))).to eq(text)

        out.truncate(0)
        out.rewind
        File.write(File.join(dir, "again.yml"), text)
        expect { real_cli.run(["workflow", "update", "ship", File.join(dir, "again.yml"), "--if-sha256", old_sha, "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(JSON.parse(out.string.lines.last)).to include("ok" => false, "code" => "stale_workflow", "details" => include("sha256" => Digest::SHA256.hexdigest(text)))
        expect(File.read(File.join(home, "ship.yml"))).to eq(text)
      end
    end

    it "removes a definition end to end, refuses with confirmation_required under --no-input, and answers cancelled on a declined prompt" do
      Dir.mktmpdir do |dir|
        home = File.join(dir, "home", "workflows")
        FileUtils.mkdir_p(home)
        File.write(File.join(home, "ship.yml"), "title: Ship\nsteps:\n  plan:\n    prompt: Plan.\n")
        config = instance_double(Workspace::Config, workflows_dir: home, builtin_workflows_dir: File.join(dir, "builtin"), workspace_projects_dir: File.join(dir, "no-projects"))
        catalog = Workspace::WorkflowCatalog.new(config: config)
        command = Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, files: Workspace::WorkflowFiles.new(config: config, catalog: catalog),
          engine: nil, status: nil, store: nil, panes: nil, run_files: nil, process_tree: nil, lock_holder: nil, output: StringIO.new, input: StringIO.new("n\n"))
        real_cli, out = build_test_cli(workflow_command: command)

        expect { real_cli.run(["workflow", "remove", "ship"]) }.not_to raise_error
        expect(File.exist?(File.join(home, "ship.yml"))).to be(true)

        guarded = Workspace::PromptInput.new(StringIO.new("y\n"), no_input: true)
        unknown_cli, unknown_out = build_test_cli(workflow_command: command, input: guarded)
        expect { unknown_cli.run(["workflow", "remove", "nope", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(JSON.parse(unknown_out.string.lines.last)).to include("ok" => false, "code" => "unknown_workflow")

        no_input_cli, no_input_out = build_test_cli(workflow_command: command, input: Workspace::PromptInput.new(StringIO.new("y\n"), no_input: true))
        expect { no_input_cli.run(["workflow", "remove", "ship", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(JSON.parse(no_input_out.string.lines.last)).to include("ok" => false, "code" => "confirmation_required")
        expect(File.exist?(File.join(home, "ship.yml"))).to be(true)

        real_cli.run(["workflow", "remove", "ship", "--dry-run", "--json"])
        expect(JSON.parse(out.string.lines.last)["results"].first).to include("outcome" => "dry_run", "workflow" => "ship")
        expect(File.exist?(File.join(home, "ship.yml"))).to be(true)

        real_cli.run(["workflow", "remove", "ship", "--yes", "--json"])
        expect(JSON.parse(out.string.lines.last)["results"].first).to include("outcome" => "removed", "workflow" => "ship", "path" => File.join(home, "ship.yml"))
        expect(File.exist?(File.join(home, "ship.yml"))).to be(false)
      end
    end

    it "refuses a negative or non-integer --since as a usage error, as an envelope under --json" do
      ["-1", "x", "1.5", ""].each do |value|
        expect { cli.run(["workflow", "events", "wr_1", "--since", value, "--json"]) }.to raise_error(FakeSystemExit)
        expect(JSON.parse(output.string.lines.last)).to include("ok" => false, "code" => "usage")
        expect(JSON.parse(output.string.lines.last)["error"]).to match(/--since needs a whole number/)
      end
      expect { cli.run(["workflow", "status", "--since", "x"]) }.to raise_error(FakeSystemExit)
      expect(workflow_command.calls.map(&:first)).not_to include(:events)
    end

    it "passes resume --restart-step through and answers its success as one action document with exit 0" do
      cli.run(["workflow", "resume", "wr_1", "--restart-step", "--json"])

      expect(workflow_command.calls.last).to eq([:resume, {run: "wr_1", from: nil, note: nil, pane: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, caller_pane: nil, accept_guard: false, guard_retry: false, restart_step: true}])
      expect(JSON.parse(output.string)).to include("ok" => true, "status" => "ok")
    end

    it "carries the restart hint of a plain resume in the --json envelope's result" do
      hint = "This step's agent looks gone. To close its attempt and start it again in a fresh conversation, run `workspace workflow resume wr_1 --restart-step`."
      workflow_command.row = workflow_command.row.merge("hint" => hint)

      cli.run(["workflow", "resume", "wr_1", "--json"])

      expect(JSON.parse(output.string)["results"].first).to include("hint" => hint)
    end

    %w[step_still_working no_open_attempt attempts_spent budget_spent].each do |code|
      it "answers a --restart-step refused with #{code} as a failure envelope with that code and exit 1" do
        workflow_command.error = Workspace::Error.new("Refused.", code: code)

        expect { cli.run(["workflow", "resume", "wr_1", "--restart-step", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(JSON.parse(output.string.lines.last)).to include("ok" => false, "code" => code)
      end
    end

    it "refuses --restart-step with another way to resume, or on another subcommand, as a usage envelope" do
      [%w[resume wr_1 --restart-step --from plan], %w[resume wr_1 --restart-step --accept-guard --note x], %w[resume wr_1 --restart-step --retry],
        %w[resume wr_1 --restart-step --extra-rounds 1], %w[cancel wr_1 --restart-step]].each do |args|
        expect { cli.run(["workflow", *args, "--json"]) }.to raise_error(FakeSystemExit)
        expect(JSON.parse(output.string.lines.last)).to include("ok" => false, "code" => "usage")
      end
      expect(workflow_command.calls).to be_empty
    end

    it "refuses --id outside validate" do
      expect { cli.run(["workflow", "add", "ship", "x.yml", "--id", "other"]) }.to raise_error(FakeSystemExit)
      expect(workflow_command.calls).to eq([])
    end

    it "reports what a dirty checkout refused a dry run with, in the error document" do
      workflow_command.error = Workspace::Error.new("not clean", code: "dirty_worktree",
        details: {"path" => "/work/api", "guard" => "tracked_changed", "files" => ["a.rb"]})

      expect { cli.run(["workflow", "run", "investigate", "--name", "api", "--dry-run", "--json"]) }.to raise_error(FakeSystemExit)

      document = JSON.parse(output.string.lines.last)
      expect(document).to include("ok" => false, "code" => "dirty_worktree")
      expect(document["details"]).to eq("path" => "/work/api", "guard" => "tracked_changed", "files" => ["a.rb"])
    end

    it "fails an unknown --name with unknown_workspace, starting nothing" do
      expect { cli.run(["workflow", "run", "rpiv", "--name", "nope", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }

      expect(JSON.parse(output.string)).to include("ok" => false, "code" => "unknown_workspace")
      expect(workflow_command.calls).to be_empty
    end

    it "refuses an --input that is not KEY=VALUE, and a run with no workspace" do
      expect { cli.run(["workflow", "run", "rpiv", "--input", "task"]) }.to raise_error(FakeSystemExit)
      expect(error_output.string).to include('--input takes KEY=VALUE, got "task".')

      allow(detector).to receive(:detect).and_return(nil)
      expect { cli.run(["workflow", "run", "rpiv"]) }.to raise_error(FakeSystemExit)
      expect(error_output.string).to include("workflow run needs a workspace: pass --name, or run from inside a project.")
      expect(workflow_command.calls).to be_empty
    end

    it "shows where runs stand: this workspace's going runs, a named workspace's, every run, or one run" do
      cli.run(["workflow", "status"])
      cli.run(["workflow", "status", "--name", "api", "--json"])
      cli.run(["workflow", "status", "--all", "--json"])
      cli.run(["workflow", "status", "wr_1"])

      expect(workflow_command.calls.map(&:last).map { |kw| kw.merge(scope: kw[:scope]&.to_h) }).to eq([
        {run: nil, scope: {kind: :workspace, workspace: "detected-ws", project: nil}, json: false, hint: true, table: false, going: false, since: nil},
        {run: nil, scope: {kind: :workspace, workspace: "api", project: nil}, json: true, hint: false, table: false, going: false, since: nil},
        {run: nil, scope: {kind: :all, workspace: nil, project: nil}, json: true, hint: true, table: false, going: false, since: nil},
        {run: "wr_1", scope: nil, json: false, hint: true, table: false, going: false, since: nil}
      ])
    end

    it "shows a project's runs for --project, bare or by name" do
      project = Struct.new(:name, :members).new("my-app", [Struct.new(:workspace).new("detected-ws")])
      catalog = instance_double(Workspace::ProjectCatalog, all: [project], find: project)
      cli, = build_test_cli(workflow_command: workflow_command, project_config: project_config, project_detector: detector, working_dir: "/some/dir", project_catalog: catalog)

      cli.run(["workflow", "status", "--project", "--json"])
      cli.run(["workflow", "status", "--project", "my-app", "--json"])

      expect(workflow_command.calls.map { |_, kw| kw[:scope].project }).to eq([project, project])
      expect(workflow_command.calls.map { |_, kw| kw[:scope].kind }).to eq([:project, :project])
    end

    it "refuses two scopes, and a RUN with any scope" do
      [%w[--name api --all], %w[--name api --project], %w[--project --all]].each do |flags|
        expect { cli.run(["workflow", "status", *flags]) }.to raise_error(FakeSystemExit)
        expect(error_output.string).to include("Give only one of --name, --project and --all.")
      end
      %w[--name=api --project --all].each do |flag|
        expect { cli.run(["workflow", "status", "wr_1", flag]) }.to raise_error(FakeSystemExit)
      end
      expect(error_output.string).to include("workflow status RUN takes no --name, --project or --all")
      expect(workflow_command.calls).to be_empty
    end

    it "refuses --project on the other subcommands, and lists it in the help beside --prompt" do
      expect { cli.run(["workflow", "show", "rpiv", "--project"]) }.to raise_error(FakeSystemExit)
      expect(error_output.string).to include("--project is for `workflow status`, `workflow stats`, `workflow compare` and `workflow insights`.")

      cli.run(["workflow", "--help"])
      expect(output.string).to include("--project [NAME]").and include("--prompt TEXT")
    end

    it "passes --table through, at every scope and for a RUN, and lists it in the help after the scope group" do
      cli.run(["workflow", "status", "--table"])
      cli.run(["workflow", "status", "--all", "--table", "--json"])
      cli.run(["workflow", "status", "wr_1", "--table"])

      expect(workflow_command.calls.map(&:last).map { |kw| kw.values_at(:table, :json) }).to eq([[true, false], [true, true], [true, false]])

      cli.run(["workflow", "status", "--help"])
      expect(output.string).to include("--project [NAME] | --all] [--going | --since DURATION] [--table] [--json]").and include("--table")
    end

    it "passes --needs-me through as the needs_me scope, narrowed by --name, and refuses what it can't combine with" do
      cli.run(["workflow", "status", "--needs-me", "--json"])
      cli.run(["workflow", "status", "--needs-me", "--name", "api"])

      expect(workflow_command.calls.map { |_, kw| [kw[:scope].kind, kw[:scope].workspace, kw[:json]] }).to eq([[:needs_me, nil, true], [:needs_me, "api", false]])

      [%w[--needs-me --all], %w[--needs-me --table], %w[--needs-me wr_1], %w[--needs-me --name api --project]].each do |flags|
        expect { cli.run(["workflow", "status", *flags]) }.to raise_error(FakeSystemExit)
      end
      expect { cli.run(["workflow", "show", "rpiv", "--needs-me"]) }.to raise_error(FakeSystemExit)
      expect(error_output.string).to include("--needs-me is for `workflow status`.")
      expect(workflow_command.calls.size).to eq(2)
    end

    it "exits with the code the status command returns, and with none for no code, 0 or a non-hash" do
      workflow_command.status_result = {exit_code: 3}
      expect { cli.run(["workflow", "status", "--needs-me"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(3) }

      [nil, {exit_code: 0}, "text", 3, {}].each do |result|
        workflow_command.status_result = result
        expect { cli.run(["workflow", "status", "--needs-me"]) }.not_to raise_error
      end
    end

    it "exits 3 for a list with an unreadable run file, through the real status and command" do
      Dir.mktmpdir("cli-needs-me") do |dir|
        store = Workspace::WorkflowRunStore.new(dir: File.join(dir, "runs"), archive_dir: File.join(dir, "archive"))
        FileUtils.mkdir_p(File.join(dir, "runs"))
        File.write(File.join(dir, "runs", "wr_bad.json"), "{not json")
        real_status = Workspace::WorkflowStatus.new(store: store, panes: instance_double(Workspace::WorkflowPanes), snapshot_client: instance_double(Workspace::AgentSnapshotClient),
          ask_store_for: ->(_) {}, gate_note: instance_double(Workspace::WorkflowGateNote))
        real = Workspace::Commands::Workflow.new(lint: nil, catalog: nil, engine: nil, status: real_status, store: store, panes: nil, files: nil, run_files: nil, needs_me: Workspace::WorkflowNeedsMe.new,
          process_tree: nil, lock_holder: nil, output: output)
        real_cli, = build_test_cli(workflow_command: real)

        expect { real_cli.run(["workflow", "status", "--needs-me", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(3) }
        expect(JSON.parse(output.string)).to include("status" => "partial", "unreadable" => 1)
      end
    end

    it "refuses --table on the other subcommands, and with a RUN and a scope flag" do
      expect { cli.run(["workflow", "show", "rpiv", "--table"]) }.to raise_error(FakeSystemExit)
      expect(error_output.string).to include("--table is for `workflow status`, `workflow trace` and `workflow list`.")

      expect { cli.run(["workflow", "status", "wr_1", "--table", "--name", "X"]) }.to raise_error(FakeSystemExit)
      expect(error_output.string).to include("workflow status RUN takes no --name, --project or --all")
      expect(workflow_command.calls).to be_empty
    end

    it "reads --project followed by another flag as a bare project, not as its NAME" do
      project = Struct.new(:name, :members).new("my-app", [Struct.new(:workspace).new("detected-ws")])
      catalog = instance_double(Workspace::ProjectCatalog, all: [project], find: project)
      cli, = build_test_cli(workflow_command: workflow_command, project_config: project_config, project_detector: detector, working_dir: "/some/dir", project_catalog: catalog)

      cli.run(["workflow", "status", "--project", "--json"])

      expect(catalog).not_to have_received(:find).with("--json")
      expect(workflow_command.calls.map(&:last)).to contain_exactly(a_hash_including(json: true, scope: have_attributes(kind: :project, project: project)))
    end

    it "answers not_in_workspace outside a workspace, in JSON too, and exits 1" do
      allow(detector).to receive(:detect).and_return(nil)

      expect { cli.run(["workflow", "status", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
      expect(JSON.parse(output.string)).to include("ok" => false, "code" => "not_in_workspace")
      expect(workflow_command.calls).to be_empty
    end

    it "prints what a resumed run waits for under --json, in the result" do
      waits = {"kind" => "parked", "pane" => "%5", "expires_at" => "2026-10-04T14:00:00Z", "text" => "The run waits."}
      workflow_command.row = {"workspace" => "app", "outcome" => "parked", "reason" => nil, "message" => nil, "run" => {"id" => "wr_1"}, "waits" => waits}

      cli.run(["workflow", "resume", "wr_1", "--json"])

      expect(JSON.parse(output.string)["results"].first).to include("outcome" => "parked", "waits" => waits)
    end

    it "passes --extra-tokens to resume and reject, and refuses a bad one or another verb" do
      cli.run(["workflow", "resume", "wr_1", "--extra-tokens", "250000"])
      cli.run(["workflow", "reject", "wr_1", "--note", "No.", "--extra-tokens=3"])

      expect(workflow_command.calls.map { |call| [call.first, call.last[:extra_tokens]] }).to eq([[:resume, 250_000], [:reject, 3]])
      {["workflow", "resume", "wr_1", "--extra-tokens", "0"] => /--extra-tokens must be a whole number from 1 up, got "0"/,
       ["workflow", "resume", "wr_1", "--extra-tokens", "1e6"] => /--extra-tokens must be a whole number/,
       ["workflow", "approve", "wr_1", "--extra-tokens", "1"] => /--extra-tokens is for `workflow resume` and `workflow reject`/}.each do |argv, message|
        cli, _, error_output = build_test_cli(workflow_command: workflow_command)
        expect { cli.run(argv) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(error_output.string).to match(message)
      end
    end

    it "passes --extra-time to resume and reject in whole seconds, and refuses a bad one or another verb" do
      cli.run(["workflow", "resume", "wr_1", "--extra-time", "2h"])
      cli.run(["workflow", "reject", "wr_1", "--note", "No.", "--extra-time=90"])
      cli.run(["workflow", "resume", "wr_1", "--extra-time", "0.2s"])

      expect(workflow_command.calls.map { |call| [call.first, call.last[:extra_seconds]] }).to eq([[:resume, 7200], [:reject, 90], [:resume, 1]])
      {["workflow", "resume", "wr_1", "--extra-time", "0"] => /--extra-time must be a duration such as 30m or 2h, got "0"/,
       ["workflow", "resume", "wr_1", "--extra-time", "soon"] => /--extra-time must be a duration such as 30m or 2h, got "soon"/,
       ["workflow", "resume", "wr_1", "--extra-time", "9000h"] => /--extra-time is at most 365 days/,
       ["workflow", "approve", "wr_1", "--extra-time", "1h"] => /--extra-time is for `workflow resume` and `workflow reject`/}.each do |argv, message|
        cli, _, error_output = build_test_cli(workflow_command: workflow_command)
        expect { cli.run(argv) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(error_output.string).to match(message)
      end
    end

    it "passes --extra-attempts to resume and reject, and refuses a bad one or another verb" do
      cli.run(["workflow", "resume", "wr_1", "--extra-attempts", "2"])
      cli.run(["workflow", "reject", "wr_1", "--note", "No.", "--extra-attempts=3"])

      expect(workflow_command.calls.map { |call| [call.first, call.last[:extra_attempts]] }).to eq([[:resume, 2], [:reject, 3]])
      {["workflow", "resume", "wr_1", "--extra-attempts", "0"] => /--extra-attempts must be a whole number from 1 up, got "0"/,
       ["workflow", "resume", "wr_1", "--extra-attempts", "x"] => /--extra-attempts must be a whole number/,
       ["workflow", "approve", "wr_1", "--extra-attempts", "1"] => /--extra-attempts is for `workflow resume` and `workflow reject`/}.each do |argv, message|
        cli, _, error_output = build_test_cli(workflow_command: workflow_command)
        expect { cli.run(argv) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(error_output.string).to match(message)
      end
    end

    it "passes --extra-rounds to resume, and refuses a bad one or another verb" do
      cli.run(["workflow", "resume", "wr_1", "--extra-rounds", "2"])

      expect(workflow_command.calls.map { |call| [call.first, call.last[:extra_rounds]] }).to eq([[:resume, 2]])
      {["workflow", "resume", "wr_1", "--extra-rounds", "0"] => /--extra-rounds must be a whole number from 1 up, got "0"/,
       ["workflow", "resume", "wr_1", "--extra-rounds", "-1"] => /--extra-rounds must be a whole number from 1 up/,
       ["workflow", "resume", "wr_1", "--extra-rounds", "x"] => /--extra-rounds must be a whole number/,
       ["workflow", "reject", "wr_1", "--note", "No.", "--extra-rounds", "1"] => /--extra-rounds is for `workflow resume`/}.each do |argv, message|
        cli, _, error_output = build_test_cli(workflow_command: workflow_command)
        expect { cli.run(argv) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(error_output.string).to match(message)
      end
    end

    it "passes --accept-guard, --note and --retry to resume" do
      cli.run(["workflow", "resume", "wr_1", "--accept-guard", "--note", "Rebased by hand."])
      cli.run(["workflow", "resume", "wr_1", "--accept-guard", "--retry", "--note", "Again."])
      cli.run(["workflow", "resume", "wr_1"])

      expect(workflow_command.calls.map { |call| [call.first, call.last.values_at(:accept_guard, :guard_retry, :note)] }).to eq(
        [[:resume, [true, false, "Rebased by hand."]], [:resume, [true, true, "Again."]], [:resume, [false, false, nil]]]
      )
    end

    it "refuses --accept-guard on another verb" do
      expect { cli.run(["workflow", "approve", "wr_1", "--accept-guard", "--note", "x"]) }.to raise_error(FakeSystemExit)
      expect(error_output.string).to include("--accept-guard is for `workflow resume`")
      expect(workflow_command.calls).to be_empty
    end

    it "refuses a bad --step, --attempt or --note-sha256 as a usage error, and moves nothing" do
      {["workflow", "approve", "wr_1", "--attempt", "2"] => /--attempt needs --step/,
       ["workflow", "approve", "wr_1", "--step", "plan", "--attempt", "0"] => /--attempt must be a whole number from 1 up, got "0"/,
       ["workflow", "approve", "wr_1", "--step", "plan", "--attempt", "two"] => /--attempt must be a whole number/,
       ["workflow", "approve", "wr_1", "--note-sha256", "ABC"] => /--note-sha256 must be 64 lowercase hex digits/,
       ["workflow", "approve", "wr_1", "--note-sha256", "A" * 64] => /--note-sha256 must be 64 lowercase hex digits/,
       ["workflow", "reject", "wr_1", "--note", "No.", "--note-sha256", "a" * 64] => /--note-sha256 is for `workflow approve`/,
       ["workflow", "resume", "wr_1", "--step", "plan"] => /--step and --attempt are for `workflow approve` and `workflow reject`/,
       ["workflow", "cancel", "wr_1", "--attempt", "1"] => /--step and --attempt are for/}.each do |argv, message|
        cli, _, error_output = build_test_cli(workflow_command: workflow_command)
        expect { cli.run(argv) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(error_output.string).to match(message)

        cli, output = build_test_cli(workflow_command: workflow_command)
        expect { cli.run(argv + ["--json"]) }.to raise_error(FakeSystemExit)
        expect(JSON.parse(output.string.lines.last)).to include("ok" => false, "code" => "usage")
      end
      expect(workflow_command.calls).to be_empty
    end

    it "refuses a --background-task without a colon, an empty id or a type off the list" do
      ["shell", "shell:", "dream:abc", "shell:a b", ":abc"].each do |value|
        expect { cli.run(["workflow", "advance", "wr_1", "--turn-ended", "--background-task", value]) }.to raise_error(FakeSystemExit)
      end

      expect(error_output.string).to include("--background-task takes TYPE:ID")
      expect(workflow_command.calls).to be_empty
    end

    it "refuses a --turn-started that is not a time" do
      expect { cli.run(["workflow", "advance", "wr_1", "--turn-ended", "--turn-started", "soon"]) }.to raise_error(FakeSystemExit)

      expect(error_output.string).to include('--turn-started takes an ISO 8601 time, got "soon".')
      expect(workflow_command.calls).to be_empty
    end

    it "refuses a --stopped-at that is not a time" do
      expect { cli.run(["workflow", "advance", "wr_1", "--turn-ended", "--stopped-at", "soon"]) }.to raise_error(FakeSystemExit)

      expect(error_output.string).to include('--stopped-at takes an ISO 8601 time, got "soon".')
      expect(workflow_command.calls).to be_empty
    end

    it "emits the command's error envelope under --json, and its message without" do
      workflow_command.error = Workspace::Error.new("Run wr_1 is not waiting at a gate (step plan is running).", code: "gate_not_waiting",
        details: {"run" => "wr_1", "step" => "plan", "state" => "running"})

      expect { cli.run(["workflow", "approve", "wr_1", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
      expect(JSON.parse(output.string)).to include("ok" => false, "code" => "gate_not_waiting",
        "details" => {"run" => "wr_1", "step" => "plan", "state" => "running"})

      expect { cli.run(["workflow", "approve", "wr_1"]) }.to raise_error(FakeSystemExit)
      expect(error_output.string).to include("Run wr_1 is not waiting at a gate")
    end

    it "emits the error envelope and exit 1 for a refused pause and unpause under --json" do
      {"pause" => "already_paused", "unpause" => "not_paused"}.each do |verb, code|
        output.truncate(0)
        output.rewind
        workflow_command.error = Workspace::Error.new("Run wr_1 refused.", code: code, details: {"run_id" => "wr_1"})

        expect { cli.run(["workflow", verb, "wr_1", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(JSON.parse(output.string)).to include("ok" => false, "code" => code)
      end
    end

    it "prints the action document for pause and unpause under --json" do
      workflow_command.row = {"workspace" => "app", "outcome" => "unpaused", "reason" => nil, "message" => nil, "unpaused" => {"action" => "none", "held" => nil}, "run" => {"id" => "wr_1"}}

      cli.run(%w[workflow unpause wr_1 --json])

      document = JSON.parse(output.string)
      expect(document).to include("ok" => true, "action" => "workflow unpause", "status" => "ok")
      expect(document["results"].first).to include("outcome" => "unpaused", "unpaused" => {"action" => "none", "held" => nil})
    end

    it "rejects bad usage, as an envelope under --json" do
      {
        ["workflow"] => /Missing subcommand: list, show, graph, validate, add, update, remove, edit, install, uninstall, run, start, render, check, simulate, status, events, files, attempts, trace, audit, stats, compare, insights, learn, sweep, recover, resume, cancel, pause, unpause, approve or reject/,
        ["workflow", "validate"] => /workflow validate needs a PATH, or - for stdin/,
        ["workflow", "events"] => /workflow events needs a RUN id/,
        ["workflow", "files"] => /workflow files needs a RUN id/,
        ["workflow", "attempts"] => /workflow attempts needs a RUN id/,
        ["workflow", "files", "wr_1", "--attempt-of", "plan"] => /--attempt-of is for `workflow attempts RUN`/,
        ["workflow", "show", "--source"] => /workflow show --source needs an ID/,
        ["workflow", "status", "--source"] => /--source is for `workflow show ID`/,
        ["workflow", "run"] => /workflow run needs an ID/,
        ["workflow", "cancel"] => /workflow cancel needs a RUN id/,
        ["workflow", "approve"] => /workflow approve needs a RUN id/,
        ["workflow", "resume"] => /workflow resume needs a RUN id/,
        ["workflow", "reject", "wr_1"] => /workflow reject needs --note TEXT/,
        ["workflow", "reject", "wr_1", "--note", " "] => /workflow reject needs --note TEXT/,
        ["workflow", "status", "wr_1", "extra"] => /Unexpected argument: extra/,
        ["workflow", "add"] => /workflow add needs an ID and a PATH \(or - for stdin\)/,
        ["workflow", "add", "ship"] => /workflow add needs an ID and a PATH/,
        ["workflow", "add", "ship", "a.yml", "extra"] => /Unexpected argument: extra/,
        ["workflow", "update"] => /workflow update needs an ID and a PATH \(or - for stdin\)/,
        ["workflow", "update", "ship"] => /workflow update needs an ID and a PATH/,
        ["workflow", "update", "ship", "a.yml"] => /workflow update needs --if-sha256 SHA/,
        ["workflow", "update", "ship", "a.yml", "--if-sha256", ""] => /workflow update needs --if-sha256 SHA/,
        ["workflow", "update", "ship", "a.yml", "--if-sha256", "abc", "extra"] => /Unexpected argument: extra/,
        ["workflow", "remove"] => /workflow remove needs an ID/,
        ["workflow", "remove", "ship", "extra"] => /Unexpected argument: extra/,
        ["workflow", "show", "rpiv", "extra"] => /Unexpected argument: extra/,
        ["workflow", "validate", "a.yml", "b.yml"] => /Unexpected argument: b\.yml/,
        ["workflow", "cancel", "wr_1", "wr_2"] => /Unexpected argument: wr_2/,
        ["workflow", "run", "rpiv", "--nope"] => /invalid option/
      }.each do |argv, message|
        cli, _, error_output = build_test_cli(workflow_command: workflow_command, project_detector: detector)
        expect { cli.run(argv) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(error_output.string).to match(message)

        cli, output = build_test_cli(workflow_command: workflow_command, project_detector: detector)
        expect { cli.run(argv + ["--json"]) }.to raise_error(FakeSystemExit)
        expect(JSON.parse(output.string.lines.last)).to include("ok" => false, "code" => "usage")
      end
      # The verbs with a defaultable id ask the run resolver when the positional is left out
      # (it answers nil here: no pane binding, no going run); the verb itself is never reached.
      expect(workflow_command.calls.reject { |name, _| name.to_s.start_with?("default_") }).to be_empty
    end

    it "resolves a bound pane's run for a verb given no id" do
      stub_env("TMUX_PANE" => "%5")
      workflow_command.default_run_id = "wr_9"

      cli.run(["workflow", "events"])

      expect(workflow_command.calls).to include([:default_run, {caller_pane: "%5", workspace: "detected-ws", author_only: false}], [:events, {run: "wr_9", since: 0, json: false, follow: false, types: nil, timeout: nil}])
    end

    it "answers an ambiguous checkout with the ambiguous_run envelope" do
      stub_env("TMUX_PANE" => nil)
      command = double("workflow command")
      allow(command).to receive(:default_run).and_raise(Workspace::Error.new("Several workflow runs are going in workspace detected-ws: wr_1, wr_2. Pass the RUN id to name one.",
        code: "ambiguous_run", details: {"workspace" => "detected-ws", "runs" => [{"id" => "wr_2"}, {"id" => "wr_1"}]}))
      built = build_test_cli(workflow_command: command, project_detector: detector)

      expect { built[0].run(["workflow", "cancel", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
      expect(JSON.parse(built[1].string.lines.last)).to include("ok" => false, "code" => "ambiguous_run")
    end

    it "prints help, also from the main help" do
      cli.run(["workflow", "--help"])
      expect(output.string).to include("Usage: workspace workflow list [--table] [--json]").and include("workflow validate PATH|- [--id ID]").and include("workflow add ID PATH|- [--dry-run] [--json]").and include("add, update: check and write no definition").and include("workflow update ID PATH|- --if-sha256 SHA [--dry-run] [--json]").and include("--if-sha256 SHA").and include("workflow events [RUN] [--since N] [--types A,B] [--follow [--timeout DURATION]] [--json]").and include("--since N").and include("workflow files [RUN] [--json]").and include("--id ID").and include("--input KEY=VALUE")
      output.truncate(0)
      output.rewind
      cli.run(["workflow", "status", "--help"])
      expect(output.string).to include("Usage: workspace workflow status [RUN | --name WORKSPACE | --project [NAME] | --all]", "waiting_lock, waiting_you, turn_ended_incomplete")

      cli.run(["help"])
      expect(output.string).to match(/^\s+workflow\s+Run a workflow \(ordered steps, e\.g\. rpiv\)/)
        .and match(/^\s+step\s+For the agent on a workflow step/)
        .and match(/^\s+pipeline\s+Deprecated \(use workflow\)/)
    end
  end

  describe "#run with step" do
    let(:workflow_command) { CLITestHelpers::FakeWorkflowCommand.new }
    let(:built) { build_test_cli(workflow_command: workflow_command) }
    let(:cli) { built[0] }
    let(:output) { built[1] }
    let(:error_output) { built[2] }

    before { stub_env("TMUX_PANE" => "%5") }

    it "passes no pane outside tmux, for the command to refuse" do
      stub_env("TMUX_PANE" => nil)
      workflow_command.error = Workspace::Error.new("This pane is not bound to a workflow run (not inside tmux).", code: "not_bound")

      expect { cli.run(["step", "done", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
      expect(workflow_command.calls).to match([[:step_done, hash_including(pane: nil, run_id: nil, status: "pass", summary: nil, code: nil, step: nil)]])
      expect(JSON.parse(output.string)).to include("ok" => false, "code" => "not_bound")
    end

    it "rejects bad usage, as an envelope under --json" do
      {["step"] => /Missing subcommand: done, status, expect-fail or check-ids/, ["step", "skip"] => /Unknown step subcommand: skip/,
       ["step", "done", "extra"] => /Unexpected argument: extra/}.each do |argv, message|
        cli, _, error_output = build_test_cli(workflow_command: workflow_command)
        expect { cli.run(argv) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
        expect(error_output.string).to match(message)

        cli, output = build_test_cli(workflow_command: workflow_command)
        expect { cli.run(argv + ["--json"]) }.to raise_error(FakeSystemExit)
        expect(JSON.parse(output.string.lines.last)).to include("ok" => false, "code" => "usage")
      end
      expect(workflow_command.calls).to be_empty
    end

    context "status --going and --since" do
      let(:out) { StringIO.new }
      let(:err) { StringIO.new }
      let(:root) { Dir.mktmpdir }
      let(:now) { Time.utc(2026, 1, 10, 12, 0, 0) }
      let(:base) { JSON.parse(File.read(File.join(PROJECT_ROOT, "spec/fixtures/workflow_runs/looped_twice.json"))) }
      let(:real_cli) do
        runs_dir = File.join(root, "runs")
        archive_dir = File.join(root, "archive")
        FileUtils.mkdir_p([runs_dir, archive_dir])
        write_run(runs_dir, "wr_going", "running", nil, "other")
        write_run(archive_dir, "wr_recent", "completed", now - 86_400)
        write_run(archive_dir, "wr_old", "completed", now - (7 * 86_400))
        write_run(archive_dir, "wr_other_recent", "failed", now - 3600, "other")
        store = Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir)
        snapshot_client = instance_double(Workspace::AgentSnapshotClient, fetch: {"panes" => []})
        status = Workspace::WorkflowStatus.new(store: store, panes: instance_double(Workspace::WorkflowPanes, pane_of: "%sim", alive?: true, daemon_running?: true), snapshot_client: snapshot_client,
          ask_store_for: ->(_) { instance_double(Workspace::AskStore, list: []) }, gate_note: instance_double(Workspace::WorkflowGateNote, find: nil))
        command = Workspace::Commands::Workflow.new(lint: nil, catalog: nil, engine: nil, status: status, store: store, panes: nil, files: nil, run_files: nil, process_tree: nil, lock_holder: nil, output: out, clock: -> { now })
        build_test_cli(workflow_command: command, output: out, error_output: err)[0]
      end

      def write_run(dir, id, state, ended, workspace = "simulation")
        run = base.merge("id" => id, "state" => state, "workspace" => workspace, "created_at" => "2026-01-01T00:00:00Z", "ended_at" => ended&.iso8601)
        File.write(File.join(dir, "#{id}.json"), JSON.generate(run))
      end

      def run_ids(*args)
        out.truncate(0)
        out.rewind
        real_cli.run(["workflow", "status", *args, "--json"])
        JSON.parse(out.string)["runs"].map { |row| row["id"] }
      end

      after { FileUtils.remove_entry(root) }

      it "returns only runs still going for --all --going" do
        expect(run_ids("--all", "--going")).to eq(["wr_going"])
      end

      it "adds the runs that ended within the window and drops older ones for --all --since" do
        expect(run_ids("--all", "--since", "2d")).to contain_exactly("wr_going", "wr_recent", "wr_other_recent")
      end

      it "applies the window at workspace scope too" do
        expect(run_ids("--name", "simulation", "--since", "2d")).to eq(["wr_recent"])
        expect(run_ids("--name", "simulation", "--since", "30d")).to contain_exactly("wr_recent", "wr_old")
      end
    end
  end
end
