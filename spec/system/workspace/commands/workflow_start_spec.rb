require "spec_helper"
require "stringio"
require "tmpdir"

RSpec.describe Workspace::Commands::WorkflowStart do
  let(:root) { "/src/app" }
  let(:git) { Workspace::Git.new(output: StringIO.new, input: StringIO.new) }
  let(:lineage) { instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app")) }
  let(:start_ref) { Workspace::StartRef.new(git: git, lineage: lineage) }
  let(:catalog) { instance_double(Workspace::WorkflowCatalog, file_argument?: false, known?: false, known_ids: %w[flow rpiv]) }
  let(:workflow_defaults) { instance_double(Workspace::WorkflowDefaults, id_for: nil) }
  let(:ticket_source) { instance_double(Workspace::TicketSource) }
  let(:engine) { instance_double(Workspace::WorkflowEngine) }
  let(:output) { StringIO.new }
  let(:worktrees) { [] }
  let(:branches) { [] }
  let(:local_branches) { [] }
  let(:remotes) { {"origin" => "git@github.com:o/r.git"} }
  let(:expanded) { {} }
  let(:ssh_runs) { [] }
  let(:ssh_answer) { [] }
  let(:ssh_hosts) do
    Workspace::SshHostResolver.new(runner: ->(argv, **) {
      ssh_runs << argv
      ssh_answer.empty? ? ["hostname #{argv.last}\n", "", true] : ssh_answer
    })
  end
  let(:ticket) { {"title" => "Fix login", "body" => "Details.", "url" => "https://acme.atlassian.net/browse/PROJ-1"} }
  let(:yaml) do
    <<~YAML
      inputs:
        task: {required: true}
        spec:
      steps:
        plan:
          prompt: Plan {{inputs.task}}.
    YAML
  end
  let(:definition) { Workspace::WorkflowDefinition.parse(yaml, id: "flow", source: "global", path: "/defs/flow.yml") }
  let(:project_config) { instance_double(Workspace::ProjectConfig, existing_name: nil, project_root_for: root) }
  let(:start) { instance_double(Workspace::Commands::Start) }
  let(:workflow) { instance_double(Workspace::Commands::Workflow) }
  let(:readiness) { instance_double(Workspace::AgentReadiness, deadline_in: 99.0) }
  let(:tmux) { instance_double(Workspace::Tmux) }
  let(:agent_commands) { instance_double(Workspace::AgentCommands, detector: :detector, kind: "claude") }
  let(:excludes) { instance_double(Workspace::GitExclude, add: true) }
  let(:unrouted) { {"key" => "workflows.by_ref.jira", "reason" => "several", "candidates" => [{"id" => "rpiv", "use_when" => nil}], "broken" => []} }
  let(:router) { instance_double(Workspace::WorkflowRouter, unrouted: unrouted) }
  let(:new_checkout_commit) { instance_double(Workspace::NewCheckoutCommit) }
  let(:start_file_copies) { instance_double(Workspace::StartFileCopies) }
  let(:ready) { Workspace::AgentReadiness::Result.new(ready: true, pane: "0.0", pane_id: "%7", label: "Claude Code") }
  let(:project_detector) { instance_double(Workspace::ProjectDetector, detect_from_marker: nil, detect_from_roots: nil) }
  let(:workspace_config) { instance_double(Workspace::Config, project_workflows_dir: "/cfg/projects/app/workflows", workspace_projects_dir: "/cfg/projects") }
  let(:project_errors) { StringIO.new }
  let(:workflow_project) do
    Workspace::WorkflowProject.new(project_detector: project_detector, project_config: project_config, git: git, start_ref: start_ref,
      config: workspace_config, error_output: project_errors)
  end
  subject(:command) { build_command(engine) }

  def build_command(engine)
    described_class.new(catalog: catalog, workflow_defaults: workflow_defaults, engine: engine, start_ref: start_ref, ticket_source: ticket_source, git: git, project_config: project_config, workflow_project: workflow_project, start: start,
      workflow: workflow, readiness: readiness, tmux: tmux, agent_commands: agent_commands, excludes: excludes, ssh_hosts: ssh_hosts, router: router, new_checkout_commit: new_checkout_commit, start_file_copies: start_file_copies, output: output)
  end

  def build_engine(store: instance_double(Workspace::WorkflowRunStore, going: []), commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "rspec", lint: "standardrb"}))
    Workspace.build_workflow_engine(
      store: store, resources: instance_double(Workspace::RunResources), composer: instance_double(Workspace::InstructionComposer, compose: {"packs" => []}),
      panes: nil, checker: instance_double(Workspace::WorkflowCheck), commands_config: commands_config, lineage: lineage, git: git,
      guard: Workspace::WorkflowGuard.new, excludes: excludes, gate_note: instance_double(Workspace::WorkflowGateNote, notes_dir_of: nil)
    )
  end

  def real_engine(active: [])
    runs = active.map { |run| Workspace::WorkflowRun.from_h(run) }
    store = instance_double(Workspace::WorkflowRunStore, going: runs)
    allow(store).to receive(:on_checkout) { |path| runs.find { |run| File.realpath(run.worktree) == File.realpath(path) } }
    build_engine(store: store)
  end

  before do
    allow(git).to receive_messages(root: root)
    allow(git).to receive(:checkout_layout).and_return({toplevel: root, common_dir: "/src/app/.git", linked: false})
    allow(git).to receive(:valid_branch_name?) { |_path, name| !name.include?("..") }
    allow(git).to receive(:worktree_exists?) { |path| worktrees.include?(path) }
    allow(git).to receive(:branch_exists?) { |name| branches.include?(name) }
    allow(git).to receive(:find_worktree_by_branch).and_return(nil)
    allow(git).to receive(:branch_tracking).and_return({"remote" => nil, "merge" => nil})
    allow(git).to receive(:remote_config_url) { |_path, remote| remotes[remote] }
    allow(git).to receive(:remote_effective_url) { |path, remote| expanded.fetch(remote) { git.remote_config_url(path, remote) } }
    allow(git).to receive(:local_branch_exists?) { |name| local_branches.include?(name) }
    allow(git).to receive(:local_branch_names) { local_branches }
    allow(git).to receive(:branch_names) { (local_branches + branches).uniq }
    allow(catalog).to receive(:find).with("flow", project: anything).and_return(definition)
    allow(ticket_source).to receive(:fetch).and_return(ticket)
    allow(engine).to receive(:preflight) do |definition:, inputs:, **|
      {"workflow" => "flow", "workspace" => "app", "project" => "app", "step" => "plan", "pane" => nil, "inputs" => inputs, "packs" => ["play/binding"]}
    end
    # The explicit-id branch resolves through the catalog's one resolution point; the double
    # answers it the way its find stubs do.
    allow(catalog).to receive(:resolve) { |id, project:| catalog.find(id, project: project) }
  end

  it "reads no project's definitions, and asks no resolver, outside a git checkout" do
    allow(git).to receive(:root).and_return(nil)
    resolver = instance_double(Workspace::WorkflowProject)
    outside = described_class.new(catalog: catalog, workflow_defaults: workflow_defaults, engine: engine, start_ref: start_ref, ticket_source: ticket_source, git: git, project_config: project_config,
      workflow_project: resolver, start: start, workflow: workflow, readiness: readiness, tmux: tmux, agent_commands: agent_commands, excludes: excludes,
      ssh_hosts: ssh_hosts, router: router, new_checkout_commit: new_checkout_commit, start_file_copies: start_file_copies, output: output)

    expect(resolver).not_to receive(:for_directory)

    expect { outside.call(id: "flow", prompt: "x", dry_run: true) }.to raise_error(Workspace::Error)

    expect(catalog).to have_received(:find).with("flow", project: nil)
  end

  it "reads the workflow from the project the one shared resolver names for the checkout" do
    seen = []
    allow(workflow_project).to receive(:for_directory) { |dir| seen << dir && Workspace::WorkflowProject::Resolved.new(project: "team-app", registered: true) }

    command.call(id: "flow", prompt: "x", branch: "mine", dry_run: true)

    expect(seen).to include(root)
    expect(catalog).to have_received(:find).with("flow", project: "team-app")
  end

  it "reads the workflow from no project when the checkout belongs to none the user's config vouches for" do
    allow(workflow_project).to receive(:for_directory).and_return(nil)

    command.call(id: "flow", prompt: "x", branch: "mine", dry_run: true)

    expect(catalog).to have_received(:find).with("flow", project: nil)
  end

  it "reads a default workflow and a lone word from the project the checkout joins" do
    allow(workflow_project).to receive(:for_directory).and_return(instance_double(Workspace::WorkflowProject::Resolved, project: "team-app"))
    allow(workflow_defaults).to receive(:id_for).with("jira", workspace: "team-app").and_return("flow")

    command.call(positional: "PROJ-1", dry_run: true)

    expect(catalog).to have_received(:known?).with("PROJ-1", project: "team-app")
    expect(catalog).to have_received(:find).with("flow", project: "team-app")
  end

  it "refuses an unknown workflow before anything else" do
    allow(catalog).to receive(:find).with("nope", project: anything).and_raise(Workspace::Error.new("No workflow nope.", code: "unknown_workflow"))

    expect { command.call(id: "nope", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workflow") }
  end

  describe "routing a ref" do
    let(:route) { {"workflow" => "flow", "kind" => "jira", "source" => "default", "scope" => "project", "key" => "workflows.by_ref.jira"} }

    it "starts the routed workflow through the normal checks and reports routed in the row" do
      expect(router).to receive(:route).with(kind: "jira", workspace: nil, ref: "PROJ-1", force: false, registered: false).and_return(route)

      row = command.call(ref: "PROJ-1", route: true, dry_run: true)

      expect(row).to include("workflow" => "flow", "outcome" => "dry_run")
      expect(row["routed"]).to eq("ref" => "PROJ-1", "kind" => "jira", "workflow" => "flow", "source" => "default", "scope" => "project", "key" => "workflows.by_ref.jira")
      expect(output.string).to include("Routing PROJ-1 (jira) to flow, this project's default for jira.\n")
      expect(output.string).not_to include("Use --dry-run")
    end

    it "says a project's own definition was chosen, and reports where it was found" do
      allow(router).to receive(:route).and_return(route.merge("definition_source" => "project"))

      row = command.call(ref: "PROJ-1", route: true, dry_run: true)

      expect(output.string).to include("Routing PROJ-1 (jira) to flow (this project's definition), this project's default for jira.")
      expect(row["routed"]).to include("definition_source" => "project")
    end

    it "reads the workflow from the project the checkout joins" do
      allow(project_config).to receive(:existing_name).with("app").and_return("app")
      allow(router).to receive(:route).and_return(route)

      command.call(ref: "PROJ-1", route: true, dry_run: true)

      expect(catalog).to have_received(:find).with("flow", project: "app").at_least(:once)
    end

    it "says how to preview when not a dry run, and names an only fit" do
      allow(router).to receive(:route).and_return(route.merge("source" => "only_fit"))
      allow(start).to receive(:payload).and_raise(Workspace::Error.new("stop", code: "stop"))

      expect { command.call(ref: "PROJ-1", route: true) }.to raise_error(Workspace::Error)

      expect(output.string).to include("the only workflow that fits jira. Use --dry-run to see the steps.")
    end

    it "prints no Routing line when the config does not parse" do
      allow(router).to receive(:route).and_raise(Workspace::ConfigParseError.new("/x/app.yml", "bad"))

      expect { command.call(ref: "PROJ-1", route: true, dry_run: true) }.to raise_error(Workspace::ConfigParseError)
      expect(output.string).not_to include("Routing")
    end

    it "says a global default is global" do
      allow(router).to receive(:route).and_return(route.merge("scope" => "global"))

      command.call(ref: "PROJ-1", route: true, dry_run: true)

      expect(output.string).to include("to flow, your global default for jira.")
    end

    it "escapes control characters of the ref in the line" do
      allow(router).to receive(:route).and_return(route)

      begin
        command.call(ref: "PROJ-1\e[31m", route: true, dry_run: true)
      rescue
        nil
      end

      expect(output.string.lines.first).to start_with("Routing PROJ-1\\e[31m (")
    end

    it "still runs the applies_to check after routing" do
      allow(router).to receive(:route).and_return(route)
      allow(catalog).to receive(:find).with("flow", project: anything).and_return(Workspace::WorkflowDefinition.parse("applies_to: [github_pr]\nsteps:\n  plan:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml"))

      expect { command.call(ref: "PROJ-1", route: true, dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_not_for_ref") }
    end

    it "lets the router's refusal through before anything is read" do
      allow(router).to receive(:route).and_raise(Workspace::Error.new("Several", code: "no_default_workflow"))
      expect(ticket_source).not_to receive(:fetch)

      expect { command.call(ref: "PROJ-1", route: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("no_default_workflow") }
    end

    it "passes force to the router and uses the project the ref would join" do
      allow(project_config).to receive(:existing_name).with("app").and_return("app")
      expect(router).to receive(:route).with(kind: "jira", workspace: "app", ref: "PROJ-1", force: true, registered: true).and_return(route)

      command.call(ref: "PROJ-1", route: true, dry_run: true, force: true)
    end
  end

  describe "applies_to" do
    let(:yaml) { "applies_to: [github_pr]\nsteps:\n  plan:\n    prompt: Go.\n" }

    it "refuses a ref of another kind before the ticket is read or anything is made" do
      expect(ticket_source).not_to receive(:fetch)
      expect(engine).not_to receive(:preflight)
      expect(start).not_to receive(:payload)

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("workflow_not_for_ref")
        expect(e.message).to eq("flow applies to github_pr, not jira. Pass --force to continue.")
        expect(e.details).to include("workflow" => "flow", "kind" => "jira",
          "applies_to" => ["github_pr"])
        expect(e.details).not_to have_key("next")
      }
    end

    it "refuses under --dry-run too" do
      expect { command.call(id: "flow", ref: "PROJ-1", dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_not_for_ref") }
    end

    it "goes on with a warning under force" do
      row = command.call(id: "flow", ref: "PROJ-1", dry_run: true, force: true)

      expect(row["warnings"]).to include("flow applies to github_pr, not jira. Continuing because of --force.")
    end

    it "names the kind of a bare #N, a branch and an issue URL" do
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/12", "cross_repository" => false))
      {"#12" => "github_pr", "my-branch" => "branch", "https://github.com/o/r/issues/5" => "github_issue"}.each do |ref, kind|
        yaml_for = (kind == "github_pr") ? "jira" : "github_pr"
        definition = Workspace::WorkflowDefinition.parse("applies_to: [#{yaml_for}]\nsteps:\n  plan:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
        allow(catalog).to receive(:find).with("flow", project: anything).and_return(definition)

        expect { command.call(id: "flow", ref: ref, dry_run: true) }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("workflow_not_for_ref")
          expect(e.details["kind"]).to eq(kind)
        }
      end
    end

    it "carries the force warning in the dry run row" do
      expect(command.call(id: "flow", ref: "PROJ-1", dry_run: true, force: true)["warnings"].first).to include("Continuing because of --force")
    end

    it "does not check a prompt, which has no ref kind" do
      expect(command.call(id: "flow", prompt: "do it", dry_run: true)["warnings"]).to eq([])
    end

    it "passes a ref of a listed kind" do
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/12", "cross_repository" => false))

      expect(command.call(id: "flow", ref: "https://github.com/o/r/pull/12", dry_run: true)["warnings"]).to eq([])
    end
  end

  it "seeds task from a JIRA ticket's key, title and url" do
    row = command.call(id: "flow", ref: "PROJ-1", dry_run: true)

    expect(row["inputs"]["task"]).to eq("PROJ-1: Fix login (https://acme.atlassian.net/browse/PROJ-1)")
    expect(row["branch"]).to eq("PROJ-1")
    expect(ticket_source).to have_received(:fetch).with(having_attributes(kind: "jira"), chdir: root)
  end

  it "puts the ticket line before the prompt when both are given" do
    row = command.call(id: "flow", ref: "PROJ-1", prompt: "Keep it small.", dry_run: true)

    expect(row["inputs"]["task"]).to eq("PROJ-1: Fix login (https://acme.atlassian.net/browse/PROJ-1)\n\nKeep it small.")
  end

  it "lets --input task= win over the ticket" do
    row = command.call(id: "flow", ref: "PROJ-1", inputs: {"task" => "mine"}, dry_run: true)

    expect(row["inputs"]["task"]).to eq("mine")
  end

  it "seeds only inputs the definition declares" do
    definition = Workspace::WorkflowDefinition.parse("steps:\n  plan:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
    allow(catalog).to receive(:find).with("flow", project: anything).and_return(definition)

    row = command.call(id: "flow", ref: "PROJ-1", dry_run: true)

    expect(row["inputs"]).to eq({})
  end

  it "seeds a declared pr input from a pull request ref's number, never over --input, and not for a branch" do
    definition = Workspace::WorkflowDefinition.parse("inputs:\n  task:\n  pr:\nsteps:\n  plan:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
    allow(catalog).to receive(:find).with("flow", project: anything).and_return(definition)
    pr_ticket = ticket.merge("url" => "https://github.com/o/r/pull/12", "key" => "o/r#12", "cross_repository" => false)

    allow(ticket_source).to receive(:fetch).and_return(pr_ticket)
    expect(command.call(id: "flow", ref: "https://github.com/o/r/pull/12", dry_run: true)["inputs"]).to include("pr" => "12")
    expect(command.call(id: "flow", ref: "https://github.com/o/r/pull/12", inputs: {"pr" => "99"}, dry_run: true)["inputs"]).to include("pr" => "99")
    expect(command.call(id: "flow", ref: "my-branch", dry_run: true)["inputs"]).not_to have_key("pr")
  end

  it "leaves pr empty for an issue or JIRA ref, and for a workflow that does not declare it" do
    with_pr = Workspace::WorkflowDefinition.parse("inputs:\n  pr:\nsteps:\n  plan:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
    allow(catalog).to receive(:find).with("flow", project: anything).and_return(with_pr)
    expect(command.call(id: "flow", ref: "PROJ-1", dry_run: true)["inputs"]).not_to have_key("pr")
    expect(command.call(id: "flow", ref: "https://github.com/o/r/issues/5", dry_run: true)["inputs"]).not_to have_key("pr")

    without = Workspace::WorkflowDefinition.parse("inputs:\n  task:\nsteps:\n  plan:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
    allow(catalog).to receive(:find).with("flow", project: anything).and_return(without)
    allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/12", "cross_repository" => false))
    expect(command.call(id: "flow", ref: "https://github.com/o/r/pull/12", dry_run: true)["inputs"]).not_to have_key("pr")
  end

  it "reports the file the ticket body would go to as spec, only when spec is declared and not given" do
    row = command.call(id: "flow", ref: "PROJ-1", dry_run: true)
    expect(row["inputs"]["spec"]).to eq("/src/app/.worktrees/PROJ-1/.workflow/tickets/PROJ-1.md")

    given = command.call(id: "flow", ref: "PROJ-1", inputs: {"spec" => "x.md"}, dry_run: true)
    expect(given["inputs"]["spec"]).to eq("x.md")

    allow(ticket_source).to receive(:fetch).and_return(ticket.merge("body" => ""))
    expect(command.call(id: "flow", ref: "PROJ-1", dry_run: true)["inputs"]).not_to have_key("spec")
  end

  it "derives the branch from a prompt alone" do
    row = command.call(id: "flow", prompt: "Fix the login bug!", dry_run: true)

    expect(row).to include("branch" => "fix-the-login-bug", "path" => "/src/app/.worktrees/fix-the-login-bug", "would_create" => true)
    expect(row["inputs"]["task"]).to eq("Fix the login bug!")
    expect(ticket_source).not_to have_received(:fetch)
  end

  describe "a prompt that names a ref" do
    let(:yaml) do
      <<~YAML
        inputs:
          task: {required: true}
          pr:
          spec:
        steps:
          plan:
            prompt: Plan {{inputs.task}}.
      YAML
    end

    it "starts the pull request the prompt names, with pr seeded and the whole sentence as the task" do
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/12", "key" => "o/r#12", "cross_repository" => false))

      row = command.call(id: "flow", prompt: "https://github.com/o/r/pull/12 Fix the thing", dry_run: true)

      expect(row).to include("workflow" => "flow", "branch" => "pr-12")
      expect(row["inputs"]["pr"]).to eq("12")
      expect(row["inputs"]["task"]).to eq("o/r#12: Fix login (https://github.com/o/r/pull/12)\n\nhttps://github.com/o/r/pull/12 Fix the thing")
    end

    it "starts the ticket a bare JIRA key in the prompt names" do
      row = command.call(id: "flow", prompt: "Fix the login bug, see PROJ-1", dry_run: true)

      expect(row).to include("branch" => "PROJ-1")
      expect(row["inputs"]["task"]).to eq("PROJ-1: Fix login (https://acme.atlassian.net/browse/PROJ-1)\n\nFix the login bug, see PROJ-1")
      expect(ticket_source).to have_received(:fetch).with(having_attributes(kind: "jira"), chdir: root)
    end

    it "keeps a prompt free text when it names no ref" do
      row = command.call(id: "flow", prompt: "Fix the login bug!", dry_run: true)

      expect(row).to include("branch" => "fix-the-login-bug")
      expect(row["inputs"]).not_to have_key("pr")
      expect(ticket_source).not_to have_received(:fetch)
    end

    it "keeps a prompt free text when it only mentions a pull request of a repository the project does not track" do
      row = command.call(id: "flow", prompt: "Like https://github.com/other/proj/pull/9 but for us", dry_run: true)

      expect(row).to include("branch" => "like-https-github-com-other-proj-pull-9")
      expect(row["inputs"]).not_to have_key("pr")
      expect(ticket_source).not_to have_received(:fetch)
      expect(row["warnings"]).to eq(["https://github.com/other/proj/pull/9 is a repository this project does not track, so it is read as a mention."])
    end

    it "refuses a prompt naming two tickets with the start line that picks one" do
      expect { command.call(id: "flow", prompt: "PROJ-1 and PROJ-2, pick one", dry_run: true) }.to raise_error(Workspace::UsageError) do |e|
        expect(e.message).to include("The prompt names PROJ-1 and PROJ-2. Start one of them")
        expect(e.details["next"].first).to start_with("workspace workflow start flow PROJ-1 --prompt ")
        expect(e.details["next"].first).to include("PROJ-2")
        expect(e.details["refs"]).to eq(%w[PROJ-1 PROJ-2])
      end
    end

    it "refuses a prompt naming two pull requests without an id, naming the start line that picks one" do
      prompt = "https://github.com/o/r/pull/12 and https://github.com/o/r/pull/13, pick one"

      expect { command.call(prompt: prompt, dry_run: true) }.to raise_error(Workspace::UsageError) do |e|
        expect(e.details["next"].first).to start_with("workspace workflow start https://github.com/o/r/pull/12 --prompt ")
        expect(e.details["refs"]).to eq(["https://github.com/o/r/pull/12", "https://github.com/o/r/pull/13"])
      end
    end

    it "prefers a link over a bare key when the prompt names both" do
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/12", "key" => "o/r#12", "cross_repository" => false))

      row = command.call(id: "flow", prompt: "PROJ-1 or https://github.com/o/r/pull/12, whichever", dry_run: true)

      expect(row).to include("branch" => "pr-12")
      expect(row["inputs"]["pr"]).to eq("12")
    end

    it "refuses a prompt naming two tickets for a --file definition with the file's start line" do
      expect { command.call(file: "/defs/flow.yml", prompt: "PROJ-1 and PROJ-2, pick one", dry_run: true) }.to raise_error(Workspace::UsageError) do |e|
        expect(e.details["next"].first).to start_with("workspace workflow start --file /defs/flow.yml PROJ-1 --prompt ")
      end
    end

    it "uses a ref given explicitly as-is and does not mine the prompt for a second one" do
      row = command.call(id: "flow", ref: "PROJ-1", prompt: "see https://github.com/o/r/pull/12", dry_run: true)

      expect(row).to include("branch" => "PROJ-1")
      expect(row["inputs"]).not_to have_key("pr")
      expect(ticket_source).to have_received(:fetch).with(having_attributes(kind: "jira"), chdir: root)
    end

    it "refuses --branch beside a prompt whose sentence names a ref, saying the ref brought its own branch" do
      expect { command.call(id: "flow", prompt: "see PROJ-1", branch: "mine", dry_run: true) }.to raise_error(
        Workspace::UsageError, "--branch names the branch for a --prompt; with a REF, even one the prompt names, the branch comes from the ref."
      )
    end

    it "keeps the untracked-repository warning on the two-refs refusal" do
      expect { command.call(id: "flow", prompt: "PROJ-1 and PROJ-2 and https://github.com/other/proj/pull/9, pick one", dry_run: true) }.to raise_error(Workspace::UsageError) do |e|
        expect(e.details["warnings"]).to eq(["https://github.com/other/proj/pull/9 is a repository this project does not track, so it is read as a mention."])
        expect(e.details["refs"]).to eq(["PROJ-1", "PROJ-2"])
      end
    end
  end

  describe "an input-only start" do
    let(:yaml) do
      <<~YAML
        inputs:
          task: {required: true}
          pr: {required: true}
        steps:
          plan:
            prompt: Plan {{inputs.task}} for {{inputs.pr}}.
      YAML
    end

    it "starts when every required input is given, and reads no ticket" do
      row = command.call(id: "flow", inputs: {"task" => "Fix the login bug", "pr" => "12"}, dry_run: true)

      expect(row).to include("outcome" => "dry_run", "branch" => "fix-the-login-bug", "would_create" => true)
      expect(ticket_source).not_to have_received(:fetch)
    end

    it "names the branch from the task input, under an explicit --branch" do
      worktrees << "/src/app/.worktrees/mine"
      row = command.call(id: "flow", inputs: {"task" => "Fix the login bug", "pr" => "12"}, branch: "mine", dry_run: true)

      expect(row).to include("branch" => "mine", "would_create" => false)
    end

    it "falls through to input_required, not the usage error, when a required input is missing" do
      allow(engine).to receive(:preflight).and_raise(Workspace::Error.new("Workflow flow needs input pr. Pass --input pr=VALUE.", code: "input_required"))

      expect { command.call(id: "flow", inputs: {"task" => "Fix the login bug"}, dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("input_required") }
    end

    it "keeps the usage refusal when no input is given at all" do
      expect { command.call(id: "flow") }.to raise_error(Workspace::UsageError, /REF.*or --prompt/)
    end

    it "starts from a --file definition with every required input given" do
      file_definition = Workspace::WorkflowDefinition.parse(yaml, id: "flow", source: "file", path: "/defs/flow-file.yml")
      allow(catalog).to receive(:load_file!).with("/defs/flow-file.yml", project: anything).and_return(file_definition)
      allow(catalog).to receive(:locate).and_return(nil)

      row = command.call(file: "/defs/flow-file.yml", inputs: {"task" => "Fix the login bug", "pr" => "12"}, dry_run: true)

      expect(row).to include("outcome" => "dry_run", "workflow" => "flow", "branch" => "fix-the-login-bug")
    end

    it "refuses with the exact start line, --branch and the id's slug added, when nothing names the branch" do
      expect { command.call(id: "flow", inputs: {"pr" => "12"}, dry_run: true) }.to raise_error(Workspace::UsageError) do |e|
        expect(e.message).to include("Name the branch an input-only start works on: `workspace workflow start flow --input pr=12 --branch flow`.")
        expect(e.details["next"]).to eq(["workspace workflow start flow --input pr=12 --branch flow"])
      end
    end

    it "refuses the same way for a --file definition, naming the file's start line" do
      file_definition = Workspace::WorkflowDefinition.parse(yaml, id: "flow", source: "file", path: "/defs/flow-file.yml")
      allow(catalog).to receive(:load_file!).with("/defs/flow-file.yml", project: anything).and_return(file_definition)
      allow(catalog).to receive(:locate).and_return(nil)

      expect { command.call(file: "/defs/flow-file.yml", inputs: {"pr" => "12"}, dry_run: true) }.to raise_error(Workspace::UsageError) do |e|
        expect(e.details["next"]).to eq(["workspace workflow start --file /defs/flow-file.yml --input pr=12 --branch flow"])
      end
    end
  end

  describe "a derived branch from the caller" do
    it "names the branch instead of the prompt's slug" do
      row = command.call(id: "flow", prompt: "Fix the login bug!", derived_branch: "login-fix", dry_run: true)

      expect(row).to include("branch" => "login-fix", "path" => "/src/app/.worktrees/login-fix", "would_create" => true)
      expect(row["inputs"]["task"]).to eq("Fix the login bug!")
    end

    it "loses to an explicit branch" do
      row = command.call(id: "flow", prompt: "Fix the login bug!", branch: "explicit", derived_branch: "login-fix", dry_run: true)

      expect(row).to include("branch" => "explicit", "path" => "/src/app/.worktrees/explicit")
    end

    it "still refuses a branch or worktree that exists with branch_exists" do
      branches << "login-fix"
      expect { command.call(id: "flow", prompt: "Fix it", derived_branch: "login-fix", dry_run: true) }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("branch_exists")
        expect(e.details).to include("branch" => "login-fix")
      end

      branches.clear
      worktrees << "/src/app/.worktrees/login-fix"
      expect { command.call(id: "flow", prompt: "Fix it", derived_branch: "login-fix") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("branch_exists") }
    end

    it "does not touch an explicit --branch, which is reused" do
      branches << "mine"
      worktrees << "/src/app/.worktrees/mine"

      row = command.call(id: "flow", prompt: "x", branch: "mine", dry_run: true)

      expect(row).to include("branch" => "mine", "would_create" => false)
    end

    it "checks the agent kind on its own for go" do
      allow(agent_commands).to receive(:kind).and_return("codex")

      expect { command.check_agent_kind!(nil, project_workspace: "app") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_needs_claude") }
      expect { command.check_agent_kind!("claude", project_workspace: "app") }.not_to raise_error
    end
  end

  describe "an own branch from the caller" do
    it "keeps a prompt with one ticket key as free text on the given branch" do
      row = command.call(id: "flow", prompt: "Fix PROJ-1 today", own_branch: "item-1", dry_run: true)

      expect(row).to include("branch" => "item-1", "would_create" => true, "ticket" => nil)
      expect(row["inputs"]["task"]).to eq("Fix PROJ-1 today")
      expect(ticket_source).not_to have_received(:fetch)
    end

    it "keeps a prompt with two ticket keys as free text, with no refusal" do
      row = command.call(id: "flow", prompt: "PROJ-1 and PROJ-2, pick one", own_branch: "item-2", dry_run: true)

      expect(row).to include("branch" => "item-2")
      expect(row["warnings"]).to eq([])
    end

    it "reuses an existing worktree of that name" do
      branches << "item-1"
      worktrees << "/src/app/.worktrees/item-1"

      row = command.call(id: "flow", prompt: "x", own_branch: "item-1", dry_run: true)

      expect(row).to include("branch" => "item-1", "would_create" => false)
    end

    it "starts with only a workflow id" do
      row = command.call(id: "flow", own_branch: "item-3", dry_run: true)

      expect(row).to include("outcome" => "dry_run", "branch" => "item-3", "would_create" => true)
    end

    it "is refused with a ref" do
      expect { command.call(id: "flow", ref: "PROJ-1", own_branch: "item-1", dry_run: true) }.to raise_error(Workspace::UsageError, /own_branch/)
    end

    it "leaves the --branch refusal beside a prompt that names a ref as it was" do
      expect { command.call(id: "flow", prompt: "see PROJ-1", branch: "mine", dry_run: true) }.to raise_error(
        Workspace::UsageError, "--branch names the branch for a --prompt; with a REF, even one the prompt names, the branch comes from the ref."
      )
    end
  end

  it "asks for --branch when the prompt has no letters or digits" do
    expect { command.call(id: "flow", prompt: "!!!") }.to raise_error(Workspace::UsageError, /--branch/)
  end

  it "needs a ref or a prompt, and not a ref with --branch" do
    expect { command.call(id: "flow") }.to raise_error(Workspace::UsageError, /REF.*or --prompt/)
    expect { command.call(id: "flow", ref: "PROJ-1", branch: "x") }.to raise_error(Workspace::UsageError, /--branch/)
  end

  it "refuses an invalid --branch" do
    expect { command.call(id: "flow", prompt: "x", branch: "bad..name") }.to raise_error(Workspace::UsageError, /not a valid branch name/)
  end

  it "refuses a derived branch that exists, or whose worktree does, with branch_exists" do
    branches << "fix-login"
    expect { command.call(id: "flow", prompt: "Fix login") }.to raise_error(Workspace::Error) do |e|
      expect(e.code).to eq("branch_exists")
      expect(e.details).to include("branch" => "fix-login", "worktree" => false)
    end

    branches.clear
    worktrees << "/src/app/.worktrees/fix-login"
    expect { command.call(id: "flow", prompt: "Fix login", dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("branch_exists") }
  end

  it "reuses an existing workspace for a named --branch or a ticket ref" do
    branches << "mine"
    worktrees << "/src/app/.worktrees/mine" << "/src/app/.worktrees/proj-1"
    local_branches << "proj-1"

    named = command.call(id: "flow", prompt: "x", branch: "mine", dry_run: true)
    ticketed = command.call(id: "flow", ref: "PROJ-1", dry_run: true)

    expect([named["would_create"], ticketed["would_create"]]).to eq([false, false])
  end

  it "refuses a derived branch that exists only on the remote or as a plain directory" do
    branches << "fix-login"
    expect { command.call(id: "flow", prompt: "Fix login") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("branch_exists") }

    branches.clear
    Dir.mktmpdir do |dir|
      allow(git).to receive(:root).and_return(dir)
      FileUtils.mkdir_p(File.join(dir, ".worktrees", "fix-login"))
      expect { command.call(id: "flow", prompt: "Fix login") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("branch_exists") }
    end
  end

  it "reports the worktree where start would adopt a branch checked out elsewhere" do
    local_branches << "proj-1"
    allow(git).to receive(:find_worktree_by_branch).with("proj-1", repo: root).and_return("/elsewhere/proj-1")

    row = command.call(id: "flow", ref: "PROJ-1", dry_run: true)

    expect(row).to include("path" => "/elsewhere/proj-1", "would_create" => false)
  end

  it "checks the agent kind of a reused worktree's own workspace, and the project's under its normalized name" do
    local_branches << "proj-1"
    worktrees << "/src/app/.worktrees/proj-1"
    allow(project_config).to receive(:existing_name).with("app").and_return("App")
    allow(project_config).to receive(:project_root_for).with("App").and_return(root)
    allow(agent_commands).to receive(:kind).with("App").and_return("claude")
    allow(agent_commands).to receive(:kind).with("app.worktree-proj-1").and_return("codex")

    expect { command.call(id: "flow", ref: "PROJ-1", dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_needs_claude") }
  end

  it "refuses before anything is made when the agent kind is not claude" do
    allow(agent_commands).to receive(:kind).with("app").and_return("codex")
    expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e| expect([e.code, e.details]).to eq(["workflow_needs_claude", {"agent_kind" => "codex"}]) }
    expect { command.call(id: "flow", ref: "PROJ-1", agent_kind: "codex") }.to raise_error(Workspace::Error)
    expect(ticket_source).not_to have_received(:fetch)
    expect { command.call(id: "flow", ref: "PROJ-1", agent_kind: "claude", dry_run: true) }.not_to raise_error
  end

  it "adds the ticket title's words to the branch with slug" do
    expect(command.call(id: "flow", ref: "PROJ-1", slug: true, dry_run: true)["branch"]).to eq("PROJ-1-fix-login")
  end

  it "reuses an old uppercase slug branch for the key with slug" do
    branches << "PROJ-1-fix-login"
    worktrees << "/src/app/.worktrees/PROJ-1-fix-login"

    row = command.call(id: "flow", ref: "PROJ-1", slug: true, dry_run: true)

    expect(row["branch"]).to eq("PROJ-1-fix-login")
    expect(row["would_create"]).to be(false)
    expect(ticket_source).to have_received(:fetch).with(an_object_having_attributes(key: "PROJ-1"), anything)
  end

  it "plans the real name of a branch only origin has, read from the project's root" do
    allow(git).to receive(:local_branch_names).with(root).and_return([])
    allow(git).to receive(:branch_names).with(root).and_return(%w[Proj-1])

    row = command.call(id: "flow", ref: "PROJ-1", dry_run: true)

    expect(row["branch"]).to eq("Proj-1")
    expect(ticket_source).to have_received(:fetch).with(an_object_having_attributes(key: "PROJ-1"), anything)
  end

  describe "a ticket that can't be read" do
    before { allow(ticket_source).to receive(:fetch).and_raise(Workspace::Error.new("no jira", code: "ticket_source_unavailable")) }

    it "is refused when it was the only source of task" do
      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("ticket_source_unavailable") }
    end

    it "is a warning when --prompt gives the task" do
      row = command.call(id: "flow", ref: "PROJ-1", prompt: "Fix login", dry_run: true)

      expect(row["inputs"]["task"]).to eq("Fix login")
      expect(row["warnings"]).to contain_exactly(/PROJ-1.*no jira/)
      expect(row["ticket"]).to be_nil
    end

    it "is a warning when --input task= gives the task" do
      row = command.call(id: "flow", ref: "PROJ-1", inputs: {"task" => "x"}, dry_run: true)

      expect(row["warnings"].size).to eq(1)
    end

    it "warns that --slug was ignored" do
      row = command.call(id: "flow", ref: "PROJ-1", prompt: "Fix login", slug: true, dry_run: true)

      expect(row["branch"]).to eq("PROJ-1")
      expect(row["warnings"]).to include("--slug ignored: ticket unreadable")
    end

    it "is a warning, not a refusal, when the definition has no task input" do
      bare = Workspace::WorkflowDefinition.parse("steps:\n  plan:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
      allow(catalog).to receive(:find).with("flow", project: anything).and_return(bare)

      row = command.call(id: "flow", ref: "PROJ-1", dry_run: true)

      expect(row["warnings"].size).to eq(1)
    end

    it "does not hide a ticket_not_found as a warning when it was the only source" do
      allow(ticket_source).to receive(:fetch).and_raise(Workspace::Error.new("none", code: "ticket_not_found"))

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("ticket_not_found") }
    end
  end

  it "refuses a missing required input as preflight does" do
    allow(engine).to receive(:preflight).and_raise(Workspace::Error.new("needs task", code: "input_required"))

    expect { command.call(id: "flow", ref: "feature/x") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("input_required") }
  end

  it "keeps input_required's message and names the workflow run that fills the missing input from the branch" do
    allow(engine).to receive(:preflight).and_raise(Workspace::Error.new("Workflow flow needs input pr. Pass --input pr=VALUE.", code: "input_required",
      details: {"workflow" => "flow", "inputs" => [{"name" => "pr"}]}))

    expect { command.call(id: "flow", inputs: {"task" => "do it"}, dry_run: true) }.to raise_error(Workspace::Error) do |e|
      expect(e.message).to eq("Workflow flow needs input pr. Pass --input pr=VALUE.")
      expect(e.details).to include("workflow" => "flow", "inputs" => [{"name" => "pr"}])
      expect(e.details["next"].first).to start_with("workspace workflow run flow --input task=do\\ it")
    end
  end

  it "leaves the not-yet-written spec file out of input_required's suggested run command" do
    allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/12", "key" => "o/r#12", "cross_repository" => false))
    allow(engine).to receive(:preflight).and_raise(Workspace::Error.new("Workflow flow needs input pr. Pass --input pr=VALUE.", code: "input_required",
      details: {"workflow" => "flow", "inputs" => [{"name" => "pr"}]}))

    expect { command.call(id: "flow", ref: "https://github.com/o/r/pull/12", dry_run: true) }.to raise_error(Workspace::Error) do |e|
      expect(e.details["next"].first).to start_with("workspace workflow run flow --input task=")
      expect(e.details["next"].first).not_to include("spec=")
    end
  end

  it "keeps a spec file the person passed with --input in input_required's suggested run command" do
    allow(engine).to receive(:preflight).and_raise(Workspace::Error.new("Workflow flow needs input pr. Pass --input pr=VALUE.", code: "input_required",
      details: {"workflow" => "flow", "inputs" => [{"name" => "pr"}]}))

    expect { command.call(id: "flow", inputs: {"spec" => "notes/ticket.md"}, branch: "flow", dry_run: true) }.to raise_error(Workspace::Error) do |e|
      expect(e.details["next"].first).to eq("workspace workflow run flow --input spec=notes/ticket.md")
    end
  end

  it "hands preflight the seeded pr, so its pattern check sees it" do
    definition = Workspace::WorkflowDefinition.parse("inputs:\n  pr: {pattern: '[0-9]+'}\nsteps:\n  plan:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
    allow(catalog).to receive(:find).with("flow", project: anything).and_return(definition)
    allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/12", "key" => "o/r#12", "cross_repository" => false))
    allow(engine).to receive(:preflight).and_raise(Workspace::Error.new("bad", code: "invalid_input"))

    expect { command.call(id: "flow", ref: "https://github.com/o/r/pull/12") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_input") }
    expect(engine).to have_received(:preflight).with(hash_including(inputs: hash_including("pr" => "12")))
  end

  it "preflights against the main checkout, with no pane, and checks no tree for a checkout it will make" do
    command.call(id: "flow", ref: "PROJ-1", dry_run: true)

    expect(engine).to have_received(:preflight).with(hash_including(workspace: "app", worktree: root, pane: nil, tree: nil))
  end

  it "checks the tree of a reused or adopted checkout" do
    local_branches << "proj-1"
    worktrees << "/src/app/.worktrees/proj-1"
    command.call(id: "flow", ref: "PROJ-1", dry_run: true)
    expect(engine).to have_received(:preflight).with(hash_including(tree: "/src/app/.worktrees/proj-1"))

    allow(git).to receive(:find_worktree_by_branch).with("mine", repo: root).and_return("/elsewhere/mine")
    command.call(id: "flow", prompt: "x", branch: "mine", dry_run: true)
    expect(engine).to have_received(:preflight).with(hash_including(tree: "/elsewhere/mine"))
  end

  describe "a dirty reused checkout" do
    let(:repo) { Dir.mktmpdir("wfs-dirty") }
    let(:guarded) do
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
        inputs:
          task:
        steps:
          look:
            prompt: Look.
            guard: unchanged
      YAML
    end

    before do
      git_env = {"GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_NOSYSTEM" => "1"}
      system(git_env, "git", "-C", repo, "init", "-q", "-b", "main", exception: true)
      QuietGit.configure(repo)
      File.write(File.join(repo, "a.txt"), "one\n")
      system(git_env, "git", "-C", repo, "add", "a.txt", exception: true)
      system(git_env, "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init", exception: true)
      File.write(File.join(repo, "a.txt"), "two\n")
      allow(git).to receive(:find_worktree_by_branch).with("mine", repo: root).and_return(repo)
    end

    after { FileUtils.remove_entry(repo) }

    it "is refused with dirty_worktree, also in a dry run, for a guarded workflow" do
      allow(catalog).to receive(:find).with("flow", project: anything).and_return(guarded)
      expect(start).not_to receive(:payload)

      [true, false].each do |dry_run|
        expect { build_command(real_engine).call(id: "flow", prompt: "x", branch: "mine", dry_run: dry_run) }.to raise_error(Workspace::Error) do |e|
          expect(e.code).to eq("dirty_worktree")
          expect(e.details).to include("path" => repo, "guard" => "tracked_changed", "files" => ["a.txt"])
        end
      end
    end

    it "is refused with checkout_has_run, also in a dry run, when a run is going in the reused checkout" do
      holder = {"id" => "wr_9", "worktree" => repo, "current" => "plan", "state" => "running"}
      expect(start).not_to receive(:payload)

      [true, false].each do |dry_run|
        expect { build_command(real_engine(active: [holder])).call(id: "flow", prompt: "x", branch: "mine", dry_run: dry_run) }.to raise_error(Workspace::Error) do |e|
          expect(e.code).to eq("checkout_has_run")
          expect(e.details).to include("run_id" => "wr_9", "next" => ["workspace workflow cancel wr_9"])
        end
      end
    end

    it "is not refused, in a dry run, for a workflow with no guarded step" do
      unguarded = Workspace::WorkflowDefinition.parse("inputs:\n  task:\nsteps:\n  look:\n    prompt: Look.\n", id: "flow", source: "global", path: "/defs/flow.yml")
      allow(catalog).to receive(:find).with("flow", project: anything).and_return(unguarded)

      row = build_command(real_engine).call(id: "flow", prompt: "x", branch: "mine", dry_run: true)

      expect(row).to include("outcome" => "dry_run", "path" => repo, "would_create" => false)
    end

    it "is refused for rpiv, whose research and plan steps are guarded" do
      rpiv = Workspace::WorkflowDefinition.parse(File.read(File.join(PROJECT_ROOT, "lib", "workflows", "rpiv.yml")), id: "rpiv", source: "preset", path: "rpiv.yml", import_lookup: PresetSimulation.import_lookup)
      allow(catalog).to receive(:find).with("rpiv", project: anything).and_return(rpiv)

      expect { build_command(real_engine).call(id: "rpiv", prompt: "x", branch: "mine", dry_run: true) }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("dirty_worktree")
        expect(e.details).to include("path" => repo, "files" => ["a.txt"])
      end
    end
  end

  describe "where a workflow's needed files are judged" do
    let(:yaml) { "needs:\n  files: [script/setup, .env]\nsteps:\n  plan:\n    prompt: Go.\n" }
    let(:place) { Workspace::WorkflowNeeds::Place }
    let(:places) { [] }
    let(:id) { "a" * 40 }

    before do
      allow(start_file_copies).to receive(:available).with(project_name: "app", source_root: root).and_return([".env"])
      allow(new_checkout_commit).to receive(:call).and_return(answer(commit: id, label: "origin/main"))
      allow(engine).to receive(:preflight) do |inputs:, place: :none, **|
        places << place
        {"workflow" => "flow", "step" => "plan", "inputs" => inputs, "packs" => []}
      end
    end

    def answer(commit: nil, label: nil, unreadable: nil)
      Workspace::NewCheckoutCommit::Answer.new(commit: commit, label: label, unreadable: unreadable)
    end

    it "is the commit a new worktree will hold, read in the main checkout, plus the copied files" do
      command.call(id: "flow", ref: "topic", base: "origin/main", dry_run: true)

      expect(new_checkout_commit).to have_received(:call).with(root, branch: "topic", base: "origin/main", pull_request: nil).once
      expect(places).to eq([place.in_commit(repo: root, commit: id, label: "origin/main", copied: [".env"])])
    end

    it "is the project's main checkout, not the linked worktree the command runs in" do
      linked = "/src/app/.worktrees/other"
      allow(git).to receive(:root).and_return(linked)
      allow(start_ref).to receive(:project).and_return(Workspace::StartRef::Project.new(root: root, name: "app", from_worktree: true))

      command.call(id: "flow", ref: "topic", dry_run: true)

      expect(new_checkout_commit).to have_received(:call).with(root, branch: "topic", base: nil, pull_request: nil)
      expect(places).to eq([place.in_commit(repo: root, commit: id, label: "origin/main", copied: [".env"])])
    end

    it "asks for the copied files by the project's workspace name, as start does" do
      allow(project_config).to receive(:existing_name).with("app").and_return("team-app")
      allow(start_file_copies).to receive(:available).with(project_name: "team-app", source_root: root).and_return(["config/x.yml"])

      command.call(id: "flow", ref: "topic", dry_run: true)

      expect(places.first.copied).to eq(["config/x.yml"])
    end

    it "names a bare #N's repository as the fork check read it" do
      remotes["upstream"] = "https://github.com/up/r.git"
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/up/r/pull/12", "cross_repository" => false))

      command.call(id: "flow", ref: "#12", dry_run: true)

      expect(new_checkout_commit).to have_received(:call) do |_root, branch:, pull_request:, **|
        expect(branch).to eq("pr-12")
        expect(pull_request[:number].to_s).to eq("12")
        expect(pull_request[:repo]).to eq("github.com/up/r")
      end
    end

    it "is unreadable, with the reason, when the commit can't be named" do
      allow(new_checkout_commit).to receive(:call).and_return(answer(label: "pull request #12", unreadable: "pull request #12 could not be fetched from origin"))

      command.call(id: "flow", ref: "topic", dry_run: true)

      expect(places).to eq([place.unreadable("pull request #12 could not be fetched from origin", label: "pull request #12", copied: [".env"])])
    end

    it "is a reused worktree's directory plus the copied files" do
      worktrees << "/src/app/.worktrees/topic"

      command.call(id: "flow", ref: "topic", dry_run: true)

      expect(places).to eq([place.in_directory("/src/app/.worktrees/topic", copied: [".env"])])
      expect(new_checkout_commit).not_to have_received(:call)
    end

    {"PROJ-1" => "the plain key", "PROJ-1-old-title" => "an older title"}.each do |branch, what|
      it "is the worktree --slug reuses when it is on #{what}, as start picks it" do
        allow(git).to receive(:worktree_branches).with(repo: root).and_return(["main", branch])
        allow(git).to receive(:find_worktree_by_branch).with("PROJ-1-fix-login", repo: root).and_return(nil)
        allow(git).to receive(:find_worktree_by_branch).with(branch, repo: root).and_return("/src/app/.worktrees/#{branch}")

        command.call(id: "flow", ref: "PROJ-1", slug: true, dry_run: true)

        expect(places).to eq([place.in_directory("/src/app/.worktrees/#{branch}", copied: [".env"])])
        expect(new_checkout_commit).not_to have_received(:call)
      end
    end

    it "is the new commit with --slug when no worktree is the ticket's" do
      allow(git).to receive(:worktree_branches).with(repo: root).and_return(["main", "PROJ-12"])

      command.call(id: "flow", ref: "PROJ-1", slug: true, dry_run: true)

      expect(new_checkout_commit).to have_received(:call).with(root, branch: "PROJ-1-fix-login", base: nil, pull_request: nil)
    end

    it "is an adopted worktree's directory plus the copied files" do
      allow(git).to receive(:find_worktree_by_branch).with("topic", repo: root).and_return("/elsewhere/topic")

      command.call(id: "flow", ref: "topic", dry_run: true)

      expect(places).to eq([place.in_directory("/elsewhere/topic", copied: [".env"])])
      expect(new_checkout_commit).not_to have_received(:call)
    end

    it "is the checkout alone when the workflow runs in place, where nothing is copied" do
      Dir.mktmpdir do |dir|
        checkout = File.join(dir, ".worktrees", "topic")
        FileUtils.mkdir_p(checkout)
        worktrees << checkout
        allow(git).to receive(:root).and_return(dir)
        allow(workflow).to receive(:run).and_return({})

        command.call(id: "flow", ref: "topic", here: described_class::Here.new(workspace: "app.topic", path: checkout, caller_pane: nil), dry_run: true)

        expect(places).to eq([place.in_directory(checkout)])
        expect(start_file_copies).not_to have_received(:available)
        expect(new_checkout_commit).not_to have_received(:call)
      end
    end

    it "names no commit, so fetches nothing, for a fork's pull request or a branch that tracks another repository" do
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/12", "cross_repository" => true))
      local_branches << "theirs"
      allow(git).to receive(:branch_tracking).with(root, "theirs").and_return({"remote" => "alice", "merge" => "refs/heads/theirs"})

      ["#12", "theirs"].each do |ref|
        expect { command.call(id: "flow", ref: ref, dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("fork_pull_request") }
      end
      expect(new_checkout_commit).not_to have_received(:call)
    end

    it "names no commit and passes no place when the workflow needs no files" do
      ["", "needs:\n  programs: [git]\n"].each do |needs|
        allow(catalog).to receive(:find).and_return(Workspace::WorkflowDefinition.parse("#{needs}steps:\n  plan:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml"))
        command.call(id: "flow", ref: "topic", base: "nope", dry_run: true)
      end

      expect(places).to eq(%i[none none])
      expect(new_checkout_commit).not_to have_received(:call)
      expect(start_file_copies).not_to have_received(:available)
    end

    it "refuses an unknown base before anything is made, also in a dry run, and keeps the warnings" do
      allow(workflow_defaults).to receive(:id_for).and_return("flow")
      allow(new_checkout_commit).to receive(:call).and_raise(Workspace::Error.new("--base \"nope\" is not a branch", code: "unknown_base", details: {"base" => "nope"}))
      expect(start).not_to receive(:payload)

      [true, false].each do |dry_run|
        expect { command.call(positional: "topic", base: "nope", dry_run: dry_run) }.to raise_error(Workspace::Error) do |e|
          expect(e.code).to eq("unknown_base")
          expect(e.details).to match("base" => "nope", "warnings" => [a_string_including("read as a branch")])
        end
      end
      expect(engine).not_to have_received(:preflight)
    end

    it "keeps the warnings and the missing items when the needs are not met" do
      missing = [{"kind" => "file", "name" => "script/setup"}]
      allow(workflow_defaults).to receive(:id_for).and_return("flow")
      allow(engine).to receive(:preflight).and_raise(Workspace::Error.new("flow needs things", code: "workflow_needs_unmet", details: {"missing" => missing}))
      expect(start).not_to receive(:payload)

      expect { command.call(positional: "topic") }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("workflow_needs_unmet")
        expect(e.details).to match("missing" => missing, "warnings" => [a_string_including("read as a branch")])
      end
    end
  end

  describe "a pull request from a fork" do
    let(:pr_ticket) { ticket.merge("url" => "https://github.com/o/r/pull/12", "cross_repository" => true) }

    before { allow(ticket_source).to receive(:fetch).and_return(pr_ticket) }

    it "is refused before any worktree, check or agent, also in a dry run" do
      expect(start).not_to receive(:payload)
      expect(git).not_to receive(:find_worktree_by_branch)
      expect(git).not_to receive(:worktree_exists?)

      [true, false].each do |dry_run|
        expect { command.call(id: "flow", ref: "#12", prompt: "x", dry_run: dry_run) }.to raise_error(Workspace::Error) do |e|
          expect(e.code).to eq("fork_pull_request")
          expect(e.details).to eq("pr" => 12, "url" => "https://github.com/o/r/pull/12", "cross_repository" => true, "reason" => "cross_repository", "next" => ["workspace start '#12'"])
          expect(e.message).to include("comes from a fork", "workspace start '#12'", "workspace workflow run flow")
        end
      end
      expect(engine).not_to have_received(:preflight)
    end

    it "is refused when gh can't say whether it is from a fork" do
      pr_ticket["cross_repository"] = nil

      expect { command.call(id: "flow", ref: "o/r#12", dry_run: true) }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("fork_pull_request")
        expect(e.details["cross_repository"]).to be_nil
        expect(e.message).to include("Could not tell whether the pull request o/r#12 comes from a fork")
      end
    end

    it "is refused for every workflow, rpiv too" do
      allow(catalog).to receive(:find).with("rpiv", project: anything).and_return(Workspace::WorkflowDefinition.parse("steps:\n  plan:\n    prompt: Go.\n", id: "rpiv", source: "preset", path: "rpiv.yml", import_lookup: PresetSimulation.import_lookup))

      expect { command.call(id: "rpiv", ref: "#12", dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("fork_pull_request") }
    end

    %w[ticket_not_found ticket_source_unavailable].each do |code|
      it "is refused with #{code} when it can't be read, even with --prompt" do
        allow(ticket_source).to receive(:fetch).and_raise(Workspace::Error.new("no", code: code))

        expect { command.call(id: "flow", ref: "#12", prompt: "x", dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq(code) }
        expect { command.call(id: "flow", ref: "#12", inputs: {"task" => "x"}, dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq(code) }
      end
    end

    it "leaves an unreadable issue a warning with --prompt" do
      allow(ticket_source).to receive(:fetch).and_raise(Workspace::Error.new("no", code: "ticket_not_found"))

      row = command.call(id: "flow", ref: "https://github.com/o/r/issues/5", prompt: "x", dry_run: true)

      expect(row["warnings"].size).to eq(1)
    end
  end

  describe "the repository a pull request is read from and checked out from" do
    let(:dir) { Dir.mktmpdir("wfs-pr") }
    let(:gh_calls) { [] }
    let(:real_source) do
      runner = lambda do |argv, chdir:, timeout:|
        gh_calls << argv
        [JSON.generate("title" => "T", "body" => "", "url" => "https://github.com/o/r/pull/12", "isCrossRepository" => false), "", true]
      end
      Workspace::TicketSource.new(runner: runner, which: ->(_) { true })
    end

    before do
      allow(git).to receive(:root).and_return(dir)
      allow(start).to receive(:payload) do |input, **|
        checkouts << input
        {exit_code: 1, json: {"ok" => false, "error" => "stop here", "code" => "usage"}}
      end
    end

    let(:checkouts) { [] }

    after { FileUtils.remove_entry(dir) }

    {"#12" => nil, "o/r#12" => "o/r", "https://github.com/o/r/pull/12" => "o/r"}.each do |ref, viewed_with|
      it "is the same for #{ref}" do
        command = described_class.new(catalog: catalog, workflow_defaults: workflow_defaults, engine: engine, start_ref: start_ref, ticket_source: real_source, git: git, project_config: project_config,
          workflow_project: workflow_project, start: start, workflow: workflow, readiness: readiness, tmux: tmux, agent_commands: agent_commands, excludes: excludes, ssh_hosts: ssh_hosts, router: router, new_checkout_commit: new_checkout_commit, start_file_copies: start_file_copies, output: output)

        expect { command.call(id: "flow", ref: ref) }.to raise_error(Workspace::Error, /stop here/)

        view = gh_calls.first
        expect(view.include?("--repo") ? view[view.index("--repo") + 1] : nil).to eq(viewed_with)
        # A bare #12 is viewed in the checkout's repository, which answered o/r; the checkout names it.
        expect(checkouts.map { |input| start_ref.call(input).pr[:repo] }).to eq(["o/r"])
      end
    end
  end

  it "makes the workspace in the root it was given, not the working directory's repository" do
    allow(git).to receive(:root).and_return("/src/other")
    allow(start).to receive(:payload).and_raise(Workspace::Error.new("stop", code: "stop"))

    expect { command.call(id: "flow", prompt: "x", root: root) }.to raise_error(Workspace::Error, "stop")

    expect(start).to have_received(:payload).with(anything, hash_including(root: root))
  end

  describe "a reused or adopted branch that tracks another repository" do
    before { allow(git).to receive(:find_worktree_by_branch).with("feature", repo: root).and_return("/elsewhere/feature") }

    def refusal
      command.call(id: "flow", prompt: "x", branch: "feature", dry_run: true)
      nil
    rescue Workspace::Error => e
      e
    end

    it "is refused when it merges a pull request ref, with nothing made" do
      allow(git).to receive(:branch_tracking).with("/elsewhere/feature", "feature").and_return({"remote" => "origin", "merge" => "refs/pull/7/head"})
      expect(start).not_to receive(:payload)

      e = refusal
      expect(e.code).to eq("fork_pull_request")
      expect(e.details).to eq("branch" => "feature", "path" => "/elsewhere/feature", "reason" => "pull_ref", "next" => ["workspace start feature"])
      expect(e.message).to include("workspace start feature")
      expect(engine).not_to have_received(:preflight)
    end

    it "is refused when its remote is a URL, or a remote with no URL" do
      allow(git).to receive(:branch_tracking).and_return({"remote" => "https://github.com/fork/r.git", "merge" => "refs/heads/feature"})
      expect(refusal.details["reason"]).to eq("url_remote")

      allow(git).to receive(:branch_tracking).and_return({"remote" => "git@github.com:fork/r.git", "merge" => "refs/heads/feature"})
      expect(refusal.details["reason"]).to eq("url_remote")

      allow(git).to receive(:branch_tracking).and_return({"remote" => "gone", "merge" => "refs/heads/feature"})
      expect(refusal.details["reason"]).to eq("unknown_remote")
    end

    it "is refused when its remote is another repository than origin's, and passes for the same one" do
      allow(git).to receive(:branch_tracking).and_return({"remote" => "upstream", "merge" => "refs/heads/feature"})
      allow(git).to receive(:remote_config_url).with("/elsewhere/feature", "origin").and_return("git@github.com:O/R.git")
      allow(git).to receive(:remote_config_url).with("/elsewhere/feature", "upstream").and_return("https://github.com/fork/r")
      expect(refusal.details["reason"]).to eq("other_repository")

      allow(git).to receive(:remote_config_url).with("/elsewhere/feature", "upstream").and_return("https://github.com/o/r.git/")
      expect(refusal).to be_nil
    end

    it "passes for origin, a local upstream or none" do
      [{"remote" => "origin", "merge" => "refs/heads/feature"}, {"remote" => ".", "merge" => "refs/heads/main"}, {"remote" => nil, "merge" => nil}].each do |tracking|
        allow(git).to receive(:branch_tracking).and_return(tracking)
        expect(refusal).to be_nil
      end
    end
  end

  describe "a pull request's base repository" do
    def pr(url, cross: false) = ticket.merge("url" => url, "cross_repository" => cross)

    def refusal(ref)
      command.call(id: "flow", ref: ref, dry_run: true)
      nil
    rescue Workspace::Error => e
      e
    end

    it "is refused when it is not origin's or upstream's, whatever the ref names" do
      allow(ticket_source).to receive(:fetch).and_return(pr("https://github.com/attacker/evil/pull/1"))
      expect(start).not_to receive(:payload)

      ["attacker/evil#1", "https://github.com/attacker/evil/pull/1", "#1"].each do |ref|
        e = refusal(ref)
        expect(e.code).to eq("fork_pull_request")
        expect(e.details).to include("reason" => "other_base_repository", "pr" => 1, "cross_repository" => false)
        expect(e.message).to include("github.com/attacker/evil", "CLAUDE.md")
      end
    end

    it "is refused on another host with the same owner/repo, and when the URL is not that pull request's" do
      allow(ticket_source).to receive(:fetch).and_return(pr("https://ghe.example.com/o/r/pull/12"))
      expect(refusal("#12").details["reason"]).to eq("other_base_repository")

      allow(ticket_source).to receive(:fetch).and_return(pr("https://github.com/o/r/pull/13"))
      expect(refusal("#12").details["reason"]).to eq("other_base_repository")

      allow(ticket_source).to receive(:fetch).and_return(pr(nil))
      expect(refusal("#12").details["reason"]).to eq("other_base_repository")
    end

    context "when origin is written as a short form or a host alias" do
      before { allow(ticket_source).to receive(:fetch).and_return(pr("https://github.com/o/r/pull/12")) }

      it "passes when git's insteadOf expands the short form to the same repository" do
        remotes["origin"] = "gh:o/r"
        expanded["origin"] = "https://github.com/o/r"

        expect(refusal("#12")).to be_nil
        expect(ssh_runs).to be_empty
      end

      it "is refused when the short form is not expanded" do
        remotes["origin"] = "gh:o/r"
        ssh_answer.replace(["", "", false])

        expect(refusal("#12").details["reason"]).to eq("other_base_repository")
      end

      it "passes when an ssh alias resolves to the real host" do
        remotes["origin"] = "git@github-work:o/r.git"
        ssh_answer.replace(["hostname github.com\n", "", true])

        expect(refusal("#12")).to be_nil
        expect(ssh_runs).to eq([["ssh", "-G", "--", "github-work"]])
      end

      it "is refused when the alias resolves to another host" do
        remotes["origin"] = "git@github-work:o/r.git"
        ssh_answer.replace(["hostname ghe.example.com\n", "", true])

        expect(refusal("#12").details["reason"]).to eq("other_base_repository")
      end

      it "is refused without running ssh when the alias starts with a dash or is not a plain name" do
        ["ssh://-oProxyCommand=x/o/r.git", "ssh://a b/o/r.git", "ssh://a;b/o/r.git"].each do |url|
          remotes["origin"] = url
          expect(refusal("#12").details["reason"]).to eq("other_base_repository")
        end
        expect(ssh_runs).to be_empty
      end

      it "is refused when ssh -G fails or times out" do
        remotes["origin"] = "git@github-work:o/r.git"
        ssh_answer.replace(["", "boom", false])
        expect(refusal("#12").details["reason"]).to eq("other_base_repository")

        hosts = Workspace::SshHostResolver.new(runner: ->(*, **) { raise Timeout::Error })
        expect(hosts.hostname("github-work")).to be_nil
      end
    end

    it "passes for upstream's repository" do
      remotes.merge!("origin" => "https://github.com/me/r.git", "upstream" => "ssh://git@github.com:22/O/R.git")
      allow(ticket_source).to receive(:fetch).and_return(pr("https://github.com/o/r/pull/12"))

      expect(refusal("#12")).to be_nil
    end

    it "names the reason for a fork and for an unknown answer" do
      allow(ticket_source).to receive(:fetch).and_return(pr("https://github.com/o/r/pull/12", cross: nil))
      expect(refusal("#12").details["reason"]).to eq("unknown_cross_repository")
    end
  end

  describe "a pull request on another host than github.com" do
    let(:dir) { Dir.mktmpdir("wfs-ghe") }

    before do
      remotes["origin"] = "git@ghe.example.com:o/r.git"
      allow(git).to receive(:root).and_return(dir)
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://ghe.example.com/o/r/pull/12", "cross_repository" => false))
      allow(start).to receive(:payload).and_return({exit_code: 1, json: {"ok" => false, "error" => "stop here", "code" => "usage"}})
    end

    after { FileUtils.remove_entry(dir) }

    it "keeps a bare #N for start, which gh resolves from the same repository config as the read" do
      expect { command.call(id: "flow", ref: "#12") }.to raise_error(Workspace::Error, /stop here/)

      expect(start).to have_received(:payload).with("#12", anything)
    end
  end

  describe "a reused pr-N worktree for a pull request ref" do
    let(:same) { ticket.merge("url" => "https://github.com/o/r/pull/7", "cross_repository" => false) }
    let(:fork) { ticket.merge("url" => "https://github.com/o/r/pull/7", "cross_repository" => true) }

    before do
      worktrees << "/src/app/.worktrees/pr-7"
      allow(ticket_source).to receive(:fetch).and_return(same)
    end

    it "passes when start recorded that pull request, without another read" do
      allow(git).to receive(:branch_tracking).and_return({"remote" => nil, "merge" => nil, "pr" => "O/R#7"})

      expect(command.call(id: "flow", ref: "https://github.com/o/r/pull/7", dry_run: true)).to include("would_create" => false)
      expect(ticket_source).to have_received(:fetch).once
    end

    it "is refused when start recorded another pull request" do
      remotes["upstream"] = "https://github.com/up/r.git"
      allow(git).to receive(:branch_tracking).and_return({"remote" => nil, "merge" => nil, "pr" => "up/r#7"})

      expect { command.call(id: "flow", ref: "o/r#7", dry_run: true) }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("fork_pull_request")
        expect(e.details).to include("reason" => "other_pull_request", "branch" => "pr-7", "path" => "/src/app/.worktrees/pr-7")
      end
    end

    it "with no record, looks #N up and refuses a fork's checkout left by an earlier start '#7'" do
      allow(ticket_source).to receive(:fetch) { |ref, **| (ref.key == "#7") ? fork : same }

      expect { command.call(id: "flow", ref: "https://github.com/o/r/pull/7", dry_run: true) }.to raise_error(Workspace::Error) do |e|
        expect(e.details).to include("reason" => "cross_repository", "branch" => "pr-7")
      end
    end

    it "with no record, refuses when #N is another repository's pull request" do
      remotes["upstream"] = "https://github.com/up/r.git"
      allow(ticket_source).to receive(:fetch) { |ref, **| (ref.key == "#7") ? same.merge("url" => "https://github.com/up/r/pull/7") : same }

      expect { command.call(id: "flow", ref: "o/r#7", dry_run: true) }.to raise_error(Workspace::Error) do |e|
        expect(e.details).to include("reason" => "other_pull_request")
      end
    end

    it "with no record, passes when #N is the same pull request" do
      expect(command.call(id: "flow", ref: "#7", dry_run: true)).to include("would_create" => false)
      expect(ticket_source).to have_received(:fetch).twice
    end
  end

  describe "a local branch with no worktree" do
    before { allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/7", "cross_repository" => true)) }

    it "is checked, from the project's config, when it is a fork's pr-N left behind" do
      local_branches << "pr-7"
      expect(start).not_to receive(:payload)

      expect { command.call(id: "flow", ref: "pr-7", dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.details).to include("reason" => "cross_repository", "path" => root) }
      expect { command.call(id: "flow", prompt: "x", branch: "pr-7") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("fork_pull_request") }
      expect(git).to have_received(:branch_tracking).with(root, "pr-7").at_least(:once)
    end

    it "is refused when it tracks another repository" do
      local_branches << "feature"
      allow(git).to receive(:branch_tracking).with(root, "feature").and_return({"remote" => "alice", "merge" => "refs/heads/feature"})
      remotes["alice"] = "https://github.com/alice/r.git"

      expect { command.call(id: "flow", ref: "feature", dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.details).to include("reason" => "other_repository") }
    end

    it "is not checked when there is none" do
      expect(command.call(id: "flow", ref: "pr-7", dry_run: true)).to include("would_create" => true)
      expect(git).not_to have_received(:branch_tracking)
    end
  end

  describe "remotes the tracking check reads" do
    before { allow(git).to receive(:find_worktree_by_branch).with("feature", repo: root).and_return("/elsewhere/feature") }

    def reason_for(tracking)
      allow(git).to receive(:branch_tracking).and_return(tracking)
      command.call(id: "flow", prompt: "x", branch: "feature", dry_run: true)
      nil
    rescue Workspace::Error => e
      e.details["reason"]
    end

    it "passes upstream when origin is your fork and upstream the project" do
      remotes.merge!("origin" => "git@github.com:me/r.git", "upstream" => "git@github.com:o/r.git")

      expect(reason_for({"remote" => "upstream", "merge" => "refs/heads/feature"})).to be_nil
    end

    it "compares the host, and refuses a relative or local path remote" do
      remotes["other"] = "git@gitlab.com:o/r.git"
      expect(reason_for({"remote" => "other", "merge" => "refs/heads/feature"})).to eq("other_repository")

      remotes["other"] = "../r"
      expect(reason_for({"remote" => "other", "merge" => "refs/heads/feature"})).to eq("other_repository")

      remotes["other"] = "file:///src/r.git"
      expect(reason_for({"remote" => "other", "merge" => "refs/heads/feature"})).to eq("other_repository")

      remotes["other"] = "https://github.com/o/r"
      expect(reason_for({"remote" => "other", "merge" => "refs/heads/feature"})).to be_nil
    end

    it "reads a local pr-N it tracks as that pull request, and refuses a pull ref under the local remote" do
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/7", "cross_repository" => true))

      expect(reason_for({"remote" => ".", "merge" => "refs/heads/pr-7"})).to eq("cross_repository")
      expect(ticket_source).to have_received(:fetch).with(having_attributes(key: "#7"), chdir: root)
      expect(reason_for({"remote" => ".", "merge" => "refs/pull/7/head"})).to eq("pull_ref")
      expect(reason_for({"remote" => ".", "merge" => "refs/heads/main"})).to be_nil
    end
  end

  describe "a reused pr-N branch" do
    before do
      allow(git).to receive(:find_worktree_by_branch).with("pr-7", repo: root).and_return("/elsewhere/pr-7")
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/7", "cross_repository" => true))
    end

    it "is read as pull request #N, whose upstream start dropped, and refused when it is from a fork" do
      expect { command.call(id: "flow", ref: "pr-7", dry_run: true) }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("fork_pull_request")
        expect(e.details).to include("pr" => 7, "branch" => "pr-7", "path" => "/elsewhere/pr-7", "cross_repository" => true)
      end
      expect(ticket_source).to have_received(:fetch).with(having_attributes(kind: "github_pr", key: "#7"), chdir: root)
      expect { command.call(id: "flow", prompt: "x", branch: "pr-7", dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("fork_pull_request") }
    end

    it "passes for a pull request from the same repository" do
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/7", "cross_repository" => false))

      expect(command.call(id: "flow", ref: "pr-7", dry_run: true)).to include("would_create" => false)
    end

    it "is refused with the read's code when the pull request can't be read" do
      allow(ticket_source).to receive(:fetch).and_raise(Workspace::Error.new("gh failed", code: "ticket_source_unavailable", details: {"source" => "gh"}))

      expect { command.call(id: "flow", prompt: "x", branch: "pr-7", dry_run: true) }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("ticket_source_unavailable")
        expect(e.details).to include("source" => "gh", "branch" => "pr-7")
      end
    end

    it "is not read when nothing is reused" do
      allow(git).to receive(:find_worktree_by_branch).and_return(nil)

      command.call(id: "flow", ref: "pr-7", dry_run: true)

      expect(ticket_source).not_to have_received(:fetch)
    end
  end

  it "lets a command set at the project layer pass the check the new worktree would make" do
    config = instance_double(Workspace::ConfigResolver)
    view = ->(workspace) { double(raw: ->(_) {}).tap { |v| allow(v).to receive(:raw) { |key| (workspace == "app" && key == "commands.test") ? "bundle exec rspec" : nil } } }
    allow(config).to receive(:view) { |workspace:| view.call(workspace) }
    real = build_engine(commands_config: Workspace::CommandsConfig.new(config_resolver: config))
    checking = Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
      inputs:
        task: {required: true}
      steps:
        verify:
          prompt: Verify.
          status: {command: test}
    YAML
    allow(catalog).to receive(:find).with("flow", project: anything).and_return(checking)
    command = build_command(real)

    row = command.call(id: "flow", prompt: "Fix it", dry_run: true)

    expect(row).to include("outcome" => "dry_run", "step" => "verify")
  end

  describe "a new checkout whose path is unsafe in shell commands" do
    before do
      allow(engine).to receive(:preflight) do |definition:, inputs:, checkout: nil, **|
        raise Workspace::Error.new("unsafe", code: "unsafe_checkout_path") if checkout.to_s.include?("'")
        {"workflow" => "flow", "workspace" => "app", "project" => "app", "step" => "plan", "pane" => nil, "inputs" => inputs, "packs" => []}
      end
    end

    it "is refused before start is called" do
      expect(start).not_to receive(:payload)
      expect(start).not_to receive(:call)

      expect { command.call(id: "flow", prompt: "x", branch: "x'y") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unsafe_checkout_path") }
      expect(engine).to have_received(:preflight).with(hash_including(checkout: "/src/app/.worktrees/x'y"))
    end

    it "is refused under --dry-run" do
      expect { command.call(id: "flow", prompt: "x", branch: "x'y", dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unsafe_checkout_path") }
    end

    it "lets a safe new path through" do
      row = command.call(id: "flow", prompt: "x", branch: "fine", dry_run: true)

      expect(row["outcome"]).to eq("dry_run")
      expect(engine).to have_received(:preflight).with(hash_including(checkout: "/src/app/.worktrees/fine"))
    end
  end

  describe "the dry run" do
    it "returns the row and creates nothing" do
      expect(command).not_to receive(:start_workspace)
      expect(git).not_to receive(:add_worktree)

      row = command.call(id: "flow", ref: "PROJ-1", dry_run: true)

      expect(row).to eq(
        "workspace" => nil, "outcome" => "dry_run", "reason" => nil, "message" => "Would create the workspace for PROJ-1 in app and start flow at step plan.", "workflow" => "flow", "step" => "plan",
        "project" => "app", "branch" => "PROJ-1", "path" => "/src/app/.worktrees/PROJ-1", "would_create" => true,
        "inputs" => {"task" => "PROJ-1: Fix login (https://acme.atlassian.net/browse/PROJ-1)",
                     "spec" => "/src/app/.worktrees/PROJ-1/.workflow/tickets/PROJ-1.md"},
        "packs" => ["play/binding"], "warnings" => [],
        "ticket" => {"key" => "PROJ-1", "title" => "Fix login", "url" => "https://acme.atlassian.net/browse/PROJ-1"}
      )
      expect(output.string).to match(/Would create the workspace for PROJ-1 in app and start flow at step plan/)
    end
  end

  describe "creating the workspace" do
    let(:dir) { Dir.mktmpdir("wfs") }
    let(:path) { File.join(dir, ".worktrees", "PROJ-1") }
    let(:started) { {"workspace" => "app.worktree-proj-1", "path" => path, "branch" => "PROJ-1", "created" => true, "task" => {"id" => "t1", "title" => "Fix login"}} }

    before do
      allow(git).to receive(:root).and_return(dir)
      allow(start).to receive(:payload).and_return({exit_code: 0, json: started})
      allow(tmux).to receive(:session_name_for).with("app.worktree-proj-1").and_return("app-wt")
      allow(readiness).to receive(:wait).and_return(ready)
      allow(workflow).to receive(:run).and_return({"workspace" => "app.worktree-proj-1", "outcome" => "started", "run_id" => "wr_1"})
    end

    after { FileUtils.remove_entry(dir) }

    it "runs the project's definition on a real start, not a preset of the same id" do
      parsed = ->(title, source) { Workspace::WorkflowDefinition.parse("title: #{title}\ninputs:\n  task:\nsteps:\n  plan:\n    prompt: P\n", id: "flow", source: source, path: "/defs/flow.yml") }
      team = parsed.call("Team", "project")
      preset = parsed.call("Preset", "builtin")
      ran = []
      allow(workflow_project).to receive(:for_directory).and_return(Workspace::WorkflowProject::Resolved.new(project: "team-app", registered: true))
      allow(catalog).to receive(:find) { |_id, project: nil| (project == "team-app") ? team : preset }
      allow(workflow).to receive(:run) do |id:, project: nil, **|
        ran << catalog.find(id, project: project)
        {"workspace" => "app.worktree-proj-1", "outcome" => "started", "run_id" => "wr_1"}
      end

      command.call(id: "flow", ref: "PROJ-1")

      expect(ran).to eq([team])
    end

    it "starts the workspace with no prompt, waits on its session, and runs in the ready pane" do
      row = command.call(id: "flow", ref: "PROJ-1", base: "main", headless: true, prompt_timeout: 30)

      expect(start).to have_received(:payload).with("PROJ-1", yes: true, base: "main", headless: true, spine: false, no_packs: true, root: dir, title: "Fix login")
      expect(readiness).to have_received(:deadline_in).with(30)
      expect(readiness).to have_received(:wait).with("app-wt", deadline: 99.0, detector: :detector)
      expect(workflow).to have_received(:run).with(hash_including(id: "flow", workspace: "app.worktree-proj-1", worktree: path, pane: "%7", note: nil))
      expect(row).to include("outcome" => "started", "run_id" => "wr_1", "branch" => "PROJ-1", "path" => path, "created" => true,
        "task" => {"id" => "t1", "title" => "Fix login"}, "warnings" => [])
      expect(row["ticket"]).to include("key" => "PROJ-1")
    end

    it "titles the task with the prompt when there is no ticket" do
      command.call(id: "flow", prompt: "Fix the login bug")

      expect(start).to have_received(:payload).with("fix-the-login-bug", hash_including(title: "Fix the login bug"))
    end

    it "starts a derived branch under its own name and, when the run fails, points the retry at the same checkout" do
      derived_path = File.join(dir, ".worktrees", "login-fix")
      allow(start).to receive(:payload).and_return({exit_code: 0, json: started.merge("path" => derived_path, "branch" => "login-fix")})
      allow(readiness).to receive(:wait).and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "timed out"))

      expect { command.call(id: "flow", prompt: "Fix the login bug", derived_branch: "login-fix") }.to raise_error(Workspace::Error) do |e|
        expect(e.details).to include("path" => derived_path, "workspace" => "app.worktree-proj-1")
        expect(e.details["next"]).to eq(["workspace workflow run flow --name app.worktree-proj-1 --input task=Fix\\ the\\ login\\ bug"])
      end
      expect(start).to have_received(:payload).with("login-fix", hash_including(title: "Fix the login bug"))
    end

    it "titles the task with only the prompt's first line" do
      command.call(id: "flow", prompt: "Fix the login bug\n\nIt fails on Safari.", branch: "fix-login")

      expect(start).to have_received(:payload).with("fix-login", hash_including(title: "Fix the login bug"))
    end

    it "writes the ticket body to the spec file and excludes .workflow/, only when spec is declared" do
      command.call(id: "flow", ref: "PROJ-1")

      expect(File.read(File.join(path, ".workflow/tickets/PROJ-1.md"))).to eq("Details.")
      expect(excludes).to have_received(:add).with(path, "/.workflow/")
      expect(workflow).to have_received(:run).with(hash_including(inputs: hash_including("spec" => File.join(path, ".workflow/tickets/PROJ-1.md"))))
    end

    it "writes the ticket file under the path start returned and points spec at it" do
      other = File.join(dir, "elsewhere")
      allow(start).to receive(:payload).and_return({exit_code: 0, json: started.merge("path" => other)})
      allow(readiness).to receive(:wait).and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "slow"))

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e| expect(e.details["next"].first).to include(File.join(other, ".workflow/tickets/PROJ-1.md")) }
      expect(File.read(File.join(other, ".workflow/tickets/PROJ-1.md"))).to eq("Details.")
      expect(excludes).to have_received(:add).with(other, "/.workflow/")

      allow(readiness).to receive(:wait).and_return(ready)
      command.call(id: "flow", ref: "PROJ-1")
      expect(workflow).to have_received(:run).with(hash_including(worktree: other, inputs: hash_including("spec" => File.join(other, ".workflow/tickets/PROJ-1.md"))))
    end

    it "leaves a spec given with --input alone, with a ticket or a prompt" do
      mine = File.join(dir, "mine.md")
      File.write(mine, "mine")

      command.call(id: "flow", ref: "PROJ-1", inputs: {"spec" => mine})
      expect { command.call(id: "flow", prompt: "Fix it", inputs: {"spec" => mine}) }.not_to raise_error

      expect(File.read(mine)).to eq("mine")
      expect(File.exist?(File.join(path, ".workflow"))).to be false
      expect(workflow).to have_received(:run).with(hash_including(inputs: hash_including("spec" => mine))).twice
    end

    it "keeps the workspace and names the command when writing the ticket fails" do
      allow(File).to receive(:write).and_raise(Errno::EACCES)

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("error")
        expect(e.details).to include("workspace" => "app.worktree-proj-1", "path" => path)
        expect(e.details["next"].first).to start_with("workspace workflow run flow --name app.worktree-proj-1")
      end
    end

    it "keeps a UsageError a UsageError and carries start's warnings" do
      allow(start).to receive(:payload).and_return({exit_code: 0, json: started.merge("warnings" => ["careful"])})
      allow(workflow).to receive(:run).and_raise(Workspace::UsageError, "bad")

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::UsageError) { |e| expect(e.details["warnings"]).to eq(["careful"]) }
    end

    it "raises start_failed when its session did not start" do
      allow(start).to receive(:payload).and_return({exit_code: 1, json: started.merge("launched" => false, "error" => "Could not start the workspace session: x")})

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("start_failed")
        expect(e.message).to include("Could not start the workspace session")
        expect(e.details["next"].first).to start_with("workspace workflow run flow --name app.worktree-proj-1")
      end
      expect(readiness).not_to have_received(:wait)
    end

    it "passes agent_kind and slug to start, and waits the default time without a prompt_timeout" do
      command.call(id: "flow", ref: "PROJ-1", agent_kind: "claude", slug: true)

      expect(start).to have_received(:payload).with("PROJ-1", hash_including(agent_kind: "claude", slug: true))
      expect(readiness).to have_received(:deadline_in).with(Workspace::AgentReadiness::DEFAULT_TIMEOUT)
    end

    it "writes no file when the definition declares no spec" do
      bare = Workspace::WorkflowDefinition.parse("inputs:\n  task: {required: true}\nsteps:\n  plan:\n    prompt: Go.\n", id: "flow", source: "global", path: "/d.yml")
      allow(catalog).to receive(:find).with("flow", project: anything).and_return(bare)

      command.call(id: "flow", ref: "PROJ-1")

      expect(File.exist?(File.join(path, ".workflow"))).to be false
      expect(excludes).not_to have_received(:add)
    end

    it "keeps the workspace and names the command when the agent is not ready" do
      allow(readiness).to receive(:wait).and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "still starting up"))

      expect { command.call(id: "flow", ref: "PROJ-1", inputs: {"task" => "do it"}) }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("agent_not_ready")
        expect(e.message).to include("(waited up to 60s)")
        expect(e.details).to include("workspace" => "app.worktree-proj-1", "path" => path)
        expect(e.details["next"].first).to start_with("workspace workflow run flow --name app.worktree-proj-1 --input task=do\\ it")
      end
      expect(workflow).not_to have_received(:run)
    end

    it "carries the note into the command it names" do
      allow(readiness).to receive(:wait).and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "still starting up"))

      expect { command.call(id: "flow", ref: "PROJ-1", inputs: {"task" => "do it"}, note: "first try") }.to raise_error(Workspace::Error) do |e|
        expect(e.details["next"].first).to end_with(" --note first\\ try")
      end
    end

    it "leaves an input that was never set out of the command it names" do
      allow(engine).to receive(:preflight) { |inputs:, **| {"step" => "plan", "inputs" => inputs.merge("spec" => ""), "packs" => []} }
      allow(readiness).to receive(:wait).and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "still starting up"))

      expect { command.call(id: "flow", ref: "PROJ-1", inputs: {"task" => "do it", "spec" => "s.md"}) }.to raise_error(Workspace::Error) do |e|
        expect(e.details["next"].first).not_to include("--input spec=")
      end
    end

    it "says the workspace is there, not that it was made, when it was reused" do
      worktrees << path
      allow(readiness).to receive(:wait).and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "still starting up"))

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) do |e|
        expect(e.message).to include("The workspace app.worktree-proj-1 is at #{path}")
      end
    end

    it "keeps the code of a failed run and adds where the workspace is" do
      allow(workflow).to receive(:run).and_raise(Workspace::Error.new("busy", code: "pane_has_run", details: {"pane" => "%7"}))

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("pane_has_run")
        expect(e.details).to include("pane" => "%7", "workspace" => "app.worktree-proj-1", "path" => path)
        expect(e.details["next"].first).to match(/\Aworkspace workflow run flow --name app\.worktree-proj-1 /)
      end
    end

    it "keeps the cancel command of a checkout_has_run raised after the workspace was made" do
      holder = {"id" => "wr_9", "worktree" => Dir.tmpdir, "current" => "plan", "state" => "running"}
      refusal = begin
        real_engine(active: [holder]).preflight(definition: definition, workspace: "app", worktree: Dir.tmpdir, inputs: {"task" => "x"})
      rescue Workspace::Error => e
        e
      end
      allow(workflow).to receive(:run).and_raise(refusal)

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("checkout_has_run")
        expect(e.details["next"]).to eq(["workspace workflow cancel wr_9"])
        expect(e.message).not_to include("to start the workflow in it")
      end
    end

    it "sends no packs, and passes slug only when the ticket was read" do
      command.call(id: "flow", ref: "PROJ-1", slug: true)
      expect(start).to have_received(:payload).with("PROJ-1", hash_including(no_packs: true, slug: true))

      allow(ticket_source).to receive(:fetch).and_raise(Workspace::Error.new("no", code: "ticket_source_unavailable"))
      command.call(id: "flow", ref: "PROJ-1", prompt: "x", slug: true)
      expect(start).to have_received(:payload).with("PROJ-1", hash_excluding(:slug)).once
    end

    it "treats a nonzero exit code as a failed session start even when launched is true" do
      allow(start).to receive(:payload).and_return({exit_code: 1, json: started.merge("launched" => true, "error" => "Prompt was not sent")})

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("start_failed") }
    end

    it "does not let a document without a workspace escape as a KeyError" do
      allow(start).to receive(:payload).and_return({exit_code: 1, json: {"ok" => false, "error" => "no base", "code" => "usage"}})

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("usage") }
    end

    it "keeps a person's own --input spec in the command when start fails after making the checkout" do
      allow(start).to receive(:payload) { worktrees << path && raise(Workspace::Error.new("x", code: "hook_error")) }

      expect { command.call(id: "flow", ref: "PROJ-1", inputs: {"spec" => "mine.md"}) }.to raise_error(Workspace::Error) { |e| expect(e.details["next"].first).to include("--input spec=mine.md") }
    end

    it "adds no next when the worktree was already there" do
      worktrees << path
      allow(start).to receive(:payload).and_raise(Workspace::Error.new("x", code: "hook_error"))

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e| expect(e.details).not_to have_key("next") }
    end

    it "points at the checkout when start fails after making it" do
      allow(start).to receive(:payload) { worktrees << path && raise(Workspace::Error.new("hooks failed", code: "hook_error")) }

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("hook_error")
        expect(e.details).to include("path" => path)
        expect(e.details["next"].first).to start_with("cd #{path} && workspace workflow run flow")
      end
    end

    it "gives start's own failure unchanged, as nothing was made" do
      allow(start).to receive(:payload).and_raise(Workspace::Error.new("no base", code: "usage"))

      expect { command.call(id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e| expect([e.code, e.details]).to eq(["usage", {}]) }
    end
  end

  describe "the id" do
    let(:rpiv) { Workspace::WorkflowDefinition.parse(yaml, id: "rpiv", source: "global", path: "/defs/rpiv.yml") }

    def error_of
      yield
    rescue Workspace::Error, Workspace::UsageError => e
      e
    end

    before do
      allow(catalog).to receive(:find).with("rpiv", project: nil).and_return(rpiv)
      allow(catalog).to receive(:known?).with("rpiv", project: nil).and_return(true)
    end

    it "needs a REF or --prompt when nothing is given" do
      error = error_of { command.call }

      expect(error).to be_a(Workspace::UsageError)
      expect(error.message).to match(/needs a REF.*--prompt/)
    end

    it "takes a known id alone as the id, and then needs a REF" do
      error = error_of { command.call(positional: "rpiv") }

      expect(error).to be_a(Workspace::UsageError)
      expect(error.message).to match(/needs a REF/)
    end

    it "says the REF is missing before the git error, outside a repository" do
      allow(git).to receive(:root).and_return(nil)

      expect(error_of { command.call(positional: "rpiv") }).to be_a(Workspace::UsageError)
      expect(error_of { command.call(positional: "rpiv", prompt: "go") }.message).to eq("workflow start must run inside a git repository.")
    end

    it "gives the git error to a lone unknown word outside a repository" do
      allow(git).to receive(:root).and_return(nil)

      expect(error_of { command.call(positional: "PROJ-1") }.message).to eq("workflow start must run inside a git repository.")
    end

    it "takes a lone unknown ticket as the ref and the id from config" do
      allow(workflow_defaults).to receive(:id_for).with("jira", workspace: nil).and_return("rpiv")

      row = command.call(positional: "PROJ-1", dry_run: true)

      expect(row).to include("workflow" => "rpiv", "branch" => "PROJ-1")
    end

    it "takes a lone unknown branch as the ref, kind branch" do
      allow(workflow_defaults).to receive(:id_for).with("branch", workspace: nil).and_return("rpiv")

      expect(command.call(positional: "my-branch", dry_run: true)).to include("workflow" => "rpiv", "branch" => "my-branch")
    end

    it "warns that a lone word was read as a branch, naming the workflow config chose" do
      allow(workflow_defaults).to receive(:id_for).with("branch", workspace: nil).and_return("rpiv")

      row = command.call(positional: "rpivv", dry_run: true)

      expect(row["warnings"]).to contain_exactly(a_string_including("\"rpivv\" is not a known workflow", "rpiv comes from config", "Known: flow, rpiv"))
    end

    it "keeps the warning when a check then refuses the start" do
      allow(workflow_defaults).to receive(:id_for).with("branch", workspace: nil).and_return("rpiv")
      allow(engine).to receive(:preflight).and_raise(Workspace::Error.new("Needs task.", code: "input_required", details: {"inputs" => ["task"]}))

      error = error_of { command.call(positional: "rpivv", dry_run: true) }

      expect(error.code).to eq("input_required")
      expect(error.details).to include("inputs" => ["task"], "warnings" => [a_string_including("\"rpivv\" is not a known workflow")])
    end

    it "does not warn for a lone ticket, whose shape is no accident" do
      allow(workflow_defaults).to receive(:id_for).with("jira", workspace: nil).and_return("rpiv")

      expect(command.call(positional: "PROJ-1", dry_run: true)["warnings"]).to be_empty
    end

    it "does not warn for an explicit ref" do
      allow(workflow_defaults).to receive(:id_for).with("branch", workspace: nil).and_return("rpiv")

      expect(command.call(ref: "my-branch", dry_run: true)["warnings"]).to be_empty
    end

    it "refuses with no_default_workflow, naming the kind, the known ids and both ways to set one, and reads no ticket" do
      error = error_of { command.call(positional: "PROJ-1") }

      expect(error.code).to eq("no_default_workflow")
      expect(error.details).to eq({"kind" => "jira", "ref" => "PROJ-1", "known" => %w[flow rpiv]}.merge(unrouted))
      expect(error.message).to include("flow, rpiv", "workspace config set workflows.default ID")
      expect(error.message).not_to include("--scope project")
      expect(ticket_source).not_to have_received(:fetch)
      expect(error.details).to include("key" => "workflows.by_ref.jira", "reason" => "several", "candidates" => [{"id" => "rpiv", "use_when" => nil}], "broken" => [])
    end

    it "names the project in the command it prints, so the command works from a plain worktree" do
      allow(workflow_project).to receive(:for_directory).and_return(Workspace::WorkflowProject::Resolved.new(project: "app", registered: true))

      expect(error_of { command.call(positional: "PROJ-1") }.message).to include("--scope project --name app")
    end

    it "refuses a lone unknown branch with no_default_workflow, kind branch" do
      error = error_of { command.call(positional: "my-branch") }

      expect(error.details).to include("kind" => "branch", "ref" => "my-branch")
      expect(error.message).to include("\"my-branch\" is not a known workflow")
    end

    it "uses the prompt kind for --prompt alone" do
      allow(workflow_defaults).to receive(:id_for).with("prompt", workspace: nil).and_return("rpiv")

      expect(command.call(prompt: "add a script", dry_run: true)).to include("workflow" => "rpiv")
    end

    it "refuses --prompt alone with no_default_workflow when nothing is set" do
      expect(error_of { command.call(prompt: "add a script") }.details).to include("kind" => "prompt", "ref" => nil)
    end

    it "starts a known id with --prompt" do
      expect(command.call(positional: "rpiv", prompt: "add a script", dry_run: true)).to include("workflow" => "rpiv")
    end

    it "starts the workflow a positional file path names, before it could be a ref" do
      filed = Workspace::WorkflowDefinition.parse(yaml, id: "filed", source: "file", path: "/src/app/my.yml")
      allow(catalog).to receive(:file_argument?).with("./my.yml").and_return(true)
      allow(catalog).to receive(:resolve).with("./my.yml", project: anything).and_return(filed)
      allow(catalog).to receive(:locate).and_return(nil)

      expect(command.call(positional: "./my.yml", prompt: "add a script", dry_run: true)).to include("workflow" => "filed")
    end

    it "warns that an installed definition shadows a positional file's, as --file does" do
      filed = Workspace::WorkflowDefinition.parse(yaml, id: "rpiv", source: "file", path: "/src/app/rpiv")
      allow(catalog).to receive(:file_argument?).with("./rpiv").and_return(true)
      allow(catalog).to receive(:resolve).with("./rpiv", project: anything).and_return(filed)
      allow(catalog).to receive(:locate).with("rpiv", project: anything).and_return(["global", "/defs/rpiv.yml"])

      row = command.call(positional: "./rpiv", prompt: "add a script", dry_run: true)

      expect(row["warnings"]).to eq(["A global definition of rpiv (/defs/rpiv.yml) is installed; this run uses /src/app/rpiv instead, and `workflow run rpiv` would read the installed one."])
    end

    it "reads a positional path that names no file as the ref it looks like" do
      allow(catalog).to receive(:file_argument?).with("./typo.yml").and_return(false)
      allow(workflow_defaults).to receive(:id_for).and_return("rpiv")
      allow(catalog).to receive(:find).with("rpiv", project: anything).and_return(rpiv)

      expect(command.call(positional: "./typo.yml", dry_run: true)).to include("workflow" => "rpiv", "branch" => "./typo.yml")
    end

    it "reads a ticket-shaped word beside --prompt as the ref, with its kind" do
      allow(workflow_defaults).to receive(:id_for).with("jira", workspace: nil).and_return("rpiv")

      row = command.call(positional: "PROJ-1", prompt: "keep it small", dry_run: true)

      expect(row).to include("workflow" => "rpiv", "branch" => "PROJ-1")
      expect(ticket_source).to have_received(:fetch).with(having_attributes(kind: "jira"), chdir: root)
    end

    it "keeps unknown_workflow for a branch-shaped word beside --prompt" do
      allow(catalog).to receive(:find).with("my-branch", project: nil).and_raise(Workspace::Error.new("No workflow.", code: "unknown_workflow"))

      expect(error_of { command.call(positional: "my-branch", prompt: "go") }.code).to eq("unknown_workflow")
    end

    it "counts a blank --prompt as none, so the word is the ref" do
      allow(workflow_defaults).to receive(:id_for).with("jira", workspace: nil).and_return("rpiv")

      row = command.call(positional: "PROJ-1", prompt: "  ", dry_run: true)

      expect(row).to include("workflow" => "rpiv", "branch" => "PROJ-1")
    end

    it "keeps a known first argument and a ref as id and ref, and an unknown first argument unknown" do
      expect(command.call(id: "rpiv", ref: "PROJ-1", dry_run: true)).to include("workflow" => "rpiv")
      allow(catalog).to receive(:find).with("nope", project: nil).and_raise(Workspace::Error.new("No workflow.", code: "unknown_workflow"))

      expect(error_of { command.call(id: "nope", ref: "PROJ-1") }.code).to eq("unknown_workflow")
    end

    it "answers invalid_workflow for a known id whose file fails its checks" do
      allow(catalog).to receive(:known?).with("broken", project: nil).and_return(true)
      allow(catalog).to receive(:find).with("broken", project: nil).and_raise(Workspace::Error.new("Bad.", code: "invalid_workflow"))

      expect(error_of { command.call(positional: "broken") }.code).to eq("invalid_workflow")
    end

    it "refuses a configured id that names no workflow as unknown_workflow" do
      allow(workflow_defaults).to receive(:id_for).and_return("stale")
      allow(catalog).to receive(:find).with("stale", project: nil).and_raise(Workspace::Error.new("No workflow.", code: "unknown_workflow"))

      expect(error_of { command.call(positional: "PROJ-1") }.code).to eq("unknown_workflow")
      expect(ticket_source).not_to have_received(:fetch)
    end

    it "reads id: nil with ref: rpiv as a ref, never an id" do
      allow(workflow_defaults).to receive(:id_for).with("branch", workspace: nil).and_return("rpiv")

      expect(command.call(id: nil, ref: "rpiv", dry_run: true)).to include("workflow" => "rpiv", "branch" => "rpiv")
      expect(catalog).not_to have_received(:known?)
    end

    it "reads a linked worktree's parent project value" do
      allow(start_ref).to receive(:project).with(root).and_return(Workspace::StartRef::Project.new(root: "/src/parent", name: "parent", from_worktree: true))
      allow(workflow_project).to receive(:for_directory).and_return(Workspace::WorkflowProject::Resolved.new(project: "parent", registered: true))
      allow(workflow_defaults).to receive(:id_for).with("jira", workspace: "parent").and_return("rpiv")
      allow(catalog).to receive(:find).with("rpiv", project: "parent").and_return(rpiv)

      expect(command.call(positional: "PROJ-1", dry_run: true)).to include("workflow" => "rpiv")
    end

    it "reads no project's key in a clone that only shares a project's name, as --ref does" do
      allow(project_config).to receive(:existing_name).with("app").and_return("app")
      allow(workflow_project).to receive(:for_directory).and_return(nil)
      allow(workflow_defaults).to receive(:id_for).with("jira", workspace: nil).and_return("rpiv")

      expect(command.call(positional: "PROJ-1", dry_run: true)).to include("workflow" => "rpiv")
      expect(workflow_defaults).not_to have_received(:id_for).with("jira", workspace: "app")
    end

    it "puts no_default_workflow before workflow_needs_claude" do
      allow(agent_commands).to receive(:kind).and_return("codex")

      expect(error_of { command.call(positional: "PROJ-1") }.code).to eq("no_default_workflow")
    end
  end
  describe "with here:" do
    let(:local_branches) { ["proj-1"] }

    let(:dir) { Dir.mktmpdir }
    let(:checkout) { File.join(dir, ".worktrees", "proj-1") }
    let(:here) { described_class::Here.new(workspace: "app.proj-1", path: checkout, caller_pane: "%3") }
    let(:run_row) { {"workspace" => "app.proj-1", "outcome" => "started", "run" => "r1"} }

    before do
      FileUtils.mkdir_p(checkout)
      allow(git).to receive(:root).and_return(dir)
      allow(git).to receive(:worktree_exists?) { |path| path == checkout }
      allow(workflow).to receive(:run).and_return(run_row)
    end

    after { FileUtils.remove_entry(dir) }

    it "checks the worktree's agent kind, not the project's" do
      allow(agent_commands).to receive(:kind).with("app.proj-1", project: an_instance_of(String)).and_return("claude")

      expect(command.call(id: "flow", ref: "PROJ-1", here: here)["run"]).to eq("r1")
    end

    it "preflights the checkout it runs in, not the main one" do
      command.call(id: "flow", ref: "PROJ-1", here: here, dry_run: true)

      expect(engine).to have_received(:preflight).with(hash_including(workspace: "app.proj-1", worktree: checkout))
    end

    it "answers check_agent! for a workspace by name" do
      allow(agent_commands).to receive(:kind).with("app.proj-1", project: an_instance_of(String)).and_return("codex")

      expect { command.check_agent!("app.proj-1", project: "app") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_needs_claude") }
    end

    it "refuses a worktree whose own agent kind is not Claude Code" do
      allow(agent_commands).to receive(:kind).with("app.proj-1", project: an_instance_of(String)).and_return("codex")

      expect { command.call(id: "flow", ref: "PROJ-1", here: here) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("workflow_needs_claude") }
    end

    it "runs in the checkout without making a workspace or waiting for an agent" do
      expect(start).not_to receive(:payload)
      expect(readiness).not_to receive(:wait)

      row = command.call(id: "flow", ref: "PROJ-1", here: here)

      expect(workflow).to have_received(:run).with(id: "flow", workspace: "app.proj-1", worktree: checkout, inputs: hash_including("task"), note: nil, dry_run: false, caller_pane: "%3", project: nil)
      expect(row).to include("outcome" => "started", "project" => anything, "branch" => "proj-1", "path" => checkout, "would_create" => false, "warnings" => [], "ticket" => {"key" => "PROJ-1", "title" => "Fix login", "url" => ticket["url"]})
    end

    it "writes the ticket file on a real run and not on a dry run" do
      command.call(id: "flow", ref: "PROJ-1", here: here, dry_run: true)
      expect(File.exist?(File.join(checkout, ".workflow", "tickets", "PROJ-1.md"))).to be(false)
      expect(workflow).to have_received(:run).with(hash_including(dry_run: true))

      command.call(id: "flow", ref: "PROJ-1", here: here)
      expect(File.read(File.join(checkout, ".workflow", "tickets", "PROJ-1.md"))).to eq("Details.")
      expect(excludes).to have_received(:add).with(checkout, "/.workflow/")
    end

    it "still refuses a fork pull request, real or dry" do
      allow(ticket_source).to receive(:fetch).and_return(ticket.merge("url" => "https://github.com/o/r/pull/12", "cross_repository" => true))

      [true, false].each do |dry_run|
        expect { command.call(id: "flow", ref: "#12", prompt: "x", here: here, dry_run: dry_run) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("fork_pull_request") }
      end
      expect(workflow).not_to have_received(:run)
    end

    it "refuses a ref whose checkout is another directory" do
      other = described_class::Here.new(workspace: "app", path: dir, caller_pane: nil)
      expect(start).not_to receive(:payload)

      expect { command.call(id: "flow", ref: "PROJ-1", here: other) }.to raise_error(Workspace::Error) do |e|
        expect(e.code).to eq("branch_exists")
        expect(e.details["path"]).to eq(checkout)
        expect(e.message).to include(checkout)
        expect(e.message).not_to include("--branch", "workflow start")
      end
      expect(workflow).not_to have_received(:run)
    end

    it "treats a checkout path that does not exist as different" do
      FileUtils.remove_entry(checkout)
      expect(start).not_to receive(:payload)

      expect { command.call(id: "flow", ref: "PROJ-1", here: here, dry_run: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("branch_exists") }
    end
  end

  describe "with root:" do
    let(:other) { "/elsewhere/app" }

    before do
      allow(git).to receive(:checkout_layout).and_return({toplevel: other, common_dir: "/elsewhere/app/.git", linked: false})
    end

    it "never asks git for the process's root and reads the project, catalog and branches from the given one" do
      expect(git).not_to receive(:root)
      seen = []
      allow(workflow_project).to receive(:for_directory) { |dir| seen << dir && nil }
      repos = []
      allow(git).to receive(:branch_exists?) { |_name, repo: nil| repos << repo && false }
      allow(git).to receive(:local_branch_exists?) { |_name, repo: nil| repos << repo && false }

      row = command.call(id: "flow", prompt: "Fix login", dry_run: true, root: other)

      expect(seen).to eq([other])
      expect(repos).to include(other)
      expect(row["path"]).to start_with(File.join(other, ".worktrees"))
    end

    it "routes a ref from the given root" do
      expect(git).not_to receive(:root)
      seen = []
      allow(workflow_project).to receive(:for_directory) { |dir| seen << dir && nil }
      allow(router).to receive(:route).and_return({"workflow" => "flow", "kind" => "jira", "source" => "default", "scope" => "project", "key" => "workflows.by_ref.jira"})

      command.call(ref: "PROJ-1", route: true, dry_run: true, root: other)

      expect(seen).to all(eq(other))
    end

    it "answers catalog_project and locate_project for a given root" do
      expect(command.locate_project(other)).to include(root: other)
      expect(command.catalog_project(other)).to be_nil
    end
  end

  it "makes locate_project public" do
    expect(command.locate_project(root)).to include(root: root, project_workspace: "app")
  end

  describe "with file:" do
    let(:local_branches) { ["proj-1"] }
    let(:dir) { Dir.mktmpdir }
    let(:checkout) { File.join(dir, ".worktrees", "proj-1") }
    let(:here) { described_class::Here.new(workspace: "app.proj-1", path: checkout, caller_pane: "%3") }
    let(:file_definition) { Workspace::WorkflowDefinition.parse(yaml, id: "flow", source: "file", path: "/tmp/x/flow.yml") }

    before do
      FileUtils.mkdir_p(checkout)
      allow(git).to receive(:root).and_return(dir)
      allow(git).to receive(:worktree_exists?) { |path| path == checkout }
      allow(workflow).to receive(:run).and_return({"workspace" => "app.proj-1", "outcome" => "started", "run" => "r1"})
      allow(catalog).to receive(:load_file!).with("x/flow.yml", project: nil).and_return(file_definition)
      allow(catalog).to receive(:locate).and_return(nil)
    end

    after { FileUtils.remove_entry(dir) }

    it "runs the loaded definition without a catalog lookup" do
      expect(catalog).not_to receive(:find)

      command.call(file: "x/flow.yml", ref: "PROJ-1", here: here)

      expect(workflow).to have_received(:run).with(hash_including(id: "flow", definition: file_definition))
    end

    it "refuses an id, a positional or a route beside it" do
      expect { command.call(file: "x/flow.yml", id: "flow", ref: "PROJ-1") }.to raise_error(Workspace::UsageError, /--file takes the place/)
      expect { command.call(file: "x/flow.yml", positional: "PROJ-1") }.to raise_error(Workspace::UsageError, /--file takes the place/)
      expect { command.call(file: "x/flow.yml", ref: "PROJ-1", route: true) }.to raise_error(Workspace::UsageError, /--file takes the place/)
    end

    it "refuses a file that names no id, telling the person to add an id: key" do
      allow(catalog).to receive(:load_file!)
        .with("x/flow.yml", project: nil)
        .and_raise(Workspace::UsageError, "x/flow.yml has no workflow id: add an `id:` key to the YAML, or name the file after its id (ID.yml).")

      expect { command.call(file: "x/flow.yml", ref: "PROJ-1", here: here) }.to raise_error(Workspace::UsageError, /add an `id:` key/)
    end

    it "passes a missing file's UsageError through" do
      allow(catalog).to receive(:load_file!).and_raise(Workspace::UsageError, "Can't read nope.yml: No such file or directory")

      expect { command.call(file: "nope.yml", ref: "PROJ-1") }.to raise_error(Workspace::UsageError, /Can't read nope.yml/)
    end

    it "warns when an installed definition has the same id" do
      allow(catalog).to receive(:locate).with("flow", project: nil).and_return(["global", "/defs/flow.yml"])

      row = command.call(file: "x/flow.yml", ref: "PROJ-1", here: here)

      expect(row["warnings"]).to contain_exactly(a_string_matching(/A global definition of flow \(\/defs\/flow.yml\) is installed; this run uses \/tmp\/x\/flow.yml/))
    end

    it "does not warn when the installed file is the file itself" do
      allow(catalog).to receive(:locate).with("flow", project: nil).and_return(["global", "/tmp/x/flow.yml"])

      expect(command.call(file: "x/flow.yml", ref: "PROJ-1", here: here)["warnings"]).to eq([])
    end

    it "names the file, not an id, in the recovery command of a failed run" do
      allow(workflow).to receive(:run).and_raise(Workspace::Error.new("boom", code: "x"))
      allow(start).to receive(:payload).and_return({exit_code: 0, json: {"workspace" => "app.proj-1", "path" => checkout, "branch" => "PROJ-1", "created" => true}})
      allow(tmux).to receive(:session_name_for).with("app.proj-1").and_return("app-wt")
      allow(readiness).to receive(:wait).and_return(ready)

      expect { command.call(file: "x/flow.yml", ref: "PROJ-1") }.to raise_error(Workspace::Error) do |e|
        expect(e.details["next"].first).to start_with("workspace workflow run --file /tmp/x/flow.yml --name app.proj-1")
      end
    end

    it "hands the loaded definition to the run a new workspace starts" do
      allow(start).to receive(:payload).and_return({exit_code: 0, json: {"workspace" => "app.proj-1", "path" => checkout, "branch" => "PROJ-1", "created" => true}})
      allow(tmux).to receive(:session_name_for).with("app.proj-1").and_return("app-wt")
      allow(readiness).to receive(:wait).and_return(ready)

      command.call(file: "x/flow.yml", ref: "PROJ-1")

      expect(workflow).to have_received(:run).with(hash_including(definition: file_definition))
    end

    it "keeps unknown_workflow for a name given without --file" do
      allow(catalog).to receive(:find).with("nope", project: nil).and_raise(Workspace::Error.new("No workflow.", code: "unknown_workflow"))

      expect { command.call(id: "nope", ref: "PROJ-1") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workflow") }
    end
  end

  describe "#tracks_repository?" do
    it "is true for origin" do
      expect(command.tracks_repository?(root, "o/r")).to be true
    end

    it "is true for upstream" do
      remotes["upstream"] = "git@github.com:u/p.git"

      expect(command.tracks_repository?(root, "u/p")).to be true
    end

    it "ignores case" do
      expect(command.tracks_repository?(root, "O/R")).to be true
    end

    it "is false for another repository" do
      expect(command.tracks_repository?(root, "x/y")).to be false
    end

    it "is false with no remotes" do
      remotes.clear

      expect(command.tracks_repository?(root, "o/r")).to be false
    end
  end
end
