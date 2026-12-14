require "tmpdir"
require "json"

RSpec.describe Workspace::WorkQueueStore, "events" do
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "work-queue.json") }
  let(:history) { Workspace::WorkQueueHistory.new(path: File.join(dir, "history.jsonl")) }
  # Keeps what {Workspace::EventLog#record} is given, with the queue file's revision at that moment.
  let(:event_log_class) do
    Class.new do
      attr_reader :events, :revisions

      def initialize(path)
        @path = path
        @events = []
        @revisions = []
      end

      def record(type:, project:, data: {})
        @events << [type, project, data]
        @revisions << JSON.parse(File.read(@path))["revision"]
        true
      end

      def types = @events.map(&:first)
    end
  end
  let(:event_log) { event_log_class.new(path) }
  let(:store) { described_class.new(path: path, history: history, workspace: "api-w", event_log: event_log) }

  after { FileUtils.remove_entry(dir) }

  def add(spec = {"workflow" => "rpiv", "prompt" => "fix  the\nbug"})
    store.add(kind: "workflow", spec: spec)[1]["id"]
  end

  def claimed(_id)
    claim = nil
    store.transaction { |q| claim = q.claim_next(claimed_by: {"pid" => 1})["claim"] }
    claim
  end

  def active(id, run_id = "run-1")
    claim = claimed(id)
    store.transaction { |q| q.record_run(id, claim: claim, run_id: run_id) }
  end

  it "records work_queue_item_started once a claimed item's run is recorded, with what it runs" do
    id = add
    claim = claimed(id)
    expect(event_log.events).to be_empty

    store.transaction { |q| q.record_run(id, claim: claim, run_id: "run-1") }
    store.transaction { |q| q.record_run(id, claim: claim, run_id: "run-1") }

    expect(event_log.events).to eq([["work_queue_item_started", "api-w",
      {"id" => id, "kind" => "workflow", "what" => "rpiv fix the bug", "run_id" => "run-1", "workspace" => "api-w"}]])
  end

  it "cuts what a started item runs to EVENT_WHAT_LENGTH characters, control characters made spaces" do
    id = add("workflow" => "rpiv", "prompt" => "a\e[31m#{"x" * 200}")
    active(id)

    what = event_log.events.last.last["what"]
    expect(what.length).to eq(described_class::EVENT_WHAT_LENGTH)
    expect(what).to start_with("rpiv a [31mxxx")
  end

  it "records work_queue_item_started for a starting item adopted after its holder died" do
    id = add
    claimed(id)
    store.transaction { |q| q.adopt(id, run_id: "found") }

    expect(event_log.events.map { |type, _, data| [type, data["run_id"]] }).to eq([["work_queue_item_started", "found"]])
  end

  it "records work_queue_item_held once per hold, not for an item already held or not active" do
    id = add
    active(id)
    event_log.events.clear
    store.transaction { |q| q.hold(id, reason: "gate") }
    store.transaction { |q| q.hold(id, reason: "gate") }
    store.transaction { |q| q.hold("nope", reason: "gate") }

    expect(event_log.events).to eq([["work_queue_item_held", "api-w", {"id" => id, "reason" => "gate", "workspace" => "api-w"}]])
  end

  it "puts a hold's detail on work_queue_item_held, and records nothing for a refresh" do
    id = add
    active(id)
    event_log.events.clear
    store.transaction { |q| q.hold(id, reason: "gate", detail: {"step" => "b"}) }
    store.transaction { |q| q.refresh_detail(id, {"step" => "c"}) }

    expect(event_log.events).to eq([["work_queue_item_held", "api-w", {"id" => id, "reason" => "gate", "detail" => {"step" => "b"}, "workspace" => "api-w"}]])
  end

  it "records work_queue_item_finished with its outcome and run, once" do
    id = add
    active(id)
    event_log.events.clear
    store.transaction { |q| q.finish(id, outcome: "failed", reason: "failed") }
    store.transaction { |q| q.finish(id, outcome: "failed", reason: "failed") }

    expect(event_log.events).to eq([["work_queue_item_finished", "api-w",
      {"id" => id, "outcome" => "failed", "reason" => "failed", "run_id" => "run-1", "workspace" => "api-w"}]])
  end

  it "records nothing for a finish whose claim no longer matches" do
    id = add
    claimed(id)
    store.transaction { |q| q.finish(id, outcome: "launch_failed", claim: "other") }

    expect(event_log.events).to be_empty
  end

  it "records work_queue_paused with the current item when the queue pauses, and not again while it stays paused" do
    id = add
    active(id)
    event_log.events.clear
    store.pause("failed_check")
    store.pause("launch_failed")

    expect(event_log.events).to eq([["work_queue_paused", "api-w", {"reason" => "failed_check", "id" => id, "workspace" => "api-w"}]])
  end

  it "records work_queue_resumed only for a queue that was paused" do
    store.resume
    store.pause("interrupted")
    store.resume
    store.resume

    expect(event_log.types).to eq(%w[work_queue_paused work_queue_resumed])
    expect(event_log.events.first.last).to eq("reason" => "interrupted", "id" => nil, "workspace" => "api-w")
  end

  it "records nothing for a transaction whose block raises" do
    id = add
    active(id)
    event_log.events.clear

    expect { store.transaction { |q| q.finish(id, outcome: "succeeded") && raise("boom") } }.to raise_error("boom")
    expect(event_log.events).to be_empty
    expect(store.find(id)["state"]).to eq("active")
  end

  it "records the events after the queue file is written, in the order of the transitions" do
    id = add
    claimed(id)
    store.transaction do |q|
      q.adopt(id, run_id: "r")
      q.finish(id, outcome: "succeeded")
      q.pause("x")
    end

    expect(event_log.types).to eq(%w[work_queue_item_started work_queue_item_finished work_queue_paused])
    expect(event_log.revisions).to eq([store.snapshot["revision"]] * 3)
  end

  it "records nothing without an event log" do
    plain = described_class.new(path: path, history: history)
    plain.pause("x")

    expect(plain.snapshot["paused"]).to include("reason" => "x")
  end

  it "carries a project identity, not a workspace one, for a project queue's events and history" do
    project_path = File.join(dir, "project-queue.json")
    project_log = event_log_class.new(project_path)
    project_store = described_class.new(path: project_path,
      history: Workspace::WorkQueueHistory.new(path: File.join(dir, "project-history.jsonl")),
      workspace: "api", project: "api", event_log: project_log)

    id = project_store.add(kind: "workflow", spec: {"workflow" => "rpiv"})[1]["id"]
    project_store.transaction { |q| q.finish(id, outcome: "succeeded") }

    type, project, data = project_log.events.last
    expect(type).to eq("work_queue_item_finished")
    expect(project).to eq("api")
    expect(data).not_to have_key("workspace")
    expect(data).to include("project" => "api", "id" => id, "outcome" => "succeeded")
    expect(project_store.history.entries.first).to include("id" => id, "project" => "api")
  end

  it "records work_queue_paused with detail and a null id for a pause with no current item, and without detail otherwise" do
    store.pause("queue_limit_reached", detail: {"reached" => true})
    store.resume
    store.pause("failed")
    expect(event_log.events.select { |e| e[0] == "work_queue_paused" }.map { |e| e[2] }).to eq([
      {"reason" => "queue_limit_reached", "id" => nil, "detail" => {"reached" => true}, "workspace" => "api-w"},
      {"reason" => "failed", "id" => nil, "workspace" => "api-w"}
    ])
  end

  it "records one work_queue_resumed when set_limits lifts a limit pause" do
    store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
    store.pause("queue_limit_reached")
    store.transaction { |q| q.set_limits(max_runs: 2, max_tokens: nil) }
    expect(event_log.types.count("work_queue_resumed")).to eq(1)
  end

  it "records one work_queue_resumed when turning the queue on lifts a limit pause" do
    store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
    store.pause("queue_limit_reached")
    store.set_enabled(true)
    expect(event_log.types.count("work_queue_resumed")).to eq(1)
  end

  it "records no event for record_checkout or requeue" do
    id = store.add(kind: "workflow", spec: {"workflow" => "rpiv"}, worktree: true)[1]["id"]
    claim = claimed(id)
    store.transaction { |q| q.record_checkout(id, claim: claim, checkout: {"branch" => "b"}) }
    store.transaction { |q| q.requeue(id) }
    expect(event_log.events).to be_empty
  end
end

RSpec.describe Workspace::WorkQueueStore::Transaction, "#finish_all" do
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "work-queue.json") }
  let(:history) { Workspace::WorkQueueHistory.new(path: File.join(dir, "history.jsonl")) }
  let(:events) { [] }
  let(:event_log) { double("event_log").tap { |log| allow(log).to receive(:record) { |**args| events << [args[:type], args[:data]] } } }
  let(:store) { Workspace::WorkQueueStore.new(path: path, history: history, workspace: "gone-w", event_log: event_log) }

  after { FileUtils.remove_entry(dir) }

  def item(id, state, extra = {})
    {"id" => id, "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "state" => state, "result" => {}}.merge(extra)
  end

  def write_queue(items, paused: nil)
    File.write(path, JSON.generate({"revision" => 3, "paused" => paused, "items" => items}))
  end

  it "finishes queued, starting, active and held items, writes one history entry and one event each" do
    write_queue([item("h1", "held"), item("a1", "active"), item("s1", "starting", "claim" => "c", "claimed_at" => "t", "claimed_by" => {"pid" => 1}),
      item("q1", "queued"), item("q2", "queued")])

    entries = store.transaction { |q| q.finish_all(outcome: "cancelled", reason: "workspace_gone") }

    expect(entries.map { |e| e["id"] }).to eq(%w[h1 a1 s1 q1 q2])
    expect(store.snapshot["items"]).to eq([])
    expect(history.entries.map { |e| [e["id"], e["outcome"], e["reason"]] })
      .to match_array(%w[h1 a1 s1 q1 q2].map { |id| [id, "cancelled", "workspace_gone"] })
    finished = events.filter_map { |type, data| data if type == "work_queue_item_finished" }
    expect(finished.map { |data| data["id"] }).to eq(%w[h1 a1 s1 q1 q2])
    expect(finished.map { |data| data["outcome"] }.uniq).to eq(["cancelled"])
  end

  it "lifts the pause in the same transaction, with the finished events before the resumed one" do
    write_queue([item("q1", "queued")], paused: {"reason" => "failed_work_on_branch", "at" => "2026-01-01T00:00:00.000Z"})
    seen = nil
    allow(event_log).to receive(:record) { |**args|
      events << [args[:type], args[:data]]
      seen ||= JSON.parse(File.read(path))["paused"]
    }

    store.transaction { |q| q.finish_all(outcome: "cancelled", reason: "workspace_gone") }

    expect(store.snapshot["paused"]).to be_nil
    expect(seen).to be_nil
    expect(events.map(&:first)).to eq(%w[work_queue_item_finished work_queue_resumed])
  end

  it "returns no entries and writes nothing for an empty, unpaused queue" do
    write_queue([])

    entries = store.transaction { |q| q.finish_all(outcome: "cancelled", reason: "workspace_gone") }

    expect(entries).to eq([])
    expect(JSON.parse(File.read(path))["revision"]).to eq(3)
    expect(events).to be_empty
  end
end
