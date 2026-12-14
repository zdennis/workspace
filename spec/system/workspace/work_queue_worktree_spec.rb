RSpec.describe Workspace::WorkQueueWorktree do
  around { |example| Dir.mktmpdir { |dir| (@dir = File.realpath(dir)) && example.run } }

  let(:root) { File.join(@dir, "api") }
  let(:origin) { File.join(@dir, "origin.git") }
  let(:git) { Workspace::Git.new(output: StringIO.new) }
  let(:start_ref) { Workspace::StartRef.new(git: git, lineage: Workspace::WorkspaceLineage.new(rev_parse: ->(dir, what) { git.path_of(dir, what) })) }
  let(:started) { [] }
  let(:workflow_start) do
    double("workflow_start", locate_project: {project_workspace: "api"}).tap do |workflow_start|
      allow(workflow_start).to receive(:call) do |root:, ref: nil, own_branch: nil, dry_run: false, **|
        branch = ref ? start_ref.call(ref, root: root).branch : own_branch
        next {"branch" => branch, "path" => File.join(root, ".worktrees", branch), "would_create" => true, "workflow" => "rpiv"} if dry_run

        started << branch
        {"run" => {"id" => "run-1"}}
      end
    end
  end
  let(:store) do
    queue = double("queue", record_checkout: :recorded)
    double("store").tap { |store| allow(store).to receive(:transaction) { |&block| block.call(queue) } }
  end
  let(:worktree) do
    described_class.new(git: git, start_ref: start_ref, workflow_start: workflow_start, go: double("go"),
      protected_branch: Workspace::ProtectedBranch.new(git: git), launch_mode: double("launch_mode", resolve: double(headless: true)))
  end

  before do
    sh("init", "-q", "--bare", "-b", "main", origin)
    sh("init", "-q", "-b", "main", root)
    sh("-C", root, "commit", "-q", "--allow-empty", "-m", "one")
    sh("-C", root, "remote", "add", "origin", origin)
    sh("-C", root, "push", "-q", "origin", "main")
  end

  def sh(*args)
    system("git", "-c", "user.name=t", "-c", "user.email=t@example.com", *args, exception: true)
  end

  def run(item, path: root)
    worktree.call(store, item, checkout: Workspace::Commands::WorkflowStart::Here.new(workspace: "api", path: path), note: "note")
  end

  def refusal(...)
    before = started.dup
    run(...)
    raise "nothing was refused"
  rescue Workspace::Error => e
    expect(started).to eq(before)
    e
  end

  def item(**spec)
    {"id" => "ab12", "claim" => "token", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}.merge(spec.transform_keys(&:to_s)), "worktree" => true}
  end

  describe "a second start in a project reached through a symlink" do
    let(:link) { File.join(@dir, "link") }
    let(:queued) { item(prompt: "Fix it") }
    let(:path) { queued["checkout"]["path"] }

    before do
      File.symlink(root, link)
      run(queued, path: link)
    end

    it "starts again before the worktree is made" do
      expect(path).to eq(File.join(link, ".worktrees", "fix-it-ab12"))
      expect(run(queued, path: link)).to eq("run-1")
    end

    it "starts again in the item's own worktree" do
      sh("-C", root, "worktree", "add", "-q", "-b", "fix-it-ab12", path)

      expect(run(queued, path: link)).to eq("run-1")
      expect(started).to eq(%w[fix-it-ab12 fix-it-ab12])
    end

    it "refuses that worktree when it is locked" do
      sh("-C", root, "worktree", "add", "-q", "--lock", "-b", "fix-it-ab12", path)

      expect(refusal(queued, path: link)).to have_attributes(code: "branch_exists", details: hash_including("locked" => true))
    end

    it "refuses that worktree when it holds another branch" do
      sh("-C", root, "worktree", "add", "-q", "-b", "other", path)

      expect(refusal(queued, path: link)).to have_attributes(code: "branch_exists", details: hash_including("held" => "other"))
    end

    it "refuses when the branch is checked out somewhere else" do
      elsewhere = File.join(@dir, "elsewhere")
      sh("-C", root, "worktree", "add", "-q", "-b", "fix-it-ab12", elsewhere)

      expect(refusal(queued, path: link).details).to include("path" => elsewhere)
    end
  end

  describe "a second start by a ref" do
    let(:queued) { item(ref: "PROJ-1") }

    before { run(queued) }

    it "starts while the ref names the stored branch" do
      expect(run(queued)).to eq("run-1")
      expect(started).to eq(%w[PROJ-1 PROJ-1])
    end

    it "refuses when a branch that matches the key was made" do
      sh("-C", root, "branch", "proj-1")

      expect(refusal(queued)).to have_attributes(code: "branch_exists", details: hash_including("branch" => "PROJ-1", "ref_branch" => "proj-1"))
    end

    it "refuses when the retry's own fetch brings one in" do
      sh("-C", origin, "branch", "proj-1", "main")

      expect(git.branch_names(root)).not_to include("proj-1")
      expect(refusal(queued)).to have_attributes(code: "branch_exists", details: hash_including("ref_branch" => "proj-1"))
    end
  end
end

# Both queue passes over a repository with a bare origin, with the real `start`, `workflow start`, `go`, engine, run
# store and look, under a HOME of their own. Fakes stand for the launch, the agent's readiness, the panes, the
# daemon's snapshot, the ticket source and the branch namer, so no session, window or agent starts.
RSpec.describe "a work queue's items with worktrees of their own" do
  include MoveRepos

  around do |example|
    saved = ENV.to_h.slice("HOME", "XDG_STATE_HOME")
    Dir.mktmpdir("queue-home") do |dir|
      ENV["HOME"] = File.realpath(dir)
      ENV.delete("XDG_STATE_HOME")
      example.run
    ensure
      saved.each { |key, value| ENV[key] = value }
    end
  end

  # A project's item that runs in place needs a linked worktree off the default branch: there `repo` is one.
  let(:kind) { "workspace" }
  let(:linked) { |example| kind == "project" && example.metadata[:in_place] }
  let(:repo) { File.join(@dir, linked ? "linked" : "api") }
  let(:state) { File.join(@dir, "state") }
  let(:quiet) { StringIO.new }
  # What a pass in a child process does when it comes to a point: the pass that is killed stops there.
  let(:stops) { {} }
  let(:git) do
    reached = ->(point) { stops[point]&.call }
    Class.new(Workspace::Git) do
      define_method(:create_worktree) do |*args, **options|
        reached.call(:worktree_next)
        super(*args, **options)
        reached.call(:worktree_made)
      end
    end.new(output: quiet, input: StringIO.new)
  end
  let(:lineage) { LineageSupport.lineage }
  let(:start_ref) { Workspace::StartRef.new(git: git, lineage: lineage) }
  let(:config) { Workspace::Config.new }
  let(:project_config) { Workspace::ProjectConfig.new(config: config, git: git, output: quiet) }
  let(:project_settings) { Workspace::ProjectSettings.new(config: config) }
  let(:config_resolver) { Workspace::ConfigResolver.new(project_settings: project_settings) }
  let(:project_detector) { Workspace::ProjectDetector.new(state: CLITestHelpers::FakeState.new, project_config: project_config) }
  let(:workflow_project) { Workspace::WorkflowProject.new(project_detector: project_detector, project_config: project_config, git: git, start_ref: start_ref, config: config, error_output: quiet) }
  let(:catalog) { Workspace::WorkflowCatalog.new(config: config) }
  let(:excludes) { Workspace::GitExclude.new(git: git) }
  let(:excluder) { Workspace::BookkeepingExclude.new(git: git, git_exclude: excludes) }
  let(:start_file_copies) { Workspace::StartFileCopies.new(config_resolver: config_resolver) }
  let(:guard) { Workspace::WorkflowGuard.new }
  let(:runs) { Workspace::WorkflowRunStore.new(dir: File.join(state, "runs"), archive_dir: File.join(state, "archive")) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "api", dir: File.join(state, "locks")}) }
  let(:gate_note) { instance_double(Workspace::WorkflowGateNote, notes_dir_of: nil) }

  # Each workspace's agent pane.
  let(:pane_ids) { Hash.new { |ids, workspace| ids[workspace] = "%#{ids.size + 1}" } }
  let(:panes) do
    ids = pane_ids
    Class.new(FakeWorkflowPanes) { define_method(:default_pane) { |workspace, **| ids[workspace] } }.new
  end
  let(:tmux) { instance_double(Workspace::Tmux).tap { |tmux| allow(tmux).to receive(:session_name_for) { |workspace| workspace } } }
  let(:readiness) do
    instance_double(Workspace::AgentReadiness, deadline_in: 99.0).tap do |readiness|
      allow(readiness).to receive(:wait) do |session, **|
        stops[:run_next]&.call
        Workspace::AgentReadiness::Result.new(ready: true, pane: "0.0", pane_id: pane_ids[session], label: "Claude Code")
      end
    end
  end
  let(:launch) { instance_double(Workspace::Commands::Launch, call: {exit_code: 0}) }
  let(:agent_commands) { instance_double(Workspace::AgentCommands, detector: :detector, kind: "claude", command_for: nil, executable_for: "claude") }
  let(:ticket_source) { instance_double(Workspace::TicketSource, fetch: {"title" => "Fix it", "body" => "All of it.", "url" => "https://jira.example.com/browse/PROJ-1"}) }

  let(:engine) do
    Workspace.build_workflow_engine(store: runs, composer: FakeStepComposer.new, panes: panes, checker: Workspace::WorkflowCheck.new, lineage: lineage, git: git, guard: guard,
      resources: Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: RunFileLiveness.new(File.join(state, "runs"))),
      commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "exit 1", lint: nil}), excludes: excludes, gate_note: gate_note)
  end
  let(:status) do
    client = instance_double(Workspace::AgentSnapshotClient)
    allow(client).to receive(:fetch) { {"panes" => pane_ids.values.map { |id| {"pane_id" => id, "kind" => "claude", "state" => "working"} }} }
    Workspace::WorkflowStatus.new(store: runs, panes: panes, snapshot_client: client, ask_store_for: ->(_) { instance_double(Workspace::AskStore, open: [], list: []) }, gate_note: gate_note)
  end
  let(:workflow) do
    Workspace::Commands::Workflow.new(lint: nil, catalog: catalog, engine: engine, status: status, store: runs, panes: panes, files: nil, run_files: nil,
      process_tree: nil, lock_holder: nil, output: quiet, error_output: quiet)
  end
  let(:start) do
    installer = Workspace::HookInstaller.new(backup: Workspace::FileBackup.new(output: quiet, excluder: excluder), output: quiet, input: StringIO.new, excluder: excluder)
    hooks = Workspace::AgentHookSetup.new(hook_installer: installer, project_settings: project_settings, which: ->(name) { name == "claude" })
    Workspace::Commands::Start.new(git: git, lineage: lineage, project_settings: project_settings, launch_command: launch, project_config: project_config, agent_hook_setup: hooks,
      start_file_copies: start_file_copies, start_ref: start_ref, agent_commands: agent_commands, excluder: excluder, which: ->(_) { true }, output: quiet, input: StringIO.new, error_output: quiet)
  end
  let(:workflow_start) do
    ssh_hosts = instance_double(Workspace::SshHostResolver, hostname: nil)
    Workspace::Commands::WorkflowStart.new(catalog: catalog, workflow_defaults: workflow_defaults, engine: engine, start_ref: start_ref, ticket_source: ticket_source, git: git,
      project_config: project_config, workflow_project: workflow_project, start: start, workflow: workflow, readiness: readiness, tmux: tmux, agent_commands: agent_commands,
      excludes: excludes, ssh_hosts: ssh_hosts, router: instance_double(Workspace::WorkflowRouter), start_file_copies: start_file_copies, output: quiet,
      new_checkout_commit: Workspace::NewCheckoutCommit.new(git: git, repo_remote: Workspace::RepoRemote.new(ssh_hosts: ssh_hosts)))
  end
  let(:project_catalog) { new_project_catalog }
  let(:workflow_defaults) { instance_double(Workspace::WorkflowDefaults, lookup: nil, id_for: nil) }
  let(:protected_branch) { Workspace::ProtectedBranch.new(git: git) }
  let(:go) do
    Workspace::Commands::Go.new(workflow_start: workflow_start, workflow: workflow, workflow_defaults: workflow_defaults, catalog: catalog, start_ref: start_ref, git: git,
      project_detector: project_detector, project_config: project_config, go_task: instance_double(Workspace::Commands::GoTask, run_for: nil), ticket_source: ticket_source,
      protected_branch: protected_branch, project_catalog: project_catalog, branch_name_picker: instance_double(Workspace::BranchNamePicker), output: quiet, working_dir: repo)
  end

  let(:history) { Workspace::WorkQueueHistory.new(path: File.join(state, "history.jsonl")) }
  let(:store) { Workspace::WorkQueueStore.new(path: File.join(state, "queue.json"), history: history) }
  let(:shared) do
    look = Workspace::WorkQueueLook.new(run_store: runs, status: status, needs_me: Workspace::WorkflowNeedsMe.new, engine: engine,
      branch_check: Workspace::WorkQueueBranchCheck.new(git: git, guard: guard), daemon_running: ->(_) { true }, default_stall: -> { 600 }, downtime: nil)
    {store_factory: ->(_name) { store }, run_store: runs, lock_holder: Workspace::LockHolder.new(env: {}), status: status, look: look, branch_of: ->(path) { git.head_name(path) },
     starters: Workspace::WorkQueueStarters.new(workflow: workflow, workflow_start: workflow_start, go: go, workflow_project: workflow_project, catalog: catalog).to_h,
     worktrees: Workspace::WorkQueueWorktree.new(git: git, start_ref: start_ref, workflow_start: workflow_start, go: go, protected_branch: protected_branch, launch_mode: CLITestHelpers.launch_mode(headless: true))}
  end
  let(:passes) do
    here = ->(workspace, path) { Workspace::Commands::WorkflowStart::Here.new(workspace: workspace, path: path, caller_pane: nil) }
    {"workspace" => -> { Workspace::WorkQueueAdvance.new(**shared).call(workspace: "api", checkout: here.call("api", repo)) },
     "project" => lambda {
       # A catalog reads the projects once, so each pass has its own, as each `work-queue advance` does.
       project = new_project_catalog.find("api")
       Workspace::WorkQueueProjectAdvance.new(**shared, catalog: project_catalog, member_rule: Workspace::WorkQueueMemberRule.new(git: git, protected_branch: protected_branch), lock_namespace: lock_namespace, workflow_catalog: catalog, agent_running: ->(_) { true },
         here: ->(member) { here.call(member.workspace, member.path) }).call(project: project, members: project.members)
     }}
  end

  before do
    sh("worktree", "add", "-q", "-b", "topic", repo, dir: File.join(@dir, "api")) if linked
    commit_file(".gitignore", "*.log\n.env\n.worktrees\n", "ignore worktrees")
    sh("push", "-q", "origin", "main")
    sh("clone", "-q", remote, other, dir: @dir)
    sh("config", "user.name", "t", dir: other)
    sh("config", "user.email", "t@example.com", dir: other)
    project_config.create("api", repo)
    define("plain", "steps:\n  build: {prompt: Build it.}\n")
    define("failing", <<~YAML)
      steps:
        build: {prompt: Build it.}
        verify:
          prompt: Verify it.
          status: {command: test, timeout: 1m}
          on_fail: {goto: build, max: 1}
    YAML
    define("guarded", "inputs:\n  task: {required: false}\n  spec: {required: false}\nsteps:\n  look: {prompt: Look at it., guard: unchanged}\n")
    store.set_enabled(true)
  end

  def other = File.join(@dir, "other")

  def new_project_catalog = Workspace::ProjectCatalog.new(project_config: project_config, git: git)

  def define(id, yaml)
    FileUtils.mkdir_p(config.workflows_dir)
    File.write(File.join(config.workflows_dir, "#{id}.yml"), yaml)
  end

  # @return [String] the new tip of origin's +branch+, which the main checkout does not know of
  def push_from_other(branch = "main")
    sh("checkout", "-q", "-B", branch, dir: other)
    commit_file("new-on-#{branch}.txt", "after #{rev("HEAD", dir: other)}\n", "new on #{branch}", dir: other)
    sh("push", "-q", "origin", branch, dir: other)
    rev("HEAD", dir: other)
  end

  # @return [String] the item's id
  def add(workflow = "plain", prompt: "Fix it", worktree: true, kind: "workflow", spec: nil, **options)
    store.add(kind: kind, spec: spec || {"workflow" => workflow, "prompt" => prompt}, worktree: worktree, **options)[1]["id"]
  end

  def outcomes(rows) = rows.map { |row| row.values_at("outcome", "id", "reason") }

  def run_of(row) = runs.run(row.fetch("run_id"))

  def end_turn(run_id) = engine.turn_ended(run_id, actor: "agent", pane: pane_ids[runs.run(run_id).workspace])

  # Both attempts of `failing`'s steps.
  def use_up_attempts(run_id)
    4.times { end_turn(run_id) }
    expect(runs.run(run_id).state).to eq("waiting")
  end

  # The linked worktrees git knows, by path, with the branch each holds.
  def worktrees
    sh("worktree", "list", "--porcelain").split("\n\n").drop(1).to_h { |entry| [entry[/^worktree (.+)$/, 1], entry[%r{^branch refs/heads/(.+)$}, 1]] }
  end

  def branches = sh("for-each-ref", "--format=%(refname:short)", "refs/heads").split - ["main"]

  # Everything the main checkout holds, its branch, HEAD and what `git status` says of it.
  def main_checkout = fingerprint.except(:refs).merge(commit: rev("HEAD"), main: rev("refs/heads/main"), status: sh("status", "--porcelain"))

  # Runs the pass in a process of its own and kills that with SIGKILL once it has come to +point+.
  def kill_pass_at(point, &pass)
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      stops[point] = lambda do
        writer.puts("there")
        sleep(60)
        exit!(1)
      end
      writer.puts("the pass ended: #{pass.call}")
    rescue Exception => e # standard:disable Lint/RescueException
      writer.puts("the pass raised #{e.class}: #{e.message}")
    ensure
      exit!(1)
    end
    writer.close
    told = reader.wait_readable(50) ? reader.gets : "nothing was heard of the pass"
    expect(told).to eq("there\n")
  ensure
    if pid
      Process.kill("KILL", pid)
      Process.wait(pid)
    end
    reader.close
  end

  %w[workspace project].each do |kind|
    context "in a #{kind} pass" do
      let(:kind) { kind }
      let(:pass) { passes.fetch(kind) }

      it "starts two items in turn, each on a branch and worktree of its own from origin's default branch as it is then" do
        first_tip = push_from_other
        first = add
        second = add(kind: "go", spec: {"argument" => "Fix it", "workflow" => "plain"})

        started = pass.call
        expect(outcomes(started)).to eq([["started", first, nil]])
        second_tip = push_from_other
        expect(outcomes(pass.call)).to eq([["active", first, nil]])
        end_turn(started.first["run_id"])
        rows = pass.call
        expect(outcomes(rows)).to eq([["succeeded", first, nil], ["started", second, nil]])

        one, two = [started.first, rows.last].map { |row| run_of(row).worktree }
        expect(worktrees).to eq(one => "fix-it-#{first}", two => "fix-it-#{second}")
        expect([rev("HEAD", dir: one), rev("HEAD", dir: two)]).to eq([first_tip, second_tip])
        expect(first_tip).not_to eq(second_tip)
      end

      # `start` goes on with what it has when its own fetch fails, which would be old code.
      it "ends an item as launch_failed, with nothing made, when origin can't be reached" do
        File.rename(remote, "#{remote}.away")
        id = add

        expect(outcomes(pass.call)).to eq([["launch_failed", id, "fetch_failed"]])
        expect([worktrees, branches, runs.unarchived + runs.finished]).to all(be_empty)
      end

      it "starts an item from its --base, also when only origin has that branch" do
        push_from_other
        tip = push_from_other("release")
        sh("update-ref", "-d", "refs/remotes/origin/release")
        add(base: "release")

        worktree = run_of(pass.call.first).worktree

        expect(rev("HEAD", dir: worktree)).to eq(tip)
        expect(worktrees[worktree]).to start_with("fix-it-")
      end

      describe "an --on-fail continue item that failed" do
        # Queues the failing item and the next one, has the first fail with the block's work done in its checkout, and
        # answers its id, the next one's, its checkout and the rows of the pass that follows.
        def fail_first(**options)
          failing = add("failing", on_fail: "continue", **options)
          following = add
          run = run_of(pass.call.first)
          yield run.worktree
          use_up_attempts(run.id)
          [failing, following, run.worktree, pass.call]
        end

        it "ends as failed with commits made, and the next item starts in the same pass with the queue not paused" do
          failing, following, worktree, rows = fail_first { |path| commit_file("half.rb", "x\n", "half the task", dir: path) }

          expect(outcomes(rows)).to eq([["failed", failing, "failed"], ["started", following, nil]])
          expect(store.snapshot["paused"]).to be_nil
          expect(history.entries.map { |entry| entry.values_at("id", "outcome") }).to eq([[failing, "failed"]])
          expect(sh("log", "-1", "--format=%s", dir: worktree)).to eq("half the task\n")
          expect(worktrees[worktree]).to eq("fix-it-#{failing}")
          expect(File.exist?(File.join(run_of(rows.last).worktree, "half.rb"))).to be(false)
        end

        it "ends as failed with an uncommitted change and an untracked file, which both stay, and the next item starts" do
          failing, following, worktree, rows = fail_first do |path|
            write("app.rb", "changed\n", dir: path)
            write("notes.txt", "left over\n", dir: path)
          end

          expect(outcomes(rows)).to eq([["failed", failing, "failed"], ["started", following, nil]])
          expect(store.snapshot["paused"]).to be_nil
          expect(sh("status", "--porcelain", dir: worktree).lines(chomp: true)).to include(" M app.rb", "?? notes.txt")
          expect(sh("status", "--porcelain", dir: run_of(rows.last).worktree)).not_to match(/app\.rb|notes\.txt/)
        end

        it "still holds and pauses the queue with commits made in a shared checkout", :in_place do
          failing, following, worktree, rows = fail_first(worktree: false) { |path| commit_file("half.rb", "x\n", "half the task", dir: path) }

          expect(worktree).to eq(repo)
          expect(outcomes(rows)).to eq([["held", failing, "failed_work_on_branch"]])
          expect(store.snapshot["paused"]).to include("reason" => "failed_work_on_branch")
          expect(store.snapshot["items"].last).to include("id" => following, "state" => "queued")
        end
      end

      describe "a pass killed while it starts an item" do
        # The one worktree, new branch, workspace and run there are after the next pass, all of them the item's.
        def expect_one_start(id, rows, branch: "fix-it-#{id}")
          expect(outcomes(rows)).to eq([["requeued", id, "interrupted"], ["started", id, nil]])
          run = run_of(rows.last)
          expect(worktrees).to eq(run.worktree => branch)
          expect(Dir.children(File.join(repo, ".worktrees"))).to eq([File.basename(run.worktree)])
          expect(branches).to eq([branch])
          expect(runs.unarchived.map(&:id)).to eq([run.id])
          expect(runs.finished).to be_empty
          expect(project_config.available_projects).to contain_exactly("api", run.workspace)
          expect(store.snapshot["items"]).to match([include("id" => id, "state" => "active", "result" => include("run_id" => run.id), "checkout" => include("branch" => branch, "path" => run.worktree))])
          expect(outcomes(pass.call)).to eq([["active", id, nil]])
          run
        end

        {worktree_next: ["before the worktree is made", 0], worktree_made: ["as soon as git has made the worktree", 1], run_next: ["between making the worktree and starting the run", 1]}.each do |point, (words, made)|
          it "leaves one worktree, one new branch and one run after the next pass when killed #{words}" do
            tip = push_from_other
            id = add
            kill_pass_at(point) { pass.call }
            expect(worktrees.size).to eq(made)
            expect(runs.unarchived).to be_empty
            expect(store.snapshot["items"].first).to include("state" => "starting", "checkout" => include("branch" => "fix-it-#{id}"))

            run = expect_one_start(id, pass.call)

            expect(rev("HEAD", dir: run.worktree)).to eq(tip)
          end
        end

        it "starts again over what the killed start left when the workflow says guard: unchanged" do
          project_settings.save("api", "start" => {"copy_files" => [".env"]})
          write(".env", "KEY=1\n")
          id = add(spec: {"workflow" => "guarded", "ref" => "PROJ-1"})
          kill_pass_at(:run_next) { pass.call }
          left = worktrees.keys.first
          expect([".env", ".workspace-project", ".claude/settings.local.json", ".workflow/tickets/PROJ-1.md"].reject { |file| File.exist?(File.join(left, file)) }).to eq([])

          run = expect_one_start(id, pass.call, branch: "PROJ-1")

          expect(run.worktree).to eq(left)
          end_turn(run.id)
          expect(runs.run(run.id).state).to eq("completed")
        end
      end

      describe "a queue whose own checkout is the main checkout, with a person's work in it" do
        before do
          commit_file("local.rb", "x\n", "not pushed")
          write("app.rb", "changed\n")
          write("notes.txt", "untracked\n")
        end

        it "never runs an item in the main checkout, and leaves its branch, HEAD, status and files as they were" do
          before = main_checkout
          tip = push_from_other
          add("failing", on_fail: "continue")
          add(kind: "go", spec: {"argument" => "Fix it", "workflow" => "plain"})

          first = run_of(pass.call.first)
          commit_file("half.rb", "x\n", "half the task", dir: first.worktree)
          use_up_attempts(first.id)
          second = run_of(pass.call.last)

          expect([first, second].map(&:worktree).uniq.size).to eq(2)
          [first, second].each { |run| expect(run.worktree).to start_with(File.join(repo, ".worktrees", "fix-it-")) }
          expect(rev("HEAD", dir: second.worktree)).to eq(tip)
          expect(main_checkout).to eq(before)
        end

        it "refuses an item whose ref is the default branch as launch_failed, with nothing made" do
          before = main_checkout
          id = add(spec: {"workflow" => "plain", "ref" => "main"})

          expect(outcomes(pass.call)).to eq([["launch_failed", id, "branch_not_allowed"]])

          expect(history.entries.last).to include("id" => id, "outcome" => "launch_failed", "reason" => "branch_not_allowed")
          expect(worktrees).to be_empty
          expect(branches).to be_empty
          expect(runs.unarchived + runs.finished).to be_empty
          expect(main_checkout).to eq(before)
        end
      end
    end
  end
end
