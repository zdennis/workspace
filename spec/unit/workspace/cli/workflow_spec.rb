require "spec_helper"
require "stringio"
require "json"

RSpec.describe Workspace::CLI::Workflow do
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:workflow_command) { CLITestHelpers::FakeWorkflowCommand.new }
  let(:start_command) { CLITestHelpers::FakeWorkflowStartCommand.new }
  let(:workflow_project) { RecordingWorkflowProject.new(workspace: "app", projects: {"/src/app" => "app"}) }
  let(:status_scope) { RecordingStatusScope.new }
  let(:project_config) { CLITestHelpers::FakeProjectConfig.new("app" => "/src/app", "web" => "/src/web") }
  let(:project_detector) { RecordingProjectDetector.new("/src/app" => "app") }
  let(:git) { FakeGit.new(root: "/src/repo") }
  let(:input) { Workspace::PromptInput.new(StringIO.new) }
  let(:config) { Workspace::Config.new(workspace_dir: "/home/me/.config/workspace") }
  let(:headless) { false }

  def family(**overrides)
    names = Workspace::CLI::Names.new(project_config: project_config, project_detector: project_detector, lineage: LineageSupport.lineage, working_dir: "/src/app")
    described_class.new(workflow_command: workflow_command, workflow_start_command: start_command, workflow_project: workflow_project,
      config: config, project_config: project_config, project_detector: project_detector, git: git,
      launch_mode: CLITestHelpers.launch_mode(headless: headless), common: Workspace::CLI::Common.new, names: names, input: input,
      working_dir: "/src/app", launcher: double("launcher"), status_scope: overrides.fetch(:status_scope, status_scope), **overrides.except(:status_scope))
  end

  def invocation
    Workspace::CLI::Invocation.new(output: out, error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: false, env: {})
  end

  def run(*args, verb: "workflow", **overrides)
    family(**overrides).call(verb, args, invocation)
    nil
  rescue FakeSystemExit => e
    e.status
  end

  describe "workflow recover" do
    let(:command) { double("workflow command") }
    let(:launcher) { double("launcher") }
    let(:result) { {exit_code: 0, results: [], status: "ok", extra: {"next_actions" => []}} }

    before { allow(command).to receive(:recover) { |**_, &launch| (@launch = launch) && result } }

    it "prints the action document with the command's extra" do
      allow(command).to receive(:recover).and_return(result.merge(extra: {"next_actions" => [{"action" => "restore"}], "unreadable_files" => []}))

      expect(run("recover", "--json", workflow_command: command, launcher: launcher)).to be_nil

      expect(JSON.parse(out.string)).to include("action" => "workflow recover", "status" => "ok", "next_actions" => [{"action" => "restore"}], "unreadable_files" => [])
    end

    it "passes dry_run, and false without the flag" do
      run("recover", "--dry-run", workflow_command: command, launcher: launcher)
      expect(command).to have_received(:recover).with(dry_run: true)

      run("recover", workflow_command: command, launcher: launcher)
      expect(command).to have_received(:recover).with(dry_run: false)
    end

    it "hands the command a launch block that launches the missing workspaces through the launcher" do
      allow(launcher).to receive(:launch_missing).and_return({"app" => "no config"})
      run("recover", workflow_command: command, launcher: launcher)

      expect(@launch.call(["app"])).to eq({"app" => "no config"})
      expect(launcher).to have_received(:launch_missing).with(instance_of(Workspace::CLI::Invocation), ["app"])
    end

    it "exits with the result's code: 3 for partial, 1 for failed" do
      {"partial" => 3, "failed" => 1}.each do |status, code|
        allow(command).to receive(:recover).and_return(result.merge(exit_code: code, status: status, results: [{"outcome" => "failed", "run_id" => "wr_1"}]))
        expect(run("recover", "--json", workflow_command: command, launcher: launcher)).to eq(code)
      end
    end

    it "refuses a RUN or --name" do
      expect { run("recover", "wr_1", workflow_command: command, launcher: launcher) }.to raise_error(Workspace::UsageError, /takes no RUN/)
      expect { run("recover", "--name", "app", workflow_command: command, launcher: launcher) }.to raise_error(Workspace::UsageError, /takes no --name/)
    end
  end

  describe "workflow sweep --json" do
    it "puts the command's extra into the action document" do
      actions = [{"action" => "workflow resume", "args" => ["wr_1"], "needs" => [], "why" => "held"}]
      command = double("workflow command")
      allow(command).to receive(:sweep).and_return(exit_code: 0, results: [], status: nil, extra: {"next_actions" => actions})

      run("sweep", "--json", workflow_command: command)

      expect(JSON.parse(out.string)).to include("action" => "workflow sweep", "next_actions" => actions)
    end
  end

  describe "workflow sweep --scheduled" do
    let(:command) { double("workflow command") }

    before { allow(command).to receive(:sweep).and_return(exit_code: 0, results: [], status: nil, extra: {}) }

    it "passes scheduled to the command, and false without the flag" do
      run("sweep", "--scheduled", workflow_command: command)
      expect(command).to have_received(:sweep).with(hash_including(scheduled: true))

      run("sweep", workflow_command: command)
      expect(command).to have_received(:sweep).with(hash_including(scheduled: false))
    end

    it "is refused for another subcommand and with the schedule flags or --budget-only" do
      expect { run("status", "--scheduled") }.to raise_error(Workspace::UsageError, /--scheduled is for `workflow sweep`/)
      expect { run("sweep", "--install", "--scheduled", workflow_command: command) }.to raise_error(Workspace::UsageError, /--scheduled does not go with --install/)
      expect { run("sweep", "--budget-only", "--scheduled", workflow_command: command) }.to raise_error(Workspace::UsageError, /--scheduled does not go with/)
    end
  end

  describe "workflow sweep --budget-only" do
    let(:command) { double("workflow command") }

    before { allow(command).to receive(:sweep).and_return(exit_code: 0, results: [], status: nil, extra: {}) }

    it "passes budget_only to the command, and false without the flag" do
      run("sweep", "--name", "app", "--budget-only", workflow_command: command)
      expect(command).to have_received(:sweep).with(hash_including(name: "app", budget_only: true))

      run("sweep", "--name", "app", workflow_command: command)
      expect(command).to have_received(:sweep).with(hash_including(name: "app", budget_only: false))
    end

    it "is refused for another subcommand and with the schedule flags" do
      expect { run("status", "--budget-only") }.to raise_error(Workspace::UsageError, /--budget-only is for `workflow sweep`/)
      expect { run("sweep", "--install", "--budget-only", workflow_command: command) }.to raise_error(Workspace::UsageError, /--budget-only does not go with --install/)
    end
  end

  describe "workflow help" do
    it "prints the overview with the directories the definitions are read from" do
      run("--help")

      expect(out.string).to include("Usage: workspace workflow")
      expect(out.string).to include("#{config.workflows_dir}/ID.yml")
    end

    it "prints a verb's own page before it parses anything" do
      run("install", "--help", "--bogus")

      expect(out.string).to start_with(Workspace::HelpPages.render(Workspace::HelpPages::WORKFLOW.fetch("install")).first)
      expect(workflow_command.calls).to be_empty
    end
  end

  describe "the readers" do
    it "lists the workflows of the working directory's project" do
      run("list", "--json")

      expect(workflow_command.calls).to eq([[:list, {json: true, table: false, project: "app"}]])
      expect(workflow_project.calls).to eq([[:for_directory, "/src/app"]])
    end

    it "passes --table to list" do
      run("list", "--table")

      expect(workflow_command.calls).to eq([[:list, {json: false, table: true, project: "app"}]])
    end

    it "reads a --name workspace's project for show --source" do
      run("show", "rpiv", "--source", "--name", "web")

      expect(workflow_command.calls).to eq([[:show, {id: "rpiv", json: false, source: true, project: "web"}]])
    end

    it "reads no project without a workflow project resolver" do
      run("list", workflow_project: nil)

      expect(workflow_command.calls).to eq([[:list, {json: false, table: false, project: nil}]])
    end

    it "parses events --since and attempts --attempt-of" do
      run("events", "wr_1", "--since", "4")
      run("attempts", "wr_1", "--attempt-of", "plan")

      expect(workflow_command.calls).to eq([[:events, {run: "wr_1", since: 4, json: false, follow: false, types: nil, timeout: nil}], [:attempts, {run: "wr_1", step: "plan", json: false}]])
    end

    it "parses events --follow and refuses it elsewhere" do
      run("events", "wr_1", "--follow", "--json")

      expect(workflow_command.calls).to eq([[:events, {run: "wr_1", since: 0, json: true, follow: true, types: nil, timeout: nil}]])
      expect { run("status", "--follow") }.to raise_error(Workspace::UsageError, /--follow is for `workflow events RUN`/)
    end

    it "hands stats a --project scope and the --last window in seconds" do
      run("stats", "rpiv", "--project", "app", "--last", "2d")

      expect(status_scope.calls).to eq([[:resolve, {name: nil, project: "app", all: nil, working_dir: "/src/app"}]])
      expect(workflow_command.calls.first).to eq([:stats, {workflow: "rpiv", last: 172_800, last_text: "2d", scope: {resolve: {name: nil, project: "app", all: nil, working_dir: "/src/app"}}, json: false}])
    end

    it "exits with the status command's non-zero code" do
      workflow_command.status_result = {exit_code: 3}

      expect(run("status", "--needs-me")).to eq(3)
      expect(status_scope.calls).to eq([[:resolve_needs_me, {name: nil, project: nil, all: false, working_dir: "/src/app"}]])
    end

    it "passes status --going and a --since duration in seconds to the command" do
      run("status", "--going")
      run("status", "--all", "--since", "2d")

      expect(workflow_command.calls.map { |call| call.last.slice(:going, :since) }).to eq([{going: true, since: nil}, {going: false, since: 172_800}])
    end

    it "refuses a status --since that is not a duration, as usage" do
      expect { run("status", "--since", "soon") }.to raise_error(Workspace::UsageError, /--since needs a duration like 2d, 12h or 90m, got "soon"/)
      expect { run("status", "--since", "0d") }.to raise_error(Workspace::UsageError, /--since must be greater than 0/)
    end

    it "refuses --going and --since with a RUN, with each other and with --needs-me" do
      expect { run("status", "wr_1", "--going") }.to raise_error(Workspace::UsageError, /take no RUN/)
      expect { run("status", "wr_1", "--since", "2d") }.to raise_error(Workspace::UsageError, /take no RUN/)
      expect { run("status", "--going", "--since", "2d") }.to raise_error(Workspace::UsageError, /do not go together/)
      expect { run("status", "--needs-me", "--going") }.to raise_error(Workspace::UsageError, /takes no --going or --since/)
      expect { run("status", "--needs-me", "--since", "2d") }.to raise_error(Workspace::UsageError, /takes no --going or --since/)
      expect { run("events", "wr_1", "--going") }.to raise_error(Workspace::UsageError, /--going is for `workflow status`/)
      expect { run("stats", "rpiv", "--since", "2d") }.to raise_error(Workspace::UsageError, /--since is for `workflow events RUN` and `workflow status`/)
    end

    it "keeps events --since an integer and refuses a duration there as before" do
      run("events", "wr_1", "--since", "5")

      expect(workflow_command.calls.last.last).to include(since: 5)
      expect { run("events", "wr_1", "--since", "2d") }.to raise_error(Workspace::UsageError, /--since needs a whole number of 0 or more, got "2d"/)
    end

    it "parses events --types (repeatable, comma-separated) and --timeout" do
      run("events", "wr_1", "--follow", "--types", "step_done, run_finished", "--types", "gap", "--timeout", "5m")

      expect(workflow_command.calls).to eq([[:events, {run: "wr_1", since: 0, json: false, follow: true, types: %w[step_done run_finished gap], timeout: 300.0}]])
      run("events", "wr_1", "--types", "step_done")
      expect(workflow_command.calls.last[1]).to include(types: %w[step_done], timeout: nil, follow: false)
    end

    it "refuses --timeout without --follow, a bad --timeout, and --types on another subcommand" do
      expect { run("events", "wr_1", "--timeout", "5m") }.to raise_error(Workspace::UsageError, /--timeout is for `workflow events RUN --follow`/)
      expect { run("status", "--follow", "--timeout", "5m") }.to raise_error(Workspace::UsageError, /--follow is for|--timeout is for/)
      expect { run("events", "wr_1", "--follow", "--timeout", "0") }.to raise_error(Workspace::UsageError, /--timeout/)
      expect { run("status", "--types", "x") }.to raise_error(Workspace::UsageError, /--types is for `workflow events RUN`/)
    end

    it "exits 75 for the events command's timeout code" do
      workflow_command.status_result = {exit_code: 75}
      expect(run("events", "wr_1", "--follow", "--timeout", "1m")).to eq(75)
    end

    it "exits with the events command's non-zero code and not for zero" do
      workflow_command.status_result = {exit_code: 1}
      expect(run("events", "wr_1", "--follow")).to eq(1)

      workflow_command.status_result = {exit_code: 0}
      expect(run("events", "wr_1", "--follow")).to be_nil
    end

    it "checks a step at the repository root outside a workspace" do
      run("check", "rpiv", "verify", workflow_project: RecordingWorkflowProject.new)

      expect(workflow_command.calls).to eq([[:check, {id: "rpiv", step: "verify", worktree: "/src/repo", artifacts: nil, json: false, project: nil}]])
    end

    it "finds the workspace through the project detector without a workflow project resolver" do
      run("render", "rpiv", "plan", "--input", "task=a=b", workflow_project: nil)

      expect(project_detector.calls).to eq([[:detect, "/src/app"]])
      expect(workflow_command.calls).to eq([[:render, {id: "rpiv", step: "plan", workspace: "app", worktree: "/src/app", inputs: {"task" => "a=b"}, json: false, project: nil}]])
    end
  end

  describe "list, install and uninstall" do
    it "installs only the source at --source N" do
      run("install", "--source", "2")

      expect(workflow_command.calls).to eq([[:install, {source: 2}]])
    end

    it "installs every source with no argument" do
      run("install")

      expect(workflow_command.calls).to eq([[:install, {source: nil}]])
    end

    it "routes graph with its id, format and project" do
      run("graph", "rpiv", "--format", "dot", "--name", "web")

      expect(workflow_command.calls).to eq([[:graph, {id: "rpiv", format: "dot", json: false, project: "web", run: nil, no_color: false}]])
    end

    it "passes --json and no format when only --json is given" do
      run("graph", "rpiv", "--json")

      expect(workflow_command.calls).to eq([[:graph, {id: "rpiv", format: nil, json: true, project: "app", run: nil, no_color: false}]])
    end

    it "refuses graph without an id" do
      expect { run("graph") }.to raise_error(Workspace::UsageError, "workflow graph needs an ID (see `workspace workflow show`).")
    end

    it "routes graph --run with the run id" do
      run("graph", "rpiv", "--run", "wr_261117123627abcd", "--format", "mermaid")

      expect(workflow_command.calls).to eq([[:graph, {id: "rpiv", format: "mermaid", json: false, project: "app", run: "wr_261117123627abcd", no_color: false}]])
    end

    it "passes watch and the default interval to graph --run --watch" do
      run("graph", "rpiv", "--run", "wr_1", "--watch")

      expect(workflow_command.calls).to eq([[:graph, {id: "rpiv", format: nil, json: false, project: "app", run: "wr_1", watch: true, interval: 2.0, no_color: false}]])
    end

    it "passes --interval and exits with the returned code" do
      workflow_command.status_result = {exit_code: 3}

      expect(run("graph", "rpiv", "--run", "wr_1", "--watch", "--interval", "0.5", "--format", "ascii")).to eq(3)
      expect(workflow_command.calls).to eq([[:graph, {id: "rpiv", format: "ascii", json: false, project: "app", run: "wr_1", watch: true, interval: 0.5, no_color: false}]])
    end

    {
      %w[graph rpiv --watch] => "--watch needs --run RUN: it redraws where a run stands.",
      %w[graph rpiv --run wr_1 --watch --format json] => "--watch redraws a screen and cannot be combined with --json. Drop one of them.",
      %w[graph rpiv --run wr_1 --watch --format dot] => "--watch draws ascii: drop --format dot.",
      %w[graph rpiv --run wr_1 --interval 3] => "--interval needs --watch. Add --watch, or drop --interval.",
      %w[graph rpiv --run wr_1 --watch --interval 0] => "--interval needs a number of seconds above 0, not 0.0.",
      %w[graph rpiv --run wr_1 --watch --interval -1] => "--interval needs a number of seconds above 0, not -1.0.",
      %w[graph rpiv --run wr_1 --watch --interval 1e400] => "--interval needs a number of seconds above 0, not Infinity.",
      %w[show rpiv --watch] => "--watch is for `workflow graph ID --run RUN`.",
      %w[show rpiv --interval 2] => "--interval is for `workflow graph ID --run RUN --watch`."
    }.each do |argv, message|
      it "refuses #{argv.join(" ")}" do
        expect { run(*argv) }.to raise_error(Workspace::UsageError, message)
        expect(workflow_command.calls).to be_empty
      end
    end

    it "refuses --watch with --json as a json error document" do
      expect(run("graph", "rpiv", "--run", "wr_1", "--watch", "--json")).to eq(1)
      expect(workflow_command.calls).to be_empty
    end

    it "refuses --run on another verb" do
      expect { run("show", "rpiv", "--run", "wr_261117123627abcd") }.to raise_error(Workspace::UsageError, "--run is for `workflow graph ID`.")
      expect(workflow_command.calls).to be_empty
    end

    it "refuses --format on another verb" do
      expect { run("show", "rpiv", "--format", "dot") }.to raise_error(Workspace::UsageError, "--format is for `workflow graph ID`.")
      expect(workflow_command.calls).to be_empty
    end

    it "passes --no-color to graph" do
      run("graph", "rpiv", "--no-color")

      expect(workflow_command.calls).to eq([[:graph, {id: "rpiv", format: nil, json: false, project: "app", run: nil, no_color: true}]])
    end

    it "accepts --no-color without --run, which changes nothing there" do
      run("graph", "rpiv", "--no-color", "--format", "ascii")

      expect(workflow_command.calls).to eq([[:graph, {id: "rpiv", format: "ascii", json: false, project: "app", run: nil, no_color: true}]])
    end

    it "refuses --no-color on another verb" do
      expect { run("show", "rpiv", "--no-color") }.to raise_error(Workspace::UsageError, "--no-color is for `workflow graph ID`.")
      expect(workflow_command.calls).to be_empty
    end

    {
      %w[install 2] => "workflow install takes no argument; --source N installs only the Nth source.",
      %w[install --source] => "workflow install --source needs N, the position in workflows.sources (1 is the first).",
      %w[install --source 0] => "--source N is not a position: use a whole number from 1.",
      %w[install --dry-run] => "--dry-run does not apply to `workflow install`.",
      %w[uninstall extra] => "workflow uninstall takes no argument.",
      %w[list --source] => "--source is for `workflow show ID` and `workflow install`."
    }.each do |args, message|
      it "refuses `workflow #{args.join(" ")}`" do
        expect { run(*args) }.to raise_error(Workspace::UsageError, message)
        expect(workflow_command.calls).to be_empty
      end
    end

    it "answers a refused install with --json as one error document and exit 1" do
      status = run("install", "--dry-run", "--json")

      expect(status).to eq(1)
      expect(JSON.parse(out.string)).to include("ok" => false, "code" => "usage", "error" => "--dry-run does not apply to `workflow install`.")
    end

    it "reports uninstall --yes as an action document" do
      run("uninstall", "--yes", "--json")

      document = JSON.parse(out.string)
      expect(document).to include("action" => "workflow uninstall", "status" => "ok")
      expect(document["results"]).to eq([workflow_command.row])
      expect(workflow_command.calls).to eq([[:uninstall, {yes: true, dry_run: false, json: true}]])
    end

    it "reports a declined uninstall as cancelled" do
      run("uninstall", "--json")

      expect(JSON.parse(out.string)).to include("status" => "cancelled", "results" => [])
    end
  end

  describe "the run verbs" do
    it "runs in the --name workspace's checkout" do
      run("run", "rpiv", "--name", "web", "--input", "task=x", "--note", "hi", "--dry-run")

      kind, keywords = workflow_command.calls.first
      expect(kind).to eq(:run)
      expect(keywords).to include(id: "rpiv", workspace: "web", worktree: "/src/web", inputs: {"task" => "x"}, note: "hi", dry_run: true, project: "web", fill_from_branch: true)
    end

    it "passes --file through without an ID" do
      run("run", "--file", "x/flow.yml", "--name", "web", "--dry-run")

      kind, keywords = workflow_command.calls.first
      expect(kind).to eq(:run)
      expect(keywords).to include(id: nil, file: "x/flow.yml", workspace: "web")
    end

    it "refuses --file beside an ID, a second --file or an empty PATH on run" do
      expect { run("run", "rpiv", "--file", "f.yml", "--name", "web") }.to raise_error(Workspace::UsageError, /--file takes the place of the workflow ID/)
      expect { run("run", "--file", "f.yml", "--file", "g.yml", "--name", "web") }.to raise_error(Workspace::UsageError, /given once/)
      expect { run("run", "--file", " ", "--name", "web") }.to raise_error(Workspace::UsageError, /--file needs a PATH/)
    end

    describe "with --headless" do
      let(:headless_command) { double("workflow run headless", call: {"workspace" => "web", "outcome" => "started"}) }
      let(:launcher) { double("launcher", launch: {result: {}}) }

      it "routes to the headless command with the run's keywords and no pane" do
        run("run", "rpiv", "--name", "web", "--input", "task=x", "--note", "hi", "--headless", "--prompt-timeout", "2m", workflow_run_headless_command: headless_command, launcher: launcher)

        expect(headless_command).to have_received(:call).with(hash_including(id: "rpiv", workspace: "web", worktree: "/src/web", inputs: {"task" => "x"}, note: "hi", dry_run: false, prompt_timeout: 120, launch: instance_of(Proc), fill_from_branch: true)) { |kw| expect(kw).not_to have_key(:pane) }
        expect(workflow_command.calls).to be_empty
      end

      it "launches headless with packs composed, and --no-packs turned on" do
        run("run", "rpiv", "--name", "web", "--headless", "--no-packs", "--prompt-timeout", "30s", workflow_run_headless_command: headless_command, launcher: launcher)
        launch = nil
        expect(headless_command).to have_received(:call) { |**kw| launch = kw[:launch] }
        launch.call("web")

        expect(launcher).to have_received(:launch).with(instance_of(Workspace::CLI::Invocation), ["web"], headless: true, with_packs: true, no_packs: true, prompt_timeout: 30)
      end

      it "passes no_packs false without --no-packs" do
        run("run", "rpiv", "--name", "web", "--headless", workflow_run_headless_command: headless_command, launcher: launcher)
        headless_command.tap { |c| expect(c).to have_received(:call) { |**kw| kw[:launch].call("web") } }

        expect(launcher).to have_received(:launch).with(anything, ["web"], headless: true, with_packs: true, no_packs: false, prompt_timeout: nil)
      end

      it "passes --dry-run to the headless command" do
        run("run", "rpiv", "--name", "web", "--headless", "--dry-run", workflow_run_headless_command: headless_command, launcher: launcher)

        expect(headless_command).to have_received(:call).with(hash_including(dry_run: true))
      end

      it "keeps the plain call without --headless, or with --no-headless" do
        run("run", "rpiv", "--name", "web", "--no-headless", workflow_run_headless_command: headless_command)

        expect(workflow_command.calls.first.last).to include(id: "rpiv", workspace: "web", pane: nil)
        expect(headless_command).not_to have_received(:call)
      end

      it "refuses --pane, and the headless-only flags without --headless" do
        expect { run("run", "rpiv", "--headless", "--pane", "%1", workflow_run_headless_command: headless_command) }.to raise_error(Workspace::UsageError, "--pane names a pane that exists; --headless finds or starts one.")
        expect { run("run", "rpiv", "--prompt-timeout", "1m") }.to raise_error(Workspace::UsageError, "--prompt-timeout is for `workflow run --headless`.")
        expect { run("run", "rpiv", "--no-packs") }.to raise_error(Workspace::UsageError, "--no-packs is for `workflow run --headless`.")
      end

      it "still refuses --agent-kind, even beside --headless" do
        expect { run("run", "rpiv", "--headless", "--agent-kind", "codex", workflow_run_headless_command: headless_command) }.to raise_error(Workspace::UsageError, /--agent-kind is for `workflow start/)
      end

      it "refuses --no-packs on other verbs" do
        expect { run("status", "--no-packs") }.to raise_error(Workspace::UsageError, "--no-packs is for `workflow run --headless`.")
      end

      it "refuses --headless when no command was wired" do
        expect { run("run", "rpiv", "--headless") }.to raise_error(Workspace::Error, /no workflow run command was wired/)
      end
    end

    it "exits 1 when the run's row failed" do
      workflow_command.row = {"workspace" => "app", "outcome" => "failed"}

      expect(run("run", "rpiv")).to eq(1)
    end

    it "starts a workflow headless as the launch mode decides, with its warnings on stderr" do
      start_command.row = {"workspace" => "app.worktree-x", "outcome" => "started", "warnings" => ["Branch \e[31mx\e[0m"]}

      run("start", "rpiv", "PROJ-1", "--slug")

      expect(start_command.calls).to eq([{id: "rpiv", ref: "PROJ-1", positional: nil, route: false, prompt: nil, branch: nil, slug: true, inputs: {},
                                          note: nil, base: nil, headless: false, agent_kind: nil, prompt_timeout: nil, dry_run: false, force: false, file: nil}])
      expect(err.string).to eq("Warning: Branch \\e[31mx\\e[0m\n")
    end

    it "passes --file through, taking the lone positional as the REF" do
      run("start", "--file", "x/flow.yml", "PROJ-1")

      expect(start_command.calls.first).to include(file: "x/flow.yml", ref: "PROJ-1", id: nil, positional: nil, route: false)
    end

    it "passes --file through with --prompt and no REF" do
      run("start", "--file", "x/flow.yml", "--prompt", "add a hello script")

      expect(start_command.calls.first).to include(file: "x/flow.yml", prompt: "add a hello script", ref: nil, id: nil, route: false)
    end

    it "refuses --file beside an ID and a REF, --ref, a second --file or an empty PATH" do
      expect { run("start", "--file", "f.yml", "rpiv", "PROJ-1") }.to raise_error(Workspace::UsageError, /--file takes the place of the workflow ID/)
      expect { run("start", "--file", "f.yml", "--ref", "PROJ-1") }.to raise_error(Workspace::UsageError, /--file and --ref both pick/)
      expect { run("start", "--file", "f.yml", "--file", "g.yml", "PROJ-1") }.to raise_error(Workspace::UsageError, /given once/)
      expect { run("start", "--file", " ", "PROJ-1") }.to raise_error(Workspace::UsageError, /--file needs a PATH/)
    end

    it "refuses --file for another subcommand" do
      %w[render check].each do |verb|
        expect { run(verb, "rpiv", "plan", "--file", "f.yml") }.to raise_error(Workspace::UsageError, "--file is for `workflow start` and `workflow run`.")
      end
      expect { run("status", "--file", "f.yml") }.to raise_error(Workspace::UsageError, "--file is for `workflow start` and `workflow run`.")
    end

    it "refuses --name for workflow start" do
      expect { run("start", "rpiv", "--name", "app") }.to raise_error(Workspace::UsageError, "workflow start makes its own workspace: --name is for `workflow run`.")
    end

    it "refuses to remove under --no-input without --yes" do
      input.no_input!

      expect { run("remove", "mine") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("confirmation_required") }
      expect(workflow_command.calls).to eq([[:check_removable, {id: "mine", project: "app"}]])
    end

    it "passes approve's --step and --attempt as the gate seen" do
      run("approve", "wr_1", "--step", "plan", "--attempt", "2")

      kind, keywords = workflow_command.calls.first
      expect(kind).to eq(:approve)
      expect(keywords).to include(run: "wr_1", step: "plan", attempt: 2, note: nil, note_sha256: nil)
    end

    it "refuses reject without --note" do
      expect { run("reject", "wr_1") }.to raise_error(Workspace::UsageError, "workflow reject needs --note TEXT: the step runs again with it.")
    end
  end

  describe "workflow edit" do
    let(:command) { double("workflow command") }
    let(:row) { {"workflow" => "ship", "path" => "/g/ship.yml"} }

    before { allow(command).to receive(:edit).and_return(row) }

    it "hands the id and project to the command with an opener" do
      run("edit", "ship", workflow_command: command)

      expect(command).to have_received(:edit).with(id: "ship", project: "app", opener: an_instance_of(Proc))
    end

    it "opens no editor under --json and answers one action document" do
      expect(run("edit", "ship", "--json", workflow_command: command)).to be_nil

      expect(command).to have_received(:edit).with(id: "ship", project: "app", opener: nil)
      expect(out.string.lines.size).to eq(1)
      expect(JSON.parse(out.string)).to include("ok" => true, "action" => "workflow edit", "results" => [row])
    end

    it "says nothing was opened when no editor can run, and prints the path" do
      allow(command).to receive(:edit) { |opener:, **| opener.call("/g/ship.yml") && row }

      run("edit", "ship", workflow_command: command)

      expect(out.string).to include("/g/ship.yml")
      expect(err.string).to include("Nothing was opened: set $VISUAL or $EDITOR")
    end

    it "prints the path once when the editor ran" do
      common = Workspace::CLI::Common.new(editor_launcher: ->(_argv) { true }, interactive: -> { true })
      allow(command).to receive(:edit) { |opener:, **| opener.call("/g/ship.yml") && row }
      inv = invocation.with(env: {"VISUAL" => "vi"})

      family(workflow_command: command, common: common).call("workflow", ["edit", "ship"], inv)

      expect(out.string).to eq("/g/ship.yml\n")
      expect(err.string).to eq("")
    end

    it "needs an ID" do
      expect { run("edit") }.to raise_error(Workspace::UsageError, /\Aworkflow edit needs an ID/)
    end
  end

  describe "usage errors" do
    it "names the verbs when none is given" do
      expect { run }.to raise_error(Workspace::UsageError, /\AMissing subcommand: list, show, graph, validate.*remove, edit, install/)
    end

    it "refuses an unknown verb" do
      expect { run("bogus") }.to raise_error(Workspace::UsageError, "Unknown workflow subcommand: bogus. Run 'workspace workflow --help'.")
    end

    it "refuses an argument that is not valid UTF-8, naming its flag" do
      expect { run("run", "rpiv", "--note", "\xFF".b) }.to raise_error(Workspace::UsageError, /\A--note holds bytes that are not valid UTF-8/)
    end

    it "refuses an --input with no =" do
      expect { run("run", "rpiv", "--input", "task") }.to raise_error(Workspace::UsageError, "--input takes KEY=VALUE, got \"task\".")
    end

    it "says so when no workflow command was wired" do
      expect { run("list", workflow_command: nil) }.to raise_error(Workspace::Error, "workflow is not available: no workflow command was wired")
    end
  end

  describe "workflow learn reflect" do
    let(:reflect) { double("workflow reflect command", call: nil) }

    it "passes the run, the agent and json to the command" do
      expect(reflect).to receive(:call).with(run: "wr_1", agent: "codex", json: true)

      expect(run("learn", "reflect", "wr_1", "--agent", "codex", "--json", workflow_reflect_command: reflect)).to be_nil
    end

    it "passes nil for an agent not given, and accepts the flags before the words" do
      expect(reflect).to receive(:call).with(run: "wr_1", agent: nil, json: false)

      run("learn", "reflect", "wr_1", workflow_reflect_command: reflect)
    end

    it "needs a verb" do
      expect { run("learn", workflow_reflect_command: reflect) }.to raise_error(Workspace::UsageError, "workflow learn needs a verb: reflect or backfill (see `workspace workflow learn reflect --help`).")
    end

    it "refuses an unknown verb" do
      expect { run("learn", "ponder", "wr_1", workflow_reflect_command: reflect) }.to raise_error(Workspace::UsageError, "Unknown workflow learn verb: ponder. Use reflect or backfill (see `workspace workflow learn reflect --help`).")
    end

    it "needs a RUN id" do
      expect { run("learn", "reflect", workflow_reflect_command: reflect) }.to raise_error(Workspace::UsageError, "workflow learn needs a RUN id (see `workspace workflow status`).")
    end

    it "refuses every flag but --agent and --json" do
      expect(reflect).not_to receive(:call)

      expect { run("learn", "reflect", "wr_1", "--dry-run", workflow_reflect_command: reflect) }.to raise_error(Workspace::UsageError, /takes only --agent KIND and --json \(not --dry-run\)/)
      expect { run("learn", "reflect", "wr_1", "--name", "app", workflow_reflect_command: reflect) }.to raise_error(Workspace::UsageError, /not --name/)
      expect { run("learn", "reflect", "wr_1", "--note", "x", workflow_reflect_command: reflect) }.to raise_error(Workspace::UsageError, /not --note/)
    end

    it "refuses --agent on another verb" do
      expect { run("cancel", "wr_1", "--agent", "codex") }.to raise_error(Workspace::UsageError, /--agent is for `workflow learn reflect RUN`/)
    end

    it "says so when no reflect command was wired" do
      expect { run("learn", "reflect", "wr_1") }.to raise_error(Workspace::Error, /no workflow reflect command was wired/)
    end

    it "gives the usage error as an envelope under --json" do
      run("learn", "reflect", "--json", workflow_reflect_command: reflect)

      expect(JSON.parse(out.string)).to include("ok" => false, "code" => "usage", "error" => a_string_including("needs a RUN id"))
    end

    it "points an extra argument at the learn page" do
      expect { run("learn", "reflect", "wr_1", "extra", workflow_reflect_command: reflect) }.to raise_error(Workspace::UsageError, "Unexpected argument: extra. Run 'workspace workflow learn reflect --help'.")
    end
  end

  describe "workflow learn backfill" do
    let(:command) { double("workflow command") }
    let(:counts) { {exit_code: 0, status: "ok", added: 1, present: 2, unreadable: 0, failed: 0, path: "/s/runs-summary.jsonl"} }

    before { allow(command).to receive(:backfill_summaries).and_return(counts) }

    it "passes json to the command and exits normally when every run has a line" do
      expect(run("learn", "backfill", "--json", workflow_command: command)).to be_nil

      expect(command).to have_received(:backfill_summaries).with(json: true)
    end

    it "passes json false by default" do
      run("learn", "backfill", workflow_command: command)

      expect(command).to have_received(:backfill_summaries).with(json: false)
    end

    it "exits with the command's code when some runs could not be summarised" do
      allow(command).to receive(:backfill_summaries).and_return(counts.merge(exit_code: 3, status: "partial", failed: 1))

      expect(run("learn", "backfill", workflow_command: command)).to eq(3)
    end

    it "takes no RUN, even when a run would be the default" do
      expect { run("learn", "backfill", "wr_1", workflow_command: command) }.to raise_error(Workspace::UsageError, "workflow learn backfill takes no RUN; it looks at every archived run.")
      expect(command).not_to have_received(:backfill_summaries)
    end

    it "refuses every flag but --json, and --agent" do
      expect { run("learn", "backfill", "--dry-run", workflow_command: command) }.to raise_error(Workspace::UsageError, /workflow learn backfill takes only --json \(not --dry-run\)\. Run 'workspace workflow learn backfill --help'/)
      expect { run("learn", "backfill", "--agent", "codex", workflow_command: command) }.to raise_error(Workspace::UsageError, /--agent is for `workflow learn reflect RUN`/)
      expect(command).not_to have_received(:backfill_summaries)
    end

    it "refuses a RUN, and points a second argument at its help page" do
      expect { run("learn", "backfill", "one", "two", workflow_command: command) }.to raise_error(Workspace::UsageError, /takes no RUN/)
      expect { run("learn", "backfill", "extra", workflow_command: command) }.to raise_error(Workspace::UsageError, "workflow learn backfill takes no RUN; it looks at every archived run.")
    end

    it "gives a usage error as an envelope under --json" do
      run("learn", "backfill", "wr_1", "--json", workflow_command: command)

      expect(JSON.parse(out.string)).to include("ok" => false, "code" => "usage")
    end
  end

  describe "step" do
    it "runs expect-fail in the working directory with every file after --, and no pane" do
      expect(run("expect-fail", "--match-file", "f.txt", "--timeout", "840", "--", "spec/a_spec.rb", "-odd_spec.rb", verb: "step")).to be_nil

      expect(workflow_command.calls).to eq([[:step_expect_fail, {cwd: "/src/app", files: ["spec/a_spec.rb", "-odd_spec.rb"], match_file: "f.txt", timeout: 840}]])
    end

    it "gives expect-fail the default limit and no match file when none is given" do
      run("expect-fail", "spec/a_spec.rb", verb: "step")

      expect(workflow_command.calls).to eq([[:step_expect_fail, {cwd: "/src/app", files: ["spec/a_spec.rb"], match_file: nil, timeout: 240}]])
    end

    it "exits with the code expect-fail answers" do
      command = double("workflow command", step_expect_fail: {exit_code: 1})

      expect(run("expect-fail", "spec/a_spec.rb", verb: "step", workflow_command: command)).to eq(1)
    end

    it "refuses a --timeout that is not a whole number of seconds from 1 up" do
      %w[0 -5 1.5 soon].each do |value|
        expect { run("expect-fail", "--timeout", value, "spec/a_spec.rb", verb: "step") }.to raise_error(Workspace::UsageError, /\A--timeout takes a whole number of seconds/)
      end
      expect(workflow_command.calls).to be_empty
    end

    it "refuses the flags of done on expect-fail, and the flags of expect-fail on done and status" do
      expect { run("expect-fail", "--status", "pass", "a", verb: "step") }.to raise_error(Workspace::UsageError, "--status is not for `step expect-fail`.")
      expect { run("expect-fail", "--code", "x", "a", verb: "step") }.to raise_error(Workspace::UsageError, "--code is not for `step expect-fail`.")
      expect { run("expect-fail", "--run", "wr_9", "a", verb: "step") }.to raise_error(Workspace::UsageError, "--run is not for `step expect-fail`.")
      expect { run("done", "--match-file", "f", verb: "step") }.to raise_error(Workspace::UsageError, "--match-file is only for `step expect-fail`.")
      expect { run("status", "--timeout", "5", verb: "step") }.to raise_error(Workspace::UsageError, "--timeout is only for `step expect-fail`.")
      expect(workflow_command.calls).to be_empty
    end

    describe "check-ids" do
      let(:base) { %w[check-ids --prefix R --defined req.md] }

      it "hands the parsed values to the command, relative paths against the working directory" do
        expect(run(*base, "--covered", "plan.md", "--allow-missing", "--json", verb: "step")).to be_nil

        expect(workflow_command.calls).to eq([[:step_check_ids, {prefixes: ["R"], defined: "req.md", covered: "plan.md", plan_details_for: nil, line_regex: nil, allow_missing: true, base_dir: "/src/app", json: true}]])
      end

      it "splits and repeats prefixes, and compiles --each-line-matches" do
        run("check-ids", "--prefix", "R,AC", "--prefix", "X", "--defined", "d", "--covered", "c", "--each-line-matches", "PASS", verb: "step")

        keywords = workflow_command.calls.first.last
        expect(keywords).to include(prefixes: %w[R AC X], line_regex: /PASS/)
      end

      it "uses WORKSPACE_RUN_ARTIFACTS as the base directory when set and not empty" do
        env_invocation = Workspace::CLI::Invocation.new(output: out, error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: false, env: {"WORKSPACE_RUN_ARTIFACTS" => "/art"})
        family.call("step", [*base, "--covered", "c"], env_invocation)
        blank_invocation = Workspace::CLI::Invocation.new(output: out, error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: false, env: {"WORKSPACE_RUN_ARTIFACTS" => ""})
        family.call("step", [*base, "--covered", "c"], blank_invocation)

        expect(workflow_command.calls.map { |_, keywords| keywords[:base_dir] }).to eq(["/art", "/src/app"])
      end

      it "reads the plan of the workspace plan status would pick, for --plan-details" do
        scope = double("status scope")
        allow(scope).to receive(:resolve) { |name:, **| Workspace::StatusScope::Scope.new(kind: :workspace, workspace: name || "app") }
        run(*base, "--plan-details", verb: "step", status_scope: scope)
        run(*base, "--plan-details", "--name", "web", verb: "step", status_scope: scope)

        expect(workflow_command.calls.map { |_, keywords| keywords.values_at(:covered, :plan_details_for) }).to eq([[nil, "app"], [nil, "web"]])
        expect(scope).to have_received(:resolve).with(name: nil, project: nil, all: nil, working_dir: "/src/app")
      end

      it "re-raises not_in_workspace when --plan-details finds no workspace" do
        scope = double("status scope")
        allow(scope).to receive(:resolve).and_raise(Workspace::Error.new("Not in a workspace.", code: "not_in_workspace"))
        expect { run(*base, "--plan-details", verb: "step", status_scope: scope) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("not_in_workspace") }
      end

      it "exits with the code the command answers" do
        command = double("workflow command", step_check_ids: {exit_code: 1})

        expect(run(*base, "--covered", "c", verb: "step", workflow_command: command)).to eq(1)
      end

      it "refuses bad usage and calls nothing" do
        {
          %w[check-ids --defined d --covered c] => /needs --prefix/,
          %w[check-ids --prefix R1 --defined d --covered c] => /letters only/,
          %w[check-ids --prefix R --covered c] => /needs --defined/,
          %w[check-ids --prefix R --defined d] => /one of --covered FILE and --plan-details/,
          %w[check-ids --prefix R --defined d --covered c --plan-details] => /can not be used together/,
          %w[check-ids --prefix R --defined d --covered c --each-line-matches (] => /not a valid regular expression/,
          %w[check-ids --prefix R --defined d --plan-details --each-line-matches x] => /goes with --covered/,
          %w[check-ids --prefix R --defined d --covered c extra] => /Unexpected argument: extra/
        }.each do |argv, message|
          expect { run(*argv, verb: "step") }.to raise_error(Workspace::UsageError, message)
        end
        expect(workflow_command.calls).to be_empty
      end

      it "refuses the flags of the other verbs, both ways" do
        expect { run(*base, "--covered", "c", "--status", "pass", verb: "step") }.to raise_error(Workspace::UsageError, "--status is not for `step check-ids`.")
        expect { run(*base, "--covered", "c", "--timeout", "5", verb: "step") }.to raise_error(Workspace::UsageError, "--timeout is not for `step check-ids`.")
        expect { run("done", "--prefix", "R", verb: "step") }.to raise_error(Workspace::UsageError, "--prefix is only for `step check-ids`.")
        expect { run("status", "--covered", "c", verb: "step") }.to raise_error(Workspace::UsageError, "--covered is only for `step check-ids`.")
        expect { run("expect-fail", "--allow-missing", "a", verb: "step") }.to raise_error(Workspace::UsageError, "--allow-missing is only for `step check-ids`.")
        expect(workflow_command.calls).to be_empty
      end
    end

    it "records a step's end for the pane" do
      run("done", "--status", "fail", "--summary", "Two specs fail.", "--code", "specs_fail", verb: "step")

      kind, keywords = workflow_command.calls.first
      expect(kind).to eq(:step_done)
      expect(keywords).to include(status: "fail", summary: "Two specs fail.", code: "specs_fail")
    end

    it "passes a stated status through to the command" do
      run("done", "--status", "needs_input", "--summary", "Which database?", verb: "step")

      expect(workflow_command.calls.first.last).to include(status: "needs_input", summary: "Which database?")
    end

    it "prints its overview for --help" do
      run("--help", verb: "step")

      expect(out.string).to include("Usage: workspace step")
    end

    it "names its verbs when none is given" do
      expect { run(verb: "step") }.to raise_error(Workspace::UsageError, /\AMissing subcommand: done, status, expect-fail or check-ids\./)
    end

    it "answers a usage error with --json as one error document" do
      expect(run("bogus", "--json", verb: "step")).to eq(1)
      expect(JSON.parse(out.string)).to include("error" => "Unknown step subcommand: bogus. Run 'workspace step --help'.")
    end
  end

  describe ".inputs" do
    it "splits each pair at its first =" do
      expect(described_class.inputs(["a=1", "b=x=y", "c="])).to eq("a" => "1", "b" => "x=y", "c" => "")
    end

    it "refuses an empty key" do
      expect { described_class.inputs(["=1"]) }.to raise_error(Workspace::UsageError, "--input takes KEY=VALUE, got \"=1\".")
    end
  end

  # The argv CLI#run hands this family, with the first word as the verb, over the same fake
  # commands and workspace as the CLI-level examples in spec/integration/workspace/cli/workflow_spec.rb.
  describe "argv as CLI#run routes it" do
    include CLITestHelpers::EnvStub

    let(:project_config) { CLITestHelpers::FakeProjectConfig.new("api" => "/work/api") }
    let(:detector) { instance_double(Workspace::ProjectDetector, detect: "detected-ws") }
    let(:input) { StringIO.new }
    let(:output) { out }
    let(:error_output) { err }
    let(:cli) do
      names = Workspace::CLI::Names.new(project_config: project_config, project_detector: detector, lineage: CLITestHelpers::FakeLineage.new, working_dir: "/some/dir")
      parser = described_class.new(workflow_command: workflow_command, workflow_start_command: start_command, workflow_project: nil,
        status_scope: status_scope, config: config, project_config: project_config, project_detector: detector, git: git,
        launch_mode: CLITestHelpers.launch_mode(headless: false), common: Workspace::CLI::Common.new, names: names, input: input, working_dir: "/some/dir", launcher: double("launcher"))
      Struct.new(:parser, :invocation) { def run(argv) = parser.call(argv.first, argv.drop(1), invocation) }.new(parser, invocation)
    end

    before { stub_env("TMUX_PANE" => nil) }

    it "hands workflow check the --name workspace's checkout" do
      cli.run(["workflow", "check", "rpiv", "verify", "--name", "api", "--artifacts", "fixture"])

      expect(workflow_command.calls).to eq([[:check, {id: "rpiv", step: "verify", worktree: "/work/api", artifacts: "/some/dir/fixture", json: false, project: nil}]])
    end

    it "shows every definition, or one, and never asks the run resolver" do
      cli.run(["workflow", "show"])
      cli.run(["workflow", "show", "rpiv", "--json"])

      # Bare `workflow show` lists every definition whatever runs are going; it never defaults.
      expect(workflow_command.calls).to eq([[:show, {id: nil, json: false, source: false, project: nil}], [:show, {id: "rpiv", json: true, source: false, project: nil}]])
    end

    it "passes --source to show" do
      cli.run(["workflow", "show", "rpiv", "--source", "--json"])
      expect(workflow_command.calls).to eq([[:show, {id: "rpiv", json: true, source: true, project: nil}]])
    end

    context "start" do
      it "passes the ID, REF and flags to workflow start" do
        cli.run(["workflow", "start", "rpiv", "PROJ-1", "--branch", "b", "--slug", "--base", "main", "--input", "task=x", "--note", "n", "--agent-kind", "codex", "--prompt-timeout", "2m", "--no-headless", "--dry-run"])

        expect(start_command.calls).to eq([{id: "rpiv", ref: "PROJ-1", positional: nil, prompt: nil, branch: "b", slug: true, inputs: {"task" => "x"}, note: "n", base: "main",
                                            headless: false, agent_kind: "codex", prompt_timeout: 120, dry_run: true, force: false, route: false, file: nil}])
      end

      it "takes --prompt with no REF, and headless from the launch mode" do
        cli.run(["workflow", "start", "rpiv", "--prompt", "add a script"])

        expect(start_command.calls.first).to include(id: nil, ref: nil, positional: "rpiv", prompt: "add a script", slug: false, headless: false, dry_run: false)
      end

      it "passes a lone argument as positional, for WorkflowStart to settle" do
        cli.run(["workflow", "start", "PROJ-1"])

        expect(start_command.calls.first).to include(id: nil, ref: nil, positional: "PROJ-1")
      end

      it "takes --prompt alone, with no id" do
        cli.run(["workflow", "start", "--prompt", "add a script"])

        expect(start_command.calls.first).to include(id: nil, ref: nil, positional: nil, prompt: "add a script")
      end

      it "gives a JSON error for a missing REF under --json" do
        expect { cli.run(["workflow", "start", "--json"]) }.to raise_error(FakeSystemExit)

        expect(JSON.parse(output.string)).to include("ok" => false)
        expect(start_command.calls).to be_empty
      end

      it "writes one document for --dry-run --json" do
        start_command.row = {"workspace" => nil, "outcome" => "dry_run", "reason" => nil, "message" => "Would start.", "branch" => "add-a-script"}

        cli.run(["workflow", "start", "rpiv", "--prompt", "add a script", "--dry-run", "--json"])

        doc = JSON.parse(output.string)
        expect(doc).to include("ok" => true, "action" => "workflow start", "status" => "dry_run")
        expect(doc["results"]).to eq([start_command.row])
      end

      it "escapes control characters in a printed warning" do
        start_command.row = start_command.row.merge("warnings" => ["Could not read X: \e[31mred\e[0m\rgone"])
        cli.run(["workflow", "start", "rpiv", "x"])

        expect(error_output.string).to include('Warning: Could not read X: \e[31mred\e[0m\rgone')
        expect(error_output.string).not_to include("\e")
      end

      it "passes --force on, and prints the row's warnings on stderr in text mode only" do
        start_command.row = start_command.row.merge("warnings" => ["rpiv applies to jira, not branch. Continuing because of --force."])
        cli.run(["workflow", "start", "rpiv", "x", "--force"])
        expect(start_command.calls.last).to include(force: true)
        expect(error_output.string).to include("Warning: rpiv applies to jira, not branch. Continuing because of --force.")

        error_output.truncate(0)
        error_output.rewind
        cli.run(["workflow", "start", "rpiv", "x", "--force", "--json"])
        expect(error_output.string).not_to include("warning:")
        expect(JSON.parse(output.string.lines.last)["results"].first["warnings"]).not_to be_empty
      end
    end

    it "parses add ID PATH, with --dry-run, as an action document" do
      workflow_command.row = {"workspace" => nil, "outcome" => "dry_run", "reason" => nil, "message" => "Would add workflow ship at /g/ship.yml.",
                              "workflow" => "ship", "path" => "/g/ship.yml", "sha256" => "abc"}

      expect { cli.run(["workflow", "add", "ship", "draft.yml", "--dry-run", "--json"]) }.not_to raise_error
      cli.run(["workflow", "add", "--dry-run", "ship", "-"])

      expect(workflow_command.calls).to eq([[:add, {id: "ship", path: "draft.yml", dry_run: true, project: nil}], [:add, {id: "ship", path: "-", dry_run: true, project: nil}]])
      doc = JSON.parse(output.string.lines.first)
      expect(doc).to include("ok" => true, "action" => "workflow add", "status" => "dry_run")
      expect(doc["results"]).to eq([workflow_command.row])
    end

    it "parses update ID PATH --if-sha256 SHA, with --dry-run, as an action document" do
      workflow_command.row = {"workspace" => nil, "outcome" => "dry_run", "reason" => nil, "message" => "Would update workflow ship at /g/ship.yml.",
                              "workflow" => "ship", "path" => "/g/ship.yml", "sha256" => "abc"}

      cli.run(["workflow", "update", "ship", "draft.yml", "--if-sha256", "abc123", "--dry-run", "--json"])
      cli.run(["workflow", "update", "--if-sha256", "abc123", "ship", "-"])

      expect(workflow_command.calls).to eq([[:update, {id: "ship", path: "draft.yml", if_sha256: "abc123", dry_run: true, project: nil}],
        [:update, {id: "ship", path: "-", if_sha256: "abc123", dry_run: false, project: nil}]])
      doc = JSON.parse(output.string.lines.first)
      expect(doc).to include("ok" => true, "action" => "workflow update", "status" => "dry_run")
    end

    it "parses remove ID with --yes or --dry-run as an action document, and prints the help" do
      workflow_command.row = {"workspace" => nil, "outcome" => "removed", "reason" => nil, "message" => "Removed workflow ship at /g/ship.yml.", "workflow" => "ship", "path" => "/g/ship.yml"}

      cli.run(["workflow", "remove", "ship", "--yes", "--json"])
      cli.run(["workflow", "remove", "ship", "--dry-run"])

      expect(workflow_command.calls.select { |call| call.first == :remove }).to eq([[:remove, {id: "ship", yes: true, dry_run: false, project: nil}], [:remove, {id: "ship", yes: nil, dry_run: true, project: nil}]])
      expect(JSON.parse(output.string.lines.first)).to include("ok" => true, "action" => "workflow remove")
      output.truncate(0)
      cli.run(["workflow", "--help"])
      expect(output.string).to include("workspace workflow remove ID [--yes] [--dry-run] [--json]", "remove: check and delete nothing", "--yes")
    end

    it "answers a declined prompt as status cancelled and exit 0" do
      workflow_command.row = nil
      expect { cli.run(["workflow", "remove", "ship"]) }.not_to raise_error
      expect(workflow_command.calls.last).to eq([:remove, {id: "ship", yes: nil, dry_run: false, project: nil}])
    end

    it "treats --json without --yes or --dry-run as a usage error that never prompts" do
      expect { cli.run(["workflow", "remove", "ship", "--json"]) }.to raise_error(FakeSystemExit)
      expect(workflow_command.calls.map(&:first)).not_to include(:remove)
    end

    it "reads a run's events, with --since" do
      cli.run(["workflow", "events", "wr_1"])
      cli.run(["workflow", "events", "wr_1", "--since", "40", "--json"])

      expect(workflow_command.calls).to eq([[:events, {run: "wr_1", since: 0, json: false, follow: false, types: nil, timeout: nil}], [:events, {run: "wr_1", since: 40, json: true, follow: false, types: nil, timeout: nil}]])
    end

    it "lists a run's attempts, of one step" do
      cli.run(["workflow", "attempts", "wr_1", "--attempt-of", "plan", "--json"])

      expect(workflow_command.calls).to eq([[:attempts, {run: "wr_1", step: "plan", json: true}]])
    end

    it "delegates trace to the command, with --json and --table" do
      run("trace", "wr_1")
      run("trace", "wr_1", "--json")
      run("trace", "wr_1", "--table")

      expect(workflow_command.calls).to eq([
        [:trace, {run: "wr_1", json: false, table: false}],
        [:trace, {run: "wr_1", json: true, table: false}],
        [:trace, {run: "wr_1", json: false, table: true}]
      ])
    end

    it "gives the JSON document when --json and --table are both given" do
      run("trace", "wr_1", "--json", "--table")

      expect(workflow_command.calls).to eq([[:trace, {run: "wr_1", json: true, table: true}]])
    end

    it "refuses trace without a RUN and --table on other subcommands" do
      expect { run("trace") }.to raise_error(Workspace::UsageError, "workflow trace needs a RUN id (see `workspace workflow status`).")
      expect { run("attempts", "wr_1", "--table") }.to raise_error(Workspace::UsageError, "--table is for `workflow status`, `workflow trace` and `workflow list`.")
      expect(workflow_command.calls).to be_empty
    end

    it "lists a run's files" do
      cli.run(["workflow", "files", "wr_1", "--json"])

      expect(workflow_command.calls).to eq([[:files, {run: "wr_1", json: true}]])
    end

    it "validates a PATH or stdin, with --id" do
      cli.run(["workflow", "validate", "a.yml", "--json"])
      cli.run(["workflow", "validate", "-", "--id", "ship"])

      expect(workflow_command.calls).to eq([[:validate, {path: "a.yml", id: nil, json: true, project: nil}], [:validate, {path: "-", id: "ship", json: false, project: nil}]])
    end

    it "starts a run in the detected workspace, from its working directory" do
      cli.run(["workflow", "run", "rpiv", "--input", "task=PROJ-1 export=pdf", "--input", "spec=", "--note", "Keep it small."])

      expect(workflow_command.calls).to eq([[:run, {id: "rpiv", file: nil, workspace: "detected-ws", worktree: "/some/dir",
                                                    inputs: {"task" => "PROJ-1 export=pdf", "spec" => ""}, pane: nil, note: "Keep it small.", dry_run: false, caller_pane: ENV["TMUX_PANE"], project: nil, fill_from_branch: false}]])
    end

    it "fills from the branch only for a checkout it resolved: the --name target's, not the working directory" do
      cli.run(["workflow", "run", "rpiv", "--name", "api"])

      expect(workflow_command.calls.first.last).to include(worktree: "/work/api", fill_from_branch: true)
    end

    it "starts a run in a named workspace from its root, in a named pane, or only checks with --dry-run" do
      cli.run(["workflow", "run", "rpiv", "--name", "api", "--pane", "0.1", "--dry-run"])

      expect(workflow_command.calls.first.last).to include(workspace: "api", worktree: "/work/api", pane: "0.1", dry_run: true)
    end

    it "uses the detected workspace's root, not the subdirectory the command was run in" do
      allow(detector).to receive(:detect).and_return("api")

      cli.run(["workflow", "run", "rpiv"])

      expect(workflow_command.calls.first.last).to include(workspace: "api", worktree: "/work/api")
    end

    it "prints one action document under --json, with the run in its row" do
      cli.run(["workflow", "--json", "run", "rpiv"])

      doc = JSON.parse(output.string)
      expect(doc).to include("ok" => true, "action" => "workflow run", "status" => "ok", "summary" => {"started" => 1})
      expect(doc["results"]).to eq([workflow_command.row])
    end

    it "reports a dry run as dry_run" do
      workflow_command.row = {"workspace" => "api", "outcome" => "dry_run", "workflow" => "rpiv", "step" => "research", "pane" => "%5"}

      cli.run(["workflow", "run", "rpiv", "--dry-run", "--json"])

      expect(JSON.parse(output.string)).to include("status" => "dry_run", "results" => [workflow_command.row])
    end

    it "exits 1 when the step could not be started, with the run still in the document" do
      workflow_command.row = workflow_command.row.merge("outcome" => "failed", "reason" => "pane_gone", "message" => "no pane %5")

      expect { cli.run(["workflow", "run", "rpiv", "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
      expect(JSON.parse(output.string)).to include("ok" => true, "status" => "failed")

      expect { cli.run(["workflow", "resume", "wr_1"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
    end

    it "lists --needs-me on the status help page" do
      cli.run(["workflow", "status", "--help"])
      expect(output.string).to include("workflow status --needs-me [--name WORKSPACE | --project [NAME]] [--json]")
    end

    it "resumes, cancels and rejects a run by id" do
      cli.run(["workflow", "resume", "wr_1", "--from", "implement", "--note", "Fixed the fixture.", "--pane", "%8"])
      cli.run(["workflow", "cancel", "wr_1"])
      cli.run(["workflow", "reject", "wr_1", "--note", "Too big.", "--to", "research"])

      expect(workflow_command.calls).to eq([
        [:resume, {run: "wr_1", from: "implement", note: "Fixed the fixture.", pane: "%8", extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, caller_pane: nil, accept_guard: false, guard_retry: false, restart_step: false}],
        [:cancel, {run: "wr_1", reason: nil}],
        [:reject, {run: "wr_1", note: "Too big.", to: "research", step: nil, attempt: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, caller_pane: nil}]
      ])
    end

    it "tells the command which pane a resume was run from, and exits 0 for one that changed nothing" do
      stub_env("TMUX_PANE" => "%5")
      workflow_command.row = workflow_command.row.merge("outcome" => "unchanged", "message" => "Nothing was done: an agent is working on step plan.")

      cli.run(["workflow", "resume", "wr_1", "--json"])

      expect(workflow_command.calls).to eq([[:resume, {run: "wr_1", from: nil, note: nil, pane: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, caller_pane: "%5", accept_guard: false, guard_retry: false, restart_step: false}]])
      expect(JSON.parse(output.string)).to include("ok" => true, "status" => "ok", "summary" => {"unchanged" => 1})
    end

    it "hands --extra-rounds to the resume" do
      cli.run(["workflow", "resume", "wr_1", "--extra-rounds", "3"])

      expect(workflow_command.calls.last.last).to include(run: "wr_1", extra_rounds: 3)
    end

    it "passes --accept-guard and --retry with the note to the resume, leaving how they go together to the command" do
      cli.run(["workflow", "resume", "wr_1", "--accept-guard", "--note", "The rebase was mine."])
      cli.run(["workflow", "resume", "wr_1", "--accept-guard", "--retry", "--note", "Run it again.", "--extra-attempts", "1"])

      expect(workflow_command.calls).to eq([
        [:resume, {run: "wr_1", from: nil, note: "The rebase was mine.", pane: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, caller_pane: nil, accept_guard: true, guard_retry: false, restart_step: false}],
        [:resume, {run: "wr_1", from: nil, note: "Run it again.", pane: nil, extra_attempts: 1, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, caller_pane: nil, accept_guard: true, guard_retry: true, restart_step: false}]
      ])
      cli.run(%w[workflow resume wr_1 --retry --from plan])
      expect(workflow_command.calls.last).to eq([:resume, {run: "wr_1", from: "plan", note: nil, pane: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, caller_pane: nil, accept_guard: false, guard_retry: true, restart_step: false}])
    end

    {
      %w[cancel wr_1 --accept-guard --note why] => "--accept-guard is for `workflow resume`.",
      %w[approve wr_1 --retry --note why] => "--retry is for `workflow resume RUN --accept-guard --note WHY`."
    }.each do |args, message|
      it "refuses `workflow #{args.join(" ")}` before the command is called" do
        expect { cli.run(["workflow", *args]) }.to raise_error(Workspace::UsageError, Regexp.new(Regexp.escape(message)))
        expect(workflow_command.calls).to be_empty
      end
    end

    it "hands pause its --interrupt and --reason, and unpause the run, each with the caller's pane" do
      cli.run(%w[workflow pause wr_1])
      cli.run(["workflow", "pause", "wr_1", "--interrupt", "--reason", "look first"])
      cli.run(%w[workflow unpause wr_1])

      expect(workflow_command.calls).to eq([
        [:pause, {run: "wr_1", interrupt: false, reason: nil, caller_pane: ENV["TMUX_PANE"]}],
        [:pause, {run: "wr_1", interrupt: true, reason: "look first", caller_pane: ENV["TMUX_PANE"]}],
        [:unpause, {run: "wr_1", caller_pane: ENV["TMUX_PANE"]}]
      ])
    end

    it "hands cancel its --reason" do
      cli.run(["workflow", "cancel", "wr_1", "--reason", "plan changed"])

      expect(workflow_command.calls).to eq([[:cancel, {run: "wr_1", reason: "plan changed"}]])
    end

    it "answers pause and unpause with one action document, outcome paused and unpaused" do
      workflow_command.row = {"workspace" => "app", "outcome" => "paused", "reason" => "paused", "message" => nil, "interrupted" => true, "run" => {"id" => "wr_1"}}
      cli.run(%w[workflow pause wr_1 --json])

      expect(JSON.parse(output.string)).to include("ok" => true, "action" => "workflow pause")
    end

    {
      %w[cancel wr_1 --interrupt] => "--interrupt is for `workflow pause RUN`.",
      %w[unpause wr_1 --interrupt] => "--interrupt is for `workflow pause RUN`.",
      %w[resume wr_1 --reason why] => "--reason is for `workflow pause RUN` and `workflow cancel RUN`.",
      %w[unpause wr_1 --reason why] => "--reason is for `workflow pause RUN` and `workflow cancel RUN`.",
      ["pause", "wr_1", "--reason", "  "] => "--reason must not be empty.",
      ["cancel", "wr_1", "--reason", "  "] => "--reason must not be empty.",
      ["cancel", "wr_1", "--reason", "x" * 4001] => "--reason is at most 4000 characters, got 4001.",
      ["pause", "wr_1", "--reason", "x" * 4001] => "--reason is at most 4000 characters, got 4001.",
      %w[pause] => "workflow pause needs a RUN id.",
      %w[unpause] => "workflow unpause needs a RUN id."
    }.each do |args, message|
      it "refuses `workflow #{args.join(" ")[0, 40]}` before the command is called" do
        expect { cli.run(["workflow", *args]) }.to raise_error(Workspace::UsageError, Regexp.new(Regexp.escape(message)))
        # The run resolver may answer the missing RUN id first; the verb itself is never reached.
        expect(workflow_command.calls.reject { |name, _| name.to_s.start_with?("default_") }).to be_empty
      end
    end

    it "lets a refused pause or unpause reach the CLI's error funnel, which answers the error document and exit 1" do
      workflow_command.error = Workspace::Error.new("Run wr_1 is already paused.", code: "already_paused")

      expect { cli.run(%w[workflow pause wr_1 --json]) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("already_paused") }
      expect { cli.run(%w[workflow unpause wr_1]) }.to raise_error(Workspace::Error)
    end

    it "approves a gate, telling the command which pane it was run from" do
      cli.run(["workflow", "approve", "wr_1", "--note", "Go."])
      stub_env("TMUX_PANE" => "%5")
      cli.run(["workflow", "approve", "wr_1"])

      expect(workflow_command.calls.map(&:last)).to eq([{run: "wr_1", note: "Go.", step: nil, attempt: nil, note_sha256: nil, caller_pane: nil},
        {run: "wr_1", note: nil, step: nil, attempt: nil, note_sha256: nil, caller_pane: "%5"}])
    end

    it "passes the step, attempt and note hash a client saw to approve and reject, in either form and with the run after --" do
      sha = "0123456789abcdef" * 4
      stub_env("TMUX_PANE" => "%5")
      cli.run(["workflow", "approve", "--step=triage", "--attempt=2", "--note-sha256=#{sha}", "--json", "--", "wr_1"])
      cli.run(["workflow", "reject", "wr_1", "--step", "triage", "--attempt", "2", "--note", "Redo F3.", "--to", "triage"])
      cli.run(["workflow", "approve", "wr_1", "--step", "triage"])

      expect(workflow_command.calls).to eq([
        [:approve, {run: "wr_1", note: nil, step: "triage", attempt: 2, note_sha256: sha, caller_pane: "%5"}],
        [:reject, {run: "wr_1", note: "Redo F3.", to: "triage", step: "triage", attempt: 2, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, caller_pane: "%5"}],
        [:approve, {run: "wr_1", note: nil, step: "triage", attempt: nil, note_sha256: nil, caller_pane: "%5"}]
      ])
    end

    it "runs the daemon's advance: a turn that ended in a pane, or the timer's look" do
      cli.run(["workflow", "advance", "wr_1", "--turn-ended", "--pane", "%5"])
      cli.run(["workflow", "advance", "wr_1"])
      cli.run(["workflow", "advance", "wr_1", "--turn-ended", "--pane", "%5", "--turn-started", "2026-10-04T12:29:58.123Z", "--stopped-at", "2026-10-04T12:30:00.500Z"])

      expect(workflow_command.calls.map(&:last)).to eq([
        {run: "wr_1", turn_ended: true, pane: "%5", step: nil, group: nil, turn_started: nil, stopped_at: nil, background: [], transcript_path: nil, caller_pane: ENV["TMUX_PANE"]},
        {run: "wr_1", turn_ended: false, pane: nil, step: nil, group: nil, turn_started: nil, stopped_at: nil, background: [], transcript_path: nil, caller_pane: ENV["TMUX_PANE"]},
        {run: "wr_1", turn_ended: true, pane: "%5", step: nil, group: nil, turn_started: Time.utc(2026, 10, 4, 12, 29, 58, 123_000),
         stopped_at: Time.utc(2026, 10, 4, 12, 30, 0, 500_000), background: [], transcript_path: nil, caller_pane: ENV["TMUX_PANE"]}
      ])
      expect(output.string).to eq("")
    end

    it "passes --transcript-path on to the command" do
      cli.run(["workflow", "advance", "wr_1", "--turn-ended", "--pane", "%5", "--transcript-path", "/t/s.jsonl"])

      expect(workflow_command.calls.last.last[:transcript_path]).to eq("/t/s.jsonl")
    end

    it "passes --group on to the advance, and refuses it anywhere but advance --turn-ended" do
      cli.run(["workflow", "advance", "wr_1", "--turn-ended", "--pane", "%5", "--group", "checks"])

      expect(workflow_command.calls.last.last[:group]).to eq("checks")
      expect { cli.run(["workflow", "advance", "wr_1", "--group", "checks"]) }
        .to raise_error(Workspace::UsageError, "--group is only for `workflow advance --turn-ended`.")
      expect { cli.run(["workflow", "resume", "wr_1", "--group", "checks"]) }
        .to raise_error(Workspace::UsageError, "--group is only for `workflow advance --turn-ended`.")
    end

    it "parses each --background-task on its first colon" do
      cli.run(["workflow", "advance", "wr_1", "--turn-ended", "--pane", "%5", "--background-task", "MCP task:k12345678", "--background-task", "shell:b-1"])

      expect(workflow_command.calls.last.last[:background]).to eq([{"id" => "k12345678", "type" => "MCP task"}, {"id" => "b-1", "type" => "shell"}])
    end

    it "refuses a note or an input that is not valid text before the command is called, as one usage document under --json" do
      cut = (+"caf\xC3").force_encoding("UTF-8")
      [["workflow", "approve", "wr_1", "--note", cut], ["workflow", "reject", "wr_1", "--note", cut], ["workflow", "resume", "wr_1", "--note", cut],
        ["workflow", "run", "rpiv", "--note", cut], ["workflow", "run", "rpiv", "--input", "task=#{cut}"]].each do |argv|
        output.truncate(0)
        output.rewind
        output.rewind
        expect { cli.run(argv + ["--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }

        flag = argv.include?("--input") ? "--input" : "--note"
        expect(JSON.parse(output.string)).to include("ok" => false, "code" => "usage",
          "error" => "#{flag} holds bytes that are not valid UTF-8 text (was it cut in the middle of a character?).")
      end
      expect(error_output.string).to eq("")
      expect(workflow_command.calls).to be_empty
    end

    describe "with no UTF-8 locale, where Ruby tags every argument binary" do
      it "still refuses a note cut in the middle of a character, before the command is called" do
        expect { cli.run(["workflow", "approve", "wr_1", "--note", "caf\xC3".b.freeze, "--json"]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }

        expect(JSON.parse(output.string)).to include("ok" => false, "code" => "usage",
          "error" => "--note holds bytes that are not valid UTF-8 text (was it cut in the middle of a character?).")
        expect(workflow_command.calls).to be_empty
      end

      it "hands the command a valid non-ASCII input and note as UTF-8 text, which a definition's text can be joined with" do
        cli.run(["workflow", "run", "rpiv", "--input", "task=café".b.freeze, "--note", "naïve".b.freeze])

        given = workflow_command.calls.first.last
        expect(given[:inputs]).to eq("task" => "café")
        expect([given[:inputs]["task"].encoding, given[:note].encoding]).to eq([Encoding::UTF_8, Encoding::UTF_8])
        expect(Workspace::WorkflowDefinition.render("Café: {{inputs.task}}", "inputs.task" => given[:inputs]["task"])).to eq("Café: café")
      end
    end

    describe "#run with step" do
      before { stub_env("TMUX_PANE" => "%5") }

      it "records the agent's report from the pane it runs in: pass by default, or fail with a summary" do
        workflow_command.row = {"workspace" => "app", "outcome" => "recorded", "reason" => nil, "message" => nil, "run_id" => "wr_1", "step" => "plan",
                                "attempt" => 1, "reported" => {"status" => "pass", "summary" => nil}}
        cli.run(["step", "done"])
        cli.run(["step", "done", "--status", "fail", "--summary", "Two specs still fail.", "--json"])

        expect(workflow_command.calls).to eq([
          [:step_done, {pane: "%5", run_id: nil, cwd: "/some/dir", status: "pass", summary: nil, code: nil, step: nil}],
          [:step_done, {pane: "%5", run_id: nil, cwd: "/some/dir", status: "fail", summary: "Two specs still fail.", code: nil, step: nil}]
        ])
        expect(JSON.parse(output.string)).to include("action" => "step done", "status" => "ok", "results" => [workflow_command.row])
      end

      it "passes --code to the command" do
        cli.run(["step", "done", "--status", "fail", "--code", "not_reproduced"])

        expect(workflow_command.calls).to eq([[:step_done, {pane: "%5", run_id: nil, cwd: "/some/dir", status: "fail", summary: nil, code: "not_reproduced", step: nil}]])
      end

      it "passes --step to the command, and refuses it on the verbs that cannot take one" do
        cli.run(["step", "done", "--step", "lint"])

        expect(workflow_command.calls).to eq([[:step_done, {pane: "%5", run_id: nil, cwd: "/some/dir", status: "pass", summary: nil, code: nil, step: "lint"}]])
        expect { cli.run(["step", "status", "--step", "lint"]) }.to raise_error(Workspace::UsageError, "--step is only for `step done`.")
        expect { cli.run(["step", "expect-fail", "--step", "lint", "--", "spec/a_spec.rb"]) }.to raise_error(Workspace::UsageError, "--step is not for `step expect-fail`.")
      end

      it "refuses a summary that is not valid text, and records nothing" do
        expect { cli.run(["step", "done", "--summary", (+"caf\xC3").force_encoding("UTF-8"), "--json"]) }.to raise_error(FakeSystemExit)

        expect(JSON.parse(output.string)).to include("ok" => false, "code" => "usage",
          "error" => "--summary holds bytes that are not valid UTF-8 text (was it cut in the middle of a character?).")
        expect(workflow_command.calls).to be_empty
      end

      it "reads a summary as UTF-8 with no UTF-8 locale: a cut one is refused, a whole one is passed on as text" do
        expect { cli.run(["step", "done", "--summary", "caf\xC3".b.freeze, "--json"]) }.to raise_error(FakeSystemExit)
        expect(workflow_command.calls).to be_empty

        cli.run(["step", "done", "--summary", "fini à 100%".b.freeze])
        expect(workflow_command.calls.first.last[:summary]).to eq("fini à 100%")
        expect(workflow_command.calls.first.last[:summary].encoding).to eq(Encoding::UTF_8)
      end

      it "shows the step the pane is on" do
        cli.run(["step", "status", "--json"])

        expect(workflow_command.calls).to eq([[:step_status, {pane: "%5", run_id: nil, cwd: "/some/dir", json: true}]])
      end

      it "names the run with --run, keeping the pane for the step" do
        cli.run(["step", "done", "--run", "wr_9"])

        expect(workflow_command.calls).to eq([[:step_done, {pane: "%5", run_id: "wr_9", cwd: "/some/dir", status: "pass", summary: nil, code: nil, step: nil}]])
      end

      it "prints help" do
        cli.run(["step", "--help"])

        expect(output.string).to include("Usage: workspace step done [--status pass|fail|done|running|needs_input|stuck] [--step STEP] [--summary TEXT] [--code WORD] [--run RUN_ID] [--json]").and include("end your turn")
      end
    end
  end
  describe "the run defaulting" do
    include CLITestHelpers::EnvStub

    before { stub_env("TMUX_PANE" => nil) }

    it "fills a left-out RUN id from the resolver, author_only per verb" do
      workflow_command.default_run_id = "wr_9"
      stub_env("TMUX_PANE" => "%19")

      run("events")
      run("cancel")

      expect(workflow_command.calls).to include(
        [:default_run, {caller_pane: "%19", workspace: "app", author_only: false}],
        [:default_run, {caller_pane: "%19", workspace: "app", author_only: true}]
      )
      expect(workflow_command.calls).to include([:events, hash_including(run: "wr_9")], [:cancel, hash_including(run: "wr_9")])
    end

    it "uses the explicit id and never asks the resolver" do
      run("events", "wr_1")

      expect(workflow_command.calls).to eq([[:events, {run: "wr_1", since: 0, json: false, follow: false, types: nil, timeout: nil}]])
    end

    it "keeps the usage error when nothing resolves" do
      expect { run("events") }.to raise_error(Workspace::UsageError, "workflow events needs a RUN id.")
      expect(workflow_command.calls).to eq([[:default_run, {caller_pane: nil, workspace: "app", author_only: false}]])
    end

    it "renders the resolved run's graph, exactly as an explicit `graph ID --run RUN` does" do
      workflow_command.default_run_id = "wr_9"
      workflow_command.default_workflow_id = "rpiv"

      run("graph")

      expect(workflow_command.calls).to eq(
        [
          [:default_run, {caller_pane: nil, workspace: "app", author_only: false}],
          [:workflow_of_run, {id: "wr_9"}],
          [:graph, {id: "rpiv", format: nil, json: false, no_color: false, project: "app", run: "wr_9"}]
        ]
      )
    end

    it "asks the resolver with the calling pane for graph, as it does for the run verbs" do
      workflow_command.default_run_id = "wr_9"
      workflow_command.default_workflow_id = "rpiv"
      stub_env("TMUX_PANE" => "%19")

      run("graph")

      expect(workflow_command.calls).to include([:default_run, {caller_pane: "%19", workspace: "app", author_only: false}])
    end

    it "keeps stats' and compare's definition-id defaulting, with no run handed over" do
      workflow_command.default_run_id = "wr_9"
      workflow_command.default_workflow_id = "rpiv"

      run("stats")
      run("compare")

      expect(workflow_command.calls).to eq(
        [
          [:default_workflow, {caller_pane: nil, workspace: "app"}],
          [:stats, {workflow: "rpiv", last: nil, last_text: nil, scope: nil, json: false}],
          [:default_workflow, {caller_pane: nil, workspace: "app"}],
          [:compare, {workflow: "rpiv", by: "definition", last: nil, last_text: nil, scope: nil, json: false}]
        ]
      )
    end

    it "lets bare graph --watch watch the run that resolved" do
      workflow_command.default_run_id = "wr_9"
      workflow_command.default_workflow_id = "rpiv"

      run("graph", "--watch")

      expect(workflow_command.calls).to eq(
        [
          [:default_run, {caller_pane: nil, workspace: "app", author_only: false}],
          [:workflow_of_run, {id: "wr_9"}],
          [:graph, {id: "rpiv", format: nil, json: false, no_color: false, project: "app", run: "wr_9", watch: true, interval: 2.0}]
        ]
      )
    end

    it "keeps the usage error when bare graph resolves no run" do
      expect { run("graph") }.to raise_error(Workspace::UsageError, "workflow graph needs an ID (see `workspace workflow show`).")
      expect(workflow_command.calls).to eq([[:default_run, {caller_pane: nil, workspace: "app", author_only: false}]])
    end

    it "keeps the usage error when bare graph --watch resolves no run" do
      expect { run("graph", "--watch") }.to raise_error(Workspace::UsageError, "workflow graph needs an ID (see `workspace workflow show`).")
      expect(workflow_command.calls).to eq([[:default_run, {caller_pane: nil, workspace: "app", author_only: false}]])
    end

    it "lets the resolver's ambiguous_run error propagate from bare graph" do
      workflow_command.error = Workspace::Error.new("Several workflow runs are going in workspace app: wr_1, wr_2.", code: "ambiguous_run")

      expect { run("graph") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("ambiguous_run") }
      expect(workflow_command.calls).to eq([[:default_run, {caller_pane: nil, workspace: "app", author_only: false}]])
    end

    it "takes graph's ID from --run, so the two name the same workflow" do
      workflow_command.default_workflow_id = "rpiv"

      run("graph", "--run", "wr_9")

      expect(workflow_command.calls).to eq([[:workflow_of_run, {id: "wr_9"}], [:graph, {id: "rpiv", format: nil, json: false, project: "app", run: "wr_9", no_color: false}]])
    end

    it "never defaults a verb that --name or --project narrows" do
      expect { run("cancel", "--name", "other") }.to raise_error(Workspace::UsageError, "workflow cancel needs a RUN id.")
      expect { run("stats", "--project") }.to raise_error(Workspace::UsageError, "workflow stats needs a workflow ID (see `workspace workflow show`).")
      expect { run("graph", "--name", "other") }.to raise_error(Workspace::UsageError, "workflow graph needs an ID (see `workspace workflow show`).")
      expect { run("graph", "--project") }.to raise_error(Workspace::UsageError, "workflow graph needs an ID (see `workspace workflow show`).")

      expect(workflow_command.calls).to be_empty
    end

    it "asks the resolver with each run verb's own author_only" do
      stub_env("TMUX_PANE" => "%19")
      workflow_command.default_run_id = "wr_9"

      Workspace::CLI::Workflow::RUN_DEFAULTS.each do |subcommand, author_only|
        begin
          run(subcommand)
        rescue Workspace::UsageError
          nil # reject's --note and the like: the resolver call is what this asserts
        end

        expect(workflow_command.calls).to include([:default_run, hash_including(caller_pane: "%19", author_only: author_only)]),
          "expected #{subcommand} to resolve with author_only: #{author_only}"
        workflow_command.calls.clear
      end
    end

    it "keeps `show --source` needing an explicit ID" do
      expect { run("show", "--source") }.to raise_error(Workspace::UsageError, "workflow show --source needs an ID (see `workspace workflow show`).")
      expect(workflow_command.calls).to be_empty
    end

    it "stays quiet outside any workspace and outside tmux" do
      expect { run("events", workflow_project: nil, project_detector: RecordingProjectDetector.new("/src/app" => nil)) }
        .to raise_error(Workspace::UsageError, "workflow events needs a RUN id.")
      expect(workflow_command.calls).to eq([[:default_run, {caller_pane: nil, workspace: nil, author_only: false}]])
    end

    it "reads the workspace through the workflow project resolver and takes not_in_workspace as none" do
      project = double("workflow project")
      allow(project).to receive(:workspace).and_raise(Workspace::Error.new("No workspace could be detected.", code: "not_in_workspace"))
      expect { run("events", workflow_project: project) }.to raise_error(Workspace::UsageError, "workflow events needs a RUN id.")

      other = double("workflow project")
      allow(other).to receive(:workspace).and_raise(Workspace::Error.new("No config has that name.", code: "unknown_workspace"))
      expect { run("events", workflow_project: other) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workspace") }
    end

    it "does not default advance" do
      expect { run("advance") }.to raise_error(Workspace::UsageError, "workflow advance needs a RUN id.")
      expect(workflow_command.calls).to be_empty
    end
  end
end
