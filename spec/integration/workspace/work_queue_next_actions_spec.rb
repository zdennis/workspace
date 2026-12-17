require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"

# Every next action the work queue prints is one the parser accepts. The actions are collected from the real
# `Commands::WorkQueue` over the real passes (`WorkQueueAdvance`, `WorkQueueProjectAdvance` and the reconcile
# inside them), stores, histories, run store and run look, for a workspace's queue and a project's, in each state a
# queue can be in. Only what starts or reads the outside is a double: the starters, the panes and the snapshot
# they read, the engine, git and the daemon checks. Each action is then run through the real `CLI::WorkQueue`
# parser over a command double that records the call, with its `needs` filled in; actions of other families go
# through their own parser. Nothing starts a process.
#
# `kill` answers with actions on the same queues, so a real `Commands::Kill` over a real `WorkspaceLeftovers` is asked
# in each state too: for its refusal, and for the row of a forced kill.
#
# To cover another state, add its name to STATES and a branch to `put_in_state`. A verb that is new, or built
# outside the queue's own files, must be offered by some state: the second example fails until the first has
# seen it. No action is written by hand here: each is one the code printed.
module WorkQueueNextActionsSpec
  # Stands in for a command object behind a parser: records each call and answers what it was given (no rows).
  class RecordingQueueCommand
    attr_reader :calls

    def initialize(answer: [])
      @calls = []
      @answer = answer
    end

    def respond_to_missing?(_name, _include_private = false) = true

    def method_missing(name, **kwargs)
      @calls << [name, kwargs]
      @answer
    end
  end

  # `agentd --ensure`'s command.
  class RecordingEnsure
    attr_reader :calls

    def initialize = @calls = []

    def call(name:, wc_socket:, replace_stale: false)
      @calls << name
      Workspace::Commands::EnsureAgent::Result.new(:running)
    end
  end

  NOW = Time.utc(2026, 11, 20, 12, 0, 0)

  # The queue's clock: the queue classes read time through `#now`.
  Clock = Struct.new(:now)

  # The flags that address each kind of queue.
  SCOPES = {"workspace" => %w[--name api-w], "project" => %w[--project api]}.freeze

  STATES = ["queued", "on hold", "starting", "interrupted", "active", "held at a gate", "held with a failed check", "held as failed_work_on_branch", "paused",
    "claimant gone",
    "off", "off with limits", "at its limit", "launch_failed", "claim_lost", "finished"].freeze

  # What is asked of a queue in each state: read verbs first, then the verbs that change it. A verb the queue
  # refuses still answers a document, which may carry next actions of its own.
  VERBS = [%w[list], %w[show aaaa1111], %w[active], %w[status], %w[history list], %w[history show aaaa1111], %w[advance], %w[skip], %w[cancel],
    %w[hold aaaa1111], %w[release aaaa1111]].freeze

  # The verbs that change the queue, each asked in the one state where it has not used the item up, in a fresh world:
  # `[state, words]`. `add` of a task list is asked apart (see `add_documents`).
  CONTROLS = [["off", %w[enable]], ["off", %w[enable --max-runs 1]], ["queued", %w[disable]], ["paused", %w[resume]], ["queued", %w[move aaaa1111 --top]],
    ["queued", %w[edit aaaa1111 --on-fail continue]], ["queued", %w[rm aaaa1111]], ["active", %w[cancel --and-continue]],
    ["queued", %w[add workflow rpiv --prompt Task]]].freeze

  # The `add --from` and `--from-run` lines asked after the list's first task has ended failed.
  ADDS = [%w[--from tasks.json], %w[--from tasks.json --headless --on-fail continue], %w[--from tasks.json --worktree --base main], %w[--from-run wr_9],
    %w[--from-run wr_9 --worktree --base main]].freeze
end

RSpec.describe "the next actions of the work queue" do
  around do |example|
    Dir.mktmpdir("wq-next-actions") do |dir|
      saved = ENV.to_h
      begin
        @dir = File.realpath(dir)
        ENV.replace("HOME" => @dir, "PATH" => File.dirname(RbConfig.ruby))
        example.run
      ensure
        ENV.replace(saved)
      end
    end
  end

  let(:out) { StringIO.new }
  let(:err) { StringIO.new }

  # A new world for one state of one scope: stores, run store, run look, both passes and the command over them.
  def build_world(scope)
    @scope = scope
    @root = Dir.mktmpdir("case", @dir)
    @work_path = File.join(@root, "api-w")
    FileUtils.mkdir_p(@work_path)
    @ids = %w[aaaa1111 bbbb2222 cccc3333 dddd4444].each
    @run_ids = %w[wr_1 wr_2 wr_3].each
    @starter_error = nil
    @steal = false
    @holder_alive = true
    @pane = {"pane_id" => "%7", "kind" => "claude", "state" => "working"}
    @panes = FakeWorkflowPanes.new
    @queue_clock = WorkQueueNextActionsSpec::Clock.new(WorkQueueNextActionsSpec::NOW)
    clock = -> { WorkQueueNextActionsSpec::NOW }
    @run_store = Workspace::WorkflowRunStore.new(dir: File.join(@root, "runs"), archive_dir: File.join(@root, "archive"), clock: clock, id_generator: -> { @run_ids.next })
    @histories = Hash.new { |hash, name| hash[name] = Workspace::WorkQueueHistory.new(path: File.join(@root, "#{name}-history.jsonl"), clock: @queue_clock) }
    @stores = Hash.new { |hash, name| hash[name] = Workspace::WorkQueueStore.new(path: File.join(@root, "#{name}.json"), history: @histories[name], clock: @queue_clock, id_generator: -> { @ids.next }, workspace: name) }
    @project_stores = Hash.new do |hash, name|
      hash[name] = Workspace::WorkQueueStore.new(path: File.join(@root, "p-#{name}.json"), history: @histories["p-#{name}"], clock: @queue_clock, id_generator: -> { @ids.next }, project: name)
    end
    @store = (scope == "project") ? @project_stores["api"] : @stores["api-w"]
    @flags = WorkQueueNextActionsSpec::SCOPES.fetch(scope)
    wire_passes(clock)
  end

  def list_of(*tasks) = Workspace::WorkQueueTaskList.new(id: "export-csv", tasks: tasks)

  def task_of(id, needs: [])
    source = {"type" => "file", "path" => File.join(@work_path, "tasks.json"), "list" => "export-csv", "task" => id}
    Workspace::WorkQueueTaskList::Task.new(id: id, needs: needs, needs_until: needs.to_h { |need| [need, "completed"] }, spec: {"workflow" => "rpiv", "prompt" => "Do #{id}"},
      dedupe_key: "task-list:export-csv/#{id}", source: source, worktree: false)
  end

  def wire_passes(clock)
    snapshot_client = instance_double(Workspace::AgentSnapshotClient)
    allow(snapshot_client).to receive(:fetch) { {"panes" => [@pane]} }
    notes = instance_double(Workspace::Commands::Notes, info: {"dir" => File.join(@root, "notes")})
    status = Workspace::WorkflowStatus.new(store: @run_store, panes: @panes, snapshot_client: snapshot_client, ask_store_for: ->(_) { raise "the look reads no questions" },
      gate_note: Workspace::WorkflowGateNote.new(notes: notes), clock: clock)
    engine = instance_double(Workspace::WorkflowEngine)
    runs = @run_store
    allow(engine).to receive(:fail_run) do |id, step:, attempt:, **|
      edit_run(runs, id) { |run| run.merge!("state" => "failed", "reason" => nil, "ended_at" => WorkQueueNextActionsSpec::NOW.iso8601, "failure" => {"step" => step, "attempt" => attempt, "cause" => "check"}) }
    end
    @checkout_git = instance_double(Workspace::Git, rev_parse: "a" * 40, head_name: "feature/x", worktree_branch: "feature/x", status_entries: {}, commits_since: [])
    guard = instance_double(Workspace::WorkflowGuard, operation_state: :none)
    look = Workspace::WorkQueueLook.new(run_store: @run_store, status: status, needs_me: Workspace::WorkflowNeedsMe.new(clock: clock), engine: engine,
      branch_check: Workspace::WorkQueueBranchCheck.new(git: @checkout_git, guard: guard), daemon_running: ->(_name) { true }, default_stall: -> { 600 }, downtime: nil, clock: clock)
    lock_holder = instance_double(Workspace::LockHolder, start_time: "start-1")
    allow(lock_holder).to receive(:holder_alive?) { @holder_alive }
    @reconcile = Workspace::WorkQueueReconcile.new(run_store: @run_store, lock_holder: lock_holder, status: status)
    starters = {"workflow" => starter, "go" => starter}
    worktrees = instance_double(Workspace::WorkQueueWorktree)
    branch_of = ->(path) { @checkout_git.head_name(path) }
    @advance = Workspace::WorkQueueAdvance.new(store_factory: ->(name) { @stores[name] }, run_store: @run_store, starters: starters, worktrees: worktrees,
      lock_holder: lock_holder, status: status, look: look, branch_of: branch_of, clock: @queue_clock)
    here = ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) }
    lock_namespace = instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "api", dir: File.join(@root, "locks")})
    member_rule = Workspace::WorkQueueMemberRule.new(git: @checkout_git, protected_branch: instance_double(Workspace::ProtectedBranch, call: nil))
    @project_advance = Workspace::WorkQueueProjectAdvance.new(store_factory: ->(name) { @project_stores[name] }, run_store: @run_store, starters: starters, worktrees: worktrees,
      lock_holder: lock_holder, status: status, look: look, catalog: instance_double(Workspace::ProjectCatalog, member_at: nil), lock_namespace: lock_namespace,
      member_rule: member_rule,
      workflow_catalog: nil, agent_running: ->(_name) { true }, here: here, lock_names: ->(_item, _project) { [] }, branch_of: branch_of, clock: @queue_clock)
    @member = Workspace::ProjectCatalog::Member.new(workspace: "api-w", path: @work_path, kind: "worktree", configured: true, exists: true)
    @project = Workspace::ProjectCatalog::Project.new(name: "api", id: @root, path: File.join(@root, "main"), vcs: "git", members: [@member])
    @command = Workspace::Commands::WorkQueue.new(store_factory: ->(name) { @stores[name] }, history_factory: ->(name) { @histories[name] },
      advance: @advance, project_advance: @project_advance, project_store_factory: ->(name) { @project_stores[name] }, member_rule: member_rule,
      decisions: double("decisions", cancel: nil), run_store: @run_store,
      checkout: double("checkout", resolve: {"workspace" => "api-w", "path" => @work_path, "branch" => "feature/x"}),
      go: double("go", in_place_checkout: true), task_lists: task_lists, status_scope: double("status_scope", resolve: Workspace::StatusScope::Scope.new(kind: :project, project: @project)),
      agent_ensurer: ->(name:) { Workspace::Commands::EnsureAgent::Result.new(:running) }, agent_running: ->(_name) { false },
      clock: @queue_clock, working_dir: @work_path, output: out, error_output: err, input: Workspace::PromptInput.new(StringIO.new("y\n")),
      workflow_catalog: double("workflow_catalog").tap { |catalog| allow(catalog).to receive(:find).and_raise(Workspace::Error, "no definitions are wired here") },
      workflow_project: instance_double(Workspace::WorkflowProject, for_directory: nil))
  end

  # What starts an item: it makes a run file, as the real starters do, unless the spec says it fails or the item is
  # taken away from under it.
  def starter
    runs = @run_store
    lambda do |item, workspace:, checkout:, note:|
      raise @starter_error if @starter_error
      @store.transaction { |queue| queue.finish(item["id"], outcome: "skipped") } if @steal
      runs.create(run_hash(workspace: workspace, worktree: checkout.path, note: note))["id"]
    end
  end

  # A run hash `WorkflowRunStore` reads back as whole: every definition step has a state with attempts.
  def run_hash(workspace:, worktree:, note:)
    {"state" => "running", "workspace" => workspace, "worktree" => worktree, "note" => note, "created_at" => WorkQueueNextActionsSpec::NOW.utc.iso8601(3), "current" => "build",
     "definition" => {"steps" => [{"id" => "build", "title" => "Build"}]}, "steps" => {"build" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => WorkQueueNextActionsSpec::NOW.iso8601}]}}}
  end

  # One pass of the scope's queue, as `advance` runs it.
  def pass
    if @scope == "project"
      @project_advance.call(project: @project, members: [@member])
    else
      @advance.call(workspace: "api-w", checkout: Workspace::Commands::WorkflowStart::Here.new(workspace: "api-w", path: @work_path, caller_pane: nil))
    end
  end

  def add_item(**options) = @store.add(kind: "workflow", spec: {"workflow" => "rpiv"}, **options)[1]["id"]

  # Starts the first item through a real pass, and binds the pane the run's look reads.
  def start_item(**options)
    @store.set_enabled(true)
    add_item(**options)
    pass
    @panes.bind(workspace: "api-w", pane: "%7", run_id: "wr_1")
  end

  # The run waits for a person with the stop `code` on its step.
  def stop(code, state: "running", gate: nil, **details)
    edit_run(@run_store, "wr_1") do |run|
      run["state"] = "waiting"
      run["reason"] = {"code" => code, "since" => WorkQueueNextActionsSpec::NOW.iso8601, "details" => {"step" => "build"}.merge(details.transform_keys(&:to_s))}
      run["steps"]["build"].merge!({"state" => state, "gate" => gate}.compact)
    end
  end

  # The task lists the command reads: real task and list classes, handed over without a file or a run.
  def task_lists
    list = list_of(task_of("T1"), task_of("T2", needs: ["T1"]))
    double("task_lists", from_file: [list, []], from_run: [list, []])
  end

  # Puts the queue in +state+ by passes, as a queue gets there.
  def put_in_state(state)
    case state
    when "queued" then @store.set_enabled(true) && add_item
    when "on hold"
      @store.set_enabled(true)
      @store.put_on_hold(add_item)
    when "starting"
      @store.set_enabled(true)
      add_item
      @store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      pass
    when "interrupted"
      @store.set_enabled(true)
      add_item
      @store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      @holder_alive = false
      pass
    when "claimant gone"
      @store.set_enabled(true)
      add_item
      @store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => nil}) }
      @holder_alive = false
    when "active" then start_item
    when "held at a gate"
      start_item
      stop("waiting_you", state: "passed", gate: {"state" => "waiting"}, kind: "gate")
      pass
    when "held with a failed check"
      start_item
      stop("failed_check", state: "failed")
      pass
    when "held as failed_work_on_branch"
      start_item(on_fail: "continue")
      edit_run(@run_store, "wr_1") do |run|
        run["state"] = "waiting"
        run["reason"] = {"code" => "failed_check", "since" => WorkQueueNextActionsSpec::NOW.iso8601, "details" => {"cause" => "check", "exit_code" => 1}}
        run["steps"]["build"] = {"state" => "failed", "attempts" => [{"n" => 1, "started_at" => WorkQueueNextActionsSpec::NOW.iso8601, "ended_at" => WorkQueueNextActionsSpec::NOW.iso8601, "head" => {"before" => "a" * 40}}]}
      end
      allow(@checkout_git).to receive(:status_entries).and_return({unstaged: ["a.rb"]})
      pass
    when "paused" then @store.set_enabled(true) && add_item && @store.pause("failed_check")
    when "off" then add_item
    when "off with limits" then add_item && @store.transaction { |queue| queue.set_limits(max_runs: 3, max_tokens: nil) }
    when "at its limit"
      @store.transaction do |queue|
        queue.set_enabled(true)
        queue.set_limits(max_runs: 1, max_tokens: nil)
        queue.count_run("wr_0", started_at: nil)
      end
      add_item
      pass
    when "launch_failed"
      @starter_error = Workspace::Error.new("no agent could be started")
      @store.set_enabled(true)
      add_item
      pass
    when "claim_lost"
      @steal = true
      @store.set_enabled(true)
      add_item
      pass
    when "finished"
      start_item
      @run_store.change("wr_1") { |run| Workspace::WorkflowRun.from_h(run.to_h.merge("state" => "completed")) }
      pass
    else raise "no state #{state}"
    end
  end

  def invocation(json:)
    Workspace::CLI::Invocation.new(output: Workspace::OutputGate.new(out), error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: json, env: {})
  end

  def reset_streams
    [out, err].each do |io|
      io.truncate(0)
      io.rewind
    end
  end

  # Every `next_actions` entry in a parsed document, wherever it sits.
  def actions_in(node)
    case node
    when Hash then node.flat_map { |key, value| (key == "next_actions") ? value + value.flat_map { |each| actions_in(each) } : actions_in(value) }
    when Array then node.flat_map { |each| actions_in(each) }
    else []
    end
  end

  def parsed(line)
    JSON.parse(line) if line.start_with?("{")
  rescue JSON::ParserError
    nil
  end

  # The real CLI over the real command, for one verb with --json; the documents it printed to either stream.
  def documents_of(words)
    reset_streams
    cli = Workspace::CLI::WorkQueue.new(work_queue_command: @command, common: Workspace::CLI::Common.new)
    refusal = nil
    begin
      cli.call("work-queue", [*words, *@flags, "--json"], invocation(json: true))
    rescue FakeSystemExit
      nil
    rescue Workspace::Error => e
      refusal = {"details" => e.details || {}}
    end
    (out.string.lines + err.string.lines).filter_map { |line| parsed(line) } + [refusal].compact
  end

  # The actions of every verb, and of `kill` and `prune`, in every state, for a workspace's queue and a project's:
  # `[state, scope, action]`.
  def gathered
    WorkQueueNextActionsSpec::STATES.flat_map do |state|
      WorkQueueNextActionsSpec::SCOPES.keys.flat_map do |scope|
        documents = in_state(state, scope) { WorkQueueNextActionsSpec::VERBS.flat_map { |words| documents_of(words) } }
        documents += ["api-w", "api-w-own"].flat_map { |run_workspace| kill_documents(state, scope, run_workspace) + prune_documents(state, scope, run_workspace) }
        documents.flat_map { |doc| actions_in(doc) }.map { |action| [state, scope, action] }
      end
    end
  end

  # The actions of the verbs that change the queue, each in a fresh world: `[state, scope, action]`.
  def gathered_controls
    WorkQueueNextActionsSpec::SCOPES.keys.flat_map do |scope|
      documents = WorkQueueNextActionsSpec::CONTROLS.flat_map do |state, words|
        in_state(state, scope) { documents_of(words) }
      end
      documents += add_documents(scope)
      documents.flat_map { |doc| actions_in(doc) }.map { |action| ["controls", scope, action] }
    end
  end

  # `add` of a task list whose first task has ended failed: each line is answered with the action that queues it again.
  def add_documents(scope)
    WorkQueueNextActionsSpec::ADDS.flat_map do |words|
      build_world(scope)
      @store.set_enabled(true)
      queue_flags = (scope == "project") ? {project: "api"} : {name: "api-w"}
      @command.add_list(from: "tasks.json", **queue_flags)
      @store.transaction { |queue| queue.finish("aaaa1111", outcome: "failed") }
      documents_of(["add", *words])
    end
  end

  def in_state(state, scope)
    build_world(scope)
    put_in_state(state)
    yield
  end

  # What a kill of api-w answers about the queue in +state+, its items pinned there and its run going in
  # +run_workspace+: the details of its refusal, and the row of a forced one.
  def kill_documents(state, scope, run_workspace)
    for_removal(state, scope, run_workspace) do
      kill = killer
      [kill_details(kill, force: false), kill_details(kill, force: true), Workspace::Commands::Kill.queue_row(kill.leftovers_result&.dig(:queue)).transform_keys(&:to_s)]
    end
  end

  # The row of api-w that a prune gives, and the one of a forced prune.
  def prune_documents(state, scope, run_workspace)
    for_removal(state, scope, run_workspace) do
      prune = Workspace::Commands::Prune.new(state: double("state", :load => nil, :keys => [], :save => nil, :[] => nil), project_config: double("config", available_projects: ["api-w"], project_root_for: File.join(@root, "gone"), remove: nil),
        project_settings: double("settings", remove: nil), git: double("git", worktree_exists?: false), stop_command: double("stop"), leftovers: leftovers, output: StringIO.new)
      [false, true].flat_map { |force| prune.call_structured(force: force) }
    end
  end

  def for_removal(state, scope, run_workspace)
    in_state(state, scope) do
      @store.transaction { |queue| queue.items.each { |item| item["target"] = "api-w" } } if scope == "project"
      @run_store.going.each { |run| edit_run(@run_store, run.id) { |hash| hash["workspace"] = run_workspace } }
      yield
    end
  end

  def leftovers
    Workspace::WorkspaceLeftovers.new(inbox_for: ->(_) { double("inbox", resolve_all: []) }, ask_store_for: ->(_) { double("asks", withdraw_all: []) },
      queue_store_for: ->(name) { @stores[name] }, project_queues: -> { @project_stores }, reconcile: @reconcile, run_store: @run_store)
  end

  def killer
    config_path = File.join(@root, "api-w.yml")
    File.write(config_path, "root: #{@work_path}\n")
    Workspace::Commands::Kill.new(git: double("git", worktree_exists?: true, unsaved_work: nil, remove_worktree: nil, worktree_branch: "feature/x"), project_config: double("config", config_path_for: config_path, remove: nil),
      project_settings: double("settings", remove: nil), stop_command: double("stop", call: []), project_detector: double("detector"), leftovers: leftovers, output: StringIO.new, input: StringIO.new)
  end

  def kill_details(kill, force:)
    kill.call("api-w", force: force, confirm: false)
    {}
  rescue Workspace::Error => e
    e.details
  end

  # The words a person would type for an action, its needs filled in by flag or as a positional value.
  def words_of(action)
    words = action["action"].split + action["args"].to_a
    action["needs"].to_a.each do |need|
      value = need["name"].end_with?("id") ? "aaaa1111" : (need["suggested"] || need["min"] || 1).to_s
      words += need["flag"] ? [need["flag"], value] : [value]
    end
    words
  end

  def parse_queue_action(words)
    recorder = WorkQueueNextActionsSpec::RecordingQueueCommand.new
    Workspace::CLI::WorkQueue.new(work_queue_command: recorder, common: Workspace::CLI::Common.new).call(words.first, words.drop(1), invocation(json: false))
    recorder
  end

  def parse_agentd(words)
    ensure_agent = WorkQueueNextActionsSpec::RecordingEnsure.new
    cli = Workspace::CLI::Agent.new(agent_command: double("agent"), ensure_agent_command: ensure_agent, daemon_command: nil, sessions_command: nil, review_command: nil,
      agent_status_command: nil, agent_executables_command: nil, agent_run: nil, project_detector: double("detector", detect: "api-w"),
      common: Workspace::CLI::Common.new, names: double("names", settle_name: "api-w", require_known_workspace!: nil), working_dir: "/repo/api-w")
    cli.call(words.first, words.drop(1), invocation(json: false))
    ensure_agent
  end

  # The `workflow` and `step` verbs over a command double: only a line the parser refuses raises.
  def parse_workflow(words)
    recorder = WorkQueueNextActionsSpec::RecordingQueueCommand.new(answer: {"outcome" => "ok"})
    cli = Workspace::CLI::Workflow.new(workflow_command: recorder, workflow_start_command: nil, workflow_project: nil, status_scope: double("scope", resolve: nil),
      config: Workspace::Config.new, project_config: nil, project_detector: double("detector", detect: "api-w"), git: nil, launch_mode: nil, common: Workspace::CLI::Common.new,
      names: double("names", settle_name: "api-w", require_known_workspace!: nil), input: StringIO.new, working_dir: "/repo/api-w", launcher: nil)
    cli.call(words.first, words.drop(1), invocation(json: false))
    recorder
  end

  it "has every action it prints accepted by the parser of its own family, in every state, for a workspace and a project" do
    actions = gathered + gathered_controls
    expect(actions).not_to be_empty

    actions.each do |state, scope, action|
      words = words_of(action)
      context = "#{state} (#{scope}): workspace #{words.join(" ")}"
      case words.first
      when "work-queue", "wq"
        recorder = nil
        expect { recorder = parse_queue_action(words) }.not_to raise_error, "#{context} is refused by the parser"
        expect(recorder.calls.size).to eq(1), "#{context} reached the command #{recorder.calls.size} times"
      when "agentd" then expect { parse_agentd(words) }.not_to raise_error, "#{context} is refused by the parser"
      when "workflow", "step" then expect { parse_workflow(words) }.not_to raise_error, "#{context} is refused by the parser"
      else raise "#{context}: no parser is known for #{words.first}"
      end
    end
  end

  it "has the retry of a task list that ended badly in each form of the add, for each scope" do
    retries = gathered_controls.map { |_state, scope, action| [scope, [action["action"], *action["args"]].join(" ")] }.select { |_scope, line| line.include?("--retry-failed") }

    expect(retries.map(&:last).grep(/--from-run wr_9/)).not_to be_empty
    %w[workspace project].each do |scope|
      lines = retries.select { |each_scope, _| each_scope == scope }.map(&:last)
      expect(lines.grep(/--worktree --base main/)).not_to be_empty, "no retry with --worktree --base for #{scope}"
      expect(lines.grep(/--from tasks.json|--from \S+tasks.json/).size).to be >= 3
    end
  end

  it "gets from kill what clears the way for the item in each state, and what ends a run left going" do
    offered = lambda do |state, scope, run_workspace = "api-w"|
      kill_documents(state, scope, run_workspace).map { |doc| actions_in(doc).map { |action| [action["action"], *action["args"]].join(" ") } }
    end

    WorkQueueNextActionsSpec::SCOPES.each do |scope, flags|
      queue = flags.join(" ")
      expect(offered.call("on hold", scope)).to eq([["work-queue rm aaaa1111 #{queue}"], [], []])
      expect(offered.call("starting", scope)).to eq([["work-queue status #{queue}"], ["work-queue status #{queue}"], []])
      expect(offered.call("claimant gone", scope)).to eq([["work-queue advance #{queue}"], [], []])
      expect(offered.call("active", scope)).to eq([[], [], []])
      expect(offered.call("active", scope, "api-w-own")).to eq([["work-queue cancel aaaa1111 #{queue}"], [], ["workflow cancel wr_1"]])
    end
  end

  it "gets from prune the same, but also over a run going in the workspace itself, which prune does not end" do
    WorkQueueNextActionsSpec::SCOPES.each do |scope, flags|
      %w[api-w api-w-own].each do |run_workspace|
        offered = prune_documents("active", scope, run_workspace).map { |doc| actions_in(doc).map { |action| [action["action"], *action["args"]].join(" ") } }
        expect(offered).to eq([["work-queue cancel aaaa1111 #{flags.join(" ")}"], ["workflow cancel wr_1"]])
      end
    end
  end

  # An action run through the real parser and the real command, as a person who pastes it would; the item it queued.
  # A refusal raises.
  def queue_by(action)
    words = words_of(action)
    reset_streams
    Workspace::CLI::WorkQueue.new(work_queue_command: @command, common: Workspace::CLI::Common.new).call(words.first, words.drop(1), invocation(json: false))
    @store.snapshot["items"].last
  end

  # The action `history show` offers for a finished item, or nil for none.
  def add_again(id)
    actions = documents_of(["history", "show", id]).flat_map { |doc| actions_in(doc) }
    expect(actions.size).to be <= 1
    actions.first
  end

  def end_item(id) = @store.transaction { |queue| queue.finish(id, outcome: "cancelled") }

  WorkQueueNextActionsSpec::SCOPES.each_key do |scope|
    it "has the add-again of an item whose need was removed taken by add, with the needs that are left and the lost one named (#{scope})" do
      build_world(scope)
      removed, kept = add_item, add_item
      id = add_item(needs: [{"item" => removed, "until" => "completed"}, {"item" => kept, "until" => "merged"}])
      @store.remove([removed])
      end_item(kept)
      end_item(id)

      action = add_again(id)
      expect(queue_by(action)).to include("id" => "dddd4444", "needs" => [{"item" => kept, "until" => "merged"}])
      expect(action["why"]).to include(removed)
      expect(action["why"]).not_to include(kept)
    end

    it "has the add-again of an item that needs a task name the task's retry, pending or finished, when the first one is gone (#{scope})" do
      [false, true].each do |retry_ended|
        build_world(scope)
        source = task_of("writer").source
        first = add_item(source: source)
        id = add_item(needs: [{"item" => first, "until" => "merged"}])
        end_item(id)
        @store.remove([first])
        retried = add_item(source: source)
        end_item(retried) if retry_ended

        action = add_again(id)
        expect(action["why"]).to be_nil
        expect(queue_by(action)["needs"]).to eq([{"item" => retried, "until" => "merged", "list" => "export-csv", "task" => "writer"}])
      end
    end

    it "has the add-again of a text that starts with a dash taken by add, with the same text (#{scope})" do
      ["-x is ignored by the parser", "--json output is wrong\non two lines"].each do |text|
        build_world(scope)
        target = {target: "any"} if scope == "project"
        specs = {"go" => {"argument" => text, "text" => true, "inputs" => {"depth" => "-1"}}, "workflow" => {"workflow" => "rpiv", "prompt" => text}}
        specs.each do |kind, spec|
          id = @store.add(kind: kind, spec: spec, **target.to_h)[1]["id"]
          end_item(id)
          expect(queue_by(add_again(id))).to include("kind" => kind, "spec" => spec)
        end
      end
    end
  end

  it "has the add-again of a project item whose one fitting member was killed taken by add, in a worktree of its own" do
    {"workflow" => {"workflow" => "rpiv"}, "go" => {"argument" => "fix the login", "text" => true}}.each do |kind, spec|
      build_world("project")
      id = @store.add(kind: kind, spec: spec, target: "api-w")[1]["id"]
      end_item(id)
      main = Workspace::ProjectCatalog::Member.new(workspace: "api", path: @root, kind: "main", configured: true, exists: true)
      @project.members.replace([main])

      action = add_again(id)
      expect(queue_by(action)).to include("kind" => kind, "spec" => spec, "target" => "any", "worktree" => true)
      expect(action["why"]).to include("api-w").and include("--worktree").and include("api (the main checkout)")
    end
  end

  it "has seen, in the first example's states, every verb that lib/ gives to NextAction.build" do
    seen = (gathered + gathered_controls).map { |_state, _scope, action| action["action"] }.uniq
    named = Dir.glob(File.join(PROJECT_ROOT, "lib", "**", "*.rb")).flat_map do |path|
      File.read(path).scan(/NextAction\.build\(\s*"(work-queue [a-z-]+(?: [a-z]+)?)"/).flatten
    end.uniq

    expect(named).not_to be_empty
    expect(named - seen).to eq([]), "no state of the first example offers: #{(named - seen).join(", ")}. Add a state to STATES that does."
  end
end
