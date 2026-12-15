require "spec_helper"

RSpec.describe Workspace::WorkflowAlerts do
  let(:sent) { [] }
  let(:settings) { {notify: "notify-me", workflow: %w[gate failed stalled finished]} }
  let(:alert_config) { instance_double(Workspace::AlertConfig, for_workspace: settings) }
  subject(:alerts) { described_class.new(alert_config: alert_config, spawner: ->(_argv, env, _log) { sent << env }, error_output: StringIO.new) }

  def sibling_run(current: "lint", gates: [], failed: [])
    ids = %w[lint spec]
    definition = {"steps" => ids.map { |id| {"id" => id, "group" => "checks"} }}
    steps = ids.to_h do |id|
      state = {"attempts" => [{"n" => 1}]}
      state["gate"] = {"state" => "waiting"} if gates.include?(id)
      state["reason"] = {"code" => "failed_check"} if failed.include?(id)
      [id, state]
    end
    {"id" => "wr_1", "workspace" => "app", "current" => current, "state" => "waiting", "definition" => definition, "steps" => steps}
  end

  it "keeps the marks of a run with no group exactly as they were: no sibling key" do
    run = {"id" => "wr_1", "workspace" => "app", "current" => "plan", "state" => "running", "steps" => {"plan" => {"attempts" => [{"n" => 1}]}}}

    expect(alerts.marks(run)).to eq(gate: nil, failed: nil, stalled: [], finished: false)
  end

  it "marks each sibling on its own" do
    marks = alerts.marks(sibling_run(gates: %w[lint spec]))

    expect(marks[:siblings]).to eq("lint" => {gate: true, failed: nil}, "spec" => {gate: true, failed: nil})
  end

  it "sends two gate alerts when two siblings gate at once, each naming its own step" do
    before = alerts.marks(sibling_run)
    alerts.fire(before, sibling_run(gates: %w[lint spec]))

    expect(sent.map { |env| [env["WORKSPACE_ALERT_EVENT"], env["WORKSPACE_ALERT_STEP"]] }).to contain_exactly(%w[gate lint], %w[gate spec])
  end

  it "does not repeat a sibling's alert on a later change, and alerts the sibling that gates later" do
    gated = sibling_run(gates: %w[lint])
    alerts.fire(alerts.marks(sibling_run), gated)
    both = sibling_run(gates: %w[lint spec])
    alerts.fire(alerts.marks(gated), both)
    alerts.fire(alerts.marks(both), both)

    expect(sent.map { |env| env["WORKSPACE_ALERT_STEP"] }).to eq(%w[lint spec])
  end

  it "sends a failed alert for a sibling that is not the cursor, with its own reason" do
    alerts.fire(alerts.marks(sibling_run), sibling_run(failed: %w[spec]))

    expect(sent.size).to eq(1)
    expect(sent.first).to include("WORKSPACE_ALERT_EVENT" => "failed", "WORKSPACE_ALERT_STEP" => "spec", "WORKSPACE_ALERT_REASON" => "failed_check")
    expect(sent.first["WORKSPACE_ALERT_TEXT"]).to eq("app: workflow run wr_1 failed at spec")
  end

  it "sends no failed alert for siblings whose group move waits out its backoff, and one each once it is blocked" do
    waiting = sibling_run(current: "spec")
    %w[lint spec].each { |id| waiting["steps"][id]["reason"] = {"code" => "retry_backoff"} }
    waiting["steps"]["lint"]["pending_move"] = {"group" => "checks", "to" => "plan", "until" => "2026-11-10T12:01:00Z"}
    alerts.fire(alerts.marks(sibling_run), waiting)
    expect(sent).to eq([])

    alerts.fire(alerts.marks(waiting), sibling_run(current: "spec", failed: %w[lint spec]))
    expect(sent.map { |env| [env["WORKSPACE_ALERT_EVENT"], env["WORKSPACE_ALERT_STEP"]] }).to contain_exactly(%w[failed lint], %w[failed spec])
  end

  it "sends one alert, not two, for the sibling the run's own mark already names" do
    alerts.fire(alerts.marks(sibling_run), sibling_run(failed: %w[lint]))

    expect(sent.map { |env| env["WORKSPACE_ALERT_STEP"] }).to eq(%w[lint])
  end

  it "shapes a single sibling's alert like an ungrouped run's" do
    alerts.fire(alerts.marks(sibling_run), sibling_run(gates: %w[lint]))
    plain = {"id" => "wr_1", "workspace" => "app", "current" => "plan", "state" => "waiting", "steps" => {"plan" => {"attempts" => [{"n" => 1}], "gate" => {"state" => "waiting"}}}}
    alerts.fire(alerts.marks(plain.merge("state" => "running", "steps" => {"plan" => {"attempts" => [{"n" => 1}]}})), plain)

    expect(sent.first.keys).to eq(sent.last.keys)
    expect(sent.first["WORKSPACE_ALERT_TEXT"]).to eq("app: workflow run wr_1 is waiting for you at lint")
  end

  describe "#unreadable" do
    let(:path) { "/state/.workflows/wr_bad.json" }

    before { settings[:workflow] = %w[gate unreadable_run] }

    it "sends the event with the run id from the file name and reads the global layer" do
      alerts.unreadable(path)

      expect(alert_config).to have_received(:for_workspace).with("")
      expect(sent.size).to eq(1)
      expect(sent.first).to include("WORKSPACE_ALERT" => "workflow", "WORKSPACE_ALERT_EVENT" => "unreadable_run", "WORKSPACE_ALERT_RUN_ID" => "wr_bad")
      expect(sent.first["WORKSPACE_ALERT_TEXT"]).to include(path, "locks stay held", "workspace lock clear NAME")
    end

    it "escapes the path" do
      alerts.unreadable("/state/wr\e[31m.json")

      expect(sent.first["WORKSPACE_ALERT_TEXT"]).not_to include("\e")
    end

    it "sends nothing when alerts.workflow does not name it" do
      settings[:workflow] = %w[gate]
      alerts.unreadable(path)

      expect(sent).to be_empty
    end

    it "reports and returns false when the alert can't be sent" do
      errors = StringIO.new
      failing = described_class.new(alert_config: alert_config, spawner: ->(*) { raise "spawn failed" }, error_output: errors)

      expect(failing.unreadable(path)).to be(false)
      expect(errors.string).to include("could not send alerts for #{path}", "spawn failed")
    end

    it "sends nothing without a notify command" do
      settings[:notify] = nil
      alerts.unreadable(path)

      expect(sent).to be_empty
    end
  end

  describe "the workflow_alert event line" do
    let(:lines) { [] }
    let(:event_log) { double("event_log").tap { |log| allow(log).to receive(:record) { |**line| lines << line } } }
    let(:now) { Time.utc(2026, 12, 5, 10, 0, 0) }
    subject(:alerts) { described_class.new(alert_config: alert_config, spawner: ->(_argv, env, _log) { sent << env }, error_output: errors, event_log: event_log, clock: -> { now }) }
    let(:errors) { StringIO.new }

    def plain(**extra)
      {"id" => "wr_1", "workspace" => "app", "current" => "plan", "state" => "running", "steps" => {"plan" => {"attempts" => [{"n" => 1}, {"n" => 2}]}}}.merge(extra)
    end

    it "writes one line per new episode with every field" do
      gate = plain("state" => "waiting", "steps" => {"plan" => {"attempts" => [{"n" => 1}, {"n" => 2}], "gate" => {"state" => "waiting", "since" => "2026-12-05T09:00:00Z"}}},
        "definition" => {"max_attempts" => 3}, "extra_attempts" => 1)
      alerts.fire(alerts.marks(plain), gate)

      expect(lines).to eq([{type: "workflow_alert", project: "app", data: {"kind" => "gate", "run" => "wr_1", "workspace" => "app", "step" => "plan", "reason" => nil,
                                                                           "attempt" => 2, "max" => 4, "since" => "2026-12-05T09:00:00Z", "detected_at" => "2026-12-05T10:00:00Z", "dedupe_key" => "wr_1/plan/gate"}}])
    end

    it "keys a failure by its reason and takes since from it" do
      failed = plain("state" => "waiting", "steps" => {"plan" => {"attempts" => [{"n" => 1}], "reason" => {"code" => "failed_check", "since" => "2026-12-05T09:30:00Z"}}})
      alerts.fire(alerts.marks(plain), failed)

      expect(lines.map { |line| line[:data].values_at("kind", "reason", "since", "dedupe_key") }).to eq([%w[failed failed_check 2026-12-05T09:30:00Z wr_1/plan/failed_check]])
    end

    it "writes a finished line with no reason and the run's ended_at" do
      alerts.fire(alerts.marks(plain), plain("state" => "completed", "ended_at" => "2026-12-05T09:59:00Z"))

      expect(lines.map { |line| line[:data].values_at("kind", "reason", "since", "dedupe_key") }).to eq([["finished", nil, "2026-12-05T09:59:00Z", "wr_1/plan/finished"]])
    end

    it "writes one line per new stall cause, keyed by cause, with a non-ISO since left nil" do
      stalled = plain("sweep" => {"step" => "plan", "attempt" => 2, "stalled" => {"pane_gone" => "2026-12-05T09:10:00Z", "agent_gone" => "t"}})
      alerts.fire(alerts.marks(plain), stalled)

      expect(lines.map { |line| line[:data].values_at("kind", "since", "dedupe_key") }).to contain_exactly(
        %w[stalled 2026-12-05T09:10:00Z wr_1/plan/stalled:pane_gone], ["stalled", nil, "wr_1/plan/stalled:agent_gone"]
      )
    end

    it "writes one line, for the new cause only, when a stall grows from one cause to two" do
      one = plain("sweep" => {"step" => "plan", "attempt" => 2, "stalled" => {"pane_gone" => "2026-12-05T09:10:00Z"}})
      two = plain("sweep" => {"step" => "plan", "attempt" => 2, "stalled" => {"pane_gone" => "2026-12-05T09:10:00Z", "agent_gone" => "2026-12-05T09:20:00Z"}})
      alerts.fire(alerts.marks(one), two)

      expect(lines.map { |line| line[:data].values_at("kind", "dedupe_key") }).to eq([%w[stalled wr_1/plan/stalled:agent_gone]])
    end

    it "alerts once for agent_gone in an attempt whose turn hung in two panes" do
      hung = {"step" => "plan", "attempt" => 2, "stalled" => {"turn_stuck" => "2026-12-05T09:20:00Z"},
              "stuck_panes" => {"%5" => {"stalled" => "2026-12-05T09:10:00Z"}, "%9" => {"stalled" => "2026-12-05T09:20:00Z"}}}
      gone = hung.merge("stalled" => hung["stalled"].merge("agent_gone" => "2026-12-05T09:40:00Z"))
      alerts.fire(alerts.marks(plain("sweep" => hung)), plain("sweep" => gone))

      expect(lines.map { |line| line[:data].values_at("kind", "dedupe_key") }).to eq([%w[stalled wr_1/plan/stalled:agent_gone]])
      expect(sent.map { |env| env["WORKSPACE_ALERT_CAUSE"] }).to eq(["agent_gone"])
    end

    it "writes a failed line with a nil reason when the run's state is failed with no reason code" do
      alerts.fire(alerts.marks(plain), plain("state" => "failed"))

      expect(lines.map { |line| line[:data].values_at("kind", "reason", "dedupe_key") }).to eq([["failed", nil, "wr_1/plan/failed"]])
    end

    it "writes no line when the marks are unchanged" do
      waiting = plain("state" => "waiting", "steps" => {"plan" => {"attempts" => [{"n" => 1}], "gate" => {"state" => "waiting"}}})
      alerts.fire(alerts.marks(waiting), waiting)

      expect(lines).to be_empty
    end

    it "writes the line when no notify command is set" do
      settings[:notify] = nil
      alerts.fire(alerts.marks(plain), plain("state" => "completed"))

      expect(lines.size).to eq(1)
      expect(sent).to be_empty
    end

    it "writes a line for each fan_out sibling that gates, under its own step" do
      definition = {"steps" => %w[lint spec].map { |id| {"id" => id, "group" => "checks"} }}
      steps = %w[lint spec].to_h { |id| [id, {"attempts" => [{"n" => 1}], "gate" => {"state" => "waiting"}}] }
      before = alerts.marks(plain("definition" => definition, "steps" => steps.transform_values { |s| s.except("gate") }, "current" => "lint"))
      alerts.fire(before, plain("definition" => definition, "steps" => steps, "current" => "lint", "state" => "waiting"))

      expect(lines.map { |line| line[:data].values_at("kind", "step") }).to contain_exactly(%w[gate lint], %w[gate spec])
    end

    # WorkflowStatus hides turn_ended_incomplete for a short grace period, so this line may fire for a turn that recovers within seconds.
    describe "a turn_ended_incomplete reason" do
      let(:reason) { {"code" => "turn_ended_incomplete", "since" => "2026-12-05T09:45:00Z"} }

      def incomplete(**extra)
        plain("state" => "waiting", "steps" => {"plan" => {"attempts" => [{"n" => 1}], "reason" => reason}}).merge(extra)
      end

      it "marks the step failed and writes one failed line" do
        run = incomplete
        expect(alerts.marks(run)[:failed]).to eq("plan")
        alerts.fire(alerts.marks(plain), run)

        expect(lines.map { |line| line[:data].values_at("kind", "reason", "since", "dedupe_key") }).to eq([%w[failed turn_ended_incomplete 2026-12-05T09:45:00Z wr_1/plan/turn_ended_incomplete]])
        expect(sent.first["WORKSPACE_ALERT_TEXT"]).to include("ended its turn with the step unfinished at plan")
      end

      it "writes a failed line for a fan_out sibling under its own step" do
        definition = {"steps" => %w[lint spec].map { |id| {"id" => id, "group" => "checks"} }}
        steps = %w[lint spec].to_h { |id| [id, {"attempts" => [{"n" => 1}]}] }
        steps["spec"]["reason"] = reason
        base = plain("definition" => definition, "current" => "lint", "state" => "waiting")
        alerts.fire(alerts.marks(base.merge("steps" => {"lint" => steps["lint"], "spec" => {"attempts" => [{"n" => 1}]}})), base.merge("steps" => steps))

        expect(lines.map { |line| line[:data].values_at("kind", "step", "dedupe_key") }).to eq([%w[failed spec wr_1/spec/turn_ended_incomplete]])
      end

      it "writes no second line for a repeat fire with the same reason" do
        run = incomplete
        alerts.fire(alerts.marks(run), run)

        expect(lines).to be_empty
      end
    end

    let(:first) { "2026-12-05T09:45:00Z" }
    let(:later) { "2026-12-05T09:50:00Z" }

    def question(since = first, state: "needs_input", **details)
      {"code" => "waiting_agent_input", "since" => since,
       "details" => {"step" => "plan", "attempt" => 1, "state" => state, "detail" => "which database?"}.merge(details.transform_keys(&:to_s))}
    end

    def failure(code) = {"code" => code, "since" => later}

    def at_cursor(reason)
      plain("state" => reason ? "waiting" : "running", "steps" => {"plan" => {"attempts" => [{"n" => 1}], "reason" => reason}.compact})
    end

    # The sibling +b+ with +reason+, the cursor on +current+.
    def at_sibling(reason, current: "a")
      definition = {"steps" => %w[a b].map { |id| {"id" => id, "group" => "checks"} }}
      plain("definition" => definition, "current" => current, "state" => "waiting",
        "steps" => {"a" => {"attempts" => [{"n" => 1}]}, "b" => {"attempts" => [{"n" => 1}], "reason" => reason}.compact})
    end

    def pass_through(*runs)
      runs.each_cons(2) { |before, after| alerts.fire(alerts.marks(before), after) }
    end

    def sent_reasons = sent.map { |env| env["WORKSPACE_ALERT_REASON"] }

    def line_reasons = lines.map { |line| line[:data]["reason"] }

    describe "a step whose agent stopped for input" do
      it "sends one failed alert and writes one line" do
        pass_through(at_cursor(nil), at_cursor(question))

        expect(sent.map { |env| env.values_at("WORKSPACE_ALERT_EVENT", "WORKSPACE_ALERT_STEP", "WORKSPACE_ALERT_REASON") }).to eq([%w[failed plan waiting_agent_input]])
        expect(lines.map { |line| line[:data].values_at("kind", "step", "since", "dedupe_key") }).to eq([["failed", "plan", first, "wr_1/plan/waiting_agent_input"]])
      end

      it "says what the agent needs, without passing on the question" do
        pass_through(at_cursor(nil), at_cursor(question), at_cursor(question(later, state: "stuck")))

        expect(sent.map { |env| env["WORKSPACE_ALERT_TEXT"] }).to eq(["app: workflow run wr_1 needs an answer from you at plan", "app: workflow run wr_1 is stuck at plan"])
        expect(sent.flat_map(&:values).join).not_to include("which database?")
      end

      it "still says a run has stalled when its step also waits for an answer" do
        stalled = at_cursor(question).merge("sweep" => {"step" => "plan", "attempt" => 1, "stalled" => {"pane_gone" => first}})
        pass_through(at_cursor(question), stalled)

        expect(sent.map { |env| env["WORKSPACE_ALERT_TEXT"] }).to eq(["app: workflow run wr_1 has stalled at plan"])
      end

      it "is silent when the same stop is read again" do
        pass_through(at_cursor(question), at_cursor(question))
        pass_through(at_sibling(question), at_sibling(question))

        expect(sent).to be_empty
        expect(lines).to be_empty
      end

      it "sends a later question of the same attempt" do
        pass_through(at_cursor(nil), at_cursor(question), at_cursor(question(later)))
        expect(sent.size).to eq(2)

        pass_through(at_sibling(nil), at_sibling(question), at_sibling(question(later)))
        expect(sent.map { |env| env["WORKSPACE_ALERT_STEP"] }).to eq(%w[plan plan b b])
      end

      it "writes the line and sends nothing when the agent asked itself" do
        pass_through(at_cursor(nil), at_cursor(question(agent_asked: true)))
        pass_through(at_sibling(nil), at_sibling(question(agent_asked: true)))

        expect(lines.map { |line| line[:data].values_at("kind", "step") }).to eq([%w[failed plan], %w[failed b]])
        expect(sent).to be_empty
      end

      it "still sends a sibling's gate that starts in the change whose question the agent asked itself" do
        gated = at_sibling(question(agent_asked: true))
        gated["steps"]["a"]["gate"] = {"state" => "waiting"}
        pass_through(at_sibling(nil), gated)

        expect(sent.map { |env| env.values_at("WORKSPACE_ALERT_EVENT", "WORKSPACE_ALERT_STEP") }).to eq([%w[gate a]])
        expect(lines.map { |line| line[:data].values_at("kind", "step") }).to contain_exactly(%w[gate a], %w[failed b])
      end

      it "sends one alert for a sibling that is not the cursor, under its own step" do
        pass_through(at_sibling(nil), at_sibling(question))

        expect(sent.map { |env| env["WORKSPACE_ALERT_TEXT"] }).to eq(["app: workflow run wr_1 needs an answer from you at b"])
        expect(lines.size).to eq(1)
      end

      it "sends one alert, not two, for a sibling the cursor is on" do
        pass_through(at_sibling(nil, current: "b"), at_sibling(question, current: "b"))

        expect(sent.map { |env| env["WORKSPACE_ALERT_STEP"] }).to eq(%w[b])
        expect(lines.size).to eq(1)
      end

      %w[failed_check budget_spent run_timed_out turn_ended_incomplete].each do |code|
        {"the cursor" => :at_cursor, "a sibling" => :at_sibling}.each do |where, shape|
          it "tells of each change between a question and #{code} on one attempt, at #{where}" do
            runs = [nil, question, failure(code), question("2026-12-05T09:55:00Z")].map { |reason| (shape == :at_cursor) ? at_cursor(reason) : at_sibling(reason) }
            pass_through(*runs)

            expect(sent_reasons).to eq(["waiting_agent_input", code, "waiting_agent_input"])
            expect(line_reasons).to eq(sent_reasons)
          end

          it "sends #{code} after a question the agent asked itself, at #{where}" do
            runs = [nil, question(agent_asked: true), failure(code)].map { |reason| (shape == :at_cursor) ? at_cursor(reason) : at_sibling(reason) }
            pass_through(*runs)

            expect(sent_reasons).to eq([code])
            expect(line_reasons).to eq(["waiting_agent_input", code])
          end
        end
      end

      it "stays silent between two of the older codes of one attempt" do
        codes = %w[failed_check budget_spent run_timed_out turn_ended_incomplete]
        pass_through(*codes.map { |code| at_cursor(failure(code)) })
        pass_through(*codes.map { |code| at_sibling(failure(code)) })

        expect(sent).to be_empty
        expect(lines).to be_empty
      end

      it "does not repeat a sibling's question when the cursor leaves it and comes back" do
        pass_through(at_sibling(nil, current: "b"), at_sibling(question, current: "b"), at_sibling(question, current: "a"), at_sibling(question, current: "b"))

        expect(sent.map { |env| env["WORKSPACE_ALERT_STEP"] }).to eq(%w[b])
        expect(lines.size).to eq(1)
      end

      it "sends the failure of a sibling whose question was told of, as the cursor comes back to it" do
        pass_through(at_sibling(question, current: "a"), at_sibling(failure("failed_check"), current: "b"))

        expect(sent.map { |env| env.values_at("WORKSPACE_ALERT_STEP", "WORKSPACE_ALERT_REASON") }).to eq([%w[b failed_check]])
        expect(lines.size).to eq(1)
      end
    end

    describe "a step stopped on a repeated failure" do
      def repeat(count) = {"code" => "failed_check", "since" => first, "details" => {"repeated" => true, "repeated_attempts" => (1..count).map { |n| {"attempt" => n} }}}

      it "says the same failure twice and keeps failed_check as the reason" do
        pass_through(at_cursor(nil), at_cursor(repeat(2)))

        expect(sent.map { |env| env.values_at("WORKSPACE_ALERT_REASON", "WORKSPACE_ALERT_TEXT") })
          .to eq([["failed_check", "app: workflow run wr_1 stopped on the same failure twice at plan"]])
      end

      it "says how many times for more" do
        pass_through(at_cursor(nil), at_cursor(repeat(3)))

        expect(sent.map { |env| env["WORKSPACE_ALERT_TEXT"] }).to eq(["app: workflow run wr_1 stopped on the same failure 3 times in a row at plan"])
      end

      it "says only failed for a failed_check with no details" do
        pass_through(at_cursor(nil), at_cursor(failure("failed_check")))

        expect(sent.map { |env| env["WORKSPACE_ALERT_TEXT"] }).to eq(["app: workflow run wr_1 failed at plan"])
      end
    end

    describe "a step its before: check kept from starting" do
      def before_stop(since) = {"code" => "failed_check", "since" => since, "details" => {"step" => "plan", "code" => "before_failed", "cause" => "before", "entry" => 1, "exit_code" => 4}}

      def stopped_by_before(since) = at_cursor(before_stop(since)).tap { |run| run["steps"]["plan"]["attempts"] = [] }

      it "sends a new alert for each stop, so a resume that fails the check again in one change is told of" do
        pass_through(at_cursor(nil), stopped_by_before(first), stopped_by_before(later))

        expect(sent.map { |env| env.values_at("WORKSPACE_ALERT_EVENT", "WORKSPACE_ALERT_REASON", "WORKSPACE_ALERT_TEXT") })
          .to eq([["failed", "failed_check", "app: workflow run wr_1 was stopped by a before check at plan"]] * 2)
        expect(lines.map { |line| line[:data].values_at("kind", "since", "attempt") }).to eq([["failed", first, nil], ["failed", later, nil]])
      end

      it "is silent when the same stop is read again" do
        pass_through(stopped_by_before(first), stopped_by_before(first))

        expect(sent).to be_empty
      end
    end

    describe "a step a review stopped" do
      def review(code, since = first) = {"code" => code, "since" => since, "details" => {"step" => "plan", "attempt" => 1, "round" => 1}}

      Workspace::WorkflowTransitions::REVIEW_STOPS.each do |code|
        it "sends one failed alert for #{code}" do
          pass_through(at_cursor(nil), at_cursor(review(code)), at_cursor(review(code)))

          expect(sent.map { |env| env.values_at("WORKSPACE_ALERT_EVENT", "WORKSPACE_ALERT_STEP", "WORKSPACE_ALERT_REASON", "WORKSPACE_ALERT_TEXT") })
            .to eq([["failed", "plan", code, "app: workflow run wr_1 was stopped by its review (#{code}) at plan"]])
          expect(lines.map { |line| line[:data].values_at("kind", "since", "dedupe_key") }).to eq([["failed", first, "wr_1/plan/#{code}"]])
        end

        %w[budget_spent run_timed_out failed_check waiting_agent_input].each do |after|
          it "sends one more alert when #{code} turns into #{after}" do
            pass_through(at_cursor(review(code)), at_cursor((after == "waiting_agent_input") ? question(later) : failure(after)))

            expect(sent_reasons).to eq([after])
            expect(line_reasons).to eq([after])
          end
        end
      end

      # A sibling can't take `review:` yet, so no run stores this; the mark is the same rule for both.
      it "marks a sibling's review stop by the same rule" do
        pass_through(at_sibling(nil), at_sibling(review("review_incomplete")), at_sibling(failure("budget_spent")))

        expect(sent.map { |env| env.values_at("WORKSPACE_ALERT_STEP", "WORKSPACE_ALERT_REASON") }).to eq([%w[b review_incomplete], %w[b budget_spent]])
      end

      it "sends a later stop of the same review" do
        pass_through(at_cursor(review("review_incomplete")), at_cursor(review("review_incomplete", later)))

        expect(sent_reasons).to eq(%w[review_incomplete])
      end
    end

    describe "a step whose line nothing will type again" do
      def undelivered(error = "not_delivered", since: first)
        {"code" => "waiting_you", "since" => since, "details" => {"kind" => "dispatch", "step" => "plan", "error" => error}}
      end

      def attempted(reason, count, **extra)
        plain("state" => "waiting", "steps" => {"plan" => {"state" => "waiting", "attempts" => Array.new(count) { |i| {"n" => i + 1} }, "reason" => reason}.compact}, **extra)
      end

      def both(a, b, **extra)
        run = at_sibling(b, **extra.slice(:current))
        run["steps"]["a"]["reason"] = a if a
        run.merge(extra.except(:current).transform_keys(&:to_s))
      end

      it "sends one stalled alert with the delivery's error code, and writes one line" do
        pass_through(attempted(nil, 1), attempted(undelivered, 1), attempted(undelivered, 1))

        expect(sent.size).to eq(1)
        expect(sent.first).to include("WORKSPACE_ALERT_EVENT" => "stalled", "WORKSPACE_ALERT_STEP" => "plan", "WORKSPACE_ALERT_REASON" => "not_delivered",
          "WORKSPACE_ALERT_CAUSE" => "not_delivered", "WORKSPACE_ALERT_TEXT" => "app: workflow run wr_1 could not be given its next instructions (not_delivered) at plan")
        expect(lines.map { |line| line[:data].slice("kind", "step", "reason", "attempt", "since", "dedupe_key") }).to eq([
          {"kind" => "stalled", "step" => "plan", "reason" => "not_delivered", "attempt" => 1, "since" => first, "dedupe_key" => "wr_1/plan/stalled:not_delivered"}
        ])
      end

      it "is silent when the code changes on the same attempt, and sends a new attempt's" do
        pass_through(attempted(undelivered, 1), attempted(undelivered("no_such_pane", since: later), 1))
        expect(sent).to be_empty

        pass_through(attempted(undelivered, 1), attempted(undelivered, 2))
        expect(sent.size).to eq(1)
      end

      it "stays one alert when a person's parked resume of the line fails too" do
        parked = {"id" => "p1", "expires_at" => "2026-12-05T11:00:00Z", "retries" => 0}
        pass_through(attempted(nil, 1), attempted(undelivered, 1), attempted(undelivered, 1, "parked" => parked), attempted(undelivered("parked_timeout", since: later), 1))

        expect(sent.map { |env| env["WORKSPACE_ALERT_REASON"] }).to eq(%w[not_delivered])
      end

      it "sends one for a step with no attempt" do
        pass_through(attempted(nil, 0), attempted(undelivered, 0), attempted(undelivered, 0))

        expect(sent.size).to eq(1)
        expect(lines.first[:data]["attempt"]).to be_nil
      end

      it "sends one for each of two siblings, and none again as the cursor moves" do
        pass_through(both(nil, nil), both(undelivered, undelivered("no_such_pane")), both(undelivered, undelivered("no_such_pane"), current: "b"))

        expect(sent.map { |env| env.values_at("WORKSPACE_ALERT_STEP", "WORKSPACE_ALERT_CAUSE") }).to contain_exactly(%w[a not_delivered], %w[b no_such_pane])
        expect(lines.size).to eq(2)
      end

      it "sends a sibling's line once while the cursor's own is parked to be typed again and then is not" do
        again = {"id" => "p1", "expires_at" => "2026-12-05T11:00:00Z", "retries" => 1}
        pass_through(both(nil, nil), both(nil, undelivered), both(undelivered("no_such_pane"), undelivered, parked: again), both(nil, undelivered))

        expect(sent.map { |env| env["WORKSPACE_ALERT_STEP"] }).to eq(%w[b])
      end

      it "leaves out the sweep's own mark for a line it begins to type again" do
        waiting = {"code" => "waiting_lock", "since" => first, "details" => {"step" => "plan"}}
        pass_through(attempted(nil, 1), attempted(waiting, 1, "sweep" => {"step" => "plan", "attempt" => 1, "stalled" => {"undelivered" => first}}))

        expect(sent).to be_empty
        expect(lines).to be_empty
      end

      it "keeps the causes of a sweep stall and an undelivered line apart" do
        stalled = attempted(undelivered, 1, "sweep" => {"step" => "plan", "attempt" => 1, "stalled" => {"pane_gone" => later, "agent_gone" => later}})
        pass_through(attempted(nil, 1), stalled)

        expect(sent.map { |env| env["WORKSPACE_ALERT_CAUSE"] }).to eq(["pane_gone,agent_gone", "not_delivered"])
        expect(lines.map { |line| line[:data].values_at("since", "dedupe_key") }).to eq([
          [later, "wr_1/plan/stalled:pane_gone"], [later, "wr_1/plan/stalled:agent_gone"], [first, "wr_1/plan/stalled:not_delivered"]
        ])
      end

      it "sends it when the marks before the change could not be read" do
        alerts.fire({gate: nil, failed: nil, stalled: [], finished: false}, attempted(undelivered, 1))

        expect(sent.size).to eq(1)
      end
    end

    it "leaves max nil when nothing caps attempts" do
      alerts.fire(alerts.marks(plain), plain("state" => "completed"))

      expect(lines.first[:data]["max"]).to be_nil
    end

    it "still sends the alert and reports when the line can't be written" do
      allow(event_log).to receive(:record).and_raise("disk full")
      alerts.fire(alerts.marks(plain), plain("state" => "completed"))

      expect(sent.size).to eq(1)
      expect(errors.string).to include("could not record the alert line", "disk full")
    end

    describe "#unreadable" do
      let(:path) { "/state/.workflows/wr_bad.json" }
      let(:line) do
        {type: "workflow_alert", project: "", data: {"kind" => "unreadable_run", "run" => "wr_bad", "workspace" => nil, "step" => nil, "reason" => nil,
                                                     "attempt" => nil, "max" => nil, "since" => nil, "detected_at" => "2026-12-05T10:00:00Z", "dedupe_key" => "wr_bad/unreadable_run"}}
      end

      it "writes the line without notify and returns true with nothing delivered" do
        settings.replace(notify: nil, workflow: [])

        expect(alerts.unreadable(path)).to be(true)
        expect(lines).to eq([line])
        expect(sent).to be_empty
      end

      it "writes the line and delivers when notify names unreadable_run" do
        settings[:workflow] = %w[unreadable_run]

        expect(alerts.unreadable(path)).to be(true)
        expect(lines).to eq([line])
        expect(sent.size).to eq(1)
      end

      it "still delivers and reports when the line can't be written" do
        allow(event_log).to receive(:record).and_raise("disk full")
        settings[:workflow] = %w[unreadable_run]

        expect(alerts.unreadable(path)).to be(true)
        expect(sent.size).to eq(1)
        expect(errors.string).to include("could not record the alert line", "disk full")
      end

      it "returns false with no event log and no notify" do
        bare = described_class.new(alert_config: alert_config, spawner: ->(_argv, env, _log) { sent << env }, error_output: errors)
        settings.replace(notify: nil, workflow: [])

        expect(bare.unreadable(path)).to be(false)
      end
    end
  end
end
