require "spec_helper"

RSpec.describe Workspace::WorkflowRunSummary do
  def usage(input, output = 0) = {"input_tokens" => input, "output_tokens" => output, "cache_creation_input_tokens" => 0, "cache_read_input_tokens" => 5_000}

  def pack(ref) = {"ref" => ref, "sha256" => "sha-#{ref}"}

  def agent(model) = {"kind" => "claude", "version" => "2.1", "model" => model}

  def attempt(n, outcome, **rest) = {"n" => n, "outcome" => outcome, "usage" => usage(100, 50), "agent" => agent("opus")}.merge(rest)

  def run(steps:, state: "completed", extra: {})
    {"id" => "wr_1", "schema_version" => 1, "workflow" => "rpiv", "definition_sha256" => "def-sha", "definition" => {"version" => 3},
     "workspace" => "app", "project" => "app", "created_at" => "2026-10-30T09:00:00Z", "started_at" => "2026-10-30T09:00:01Z",
     "ended_at" => "2026-10-30T10:00:00Z", "state" => state, "steps" => steps}.merge(extra)
  end

  def build(hash, resumes: {}, **rest) = described_class.build(hash, resumes: resumes, **rest)

  it "summarises one realistic completed run, whole" do
    round = {"pane" => "%9", "agent" => agent("sonnet"), "usage" => usage(10), "packs" => [pack("play/review")]}
    stored = run(steps: {
      "research" => {"state" => "passed", "attempts" => [attempt(1, "passed", "packs" => [pack("play/a")])]},
      "plan" => {"state" => "passed", "attempts" => [
        attempt(1, "failed", "code" => "check_failed", "packs" => [pack("play/a")]),
        attempt(2, "passed", "packs" => [pack("play/a"), pack("play/b")], "rounds" => [round])
      ]}
    })

    expect(build(stored, resumes: {"plan" => 2, nil => 1}, workspace_version: "0.240.0")).to eq(
      "id" => "wr_1", "schema_version" => 1, "workflow" => "rpiv", "definition_sha256" => "def-sha", "definition_version" => 3,
      "workspace_version" => "0.240.0",
      "packs" => [pack("play/a"), pack("play/b"), pack("play/review")],
      "workspace" => "app", "project" => "app", "created_at" => "2026-10-30T09:00:00Z", "started_at" => "2026-10-30T09:00:01Z",
      "ended_at" => "2026-10-30T10:00:00Z", "outcome" => "completed", "failure" => nil, "cancelled_by" => nil,
      "attempts" => 3, "resumes" => 3, "tokens" => 150 * 3 + 10, "models" => %w[opus sonnet],
      "steps" => [
        {"id" => "research", "attempts" => 1, "failure_codes" => {}, "tokens" => 150, "tokens_uncounted" => 0},
        {"id" => "plan", "attempts" => 2, "failure_codes" => {"check_failed" => 1}, "tokens" => 150 + 160, "tokens_uncounted" => 0}
      ],
      "merge_commit" => nil
    )
  end

  it "starts with the id" do
    expect(build(run(steps: {})).keys.first).to eq("id")
  end

  it "records a failed run's failure without its cause text" do
    stored = run(state: "failed", steps: {"build" => {"attempts" => [attempt(1, "failed", "code" => "exit_1")]}},
      extra: {"failure" => {"step" => "build", "attempt" => 1, "code" => "exit_1", "cause" => "free text"}})

    summary = build(stored)

    expect(summary).to include("outcome" => "failed", "failure" => {"step" => "build", "attempt" => 1, "code" => "exit_1"})
    expect(JSON.generate(summary)).not_to include("free text")
  end

  it "records who cancelled a cancelled run" do
    expect(build(run(state: "cancelled", steps: {}, extra: {"cancelled_by" => "person"}))).to include("outcome" => "cancelled", "cancelled_by" => "person")
  end

  it "reads a missing usage as nil and counts it as uncounted" do
    stored = run(steps: {"plan" => {"attempts" => [attempt(1, "passed", "usage" => nil)]}})

    expect(build(stored)).to include("tokens" => nil, "steps" => [include("tokens" => nil, "tokens_uncounted" => 1)])
  end

  it "adds what is counted and says what is not" do
    stored = run(steps: {"plan" => {"attempts" => [attempt(1, "passed"), attempt(2, "passed", "usage" => nil)]}})

    expect(build(stored)["steps"]).to eq([{"id" => "plan", "attempts" => 2, "failure_codes" => {}, "tokens" => 150, "tokens_uncounted" => 1}])
  end

  it "counts fan-out siblings that share usage once" do
    shared = attempt(1, "passed", "usage" => nil, "usage_shared" => {"step" => "a", "attempt" => 1})
    stored = run(steps: {"a" => {"attempts" => [attempt(1, "passed")]}, "b" => {"attempts" => [shared]}})

    expect(build(stored)).to include("tokens" => 150, "steps" => [include("tokens" => 150), {"id" => "b", "attempts" => 1, "failure_codes" => {}, "tokens" => nil, "tokens_uncounted" => 0}])
  end

  it "still counts the review rounds of a sibling whose own usage is shared" do
    counted = attempt(1, "passed", "usage" => nil, "usage_shared" => {"step" => "a", "attempt" => 1}, "rounds" => [{"pane" => "%9", "usage" => usage(10)}])
    uncounted = attempt(2, "passed", "usage" => nil, "usage_shared" => {"step" => "a", "attempt" => 1}, "rounds" => [{"pane" => "%9", "usage" => nil}])

    expect(build(run(steps: {"b" => {"attempts" => [counted, uncounted]}}))["steps"]).to eq([{"id" => "b", "attempts" => 2, "failure_codes" => {}, "tokens" => 10, "tokens_uncounted" => 1}])
  end

  it "reads unknown resumes as nil, and none as 0" do
    expect(build(run(steps: {}), resumes: nil)["resumes"]).to be_nil
    expect(build(run(steps: {}), resumes: {})["resumes"]).to eq(0)
  end

  it "leaves out an attempt that was never delivered" do
    stored = run(steps: {"plan" => {"attempts" => [attempt(1, "not_delivered", "usage" => nil), attempt(2, "passed")]}})

    expect(build(stored)).to include("attempts" => 1, "tokens" => 150)
  end

  it "reads an old run with no packs, agent or definition version" do
    stored = run(steps: {"plan" => {"attempts" => [{"n" => 1, "outcome" => "passed", "usage" => usage(1)}]}}, extra: {"definition" => {}})

    expect(build(stored)).to include("packs" => [], "models" => [], "definition_version" => nil, "workspace_version" => nil, "tokens" => 1)
  end

  it "takes a total for resumes and keeps the run's own merge commit" do
    expect(build(run(steps: {}, extra: {"merge_commit" => "abc123"}), resumes: 4)).to include("resumes" => 4, "merge_commit" => "abc123")
  end

  it "reads a run with no steps" do
    expect(build({"id" => "wr_2"})).to include("id" => "wr_2", "attempts" => 0, "tokens" => nil, "steps" => [], "packs" => [], "models" => [])
  end
end
