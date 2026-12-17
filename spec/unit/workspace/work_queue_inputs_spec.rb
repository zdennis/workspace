# frozen_string_literal: true

require "spec_helper"
require "workspace/work_queue_inputs"

RSpec.describe Workspace::WorkQueueInputs do
  let(:definition) do
    {"id" => "demo",
     "inputs" => {
       "task" => {"required" => true, "description" => "what to do"},
       "topic" => {"required" => true, "pattern" => "[a-z]+"}
     }}
  end

  def problems(spec, definition: self.definition)
    described_class.problems(spec: spec, definition: definition)
  end

  it "is empty for a satisfied spec" do
    expect(problems({"workflow" => "demo", "prompt" => "Do it", "inputs" => {"topic" => "abc"}})).to eq([])
  end

  it "names a missing required input with the fix" do
    expect(problems({"workflow" => "demo", "prompt" => "Do it", "inputs" => nil})).to eq([
      "Workflow demo needs input topic. Pass --input topic=VALUE."
    ])
  end

  it "seeds a whitespace-only prompt too, which stays missing" do
    expect(problems({"workflow" => "demo", "prompt" => "  ", "inputs" => {"topic" => "abc"}})).to eq([
      "Workflow demo needs input task. Pass --input task=VALUE."
    ])
  end

  it "lets given inputs keep the task name from being seeded" do
    expect(problems({"workflow" => "demo", "prompt" => "Do it", "inputs" => {"task" => "  ", "topic" => "abc"}})).to eq([
      "Workflow demo needs input task. Pass --input task=VALUE."
    ])
  end

  it "relaxes every required input when the item names a ref, without touching the definition" do
    expect(problems({"workflow" => "demo", "ref" => "origin/main", "prompt" => "Do it", "inputs" => nil})).to eq([])
    expect(definition["inputs"]["task"]["required"]).to eq(true)
  end

  it "treats an empty ref as no ref, and judges the prompt path instead" do
    expect(problems({"workflow" => "demo", "ref" => "", "prompt" => "Do it", "inputs" => nil})).to eq([
      "Workflow demo needs input topic. Pass --input topic=VALUE."
    ])
  end

  it "still judges an unknown input name on a ref item" do
    expect(problems({"workflow" => "demo", "ref" => "origin/main", "inputs" => {"nope" => "1"}})).to eq([
      'Workflow demo has no input "nope" (inputs: task, topic).'
    ])
  end

  it "still judges a pattern mismatch on a ref item" do
    expect(problems({"workflow" => "demo", "ref" => "main", "inputs" => {"topic" => "Bad Value"}})).to eq([
      "Input topic of workflow demo does not match its pattern [a-z]+."
    ])
  end

  it "does not seed task from the prompt on a ref item" do
    expect(problems({"workflow" => "demo", "ref" => "main", "prompt" => "Do it", "inputs" => nil})).to eq([])
  end

  it "flags a prompt on a workflow that declares no task input" do
    bare = {"id" => "bare", "inputs" => {"topic" => {"required" => true}}}
    expect(problems({"workflow" => "bare", "prompt" => "Do it", "inputs" => {"topic" => "abc"}}, definition: bare)).to eq([
      'workflow bare has no input "task", so the task\'s text would be lost'
    ])
  end

  it "does not flag a nil prompt on a workflow that declares no task input" do
    bare = {"id" => "bare", "inputs" => {"topic" => {"required" => true}}}
    expect(problems({"workflow" => "bare", "inputs" => {"topic" => "abc"}}, definition: bare)).to eq([])
  end

  it "flags an unknown input name" do
    expect(problems({"workflow" => "demo", "prompt" => "Do it", "inputs" => {"nope" => "1", "topic" => "abc"}})).to eq([
      'Workflow demo has no input "nope" (inputs: task, topic).'
    ])
  end

  it "flags a pattern mismatch" do
    expect(problems({"workflow" => "demo", "prompt" => "Do it", "inputs" => {"topic" => "1"}})).to eq([
      "Input topic of workflow demo does not match its pattern [a-z]+."
    ])
  end
end
