require "spec_helper"

RSpec.describe Workspace::DigestDocument do
  def situation(key, cls, state: "open", rev: 1)
    {"id" => "s_#{key}", "class" => cls, "key" => key, "state" => state, "rev" => rev, "refs" => {}}
  end

  def state_with(*situations, revision: 9)
    {"version" => 1, "revision" => revision, "situations" => situations.to_h { |s| [s["key"], s] }}
  end

  let(:state) do
    state_with(
      situation("run-stuck:r1:failed_check", "stuck", rev: 3),
      situation("inbox-group:a:review_request:x", "default", rev: 5),
      situation("inbox-group:a:review_request:y", "default", rev: 4),
      situation("perm:%1:1", "need", state: "handled", rev: 8),
      situation("ask:ws:1", "default", state: "deferred", rev: 2),
      situation("inbox-group:a:note:n", "fyi", rev: 6)
    )
  end

  subject(:document) { described_class.new(state) }

  describe "#counts" do
    it "counts open situations per class, with every class present" do
      expect(document.counts).to eq("stuck" => 1, "need" => 0, "default" => 2, "fyi" => 1, "progress" => 0, "done" => 0)
    end

    it "leaves out handled and deferred situations" do
      expect(document.counts["need"]).to eq(0)
      expect(document.counts["default"]).to eq(2)
    end
  end

  describe "#to_h" do
    it "has the schema version, ok and the cursor of the revision" do
      expect(document.to_h).to include(schema_version: 1, ok: true, cursor: "d1.9")
    end

    it "lists situations that are not handled, oldest change first" do
      keys = document.to_h[:situations].map { |s| s["key"] }
      expect(keys).to eq(%w[ask:ws:1 run-stuck:r1:failed_check inbox-group:a:review_request:y inbox-group:a:review_request:x inbox-group:a:note:n])
    end

    it "filters situations by class but not the counts" do
      result = document.to_h(only: "default")
      expect(result[:situations].map { |s| s["class"] }.uniq).to eq(["default"])
      expect(result[:counts]).to eq(document.counts)
    end

    it "filters by a list of classes" do
      result = document.to_h(only: %w[default stuck])
      expect(result[:situations].map { |s| s["class"] }.uniq.sort).to eq(%w[default stuck])
    end

    it "keeps what changed after the cursor, handled situations included" do
      keys = document.to_h(since: "d1.5")[:situations].map { |s| s["key"] }
      expect(keys).to eq(%w[inbox-group:a:note:n perm:%1:1])
    end

    it "does not filter counts by the cursor" do
      expect(document.to_h(since: "d1.8")[:counts]).to eq(document.counts)
    end

    it "gives nothing for a cursor at or past the revision" do
      expect(document.to_h(since: "d1.9")[:situations]).to eq([])
      expect(document.to_h(since: "d1.40")[:situations]).to eq([])
    end

    it "combines the cursor and the class" do
      result = document.to_h(since: "d1.3", only: "default")[:situations]
      expect(result.map { |s| s["key"] }).to eq(%w[inbox-group:a:review_request:y inbox-group:a:review_request:x])
    end

    ["1.abc", "d1.", "d1.-1", "d1.1x", "d2.3", "", "12"].each do |bad|
      it "raises invalid_cursor for #{bad.inspect}" do
        expect { document.to_h(since: bad) }.to raise_error(Workspace::UsageError) { |e|
          expect(e.code).to eq("invalid_cursor")
          expect(e.message).to include("d1.<revision>")
        }
      end
    end
  end

  describe "#strip" do
    it "lists non-zero counts in class order with their labels" do
      expect(document.strip).to eq("1 stuck · 2 to review · 1 fyi")
    end

    it "names every class" do
      all = state_with(*Workspace::DigestDocument::CLASSES.each_with_index.map { |c, i| situation("k#{i}", c) })
      expect(described_class.new(all).strip).to eq("1 stuck · 1 need you · 1 to review · 1 fyi · 1 running · 1 done")
    end

    it "says all clear when nothing is open" do
      expect(described_class.new(state_with(situation("a", "need", state: "handled"))).strip).to eq("all clear")
      expect(described_class.new(state_with).strip).to eq("all clear")
    end
  end

  describe "SCHEMA_VERSION" do
    it "is the revision the digest capability reports" do
      expect(described_class::SCHEMA_VERSION).to eq(Workspace::Commands::Capabilities::FEATURES.fetch("digest"))
    end
  end
end
