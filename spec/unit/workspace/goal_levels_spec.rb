require "spec_helper"

RSpec.describe Workspace::GoalLevels do
  let(:run_struct) { Struct.new(:id, :workflow, :pane, :current) }
  let(:task_struct) { Struct.new(:id, :title, :state, :owner) }
  let(:plan_struct) { Struct.new(:tasks, :owner_pane) }

  def pane(id, extra = {})
    {"pane_id" => id, "kind" => "claude", "window" => 0, "index" => 0}.merge(extra)
  end

  describe ".pane_for" do
    let(:panes) { [pane("%1", "index" => 0), pane("%2", "index" => 1), pane("%3", "index" => 2), pane("%4", "index" => 3)] }
    let(:run) { run_struct.new("r1", "rpiv", "%4", {}) }
    let(:stage) { {"owner" => "%3"} }
    let(:plan) { plan_struct.new([task_struct.new("1", "t", "todo", "%2")], "%1") }

    it "prefers the run's pane" do
      expect(described_class.pane_for(run, stage, plan, panes)["pane_id"]).to eq("%4")
    end

    it "then the stage owner" do
      expect(described_class.pane_for(nil, stage, plan, panes)["pane_id"]).to eq("%3")
    end

    it "then the plan's current task owner" do
      expect(described_class.pane_for(nil, nil, plan, panes)["pane_id"]).to eq("%2")
    end

    it "then the plan's owner pane" do
      plan = plan_struct.new([], "%3")
      expect(described_class.pane_for(nil, nil, plan, panes)["pane_id"]).to eq("%3")
    end

    it "falls through an owner whose pane is gone" do
      run = run_struct.new("r1", "rpiv", "%99", {})
      expect(described_class.pane_for(run, stage, plan, panes)["pane_id"]).to eq("%3")
    end

    it "then the main pane, skipping shell, unknown and review panes" do
      panes = [pane("%1", "kind" => "shell"), pane("%2", "kind" => "unknown"), pane("%3", "review" => true), pane("%5", "index" => 5), pane("%4", "index" => 4)]
      expect(described_class.pane_for(nil, nil, :missing, panes)["pane_id"]).to eq("%4")
    end

    it "is nil without panes" do
      expect(described_class.pane_for(run, stage, plan, nil)).to be_nil
    end

    it "is nil when every pane is a shell" do
      expect(described_class.pane_for(nil, nil, nil, [pane("%1", "kind" => "shell")])).to be_nil
    end
  end

  describe ".turn_of" do
    it "is nil without a pane" do
      expect(described_class.turn_of(nil)).to be_nil
    end

    it "keeps only running sub-agents" do
      turn = described_class.turn_of(pane("%1", "state" => "working", "agents" => [{"name" => "a", "state" => "running"}, {"name" => "b", "state" => "idle"}]))
      expect(turn).to include("pane" => "%1", "kind" => "claude", "state" => "working", "subagents" => ["a"])
    end

    it "has no sub-agents when the pane lists none" do
      expect(described_class.turn_of(pane("%1"))["subagents"]).to eq([])
    end
  end

  describe ".step_of" do
    let(:plan) do
      plan_struct.new([task_struct.new("1", "first", "todo", nil), task_struct.new("2", "second", "in_progress", "%2")], nil)
    end

    it "describes the run's current step when there is a run" do
      run = run_struct.new("r1", "rpiv", nil, {"step" => "plan", "attempt" => 2, "state" => "going", "reason" => nil, "flags" => []})
      expect(described_class.step_of(run, plan)).to eq(
        "source" => "workflow", "run" => "r1", "workflow" => "rpiv", "step" => "plan", "attempt" => 2, "state" => "going", "reason" => nil, "flags" => []
      )
    end

    it "carries what the run's step is stuck on, when the run's row says so" do
      stuck = {"code" => "stalled", "cause" => "turn_stuck", "pane" => "%5"}
      run = run_struct.new("r1", "rpiv", nil, {"step" => "plan", "attempt" => 2, "state" => "running", "reason" => nil, "flags" => [], "stuck" => stuck})
      expect(described_class.step_of(run, plan)).to include("stuck" => stuck)
    end

    it "takes the in-progress plan task before a todo one" do
      expect(described_class.step_of(nil, plan)).to eq("source" => "plan", "task" => {"id" => "2", "title" => "second", "state" => "in_progress", "owner" => "%2"})
    end

    it "takes the first todo task when none is in progress" do
      plan = plan_struct.new([task_struct.new("1", "first", "done", nil), task_struct.new("2", "second", "todo", nil)], nil)
      expect(described_class.step_of(nil, plan)["task"]["id"]).to eq("2")
    end

    it "is nil with no plan, a missing plan or no open task" do
      expect(described_class.step_of(nil, nil)).to be_nil
      expect(described_class.step_of(nil, :missing)).to be_nil
      expect(described_class.step_of(nil, plan_struct.new([task_struct.new("1", "t", "done", nil)], nil))).to be_nil
    end
  end

  describe ".stage_of" do
    it "is nil without a spine" do
      expect(described_class.stage_of({})).to be_nil
    end

    it "gives the inferred stage when there is no spine folder" do
      expect(described_class.stage_of({"spine" => {"exists" => false, "inferred" => {"path" => "x"}}})).to eq("path" => "x")
    end

    it "is nil when a spine has no current stage" do
      expect(described_class.stage_of({"spine" => {"exists" => true}})).to be_nil
    end

    it "gives the spine's current stage" do
      member = {"spine" => {"exists" => true, "current" => "a/b", "title" => "T", "status" => "active", "owner" => "%1"}}
      expect(described_class.stage_of(member)).to eq("path" => "a/b", "title" => "T", "status" => "active", "owner" => "%1", "source" => "spine")
    end
  end
end
