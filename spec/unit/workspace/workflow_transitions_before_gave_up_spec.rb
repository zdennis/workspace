require "spec_helper"

RSpec.describe Workspace::WorkflowTransitions, ".gave_up?" do
  def stopped_by_before(on_fail: nil, routes: nil)
    plan = {"id" => "plan"}
    plan["on_fail"] = on_fail if on_fail
    plan["on_fail_routes"] = routes if routes
    reason = {"code" => "failed_check", "details" => {"step" => "plan", "cause" => "before", "code" => "before_failed", "entry" => 1, "exit_code" => 1, "timed_out" => false}}
    {"current" => "plan", "state" => "waiting", "reason" => reason, "definition" => {"max_attempts" => 3, "steps" => [plan, {"id" => "build"}]},
     "steps" => {"plan" => {"state" => "failed", "attempts" => []}, "build" => {"state" => "pending", "attempts" => []}}}
  end

  it "gives up on a before: verdict whatever the plain on_fail says, since it never applies to a before: failure" do
    expect(described_class.gave_up?(stopped_by_before(on_fail: "stop"))).to be(true)
    expect(described_class.gave_up?(stopped_by_before(on_fail: {"goto" => "build", "max" => 1, "except" => ["before"]}))).to be(true)
  end

  it "leaves a before: failure to a person when its own route says stop" do
    expect(described_class.gave_up?(stopped_by_before(routes: {"before_failed" => "stop"}))).to be(false)
  end
end
