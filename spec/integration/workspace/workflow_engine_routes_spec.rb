require "spec_helper"
require "tmpdir"
require "fileutils"

# A retry: check route's re-checks, played through the simulator over a real engine. The other acceptance criteria
# live elsewhere: `workflow validate` on routes through the real CLI is
# spec/system/workspace/workflow_routes_validate_cli_spec.rb, a failing before: check typing nothing and spending no
# attempt is workflow_engine_before_spec.rb, and the shipped presets staying the same is
# workflow_definition_presets_spec.rb and the golden specs.
RSpec.describe "on_fail routes end to end" do
  describe "a retry: check route played in the simulator" do
    let(:base) { Dir.mktmpdir("wf-routes") }
    let(:tmpdir) do
      lambda do |prefix, &block|
        dir = Dir.mktmpdir(prefix, base)
        block.call(dir)
      ensure
        FileUtils.rm_rf(dir)
      end
    end
    let(:simulator) { Workspace::WorkflowSimulator.new(engine_factory: ->(**parts) { Workspace.build_workflow_engine(**parts) }, tmpdir: tmpdir) }
    let(:definition) do
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "demo", source: "file", path: nil)
        schema_version: 1
        id: demo
        title: Demo
        max_attempts: 10
        steps:
          setup:
            prompt: set up
            produces: [setup.md]
          verify:
            prompt: verify it
            produces: [verify.md]
            status: {run: "true", report_code: true}
            on_fail:
              goto: setup
              max: 1
              routes:
                flaky: {retry: check, max: 2}
      YAML
    end

    after { FileUtils.rm_rf(base) }

    def play(text)
      script = Workspace::WorkflowSimScript.parse(text, definition: definition.to_h, source: "s.yml")
      simulator.call(definition: definition, script: script)
    end

    def events(result, type) = result["transitions"].select { |each| each["type"] == type }

    def outcomes(result, id) = result["steps"].find { |each| each["id"] == id }["attempts"].map { |each| each["outcome"] }

    def retried(result) = events(result, "check_retried").map { |each| each.slice("attempt", "count", "max") }

    it "runs a check that prints code: flaky again with no new attempt, at most max times, then takes the plain on_fail" do
      result = play("steps:\n  verify: [{check: [fail, fail, fail], check_code: flaky}, {}]\n")

      expect(retried(result)).to eq([{"attempt" => 1, "count" => 1, "max" => 2}, {"attempt" => 1, "count" => 2, "max" => 2}])
      expect(outcomes(result, "verify")).to eq(%w[failed passed])
      expect(events(result, "check_retried").map { |each| each["attempt"] }.uniq).to eq([1])
      expect(events(result, "step_looped").map { |each| each.slice("from", "to", "count") }).to eq([{"from" => "verify", "to" => "setup", "count" => 1}])
      expect(result["outcome"]).to eq("completed")
    end

    it "gives the attempt a plain on_fail loops back into its own max re-checks" do
      result = play("steps:\n  verify: [{check: [fail, fail, fail], check_code: flaky}, {check: [fail, fail, pass], check_code: flaky}]\n")

      expect(retried(result)).to eq([
        {"attempt" => 1, "count" => 1, "max" => 2}, {"attempt" => 1, "count" => 2, "max" => 2},
        {"attempt" => 2, "count" => 1, "max" => 2}, {"attempt" => 2, "count" => 2, "max" => 2}
      ])
      expect(outcomes(result, "verify")).to eq(%w[failed passed])
      expect(result["outcome"]).to eq("completed")
    end
  end
end
