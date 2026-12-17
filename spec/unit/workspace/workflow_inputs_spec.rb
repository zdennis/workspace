require "spec_helper"

RSpec.describe Workspace::WorkflowInputs do
  let(:data) do
    {"id" => "demo",
     "inputs" => {
       "task" => {"required" => true, "description" => "what to do"},
       "topic" => {"required" => false, "pattern" => "[a-z]+"}
     }}
  end

  it "returns every declared input as a string, unset ones empty" do
    expect(described_class.check(data, {task: "go"})).to eq("task" => "go", "topic" => "")
  end

  it "treats nil inputs as none given" do
    expect { described_class.check(data, nil) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("input_required") }
  end

  it "refuses an undeclared input as a usage error naming the declared ones" do
    expect { described_class.check(data, {"task" => "x", "nope" => "1"}) }
      .to raise_error(Workspace::UsageError, 'Workflow demo has no input "nope" (inputs: task, topic).')
  end

  it "says none when the workflow declares no inputs" do
    expect { described_class.check({"id" => "bare", "inputs" => {}}, {"a" => "1"}) }
      .to raise_error(Workspace::UsageError, /\(inputs: none\)\./)
  end

  it "refuses a blank required input with input_required and its description" do
    expect { described_class.check(data, {"task" => "  "}) }.to raise_error(Workspace::Error) { |e|
      expect(e.message).to eq("Workflow demo needs input task. Pass --input task=VALUE.")
      expect(e.code).to eq("input_required")
      expect(e.details).to eq("workflow" => "demo", "inputs" => [{"name" => "task", "description" => "what to do"}])
    }
  end

  it "refuses a value that misses its pattern without echoing it" do
    expect { described_class.check(data, {"task" => "x", "topic" => "Bad Value"}) }.to raise_error(Workspace::Error) { |e|
      expect(e.code).to eq("invalid_input")
      expect(e.message).to eq("Input topic of workflow demo does not match its pattern [a-z]+.")
      expect(e.message).not_to include("Bad Value")
      expect(e.details).to eq("workflow" => "demo", "input" => "topic", "pattern" => "[a-z]+")
    }
  end

  it "refuses a value longer than the limit even when it would match" do
    long = "a" * (described_class::INPUT_VALUE_LIMIT + 1)
    expect { described_class.check(data, {"task" => "x", "topic" => long}) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_input") }
  end

  it "passes an empty value for a patterned input" do
    expect(described_class.check(data, {"task" => "x", "topic" => ""})).to include("topic" => "")
  end

  it "treats a pattern that is not a valid regexp as a mismatch" do
    bad = {"id" => "demo", "inputs" => {"t" => {"pattern" => "("}}}
    expect { described_class.check(bad, {"t" => "x"}) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_input") }
  end

  describe ".problems" do
    it "names an unknown, a missing and a mismatched input, in that order, without the value" do
      expect(described_class.problems(data, {"topic" => "Bad Value", "nope" => "secret"})).to eq([
        'Workflow demo has no input "nope" (inputs: task, topic).',
        "Workflow demo needs input task.",
        "Input topic of workflow demo does not match its pattern [a-z]+."
      ])
    end

    it "names every unknown input" do
      expect(described_class.problems(data, {"task" => "x", "one" => "1", "two" => "2"})).to eq([
        'Workflow demo has no input "one" (inputs: task, topic).',
        'Workflow demo has no input "two" (inputs: task, topic).'
      ])
    end

    it "names every missing and every mismatched input" do
      many = {"id" => "demo", "inputs" => {
        "a" => {"required" => true}, "b" => {"required" => true},
        "c" => {"pattern" => "[a-z]+"}, "d" => {"pattern" => "("}
      }}
      expect(described_class.problems(many, {"c" => "1", "d" => "x"})).to eq([
        "Workflow demo needs input a.",
        "Workflow demo needs input b.",
        "Input c of workflow demo does not match its pattern [a-z]+.",
        "Input d of workflow demo does not match its pattern (."
      ])
    end

    it "is empty for good inputs, symbol names included" do
      expect(described_class.problems(data, {task: "go", topic: "abc"})).to eq([])
    end

    it "reads a blank required value, and no inputs at all, as missing" do
      expect(described_class.problems(data, {"task" => "  "})).to eq(["Workflow demo needs input task."])
      expect(described_class.problems(data, nil)).to eq(["Workflow demo needs input task."])
    end

    it "names a value that is not UTF-8 text once instead of raising" do
      expect(described_class.problems(data, {"task" => "\xff", "topic" => "\xE9".b})).to eq([
        "Input task of workflow demo is not valid UTF-8 text.",
        "Input topic of workflow demo is not valid UTF-8 text."
      ])
    end

    it "leaves every sentence alone when fix_hints is off, the default" do
      expect(described_class.problems(data, {"topic" => "Bad Value", "nope" => "1"}, fix_hints: false)).to eq([
        'Workflow demo has no input "nope" (inputs: task, topic).',
        "Workflow demo needs input task.",
        "Input topic of workflow demo does not match its pattern [a-z]+."
      ])
      expect(described_class.problems(data, {"task" => "  "}, fix_hints: false)).to eq(["Workflow demo needs input task."])
    end

    it "names the fix on each missing-required sentence when fix_hints is on" do
      many = {"id" => "demo", "inputs" => {"a" => {"required" => true}, "b" => {"required" => true}}}
      expect(described_class.problems(data, nil, fix_hints: true)).to eq(["Workflow demo needs input task. Pass --input task=VALUE."])
      expect(described_class.problems(many, nil, fix_hints: true)).to eq([
        "Workflow demo needs input a. Pass --input a=VALUE.",
        "Workflow demo needs input b. Pass --input b=VALUE."
      ])
    end

    it "does not change the other problem kinds when fix_hints is on" do
      expect(described_class.problems(data, {"topic" => "Bad Value", "nope" => "1"}, fix_hints: true)).to eq([
        'Workflow demo has no input "nope" (inputs: task, topic).',
        "Workflow demo needs input task. Pass --input task=VALUE.",
        "Input topic of workflow demo does not match its pattern [a-z]+."
      ])
      expect(described_class.problems(data, {"task" => "\xff"}, fix_hints: true)).to eq([
        "Input task of workflow demo is not valid UTF-8 text."
      ])
    end
  end
end
