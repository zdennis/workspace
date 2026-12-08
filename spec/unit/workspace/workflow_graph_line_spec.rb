require "spec_helper"

RSpec.describe Workspace::WorkflowGraphLine do
  it "prints one mark per step, gate and review node of a marked run, in model order" do
    model = WorkflowGraphGolden.looped_model
    expected = model["nodes"].select { |node| %w[step gate review].include?(node["kind"]) }.map { |node| Workspace::WorkflowGraphText.mark_for(node["state"]) || "·" }

    expect(described_class.render(model)).to eq(expected.join(" "))
    expect(described_class.render(model)).to match(/\A[✓✗▶◆·-]( [✓✗▶◆·-])+\z/)
  end

  it "prints a dot for every node of an unmarked definition and leaves start and end out" do
    model = Workspace::WorkflowGraph.build({"steps" => [{"id" => "a"}, {"id" => "b", "gate" => "approve"}]}).to_h

    expect(described_class.render(model)).to eq("· · ·")
  end

  it "marks a gate and a review node with their own states" do
    model = Workspace::WorkflowGraph.build({"steps" => [{"id" => "a", "gate" => "approve", "review" => {"from" => %w[x y], "need" => 1, "max_rounds" => 2}}]}).to_h
    states = {"a" => "passed", "a.gate" => "waiting", "a.review" => "pending"}
    marked = model.merge("nodes" => model["nodes"].map { |node| states.key?(node["id"]) ? node.merge("state" => states[node["id"]]) : node })

    expect(described_class.render(marked)).to eq("✓ · ◆")
  end

  it "leaves a fan_out group's fork and join out and keeps its siblings" do
    model = Workspace::WorkflowGraph.build(WorkflowGraphGolden::GROUPED).to_h

    expect(model["nodes"].map { |node| node["kind"] }).to include("fork", "join")
    expect(described_class.render(model)).to eq("· · · · ·")
  end

  it "prints nothing for a model with no step" do
    expect(described_class.render({"nodes" => [{"kind" => "start"}, {"kind" => "end"}]})).to eq("")
  end

  describe "color: true" do
    let(:model) do
      built = Workspace::WorkflowGraph.build({"steps" => [{"id" => "a", "gate" => "approve", "review" => {"from" => %w[x y], "need" => 1, "max_rounds" => 2}}]}).to_h
      states = {"a" => "passed", "a.gate" => "waiting", "a.review" => "pending"}
      built.merge("nodes" => built["nodes"].map { |node| states.key?(node["id"]) ? node.merge("state" => states[node["id"]]) : node })
    end

    it "wraps each mark in its state's color and resets it" do
      expect(described_class.render(model, color: true)).to eq("\e[92m✓\e[0m · \e[93m◆\e[0m")
    end

    it "leaves a pending mark bare, with no code anywhere" do
      expect(described_class.render(model, color: true)).not_to include("·\e")
    end

    it "prints the same marks as today for an unmarked model" do
      unmarked = Workspace::WorkflowGraph.build({"steps" => [{"id" => "a"}, {"id" => "b", "gate" => "approve"}]}).to_h
      expect(described_class.render(unmarked, color: true)).to eq("· · ·")
    end
  end
end
