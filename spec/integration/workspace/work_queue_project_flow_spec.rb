require "spec_helper"
require "tmpdir"
require "fileutils"

# One pass of a project work queue over the real `WorkQueueStore`, `WorkQueueHistory`,
# `WorkQueueReconcile` and `WorkflowRunStore` in a temporary directory, with starter fakes that
# write real run files — nothing starts a process.
RSpec.describe Workspace::WorkQueueProjectAdvance do
  around do |example|
    Dir.mktmpdir("wq-project") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  let(:state_dir) { File.join(@dir, "state") }
  let(:runs_dir) { File.join(state_dir, ".workflows", "runs") }
  let(:archive_dir) { File.join(state_dir, ".workflows", "archive") }
  let(:main_path) { File.join(@dir, "app") }
  let(:worktree_path) { File.join(@dir, "app.wt") }
  let(:now) { [Time.utc(2026, 11, 20, 12, 0, 0)] }
  let(:clock) { -> { now.first } }
  let(:queue_clock) { Struct.new(:times) { def now = times.first }.new(now) }
  let(:run_ids) { %w[wr_1 wr_2 wr_3].each }
  let(:run_store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir, clock: clock, id_generator: -> { run_ids.next }) }
  let(:item_ids) { %w[aaaa1111 bbbb2222 cccc3333].each }
  let(:history) { Workspace::WorkQueueHistory.new(path: File.join(state_dir, "app", "work-queue-history.jsonl"), clock: queue_clock) }
  let(:store) do
    Workspace::WorkQueueStore.new(path: File.join(state_dir, "app", "work-queue.json"), history: history, clock: queue_clock,
      id_generator: -> { item_ids.next }, workspace: "app")
  end
  let(:members) do
    [
      Workspace::ProjectCatalog::Member.new(workspace: "app", path: main_path, kind: "main", configured: true, exists: true),
      Workspace::ProjectCatalog::Member.new(workspace: "app.wt", path: worktree_path, kind: "worktree", configured: true, exists: true)
    ]
  end
  let(:project) { Workspace::ProjectCatalog::Project.new(name: "app", id: @dir, path: main_path, vcs: "git", members: members) }
  let(:catalog) { instance_double(Workspace::ProjectCatalog, member_at: nil) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace, resolve: {key: "ns", display: "app", dir: File.join(state_dir, "locks", "ns")}) }
  let(:lock_holder) { instance_double(Workspace::LockHolder, holder_alive?: true, start_time: "start-1") }
  let(:status) { double("status", run: {"runs" => [{"current" => {"reason" => {"actions" => [{"action" => "workflow resume", "args" => ["wr_1"], "needs" => []}]}}}]}) }
  let(:daemons_up) { %w[app app.wt] }
  let(:started) { [] }
  let(:starter) do
    runs = run_store
    record = started
    lambda do |item, workspace:, checkout:, note:|
      record << {item: item, workspace: workspace, checkout: checkout, note: note}
      runs.create(run_hash(workspace: workspace, worktree: checkout.path, note: note))["id"]
    end
  end
  let(:starters) { {"workflow" => starter, "go" => starter} }
  let(:lock_names) { ->(_item, _project) { [] } }
  let(:advance) do
    described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, lock_holder: lock_holder, status: status,
      catalog: catalog, lock_namespace: lock_namespace, workflow_catalog: nil, agent_running: ->(name) { daemons_up.include?(name) },
      here: ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) },
      lock_names: lock_names, clock: queue_clock)
  end

  before { FileUtils.mkdir_p([main_path, worktree_path, state_dir]) }

  # A run hash `WorkflowRunStore` reads back as whole: every definition step has a state with attempts.
  def run_hash(workspace:, worktree:, note:, state: "running", current: "build")
    {"state" => state, "workspace" => workspace, "worktree" => worktree, "note" => note,
     "created_at" => queue_clock.now.utc.iso8601(3), "current" => current,
     "definition" => {"steps" => [{"id" => "build"}]},
     "steps" => {"build" => {"state" => "running", "attempts" => []}}}
  end

  def pass
    advance.call(project: project, members: members)
  end

  def add(target: "any")
    store.add(kind: "workflow", spec: {"workflow" => "gated"}, target: target)[1]["id"]
  end

  def item(id)
    store.snapshot["items"].find { |i| i["id"] == id }
  end

  it "claims an any-target item, starts it in the main member and records the run" do
    first = add
    store.set_enabled(true)
    rows = pass
    expect(rows).to eq([{"outcome" => "started", "id" => first, "kind" => "workflow", "workspace" => "app", "reason" => nil, "run_id" => "wr_1",
                         "next_actions" => [{"action" => "workflow status", "args" => ["wr_1"], "needs" => []}]}])
    call = started.first
    expect(call[:workspace]).to eq("app")
    expect(call[:checkout]).to eq(Workspace::Commands::WorkflowStart::Here.new(workspace: "app", path: main_path, caller_pane: nil))
    expect(call[:note]).to eq("Started by work-queue item #{first} (claim #{call[:item]["claim"]}) in app")
    expect(item(first)).to include("state" => "active", "result" => include("run_id" => "wr_1"))
    expect(item(first).keys).not_to include("claim", "claimed_at", "claimed_by")
    expect(run_store.run("wr_1").to_h).to include("workspace" => "app", "note" => call[:note])
    expect(history.entries).to be_empty
  end

  it "starts in the next member when the first member's daemon is down" do
    add
    store.set_enabled(true)
    daemons_up.replace(%w[app.wt])
    expect(pass.first).to include("outcome" => "started", "workspace" => "app.wt", "run_id" => "wr_1")
    expect(started.first[:checkout].path).to eq(worktree_path)
  end

  it "waits with no_destination when no member qualifies, and starts a pinned item in its member alone" do
    pinned = add(target: "app.wt")
    stranded = add(target: "other-ws")
    store.set_enabled(true)
    daemons_up.replace(%w[app])
    expect(pass).to eq([{"outcome" => "unchanged", "id" => pinned, "kind" => "workflow", "workspace" => nil, "reason" => "no_destination",
                         "run_id" => nil, "next_actions" => []}])
    expect(item(pinned)["state"]).to eq("queued")
    expect(item(stranded)["state"]).to eq("queued")
    expect(started).to be_empty

    daemons_up.replace(%w[app app.wt])
    expect(pass.first).to include("outcome" => "started", "id" => pinned, "workspace" => "app.wt", "run_id" => "wr_1")
    expect(item(stranded)["state"]).to eq("queued")
  end

  it "records claim_lost when the item is gone by the time the start's run is recorded" do
    first = add
    store.set_enabled(true)
    queue = store
    runs = run_store
    starters["workflow"] = lambda do |item, workspace:, checkout:, note:|
      queue.transaction { |q| q.finish(item["id"], outcome: "skipped") }
      runs.create(run_hash(workspace: workspace, worktree: checkout.path, note: note))["id"]
    end
    rows = pass
    expect(rows).to eq([{"outcome" => "claim_lost", "id" => first, "kind" => "workflow", "workspace" => "app", "reason" => "claim_lost", "run_id" => "wr_1",
                         "next_actions" => [{"action" => "workflow status", "args" => ["wr_1"], "needs" => []},
                           {"action" => "work-queue resume", "args" => ["--project", "app"], "needs" => []}]}])
    expect(store.snapshot["paused"]).to include("reason" => "claim_lost")
    expect(store.snapshot["items"]).to be_empty
  end

  it "reconciles the current item through the real run store and goes on to the next" do
    first = add
    second = add
    store.set_enabled(true)
    expect(pass.first).to include("outcome" => "started", "id" => first, "run_id" => "wr_1")

    now[0] += 60
    run_store.change("wr_1") { |run| Workspace::WorkflowRun.from_h(run.to_h.merge("state" => "completed")) }
    rows = pass
    expect(rows.map { |row| [row["outcome"], row["id"], row["workspace"]] }).to eq([["succeeded", first, nil], ["started", second, "app"]])
    expect(history.entries.map { |entry| entry.values_at("id", "outcome") }).to eq([[first, "succeeded"]])
    expect(run_store.run("wr_1").state).to eq("completed")
  end
end
