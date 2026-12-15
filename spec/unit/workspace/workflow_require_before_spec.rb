require "spec_helper"

RSpec.describe Workspace::WorkflowRequire, "#run_before" do
  let(:checker) { RecordingChecker.new(result: result) }
  let(:result) { {exit_code: 0, timed_out: false, error: nil} }
  let(:branch) { "feature" }
  let(:guard) { instance_double(Workspace::WorkflowGuard, branch: branch) }
  let(:run) do
    {"id" => "wr_1", "workspace" => "app", "worktree" => "/work/app", "artifacts_dir" => "/work/app/.workflow/wr_1", "current" => "build",
     "base_sha" => "b" * 40, "inputs" => {"task" => "T-1"}}
  end

  subject(:requirer) { described_class.new(guard: guard, notes_dir_of: ->(_) {}, checker: checker) }

  def entry(*argv, timeout: 60) = {"exec" => argv, "timeout" => timeout}

  it "fills in the placeholders a run has with no attempt and runs the program with no shell in the checkout, under the entry's timeout" do
    found = requirer.run_before(run: run, entry: entry("bin/ready", "{{checkout}}", "{{run}}", "{{workspace}}", "{{run.base_sha}}", "{{branch}}", "{{inputs.task}}", timeout: 45), index: 1)

    call = checker.calls.first.last
    expect(call).to include(cwd: "/work/app", timeout: 45, log: %r{\A/work/app/\.workflow/wr_1/steps/build\.before-2\.\h{8}\.log\z})
    expect(call[:env]).to include("WORKSPACE_RUN_ID" => "wr_1", "WORKSPACE_CHANGED_FILES" => nil, "WORKSPACE_RUN_CHANGED_FILES" => nil, "WORKSPACE_CHANGED_TESTS" => nil)
    expect(found).to eq("entry" => 2, "program" => "bin/ready", "log" => call[:log], "timed_out" => false, "exit_code" => 0)
  end

  it "passes the rendered argv to the checker" do
    seen = []
    checker = lambda do |argv:, **|
      seen << argv
      {exit_code: 0, timed_out: false}
    end
    described_class.new(guard: guard, notes_dir_of: ->(_) {}, checker: checker).run_before(run: run, entry: entry("bin/ready", "{{branch}}", "--task={{inputs.task}}"), index: 0)

    expect(seen).to eq([["bin/ready", "feature", "--task=T-1"]])
  end

  it "uses the default timeout when the entry has none" do
    requirer.run_before(run: run, entry: {"exec" => ["bin/ready"]}, index: 0)

    expect(checker.calls.first.last).to include(timeout: Workspace::WorkflowDefinition::BEFORE_DEFAULT_TIMEOUT)
  end

  context "when the program exits non-zero" do
    let(:result) { {exit_code: 3, timed_out: false, error: nil} }

    it "answers its exit code" do
      expect(requirer.run_before(run: run, entry: entry("bin/ready"), index: 0)).to include("exit_code" => 3, "timed_out" => false)
    end
  end

  context "when the program runs past its time" do
    let(:result) { {exit_code: nil, timed_out: true, error: nil} }

    it "answers timed_out with no exit code" do
      found = requirer.run_before(run: run, entry: entry("bin/ready"), index: 0)

      expect(found).to include("timed_out" => true)
      expect(found).not_to have_key("exit_code")
    end
  end

  context "when git can't say which branch is checked out" do
    let(:branch) { nil }

    it "runs nothing for a template naming {{branch}} and says why" do
      found = requirer.run_before(run: run, entry: entry("bin/ready", "{{branch}}"), index: 0)

      expect(checker.calls).to be_empty
      expect(found).to include("entry" => 1, "error" => "git could not say which branch is checked out")
    end
  end

  it "answers an error with no checker" do
    found = described_class.new(guard: guard, notes_dir_of: ->(_) {}).run_before(run: run, entry: entry("bin/ready"), index: 0)

    expect(found).to include("error" => "no checker is available")
    expect(found).not_to have_key("exit_code")
  end

  it "answers an error when the log can't be opened" do
    failing = ->(**) { raise Errno::EACCES, "steps" }

    found = described_class.new(guard: guard, notes_dir_of: ->(_) {}, checker: failing).run_before(run: run, entry: entry("bin/ready"), index: 0)

    expect(found).to include("error" => /Errno::EACCES/)
  end
end
