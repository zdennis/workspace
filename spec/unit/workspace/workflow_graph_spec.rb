require "spec_helper"

RSpec.describe Workspace::WorkflowGraph do
  let(:catalog) { Workspace::WorkflowCatalog.new(config: Workspace::Config.new) }
  let(:presets) { %w[rpiv rpiv-auto-approve-v2 pr-feedback investigate explore bugfix deliver] }

  def graph_of(id)
    described_class.build(catalog.find(id).to_h).to_h
  end

  def edges_of(graph, kind)
    graph["edges"].select { |edge| edge["kind"] == kind }
  end

  def step(id, **rest)
    {"id" => id}.merge(rest.transform_keys(&:to_s))
  end

  def edge_pairs(graph)
    graph["edges"].map { |edge| [edge["from"], edge["to"], edge["kind"]] }
  end

  it "gives nodes, edges and legend in that order" do
    expect(graph_of("rpiv").keys).to eq(%w[nodes edges legend])
  end

  describe "rpiv" do
    let(:graph) { graph_of("rpiv") }

    it "lists the terminals, the steps and the gate in order" do
      expect(graph["nodes"].map { |node| node["id"] }).to eq(%w[.start research plan plan.gate implement verify .end])
      expect(graph["nodes"].map { |node| node["kind"] }).to eq(%w[start step step gate step step end])
    end

    it "walks the forward path with next edges" do
      expect(edges_of(graph, "next").map { |edge| edge.values_at("from", "to") }).to eq(
        [[".start", "research"], %w[research plan], %w[plan plan.gate], %w[plan.gate implement], %w[implement verify], ["verify", ".end"]]
      )
    end

    it "has the verify fail edge and the gate reject edge" do
      expect(edges_of(graph, "fail")).to eq([{"from" => "verify", "to" => "implement", "kind" => "fail", "label" => "max 3", "loop_key" => "verify->implement"}])
      expect(edges_of(graph, "reject").map { |edge| edge.values_at("from", "to") }).to eq([%w[plan.gate plan]])
    end

    it "annotates a step only with what it sets" do
      verify = graph["nodes"].find { |node| node["id"] == "verify" }
      expect(verify["annotations"]).to include("uses" => ["test-db"], "produces" => ["verify.md"])
      expect(verify["annotations"]).not_to have_key("origin")
    end

    it "tags a step with its origin, but not one the definition wrote itself" do
      tagged = described_class.build(catalog.find("rpiv").to_h, origins: {"plan" => "rpiv", "verify" => "own"}).to_h
      expect(tagged["nodes"].find { |node| node["id"] == "plan" }["annotations"]["origin"]).to eq("rpiv")
      expect(tagged["nodes"].find { |node| node["id"] == "verify" }["annotations"]).not_to have_key("origin")
    end

    it "puts the run limits in the legend" do
      expect(graph["legend"]).to eq("max_attempts" => 14)
    end
  end

  describe "rpiv-auto-approve-v2" do
    let(:graph) { graph_of("rpiv-auto-approve-v2") }

    it "has a review node with its settings and a review_rejected edge" do
      review = graph["nodes"].find { |node| node["id"] == "plan.review" }
      expect(review["kind"]).to eq("review")
      expect(review["annotations"]).to eq("from" => %w[supportive skeptical implementer], "need" => 2, "must" => ["skeptical"], "max_rounds" => 6)
      expect(edges_of(graph, "review_rejected")).to eq([
        {"from" => "plan.review", "to" => "plan", "kind" => "review_rejected", "label" => "max_rounds 6"},
        {"from" => "code_review.review", "to" => "code_review", "kind" => "review_rejected", "label" => "max_rounds 3"}
      ])
      expect(edge_pairs(graph)).to include(["plan", "plan.review", "next"], ["plan.review", "implement", "next"])
    end

    it "has a code_review node after verify, with its own review node and rejection edge" do
      expect(graph["nodes"].map { |node| node["id"] }).to include("code_review", "code_review.review")
      expect(edge_pairs(graph)).to include(["verify", "code_review", "next"], ["code_review", "code_review.review", "next"])
      expect(edges_of(graph, "review_rejected").map { |edge| edge.values_at("from", "to") }).to include(["code_review.review", "code_review"])
    end

    it "puts budget, timeout and max_attempts in the legend" do
      expect(graph["legend"].keys).to include("max_attempts", "timeout", "budget")
    end
  end

  describe "route edges" do
    let(:routed) do
      {"steps" => [step("plan"), step("build", status: "t", before: [{"exec" => "true"}], on_fail_routes: {
        "no_commit" => {"goto" => "plan", "max" => 2}, "flaky" => {"retry" => "check", "max" => 3},
        "slow" => {"retry" => "step", "max" => 1}, "boom" => "stop"
      })]}
    end
    let(:graph) { described_class.build(routed).to_h }

    it "draws a route edge per goto and retry route, with the engine's loop keys, and none for stop" do
      expect(edges_of(graph, "route")).to eq([
        {"from" => "build", "to" => "plan", "kind" => "route", "label" => "no_commit: max 2", "loop_key" => "build->plan#no_commit"},
        {"from" => "build", "to" => "build", "kind" => "route", "label" => "flaky: retry check, max 3", "loop_key" => "build#flaky"},
        {"from" => "build", "to" => "build", "kind" => "route", "label" => "slow: retry step, max 1", "loop_key" => "build->build#slow"}
      ])
    end

    it "draws no fail edge for a goto-less routes step" do
      expect(edges_of(graph, "fail")).to eq([])
    end

    it "keeps a plain fail edge beside the route edges" do
      both = described_class.build({"steps" => [step("plan"), step("build", on_fail: {"goto" => "plan", "max" => 2}, on_fail_routes: {"x" => {"goto" => "plan", "max" => 1}})]}).to_h
      expect(edges_of(both, "fail").size).to eq(1)
      expect(edges_of(both, "route").map { |edge| edge["loop_key"] }).to eq(["build->plan#x"])
    end

    it "leaves a route to an unknown step out" do
      odd = described_class.build({"steps" => [step("a", on_fail_routes: {"x" => {"goto" => "gone", "max" => 1}})]}).to_h
      expect(edges_of(odd, "route")).to eq([])
    end

    it "lists before among a step's annotations" do
      node = graph["nodes"].find { |each| each["id"] == "build" }
      expect(node["annotations"]["before"]).to eq([{"exec" => "true"}])
    end

    it "adds no route edge to a definition without routes" do
      expect(edges_of(graph_of("rpiv"), "route")).to eq([])
    end
  end

  it "labels a fail edge with its except list" do
    on_fail = {"goto" => "plan", "max" => 9, "except" => %w[stale_plan_revision guard check_error]}
    graph = described_class.build({"steps" => [step("plan"), step("plan_review", on_fail: on_fail)]}).to_h
    edge = edges_of(graph, "fail").find { |found| found["from"] == "plan_review" }
    expect(edge["label"]).to eq("max 9, except stale_plan_revision, guard, check_error")
  end

  it "labels a fail edge with its backoff" do
    graph = described_class.build({"steps" => [step("a", on_fail: {"goto" => "a", "max" => 2, "backoff" => 30})]}).to_h
    expect(edges_of(graph, "fail").first["label"]).to eq("max 2, backoff 30s")
  end

  it "prints a whole-number float backoff, as a stored run keeps it, without a decimal" do
    graph = described_class.build({"steps" => [step("a", on_fail: {"goto" => "a", "max" => 2, "backoff" => 120.0})]}).to_h
    expect(edges_of(graph, "fail").first["label"]).to eq("max 2, backoff 120s")
  end

  it "leaves the review_rejected label empty when a stored review has no max_rounds" do
    graph = described_class.build({"steps" => [step("a", review: {"from" => ["x"], "need" => 1})]}).to_h
    expect(edges_of(graph, "review_rejected").first["label"]).to be_nil
  end

  it "leaves out the default fresh context and keeps any other" do
    graph = described_class.build({"steps" => [step("a", context: "fresh"), step("b", context: "continue")]}).to_h
    annotations = graph["nodes"].to_h { |node| [node["id"], node["annotations"]] }
    expect(annotations["a"]).not_to have_key("context")
    expect(annotations["b"]["context"]).to eq("continue")
  end

  it "annotates a step that continues on a repeat" do
    graph = described_class.build({"steps" => [step("a", on_repeat: "continue")]}).to_h
    expect(graph["nodes"].find { |node| node["id"] == "a" }["annotations"]).to include("on_repeat" => "continue")
  end

  it "points every edge at a declared node, with unique node ids, in every shipped preset" do
    presets.each do |id|
      graph = graph_of(id)
      ids = graph["nodes"].map { |node| node["id"] }
      expect(ids.uniq).to eq(ids), id
      graph["edges"].each do |edge|
        expect(ids).to include(edge["from"], edge["to"]), id
      end
    end
  end

  it "keeps steps named start and end apart from the terminals" do
    graph = described_class.build({"steps" => [step("start"), step("end")]}).to_h

    expect(graph["nodes"].map { |node| node["id"] }).to eq([".start", "start", "end", ".end"])
    expect(edge_pairs(graph)).to eq([[".start", "start", "next"], %w[start end next], ["end", ".end", "next"]])
  end

  it "runs a step through its review and gate and fails from the step itself" do
    graph = described_class.build({"steps" => [
      step("a", gate: "approve", review: {"from" => ["x"], "need" => 1, "must" => [], "max_rounds" => 4}, on_fail: {"goto" => "a", "max" => 2}),
      step("b")
    ]}).to_h

    expect(edges_of(graph, "next").map { |edge| edge.values_at("from", "to") }).to eq(
      [[".start", "a"], %w[a a.review], %w[a.review a.gate], %w[a.gate b], ["b", ".end"]]
    )
    expect(edges_of(graph, "fail").map { |edge| edge.values_at("from", "to") }).to eq([%w[a a]])
  end

  it "is a straight line without gates, reviews or on_fail" do
    graph = described_class.build({"steps" => [step("a"), step("b"), step("c")]}).to_h

    expect(graph["edges"].map { |edge| edge["kind"] }.uniq).to eq(["next"])
    expect(graph["nodes"].map { |node| node["kind"] }).to eq(%w[start step step step end])
    expect(graph["legend"]).to eq({})
  end

  it "leaves out a fail edge whose goto is not a step id" do
    graph = described_class.build({"steps" => [step("a", "on_fail" => {"goto" => "gone", "max" => 2}), step("b", "on_fail" => {"goto" => ".end", "max" => 1})]}).to_h

    expect(edges_of(graph, "fail")).to eq([])
    ids = graph["nodes"].map { |node| node["id"] }
    expect(graph["edges"].flat_map { |edge| edge.values_at("from", "to") } - ids).to eq([])
  end

  it "is frozen all the way down" do
    built = described_class.build(catalog.find("rpiv-auto-approve-v2").to_h)

    expect(built).to be_frozen
    expect(built.to_h).to be_frozen
    expect(built.to_h["nodes"].first).to be_frozen
    expect(built.to_h["edges"].first).to be_frozen
    expect(built.to_h["legend"]).to be_frozen
  end

  describe "a fan_out group" do
    let(:graph) { described_class.build(WorkflowGraphGolden::GROUPED).to_h }

    it "puts a fork and a join around the siblings and tags them with the group" do
      expect(graph["nodes"].map { |node| node["id"] }).to eq(%w[.start plan checks.group lint test checks.join report report.gate .end])
      expect(graph["nodes"].select { |node| node["group"] }.map { |node| node["id"] }).to eq(%w[lint test])
      expect(graph["nodes"].find { |node| node["id"] == "checks.group" }["annotations"]).to eq("checkout" => "shared")
    end

    it "runs the siblings side by side: fork to each, each to the join, join to the next step" do
      pairs = edge_pairs(graph).select { |_, _, kind| kind == "next" }.map { |from, to, _| [from, to] }
      expect(pairs).to eq([%w[.start plan], %w[plan checks.group], %w[checks.group lint], %w[checks.group test], %w[lint checks.join],
        %w[test checks.join], %w[checks.join report], %w[report report.gate], %w[report.gate .end]])
    end

    it "draws the group's goto as a fail edge from the join and a sibling's goto as an ordinary one" do
      expect(edges_of(graph, "fail")).to eq([
        {"from" => "lint", "to" => "test", "kind" => "fail", "label" => "max 1", "loop_key" => "lint->test"},
        {"from" => "checks.join", "to" => "plan", "kind" => "fail", "label" => "max 2", "loop_key" => "checks->plan"}
      ].sort_by { |edge| (edge["from"] == "lint") ? 0 : 1 })
    end

    it "names the group id on the fork and the join, and on no other node" do
      expect(graph["nodes"].select { |node| node["group_id"] }.map { |node| [node["id"], node["group_id"]] }).to eq([%w[checks.group checks], %w[checks.join checks]])
    end

    it "draws two adjacent groups as a fork and join each, the second fork fed by the first join" do
      definition = {"steps" => [step("a", group: "g"), step("b", group: "h")]}
      graph = described_class.build(definition).to_h
      expect(graph["nodes"].map { |node| node["id"] }).to eq(%w[.start g.group a g.join h.group b h.join .end])
      expect(edge_pairs(graph)).to include(["g.join", "h.group", "next"], ["h.group", "b", "next"], ["b", "h.join", "next"])
    end

    it "drops a group goto that names no step" do
      definition = {"steps" => [step("a"), step("b", group: "g")], "groups" => {"g" => {"on_fail" => {"goto" => "nowhere", "max" => 1}}}}
      expect(edges_of(described_class.build(definition).to_h, "fail")).to eq([])
    end

    it "draws a group with no on_fail and no groups map" do
      definition = {"steps" => [step("a", group: "g"), step("b", group: "g")]}
      expect(described_class.build(definition).to_h["nodes"].map { |node| node["id"] }).to eq(%w[.start g.group a b g.join .end])
    end

    it "draws a group at the start or end of a definition" do
      graph = described_class.build({"steps" => [step("a", group: "g")]}).to_h
      expect(edge_pairs(graph).first(2)).to eq([[".start", "g.group", "next"], ["g.group", "a", "next"]])
      expect(edge_pairs(graph)).to include(["g.join", ".end", "next"])
    end
  end

  %w[rpiv-auto-approve explore-parallel].each do |id|
    it "draws the #{id} preset, which has a fan_out group" do
      nodes = graph_of(id)["nodes"]
      expect(nodes.count { |node| node["kind"] == "fork" }).to be >= 1
      expect(nodes.count { |node| node["kind"] == "fork" }).to eq(nodes.count { |node| node["kind"] == "join" })
    end
  end

  it "draws deliver's verify and acceptance_check loops back to implement, each max 2" do
    fails = edges_of(graph_of("deliver"), "fail")
    expect(fails.map { |edge| edge.values_at("from", "to", "label") }).to include(%w[verify implement max\ 2], %w[acceptance_check implement max\ 2])
  end

  it "draws explore-parallel's read group: a fork, its siblings tagged, and a join into report" do
    graph = graph_of("explore-parallel")
    nodes = graph["nodes"].to_h { |node| [node["id"], node] }
    expect(nodes["read.group"]["kind"]).to eq("fork")
    expect(nodes["code"]["group"]).to eq("read")
    expect(nodes["tests"]["group"]).to eq("read")
    expect(edge_pairs(graph)).to include(["read.group", "code", "next"], ["read.group", "tests", "next"], ["read.join", "report", "next"])
  end

  it "keeps a gated sibling's chain and reject loop inside its group" do
    definition = {"steps" => [step("plan"), step("a", group: "g"), step("b", group: "g", gate: "approve"), step("after")],
                  "groups" => {"g" => {"steps" => %w[a b]}}}
    graph = described_class.build(definition).to_h
    expect(graph["nodes"].map { |node| node["id"] }).to eq(%w[.start plan g.group a b b.gate g.join after .end])
    expect(graph["nodes"].find { |node| node["id"] == "b.gate" }["group"]).to eq("g")
    expect(edge_pairs(graph)).to include(["g.group", "b", "next"], ["b", "b.gate", "next"], ["b.gate", "g.join", "next"], ["b.gate", "b", "reject"])
  end

  it "draws a definition whose group tags are empty or not text as it always did" do
    definition = {"steps" => [step("a", group: ""), step("b", group: nil)]}
    expect(described_class.build(definition).to_h["nodes"].map { |node| node["id"] }).to eq(%w[.start a b .end])
  end
end
