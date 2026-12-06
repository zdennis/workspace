require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::GoalReader do
  let(:dir) { Dir.mktmpdir }
  let(:now) { Time.utc(2026, 12, 6, 12, 0, 0) }
  let(:clock_time) { [now] }
  let(:panes) { [] }
  let(:asks) { [] }
  let(:runs) { [] }
  let(:delivery_calls) { [] }
  let(:checkout) { -> { "/co" } }
  let(:branch) { -> { "feat" } }
  let(:ask_store) { double("ask_store", list: asks) }
  let(:delivery_facts) { {"base" => "origin/main", "pushed" => false, "merged" => false, "ahead_of_base" => 2} }

  after { FileUtils.remove_entry(dir) }

  def write_plan(*task_lines)
    File.write(File.join(dir, "IMPLEMENTATION_PLAN.md"), (["## Tasks"] + task_lines).join("\n") + "\n")
  end

  def reader(judge_delivery: true)
    plan = double("plan", path_for: File.join(dir, "IMPLEMENTATION_PLAN.md"))
    spine = double("spine")
    allow(spine).to receive(:read) { Workspace::SpineTree.read(dir) }
    status = double("workflow_status", runs: {"runs" => runs, "warnings" => []})
    described_class.new(workspace: "ws", monitor: double("monitor", snapshot: {"panes" => panes}), plan: plan,
      plan_state: Workspace::PlanState.new(clock: -> { now }), plan_config: double("plan_config", stall_seconds_for: 600), spine: spine,
      ask_store: ask_store, workflow_status: status,
      delivery: (judge_delivery ? ->(path, branch) {
        delivery_calls << [path, branch]
        delivery_facts
      } : nil),
      checkout: checkout, branch: branch, clock: -> { clock_time.first }, delivery_ttl: 60)
  end

  def agent_pane(state)
    {"pane_id" => "%1", "kind" => "claude", "state" => state, "window" => 0, "index" => 0}
  end

  it "reads a working agent pane as working on the agent until its turn ends" do
    write_plan("- [ ] T1 first")
    panes << agent_pane("working")

    result = reader.read

    expect(result).to include("state" => "working", "waiting_on" => "agent", "step" => "T1", "next_event" => "turn_ended", "reason_code" => nil, "title" => "first")
    expect(result).to be_frozen
  end

  it "reads a run held at a gate as waiting on the person, with the step and reason code" do
    runs << {"id" => "r1", "workflow" => "rpiv", "workspace" => "ws", "state" => "waiting", "created_at" => "2026-12-06T10:00:00Z",
             "current" => {"step" => "plan", "attempt" => 1, "state" => "running", "flags" => [],
                           "reason" => {"code" => "waiting_you", "details" => {"kind" => "gate"}, "actions" => []}}}

    expect(reader.read).to eq("state" => "waiting", "waiting_on" => "person", "step" => "plan", "next_event" => "gate_approved", "reason_code" => "waiting_you", "title" => nil, "since" => nil)
  end

  it "takes the newest run" do
    old = {"id" => "r1", "workspace" => "ws", "created_at" => "2026-12-05T10:00:00Z",
           "current" => {"step" => "old", "state" => "running", "flags" => [], "reason" => {"code" => "waiting_you", "details" => {"kind" => "gate"}}}}
    runs << old << old.merge("id" => "r2", "created_at" => "2026-12-06T10:00:00Z", "current" => old["current"].merge("step" => "new"))

    expect(reader.read["step"]).to eq("new")
  end

  it "waits on the person to answer an open ask" do
    write_plan("- [ ] T1 first")
    asks << {"id" => "a1"}

    expect(reader.read).to include("state" => "waiting", "waiting_on" => "person", "next_event" => "ask_answered")
  end

  it "reads a completed spine as done, but not while its check is pending" do
    FileUtils.mkdir_p(File.join(dir, "spine"))
    delivery_facts["merged"] = true
    File.write(File.join(dir, "spine", "10-build.md"), "---\nstatus: completed\n---\n")
    expect(reader.read["state"]).to eq("done")

    File.write(File.join(dir, "spine", "10-build.md"), "---\nstatus: completed\ncheck: required\n---\n")
    expect(reader.read["state"]).not_to eq("done")
  end

  it "reads delivery at most once per ttl, and again after it" do
    write_plan("- [x] T1 first")
    subject = reader

    2.times { expect(subject.read).to include("state" => "waiting", "waiting_on" => "person", "next_event" => "delivered") }
    expect(delivery_calls).to eq([["/co", "feat"]])

    clock_time[0] = now + 61
    subject.read

    expect(delivery_calls.size).to eq(2)
  end

  it "does not read delivery when nothing asks for it" do
    write_plan("- [ ] T1 first")
    panes << agent_pane("working")
    reader.read

    expect(delivery_calls).to be_empty
  end

  it "reads a finished plan as done without judging delivery when given no delivery source" do
    write_plan("- [x] T1 first")
    File.write(File.join(dir, "IMPLEMENTATION_PLAN.md"), "---\nplan: 1\nstatus: done\n---\n## Tasks\n- [x] T1 first\n")

    expect(reader(judge_delivery: false).read["state"]).to eq("done")
    expect(delivery_calls).to be_empty
  end

  it "titles the goal from the plan's frontmatter, else its current task" do
    File.write(File.join(dir, "IMPLEMENTATION_PLAN.md"), "---\nplan: 1\ntitle: Ship it\n---\n## Tasks\n- [ ] T1 first\n")
    expect(reader.read["title"]).to eq("Ship it")

    write_plan("- [ ] T1 first task")
    expect(reader.read["title"]).to eq("first task")
  end

  it "gives the plan file's modification time as since, nil with no plan" do
    expect(reader.read["since"]).to be_nil

    write_plan("- [ ] T1 first")
    File.utime(Time.utc(2026, 12, 1, 8), Time.utc(2026, 12, 1, 8), File.join(dir, "IMPLEMENTATION_PLAN.md"))
    expect(reader.read["since"]).to eq("2026-12-01T08:00:00Z")
  end

  it "uses the run rows it is given instead of reading them" do
    row = {"id" => "r9", "workspace" => "ws", "created_at" => "2026-12-06T10:00:00Z",
           "current" => {"step" => "given", "state" => "running", "flags" => [], "reason" => {"code" => "waiting_you", "details" => {"kind" => "gate"}}}}

    expect(reader.read(runs: [row])["step"]).to eq("given")
  end

  it "is none with no run, plan, spine or panes" do
    expect(reader.read).to eq("state" => "none", "waiting_on" => "nothing", "step" => nil, "next_event" => nil, "reason_code" => nil, "title" => nil, "since" => nil)
  end

  it "reads a plan with no spine folder without inventing a stage" do
    write_plan("- [ ] T1 first")

    expect(reader.read).to include("step" => "T1")
    expect(File.exist?(File.join(dir, "spine"))).to be(false)
  end

  it "reads delivery with nil checkout and branch when the lambdas give nil" do
    write_plan("- [x] T1 first")
    allow(self).to receive(:checkout).and_return(-> {})
    allow(self).to receive(:branch).and_return(-> {})

    reader.read

    expect(delivery_calls).to eq([[nil, nil]])
  end

  it "lets a Workspace::Error from the ask store out of read" do
    write_plan("- [ ] T1 first")
    allow(ask_store).to receive(:list).and_raise(Workspace::Error.new("ask store broke"))

    expect { reader.read }.to raise_error(Workspace::Error, "ask store broke")
  end

  describe Workspace::GoalReader::MonitorClient do
    it "answers a fetch with the monitor's snapshot, whatever the name and timeout" do
      monitor = double("monitor", snapshot: {"panes" => []})

      expect(described_class.new(monitor: monitor).fetch("any", timeout: 1.0)).to eq("panes" => [])
    end
  end
end
