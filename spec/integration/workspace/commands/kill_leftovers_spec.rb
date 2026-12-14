require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::Commands::Kill, "clearing a killed workspace's inbox and questions" do
  let(:tmpdir) { Dir.mktmpdir("kill-leftovers") }
  let(:name) { "app.worktree-fix" }
  let(:config_path) { File.join(tmpdir, "workspace.#{name}.yml") }
  let(:inbox_for) { ->(ws) { Workspace::InboxStore.new(path: File.join(tmpdir, "inbox-#{ws}.json"), scope: "workspace:#{ws}", error_output: StringIO.new) } }
  let(:ask_store_for) { ->(ws) { Workspace::AskStore.new(path: File.join(tmpdir, "asks-#{ws}.json"), error_output: StringIO.new) } }
  let(:leftovers) { Workspace::WorkspaceLeftovers.new(inbox_for: inbox_for, ask_store_for: ask_store_for) }
  let(:project_config) { double("project_config", remove: nil, config_path_for: config_path) }
  let(:git) { double("git", worktree_exists?: true, unsaved_work: nil, remove_worktree: nil) }
  let(:out) { StringIO.new }

  subject(:command) do
    described_class.new(git: git, project_config: project_config, project_settings: double("settings", remove: nil),
      stop_command: double("stop", call: []), project_detector: double("detector"), leftovers: leftovers,
      output: out, input: StringIO.new)
  end

  before { File.write(config_path, YAML.dump("root" => "/path/to/worktree")) }

  after { FileUtils.remove_entry(tmpdir) }

  it "leaves the workspace's inbox and questions with nothing open, and the others' untouched" do
    scope = {"kind" => "workspace", "key" => name, "name" => name}
    inbox_for.call(name).add({"type" => "note", "title" => "look", "scope" => scope})
    inbox_for.call(name).add({"type" => "todo", "title" => "fix", "scope" => scope})
    ask_store_for.call(name).add(question: "which?", default: "a")
    inbox_for.call("other").add({"type" => "note", "title" => "keep", "scope" => {"kind" => "workspace", "key" => "other", "name" => "other"}})
    ask_store_for.call("other").add(question: "still open?", default: "b")

    command.call(name, confirm: false)

    expect(inbox_for.call(name).list.map { |r| r["state"] }).to all(eq("done"))
    expect(ask_store_for.call(name).list(open_only: true)).to be_empty
    expect(command.leftovers_result).to include(inbox: 2, asks: 1, warnings: [])
    expect(out.string).to include("Closed 2 inbox items and 1 question.")
    expect(inbox_for.call("other").list.map { |r| r["state"] }).to eq(["open"])
    expect(ask_store_for.call("other").list(open_only: true).size).to eq(1)
  end

  it "is reached by finish, which hands the kill workspace_killed" do
    finish_git = double("finish_git", worktree_exists?: true, changed_files_count: 0, worktree_branch: "fix",
      upstream_branch: "origin/fix", commits_ahead_of_upstream: 0, merged_into_base?: false, unsaved_work: nil, remove_worktree: nil)
    finish = Workspace::Commands::Finish.new(git: finish_git, project_config: project_config, kill_command: command,
      project_detector: double("detector"), output: out, error_output: StringIO.new, input: StringIO.new)
    item = inbox_for.call(name).add({"type" => "note", "title" => "look", "scope" => {"kind" => "workspace", "key" => name, "name" => name}})

    finish.call(name, force: true, working_dir: tmpdir)

    expect(inbox_for.call(name).list.find { |r| r["id"] == item["id"] }).to include("state" => "done", "done_reason" => "workspace_killed")
  end
end

RSpec.describe Workspace::Commands::Kill, "ending a killed workspace's work queue items" do
  let(:tmpdir) { Dir.mktmpdir("kill-queue") }
  let(:name) { "app.worktree-fix" }
  let(:config_path) { File.join(tmpdir, "workspace.#{name}.yml") }
  let(:run_store) { Workspace::WorkflowRunStore.new(dir: File.join(tmpdir, "runs"), archive_dir: File.join(tmpdir, "archive"), id_generator: -> { run_ids.next }) }
  let(:run_ids) { %w[wr_1 wr_2 wr_3].each }
  let(:own) { queue(name, workspace: name) }
  let(:app) { queue("project-app", project: "app") }
  let(:claimant_alive) { [false] }
  let(:leftovers) do
    reconcile = Workspace::WorkQueueReconcile.new(run_store: run_store, lock_holder: double("lock_holder", holder_alive?: claimant_alive.first), status: double("status"))
    Workspace::WorkspaceLeftovers.new(
      inbox_for: ->(ws) { Workspace::InboxStore.new(path: File.join(tmpdir, "inbox-#{ws}.json"), scope: "workspace:#{ws}", error_output: StringIO.new) },
      ask_store_for: ->(ws) { Workspace::AskStore.new(path: File.join(tmpdir, "asks-#{ws}.json"), error_output: StringIO.new) },
      queue_store_for: ->(_ws) { own }, project_queues: -> { {"app" => app} }, reconcile: reconcile, run_store: run_store
    )
  end
  # Ends the runs of the killed workspace, as the engine does.
  let(:workflow_runs) do
    double("workflow_runs").tap do |engine|
      allow(engine).to receive(:workspace_killed) do |workspace, **|
        ids = run_store.going.select { |run| run.workspace == workspace }.map(&:id)
        ids.each { |id| edit_run(run_store, id) { |run| run["state"] = "cancelled" } }
        {"cancelled" => ids, "failed" => []}
      end
    end
  end
  let(:git) { double("git", worktree_exists?: true, unsaved_work: nil, remove_worktree: nil) }
  let(:out) { StringIO.new }
  let(:input) { StringIO.new }

  subject(:command) do
    described_class.new(git: git, project_config: double("project_config", remove: nil, config_path_for: config_path), project_settings: double("settings", remove: nil),
      stop_command: double("stop", call: []), project_detector: double("detector"), workflow_runs: workflow_runs, leftovers: leftovers, output: out, input: input)
  end

  before { File.write(config_path, YAML.dump("root" => "/path/to/worktree")) }

  after { FileUtils.remove_entry(tmpdir) }

  def queue(file, **owner)
    Workspace::WorkQueueStore.new(path: File.join(tmpdir, "queue-#{file}.json"), history: Workspace::WorkQueueHistory.new(path: File.join(tmpdir, "history-#{file}.jsonl")), **owner)
  end

  def add(store, workflow = "rpiv", **options) = store.add(kind: "workflow", spec: {"workflow" => workflow}, **options)[1]["id"]

  def claim(store, id)
    store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => "t0"}, where: ->(item) { item["id"] == id })["claim"] }
  end

  # Adds an item whose run was started in +workspace+, and gives its id and the run's.
  def start(store, workspace:, state: "running", **options)
    id = add(store, **options)
    token = claim(store, id)
    run_id = run_store.create("state" => state, "workspace" => workspace, "current" => "build", "definition" => {"steps" => [{"id" => "build", "title" => "Build"}]},
      "steps" => {"build" => {"state" => "running", "attempts" => []}})["id"]
    store.transaction { |queue| queue.record_run(id, claim: token, run_id: run_id) }
    [id, run_id]
  end

  def history(store) = store.history.entries.map { |entry| [entry["id"], entry["outcome"], entry["reason"], entry.dig("result", "run_id")] }

  def refusal(**options)
    command.call(name, **options)
    nil
  rescue Workspace::Error => e
    e
  end

  it "refuses over queued items and names them, then writes them to history with force, one on hold too" do
    ids = [add(own), add(own, "bugfix")]
    own.put_on_hold(ids.last)
    before = own.snapshot
    error = refusal(confirm: false)

    expect(error.code).to eq("queued_work")
    expect(error.message).to include(*ids)
    expect(own.snapshot).to eq(before)
    expect(git).not_to have_received(:remove_worktree)

    command.call(name, force: true)

    expect(own.snapshot["items"]).to eq([])
    expect(history(own)).to eq(ids.map { |id| [id, "cancelled", "workspace_gone", nil] })
    expect(out.string).to include("Ended work queue item #{ids[0]} (rpiv) as cancelled.\nEnded work queue item #{ids[1]} (bugfix) as cancelled.\n")
  end

  it "does not refuse over an item whose run goes in the workspace itself, and records it as cancelled" do
    id, run_id = start(own, workspace: name)

    command.call(name, confirm: false)

    expect(history(own)).to eq([[id, "cancelled", "workspace_gone", run_id]])
    expect(run_store.run(run_id).state).to eq("cancelled")
  end

  it "refuses over an item whose run goes in its own worktree, and with force skips it and leaves the run going" do
    id, run_id = start(own, workspace: "app.worktree-own")
    error = refusal(confirm: false)

    expect(error.code).to eq("queued_work")
    expect(error.message).to include("its run #{run_id} is going in 'app.worktree-own'")

    command.call(name, force: true)

    expect(history(own)).to eq([[id, "skipped", "workspace_gone", run_id]])
    expect(run_store.run(run_id).state).to eq("running")
    expect(out.string).to include("Run #{run_id} of work queue item #{id} is still going in 'app.worktree-own'")
    expect(described_class.queue_row(command.leftovers_result[:queue])).to include(next_actions: [Workspace::NextAction.build("workflow cancel", run_id)])
  end

  it "records an item whose run completed unread as succeeded, without force" do
    id, run_id = start(own, workspace: "app.worktree-own", state: "completed")

    command.call(name, confirm: false)

    expect(history(own)).to eq([[id, "succeeded", nil, run_id]])
  end

  it "ends a project's item pinned to the workspace, so that its follower reads need_failed, and leaves the others" do
    pinned = add(app, target: name)
    follower = add(app, needs: [{"item" => pinned, "until" => "completed"}])
    other = add(app, target: "app.worktree-other")

    expect(refusal(confirm: false).details["next_actions"]).to eq([Workspace::NextAction.build("work-queue rm", pinned, "--project", "app")])

    command.call(name, force: true)

    items = app.snapshot["items"]
    expect(items.map { |item| item["id"] }).to eq([follower, other])
    expect(history(app)).to eq([[pinned, "cancelled", "workspace_gone", nil]])
    needs = Workspace::WorkQueueNeeds.new(items: items, finished: -> { app.history.entries })
    expect(needs.verdict(items.first).state).to eq("need_failed")
  end

  context "with a start under way" do
    let(:claimant_alive) { [true] }

    it "refuses with force too, and changes nothing" do
      id = add(own)
      claim(own, id)
      before = own.snapshot
      error = refusal(force: true)

      expect(error.code).to eq("item_starting")
      expect(error.details["id"]).to eq(id)
      expect(own.snapshot).to eq(before)
      expect(git).not_to have_received(:remove_worktree)
    end
  end

  it "refuses over its own queue file that can't be read, and with force goes on and names the file" do
    File.write(own.path, "{not json")

    expect(refusal(confirm: false)).to have_attributes(code: "queued_work", message: include(own.path))

    expect(command.call(name, force: true)).to eq(name)
    expect(out.string.lines.grep(/#{Regexp.escape(own.path)}/)).to match([/\AWarning: Could not end the items of #{Regexp.escape(name)}/])
    expect(File.read(own.path)).to eq("{not json")
  end

  it "goes on over a project's queue file that can't be read, naming the file" do
    File.write(app.path, "{not json")

    expect(command.call(name, confirm: false)).to eq(name)
    expect(out.string.lines.grep(/#{Regexp.escape(app.path)}/)).to match([/\AWarning: Could not end the items of #{Regexp.escape(name)} in the queue of project app/])
  end

  # `finish` over this kill, its git saying the branch is clean and pushed.
  def finish(**options)
    allow(git).to receive_messages(changed_files_count: 0, worktree_branch: "fix", upstream_branch: "origin/fix", commits_ahead_of_upstream: 0, merged_into_base?: false)
    Workspace::Commands::Finish.new(git: git, project_config: double("project_config", config_path_for: config_path), kill_command: command, project_detector: double("detector"),
      output: out, error_output: StringIO.new).call(name, **options)
  end

  it "is refused by finish over a run in an item's own worktree, which finish --force skips and names" do
    id, run_id = start(own, workspace: "app.worktree-own")

    expect { finish }.to raise_error(Workspace::Error, /its run #{run_id} is going in 'app.worktree-own'/)

    finish(force: true, json: true)

    expect(history(own)).to eq([[id, "skipped", "workspace_gone", run_id]])
    expect(run_store.run(run_id).state).to eq("running")
    expect(JSON.parse(out.string)).to include("ok" => true, "queue_cancelled" => [include("id" => id, "outcome" => "skipped")],
      "next_actions" => [include("action" => "workflow cancel", "args" => [run_id])])
  end

  it "lets finish go ahead over an item whose run goes in the workspace itself" do
    id, run_id = start(own, workspace: name)

    finish

    expect(history(own)).to eq([[id, "cancelled", "workspace_gone", run_id]])
  end

  it "ends and names an item added while git removed the worktree" do
    late = nil
    allow(git).to receive(:remove_worktree) { late = add(own) }

    command.call(name, confirm: false)

    expect(history(own)).to eq([[late, "cancelled", "workspace_gone", nil]])
    expect(out.string).to include("Ended work queue item #{late} (rpiv) as cancelled.")
  end
end
