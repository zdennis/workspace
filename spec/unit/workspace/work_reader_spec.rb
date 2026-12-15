require "spec_helper"

RSpec.describe Workspace::WorkReader do
  let(:tmux) { {"socket" => {"kind" => "name", "value" => "default"}, "session" => "alpha"} }
  let(:run_rows) { [] }
  let(:status) { instance_double(Workspace::WorkflowStatus) }
  let(:goal) { {"state" => "working", "waiting_on" => "agent", "step" => "T1", "next_event" => "turn_ended", "reason_code" => nil, "title" => "Ship it"} }
  let(:goal_reader) { instance_double(Workspace::GoalReader, read: goal) }
  let(:queue_items) { [] }
  let(:queue_store) { instance_double(Workspace::WorkQueueStore, snapshot: {"items" => queue_items}) }
  let(:definition) { {"id" => "wf", "steps" => [{"id" => "plan", "prompt" => "go"}, {"id" => "build", "prompt" => "go"}]} }
  let(:stored_runs) { [] }
  let(:run_store) { instance_double(Workspace::WorkflowRunStore, going: stored_runs) }
  let(:socket_block) { instance_double(Workspace::TmuxSocketBlock, for: tmux) }
  let(:project_of) { ->(_) { "proj" } }

  before do
    allow(status).to receive(:runs) { |workspace: nil, all: false| {"runs" => run_rows.select { |row| workspace.nil? || row["workspace"] == workspace }, "warnings" => []} }
  end

  def reader
    described_class.new(status: status, goal_reader_for: ->(_) { goal_reader }, queue_store_for: ->(_) { queue_store },
      run_store: run_store, socket_block: socket_block, project_of: project_of)
  end

  def run_row(id = "wr_1", workspace: "alpha")
    {"id" => id, "workflow" => "wf", "title" => "A run", "workspace" => workspace, "state" => "running", "created_at" => "2026-12-06T10:00:00Z",
     "pane" => "%5", "current" => {"step" => "plan", "attempt" => 1, "state" => "running", "flags" => []}}
  end

  def stored_run(id = "wr_1", workspace: "alpha")
    Workspace::WorkflowRun.from_h("id" => id, "workspace" => workspace, "workflow" => "wf", "state" => "running", "definition" => definition,
      "created_at" => "2026-12-06T10:00:00Z", "current" => "plan", "steps" => {"plan" => {"state" => "running", "attempts" => []}})
  end

  def ids(result) = result.items.map { |item| item["id"] }

  it "gives a goal item with the run, its real marks, the tmux block and the project" do
    run_rows << run_row
    stored_runs << stored_run

    result = reader.items("alpha")
    item = result.items.first

    expect(item).to include("id" => "goal:alpha", "kind" => "goal", "project" => "proj", "state" => "running", "title" => "Ship it")
    expect(item["run"]).to include("id" => "wr_1", "dots" => "▶ ·", "loops" => {})
    expect(item["tmux"]).to eq(tmux.merge("pane" => "%5"))
    expect(result.skipped).to eq([])
  end

  it "passes the run rows it read to the goal reader" do
    run_rows << run_row
    allow(goal_reader).to receive(:read).and_return(goal)

    reader.items("alpha")

    expect(goal_reader).to have_received(:read).with(runs: [run_row])
  end

  it "reads a run's loop counts from the fail edges of its marked graph" do
    looping = {"id" => "wf", "steps" => [{"id" => "plan", "prompt" => "go"}, {"id" => "build", "prompt" => "go", "on_fail" => {"goto" => "plan"}}]}
    run_rows << run_row
    stored_runs << Workspace::WorkflowRun.from_h("id" => "wr_1", "workspace" => "alpha", "workflow" => "wf", "state" => "running", "definition" => looping,
      "created_at" => "2026-12-06T10:00:00Z", "current" => "plan", "loops" => {"build->plan" => 2}, "steps" => {"plan" => {"state" => "running", "attempts" => []}})

    expect(reader.items("alpha").items.first["run"]["loops"]).to eq("build->plan" => 2)
  end

  it "reads a route loop's count too" do
    routed = {"id" => "wf", "steps" => [{"id" => "plan", "prompt" => "go"}, {"id" => "build", "prompt" => "go", "on_fail_routes" => {"no_commit" => {"goto" => "plan", "max" => 2}}}]}
    run_rows << run_row
    stored_runs << Workspace::WorkflowRun.from_h("id" => "wr_1", "workspace" => "alpha", "workflow" => "wf", "state" => "running", "definition" => routed,
      "created_at" => "2026-12-06T10:00:00Z", "current" => "plan", "loops" => {"build->plan#no_commit" => 1}, "steps" => {"plan" => {"state" => "running", "attempts" => []}})

    expect(reader.items("alpha").items.first["run"]["loops"]).to eq("build->plan#no_commit" => 1)
  end

  it "gives no marks for a run with no stored definition" do
    run_rows << run_row
    stored_runs << Workspace::WorkflowRun.from_h("id" => "wr_1", "workspace" => "alpha", "state" => "running")

    expect(reader.items("alpha").items.first["run"]["dots"]).to be_nil
    expect(reader.items("alpha").items.first["run"]["loops"]).to eq({})
  end

  describe "with marks: false" do
    def unmarked
      described_class.new(status: status, goal_reader_for: ->(_) { goal_reader }, queue_store_for: ->(_) { queue_store },
        run_store: run_store, socket_block: socket_block, project_of: project_of, marks: false)
    end

    before do
      run_rows << run_row
      allow(run_store).to receive(:going).and_raise(Errno::EACCES)
    end

    it "does not read the going runs for one workspace and gives no dots or loops" do
      result = unmarked.items("alpha")

      expect(run_store).not_to have_received(:going)
      expect(result.items.first["run"]["dots"]).to be_nil
      expect(result.items.first["run"]["loops"]).to eq({})
      expect(result.skipped).to eq([])
    end

    it "does not read the going runs for many workspaces and gives no dots or loops" do
      results = unmarked.items_for(%w[alpha beta])

      expect(run_store).not_to have_received(:going)
      expect(results["alpha"].items.first["run"]["dots"]).to be_nil
      expect(results["alpha"].items.first["run"]["loops"]).to eq({})
      expect(results.values.flat_map(&:skipped)).to eq([])
    end
  end

  it "gives a goal item with no run, and queue items alone" do
    expect(ids(reader.items("alpha"))).to eq(["goal:alpha"])

    queue_items << {"id" => "q1", "state" => "queued", "kind" => "go", "spec" => {"text" => "do it"}, "added_at" => "2026-12-06T09:00:00Z"}
    allow(goal_reader).to receive(:read).and_return(goal.merge("state" => "none"))

    expect(ids(reader.items("alpha"))).to include("queue:alpha:q1")
  end

  describe "#project_items_for" do
    let(:project_store) { instance_double(Workspace::WorkQueueStore, peek: {"revision" => 4, "items" => [{"id" => "p1", "state" => "queued", "kind" => "go", "spec" => {"text" => "x"}, "added_at" => "2026-12-06T09:00:00Z"}]}) }

    def project_reader(stores)
      described_class.new(status: status, goal_reader_for: ->(_) { goal_reader }, queue_store_for: ->(_) { queue_store },
        run_store: run_store, socket_block: socket_block, project_queue_names: -> { stores.keys }, project_queue_store_for: ->(name) { stores.fetch(name) })
    end

    it "reads each project's queue without a lock and gives position and revision" do
      results = project_reader("proj" => project_store).project_items_for
      expect(ids(results["proj"])).to eq(["queue:@proj:p1"])
      expect(results["proj"].items.first).to include("position" => 1, "queue_revision" => 4, "workspace" => nil)
      expect(results["proj"].skipped).to eq([])
    end

    it "skips a project whose queue cannot be read and names queue" do
      broken = instance_double(Workspace::WorkQueueStore)
      allow(broken).to receive(:peek).and_raise(Workspace::Error.new("bad", code: "state_corrupt"))
      results = project_reader("good" => project_store, "bad" => broken).project_items_for
      expect(results["bad"].skipped).to eq(["queue"])
      expect(ids(results["good"])).to eq(["queue:@good:p1"])
    end

    it "reads only the projects it is given" do
      expect(project_reader("a" => project_store, "b" => project_store).project_items_for(["b"]).keys).to eq(["b"])
    end

    it "judges a project item's needs from the project's history, as a workspace item's" do
      store = instance_double(Workspace::WorkQueueStore, peek: {"revision" => 2, "items" => [
        {"id" => "bb22", "state" => "queued", "kind" => "go", "spec" => {"text" => "x"}, "needs" => [{"item" => "aa11", "until" => "completed"}]}
      ]})
      history = instance_double(Workspace::WorkQueueHistory, entries: [{"id" => "aa11", "outcome" => "failed"}])
      asked = []
      reader = described_class.new(status: status, goal_reader_for: ->(_) { goal_reader }, queue_store_for: ->(_) { queue_store },
        run_store: run_store, socket_block: socket_block, project_queue_names: -> { ["proj"] }, project_queue_store_for: ->(_) { store },
        project_queue_history_for: ->(name) { (asked << name) && history })

      result = reader.project_items_for["proj"]

      expect(asked).to eq(["proj"])
      expect(history).to have_received(:entries).with(prune: false)
      expect(result.items.first["reason"]["code"]).to eq("need_failed")
      expect(result.items.first["blocked_by"]).not_to be_empty
      expect(result.skipped).to eq([])
    end

    it "names queue_history when a project's history can't be read" do
      store = instance_double(Workspace::WorkQueueStore, peek: {"revision" => 2, "items" => [
        {"id" => "bb22", "state" => "queued", "kind" => "go", "spec" => {"text" => "x"}, "needs" => [{"item" => "aa11", "until" => "completed"}]}
      ]})
      history = instance_double(Workspace::WorkQueueHistory)
      allow(history).to receive(:entries).and_raise(JSON::ParserError.new("bad"))
      reader = described_class.new(status: status, goal_reader_for: ->(_) { goal_reader }, queue_store_for: ->(_) { queue_store },
        run_store: run_store, socket_block: socket_block, project_queue_names: -> { ["proj"] }, project_queue_store_for: ->(_) { store },
        project_queue_history_for: ->(_) { history })

      result = reader.project_items_for["proj"]

      expect(result.skipped).to eq(["queue_history"])
      expect(result.items.first["reason"]["code"]).to eq("queued")
    end

    it "reads nothing when no project queues are wired" do
      expect(reader.project_items_for).to eq({})
    end
  end

  describe "queued items with needs" do
    let(:history) { instance_double(Workspace::WorkQueueHistory, entries: [{"id" => "aa11", "outcome" => "failed"}]) }
    let(:with_history) do
      described_class.new(status: status, goal_reader_for: ->(_) { goal_reader }, queue_store_for: ->(_) { queue_store },
        run_store: run_store, socket_block: socket_block, project_of: project_of, queue_history_for: ->(_) { history })
    end

    before do
      allow(goal_reader).to receive(:read).and_return(goal.merge("state" => "none"))
      queue_items << {"id" => "bb22", "state" => "queued", "kind" => "go", "spec" => {"text" => "x"}, "needs" => [{"item" => "aa11", "until" => "completed"}]}
    end

    def follower(result)
      result.items.find { |item| item["id"] == "queue:alpha:bb22" }
    end

    it "reads the history without pruning and judges the need" do
      result = with_history.items("alpha")

      expect(history).to have_received(:entries).with(prune: false)
      expect(follower(result)["reason"]["code"]).to eq("need_failed")
      expect(result.skipped).to eq([])
    end

    it "does not read the history when no queued item has needs" do
      queue_items.first.delete("needs")

      expect(follower(with_history.items("alpha"))["reason"]["code"]).to eq("queued")
      expect(history).not_to have_received(:entries)
    end

    it "lists the items and names queue_history when the history can't be read" do
      allow(history).to receive(:entries).and_raise(JSON::ParserError.new("bad"))

      result = with_history.items("alpha")

      expect(result.skipped).to eq(["queue_history"])
      expect(follower(result)["reason"]["code"]).to eq("queued")
      expect(follower(result)["blocked_by"]).to eq([])
    end
  end

  it "reads the going runs once for many workspaces and groups them by workspace" do
    run_rows.push(run_row("wr_1"), run_row("wr_2", workspace: "beta"))
    stored_runs.push(stored_run("wr_1"), stored_run("wr_2", workspace: "beta"))

    result = reader.items_for(%w[alpha beta gamma])

    expect(result.keys).to eq(%w[alpha beta gamma])
    expect(result["alpha"].items.first["run"]["id"]).to eq("wr_1")
    expect(result["beta"].items.first["run"]["id"]).to eq("wr_2")
    expect(result["gamma"].items.first["run"]).to be_nil
    expect(status).to have_received(:runs).once
    expect(run_store).to have_received(:going).once
  end

  describe "a queue item whose run is in a worktree workspace of its own" do
    let(:stores) { {"alpha" => [{"id" => "q1", "state" => "active", "kind" => "workflow", "spec" => {"workflow" => "wf"}, "result" => {"run_id" => "wr_2"}}]} }

    def reader
      described_class.new(status: status, goal_reader_for: ->(_) { goal_reader }, run_store: run_store, socket_block: socket_block, project_of: project_of,
        queue_store_for: ->(name) { instance_double(Workspace::WorkQueueStore, snapshot: {"items" => stores.fetch(name, [])}) })
    end

    before { run_rows << run_row("wr_2", workspace: "beta") }

    it "is shown once, as the run, when both workspaces are read" do
      shown = reader.items_for(%w[alpha beta]).values.flat_map(&:items)

      expect(shown.filter_map { |item| [item["id"], item["run"]["id"]] if item["run"] }).to eq([["goal:beta", "wr_2"]])
      expect(shown.map { |item| item["id"] }).not_to include("queue:alpha:q1")
    end

    it "is kept when the run's workspace is not read" do
      expect(ids(reader.items_for(%w[alpha])["alpha"])).to include("queue:alpha:q1")
      expect(ids(reader.items("alpha"))).to include("queue:alpha:q1")
    end
  end

  describe "a source that cannot be read" do
    let(:healthy) { %w[goal:alpha queue:alpha:q1] }

    before do
      run_rows << run_row
      stored_runs << stored_run
      queue_items << {"id" => "q1", "state" => "queued", "kind" => "go", "spec" => {"text" => "x"}}
    end

    it "skips the runs and names them" do
      allow(status).to receive(:runs).and_raise(Workspace::Error.new("runs broke"))

      result = reader.items("alpha")

      expect(ids(result)).to include(*healthy)
      expect(result.skipped).to eq(["runs"])
    end

    it "skips the run marks and names them" do
      allow(run_store).to receive(:going).and_raise(Errno::EACCES)

      result = reader.items("alpha")

      expect(ids(result)).to include(*healthy)
      expect(result.items.first["run"]["dots"]).to be_nil
      expect(result.skipped).to eq(["marks"])
    end

    it "skips the goal and names it" do
      allow(goal_reader).to receive(:read).and_raise(Workspace::Error.new("goal broke"))

      result = reader.items("alpha")

      expect(ids(result)).to eq(%w[run:wr_1 queue:alpha:q1])
      expect(result.skipped).to eq(["goal"])
    end

    it "skips the queue on a JSON error and names it" do
      allow(queue_store).to receive(:snapshot).and_raise(JSON::ParserError.new("bad"))

      result = reader.items("alpha")

      expect(ids(result)).to eq(["goal:alpha"])
      expect(result.skipped).to eq(["queue"])
    end

    it "skips the tmux block and names it" do
      allow(socket_block).to receive(:for).and_raise(Workspace::Error.new("no tmux"))

      result = reader.items("alpha")

      expect(ids(result)).to include(*healthy)
      expect(result.skipped).to eq(["tmux"])
    end

    it "skips the project and names it" do
      project_of_raising = ->(_) { raise Workspace::Error, "no project" }
      result = described_class.new(status: status, goal_reader_for: ->(_) { goal_reader }, queue_store_for: ->(_) { queue_store },
        run_store: run_store, socket_block: socket_block, project_of: project_of_raising).items("alpha")

      expect(ids(result)).to include(*healthy)
      expect(result.items.first["project"]).to be_nil
      expect(result.skipped).to eq(["project"])
    end

    it "names the runs once, whichever workspaces the batch reads" do
      allow(status).to receive(:runs).and_raise(Workspace::Error.new("runs broke"))

      expect(reader.items_for(%w[alpha beta]).values.map(&:skipped)).to eq([["runs"], ["runs"]])
    end
  end

  describe Workspace::WorkReader::NoDaemonMonitor do
    it "gives no panes and asks no daemon" do
      expect(described_class.new.snapshot).to eq("panes" => [])
    end
  end

  describe Workspace::WorkReader::DaemonMonitor do
    let(:client) { instance_double(Workspace::AgentSnapshotClient) }
    let(:monitor) { described_class.new(workspace: "alpha", client: client) }

    it "gives the daemon's snapshot" do
      allow(client).to receive(:fetch).and_return("panes" => [{"pane_id" => "%1"}])

      expect(monitor.snapshot).to eq("panes" => [{"pane_id" => "%1"}])
      expect(client).to have_received(:fetch).with("alpha", timeout: 0.25)
    end

    it "gives no panes when no daemon answers, for either reason" do
      %i[no_daemon timeout].each do |reason|
        allow(client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("x", reason: reason))

        expect(monitor.snapshot).to eq("panes" => [])
      end
    end

    it "lets the goal item through when the daemon is unavailable" do
      allow(client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("x", reason: :no_daemon))
      goal_reader = instance_double(Workspace::GoalReader)
      allow(goal_reader).to receive(:read) { {"state" => "none", "waiting_on" => "nothing", "step" => nil, "next_event" => nil, "reason_code" => nil, "title" => nil, "panes" => monitor.snapshot["panes"]} }
      result = Workspace::WorkReader.new(status: instance_double(Workspace::WorkflowStatus, runs: {"runs" => []}), goal_reader_for: ->(_) { goal_reader },
        queue_store_for: ->(_) { instance_double(Workspace::WorkQueueStore, snapshot: {"items" => []}) }, run_store: instance_double(Workspace::WorkflowRunStore, going: []),
        socket_block: instance_double(Workspace::TmuxSocketBlock, for: {}), project_of: ->(_) { "proj" }).items("alpha")

      expect(result.items.map { |item| item["id"] }).to eq(["goal:alpha"])
      expect(result.skipped).to eq([])
    end
  end
end
