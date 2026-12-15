require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::DigestReads do
  let(:dir) { Dir.mktmpdir("ws-digest-reads") }
  let(:config) do
    state = dir
    Class.new(Workspace::Config) { define_method(:state_dir) { state } }.new
  end
  let(:run_store) { Workspace::WorkflowRunStore.new(dir: File.join(dir, "runs"), archive_dir: File.join(dir, "archive")) }
  let(:inbox_factory) { ->(path:, scope:) { Workspace::InboxStore.new(path: path, scope: scope, error_output: StringIO.new) } }
  let(:ask_factory) { ->(path) { Workspace::AskStore.new(path: path, error_output: StringIO.new) } }
  let(:queue_factory) do
    ->(workspace) do
      Workspace::WorkQueueStore.new(path: config.work_queue_path(workspace), workspace: workspace,
        history: Workspace::WorkQueueHistory.new(path: config.work_queue_history_path(workspace)))
    end
  end
  let(:replies) { {"api" => {"workspace" => "api", "panes" => [{"pane_id" => "%1", "state" => "waiting", "waiting_reason" => "permission"}]}} }
  let(:snapshot_client) do
    table = replies
    Class.new do
      define_method(:fetch) do |name, timeout: nil|
        reply = table.fetch(name)
        raise reply if reply.is_a?(Exception)
        reply
      end
    end.new
  end
  let(:pane_workspaces) { -> { ["api"] } }
  let(:client) { snapshot_client }

  subject(:reads) do
    described_class.new(config: config, run_store: run_store, inbox_store_factory: inbox_factory, ask_store_factory: ask_factory,
      queue_store_factory: queue_factory, snapshot_client: client, pane_workspaces: pane_workspaces)
  end

  after { FileUtils.remove_entry(dir) }

  def make_run(workspace: "api", state: "running", step: "fix", gate: nil, reason: nil, paused: nil, parked: nil)
    steps = {step => {"attempts" => []}}
    steps[step]["gate"] = {"state" => gate} if gate
    run = {"workspace" => workspace, "workflow" => "w", "state" => state, "current" => step, "steps" => steps,
           "definition" => {"steps" => [{"id" => step}]}}
    run["steps"][step]["reason"] = reason.is_a?(Hash) ? reason : {"code" => reason} if reason
    run["paused"] = paused if paused
    run["parked"] = parked if parked
    run_store.create(run)["id"]
  end

  def archive(id)
    FileUtils.mkdir_p(File.join(dir, "archive"))
    File.rename(File.join(dir, "runs", "#{id}.json"), File.join(dir, "archive", "#{id}.json"))
  end

  def inbox_add(path, **record)
    Workspace::InboxStore.new(path: path, scope: "x").add({"scope" => {}, "links" => {}}.merge(record.transform_keys(&:to_s)))
  end

  describe "#for_line run facts" do
    it "shapes a going run with its reason and gate" do
      id = make_run(reason: "failed_check", gate: "waiting")
      fact = reads.for_line({"type" => "workflow_changed", "data" => {"run_id" => id}})["run"]
      expect(fact).to include("id" => id, "workspace" => "api", "state" => "running", "step" => "fix", "reason" => "failed_check",
        "gate_waiting" => true, "terminal" => false)
    end

    it "shapes the reason's kind and since, and the pause" do
      id = make_run(reason: {"code" => "waiting_you", "since" => "2026-12-05T11:00:00Z", "details" => {"kind" => "review"}},
        paused: {"since" => "2026-12-05T11:30:00Z", "by" => "me"})
      fact = reads.for_line({"type" => "workflow_changed", "data" => {"run_id" => id}})["run"]
      expect(fact).to include("reason_kind" => "review", "reason_since" => "2026-12-05T11:00:00Z", "paused" => {"since" => "2026-12-05T11:30:00Z", "by" => "me"})
    end

    it "shapes a parked resume with its limit, and none for a run that is not parked" do
      id = make_run(reason: "failed_check")
      expect(reads.for_line({"type" => "workflow_changed", "data" => {"run_id" => id}})["run"]).to include("parked" => false, "parked_expires_at" => nil)
      parked = make_run(reason: "failed_check", parked: {"id" => "p1", "pane" => "%1", "expires_at" => "2026-12-05T12:00:00Z"})
      expect(reads.for_line({"type" => "workflow_changed", "data" => {"run_id" => parked}})["run"]).to include("parked" => true, "parked_expires_at" => "2026-12-05T12:00:00Z")
    end

    it "shapes no kind, since or pause for a run without them" do
      id = make_run(reason: "failed_check")
      fact = reads.for_line({"type" => "workflow_changed", "data" => {"run_id" => id}})["run"]
      expect(fact).to include("reason_kind" => nil, "reason_since" => nil, "paused" => nil)
    end

    it "marks a finished run terminal" do
      id = make_run(state: "completed")
      expect(reads.for_line({"type" => "workflow_changed", "run_id" => id})["run"]).to include("state" => "completed", "terminal" => true)
    end

    it "reads an unknown run as terminal" do
      expect(reads.for_line({"type" => "workflow_process_exited", "run_id" => "wr_gone"})["run"]).to eq("id" => "wr_gone", "terminal" => true)
    end
  end

  describe "#for_line asks" do
    it "lists the workspace's open asks only" do
      store = ask_factory.call(config.ask_state_path("api"))
      store.add(question: "Which one?", default: "a", pane: "%3")
      closed = store.add(question: "Old?", default: "b")
      store.withdraw(closed["id"]) if store.respond_to?(:withdraw)
      asks = reads.for_line({"type" => "ask_created", "data" => {"workspace" => "api"}})["asks"]
      expect(asks.map { |ask| ask["question"] }).to include("Which one?")
      expect(asks.first).to include("pane_id" => "%3")
      expect(asks.first["asked_at"]).to match(/\A\d{4}-\d\d-\d\dT/)
    end
  end

  describe "#for_line inbox" do
    it "reads a workspace scope's stored items with the run's going state" do
      going = make_run
      ended = make_run(state: "completed")
      path = config.inbox_path("workspace", "api")
      inbox_add(path, type: "review_request", title: "Review", dedupe_key: "review:a", links: {"run_id" => going})
      inbox_add(path, type: "review_request", title: "Old", dedupe_key: "review:b", links: {"run_id" => ended})
      inbox_add(path, type: "alert", title: "Alert", dedupe_key: "a1")
      line = {"type" => "inbox_changed", "project" => "api", "data" => {"scope" => "workspace", "scope_key" => "api"}}
      fact = reads.for_line(line)["inbox"]
      expect(fact).to include("scope" => "workspace:api", "workspace" => "api")
      by_key = fact["items"].to_h { |item| [item["dedupe_key"], item] }
      expect(by_key["review:a"]).to include("run_terminal" => false, "run_id" => going, "state" => "open")
      expect(by_key["review:b"]["run_terminal"]).to be true
      expect(by_key["a1"]["run_terminal"]).to be_nil
    end

    it "gives no fact for a scope it cannot place" do
      expect(reads.for_line({"type" => "inbox_changed", "data" => {"scope" => "workspace"}})).to eq({})
    end
  end

  describe "#for_line queue" do
    it "lists held items and whether the queue is paused" do
      store = queue_factory.call("api")
      store.transaction do |queue|
        _, item, = queue.add(kind: "workflow", spec: {"workflow" => "w"})
        queue.claim_next(claimed_by: {"pid" => 1, "started" => "x"})
        queue.adopt(item["id"], run_id: "wr_1")
        queue.hold(item["id"], reason: "gate")
        queue.pause("failed")
      end
      fact = reads.for_line({"type" => "work_queue_item_held", "data" => {"workspace" => "api"}})["queue"]
      expect(fact).to include("workspace" => "api", "paused" => true)
      expect(fact["held"]).to contain_exactly(include("reason" => "gate"))
    end

    it "reads an empty queue when none was written" do
      fact = reads.for_line({"type" => "work_queue_paused", "workspace" => "api"})["queue"]
      expect(fact).to eq("workspace" => "api", "paused" => false, "held" => [])
    end
  end

  describe "#for_line pane" do
    let(:line) { {"type" => "agent_state", "workspace" => "api", "pane_id" => "%1", "state" => "waiting"} }

    it "reads the pane's row from the daemon snapshot" do
      expect(reads.for_line(line)["pane"]).to eq("pane_id" => "%1", "workspace" => "api", "state" => "waiting", "waiting_reason" => "permission")
    end

    context "with many pane lines in one batch" do
      let(:fetches) { [] }
      let(:client) do
        log = fetches
        table = replies
        Class.new do
          define_method(:fetch) do |name, timeout: nil|
            log << name
            reply = table.fetch(name)
            raise reply if reply.is_a?(Exception)
            reply
          end
        end.new
      end

      it "asks each workspace's daemon once until the next batch" do
        reads.begin_batch
        5.times { reads.for_line(line) }
        expect(fetches).to eq(["api"])
        reads.begin_batch
        reads.for_line(line)
        expect(fetches).to eq(%w[api api])
      end

      it "does not ask again after a daemon failed to answer" do
        replies["api"] = Workspace::AgentSnapshotClient::Unavailable.new("none", reason: :no_daemon)
        reads.begin_batch
        3.times { expect(reads.for_line(line)).to eq({}) }
        expect(fetches.size).to eq(1)
      end
    end

    context "when the daemon is unavailable" do
      let(:replies) { {"api" => Workspace::AgentSnapshotClient::Unavailable.new("none", reason: :no_daemon)} }

      it "leaves the pane fact out" do
        expect(reads.for_line(line)).to eq({})
      end
    end

    context "without a snapshot client" do
      let(:client) { nil }

      it "leaves the pane fact out" do
        expect(reads.for_line(line)).to eq({})
      end
    end
  end

  it "gives nothing for a line it does not re-read" do
    expect(reads.for_line({"type" => "lock_wait_started"})).to eq({})
  end

  describe "#full" do
    it "reads going runs, asks, every inbox scope, queues and panes" do
      going = make_run(reason: "pane_gone")
      archive(make_run(state: "completed"))
      ask_factory.call(config.ask_state_path("api")).add(question: "Q?", default: "d")
      inbox_add(config.inbox_path("workspace", "api"), type: "alert", title: "A", dedupe_key: "k")
      FileUtils.mkdir_p(File.dirname(config.inbox_path("workspace", "empty")))
      File.write(config.inbox_path("workspace", "empty"), "[]")
      inbox_add(config.inbox_path("global"), type: "note", title: "N")
      queue_factory.call("api").transaction { |queue| queue.pause("stop") }

      facts = reads.full

      expect(facts["runs"].map { |run| run["id"] }).to eq([going])
      expect(facts["asks"]).to contain_exactly(include("question" => "Q?", "workspace" => "api"))
      expect(facts["inbox"].map { |scope| scope["scope"] }).to contain_exactly("workspace:api", "workspace:empty", "global")
      expect(facts["inbox"].find { |scope| scope["scope"] == "workspace:empty" }["items"]).to eq([])
      expect(facts["queues"]).to contain_exactly(include("workspace" => "api", "paused" => true))
      expect(facts["panes"]).to eq([{"pane_id" => "%1", "workspace" => "api", "state" => "waiting", "waiting_reason" => "permission"}])
    end

    context "when a daemon is unavailable" do
      let(:replies) { {"api" => Workspace::AgentSnapshotClient::Unavailable.new("none", reason: :timeout)} }

      it "leaves panes out and keeps the rest" do
        facts = reads.full
        expect(facts).not_to have_key("panes")
        expect(facts.keys).to include("runs", "asks", "inbox", "queues")
      end
    end

    context "without a snapshot client" do
      let(:client) { nil }

      it "leaves panes out" do
        expect(reads.full).not_to have_key("panes")
      end
    end

    it "is accepted by the fold" do
      make_run(reason: "failed_check")
      state = {"revision" => 0, "events_cursor" => nil, "situations" => {}}
      changes = Workspace::DigestFold.new.reconcile(state, reads.full, now: Time.utc(2026, 12, 5, 12))
      expect(changes.map { |change| change[:situation]["class"] }).to eq(%w[stuck])
    end
  end
end
