require "spec_helper"
require "digest"
require "fileutils"
require "json"
require "open3"
require "stringio"
require "tmpdir"

# Runs `go`, `workflow start` and `workflow run` through the CLI over a real repository with a bare
# origin, a real engine and a real run store. Doubles stand for `start`'s session, tmux, the panes and
# the ticket source. `start` itself is a spy over the real one with no launch, so a start that passes
# the check makes the worktree the way a person's start does.
RSpec.describe "a workflow's needs, checked before anything is made" do
  include CLITestHelpers::EnvStub

  let(:needed) { "script/setup" }
  let(:main) { File.join(@dir, "app") }
  let(:origin) { File.join(@dir, "origin.git") }
  let(:other) { File.join(@dir, "other") }
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:gate) { Workspace::OutputGate.new(out) }

  let(:git) { Workspace::Git.new(output: gate, input: StringIO.new) }
  let(:lineage) { LineageSupport.lineage }
  let(:start_ref) { Workspace::StartRef.new(lineage: lineage, git: git) }
  let(:repo_remote) { Workspace::RepoRemote.new(ssh_hosts: ssh_hosts) }
  let(:ssh_hosts) { instance_double(Workspace::SshHostResolver, hostname: nil) }
  let(:config) { instance_double(Workspace::Config, workflows_dir: File.join(@dir, "workflows"), builtin_workflows_dir: File.join(@dir, "none"), workspace_projects_dir: File.join(@dir, "projects")) }
  let(:catalog) { Workspace::WorkflowCatalog.new(config: config) }
  let(:store) { Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive")) }
  let(:features) { Workspace::Commands::Capabilities::FEATURES }
  let(:needs) { Workspace::WorkflowNeeds.new(git: git, library: instance_double(Workspace::Library), features: features) }
  let(:new_checkout_commit) { Workspace::NewCheckoutCommit.new(git: git, repo_remote: repo_remote) }
  let(:panes) { FakeWorkflowPanes.new }
  let(:tmux) { instance_double(Workspace::Tmux, session_name_for: "app") }
  let(:ready) { Workspace::AgentReadiness::Result.new(ready: true, pane: "0.0", pane_id: "%7", label: "Claude Code") }
  let(:readiness) { instance_double(Workspace::AgentReadiness, deadline_in: 99.0, wait: ready) }
  let(:ticket_source) { instance_double(Workspace::TicketSource, fetch: {"title" => "Fix it", "body" => "", "url" => "https://jira.example.com/browse/PROJ-1"}) }
  let(:project_config) { CLITestHelpers::FakeProjectConfig.new("app" => main) }
  let(:project_detector) { Workspace::ProjectDetector.new(state: CLITestHelpers::FakeState.new, project_config: project_config) }
  let(:workflow_project) { instance_double(Workspace::WorkflowProject, for_directory: nil, for_workspace: nil, workspace: nil) }
  let(:workflow_defaults) { instance_double(Workspace::WorkflowDefaults, lookup: nil, id_for: nil) }

  let(:engine) do
    lock_namespace = instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "app", dir: File.join(@dir, "locks")})
    Workspace.build_workflow_engine(store: store, composer: FakeStepComposer.new, panes: panes, needs: needs,
      resources: Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: RunFileLiveness.new(File.join(@dir, "runs"))),
      checker: instance_double(Workspace::WorkflowCheck), commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: nil, lint: nil}),
      lineage: lineage, git: git, guard: Workspace::WorkflowGuard.new, excludes: Workspace::GitExclude.new(git: git),
      gate_note: gate_note)
  end
  let(:gate_note) { instance_double(Workspace::WorkflowGateNote, notes_dir_of: nil) }
  let(:status) do
    Workspace::WorkflowStatus.new(store: store, panes: panes, snapshot_client: instance_double(Workspace::AgentSnapshotClient, fetch: {"panes" => []}),
      ask_store_for: ->(_) { instance_double(Workspace::AskStore, open: [], list: []) }, gate_note: gate_note)
  end
  let(:workflow) do
    Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
      process_tree: nil, lock_holder: nil, output: gate, error_output: err)
  end
  let(:copy_files) { [] }
  let(:start_file_copies) do
    settings = CLITestHelpers::FakeProjectSettings.new(loader: ->(_) { {"start" => {"copy_files" => copy_files}} })
    Workspace::StartFileCopies.new(config_resolver: Workspace::ConfigResolver.new(project_settings: settings))
  end
  let(:real_start) do
    Workspace::Commands::Start.new(git: git, lineage: lineage, project_settings: CLITestHelpers::FakeProjectSettings.new, launch_command: instance_double(Workspace::Commands::Launch),
      project_config: instance_double(Workspace::ProjectConfig, existing_name: nil, create_worktree: "app.worktree-x", settle_worktree_name: "app.worktree-x", check_agent_kind!: nil),
      start_file_copies: start_file_copies, which: ->(_) { false }, output: gate, input: StringIO.new, error_output: err)
  end
  let(:start) do
    instance_double(Workspace::Commands::Start).tap do |spy|
      allow(spy).to receive(:payload) do |ref, **options|
        made = real_start.payload(ref, **options, no_launch: true)
        {exit_code: 0, json: made.fetch(:json).merge("launched" => true)}
      end
    end
  end
  let(:workflow_start) do
    Workspace::Commands::WorkflowStart.new(catalog: catalog, workflow_defaults: workflow_defaults, engine: engine, start_ref: start_ref, ticket_source: ticket_source, git: git,
      project_config: project_config, workflow_project: workflow_project, start: start, workflow: workflow, readiness: readiness, tmux: tmux,
      agent_commands: instance_double(Workspace::AgentCommands, detector: :detector, kind: "claude"), excludes: Workspace::GitExclude.new(git: git), ssh_hosts: ssh_hosts,
      router: instance_double(Workspace::WorkflowRouter), new_checkout_commit: new_checkout_commit, start_file_copies: start_file_copies, output: gate)
  end

  around do |example|
    Dir.mktmpdir("workflow-needs") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  before do
    stub_env("TMUX_PANE" => nil)
    define("needy", "needs:\n  files: [#{needed}]\n")
    sh(@dir, "init", "-q", "--bare", "-b", "main", origin)
    sh(@dir, "init", "-q", "-b", "main", main)
    QuietGit.configure(origin, main)
    commit(main, "first")
    sh(main, "remote", "add", "origin", origin)
    sh(main, "push", "-q", "origin", "main")
    sh(main, "fetch", "-q", "origin")
    sh(main, "remote", "set-head", "origin", "main")
    sh(@dir, "clone", "-q", origin, other)
    QuietGit.configure(other)
  end

  def sh(path, *args)
    text, status = Open3.capture2e("git", "-c", "user.name=t", "-c", "user.email=t@example.com", "-C", path, *args)
    raise "git #{args.join(" ")} failed: #{text}" unless status.success?
    text.strip
  end

  def head(path) = sh(path, "rev-parse", "HEAD")

  def commit(path, message)
    sh(path, "commit", "-q", "--allow-empty", "-m", message)
    head(path)
  end

  def write(path, file)
    FileUtils.mkdir_p(File.dirname(File.join(path, file)))
    File.write(File.join(path, file), "#!/bin/sh\n")
  end

  def commit_file(path, file)
    write(path, file)
    sh(path, "add", file)
    commit(path, "add #{file}")
  end

  # Pushes +branch+ from the second clone; the main checkout does not know of it until it fetches.
  def push_from_other(branch, file: nil)
    sh(other, "checkout", "-q", "-B", branch)
    tip = file ? commit_file(other, file) : commit(other, "#{branch} elsewhere")
    sh(other, "push", "-q", "origin", branch)
    tip
  end

  def linked(branch)
    File.join(main, ".worktrees", branch).tap { |path| sh(main, "worktree", "add", "-q", "-b", branch, path) }
  end

  def define(id, needs)
    FileUtils.mkdir_p(config.workflows_dir)
    File.write(File.join(config.workflows_dir, "#{id}.yml"), "inputs:\n  task:\n    required: false\n#{needs}steps:\n  plan:\n    prompt: Plan.\n")
  end

  def go_from(dir)
    Workspace::Commands::Go.new(workflow_start: workflow_start, workflow: workflow, workflow_defaults: workflow_defaults, catalog: catalog, start_ref: start_ref, git: git,
      project_detector: project_detector, project_config: project_config, go_task: instance_double(Workspace::Commands::GoTask, run_for: nil), ticket_source: ticket_source,
      protected_branch: Workspace::ProtectedBranch.new(git: git), project_catalog: instance_double(Workspace::ProjectCatalog),
      branch_name_picker: instance_double(Workspace::BranchNamePicker, call: Workspace::BranchNamePicker::Result.new(reason: :disabled)), output: gate, working_dir: dir)
  end

  # Runs a command line with --json in +dir+ and answers the one document it printed, with the exit code.
  def workspace(*argv, dir: main)
    unused = %i[launch_command kill_command finish_command start_command stop_command focus_command tile_command layout_command resize_command
      init_command repair_command cleanup_command prune_command claude_command lookup_command update_pane_command run_command run_result_store
      run_and_report_command capture_command wait_until_content_command lock_command dev_command parent_command agent_command sessions_command
      session_event_command config_command statusline_command ask_command].to_h { |key| [key, nil] }
    cli = CLITestHelpers.build_cli(**unused, config: config, state: CLITestHelpers::FakeState.new, project_config: project_config, git: git,
      window_manager: CLITestHelpers::FakeWindowManager.new, doctor: CLITestHelpers::FakeDoctor.new, project_settings: CLITestHelpers::FakeProjectSettings.new,
      hook_runner: CLITestHelpers::FakeHookRunner.new, project_detector: project_detector, lineage: lineage, agent_client: instance_double(Workspace::AgentMessageClient),
      workflow_command: workflow, workflow_start_command: workflow_start, workflow_project: workflow_project, go_command: go_from(dir),
      launch_mode: CLITestHelpers.launch_mode(headless: false), logger: Workspace::Logger.new(output: err), output: gate, error_output: err,
      exit_handler: FakeExitHandler, input: StringIO.new, working_dir: dir, env: {})
    out.truncate(0)
    out.rewind
    code = begin
      Dir.chdir(dir) { cli.run([*argv, "--json"]) }
      0
    rescue FakeSystemExit => e
      e.status
    end
    expect(out.string.lines.size).to eq(1), "expected one document, got: #{out.string}#{err.string}"
    [JSON.parse(out.string), code]
  end

  # Everything a start makes: worktrees, local branches with their commits, checkout directories and run files.
  def made
    {worktrees: sh(main, "worktree", "list", "--porcelain"), branches: sh(main, "for-each-ref", "--format=%(refname) %(objectname)", "refs/heads"),
     checkouts: Dir.glob(File.join(main, ".worktrees", "*")).sort, runs: Dir.glob(File.join(@dir, "{runs,archive}", "**", "*")).select { |path| File.file?(path) }}
  end

  def expect_refused(*argv, dir: main, code: "workflow_needs_unmet")
    before = made
    doc, status = workspace(*argv, dir: dir)

    expect(doc).to include("ok" => false, "code" => code), "got #{doc}"
    expect(status).to eq(1)
    expect(made).to eq(before)
    expect(store.unarchived + store.finished).to be_empty
    expect(start).not_to have_received(:payload)
    expect(readiness).not_to have_received(:wait)
    expect(tmux).not_to have_received(:session_name_for)
    expect([panes.bound, panes.kicks, panes.spawns, panes.respawns]).to all(be_empty)
    doc
  end

  def expect_file_missing(*argv, where:, dir: main)
    [[], ["--dry-run"]].each do |extra|
      doc = expect_refused(*argv, *extra, dir: dir)
      expect(doc.dig("details", "missing")).to match([a_hash_including("kind" => "file", "name" => needed, "where" => where, "problem" => "is not in #{where}")])
    end
  end

  # A dry run passes and makes nothing, then the real one makes the worktree and its run.
  # @return [String] the new worktree
  def expect_started(*argv, dir: main)
    before = made
    doc, status = workspace(*argv, "--dry-run", dir: dir)
    expect(doc).to include("ok" => true, "status" => "dry_run"), "got #{doc}"
    expect(status).to eq(0)
    expect(made).to eq(before)

    doc, status = workspace(*argv, dir: dir)
    expect(doc).to include("ok" => true, "status" => "ok"), "got #{doc}"
    expect(status).to eq(0)
    run = store.going.fetch(0)
    expect(run.worktree).to eq(doc.dig("results", 0, "path"))
    expect(run.to_h["base_sha"]).to eq(head(run.worktree))
    expect(panes.kicks.size).to eq(1)
    run.worktree
  end

  describe "a definition that needs a missing file, program and remote" do
    before { define("lacking", "needs:\n  files: [#{needed}]\n  programs: [nosuchprog_zz]\n  remotes: [upstream]\n") }

    {
      "go" => ["go", "try the thing", "--workflow", "lacking"],
      "workflow start" => ["workflow", "start", "lacking", "--prompt", "try the thing"],
      "workflow run" => ["workflow", "run", "lacking", "--name", "app", "--pane", "%3"]
    }.each do |verb, argv|
      [[], ["--dry-run"]].each do |extra|
        it "is refused by #{[verb, *extra].join(" ")} with all three in one error, and nothing is made" do
          doc = expect_refused(*argv, *extra)

          where = (verb == "workflow run") ? main : "main"
          expect(doc["error"]).to include("file #{needed}: is not in #{where}", "program nosuchprog_zz: is not on PATH", "remote upstream: is not a remote of this repository")
          expect(doc["details"]).to include("workflow" => "lacking", "project" => "app")
          expect(doc.dig("details", "missing")).to match([
            a_hash_including("kind" => "file", "name" => needed, "where" => where, "fix" => a_kind_of(String)),
            a_hash_including("kind" => "program", "name" => "nosuchprog_zz", "problem" => "is not on PATH", "fix" => a_kind_of(String)),
            a_hash_including("kind" => "remote", "name" => "upstream", "fix" => a_kind_of(String))
          ])
        end
      end
    end

    it "keeps the missing items as data when go adds how to read the text as plain text" do
      doc = expect_refused("go", "please do PROJ-1 now", "--workflow", "lacking")

      expect(doc["error"]).to include("program nosuchprog_zz", "The text contains PROJ-1, which go read as a ref. Pass --text")
      expect(doc.dig("details", "missing").map { |item| item.values_at("kind", "name") }).to eq([["file", needed], ["program", "nosuchprog_zz"], ["remote", "upstream"]])
    end
  end

  describe "a needed feature revision" do
    it "is refused above this version's, naming the feature, the revision wanted and the one found" do
      found = features.fetch("workflow")
      define("newer", "needs: {workspace: {workflow: #{found + 1}}}\n")

      doc = expect_refused("go", "try the thing", "--workflow", "newer")

      expect(doc["error"]).to include("workspace workflow: is at revision #{found}, and #{found + 1} is wanted")
      expect(doc.dig("details", "missing")).to match([a_hash_including("kind" => "workspace", "name" => "workflow", "wanted" => found + 1, "found" => found)])
    end

    it "starts at this version's own" do
      define("current", "needs: {workspace: {workflow: #{features.fetch("workflow")}}}\n")

      expect_started("go", "try the thing", "--workflow", "current")
    end

    it "is refused for a feature this version does not know" do
      define("unknown", "needs: {workspace: {nosuchfeature: 1}}\n")

      doc = expect_refused("go", "try the thing", "--workflow", "unknown")

      expect(doc["error"]).to include("workspace nosuchfeature: is not a feature of this workspace")
      expect(doc.dig("details", "missing")).to match([a_hash_including("kind" => "workspace", "name" => "nosuchfeature", "wanted" => 1, "found" => 0)])
    end
  end

  describe "a definition with no needs" do
    before { define("plain", "") }

    it "starts, and its run records the file's own digest and no needs" do
      expect_started("go", "try the thing", "--workflow", "plain")

      run = store.going.fetch(0).to_h
      expect(run["definition_sha256"]).to eq(Digest::SHA256.file(File.join(config.workflows_dir, "plain.yml")).hexdigest)
      expect(run["definition"]).not_to have_key("needs")
    end

    it "does not fetch to check a start, as one that needs a file does" do
      push_from_other("topic", file: needed)
      remote_branches = -> { sh(main, "for-each-ref", "--format=%(refname)", "refs/remotes/origin/topic") }

      workspace("go", "topic", "--workflow", "plain", "--dry-run")
      expect(remote_branches.call).to eq("")

      workspace("go", "topic", "--workflow", "needy", "--dry-run")
      expect(remote_branches.call).to eq("refs/remotes/origin/topic")
    end
  end

  describe "go --base origin/main" do
    let(:argv) { ["go", "try the thing", "--workflow", "needy", "--base", "origin/main"] }

    it "refuses a file committed in the main checkout and not pushed" do
      commit_file(main, needed)

      expect_file_missing(*argv, where: "origin/main")
    end

    it "refuses a file that is only untracked in the main checkout" do
      write(main, needed)

      expect_file_missing(*argv, where: "origin/main")
    end

    it "starts with a file on origin/main that the main checkout lacks" do
      tip = push_from_other("main", file: needed)
      sh(main, "fetch", "-q", "origin")

      worktree = expect_started(*argv)

      expect(File.exist?(File.join(main, needed))).to be(false)
      expect(File.exist?(File.join(worktree, needed))).to be(true)
      expect(head(worktree)).to eq(tip)
    end
  end

  describe "a needed file in the main checkout that is in no commit" do
    let(:needed) { ".env" }
    let(:argv) { ["go", "try the thing", "--workflow", "needy", "--base", "origin/main"] }

    before { write(main, needed) }

    context "when start.copy_files lists it" do
      let(:copy_files) { [".env"] }

      it "starts, and the new worktree holds the copy" do
        worktree = expect_started(*argv)

        expect(File.read(File.join(worktree, needed))).to eq(File.read(File.join(main, needed)))
        expect { sh(worktree, "cat-file", "-e", "HEAD:#{needed}") }.to raise_error(/failed/)
      end

      it "refuses it when the main checkout has no such file to copy" do
        File.delete(File.join(main, needed))

        expect_file_missing(*argv, where: "origin/main")
      end
    end

    context "when start.copy_files lists only another file" do
      let(:copy_files) { [".env.local"] }

      it "refuses it, judged against the base alone" do
        write(main, ".env.local")

        expect_file_missing(*argv, where: "origin/main")
      end
    end
  end

  {"go" => ["go", "topic", "--workflow", "needy"], "workflow start" => ["workflow", "start", "needy", "topic"]}.each do |verb, argv|
    describe "#{verb} on a branch" do
      it "starts with a file on the local branch that the main checkout lacks" do
        sh(main, "checkout", "-q", "-b", "topic")
        tip = commit_file(main, needed)
        sh(main, "checkout", "-q", "main")

        worktree = expect_started(*argv)

        expect(File.exist?(File.join(main, needed))).to be(false)
        expect(head(worktree)).to eq(tip)
      end

      it "refuses a file the local branch lacks, though the main checkout has it" do
        sh(main, "branch", "topic")
        commit_file(main, needed)

        expect_file_missing(*argv, where: "topic")
      end

      it "starts with a file on an origin branch pushed after the last fetch" do
        tip = push_from_other("topic", file: needed)
        expect(sh(main, "branch", "-r", "--list", "origin/topic")).to eq("")

        expect(head(expect_started(*argv))).to eq(tip)
      end

      it "refuses a file that origin branch lacks, though the main checkout has it" do
        commit_file(main, needed)
        push_from_other("topic")

        expect_file_missing(*argv, where: "origin/topic")
      end
    end
  end

  # go's own check reads --base in the checkout it runs in; the worktree is made in the main checkout,
  # where the same words can name another commit. The files must be judged at that one.
  describe "go from a linked worktree" do
    let!(:side) { linked("side") }

    # What git itself checks out for +base+ in the main checkout.
    def added_in_main(base)
      File.join(@dir, "probe").tap { |path| sh(main, "worktree", "add", "-q", "-b", "probe", path, base) }
    end

    def argv(base) = ["go", "try the thing", "--workflow", "needy", "--base", base]

    %w[HEAD @ HEAD~1].each do |base|
      it "refuses --base #{base} when only the linked worktree's #{base} has the file" do
        commit(main, "main moves on")
        commit_file(side, needed)
        commit(side, "side moves on")
        expect(sh(side, "ls-tree", "--name-only", base, needed)).to eq(needed)

        expect_file_missing(*argv(base), where: base, dir: side)

        probe = added_in_main(base)
        expect(head(probe)).to eq(sh(main, "rev-parse", base))
        expect(File.exist?(File.join(probe, needed))).to be(false)
      end

      it "starts with --base #{base} when only the main checkout's #{base} has the file, on the commit git gives there" do
        commit_file(main, needed)
        commit(main, "main moves on")
        commit(side, "side moves on")

        worktree = expect_started(*argv(base), dir: side)

        expect(File.exist?(File.join(side, needed))).to be(false)
        expect(File.exist?(File.join(worktree, needed))).to be(true)
        expect(head(worktree)).to eq(head(added_in_main(base)))
        expect(head(worktree)).not_to eq(sh(side, "rev-parse", base))
      end
    end

    it "refuses with unknown_base a --base that only the linked worktree can resolve" do
      commit_file(side, needed)

      [[], ["--dry-run"]].each do |extra|
        doc = expect_refused(*argv("HEAD~1"), *extra, dir: side, code: "unknown_base")
        expect(doc["details"]).to include("base" => "HEAD~1")
      end
      expect { added_in_main("HEAD~1") }.to raise_error(/invalid reference/)
    end
  end
end
