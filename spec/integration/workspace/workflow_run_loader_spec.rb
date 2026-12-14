require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe Workspace::WorkflowRunLoader do
  let(:dir) { Dir.mktmpdir("wf-loader") }
  let(:store) { Workspace::WorkflowRunStore.new(dir: File.join(dir, "runs"), archive_dir: File.join(dir, "archive")) }
  subject(:loader) { described_class.new(store: store) }

  after { FileUtils.rm_rf(dir) }

  def archive(id)
    FileUtils.mkdir_p(File.join(dir, "archive"))
    File.write(File.join(dir, "archive", "#{id}.json"), JSON.generate("id" => id, "workflow" => "rpiv", "state" => "completed"))
  end

  describe "#history?" do
    it "is true only for a run whose history file is there" do
      archive("wr_a")
      archive("wr_b")
      File.write(File.join(dir, "archive", "wr_b.events.jsonl"), %({"n":1,"type":"run_started"}\n))

      expect(loader.history?("id" => "wr_a")).to be(false)
      expect(loader.history?("id" => "wr_b")).to be(true)
    end
  end

  describe "#evidence_pruned?" do
    it "is false for a run with no marker" do
      archive("wr_a")

      expect(loader.evidence_pruned?(Workspace::WorkflowRun.from_h("id" => "wr_a"))).to be(false)
    end

    it "is true for a run whose evidence was marked pruned, given a run or a hash" do
      archive("wr_a")
      store.mark_evidence_pruned("wr_a")

      expect(loader.evidence_pruned?(Workspace::WorkflowRun.from_h("id" => "wr_a"))).to be(true)
      expect(loader.evidence_pruned?("id" => "wr_a")).to be(true)
    end

    it "is false for a run with no usable id" do
      expect(loader.evidence_pruned?("id" => "../x")).to be(false)
    end
  end
end
