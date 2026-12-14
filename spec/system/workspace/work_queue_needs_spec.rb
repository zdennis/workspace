require "spec_helper"
require "json"
require "stringio"

# Items that need others, through both queue passes over a repository with a bare origin, with the real engine, guard,
# run store, look, merged check, worktree chooser and desks. The queue, its history and the runs are where the built CLI
# looks for them, so `work` and `work-queue list` read what the passes left. Fakes stand for the panes, the composer,
# the daemon's snapshot and `workflow start`, whose stand-in makes the worktree and starts the run in it.
RSpec.describe "a work queue whose items need others" do
  include MoveRepos

  around do |example|
    saved = ENV.to_h
    Dir.mktmpdir("queue-needs", "/tmp") do |dir|
      home = File.realpath(dir)
      %w[TMUX TMUX_PANE XDG_STATE_HOME XDG_CONFIG_HOME].each { |name| ENV.delete(name) }
      ENV.update("HOME" => home, "TMUX_TMPDIR" => home)
      example.run
    ensure
      ENV.replace(saved)
    end
  end

  let(:config) { Workspace::Config.new }
  # The one clock of the passes, the engine, the merged check and the desks.
  let(:now) { [Time.now.utc.round] }
  let(:clock) { -> { now.first } }
  let(:queue_clock) { Struct.new(:times) { def now = times.first }.new(now) }
  let(:git) { Workspace::Git.new(output: StringIO.new, input: StringIO.new) }
  let(:guard) { Workspace::WorkflowGuard.new }
  let(:runs) { Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir, clock: clock) }
  let(:liveness) { RunFileLiveness.new(config.workflow_runs_dir) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "api", dir: File.join(@dir, "locks")}) }
  let(:panes) { FakeWorkflowPanes.new }
  let(:pane_ids) { Hash.new { |ids, workspace| ids[workspace] = "%#{ids.size + 1}" } }
  let(:gate_note) { instance_double(Workspace::WorkflowGateNote, notes_dir_of: nil) }
  let(:engine) do
    evidence = Workspace::WorkflowEvidence.new(dir: File.join(@dir, "evidence"), clock: clock)
    Workspace.build_workflow_engine(store: runs, resources: Workspace::RunResources.new(lock_namespace: lock_namespace, lock_holder: liveness), composer: FakeStepComposer.new,
      panes: panes, checker: Workspace::WorkflowCheck.new, commands_config: instance_double(Workspace::CommandsConfig, for_project: {test: "exit 1", lint: nil}),
      lineage: LineageSupport.lineage, git: git, guard: guard, attempt_record: Workspace::WorkflowAttemptRecord.new(guard: guard, clock: clock, evidence: evidence),
      excludes: Workspace::GitExclude.new(git: git), gate_note: gate_note, clock: clock)
  end
  let(:definitions) do
    {"plain" => <<~YAML, "failing" => <<~YAML}.to_h { |id, yaml| [id, Workspace::WorkflowDefinition.parse(yaml, id: id, source: "global", path: "/defs/#{id}.yml")] }
      steps:
        build: {prompt: Build it.}
        polish: {prompt: Polish it.}
    YAML
      steps:
        build: {prompt: Build it.}
        verify:
          prompt: Verify it.
          status: {command: test, timeout: 1m}
          on_fail: {goto: build, max: 1}
    YAML
  end
  let(:workflow_start) do
    double("workflow_start", locate_project: {project_workspace: "api"}).tap do |workflow_start|
      allow(workflow_start).to receive(:call) do |id:, own_branch:, note: nil, base: nil, dry_run: false, **|
        path = File.join(repo, ".worktrees", own_branch)
        next {"branch" => own_branch, "path" => path, "would_create" => true, "workflow" => id} if dry_run

        sh("worktree", "add", "-q", "--no-track", "-b", own_branch, path, base || "origin/main")
        {"run" => {"id" => start_run(id, "api.worktree-#{own_branch}", path, note)}}
      end
    end
  end
  let(:worktrees) do
    Workspace::WorkQueueWorktree.new(git: git, start_ref: Workspace::StartRef.new(git: git, lineage: LineageSupport.lineage), workflow_start: workflow_start,
      go: instance_double(Workspace::Commands::Go), protected_branch: Workspace::ProtectedBranch.new(git: git), launch_mode: CLITestHelpers.launch_mode(headless: true))
  end
  let(:status) do
    client = instance_double(Workspace::AgentSnapshotClient)
    allow(client).to receive(:fetch) { {"panes" => pane_ids.values.map { |id| {"pane_id" => id, "kind" => "claude", "state" => "working"} }} }
    Workspace::WorkflowStatus.new(store: runs, panes: panes, snapshot_client: client, ask_store_for: ->(_) { instance_double(Workspace::AskStore, open: [], list: []) }, gate_note: gate_note, clock: clock)
  end
  let(:here) { Workspace::Commands::WorkflowStart::Here.new(workspace: "api", path: repo, caller_pane: nil) }
  # A project's item that runs in place needs a linked worktree off the default branch: there `repo` is one.
  let(:linked) { |example| kind == "project" && example.metadata[:in_place] }
  let(:main_path) { File.join(@dir, "api") }
  let(:repo) { linked ? File.join(@dir, "linked") : main_path }
  let(:member) { Workspace::ProjectCatalog::Member.new(workspace: "api", path: repo, kind: linked ? "worktree" : "main", configured: true, exists: true) }
  let(:project) { Workspace::ProjectCatalog::Project.new(name: "api", id: @dir, path: main_path, vcs: "git", members: [member]) }
  let(:shared) do
    look = Workspace::WorkQueueLook.new(run_store: runs, status: status, needs_me: Workspace::WorkflowNeedsMe.new(clock: clock), engine: engine,
      branch_check: Workspace::WorkQueueBranchCheck.new(git: git, guard: guard), daemon_running: ->(_) { true }, default_stall: -> { 600 }, downtime: nil, clock: clock)
    starter = ->(item, workspace:, checkout:, note:) { start_run(item.dig("spec", "workflow"), workspace, checkout.path, note) }
    {store_factory: ->(_name) { store }, run_store: runs, starters: {"workflow" => starter}, worktrees: worktrees, lock_holder: liveness, status: status, look: look,
     branch_of: ->(path) { git.head_name(path) }, merged_check: Workspace::WorkQueueMergedCheck.new(git: git, clock: clock), clock: queue_clock}
  end
  let(:kind) { "workspace" }
  let(:paths) do
    {"workspace" => [config.work_queue_path("api"), config.work_queue_history_path("api")],
     "project" => [config.project_work_queue_path("api"), config.project_work_queue_history_path("api")]}.fetch(kind)
  end
  let(:history) { Workspace::WorkQueueHistory.new(path: paths.last, clock: queue_clock) }
  let(:store) { Workspace::WorkQueueStore.new(path: paths.first, history: history, clock: queue_clock) }
  let(:pass) do
    if kind == "workspace"
      advance = Workspace::WorkQueueAdvance.new(**shared)
      next -> { advance.call(workspace: "api", checkout: here) }
    end
    advance = Workspace::WorkQueueProjectAdvance.new(**shared, catalog: instance_double(Workspace::ProjectCatalog, member_at: nil), lock_namespace: lock_namespace,
      member_rule: Workspace::WorkQueueMemberRule.new(git: git, protected_branch: Workspace::ProtectedBranch.new(git: git)),
      workflow_catalog: nil, agent_running: ->(_) { true }, here: ->(_member) { here }, lock_names: ->(*) { [] })
    -> { advance.call(project: project, members: [member]) }
  end

  before do
    sh("worktree", "add", "-q", "-b", "topic", repo, dir: main_path) if linked
    Workspace::ProjectConfig.new(config: config, git: git, output: StringIO.new).create("api", repo)
    File.write(File.join(main_path, ".git", "info", "exclude"), ".worktrees\n", mode: "a")
    FileUtils.mkdir_p(File.dirname(paths.first))
    store.set_enabled(true)
  end

  def start_run(workflow, workspace, path, note)
    engine.start(actor: "person", definition: definitions.fetch(workflow), workspace: workspace, worktree: path, inputs: {}, pane: pane_ids[workspace], note: note)["id"]
  end

  # @return [String] the item's id
  def add(workflow = "plain", needs: [], until_: "completed", **options)
    store.add(kind: "workflow", spec: {"workflow" => workflow, "prompt" => "Fix it"}, needs: needs.map { |id| {"item" => id, "until" => until_} }, **options)[1]["id"]
  end

  def end_turn(run_id)
    now[0] += 1
    engine.turn_ended(run_id, actor: "agent", pane: pane_ids[runs.run(run_id).workspace])
  end

  # Both steps of `plain`.
  def finish_run(run_id)
    2.times { end_turn(run_id) }
    expect(runs.run(run_id).state).to eq("completed")
  end

  # Both attempts of `failing`'s steps.
  def use_up_attempts(run_id)
    4.times { end_turn(run_id) }
    expect(runs.run(run_id).state).to eq("waiting")
  end

  def outcomes(rows) = rows.map { |row| row.values_at("outcome", "id", "reason") }

  # What the built CLI prints for a command line with --json.
  def cli(*argv)
    out = StringIO.new
    Workspace.build_cli(output: out, error_output: StringIO.new, input: StringIO.new, env: {"HOME" => Dir.home}, exit_handler: FakeExitHandler).run([*argv, "--json"])
    JSON.parse(out.string)
  end

  # The item as `work-queue list` shows it.
  def listed(id)
    cli("work-queue", "list", (kind == "project") ? "--project" : "--name", "api")["queues"].flat_map { |queue| queue["items"] }.find { |item| item["id"] == id }
  end

  # A fails for good, B needs it and C does not. Yields A's checkout before its turns end. Answers that checkout.
  def expect_failed_need_passed_over(**options)
    a = add("failing", on_fail: "continue", **options)
    b = add(needs: [a])
    c = add
    run = runs.run(pass.call.first.fetch("run_id"))
    yield run.worktree if block_given?
    use_up_attempts(run.id)

    rows = pass.call

    expect(outcomes(rows)).to eq([["failed", a, "failed"], ["started", c, nil]])
    expect(runs.going.map(&:id)).to eq([rows.last["run_id"]])
    blocker = include("item" => a, "until" => "completed", "state" => "failed")
    expect(listed(b)).to include("state" => "queued", "reason" => "need_failed", "blocked_by" => [blocker])

    finish_run(rows.last["run_id"])
    rows = pass.call
    expect(outcomes(rows)).to eq([["succeeded", c, nil], ["unchanged", b, "need_failed"]])
    expect(rows.last["blocked_by"]).to match([blocker])
    expect(store.snapshot).to include("paused" => nil, "items" => [include("id" => b, "state" => "queued")])
    run.worktree
  end

  it "leaves an item queued as need_failed and runs the next when its need failed in a worktree of its own, with commits made" do
    worktree = expect_failed_need_passed_over(worktree: true) { |path| commit_file("half.rb", "x\n", "half the task", dir: path) }

    expect(worktree).to start_with(File.join(repo, ".worktrees"))
    expect(sh("log", "-1", "--format=%s", dir: worktree)).to eq("half the task\n")
  end

  it "names in `work --json` the items each waiting item is blocked by" do
    a = add
    b = add(needs: [a])
    c = add(needs: [b, a])
    d = add
    pass.call

    document = cli("work")

    expect(document).to include("ok" => true, "warnings" => [])
    items = document["items"].to_h { |item| [item["id"], item] }
    on = ->(id, state) { include("kind" => "queue_item", "id" => id, "title" => a_string_including("plain"), "until" => "completed", "state" => state) }
    expect(items.fetch("queue:api:#{b}")).to include("state" => "queued", "reason" => include("code" => "need_waiting"), "blocked_by" => [on.call(a, "active")])
    expect(items.fetch("queue:api:#{c}")).to include("state" => "queued", "reason" => include("code" => "need_waiting"), "blocked_by" => [on.call(b, "queued"), on.call(a, "active")])
    expect(items.fetch("queue:api:#{d}")).to include("blocked_by" => [])
  end

  %w[workspace project].each do |kind|
    context "in a #{kind}'s queue" do
      let(:kind) { kind }

      it "leaves an item queued as need_failed and runs the next when its need failed with the checkout untouched", :in_place do
        # The run keeps its own files in `.workflow`, which git ignores; nothing else may change.
        skip = %w[.worktrees .workflow]
        before = fingerprint(skip: skip)

        expect(expect_failed_need_passed_over).to eq(repo)

        expect(fingerprint(skip: skip)).to eq(before)
      end

      it "runs items without needs in the queue's order", :in_place do
        first = add
        last = add
        top = add(position: :top)
        moved = add(position: {before: last})
        order = [top, first, moved, last]
        expect(store.snapshot["items"].map { |item| [item["id"], item.key?("needs")] }).to eq(order.map { |id| [id, false] })

        started = order.map do
          row = pass.call.last
          finish_run(row.fetch("run_id"))
          row.values_at("outcome", "id")
        end

        expect(started).to eq(order.map { |id| ["started", id] })
        expect(outcomes(pass.call)).to eq([["succeeded", last, nil], ["unchanged", nil, "empty"]])
      end

      describe "with a need for the merge" do
        let(:other) { File.join(@dir, "other") }
        let(:passed) { [] }
        # Runs the pass its command line asks for here, in place of a process of its own.
        let(:desk) do
          parts = {store: store, run_store: runs, executable: "/ws/bin/workspace", log_path: ->(name) { "/log/#{name}.log" }, clock: clock,
                   spawner: lambda { |argv, _log|
                     expect(argv.drop(2)).to eq(["work-queue", "advance", (kind == "project") ? "--project" : "--name", "api"])
                     passed << pass.call
                     nil
                   }}
          next Workspace::WorkQueueDesk.new(workspace: "api", **parts) if kind == "workspace"
          Workspace::WorkQueueProjectDesk.new(project: "api", members: ["api"], **parts)
        end

        before do
          sh("clone", "-q", remote, other, dir: @dir)
          sh("config", "user.name", "t", dir: other)
          sh("config", "user.email", "t@example.com", dir: other)
        end

        # Scans just before the desk's time is up, which starts nothing, and again once it is.
        # @return [Array<Hash>] the rows of the one pass that started
        def wait_for_timed_pass
          count = passed.size
          now[0] += 59
          desk.scan
          expect(passed.size).to eq(count)
          now[0] += 1
          desk.scan
          expect(passed.size).to eq(count + 1)
          passed.last
        end

        it "waits and says so until the need's final commit is on the default branch, then starts by the desk's clock alone, with the need's branch deleted" do
          a = add(worktree: true)
          b = add(needs: [a], until_: "merged", worktree: true)
          desk.scan
          expect(outcomes(passed.last)).to eq([["started", a, nil]])

          run = runs.run(passed.last.first["run_id"])
          branch = File.basename(run.worktree)
          commit_file("first.rb", "x\n", "first", dir: run.worktree)
          end_turn(run.id)
          early = rev("HEAD", dir: run.worktree)
          commit_file("last.rb", "x\n", "last", dir: run.worktree)
          end_turn(run.id)
          final = rev("HEAD", dir: run.worktree)
          sh("push", "-q", "origin", branch)
          desk.turn_ended

          waits = include("item" => a, "until" => "merged", "state" => "not_merged", "commit" => final)
          expect(outcomes(passed.last)).to eq([["succeeded", a, nil], ["unchanged", b, "need_waiting"]])
          expect(passed.last.last).to include("blocked_by" => [waits], "problem" => nil)
          expect(listed(b)).to include("state" => "queued", "reason" => "need_waiting", "blocked_by" => [waits])

          # Only the run's first commit is merged.
          sh("fetch", "-q", "origin", branch, dir: other)
          sh("push", "-q", "origin", "#{early}:refs/heads/main", dir: other)
          expect(outcomes(wait_for_timed_pass)).to eq([["unchanged", b, "need_waiting"]])

          sh("pull", "-q", "origin", "main", dir: other)
          sh("merge", "-q", "--no-ff", "-m", "merge it", final, dir: other)
          sh("push", "-q", "origin", "main", ":refs/heads/#{branch}", dir: other)
          sh("worktree", "remove", "--force", run.worktree)
          sh("branch", "-q", "-D", branch)
          expect(sh("for-each-ref", "--format=%(refname)", "refs/heads")).to eq("refs/heads/main\n")
          expect(sh("ls-remote", "--heads", "origin").split[1..]).to eq(["refs/heads/main"])

          expect(outcomes(wait_for_timed_pass)).to eq([["started", b, nil]])

          following = runs.run(passed.last.first["run_id"])
          expect(following.state).to eq("running")
          expect(File.exist?(File.join(following.worktree, "last.rb"))).to be(true)
          expect(store.find(b)["needs"]).to match([include("item" => a, "met_at" => clock.call.iso8601(3))])
        end
      end
    end
  end
end
