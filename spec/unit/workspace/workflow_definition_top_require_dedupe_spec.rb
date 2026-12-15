require "spec_helper"

RSpec.describe Workspace::WorkflowDefinition do
  it "applies a top-level require entry given twice only once" do
    yaml = "require:\n  - exec: 'true'\n  - exec: 'true'\nsteps:\n  one:\n    prompt: P\n"
    definition = described_class.parse(yaml, id: "demo", source: "global", path: "/defs/demo.yml").to_h

    expect(definition["require"].size).to eq(1)
    expect(definition["steps"].first["require"].map { |entry| entry["exec"] }).to eq([["true"]])
  end
end
