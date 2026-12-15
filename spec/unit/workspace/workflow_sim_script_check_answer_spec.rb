require "spec_helper"

RSpec.describe Workspace::WorkflowSimScript do
  let(:definition) do
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "demo", source: "file", path: nil).to_h
      schema_version: 1
      id: demo
      title: Demo
      steps:
        test:
          prompt: test
          status: {run: "true"}
    YAML
  end

  def problems(text)
    described_class.parse(text, definition: definition, source: "s.yml")
    raise "no error"
  rescue Workspace::Error => e
    e.details["problems"]
  end

  it "refuses a check with no answer" do
    expect(problems("steps:\n  test:\n    - {check: null}\n").join).to include("check must be one of")
  end

  it "refuses a check given as a mapping" do
    expect(problems("steps:\n  test:\n    - {check: {}}\n").join).to include("check must be one of")
  end
end
