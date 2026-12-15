require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe Workspace::WorkflowSimulator do
  let(:base) { Dir.mktmpdir("wf-sim") }
  let(:made) { [] }
  let(:tmpdir) do
    lambda do |prefix, &block|
      dir = Dir.mktmpdir(prefix, base)
      made << dir
      block.call(dir)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
  let(:max_actions) { described_class::MAX_ACTIONS }
  let(:simulator) { described_class.new(engine_factory: ->(**parts) { Workspace.build_workflow_engine(**parts) }, tmpdir: tmpdir, max_actions: max_actions) }

  after { FileUtils.rm_rf(base) }

  def definition(extra: "", test_extra: "", build_extra: "")
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "demo", source: "file", path: nil)
      schema_version: 1
      id: demo
      title: Demo
      max_attempts: 20
      #{extra}
      steps:
        build:
          prompt: build it
          produces: [build.md]
          #{build_extra}
        test:
          prompt: test it
          produces: [test.md]
          status: {run: "true"}
          on_fail: {goto: build, max: 3#{test_extra}}
    YAML
  end

  def play(text, **options)
    data = options.delete(:definition) || definition
    script = Workspace::WorkflowSimScript.parse(text, definition: data.to_h, source: "s.yml")
    simulator.call(definition: data, script: script, **options)
  end

  def types(result)
    result["transitions"].map { |each| each["type"] }
  end

  it "completes a workflow whose script says nothing, with a plain agent" do
    result = play("steps: {}\n")

    expect(result).to include("outcome" => "completed", "capped" => false, "stopped" => nil)
    expect(result["steps"].map { |step| step["attempts"].map { |each| each["outcome"] } }).to eq([%w[passed], %w[passed]])
    expect(types(result)).to start_with("run_started", "step_dispatching", "step_dispatched", "simulated_agent", "step_passed")
    expect(types(result).last).to eq("run_completed")
  end

  it "loops a failed check back along on_fail until it passes, then stops at a person when the loops run out" do
    passes = play("steps:\n  test:\n    - {check: fail}\n    - {check: fail}\n    - {}\n")
    expect(passes["outcome"]).to eq("completed")
    expect(passes["run"]["loops"]).to eq("test->build" => 2)

    stops = play("steps:\n  test: [{check: fail}, {check: fail}, {check: fail}, {check: fail}]\n")
    expect(stops).to include("outcome" => "stopped", "stopped" => {"step" => "test", "attempt" => 4, "reason" => "failed_check"})
  end

  it "stops an on_fail loop at the third build when build sets max_attempts: 2, rather than a third attempt" do
    capped = definition(build_extra: "max_attempts: 2")

    result = play("steps:\n  test: [{check: fail}, {check: fail}, {check: fail}]\n", definition: capped)

    expect(result["outcome"]).to eq("stopped")
    expect(result["stopped"]).to include("step" => "test", "reason" => "failed_check")
    expect(result["steps"].first["attempts"].size).to eq(2)
  end

  it "passes a step's before: checks, running nothing" do
    result = play("steps: {}\n", definition: definition(build_extra: "before: [{exec: bin/ready}]"))

    expect(result).to include("outcome" => "completed")
    expect(types(result)).not_to include("before_failed")
  end

  describe "a step that fails the same way again" do
    let(:same_logs) { Array.new(15) { {"check" => "fail", "log" => "push refused\n"} } }

    def shipping(ship_extra = "")
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "demo", source: "file", path: nil)
        max_attempts: 12
        steps:
          verify:
            prompt: verify it
          ship:
            prompt: ship it
            status: {run: "true"}
            #{ship_extra}
      YAML
    end

    def ship(attempts, definition) = play(JSON.generate("steps" => {"ship" => attempts}), definition: definition)

    def attempt_counts(result) = result["steps"].to_h { |step| [step["id"], step["attempts"].size] }

    it "stops at the step's second attempt, though the step has no on_fail and the run has attempts left" do
      result = ship(same_logs, shipping)

      expect(result["stopped"]).to eq("step" => "ship", "attempt" => 2, "reason" => "failed_check")
      expect(attempt_counts(result)).to eq("verify" => 2, "ship" => 2)
    end

    it "goes on to the run's max_attempts when the step says on_repeat: continue" do
      result = ship(same_logs, shipping("on_repeat: continue"))

      expect(result["stopped"]).to eq("step" => "ship", "attempt" => 6, "reason" => "failed_check")
      expect(attempt_counts(result)).to eq("verify" => 6, "ship" => 6)
    end

    it "goes on to the run's max_attempts when the log differs each time" do
      result = ship((1..15).map { |n| {"check" => "fail", "log" => "#{n} pushes refused\n"} }, shipping)

      expect(result["stopped"]).to eq("step" => "ship", "attempt" => 6, "reason" => "failed_check")
      expect(attempt_counts(result)).to eq("verify" => 6, "ship" => 6)
    end

    it "completes rpiv-auto-approve after its plan is turned down four times with an empty log and one summary" do
      preset = PresetSimulation.definition("rpiv-auto-approve")
      rejected = Array.new(4) { {"check" => "fail", "log" => "", "report" => "pass", "summary" => "The plan was turned down."} }
      approved = {"correctness" => "approve", "tests" => "approve", "maintainability" => "approve"}

      result = play(JSON.generate("steps" => {"plan_review" => rejected + [{}], "code_review" => [{"reviews" => approved}]}), definition: preset, inputs: PresetSimulation.inputs(preset))

      expect(result).to include("outcome" => "completed", "stopped" => nil)
      expect(result["run"]["loops"]).to eq("plan_review->plan" => 4)
    end
  end

  it "fails a step the agent reports as failed, with the agent's code" do
    result = play("steps:\n  build:\n    - {report: fail, summary: stuck, code: no_luck}\n", definition: definition)
    failed = result["transitions"].find { |each| each["type"] == "step_failed" }

    expect(failed).to include("step" => "build", "cause" => "reported")
    expect(result["steps"].first["attempts"].first).to include("outcome" => "failed", "code" => "no_luck")
  end

  it "stops at a turn that ended without its files" do
    result = play("steps:\n  build:\n    - {writes: []}\n")

    expect(result).to include("outcome" => "stopped")
    expect(result["stopped"]).to include("step" => "build", "reason" => "turn_ended_incomplete")
  end

  it "waits out an on_fail backoff by moving the simulated time, the same way every time" do
    data = definition(test_extra: ", backoff: 2m")
    text = "steps:\n  test:\n    - {check: fail}\n"
    first = play(text, definition: data)
    second = play(text, definition: data)

    wait = first["transitions"].find { |each| each["type"] == "simulated_wait" }
    expect(wait["at"]).to eq(122)
    expect(types(first)).to include("step_retry_started")
    expect(first["transitions"]).to eq(second["transitions"])
  end

  it "holds the run before an attempt that would go past the token budget" do
    data = definition(extra: "budget: {tokens: 50000}")
    result = play("steps:\n  build: [{tokens: 30000}, {tokens: 30000}]\n  test: [{check: fail}]\n", definition: data)

    expect(result["outcome"]).to eq("stopped")
    expect(result["stopped"]["reason"]).to eq("budget_spent")
    expect(result["budget"]).to include("used" => 60000, "allowance" => 50000, "spent" => true)
    expect(types(result)).to include("budget_spent")
  end

  it "pauses during a step, ends its turn while paused, and unpauses to start the next step" do
    result = play("steps:\n  build: [{pause: \"hold on\", unpause: true}]\n")

    expect(result["outcome"]).to eq("completed")
    expect(types(result)).to include("run_paused", "run_unpaused")
    expect(types(result).index("run_paused")).to be < types(result).index("run_unpaused")
    expect(result["transitions"].find { |each| each["type"] == "run_paused" }["text"]).to eq("hold on")
  end

  it "does not look up a pause for a step with no attempt yet" do
    data = definition
    script = Workspace::WorkflowSimScript.parse("steps:\n  build: [{pause: true}]\n", definition: data.to_h, source: "s.yml")
    pending_start = Class.new(SimpleDelegator) do
      def initialize(engine, store)
        super(engine)
        @store = store
      end

      def start(**args)
        started = super
        @store.change(started["id"]) do |read|
          hash = read.thawed
          step = hash["steps"][hash["current"]]
          step["state"] = "pending"
          step["attempts"] = []
          Workspace::WorkflowRun.from_h(hash)
        end
        started
      end
    end
    factory = ->(**parts) { pending_start.new(Workspace.build_workflow_engine(**parts), parts.fetch(:store)) }
    simulator = described_class.new(engine_factory: factory, tmpdir: tmpdir, max_actions: max_actions)

    result = simulator.call(definition: data, script: script)

    expect(result["actions"]).to eq(0)
    expect(types(result)).not_to include("run_paused")
  end

  it "stops a paused run when the script does not unpause" do
    result = play("steps:\n  build: [{pause: true}]\n")

    expect(result["outcome"]).to eq("stopped")
    expect(types(result)).to include("run_paused")
    expect(types(result)).not_to include("run_unpaused")
  end

  context "with a cap of 1 action" do
    let(:max_actions) { 1 }

    it "ends at the action cap and says so" do
      result = play("steps: {}\n")

      expect(result).to include("outcome" => "capped", "capped" => true, "max_actions" => 1, "actions" => 1)
    end
  end

  it "records on each attempt row whether its line started a new conversation" do
    result = play("steps: {}\n", definition: definition(build_extra: "context: continue"))

    expect(result["steps"].map { |step| step["attempts"].map { |each| each["fresh"] } }).to eq([[false], [true]])
  end

  it "records an engine refusal as the end of the simulation" do
    data = Workspace::WorkflowDefinition.parse(<<~YAML, id: "gated", source: "file", path: nil)
      schema_version: 1
      id: gated
      title: Gated
      max_attempts: 1
      steps:
        draft:
          prompt: draft
          produces: [draft.md]
          gate: approve
    YAML
    result = play("steps:\n  draft: [{gate: reject}]\n", definition: data)

    expect(result["outcome"]).to eq("stopped")
    expect(result["transitions"].last).to include("type" => "simulated_refused", "code" => "attempts_spent")
  end

  it "takes input values from the script and from the call, the call winning" do
    data = Workspace::WorkflowDefinition.parse(<<~YAML, id: "asks", source: "file", path: nil)
      schema_version: 1
      id: asks
      title: Asks
      inputs:
        task: {required: true}
      steps:
        only:
          prompt: do {{inputs.task}}
          produces: [out.md]
    YAML
    expect(play("inputs: {task: from script}\n", definition: data)["outcome"]).to eq("completed")
    expect { play("steps: {}\n", definition: data) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("input_required") }
    expect(play("inputs: {task: a}\n", definition: data, inputs: {"task" => "b"})["outcome"]).to eq("completed")
  end

  describe "a step with skip_when" do
    let(:skipping) do
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "skips", source: "file", path: nil)
        schema_version: 1
        id: skips
        title: Skips
        inputs:
          verify: {}
        steps:
          build:
            prompt: build it
            produces: [build.md]
          verify:
            prompt: verify it
            produces: [verify.md]
            skip_when: {verify: ["off"]}
            skip_reason: verification is off
          ship:
            prompt: ship it
            produces: [ship.md]
      YAML
    end

    it "skips the step when the script's input matches: no attempt, a step_skipped line, and the run completes past it" do
      result = play('inputs: {verify: "off"}', definition: skipping)

      expect(result).to include("outcome" => "completed", "inputs" => include("verify" => "off"))
      rows = result["steps"].to_h { |step| [step["id"], step] }
      expect(rows["verify"]).to include("state" => "skipped", "attempts" => [])
      expect(rows.values_at("build", "ship").map { |step| step["state"] }).to eq(%w[passed passed])
      skipped = result["transitions"].select { |each| each["type"] == "step_skipped" }
      expect(skipped.size).to eq(1)
      expect(skipped.first).to include("step" => "verify", "reason" => "verification is off", "input" => "verify", "value" => "off")
      expect(result["transitions"].select { |each| each["type"] == "simulated_agent" }.map { |each| each["step"] }).to eq(%w[build ship])
    end

    it "skips on an input given to the call, which wins over the script's" do
      result = play('inputs: {verify: "on"}', definition: skipping, inputs: {"verify" => "off"})

      expect(result["steps"].find { |step| step["id"] == "verify" }).to include("state" => "skipped", "attempts" => [])
    end

    it "runs the step when the input does not match" do
      result = play('inputs: {verify: "on"}', definition: skipping)

      expect(result["outcome"]).to eq("completed")
      expect(result["steps"].map { |step| step["state"] }).to eq(%w[passed passed passed])
      expect(result["transitions"].map { |each| each["type"] }).not_to include("step_skipped")
    end
  end

  describe "a last step with skip_when on an empty input" do
    let(:queued) do
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "queued", source: "file", path: nil)
        schema_version: 1
        id: queued
        title: Queued
        inputs:
          queue: {required: false}
        steps:
          list:
            prompt: list it
            produces: [list.md]
          enqueue:
            prompt: queue it
            produces: [enqueue.json]
            skip_when: {queue: [""]}
            skip_reason: no queue was named
      YAML
    end

    it "skips the step and completes the run when the input is left out" do
      result = play("steps: {}\n", definition: queued)

      expect(result["outcome"]).to eq("completed")
      expect(result["steps"].find { |step| step["id"] == "enqueue" }).to include("state" => "skipped", "attempts" => [])
    end

    it "runs the step when the input is given" do
      result = play("steps: {}\n", definition: queued, inputs: {"queue" => "main"})

      expect(result["outcome"]).to eq("completed")
      expect(result["steps"].map { |step| step["state"] }).to eq(%w[passed passed])
    end
  end

  it "keeps everything in one temporary directory that is gone afterwards, and touches no real state" do
    home = Dir.mktmpdir("wf-sim-home")
    saved = ENV.to_h
    ENV["HOME"] = home
    before = Dir.glob(File.join(home, "**", "*"), File::FNM_DOTMATCH).sort
    play("steps:\n  test: [{check: fail}, {}]\n")

    expect(Dir.glob(File.join(home, "**", "*"), File::FNM_DOTMATCH).sort).to eq(before)
    expect(made.size).to eq(1)
    expect(File.exist?(made.first)).to be false
    expect(Dir.children(base)).to eq([])
  ensure
    ENV.replace(saved)
    FileUtils.rm_rf(home)
  end

  it "removes the temporary directory when the engine refuses the start" do
    expect { play("steps: {}\n", inputs: {"nope" => "x"}) }.to raise_error(Workspace::UsageError)
    expect(Dir.children(base)).to eq([])
  end

  describe "a fan_out group" do
    let(:fixture) { File.read(File.join(PROJECT_ROOT, "spec", "fixtures", "workflows", "fan_out.yml")) }
    # The fixture's group runs in the default mode, `subagents`; the pane-path specs pin `process_separation`,
    # where each sibling is dispatched into a pane of its own.
    let(:grouped) { Workspace::WorkflowDefinition.parse(fixture, id: "fan_out", source: "file", path: nil) }
    let(:separate) do
      Workspace::WorkflowDefinition.parse(fixture.sub("    fan_out:", "    execution_mode: process_separation\n    fan_out:"),
        id: "fan_out", source: "file", path: nil)
    end

    def play_grouped(text, definition: grouped)
      play(text, definition: definition, inputs: {"task" => "t"})
    end

    def rows(result, type)
      result["transitions"].select { |each| each["type"] == type }.map { |each| each.slice("step", "attempt", "pane", "cause") }
    end

    it "starts every sibling at once, the first in the run's pane and each after it in a new one, and starts report once all passed" do
      result = play_grouped("steps: {}\n", definition: separate)

      expect(result).to include("outcome" => "completed", "stopped" => nil)
      expect(rows(result, "step_dispatching")).to eq([
        {"step" => "plan", "attempt" => 1, "pane" => "%sim", "cause" => "first"},
        {"step" => "lint", "attempt" => 1, "pane" => "%sim", "cause" => "next_step"},
        {"step" => "test", "attempt" => 1, "pane" => "%sim-2", "cause" => "next_step"},
        {"step" => "docs", "attempt" => 1, "pane" => "%sim-3", "cause" => "next_step"},
        {"step" => "report", "attempt" => 1, "pane" => "%sim", "cause" => "next_step"}
      ])
      # The siblings' turns end one at a time in the group's order, and report waits for the last.
      turns = result["transitions"].select { |each| each["type"] == "simulated_agent" }.map { |each| each["step"] }
      expect(turns).to eq(%w[plan lint test docs report])
    end

    it "runs a subagents group's siblings in the run pane's own session, still in the group's order" do
      result = play_grouped("steps: {}\n")

      expect(result).to include("outcome" => "completed", "stopped" => nil)
      expect(rows(result, "step_dispatching")).to eq([
        {"step" => "plan", "attempt" => 1, "pane" => "%sim", "cause" => "first"},
        {"step" => "lint", "attempt" => 1, "pane" => "%sim", "cause" => "next_step"},
        {"step" => "test", "attempt" => 1, "pane" => "%sim", "cause" => "next_step"},
        {"step" => "docs", "attempt" => 1, "pane" => "%sim", "cause" => "next_step"},
        {"step" => "report", "attempt" => 1, "pane" => "%sim", "cause" => "next_step"}
      ])
      turns = result["transitions"].select { |each| each["type"] == "simulated_agent" }.map { |each| each["step"] }
      expect(turns).to eq(%w[plan lint test docs report])
    end

    it "defers a sibling's failure until the others drain, then applies its on_fail move inside the group" do
      budgeted = Workspace::WorkflowDefinition.parse(fixture.sub("    fan_out:", "    execution_mode: process_separation\n    fan_out:").sub("steps:", "budget: {tokens: 1000}\nsteps:"), id: "fan_out", source: "file", path: nil)

      result = play_grouped("steps:\n  checks:\n    lint: [{tokens: 5}]\n    test: [{report: fail, tokens: 7}]\n", definition: budgeted)

      expect(result).to include("outcome" => "completed")
      expect(result["run"]["loops"]).to eq("test->lint" => 1)
      types = result["transitions"].map { |each| [each["type"], each["step"]] }
      failed = types.index(["step_failed", "test"])
      expect(types.index(["step_passed", "docs"])).to be > failed
      expect(types.index(["step_retry_started", nil])).to be > types.index(["step_passed", "docs"])
      expect(rows(result, "step_dispatching").drop(4).first(2)).to eq([
        {"step" => "lint", "attempt" => 2, "pane" => "%sim", "cause" => "loop"},
        {"step" => "test", "attempt" => 2, "pane" => "%sim-2", "cause" => "next_step"}
      ])
      test = result["steps"].find { |each| each["id"] == "test" }
      expect(test["attempts"].map { |each| each["outcome"] }).to eq(%w[failed passed])
      # Each sibling's tokens are its own attempt's, whichever sibling the cursor is on when it ends.
      expect(result["budget"]).to include("used" => 12, "allowance" => 1000)
    end

    it "stops at the join with the failed sibling's reason once its move leaves the group" do
      result = play_grouped("steps:\n  checks:\n    lint: [{report: fail}]\n")

      expect(result).to include("outcome" => "stopped", "stopped" => {"step" => "lint", "attempt" => 1, "reason" => "failed_check"})
      expect(result["steps"].to_h { |each| [each["id"], each["state"]] }).to eq("plan" => "passed", "lint" => "failed", "test" => "passed", "docs" => "passed", "report" => "pending")
    end

    it "decides a sibling's gate while its group is under way, naming the sibling" do
      gated = Workspace::WorkflowDefinition.parse(File.read(File.join(PROJECT_ROOT, "spec", "fixtures", "workflows", "fan_out.yml")).sub("produces: [test.md]", "produces: [test.md]\n        gate: approve"),
        id: "fan_out", source: "file", path: nil)

      result = play_grouped("steps: {}\n", definition: gated)

      expect(result).to include("outcome" => "completed")
      person = result["transitions"].select { |each| each["type"] == "simulated_person" }
      expect(person).to match([include("action" => "approve", "step" => "test", "attempt" => 1)])

      rejected = play_grouped("steps:\n  checks:\n    test: [{gate: reject}, {}]\n", definition: gated)

      expect(rejected).to include("outcome" => "completed")
      person = rejected["transitions"].select { |each| each["type"] == "simulated_person" }
      expect(person).to match([include("action" => "reject", "step" => "test", "attempt" => 1), include("action" => "approve", "step" => "test", "attempt" => 2)])
      expect(rejected["steps"].find { |each| each["id"] == "test" }["attempts"].size).to eq(2)
    end

    it "runs rpiv-auto-approve's three reviewers again after its tally rejects and plan revises, and passes the tally on round 2" do
      preset = PresetSimulation.definition("rpiv-auto-approve")
      script = Workspace::WorkflowSimScript.parse("steps:\n  plan_review:\n    - {check: fail, log: \"skeptic rejected\\n\"}\n    - {}\n  code_review:\n    - {reviews: {correctness: approve, tests: approve, maintainability: approve}}\n", definition: preset.to_h, source: "s.yml")

      result = simulator.call(definition: preset, script: script, inputs: PresetSimulation.inputs(preset))

      expect(result).to include("outcome" => "completed", "stopped" => nil)
      expect(result["run"]["loops"]).to eq("plan_review->plan" => 1)
      reviewers = %w[review_supportive review_skeptical review_implementer]
      steps = result["steps"].to_h { |each| [each["id"], each["attempts"].map { |attempt| attempt["outcome"] }] }
      expect(steps.values_at("plan", *reviewers, "plan_review")).to eq([%w[passed passed]] * 4 + [%w[failed passed]])
      looped = rows(result, "step_dispatching").drop_while { |row| row["cause"] != "loop" }
      expect(looped.map { |row| row.values_at("step", "attempt", "cause") }).to eq([
        ["plan", 2, "loop"], ["review_supportive", 2, "next_step"], ["review_skeptical", 2, "next_step"],
        ["review_implementer", 2, "next_step"], ["plan_review", 2, "next_step"], ["implement", 1, "next_step"], ["verify", 1, "next_step"], ["code_review", 1, "next_step"]
      ])
      # Round 2 types into the reviewers' own panes from round 1, making none.
      by_step = rows(result, "step_dispatching").select { |row| reviewers.include?(row["step"]) }.group_by { |row| row["step"] }
      expect(by_step.values.map { |each| each.map { |row| row["pane"] }.uniq.size }).to eq([1, 1, 1])
    end
  end
end

RSpec.describe Workspace::WorkflowSimulator, "against the engine's own rules" do
  let(:max_actions) { described_class::MAX_ACTIONS }
  let(:simulator) { described_class.new(engine_factory: ->(**parts) { Workspace.build_workflow_engine(**parts) }, max_actions: max_actions) }

  def definition(text)
    Workspace::WorkflowDefinition.parse(text, id: "demo", source: "file", path: nil)
  end

  def play(data, script_text, **options)
    script = Workspace::WorkflowSimScript.parse(script_text, definition: data.to_h, source: "s.yml")
    simulator.call(definition: data, script: script, **options)
  end

  let(:loop_definition) do
    definition(<<~YAML)
      schema_version: 1
      id: demo
      title: Demo
      max_attempts: 20
      inputs:
        task: {}
      steps:
        build:
          prompt: build
          produces: [build.md]
        test:
          prompt: test
          produces: [test.md]
          status: {run: "true"}
          require:
            - commits: 1
            - nonempty: test.md
          on_fail: {goto: build, max: 3}
    YAML
  end

  it "does not count a file an earlier attempt left as written again" do
    result = play(loop_definition, "steps:\n  test: [{check: fail}]\n  build: [{}, {writes: []}]\n")

    expect(result["outcome"]).to eq("stopped")
    expect(result["stopped"]).to include("step" => "build", "attempt" => 2, "reason" => "turn_ended_incomplete")
  end

  it "answers the engine's check outcomes: timeout, error and a failing proof" do
    timeout = play(loop_definition, "steps:\n  test: [{check: timeout}]\n")
    expect(timeout["steps"].last["attempts"].first).to include("code" => "check_timed_out")
    error = play(loop_definition, "steps:\n  test: [{check: error}]\n")
    expect(error["steps"].last["attempts"].first).to include("code" => "check_error")
    proof = play(loop_definition, "steps:\n  test: [{require: {nonempty: fail}}]\n")
    expect(proof["steps"].last["attempts"].first).to include("code" => "require_nonempty")
    both = play(loop_definition, "steps:\n  test: [{require: {commits: pass, nonempty: pass}}]\n")
    expect(both["outcome"]).to eq("completed")
  end

  it "uses a reject's note and reports the inputs the run used, the call's winning" do
    gated = definition("schema_version: 1\nid: demo\ntitle: D\nmax_attempts: 5\ninputs:\n  task: {}\nsteps:\n  one:\n    prompt: p\n    produces: [a.md]\n    gate: approve\n")
    result = play(gated, "inputs: {task: from script}\nsteps:\n  one: [{gate: reject, note: too big}]\n", inputs: {"task" => "from call"})

    expect(result["transitions"].find { |each| each["type"] == "gate_rejected" }).to include("note" => "too big")
    expect(result["inputs"]).to eq("task" => "from call")
    expect(play(gated, "inputs: {task: from script}\n")["inputs"]).to eq("task" => "from script")
  end

  context "with a cap of 0 actions" do
    let(:max_actions) { 0 }

    it "does not count the attempt in progress against the budget when it is cut off" do
      data = definition("schema_version: 1\nid: demo\ntitle: D\nbudget: {tokens: 10}\nsteps:\n  one:\n    prompt: p\n    produces: [a.md]\n")
      result = play(data, "steps: {}\n")

      expect(result["outcome"]).to eq("capped")
      expect(result["budget"]).to include("counted" => 0, "uncounted" => 0)
    end
  end

  it "answers one error, not a backtrace, for files that can't both exist" do
    data = definition("schema_version: 1\nid: demo\ntitle: D\nsteps:\n  one:\n    prompt: p\n    produces: [x, x/y]\n")

    expect { play(data, "steps: {}\n") }.to raise_error(Workspace::Error) { |e|
      expect(e.code).to eq("invalid_workflow")
      expect(e.details).to include("workflow" => "demo")
    }
  end

  it "stubs the repository the engine reads" do
    expect(described_class::SimGit.new.worktree_branch("anywhere")).to eq("simulation")
    expect(described_class::SimGuard.new.head("anywhere")).to be_nil
  end

  describe Workspace::WorkflowSimulator::SimRequire do
    let(:script) { Workspace::WorkflowSimScript.parse("steps:\n  t: [{require: {commits: fail, nonempty: fail}}]\n", definition: {"id" => "d", "inputs" => {}, "steps" => [{"id" => "t", "require" => [{"commits" => 1}, {"nonempty" => "f"}]}]}, source: "s") }
    let(:step) { {"id" => "t", "require" => [{"commits" => 1}, {"nonempty" => "f"}]} }

    it "answers the first failing proof from the entry it is asked to start at, as proven" do
      first = described_class.new(script, Workspace::WorkflowSimulator::SimGuard.new).check(step: step, attempt: {"n" => 1})
      later = described_class.new(script, Workspace::WorkflowSimulator::SimGuard.new).check(step: step, attempt: {"n" => 1}, from: 1)

      expect(first).to include("proof" => "commits", "code" => "require_commits", "unproven" => false)
      expect(later).to include("proof" => "nonempty")
      expect(described_class.new(script, Workspace::WorkflowSimulator::SimGuard.new).check(step: step, attempt: {"n" => 1}, from: 2)).to be_nil
    end

    describe "exec entries" do
      let(:execs) { [{"commits" => 1}, {"exec" => ["a"], "timeout" => 300}, {"exec" => ["b"], "timeout" => 300}] }
      let(:step) { {"id" => "t", "require" => execs} }

      def script_for(require_text)
        Workspace::WorkflowSimScript.parse("steps:\n  t: [{require: #{require_text}}]\n", definition: {"id" => "d", "inputs" => {}, "steps" => [step]}, source: "s")
      end

      def ask(script, from: 0)
        described_class.new(script, Workspace::WorkflowSimulator::SimGuard.new).check(step: step, attempt: {"n" => 1}, from: from)
      end

      it "gives the i-th exec entry the i-th answer, so the second can fail while the first passes" do
        script = script_for("{exec: [pass, fail]}")
        expect(ask(script)).to include("proof" => "exec", "code" => "require_exec", "index" => 2, "detail" => "the script says exec entry 2 of 2 fails")
        expect(ask(script, from: 2)).to include("proof" => "exec")
        expect(ask(script, from: 3)).to be_nil
      end

      it "passes when the failing answer belongs to an entry before where it starts" do
        expect(ask(script_for("{exec: [fail, pass]}"), from: 2)).to be_nil
      end

      it "applies a bare value to every exec entry" do
        script = script_for("{exec: fail}")
        expect(ask(script, from: 2)).to include("proof" => "exec")
      end

      it "refuses a list whose length differs from the step's exec count" do
        expect { script_for("{exec: [pass]}") }.to raise_error(Workspace::Error) { |e|
          expect(e.code).to eq("invalid_script")
          expect(e.details["problems"].join).to match(/exec lists 1 answer, but the step has 2 exec entries/)
        }
      end
    end
  end

  describe "a reviewed step" do
    let(:reviewed) do
      Workspace::WorkflowDefinition.parse(<<~YAML, id: "demo", source: "file", path: nil)
        schema_version: 1
        id: demo
        title: Demo
        reviewers:
          skeptic: {prompt: Find what is wrong.}
          builder: {prompt: Check it can be built.}
        steps:
          design:
            prompt: design it
            produces: [design.md]
            review:
              from: [skeptic, builder]
              need: 2
              must: [skeptic]
          build:
            prompt: build it
            produces: [build.md]
      YAML
    end

    def types(result) = result["transitions"].map { |each| each["type"] }

    def reviews_of(result)
      result["steps"].first["attempts"].last["reviews"].map { |each| each.values_at("reviewer", "verdict", "counted") }
    end

    it "passes the step on the approvals the script gives, and lists them" do
      result = play(reviewed, "steps:\n  design: [{reviews: {skeptic: approve, builder: approve}}]\n")

      expect(result).to include("outcome" => "completed")
      expect(types(result)).to include("review_started", "simulated_reviewers", "review_ended", "step_passed")
      expect(reviews_of(result)).to eq([["skeptic", "approve", true], ["builder", "approve", true]])
    end

    it "runs the step again when a reviewer it must have rejects, and passes it when the next attempt's round approves" do
      result = play(reviewed, "steps:\n  design:\n    - {reviews: {skeptic: comment, builder: approve}}\n    - {reviews: {skeptic: approve, builder: approve}}\n")

      expect(result).to include("outcome" => "completed")
      expect(types(result)).to include("review_retry")
      attempts = result["steps"].first["attempts"]
      expect(attempts.map { |each| each["outcome"] }).to eq(%w[failed passed])
      expect(attempts.first["reviews"].map { |each| each.values_at("reviewer", "verdict", "counted") }).to eq([["skeptic", "comment", true], ["builder", "approve", true]])
      expect(reviews_of(result)).to eq([["skeptic", "approve", true], ["builder", "approve", true]])
    end

    it "stops review_rejected once six rounds, the default max_rounds, comment" do
      rejected = "    - {reviews: {skeptic: comment, builder: approve}}\n" * 6
      result = play(reviewed, "steps:\n  design:\n#{rejected}")

      expect(result).to include("outcome" => "stopped", "stopped" => {"step" => "design", "attempt" => 6, "reason" => "review_rejected"})
      expect(result["steps"].first["attempts"].map { |each| each["outcome"] }).to eq(["failed"] * 6)
      expect(types(result).count("review_retry")).to eq(5)
    end

    it "stops review_incomplete when a reviewer is left out of the map" do
      result = play(reviewed, "steps:\n  design: [{reviews: {skeptic: approve}}]\n")

      expect(result["stopped"]).to include("step" => "design", "reason" => "review_incomplete")
      expect(result["outcome"]).to eq("stopped")
      expect(reviews_of(result).last).to eq(["builder", nil, false])
    end

    it "stops review_incomplete when the script gives no reviews at all" do
      expect(play(reviewed, "steps: {}\n")["stopped"]).to include("reason" => "review_incomplete")
    end

    it "treats an empty reviews map as none: no reviewer writes" do
      result = play(reviewed, "steps:\n  design: [{reviews: {}}]\n")

      expect(result["stopped"]).to include("reason" => "review_incomplete")
    end

    it "keeps the revision when revision_changes is false" do
      result = play(reviewed, "steps:\n  design: [{reviews: {skeptic: approve, builder: approve}, revision_changes: false}]\n")

      expect(result["outcome"]).to eq("completed")
    end

    it "stops review_stale when the script says the revision changed under the round" do
      result = play(reviewed, "steps:\n  design: [{reviews: {skeptic: approve, builder: approve}, revision_changes: true}]\n")

      expect(result["stopped"]).to include("step" => "design", "reason" => "review_stale")
    end

    it "runs only a missing reviewer again in the same round, writing what reruns gives, and counts the earlier verdict" do
      result = play(reviewed, "steps:\n  design: [{reviews: {skeptic: approve}, reruns: [{builder: approve}]}]\n")

      expect(result["outcome"]).to eq("completed")
      expect(types(result)).to include("review_rerun")
      expect(result["transitions"].find { |each| each["type"] == "simulated_reviewers" && each["rerun"] }).to include("rerun" => 1, "reviews" => {"builder" => "approve"})
      expect(reviews_of(result)).to eq([["skeptic", "approve", true], ["builder", "approve", true]])
    end

    it "shows each reviewer's prompt as its first line, capped, and the imported library reviewer's prompt for a host that brings one in" do
      base = Dir.mktmpdir("wf-lib")
      library = File.join(base, "steps", "verify.yml")
      FileUtils.mkdir_p(File.dirname(library))
      File.write(library, "reviewers:\n  skeptic:\n    prompt: |\n      Doubt the tests of this change, and say plainly which claim in the write-up has no proof behind it at all.\n      Second line.\nsteps:\n  verify:\n    prompt: Run it.\n    produces: [verify.md]\n    review: [skeptic]\n")
      lookup = ->(name, layer:) { {"path" => library, "layer" => "global", "searched" => [], "shadows" => []} if name == "verify" }
      host = Workspace::WorkflowDefinition.parse("steps:\n  verify:\n    import: verify\n", id: "host", source: "global", path: File.join(base, "host.yml"), import_lookup: lookup)

      result = play(host, "steps:\n  verify: [{reviews: {skeptic: approve}}]\n")
      shown = result["steps"].first["attempts"].last["reviews"].first["prompt"]

      FileUtils.rm_rf(base)
      expect(shown).to eq("Doubt the tests of this change, and say plainly which claim in the write-up h...")
      expect(shown.length).to eq(80)
      expect(play(reviewed, "steps:\n  design: [{reviews: {skeptic: approve, builder: approve}}]\n")["steps"].first["attempts"].last["reviews"].map { |each| each["prompt"] })
        .to eq(["Find what is wrong.", "Check it can be built."])
    end

    it "stops review_incomplete once the reruns the definition's redeliver allows leave a reviewer missing" do
      result = play(reviewed, "steps:\n  design: [{reviews: {skeptic: approve}, reruns: #{Array.new(10) { {} }.to_json}}]\n")

      expect(result["stopped"]).to include("reason" => "review_incomplete")
      expect(types(result).count("review_rerun")).to eq(10)
    end

    it "stops review_no_change when the retry after a rejection changed nothing the review reads, spending no round" do
      result = play(reviewed, "steps:\n  design:\n    - {reviews: {skeptic: comment, builder: approve}}\n    - {unchanged: true}\n")

      expect(result).to include("outcome" => "stopped", "stopped" => {"step" => "design", "attempt" => 2, "reason" => "review_no_change"})
      expect(types(result)).to include("review_no_change")
      expect(types(result).count("review_started")).to eq(2)
      expect(types(result).count("simulated_reviewers")).to eq(1)
    end
  end

  # calc-05's shape: a read-only plan under guard: unchanged, then two committing steps with no on_fail. A fix that
  # edited but did not commit used to loop to reproduce (nothing new to commit, so it failed too) and on to the
  # guarded plan, which then stops head_moved.
  describe "a committing step's first require failure" do
    let(:cascade) do
      definition("schema_version: 1\nid: demo\ntitle: D\nmax_attempts: 10\nsteps:\n" \
        "  plan:\n    prompt: p\n    produces: [plan.md]\n    guard: unchanged\n" \
        "  reproduce:\n    prompt: p\n    require:\n      - commits: 1\n" \
        "  fix:\n    prompt: p\n    require:\n      - commits: 1\n")
    end

    def attempts_by_step(result)
      result["steps"].to_h { |step| [step["id"], step["attempts"].size] }
    end

    it "retries the step itself, never reaching the steps before" do
      result = play(cascade, "steps:\n  fix: [{require: {commits: fail}}, {}]\n")

      expect(result).to include("outcome" => "completed")
      expect(attempts_by_step(result)).to eq("plan" => 1, "reproduce" => 1, "fix" => 2)
      expect(result["run"]["loops"]).to eq("fix->fix" => 1)
    end

    it "goes back one step only when the retry fails its require too" do
      result = play(cascade, "steps:\n  fix: [{require: {commits: fail}}, {require: {commits: fail}}, {}]\n")

      expect(result).to include("outcome" => "completed")
      expect(attempts_by_step(result)).to eq("plan" => 1, "reproduce" => 2, "fix" => 3)
      expect(result["run"]["loops"]).to eq("fix->fix" => 1, "fix->reproduce" => 1)
    end
  end

  # The shipped presets' commit loop: a committing step's failure goes back to a read-only step before it. Once the
  # commits proof has passed, a `guard: unchanged` step finds the commit and stops; `guard: config` lets it rerun.
  describe "a failure after a commit that loops back to a guarded step" do
    def looped(guard)
      definition("schema_version: 1\nid: demo\ntitle: D\nmax_attempts: 10\nsteps:\n" \
        "  plan:\n    prompt: p\n    produces: [plan.md]\n    guard: #{guard}\n" \
        "  implement:\n    prompt: p\n    status: {run: \"true\"}\n    require:\n      - commits: 1\n")
    end

    let(:script) { "steps:\n  implement: [{check: fail}, {}]\n" }

    it "stops head_moved under guard: unchanged" do
      result = play(looped("unchanged"), script)

      expect(result).to include("outcome" => "stopped")
      expect(result["stopped"]).to include("step" => "plan", "attempt" => 2)
      expect(result["steps"].first["attempts"].last).to include("code" => "head_moved")
    end

    it "reruns the step and finishes under guard: config" do
      result = play(looped("config"), script)

      expect(result).to include("outcome" => "completed")
      expect(result["steps"].to_h { |step| [step["id"], step["attempts"].size] }).to eq("plan" => 2, "implement" => 2)
      expect(result["run"]["loops"]).to eq("implement->plan" => 1)
    end
  end

  it "stubs a guard that finds head_moved only under unchanged, once a commits proof has passed" do
    guard = described_class::SimGuard.new
    script = Workspace::WorkflowSimScript.parse("steps: {}\n", definition: {"id" => "d", "inputs" => {}, "steps" => [{"id" => "t", "require" => [{"commits" => 1}]}]}, source: "s")
    expect(guard.check("tree", {}, "unchanged")).to be_nil

    described_class::SimRequire.new(script, guard).check(step: {"id" => "t", "require" => [{"commits" => 1}]}, attempt: {"n" => 1})

    expect(guard.check("tree", {}, "unchanged")).to eq("code" => "head_moved", "paths" => [], "base_sha" => described_class::SimGuard::BASE_SHA, "head" => described_class::SimGuard::HEAD_SHA)
    expect(guard.check("tree", {}, "config")).to be_nil
  end

  describe "a later step that changes what an earlier step protects" do
    def protecting(*extra)
      definition("schema_version: 1\nid: demo\ntitle: D\nmax_attempts: 10\nsteps:\n" \
        "  plan:\n    prompt: p\n    produces: [plan.md]\n    protect: [plan.md]\n" \
        "  tests:\n    prompt: p\n    require:\n      - commits: 1\n    protect: {committed: [tests]}\n" \
        "  implement:\n    prompt: p\n    produces: [impl.md]\n#{extra.join}")
    end

    def attempt_of(result, step)
      result["steps"].find { |each| each["id"] == step }["attempts"].last
    end

    it "stops with protected_changed when a step edits the approved artifact" do
      result = play(protecting, "steps:\n  implement: [{edits: [plan.md]}]\n")

      expect(result).to include("outcome" => "stopped")
      expect(result["stopped"]).to include("step" => "implement", "attempt" => 1)
      expect(attempt_of(result, "implement")).to include("code" => "protected_changed")
      expect(result["transitions"].map { |each| each["type"] }).to include("protected_recorded")
      expect(result["transitions"].find { |each| each["type"] == "simulated_agent" && each["step"] == "implement" }).to include("edited" => ["plan.md"])
    end

    it "stops with protected_changed when a step edits a test an earlier step committed" do
      result = play(protecting, "steps:\n  tests: [{commits: [spec/a_spec.rb]}]\n  implement: [{edits_committed: [spec/a_spec.rb]}]\n")

      expect(result["stopped"]).to include("step" => "implement")
      expect(attempt_of(result, "implement")).to include("code" => "protected_changed")
      recorded = result["transitions"].find { |each| each["type"] == "protected_recorded" && each["step"] == "tests" }
      expect(recorded.to_s).to include("spec/a_spec.rb")
    end

    it "does not protect a committed file that matches no glob" do
      result = play(protecting, "steps:\n  tests: [{commits: [notes.txt]}]\n  implement: [{edits_committed: [notes.txt]}]\n")

      expect(result).to include("outcome" => "completed")
    end

    it "completes when nothing protected is touched" do
      result = play(protecting, "steps:\n  tests: [{commits: [spec/a_spec.rb]}]\n")

      expect(result).to include("outcome" => "completed")
    end
  end

  it "answers committed_paths from the commits made in the range" do
    script = Workspace::WorkflowSimScript.parse("steps:\n  t: [{commits: [a]}]\n", definition: {"id" => "d", "inputs" => {}, "steps" => [{"id" => "t"}]}, source: "s")
    guard = described_class::SimGuard.new(script)
    zero = guard.head("tree")
    guard.commit!(["b", "a"])
    one = guard.head("tree")
    guard.commit!(["c"])

    expect(guard.committed_paths("tree", from: zero, to: one)).to eq(["a", "b"])
    expect(guard.committed_paths("tree", from: zero, to: guard.head("tree"))).to eq(["a", "b", "c"])
    expect(guard.committed_paths("tree", from: "nope", to: one)).to be_nil
    expect(described_class::SimGuard.new.head("tree")).to be_nil
  end

  it "simulates a step whose exec proof uses {{changed.tests}} and a program that is not installed" do
    exec_definition = definition("schema_version: 1\nid: demo\ntitle: D\nmax_attempts: 10\nsteps:\n  build:\n    prompt: p\n    produces: [b.md]\n    require:\n      - exec: \"nosuchprog_zz -- {{changed.tests}}\"\n")

    result = play(exec_definition, "steps: {}\n")
    expect(result["outcome"]).to eq("completed")

    retried = play(exec_definition, "steps:\n  build: [{require: {exec: fail}}, {}]\n")
    expect(retried["steps"].first["attempts"].first).to include("code" => "require_exec")
    expect(retried).to include("outcome" => "completed")

    failed = play(exec_definition, "steps:\n  build: [{require: {exec: fail}}, {require: {exec: fail}}]\n")
    expect(failed["steps"].first["attempts"].map { |each| each["code"] }).to eq(%w[require_exec require_exec])
    expect(failed).to include("outcome" => "stopped")
  end
end

RSpec.describe Workspace::WorkflowSimulator::SimChecker, "default log" do
  let(:dir) { Dir.mktmpdir("wf-sim-checker") }
  let(:script) { Workspace::WorkflowSimScript.parse("steps: {}\n", definition: {"steps" => [{"id" => "verify"}]}, source: "s.yml") }

  after { FileUtils.rm_rf(dir) }

  def signature_of(attempt, checker: described_class.new(script))
    log = File.join(dir, "verify.#{attempt}.check.log")
    checker.call(log: log)
    Workspace::WorkflowFailureSignature.new.of({"code" => "failed_check", "exit_code" => 1, "log" => log}, summary: nil)
  end

  it "names the step and attempt, so two attempts give different signatures" do
    first = signature_of(1)
    second = signature_of(2)

    expect(File.read(File.join(dir, "verify.2.check.log"))).to eq("simulated check, attempt 2 of verify\n")
    expect(first["digest"]).not_to eq(second["digest"])
  end

  it "gives the same signature to the same log: written twice" do
    scripted = Workspace::WorkflowSimScript.parse(
      "steps:\n  verify:\n    - {check: fail, log: same}\n    - {check: fail, log: same}\n",
      definition: {"steps" => [{"id" => "verify", "status" => {"run" => "true"}}]}, source: "s.yml"
    )
    checker = described_class.new(scripted)

    expect(signature_of(1, checker: checker)["digest"]).to eq(signature_of(2, checker: checker)["digest"])
  end
end

RSpec.describe Workspace::WorkflowSimulator, "playing a retry: check route and a before: check" do
  let(:base) { Dir.mktmpdir("wf-sim") }
  let(:tmpdir) do
    lambda do |prefix, &block|
      dir = Dir.mktmpdir(prefix, base)
      block.call(dir)
    ensure
      FileUtils.rm_rf(dir)
    end
  end
  let(:simulator) { described_class.new(engine_factory: ->(**parts) { Workspace.build_workflow_engine(**parts) }, tmpdir: tmpdir) }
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
          before:
            - exec: ready
          status: {run: "true", report_code: true}
          on_fail:
            goto: setup
            max: 1
            routes:
              flaky: {retry: check, max: 2}
              before_failed: stop
    YAML
  end

  after { FileUtils.rm_rf(base) }

  def play(text)
    script = Workspace::WorkflowSimScript.parse(text, definition: definition.to_h, source: "s.yml")
    simulator.call(definition: definition, script: script)
  end

  def events(result, type)
    result["transitions"].select { |each| each["type"] == type }
  end

  it "finishes with one attempt when a check prints code: flaky twice and then passes" do
    result = play("steps:\n  verify: [{check: [fail, fail, pass], check_code: flaky}]\n")

    expect(result["outcome"]).to eq("completed")
    expect(result["steps"].find { |each| each["id"] == "verify" }["attempts"].map { |each| each["outcome"] }).to eq(%w[passed])
    expect(events(result, "check_retried").map { |each| each.slice("attempt", "code", "count", "max") })
      .to eq([{"attempt" => 1, "code" => "flaky", "count" => 1, "max" => 2}, {"attempt" => 1, "code" => "flaky", "count" => 2, "max" => 2}])
    expect(result["run"]["loops"]).to eq("verify#flaky" => 2)
  end

  it "falls back to the plain on_fail once the route's max is spent" do
    result = play("steps:\n  verify: [{check: [fail, fail, fail], check_code: flaky}, {}]\n")

    expect(events(result, "check_retried").size).to eq(2)
    expect(result["outcome"]).to eq("completed")
    expect(result["steps"].find { |each| each["id"] == "verify" }["attempts"].map { |each| each["outcome"] }).to eq(%w[failed passed])
  end

  it "answers each run of a list from its own position, a scalar for the first run only, and ends a failing run's log with its code" do
    parse = ->(text) { Workspace::WorkflowSimScript.parse(text, definition: definition.to_h, source: "s.yml") }
    scalar = described_class::SimChecker.new(parse.call("steps:\n  verify: [{check: fail, log: 'out'}]\n"))
    listed = described_class::SimChecker.new(parse.call("steps:\n  verify: [{check: [fail, pass, fail], check_code: [flaky, other_one, last_one]}]\n"))
    Dir.mktmpdir do |dir|
      path = ->(run) { File.join(dir, (run > 1) ? "verify.1.check.#{run}.log" : "verify.1.check.log") }

      expect([scalar.call(log: path.call(1)), scalar.call(log: path.call(2))]).to eq([{exit_code: 1, timed_out: false}, {exit_code: 0, timed_out: false}])
      expect(listed.call(log: path.call(1))).to eq(exit_code: 1, timed_out: false)
      expect(listed.call(log: path.call(2))).to eq(exit_code: 0, timed_out: false)
      expect(listed.call(log: path.call(3))).to eq(exit_code: 1, timed_out: false)
      expect(File.read(path.call(1))).to end_with("\ncode: flaky\n")
      expect(File.read(path.call(2))).to eq("simulated check, attempt 1 of verify, run 2\n")
      expect(File.read(path.call(3))).to end_with("\ncode: last_one\n")
    end
  end

  it "stops with before_failed, types nothing and spends no attempt when a before: entry fails" do
    result = play("steps:\n  verify: [{before: [fail]}]\n")

    expect(result["outcome"]).to eq("stopped")
    expect(result["stopped"]).to eq("step" => "verify", "attempt" => nil, "reason" => "failed_check")
    expect(result["steps"].find { |each| each["id"] == "verify" }["attempts"]).to eq([])
    expect(events(result, "before_failed").map { |each| each.slice("step", "entry", "exit_code") }).to eq([{"step" => "verify", "entry" => 1, "exit_code" => 1}])
    expect(events(result, "step_dispatched").map { |each| each["step"] }).to eq(["setup"])
  end

  it "runs a step whose before: entries all pass as it always did" do
    result = play("steps:\n  verify: [{before: [pass]}]\n")

    expect(result["outcome"]).to eq("completed")
    expect(events(result, "before_failed")).to be_empty
  end
end
