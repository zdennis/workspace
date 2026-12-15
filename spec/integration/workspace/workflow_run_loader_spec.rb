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

  describe "#resumes_by_actor" do
    def whole(id)
      FileUtils.mkdir_p(File.join(dir, "archive"))
      File.write(File.join(dir, "archive", "#{id}.json"), JSON.generate("id" => id, "workflow" => "rpiv", "state" => "completed", "current" => "plan",
        "definition" => {"steps" => [{"id" => "plan"}]}, "steps" => {"plan" => {"attempts" => []}}))
    end

    def history(id, events)
      whole(id)
      File.write(File.join(dir, "archive", "#{id}.events.jsonl"), events.each_with_index.map { |event, n| JSON.generate({"n" => n + 1}.merge(event)) + "\n" }.join)
    end

    it "counts by actor; a reboot_recovery flag or a resume right after reboot_recovered counts as reboot_recovery" do
      history("wr_a", [{"type" => "run_resumed", "actor" => "person"}, {"type" => "run_resumed", "actor" => "agent"},
        {"type" => "reboot_recovered"}, {"type" => "run_resumed", "actor" => "person"},
        {"type" => "run_resumed", "actor" => "person", "reboot_recovery" => true}, {"type" => "run_resumed", "actor" => "daemon"},
        {"type" => "reboot_recovered"}, {"type" => "step_started"}, {"type" => "run_resumed", "actor" => "agent"}, {"type" => "run_resumed"}])

      expect(loader.resumes_by_actor("id" => "wr_a")).to eq("person" => 1, "agent" => 2, "reboot_recovery" => 2, "daemon" => 1, "unknown" => 1)
    end

    it "keeps #resumes as it was and is empty without a history" do
      history("wr_a", [{"type" => "run_resumed", "actor" => "person", "step" => "plan"}])
      whole("wr_b")

      expect(loader.resumes("id" => "wr_a")).to eq("plan" => 1)
      expect(loader.resumes_by_actor("id" => "wr_b")).to eq({})
    end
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
