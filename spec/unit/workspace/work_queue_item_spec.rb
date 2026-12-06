require "spec_helper"

RSpec.describe Workspace::WorkQueueItem do
  describe ".summary" do
    it "joins a workflow item's workflow, ref and prompt on one line" do
      item = {"kind" => "workflow", "spec" => {"workflow" => "rpiv", "ref" => "PROJ-1", "prompt" => "a\nb"}}
      expect(described_class.summary(item)).to eq("rpiv PROJ-1 a b")
    end

    it "joins a go item's argument, text and workflow" do
      item = {"kind" => "go", "spec" => {"argument" => "PROJ-2", "workflow" => "bugfix"}}
      expect(described_class.summary(item)).to eq("PROJ-2 bugfix")
    end
  end

  describe ".item_actions" do
    def argv(item) = described_class.item_actions(item, "alpha").map { |each| [each["action"], *each["args"]] }

    it "offers rm for a queued item" do
      expect(argv("id" => "ab", "state" => "queued")).to eq([["work-queue rm", "ab", "--name", "alpha"]])
    end

    it "offers approve, skip and cancel for a held item at a gate" do
      item = {"id" => "ab", "state" => "held", "reason" => "gate", "result" => {"run_id" => "wr_1"}}
      expect(argv(item).map(&:first)).to eq(["workflow approve", "work-queue skip", "work-queue cancel"])
    end
  end
end
