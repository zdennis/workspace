require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::Commands::Prune, "ending a pruned workspace's work queue items" do
  let(:tmpdir) { Dir.mktmpdir("prune-queue") }
  let(:name) { "app.worktree-fix" }
  let(:run_ids) { %w[wr_1 wr_2].each }
  let(:run_store) { Workspace::WorkflowRunStore.new(dir: File.join(tmpdir, "runs"), archive_dir: File.join(tmpdir, "archive"), id_generator: -> { run_ids.next }) }
  let(:own) { queue(name, workspace: name) }
  let(:app) { queue("project-app", project: "app") }
  let(:claimant_alive) { [false] }
  let(:leftovers) do
    reconcile = Workspace::WorkQueueReconcile.new(run_store: run_store, lock_holder: double("lock_holder", holder_alive?: claimant_alive.first), status: double("status"))
    Workspace::WorkspaceLeftovers.new(
      inbox_for: ->(ws) { Workspace::InboxStore.new(path: File.join(tmpdir, "inbox-#{ws}.json"), scope: "workspace:#{ws}", error_output: StringIO.new) },
      ask_store_for: ->(ws) { Workspace::AskStore.new(path: File.join(tmpdir, "asks-#{ws}.json"), error_output: StringIO.new) },
      queue_store_for: ->(ws) { (ws == name) ? own : queue(ws, workspace: ws) }, project_queues: -> { {"app" => app} }, reconcile: reconcile, run_store: run_store
    )
  end
  let(:git) { double("git", linked_worktree?: true, worktree_branch: "fix", worktree_exists?: true, unsaved_work: nil, remove_worktree: nil) }
  let(:state) { double("state", :load => nil, :keys => [], :save => nil, :[] => nil) }
  let(:out) { StringIO.new }

  subject(:command) do
    described_class.new(state: state, project_config: double("project_config", available_projects: [name, "app.worktree-other"], project_root_for: tmpdir, remove: nil),
      project_settings: double("settings", remove: nil), git: git, stop_command: double("stop", call: []),
      pull_requests: double("pull_requests", usable?: true, status_for: {number: 1, url: "u", state: "MERGED"}), leftovers: leftovers, output: out, input: StringIO.new)
  end

  after { FileUtils.remove_entry(tmpdir) }

  def queue(file, **owner)
    Workspace::WorkQueueStore.new(path: File.join(tmpdir, "queue-#{file}.json"), history: Workspace::WorkQueueHistory.new(path: File.join(tmpdir, "history-#{file}.jsonl")), **owner)
  end

  def add(store, **options) = store.add(kind: "workflow", spec: {"workflow" => "rpiv"}, **options)[1]["id"]

  def claim(store, id)
    store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => "t0"}, where: ->(item) { item["id"] == id })["claim"] }
  end

  # Adds an item whose run was started in +workspace+, and gives its id and the run's.
  def start(store, workspace:, state: "running")
    id = add(store)
    token = claim(store, id)
    run_id = run_store.create("state" => state, "workspace" => workspace, "current" => "build", "definition" => {"steps" => [{"id" => "build", "title" => "Build"}]},
      "steps" => {"build" => {"state" => "running", "attempts" => []}})["id"]
    store.transaction { |queue| queue.record_run(id, claim: token, run_id: run_id) }
    [id, run_id]
  end

  def history(store) = store.history.entries.map { |entry| [entry["id"], entry["outcome"], entry["reason"], entry.dig("result", "run_id")] }

  # The outcome and error of each row of a dry run, which the real run must repeat, and the real run's row of +name+.
  def prune(**options)
    preview = command.call_structured(dry_run: true, **options)
    rows = command.call_structured(**options)
    as_said = preview.map { |row| [row["name"], row["outcome"].sub("would_remove", "removed"), row["error"]] }
    expect(rows.map { |row| row.values_at("name", "outcome", "error") }).to eq(as_said)
    expect(rows.last).to include("name" => "app.worktree-other", "outcome" => "removed")
    rows.first
  end

  it "skips a workspace with queued items and leaves its queue as it was, then cancels them with force" do
    id = add(own)
    own.put_on_hold(id)
    before = own.snapshot

    expect(prune).to include("outcome" => "skipped_queued", "error" => "queued_work")
    expect(own.snapshot).to eq(before)

    expect(prune(force: true)["queue_cancelled"]).to match([include("id" => id, "outcome" => "cancelled", "reason" => "workspace_gone")])
    expect(history(own)).to eq([[id, "cancelled", "workspace_gone", nil]])
  end

  {"in the workspace itself" => "app.worktree-fix", "in the item's own worktree" => "app.worktree-own"}.each do |where, run_workspace|
    it "skips over a run that is going #{where}, and with force records the item as skipped and leaves the run" do
      id, run_id = start(own, workspace: run_workspace)

      expect(prune).to include("outcome" => "skipped_queued", "message" => include("its run #{run_id} is going in '#{run_workspace}'"))

      row = prune(force: true)

      expect(history(own)).to eq([[id, "skipped", "workspace_gone", run_id]])
      expect(run_store.run(run_id).state).to eq("running")
      expect(row).to include("warnings" => [include("code" => "run_still_going", "message" => include(run_id))], "next_actions" => [Workspace::NextAction.build("workflow cancel", run_id)])
      expect(out.string).to include("End it with: workspace workflow cancel #{run_id}")
    end
  end

  it "is not held up by an item whose run completed, and records it as succeeded" do
    id, run_id = start(own, workspace: name, state: "completed")

    expect(prune).to include("outcome" => "removed", "queue_cancelled" => [include("id" => id, "outcome" => "succeeded")])
    expect(history(own)).to eq([[id, "succeeded", nil, run_id]])
  end

  it "ends a project's item pinned to the workspace and leaves the others" do
    pinned = add(app, target: name)
    other = add(app)

    expect(prune["next_actions"]).to eq([Workspace::NextAction.build("work-queue rm", pinned, "--project", "app")])

    prune(force: true)

    expect(app.snapshot["items"].map { |item| item["id"] }).to eq([other])
    expect(history(app)).to eq([[pinned, "cancelled", "workspace_gone", nil]])
  end

  context "with a start under way" do
    let(:claimant_alive) { [true] }

    it "skips with force too, and changes nothing" do
      claim(own, add(own))
      before = own.snapshot

      expect(prune(force: true)).to include("outcome" => "skipped_queued", "error" => "item_starting")
      expect(own.snapshot).to eq(before)
    end
  end

  it "skips over its own queue file that can't be read, and only warns over a project's" do
    File.write(app.path, "{not json")
    expect(prune).to include("outcome" => "removed")
    expect(out.string).to match(/^  #{Regexp.escape(name)}: Warning: Could not end the items of #{Regexp.escape(name)} in the queue of project app/)

    File.write(own.path, "{not json")
    expect(prune).to include("outcome" => "skipped_queued", "message" => include(own.path))
    expect(prune(force: true)).to include("outcome" => "removed")
    expect(File.read(own.path)).to eq("{not json")
  end
end
