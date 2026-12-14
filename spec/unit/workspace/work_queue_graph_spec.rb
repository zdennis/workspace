require "spec_helper"

RSpec.describe Workspace::WorkQueueGraph do
  def item(id, state: "queued", needs: nil, title: id)
    {"id" => id, "state" => state, "kind" => "go", "needs" => needs, "source" => {"title" => title}}.compact
  end

  def entry(id, outcome: "succeeded", commit: nil, title: id)
    {"id" => id, "outcome" => outcome, "commit" => commit, "source" => {"title" => title}}.compact
  end

  def need(id, level = "completed") = {"item" => id, "until" => level}

  def graph(items, finished: [])
    described_class.new(items: items, finished: -> { finished })
  end

  def node(graph, id) = graph.nodes.find { |n| n["id"] == id }

  def edge(graph, from, to) = graph.edges.find { |e| e["from"] == from && e["to"] == to }

  it "says so for an empty queue" do
    expect(graph([]).lines).to eq(["The queue is empty."])
    expect(graph([]).nodes).to eq([])
  end

  it "lists items without needs, in queue order" do
    g = graph([item("a1"), item("b2")])

    expect(g.nodes.map { |n| [n["id"], n["state"], n["mark"]] }).to eq([["a1", "queued", "·"], ["b2", "queued", "·"]])
    expect(g.edges).to eq([])
  end

  it "draws a chain: a failed finished item first, its follower waiting with need_failed" do
    g = graph([item("b2", needs: [need("a1")]), item("c3", needs: [need("b2")])], finished: [entry("a1", outcome: "failed")])

    expect(g.nodes.map { |n| [n["id"], n["state"], n["mark"]] }).to eq([["a1", "failed", "✗"], ["b2", "need_failed", "◆"], ["c3", "need_waiting", "◆"]])
    expect(edge(g, "b2", "a1")).to eq("from" => "b2", "to" => "a1", "until" => "completed", "state" => "failed", "met" => false)
    expect(edge(g, "c3", "b2")).to include("state" => "queued", "met" => false)
    expect(g.lines).to include("    needs ✗ a1", "    needs ◆ b2")
  end

  it "draws a diamond with the shared finished item once" do
    g = graph([item("b2", needs: [need("a1")]), item("c3", needs: [need("a1")]), item("d4", needs: [need("b2"), need("c3")])],
      finished: [entry("a1")])

    expect(g.nodes.map { |n| n["id"] }).to eq(%w[a1 b2 c3 d4])
    expect(g.edges.map { |e| [e["from"], e["to"]] }).to eq([%w[b2 a1], %w[c3 a1], %w[d4 b2], %w[d4 c3]])
    expect(node(g, "b2")).to include("state" => "queued", "mark" => "·")
    expect(edge(g, "b2", "a1")).to include("state" => "succeeded", "met" => true)
  end

  it "gives an item on hold the state on_hold and the waiting mark, whatever its needs say" do
    held = item("b2", needs: [need("a1")]).merge("on_hold" => {"at" => "2026-12-14T00:00:00Z"})
    g = graph([item("a1"), held, item("c3").merge("on_hold" => {"at" => "2026-12-14T00:00:00Z"})])

    expect(g.nodes.map { |n| [n["id"], n["state"], n["mark"]] }).to eq([["a1", "queued", "·"], ["b2", "on_hold", "◆"], ["c3", "on_hold", "◆"]])
    expect(g.lines.last).to include("◆ waiting")
  end

  it "marks a removed need as a node of its own" do
    g = graph([item("b2", needs: [need("gone")])])

    expect(node(g, "gone")).to include("state" => "removed", "mark" => "✗", "title" => nil)
    expect(node(g, "b2")).to include("state" => "need_failed", "mark" => "◆")
    expect(edge(g, "b2", "gone")).to include("state" => "removed", "met" => false)
  end

  it "shows a merged need that is met, and one that is not merged with its short commit" do
    done = [entry("a1", commit: "abcdef1234567"), entry("x9", commit: "1234567890ab")]
    g = graph([item("b2", needs: [need("a1", "merged")])], finished: done)

    expect(edge(g, "b2", "a1")).to include("state" => "not_merged", "met" => false, "commit" => "abcdef1234567", "until" => "merged")
    expect(g.lines).to include("    needs ✓ a1 on the default branch (commit abcdef12 is not there yet)")
    expect(node(g, "b2")["state"]).to eq("need_waiting")
  end

  it "shows a merged need as met once its commit is met" do
    g = graph([item("b2", state: "active", needs: [need("a1", "merged")])], finished: [entry("a1", commit: "abcdef1234567")])

    expect(edge(g, "b2", "a1")).to include("until" => "merged")
    expect(g.lines).to include("    needs ✓ a1 on the default branch")
  end

  it "shows a started item's needs as met" do
    g = graph([item("b2", state: "active", needs: [need("a1")])], finished: [entry("a1")])

    expect(node(g, "b2")).to include("state" => "active", "mark" => "▶")
    expect(edge(g, "b2", "a1")).to include("met" => true)
  end

  it "draws a need that was met as succeeded when its entry has left the history since" do
    proven = need("old", "merged").merge("met_at" => "2026-12-14T10:00:00.000Z")
    g = graph([item("a1", state: "active", needs: [need("gone")]), item("b2", needs: [proven])])

    expect(node(g, "gone")).to eq("id" => "gone", "title" => nil, "state" => "succeeded", "mark" => "✓")
    expect(node(g, "old")).to include("state" => "succeeded", "mark" => "✓")
    expect(node(g, "b2")).to include("state" => "queued", "mark" => "·")
    expect(g.edges.map { |each| each["met"] }).to eq([true, true])
  end

  it "lines up the states behind titles of different lengths" do
    g = graph([item("b2", title: "Use the writer", needs: [need("a1")]), item("c3", title: "Fix it")], finished: [entry("a1", outcome: "failed", title: "Add it")])

    expect(g.lines[0..3]).to eq([
      "✗ a1  Add it          failed",
      "◆ b2  Use the writer  need_failed",
      "    needs ✗ a1",
      "· c3  Fix it          queued"
    ])
  end

  it "makes unknown only the needs that depend on an unreadable history" do
    g = described_class.new(items: [item("a1"), item("b2", needs: [need("a1"), need("old")])], finished: -> { raise described_class::Unreadable })

    expect(edge(g, "b2", "a1")).to include("state" => "queued")
    expect(edge(g, "b2", "old")).to include("state" => "unknown", "met" => false)
    expect(node(g, "old")).to include("state" => "unknown", "mark" => "·")
  end

  it "never shows an item as ready while one of its needs is unknown" do
    items = [item("a1"), item("b2", needs: [need("old")]), item("c3", needs: [need("old"), need("a1")])]
    g = described_class.new(items: items, finished: -> { raise described_class::Unreadable })

    expect(node(g, "b2")).to include("state" => "unknown", "mark" => "·")
    expect(node(g, "c3")).to include("state" => "need_waiting", "mark" => "◆")
  end

  it "does not swallow another error" do
    g = described_class.new(items: [item("b2", needs: [need("old")])], finished: -> { raise "bug" })

    expect { g.nodes }.to raise_error("bug")
  end

  it "escapes and cuts hostile titles" do
    g = graph([item("a1", title: "x\e[31m\nline" + "y" * 80)])

    line = g.lines.first
    expect(line).not_to include("\e")
    expect(line).not_to include("\n")
    expect(line.length).to be < 100
  end

  it "ends with a legend of the marks used" do
    g = graph([item("b2", needs: [need("a1")])], finished: [entry("a1", outcome: "failed")])

    expect(g.lines.last).to eq("Legend: ◆ waiting, ✗ failed or removed")
  end
end
