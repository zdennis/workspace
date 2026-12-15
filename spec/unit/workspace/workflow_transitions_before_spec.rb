require "spec_helper"

RSpec.describe Workspace::WorkflowTransitions, "before: failures" do
  let(:failure) { described_class.before_failure("entry" => 1, "program" => "bin/ready", "exit_code" => 3, "timed_out" => false, "log" => "/a/steps/build.before-1.x.log") }

  def run(routes: nil, on_fail: nil, loops: {}, max_attempts: 20, attempts: [])
    build = {"id" => "build", "prompt" => "Build.", "before" => [{"exec" => ["bin/ready"], "timeout" => 60}]}
    build["on_fail_routes"] = routes if routes
    build["on_fail"] = on_fail if on_fail
    {"id" => "wr_1", "current" => "build", "loops" => loops,
     "definition" => {"id" => "flow", "max_attempts" => max_attempts, "steps" => [{"id" => "plan", "prompt" => "Plan."}, build]},
     "steps" => {"plan" => {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed"}]}, "build" => {"state" => "pending", "attempts" => attempts}}}
  end

  describe ".before_failure" do
    it "is a failure with cause before and the engine's code before_failed" do
      expect(failure).to eq("cause" => "before", "entry" => 1, "program" => "bin/ready", "exit_code" => 3, "timed_out" => false,
        "log" => "/a/steps/build.before-1.x.log", "code" => "before_failed", "code_source" => "engine")
    end

    it "keeps an error and leaves out what the result did not have" do
      expect(described_class.before_failure("entry" => 2, "program" => "bin/x", "timed_out" => false, "error" => "no checker is available", "other" => 1))
        .to eq("cause" => "before", "entry" => 2, "program" => "bin/x", "timed_out" => false, "error" => "no checker is available", "code" => "before_failed", "code_source" => "engine")
    end
  end

  describe ".before_failure_move" do
    it "stops when no route names before_failed, whatever the plain on_fail would do" do
      expect(described_class.before_failure_move(run, failure)).to eq(kind: :stop)
      expect(described_class.before_failure_move(run(on_fail: {"goto" => "plan", "max" => 3}), failure)).to eq(kind: :stop)
      expect(described_class.before_failure_move(run(routes: {"no_commit" => {"retry" => "step", "max" => 1}}), failure)).to eq(kind: :stop)
    end

    it "takes a goto or retry: step route on its own edge" do
      expect(described_class.before_failure_move(run(routes: {"before_failed" => {"goto" => "plan", "max" => 2}}), failure))
        .to eq(kind: :loop, edge: "build->plan#before_failed", to: "plan", count: 1, wait: nil, max: 2, context: nil, log_tail: nil, route: "before_failed")
      expect(described_class.before_failure_move(run(routes: {"before_failed" => {"retry" => "step", "max" => 1}}), failure))
        .to include(kind: :loop, edge: "build->build#before_failed", to: "build", count: 1)
    end

    it "stops on a stop route, naming it" do
      expect(described_class.before_failure_move(run(routes: {"before_failed" => "stop"}), failure)).to eq(kind: :stop, route: "before_failed")
    end

    it "stops once the route's max is spent, never falling to the plain on_fail" do
      spent = run(routes: {"before_failed" => {"retry" => "step", "max" => 1}}, on_fail: {"goto" => "plan", "max" => 3}, loops: {"build->build#before_failed" => 1})

      expect(described_class.before_failure_move(spent, failure)).to eq(kind: :stop)
    end

    it "stops a route loop when the run's attempts are spent" do
      spent = run(routes: {"before_failed" => {"goto" => "plan", "max" => 3}}, max_attempts: 1)

      expect(described_class.before_failure_move(spent, failure)).to eq(kind: :stop, route: "before_failed")
    end

    it "does not stop for earlier attempts that repeated, since this failure has no attempt" do
      signed = ->(n) { {"n" => n, "outcome" => "failed", "failure_signature" => {"digest" => "same"}} }
      repeated = run(routes: {"before_failed" => {"retry" => "step", "max" => 1}}, attempts: [signed.call(1), signed.call(2), signed.call(3)])

      expect(described_class.before_failure_move(repeated, failure)).to include(kind: :loop)
    end
  end
end
