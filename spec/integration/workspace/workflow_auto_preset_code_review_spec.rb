require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"

# The engine-run code_review step of the rpiv auto presets, played through the real engine by `workflow simulate`, one
# inline script per case. The cases loop over the preset ids, so a preset that gains the step is one more word here.
RSpec.describe "the code_review step of the rpiv auto presets in the simulator" do
  let(:base) { File.realpath(Dir.mktmpdir("wf-auto-code-review")) }
  let(:tmpdir) { ->(prefix, &block) { block.call(Dir.mktmpdir(prefix, base)) } }
  let(:stores) { [] }
  let(:simulator) do
    factory = ->(**parts) { Workspace.build_workflow_engine(**parts).tap { stores << parts[:store] } }
    Workspace::WorkflowSimulator.new(engine_factory: factory, tmpdir: tmpdir)
  end
  let(:approve) { {"correctness" => "approve", "tests" => "approve", "maintainability" => "approve"} }
  let(:reject) { {"correctness" => "comment", "tests" => "approve", "maintainability" => "approve"} }

  after { FileUtils.rm_rf(base) }

  # rpiv-auto-approve-v2's plan review is a scripted round too; v1's plan_review needs no entry.
  let(:plan_approvals) { {"rpiv-auto-approve-v2" => {"plan" => [{"reviews" => {"supportive" => "approve", "skeptical" => "approve", "implementer" => "approve"}}]}} }

  def play(preset, steps)
    definition = PresetSimulation.definition(preset)
    script = Workspace::WorkflowSimScript.parse(JSON.generate("steps" => plan_approvals.fetch(preset, {}).merge(steps)), definition: definition.to_h, source: "#{preset}.yml")
    simulator.call(definition: definition, script: script, inputs: PresetSimulation.inputs(definition))
  end

  def attempts(result, id) = result["steps"].find { |each| each["id"] == id }["attempts"]

  def dispatched(result, id) = result["transitions"].count { |each| each["type"] == "step_dispatching" && each["step"] == id }

  %w[rpiv-auto-approve rpiv-auto-approve-v2].each do |preset|
    describe preset do
      it "completes the run when the first round approves" do
        result = play(preset, "code_review" => [{"reviews" => approve}])

        expect(result["outcome"]).to eq("completed")
        expect(attempts(result, "code_review").map { |each| each["outcome"] }).to eq(["passed"])
        expect(result["transitions"].count { |each| each["type"] == "review_started" && each["step"] == "code_review" }).to eq(1)
      end

      it "stops the run and never completes it when the reviewers write nothing" do
        result = play(preset, {})

        expect(result["outcome"]).not_to eq("completed")
        expect(result["stopped"]).to include("step" => "code_review", "reason" => "review_incomplete")
      end

      it "starts a second code_review attempt after one rejection and completes on its approval" do
        result = play(preset, "code_review" => [{"reviews" => reject}, {"reviews" => approve}])

        expect(result["outcome"]).to eq("completed")
        expect(attempts(result, "code_review").map { |each| each["outcome"] }).to eq(%w[failed passed])
      end

      it "stops after three rejections as review_rejected with the rounds limit, not the run limit" do
        result = play(preset, "code_review" => Array.new(3) { {"reviews" => reject} })

        expect(result["outcome"]).to eq("stopped")
        expect(attempts(result, "code_review").size).to eq(3)
        expect(result["stopped"]).to include("step" => "code_review", "reason" => "review_rejected")
        reason = stores.first.run(Workspace::WorkflowSimulator::RUN_ID).reason_for("code_review")
        expect(reason["details"]).to include("limit" => "rounds")
      end

      it "loops a failing check back through implement and verify, then completes" do
        result = play(preset, "code_review" => [{"check" => "fail", "log" => "1 failure"}, {"reviews" => approve}])

        expect(result["outcome"]).to eq("completed")
        expect([dispatched(result, "implement"), dispatched(result, "verify"), dispatched(result, "code_review")]).to eq([2, 2, 2])
      end

      it "stops a check that fails the same way twice after two code_review attempts and opens no review round" do
        result = play(preset, "code_review" => Array.new(3) { {"check" => "fail", "log" => "still failing"} })

        expect(result["outcome"]).to eq("stopped")
        expect(result["stopped"]).to include("step" => "code_review", "reason" => "failed_check")
        expect(attempts(result, "code_review").size).to eq(2)
        expect(result["transitions"].select { |each| each["step"] == "code_review" }.map { |each| each["type"] }).not_to include("review_started")
      end

      it "stops a check that always fails, each time another way, after three code_review attempts and opens no review round" do
        result = play(preset, "code_review" => (1..3).map { |n| {"check" => "fail", "log" => "#{n} failures"} })

        expect(result["outcome"]).to eq("stopped")
        expect(result["stopped"]).to include("step" => "code_review", "reason" => "failed_check")
        expect(attempts(result, "code_review").size).to eq(3)
        expect(result["transitions"].select { |each| each["step"] == "code_review" }.map { |each| each["type"] }).not_to include("review_started")
      end

      it "does not complete the run while tracked_clean is never met" do
        result = play(preset, "code_review" => Array.new(3) { {"require" => {"tracked_clean" => "fail"}, "reviews" => approve} })

        expect(result["outcome"]).to eq("stopped")
        expect(result["stopped"]).to include("step" => "code_review", "reason" => "failed_check")
        expect([dispatched(result, "implement"), attempts(result, "code_review").size]).to eq([3, 3])
        expect(result["transitions"].select { |each| each["step"] == "code_review" }.map { |each| each["type"] }).not_to include("review_started")
      end

      it "parses with no warnings, so the review rounds fit inside the run's attempts" do
        definition = PresetSimulation.definition(preset)

        expect(definition.warnings).to eq([])
      end
    end
  end
end
