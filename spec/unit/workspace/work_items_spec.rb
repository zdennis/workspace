require "spec_helper"

RSpec.describe Workspace::WorkItems do
  let(:clock) { -> { Time.utc(2026, 12, 6, 12, 0, 0) } }
  let(:needs_me) { Workspace::WorkflowNeedsMe.new(clock: clock) }
  let(:builder) { described_class.new(needs_me: needs_me) }
  let(:tmux) { {"socket" => {"kind" => "name", "value" => "default"}, "session" => "alpha"} }
  let(:gate_actions) do
    [{"action" => "workflow approve", "args" => ["wr_1", "--step", "plan", "--attempt", "1"], "needs" => []},
      {"action" => "workflow reject", "args" => ["wr_1"], "needs" => [{"name" => "note", "flag" => "--note"}]}]
  end

  def run(id, current: {}, state: "running", created: "2026-12-06T10:00:00Z")
    {"id" => id, "workflow" => "rpiv", "title" => "Title #{id}", "workspace" => "alpha", "state" => state,
     "created_at" => created, "pane" => "%5", "current" => {"step" => "plan", "attempt" => 1}.merge(current)}
  end

  def build(**inputs)
    builder.items(workspace: "alpha", project: "proj", tmux: tmux, **inputs)
  end

  describe "a run" do
    it "is needs_you when WorkflowNeedsMe lists it, with its actions as argv" do
      gate = {"code" => "waiting_you", "since" => "2026-12-06T11:00:00Z", "details" => {"kind" => "gate"}, "actions" => gate_actions}
      item = build(runs: [run("wr_1", current: {"reason" => gate})], dots: {"wr_1" => "ab"}, loops: {"wr_1" => {"verify->plan" => 2}}).first
      expect(item).to include("id" => "run:wr_1", "kind" => "run", "state" => "needs_you", "project" => "proj", "workspace" => "alpha", "title" => "Title wr_1")
      expect(item["reason"]).to include("code" => "waiting_you", "since" => "2026-12-06T11:00:00Z", "source" => "run")
      expect(item["run"]).to eq("id" => "wr_1", "workflow" => "rpiv", "node" => "plan", "attempt" => 1, "loops" => {"verify->plan" => 2}, "dots" => "ab")
      expect(item["tmux"]).to eq(tmux.merge("pane" => "%5"))
      expect(item["actions"].first).to eq("label" => "workflow approve", "argv" => %w[workspace workflow approve wr_1 --step plan --attempt 1], "needs" => [])
    end

    it "keeps needs apart from argv, with no placeholder in it" do
      gate = {"code" => "waiting_you", "since" => "2026-12-06T11:00:00Z", "details" => {"kind" => "gate"}, "actions" => gate_actions}
      reject = build(runs: [run("wr_1", current: {"reason" => gate})]).first["actions"].last
      expect(reject["argv"]).to eq(%w[workspace workflow reject wr_1])
      expect(reject["needs"]).to eq([{"name" => "note", "flag" => "--note"}])
    end

    it "is needs_you for a stuck step with no reason" do
      item = build(runs: [run("wr_1", current: {"stuck" => {"code" => "stalled", "since" => "2026-12-06T11:00:00Z", "actions" => []}})]).first
      expect(item).to include("state" => "needs_you")
      expect(item["reason"]["code"]).to eq("stalled")
    end

    it "is waiting for a short lock wait, with the holder in blocked_by" do
      lock = {"code" => "waiting_lock", "since" => "2026-12-06T11:59:00Z", "details" => {"resource" => "devenv", "holder" => {"run_id" => "wr_9"}}, "actions" => []}
      item = build(runs: [run("wr_1", current: {"reason" => lock})]).first
      expect(item["state"]).to eq("waiting")
      expect(item["blocked_by"]).to eq([{"kind" => "lock", "resource" => "devenv", "holder" => {"run_id" => "wr_9"}}])
    end

    it "is waiting while a retry backoff runs, and while background work runs" do
      %w[retry_backoff turn_ended_background].each do |code|
        item = build(runs: [run("wr_1", current: {"reason" => {"code" => code, "actions" => [], "details" => {}}})]).first
        expect(item["state"]).to eq("waiting"), code
      end
    end

    it "is running for a working step with no reason, waiting on its check while it checks" do
      expect(build(runs: [run("wr_1")]).first).to include("state" => "running")
      expect(build(runs: [run("wr_1", current: {"state" => "checking"})]).first).to include("state" => "waiting")
    end

    it "is done when the run is terminal, with no actions" do
      item = build(runs: [run("wr_1", state: "completed").merge("ended_at" => "2026-12-06T11:30:00Z")]).first
      expect(item).to include("state" => "done", "actions" => [])
      expect(item["reason"]).to include("code" => "completed", "since" => "2026-12-06T11:30:00Z")
    end
  end

  describe "a goal" do
    it "is one item with its newest going run, id goal:<workspace>" do
      runs = [run("wr_old", created: "2026-12-06T09:00:00Z"), run("wr_new", created: "2026-12-06T10:30:00Z")]
      items = build(runs: runs, goal: {"state" => "working", "title" => "Ship it"})
      expect(items.map { |i| [i["id"], i["kind"]] }).to eq([["goal:alpha", "goal"], ["run:wr_old", "run"]])
      expect(items.first["run"]["id"]).to eq("wr_new")
      expect(items.first["title"]).to eq("Ship it")
    end

    it "gives a second going run its own run item" do
      items = build(runs: [run("wr_1"), run("wr_2", created: "2026-12-06T11:00:00Z")], goal: {"state" => "working"})
      expect(items.size).to eq(2)
      expect(items.last).to include("id" => "run:wr_1", "kind" => "run", "state" => "running")
    end

    it "takes a goal with no run's reason.since from the goal's since" do
      item = build(goal: {"state" => "done", "since" => "2026-12-01T08:00:00Z"}).first
      expect(item["reason"]).to include("since" => "2026-12-01T08:00:00Z", "source" => "goal")
    end

    it "makes every run a run item with no goal" do
      expect(build(runs: [run("wr_1")]).map { |i| i["kind"] }).to eq(%w[run])
    end

    {
      ["stuck", "person"] => "needs_you",
      ["waiting", "person"] => "needs_you",
      ["waiting", "nothing"] => "waiting",
      ["waiting_lock", "lock"] => "waiting",
      ["working", "agent"] => "running",
      ["done", "nothing"] => "done",
      ["stopped", "person"] => "dormant",
      ["idle", "person"] => "dormant",
      ["none", "nothing"] => "dormant"
    }.each do |(goal_state, waiting_on), expected|
      it "maps #{goal_state} waiting on #{waiting_on} to #{expected}" do
        item = build(goal: {"state" => goal_state, "waiting_on" => waiting_on, "reason_code" => nil}).first
        expect(item).to include("id" => "goal:alpha", "kind" => "goal", "state" => expected, "run" => nil)
        expect(item["reason"]).to include("code" => goal_state, "source" => "goal")
        expect(item["tmux"]).to eq(tmux.merge("pane" => nil))
      end
    end

    it "uses the goal's reason code and offers its action" do
      action = {"action" => "launch", "args" => ["alpha"], "needs" => []}
      item = build(goal: {"state" => "stuck", "waiting_on" => "person", "reason_code" => "pane_gone", "action" => action}).first
      expect(item["reason"]["code"]).to eq("pane_gone")
      expect(item["actions"].map { |a| a["argv"] }).to eq([%w[workspace launch alpha]])
    end
  end

  describe "a queue item" do
    def queued(state, **extra)
      {"id" => "ab12", "kind" => "workflow", "spec" => {"workflow" => "rpiv", "ref" => "PROJ-1"}, "state" => state, "reason" => nil,
       "added_at" => "2026-12-06T08:00:00Z", "started_at" => nil, "result" => {"run_id" => nil}}.merge(extra)
    end

    {"queued" => "queued", "starting" => "running", "active" => "running", "held" => "needs_you"}.each do |from, to|
      it "maps #{from} to #{to}" do
        item = build(queue_items: [queued(from)]).first
        expect(item).to include("id" => "queue:alpha:ab12", "kind" => "queue", "state" => to, "title" => "rpiv PROJ-1")
        expect(item["reason"]).to include("code" => from, "since" => "2026-12-06T08:00:00Z", "source" => "queue")
      end
    end

    it "offers the actions the work queue gives, with argv" do
      held = queued("held", "reason" => "gate", "result" => {"run_id" => "wr_7"})
      item = build(queue_items: [held]).first
      expect(item["actions"].map { |a| a["argv"] }).to eq([
        %w[workspace workflow approve wr_7],
        %w[workspace work-queue skip ab12 --name alpha],
        %w[workspace work-queue cancel ab12 --name alpha]
      ])
      expect(item["run"]["id"]).to eq("wr_7")
      expect(item["reason"]["text"]).to eq("gate")
    end
  end

  describe "queue and position" do
    def queued_item(id, state = "queued")
      {"id" => id, "kind" => "workflow", "spec" => {"workflow" => "rpiv", "ref" => id}, "state" => state, "reason" => nil,
       "added_at" => "2026-12-06T08:00:00Z", "started_at" => nil, "result" => {"run_id" => nil}}
    end

    it "gives a workspace's queue item its queue, 1-based position (the current item counted) and the revision" do
      items = build(queue_items: [queued_item("a1", "active"), queued_item("b2")], queue_revision: 7)
      expect(items.map { |i| i.values_at("id", "position") }).to eq([["queue:alpha:a1", 1], ["queue:alpha:b2", 2]])
      expect(items.last).to include("queue" => {"workspace" => "alpha"}, "queue_revision" => 7)
    end

    it "counts the queued items ahead of each queue item, not the active ones" do
      items = build(queue_items: [queued_item("a1", "active"), queued_item("b2"), queued_item("c3")])
      expect(items.map { |i| i["queued_ahead"] }).to eq([0, 0, 1])
      project = builder.project_items(project: "proj", queue_items: [queued_item("a1", "held"), queued_item("b2"), queued_item("c3")])
      expect(project.map { |i| i["queued_ahead"] }).to eq([0, 0, 1])
    end

    it "keeps a position after an item left out because its run is listed" do
      active = queued_item("a1", "active").merge("result" => {"run_id" => "wr_1"})
      items = build(runs: [run("wr_1")], queue_items: [active, queued_item("b2")])
      expect(items.select { |i| i["kind"] == "queue" }.map { |i| i["position"] }).to eq([2])
    end

    it "gives a project queue item a project id, no workspace, --project actions and its position" do
      items = builder.project_items(project: "proj", queue_items: [queued_item("a1"), queued_item("b2")], queue_revision: 3)
      second = items.last
      expect(second).to include("id" => "queue:@proj:b2", "kind" => "queue", "project" => "proj", "workspace" => nil, "position" => 2,
        "queue" => {"project" => "proj"}, "queue_revision" => 3)
      expect(second["actions"].map { |a| a["argv"] }).to eq([%w[workspace work-queue rm b2 --project proj], %w[workspace work-queue hold b2 --project proj]])
    end

    it "gives a starting project item a --project status action and a held one skip and cancel" do
      starting = queued_item("a1", "starting").merge("result" => {"run_id" => "wr_9"})
      held = queued_item("b2", "held").merge("reason" => "gate", "result" => {"run_id" => "wr_8"})
      items = builder.project_items(project: "proj", queue_items: [starting, held])
      argvs = items.map { |i| i["actions"].map { |a| a["argv"] } }
      expect(argvs[0]).to eq([%w[workspace work-queue status --project proj]])
      expect(argvs[1]).to include(%w[workspace work-queue skip b2 --project proj], %w[workspace work-queue cancel b2 --project proj])
    end

    it "keeps a held project item whose run is listed" do
      held = queued_item("b2", "held").merge("reason" => "gate", "result" => {"run_id" => "wr_8"})
      items = builder.project_items(project: "proj", queue_items: [held], listed_runs: ["wr_8"])
      expect(items.map { |i| i["id"] }).to eq(["queue:@proj:b2"])
      expect(items.first["state"]).to eq("needs_you")
    end

    it "leaves out a project item whose run is already listed" do
      active = queued_item("a1", "active").merge("result" => {"run_id" => "wr_1"})
      expect(builder.project_items(project: "proj", queue_items: [active], listed_runs: ["wr_1"])).to eq([])
    end
  end

  describe "a queued item on hold" do
    it "keeps the state queued, with the reason code on_hold, its text and release as the first action" do
      held = {"id" => "aa11", "state" => "queued", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "added_at" => "2026-12-06T10:00:00Z", "on_hold" => {"at" => "2026-12-06T11:00:00Z"}}
      item = build(queue_items: [held]).first
      expect(item).to include("state" => "queued")
      expect(item["reason"]).to include("code" => "on_hold", "text" => "The item is on hold; it waits until a person releases it.", "since" => "2026-12-06T11:00:00Z")
      expect(item["actions"].first["argv"]).to eq(%w[workspace work-queue release aa11 --name alpha])
    end
  end

  describe "a queued item with needs" do
    def need_item(id, state, needs)
      {"id" => id, "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "state" => state, "added_at" => "2026-12-06T08:00:00Z", "needs" => needs}
    end

    let(:first) { need_item("aa11", "active", nil).tap { |item| item.delete("needs") }.merge("source" => {"title" => "Write it\e[31m"}) }
    let(:follower) { need_item("bb22", "queued", [{"item" => "aa11", "until" => "completed"}]) }

    def listed(queue_items, finished: [])
      needs = Workspace::WorkQueueNeeds.new(items: queue_items, finished: -> { finished })
      build(queue_items: queue_items, needs: needs).find { |item| item["id"] == "queue:alpha:bb22" }
    end

    it "stays queued with need_waiting while the need runs, and names it" do
      item = listed([first, follower])
      expect(item["state"]).to eq("queued")
      expect(item["reason"]).to include("code" => "need_waiting")
      expect(item["reason"]["text"]).to include("aa11").and include("it is active").and(satisfy { |text| !text.include?("\e") })
      expect(item["blocked_by"]).to eq([{"kind" => "queue_item", "id" => "aa11", "title" => "Write it\e[31m", "until" => "completed", "state" => "active"}])
    end

    it "is need_failed once the need ended badly" do
      item = listed([follower], finished: [{"id" => "aa11", "outcome" => "failed"}])
      expect(item["reason"]["code"]).to eq("need_failed")
      expect(item["blocked_by"].first).to include("kind" => "queue_item", "state" => "failed")
    end

    it "carries the commit of a merge not seen" do
      merged = need_item("bb22", "queued", [{"item" => "aa11", "until" => "merged"}])
      item = listed([merged], finished: [{"id" => "aa11", "outcome" => "succeeded", "commit" => "abc1234567"}])
      expect(item["blocked_by"].first).to include("state" => "not_merged", "commit" => "abc1234567")
    end

    it "keeps the plain queued reason when the needs are met" do
      item = listed([follower], finished: [{"id" => "aa11", "outcome" => "succeeded"}])
      expect(item["reason"]["code"]).to eq("queued")
      expect(item["blocked_by"]).to eq([])
    end

    it "says nothing of the needs without a resolver" do
      item = build(queue_items: [follower]).first
      expect(item["reason"]["code"]).to eq("queued")
      expect(item["blocked_by"]).to eq([])
    end
  end

  describe "a run waiting on delivery" do
    it "is waiting, not needs_you, though WorkflowNeedsMe lists it" do
      delivery = {"code" => "waiting_you", "since" => "2026-12-06T11:00:00Z", "details" => {"kind" => "delivery"}, "actions" => []}
      expect(build(runs: [run("wr_1", current: {"reason" => delivery})]).first["state"]).to eq("waiting")
    end
  end

  describe "a run whose pane's agent looks hung" do
    let(:focus) { {"action" => "focus", "args" => ["alpha", "--pane", "%5"], "needs" => []} }

    it "needs you, with the focus first, from its stuck block and from a line that can't be typed" do
      stuck = {"stuck" => {"code" => "stalled", "cause" => "turn_stuck", "since" => "2026-12-06T11:00:00Z", "actions" => [focus]}}
      refused = %w[dispatch delivery].map do |kind|
        {"reason" => {"code" => "waiting_you", "since" => "2026-12-06T11:00:00Z", "details" => {"kind" => kind, "turn_stuck" => true}, "actions" => [focus]}}
      end

      [stuck, *refused].each do |current|
        item = build(runs: [run("wr_1", current: current)]).first
        expect(item["state"]).to eq("needs_you")
        expect(item["actions"].first["argv"]).to eq(%w[workspace focus alpha --pane %5])
      end
    end
  end

  describe "a fan_out run" do
    it "reads the row of the run's cursor step, not a sibling's" do
      gate = {"code" => "waiting_you", "since" => "2026-12-06T11:00:00Z", "details" => {"kind" => "gate"}, "actions" => gate_actions}
      sibling = {"id" => "b", "group" => "g", "flags" => [], "attempt" => 1, "reason" => {"code" => "failed_check", "since" => "2026-12-06T09:00:00Z", "actions" => []}}
      item = build(runs: [run("wr_1", current: {"step" => "a", "reason" => gate}).merge("steps" => [sibling])]).first
      expect(item["state"]).to eq("needs_you")
      expect(item["reason"]).to include("code" => "waiting_you", "since" => "2026-12-06T11:00:00Z")
      expect(item["run"]["node"]).to eq("a")
    end
  end

  it "skips an action entry that names no action" do
    expect(described_class.actions([nil, {"args" => []}, {"action" => "launch", "args" => ["a"]}]).map { |a| a["argv"] }).to eq([%w[workspace launch a]])
  end

  describe "action needs" do
    it "keeps the needs entries as {name, flag}" do
      need = {"name" => "note", "flag" => "--note"}
      expect(described_class.actions([{"action" => "workflow reject", "args" => ["wr_1"], "needs" => [need]}]).first["needs"]).to eq([need])
    end
  end

  describe "invalid UTF-8" do
    it "is scrubbed from the title and the reason text" do
      bad = (+"bad \xFF text").force_encoding("UTF-8")
      queue = {"id" => "ab12", "kind" => "workflow", "spec" => {}, "state" => "queued", "reason" => bad, "added_at" => "2026-12-06T08:00:00Z", "result" => {}}
      items = build(queue_items: [queue]) + build(runs: [run("wr_1").merge("title" => bad)])
      expect(items.map { |i| [i["title"], i["reason"]["text"]] }.flatten).to all(be_valid_encoding)
      expect(JSON.generate(items)).to be_a(String)
    end
  end

  describe "a queue item whose run is going" do
    it "suppresses a starting item whose run is among the runs" do
      starting = active.merge("state" => "starting")
      expect(build(runs: [run("wr_1")], queue_items: [starting]).map { |i| i["id"] }).to eq(["run:wr_1"])
    end

    it "keeps a queued item that has a run id" do
      queued = active.merge("state" => "queued")
      expect(build(runs: [run("wr_1")], queue_items: [queued]).map { |i| i["id"] }).to eq(["run:wr_1", "queue:alpha:ab12"])
    end

    it "keeps a held item whose run is going" do
      held = active.merge("state" => "held", "reason" => "gate")
      items = build(runs: [run("wr_1")], queue_items: [held])
      expect(items.map { |i| i["id"] }).to eq(["run:wr_1", "queue:alpha:ab12"])
      expect(items.last["state"]).to eq("needs_you")
    end

    let(:active) do
      {"id" => "ab12", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "state" => "active", "reason" => nil,
       "added_at" => "2026-12-06T08:00:00Z", "result" => {"run_id" => "wr_1"}}
    end

    it "gives no queue item of its own when its run is among the runs" do
      items = build(runs: [run("wr_1")], goal: {"state" => "working"}, queue_items: [active])
      expect(items.map { |i| i["id"] }).to eq(["goal:alpha"])
    end

    it "gives no queue item of its own when the same list shows its run in another workspace" do
      expect(build(queue_items: [active], listed_runs: ["wr_1"])).to eq([])
    end

    it "keeps the queue item when its run is not among the runs" do
      items = build(runs: [run("wr_2")], queue_items: [active])
      expect(items.map { |i| i["id"] }).to eq(["run:wr_2", "queue:alpha:ab12"])
    end
  end

  it "returns nothing for a workspace with no work" do
    expect(build).to eq([])
  end

  it "fills holds and blocked_by with empty arrays" do
    item = build(runs: [run("wr_1")]).first
    expect(item).to include("holds" => [], "blocked_by" => [])
  end
end
