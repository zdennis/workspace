require "spec_helper"

RSpec.describe Workspace::WorkflowTransitions do
  let(:now) { Time.utc(2026, 10, 4, 12, 0, 0) }

  def run_with(steps:, current: steps.keys.first, **fields)
    {"current" => current, "state" => "running", "steps" => steps, "definition" => {"max_attempts" => 3, "steps" => steps.keys.map { |id| {"id" => id} }}}.merge(fields)
  end

  def step(state, *attempts)
    {"state" => state, "attempts" => attempts}
  end

  describe ".repeat_words" do
    it "says twice for two attempts and the count for more" do
      expect(described_class.repeat_words([{"attempt" => 1}, {"attempt" => 2}])).to eq("the same failure twice")
      expect(described_class.repeat_words([{}, {}, {}])).to eq("the same failure 3 times in a row")
    end

    it "says nothing for fewer than two entries or a non-list" do
      expect(described_class.repeat_words([{}])).to be_nil
      expect(described_class.repeat_words(nil)).to be_nil
      expect(described_class.repeat_words("x")).to be_nil
    end
  end

  describe ".skip_match and .skip_reason" do
    let(:step) { {"id" => "review", "skip_when" => {"mode" => %w[quick tiny], "tier" => ["lite"]}} }

    it "matches the first listed input whose stored value is one of its values, with a default reason naming both" do
      expect(described_class.skip_match(step, {"mode" => "tiny", "tier" => "lite"})).to eq("reason" => "input mode is tiny", "input" => "mode", "value" => "tiny")
      expect(described_class.skip_match(step, {"mode" => "full", "tier" => "lite"})).to eq("reason" => "input tier is lite", "input" => "tier", "value" => "lite")
      expect(described_class.skip_reason(step, {"mode" => "quick"})).to eq("input mode is quick")
    end

    it "gives the step's skip_reason when it has one" do
      reasoned = step.merge("skip_reason" => "Quick runs skip review.")
      expect(described_class.skip_match(reasoned, {"mode" => "quick"})).to eq("reason" => "Quick runs skip review.", "input" => "mode", "value" => "quick")
    end

    it "matches nothing for another value, a value only equal ignoring case or spaces, or an input not stored" do
      expect(described_class.skip_reason(step, {"mode" => "full"})).to be_nil
      expect(described_class.skip_reason(step, {"mode" => "Quick"})).to be_nil
      expect(described_class.skip_reason(step, {"mode" => " quick"})).to be_nil
      expect(described_class.skip_reason(step, {})).to be_nil
      expect(described_class.skip_reason(step, nil)).to be_nil
    end

    it "matches an empty stored input against an empty-string value, and a set one does not" do
      blank = {"id" => "enqueue", "skip_when" => {"queue" => [""]}}
      expect(described_class.skip_match(blank, {"queue" => ""})).to include("input" => "queue", "value" => "")
      expect(described_class.skip_reason(blank, {"queue" => ""})).to eq("input queue is empty")
      expect(described_class.skip_reason(blank, {"queue" => "main"})).to be_nil
    end

    it "matches nothing for a stored input value that is not a String" do
      expect(described_class.skip_reason(step, {"mode" => 5})).to be_nil
      expect(described_class.skip_reason(step, {"mode" => ["quick"]})).to be_nil
    end

    it "matches a scalar String value as a one-value list" do
      scalar = {"id" => "review", "skip_when" => {"mode" => "quick"}}
      expect(described_class.skip_match(scalar, {"mode" => "quick"})).to eq("reason" => "input mode is quick", "input" => "mode", "value" => "quick")
      expect(described_class.skip_match(scalar, {"mode" => "quicker"})).to be_nil
    end

    it "matches nothing for a step with no skip_when" do
      expect(described_class.skip_match({"id" => "build"}, {"mode" => "quick"})).to be_nil
      expect(described_class.skip_match(nil, {"mode" => "quick"})).to be_nil
    end
  end

  describe ".delivery" do
    let(:started) { Time.utc(2026, 10, 4, 12, 0, 0) }

    it "says nothing for no attempt, or one with no mark" do
      expect(described_class.delivery(nil, started)).to be_nil
      expect(described_class.delivery({"started_at" => started.iso8601}, started)).to be_nil
    end

    it "is delivering up to the window, and unknown past it" do
      attempt = {"started_at" => started.iso8601(3), "delivery" => "delivering"}
      expect(described_class.delivery(attempt, started + described_class::DELIVERY_WINDOW)).to eq(:delivering)
      expect(described_class.delivery(attempt, started + described_class::DELIVERY_WINDOW + 1)).to eq(:unknown)
    end

    it "measures the window from delivering_since when a held line was typed again" do
      attempt = {"started_at" => started.iso8601(3), "delivering_since" => (started + 3600).iso8601(3), "delivery" => "delivering"}
      expect(described_class.delivery(attempt, started + 3600 + described_class::DELIVERY_WINDOW)).to eq(:delivering)
      expect(described_class.delivery(attempt, started + 3600 + described_class::DELIVERY_WINDOW + 1)).to eq(:unknown)
    end

    it "is unknown when the attempt's start can't be read" do
      expect(described_class.delivery({"started_at" => "garbled", "delivery" => "delivering"}, started)).to eq(:unknown)
      expect(described_class.delivery({"started_at" => nil, "delivery" => "delivering"}, started)).to eq(:unknown)
    end
  end

  describe "review rounds" do
    let(:started) { Time.utc(2026, 10, 4, 12, 0, 0) }
    let(:window) { described_class::DELIVERY_WINDOW }

    def round(**fields)
      {"round" => 1, "delivery" => "delivering", "started_at" => started.iso8601(3), "redeliveries" => 0}.merge(fields.transform_keys(&:to_s))
    end

    def reviewing(round_fields = {}, **fields)
      run_with(steps: {"plan" => step("reviewing", {"n" => 1, "outcome" => "checks_passed"}).merge("review" => round(**round_fields))}, **fields).tap do |run|
        run["definition"]["redeliver"] = 2
      end
    end

    it "is delivering within the window and, past it, while its holder is alive" do
      expect(described_class.round_delivery(round, started + window)).to eq(:delivering)
      holder = {"pid" => 41, "started_at" => "x"}
      expect(described_class.round_delivery(round(holder: holder), started + window + 1, alive: ->(found) { found == holder })).to eq(:delivering)
      expect(described_class.round_delivery(round(holder: holder), started + window + 1)).to eq(:delivering)
    end

    it "is unknown past the window with its holder gone or none recorded, and failed once a failure is stored" do
      expect(described_class.round_delivery(round(holder: {"pid" => 41}), started + window + 1, alive: ->(_) { false })).to eq(:unknown)
      expect(described_class.round_delivery(round, started + window + 1)).to eq(:unknown)
      expect(described_class.round_delivery(round(started_at: "garbled"), started)).to eq(:unknown)
      expect(described_class.round_delivery(round(delivery: "failed"), started)).to eq(:failed)
    end

    it "takes a holder stored with no start time for alive only within a multiple of the window, so a reused pid does not hold the mark for ever" do
      untimed = round(holder: {"pid" => 41, "started" => nil})
      limit = described_class::UNTIMED_HOLDER_LIMIT
      expect(limit).to eq(4 * window)

      expect(described_class.round_delivery(untimed, started + limit, alive: ->(_) { true })).to eq(:delivering)
      expect(described_class.round_delivery(untimed, started + limit + 1, alive: ->(_) { true })).to eq(:unknown)
      timed = round(holder: {"pid" => 41, "started" => "Sat Oct  4 11:59:00 2026"})
      expect(described_class.round_delivery(timed, started + limit + 1, alive: ->(_) { true })).to eq(:delivering)
    end

    it "says nothing for a delivered round or none" do
      expect(described_class.round_delivery(round(delivery: nil), started + window + 1)).to be_nil
      expect(described_class.round_delivery(nil, started)).to be_nil
    end

    it "is due for a lapsed or failed delivery while redeliveries last, exhausted after" do
      expect(described_class.round_redelivery(reviewing, started)).to be_nil
      expect(described_class.round_redelivery(reviewing, started + window + 1)).to eq(state: :due, round: 1, retries: 0, limit: 2, mark: :unknown, wait: 0)
      expect(described_class.round_redelivery(reviewing({delivery: "failed", redeliveries: 2}), started)).to eq(state: :exhausted, round: 1, retries: 2, limit: 2, mark: :failed, wait: 0)
    end

    it "waits out the undelivered line's backoff from a stored failure's time before a failed round is due" do
      failed = reviewing({delivery: "failed", redeliveries: 1, failure: {"code" => "agent_not_ready", "at" => started.iso8601}})
      backoff = described_class::REDELIVER_BACKOFF[1]

      expect(described_class.round_redelivery(failed, started + 10)).to include(state: :waiting, wait: backoff - 10)
      expect(described_class.round_redelivery(failed, started + backoff)).to include(state: :due, wait: 0)
      expect(described_class.round_redelivery(reviewing({delivery: "failed", failure: {"at" => "garbled"}}), started)).to include(state: :due)
    end

    it "is exhausted at once for a failure no delivery again gets past" do
      custom = reviewing({delivery: "failed", failure: {"code" => "review_custom_socket", "at" => started.iso8601}})

      expect(described_class.round_redelivery(custom, started)).to include(state: :exhausted, retries: 0, limit: 2)
    end

    it "leaves a lapsed round with a live holder alone, and is due once the holder is gone" do
      held = reviewing({holder: {"pid" => 41, "started" => "x"}})

      expect(described_class.round_redelivery(held, started + window + 1, alive: ->(_) { true })).to be_nil
      expect(described_class.round_redelivery(held, started + window + 1, alive: ->(_) { false })).to include(state: :due, mark: :unknown)
    end

    it "is nil for a stopped round, a parked run or a step not being reviewed" do
      expect(described_class.round_redelivery(reviewing({delivery: "failed"}, "reason" => {"code" => "review_incomplete"}), started)).to be_nil
      expect(described_class.round_redelivery(reviewing({delivery: "failed"}, "parked" => {"expires_at" => started.iso8601}), started)).to be_nil
      expect(described_class.round_redelivery(run_with(steps: {"plan" => step("running")}), started)).to be_nil
    end

    it "wakes a run whose round has to be delivered again, or stopped once its deliveries again are spent, as :review" do
      expect(described_class.wakeable?(reviewing, started)).to be_nil
      expect(described_class.wakeable?(reviewing, started + window + 1)).to eq(:review)
      expect(described_class.wakeable?(reviewing({delivery: "failed"}), started)).to eq(:review)
      expect(described_class.wakeable?(reviewing({delivery: "failed", redeliveries: 2}), started)).to eq(:review)
    end

    it "does not wake a round whose failure waits out its backoff, a stopped round, or a slow delivery whose holder lives" do
      waiting = reviewing({delivery: "failed", failure: {"code" => "agent_not_ready", "at" => started.iso8601}})
      expect(described_class.wakeable?(waiting, started + 1)).to be_nil
      expect(described_class.wakeable?(reviewing({delivery: "failed"}, "reason" => {"code" => "review_incomplete"}, "state" => "waiting"), started)).to be_nil
      held = reviewing({holder: {"pid" => 41, "started" => "x"}})
      expect(described_class.wakeable?(held, started + window + 1, alive: ->(_) { true })).to be_nil
      expect(described_class.wakeable?(held, started + window + 1)).to be_nil
      expect(described_class.wakeable?(held, started + window + 1, alive: ->(_) { false })).to eq(:review)
    end

    describe ".lost_round?" do
      let(:judging) { {delivery: nil, recompute: {"started_at" => started.iso8601, "try" => 1}} }

      it "is true only once a recompute's mark is older than the delivery window with nothing reported back" do
        expect(described_class.lost_round?(reviewing(judging), started + window)).to be(false)
        expect(described_class.lost_round?(reviewing(judging), started + window + 1)).to be(true)
      end

      it "is false for a round with no recompute, a stopped round, a parked run and a step not being reviewed" do
        late = started + window + 1
        expect(described_class.lost_round?(reviewing({delivery: nil}), late)).to be(false)
        expect(described_class.lost_round?(reviewing(judging, "reason" => {"code" => "review_stale"}), late)).to be(false)
        expect(described_class.lost_round?(reviewing(judging, "parked" => {"id" => "p"}), late)).to be(false)
        expect(described_class.lost_round?(run_with(steps: {"plan" => step("checking")}), late)).to be(false)
      end

      it "takes a mark with no readable start as lost" do
        expect(described_class.lost_round?(reviewing({recompute: {"started_at" => "garbled", "try" => 1}}), started)).to be(true)
      end

      it "wakes the run as :round once lost, and not before" do
        expect(described_class.wakeable?(reviewing(judging), started + window)).to be_nil
        expect(described_class.wakeable?(reviewing(judging), started + window + 1)).to eq(:round)
      end
    end

    describe ".press_unanswered? and the :unanswered wake" do
      let(:wait) { Workspace::WorkflowReviewSpec::DEFAULT_TIMEOUT }

      def pressed(at, state: "sent", **round_fields)
        reviewing({delivery: nil, pane: "%9", sweep: {"interrupt" => {"state" => state, "at" => at.iso8601}}}.merge(round_fields))
      end

      it "reads the newest confirmed press, never a pending claim" do
        both = {"interrupt" => {"state" => "sent", "at" => started.iso8601}, "run_interrupt" => {"state" => "sent", "at" => (started + 60).iso8601}}
        expect(described_class.round_last_press({"sweep" => both})).to eq(started + 60)
        expect(described_class.round_last_press({"sweep" => {"interrupt" => {"state" => "pending", "at" => started.iso8601}}})).to be_nil
        expect(described_class.round_last_press(nil)).to be_nil
      end

      it "waits the longer of the review timeout and the definition's stall after the press" do
        run = pressed(started)
        round = run["steps"]["plan"]["review"]
        expect(described_class.press_unanswered?(run, round, started + wait - 1)).to be(false)
        expect(described_class.press_unanswered?(run, round, started + wait)).to be(true)
        run["definition"]["stall"] = 600
        expect(described_class.press_unanswered?(run, round, started + wait - 1)).to be(false)
        run["definition"]["stall"] = wait * 2
        expect(described_class.press_unanswered?(run, round, started + wait)).to be(false)
        expect(described_class.press_unanswered?(run, round, started + wait * 2)).to be(true)
      end

      it "wakes a delivered round pressed and unanswered as :unanswered, and not a pending press, a stopped round or one being judged" do
        expect(described_class.wakeable?(pressed(started), started + wait - 1)).to be_nil
        expect(described_class.wakeable?(pressed(started), started + wait)).to eq(:unanswered)
        expect(described_class.wakeable?(pressed(started, state: "pending"), started + wait)).to be_nil
        expect(described_class.wakeable?(pressed(started).merge("reason" => {"code" => "review_incomplete"}), started + wait)).to be_nil
        expect(described_class.wakeable?(pressed(started, recompute: {"started_at" => (started + wait).iso8601, "try" => 1}), started + wait)).to be_nil
      end
    end

    it "starts no attempt on a resume of a step being reviewed" do
      expect(described_class.starts_attempt?(reviewing({delivery: nil}, "reason" => {"code" => "review_incomplete"}), from: nil, pane: nil)).to be(false)
      expect(described_class.starts_attempt?(reviewing, from: "plan", pane: nil)).to be(true)
    end

    it "starts no attempt but a round on a resume of a round the budget or timeout held" do
      %w[budget_hold timeout_hold].each do |key|
        held = reviewing({delivery: nil, started_at: nil}).merge(key => {"review_round" => 2}, "reason" => {"code" => "budget_spent"})
        expect(described_class.round_hold?(held)).to be(true)
        expect(described_class.starts_attempt?(held, from: nil, pane: "%0")).to be(false)
        expect(described_class.starts_round?(held, from: nil)).to be(true)
        expect(described_class.starts_round?(held, from: "plan")).to be(false)
      end
      attempt_hold = run_with(steps: {"plan" => step("failed")}).merge("budget_hold" => {"pane" => "%3"})
      expect(described_class.round_hold?(attempt_hold)).to be(false)
      expect(described_class.starts_attempt?(attempt_hold, from: nil, pane: nil)).to be(true)
    end

    it "starts a round on a resume of a stopped round, and not on a redelivery of a lapsed one or for another step" do
      expect(described_class.starts_round?(reviewing({delivery: nil}, "reason" => {"code" => "review_incomplete"}), from: nil)).to be(true)
      expect(described_class.starts_round?(reviewing({ended_at: "2026-10-04T12:05:00Z"}), from: nil)).to be(true)
      expect(described_class.starts_round?(reviewing({delivery: "failed"}), from: nil)).to be(false)
      expect(described_class.starts_round?(run_with(steps: {"plan" => step("failed")}), from: nil)).to be(false)
    end

    it "starts no round on a resume of a round waiting for its review.uses, which was allowed when it was reached" do
      waiting = reviewing({delivery: nil, held: "waiting_lock"}, "reason" => {"code" => "waiting_lock"})
      expect(described_class.starts_round?(waiting, from: nil)).to be(false)
      expect(described_class.starts_attempt?(waiting, from: nil, pane: nil)).to be(false)
    end

    it "leaves a live round alone and lets a stopped or lapsed one be acted on" do
      run = reviewing(delivery: nil)
      expect(described_class.left_alone(run, run["steps"]["plan"], nil, nil, started, -> { "%3" })).to eq("the review round of step plan is still running")
      stopped = reviewing({delivery: nil}, "reason" => {"code" => "review_incomplete"})
      expect(described_class.left_alone(stopped, stopped["steps"]["plan"], nil, nil, started, -> { "%3" })).to be_nil
      lapsed = reviewing
      expect(described_class.left_alone(lapsed, lapsed["steps"]["plan"], nil, nil, started + window + 1, -> { "%3" })).to be_nil
    end

    it "leaves a lapsed round alone while its holder lives, and lets it be acted on once the holder is gone" do
      held = reviewing({holder: {"pid" => 41, "started" => "x"}})
      later = started + window + 1

      expect(described_class.left_alone(held, held["steps"]["plan"], nil, nil, later, -> { "%3" }, alive: ->(_) { true })).to eq("the review round of step plan is still running")
      expect(described_class.left_alone(held, held["steps"]["plan"], nil, nil, later, -> { "%3" }, alive: ->(_) { false })).to be_nil
      expect(described_class.left_alone(held, held["steps"]["plan"], nil, nil, started, -> { "%3" }, alive: ->(_) { false })).to eq("the review round of step plan is still running")
    end
  end

  describe ".parked" do
    let(:run) { {"parked" => {"expires_at" => now.iso8601}} }

    it "is nil with no park" do
      expect(described_class.parked({}, now)).to be_nil
    end

    it "waits up to expires_at and is expired past it" do
      expect(described_class.parked(run, now)).to eq(:waiting)
      expect(described_class.parked(run, now + 1)).to eq(:expired)
    end

    it "reads an unreadable time as expired" do
      expect(described_class.parked({"parked" => {"expires_at" => "garbled"}}, now)).to eq(:expired)
      expect(described_class.parked({"parked" => {"expires_at" => nil}}, now)).to eq(:expired)
    end
  end

  describe ".wakeable?" do
    let(:lock_wait) { {"code" => "waiting_lock"} }
    let(:lost_check) do
      run_with(steps: {"verify" => step("checking", {"n" => 1, "check" => {"started_at" => "2026-10-04T10:00:00Z"}})})
    end

    it "answers :parked ahead of a lock wait" do
      expect(described_class.wakeable?(run_with(:steps => {"a" => step("waiting")}, "parked" => {"expires_at" => now.iso8601}, "reason" => lock_wait), now)).to eq(:parked)
    end

    it "answers :parked ahead of a lost check" do
      expect(described_class.wakeable?(lost_check.merge("parked" => {"expires_at" => now.iso8601}), now)).to eq(:parked)
    end

    it "still answers :lock and :check with no park" do
      expect(described_class.wakeable?(run_with(:steps => {"a" => step("waiting")}, "reason" => lock_wait), now)).to eq(:lock)
      expect(described_class.wakeable?(lost_check, now)).to eq(:check)
    end

    it "answers :background once a background hold is past its limit, and nil before" do
      hold = ->(seen) { run_with(:steps => {"a" => step("running")}, "reason" => {"code" => "turn_ended_background", "seen_at" => seen.iso8601}) }
      expect(described_class.wakeable?(hold.call(now - described_class::BACKGROUND_HOLD), now)).to be_nil
      expect(described_class.wakeable?(hold.call(now - described_class::BACKGROUND_HOLD - 1), now)).to eq(:background)
    end

    it "answers :backoff once a retry's wait is over" do
      waiting = run_with(:steps => {"a" => step("failed")}, "state" => "waiting", "backoff" => {"until" => now.iso8601, "to" => "a"})
      expect(described_class.wakeable?(waiting, now - 1)).to be_nil
      expect(described_class.wakeable?(waiting, now)).to eq(:backoff)
    end

    it "answers nil for a paused run, whatever its backoff, park or lock wait says" do
      paused = {"since" => now.iso8601, "by" => "person", "text" => nil}
      waiting = run_with(:steps => {"a" => step("failed")}, "state" => "waiting", "backoff" => {"until" => now.iso8601, "to" => "a"})
      parked = run_with(:steps => {"a" => step("waiting")}, "parked" => {"expires_at" => now.iso8601}, "reason" => lock_wait)

      expect(described_class.wakeable?(waiting.merge("paused" => paused), now)).to be_nil
      expect(described_class.wakeable?(parked.merge("paused" => paused), now)).to be_nil
      expect(described_class.wakeable?(lost_check.merge("paused" => paused), now)).to be_nil
    end

    it "answers :continue while a continue_pending mark names the open attempt, and nil once paused again or the attempt moved on" do
      mark = {"pane" => "%3", "pid" => 41, "kind" => "claude", "step" => "a", "attempt" => 1, "since" => (now - 60).iso8601}
      open = run_with(:steps => {"a" => step("running", {"n" => 1})}, "continue_pending" => mark)

      expect(described_class.wakeable?(open, now)).to eq(:continue)
      expect(described_class.wakeable?(open.merge("paused" => {"since" => now.iso8601, "by" => "person"}), now)).to be_nil
      expect(described_class.wakeable?(open.merge("continue_pending" => mark.merge("attempt" => 2)), now)).to be_nil
      expect(described_class.wakeable?(run_with(:steps => {"a" => step("running", {"n" => 1, "ended_at" => now.iso8601})}, "continue_pending" => mark), now)).to be_nil
      expect(described_class.wakeable?(run_with(:steps => {"a" => step("passed", {"n" => 1})}, "continue_pending" => mark), now)).to be_nil
    end

    it "answers :continue_expired, never :continue, once the mark is older than PARK_SECONDS or has no since" do
      mark = {"pane" => "%3", "pid" => 41, "kind" => "claude", "step" => "a", "attempt" => 1, "since" => now.iso8601}
      open = run_with(:steps => {"a" => step("running", {"n" => 1})}, "continue_pending" => mark)

      expect(described_class.wakeable?(open, now + described_class::PARK_SECONDS)).to eq(:continue)
      expect(described_class.wakeable?(open, now + described_class::PARK_SECONDS + 1)).to eq(:continue_expired)
      expect(described_class.wakeable?(open.merge("continue_pending" => mark.except("since")), now)).to eq(:continue_expired)
      expect(described_class.continue_state(open, now + described_class::PARK_SECONDS + 1)).to eq(:expired)
      expect(described_class.continue_state(run_with(steps: {"a" => step("running", {"n" => 1})}), now)).to be_nil
    end
  end

  describe ".continue_line" do
    it "names the step and its last attempt's instructions file" do
      run = run_with(steps: {"a" => step("running", {"n" => 1, "prompt_file" => "/x/a.1.md"})})

      expect(described_class.continue_line(run)).to eq("Continue step a. Your instructions are still in /x/a.1.md.")
    end
  end

  describe ".reminder_due" do
    let(:seen) { now - described_class::REMIND_AFTER }

    def hold(seen_at: seen.iso8601, details: {}, **fields)
      {"code" => "turn_ended_background", "since" => "2026-10-04T10:00:00Z", "seen_at" => seen_at, "reported_done" => true,
       "details" => {"step" => "a", "attempt" => 2, "missing" => [], "stale" => [], "tasks" => ["shell"]}.merge(details)}.merge(fields.transform_keys(&:to_s))
    end

    def held(reason = hold, reminder: nil, **fields)
      last = {"n" => 2}.merge(reminder ? {"background_reminder" => reminder} : {})
      run_with(steps: {"a" => step("running", {"n" => 1, "ended_at" => "2026-10-04T09:00:00Z"}, last)},
        **{"state" => "waiting", "pane" => "%1", "reason" => reason}.merge(fields.transform_keys(&:to_s)))
    end

    def due(run, at = now) = described_class.reminder_due(run, at)

    let(:target) { {pane: "%1", steps: [{step: "a", attempt: 2, seen_at: seen.iso8601}]} }

    it "answers the pane, the step, its last attempt and the hold's seen_at" do
      expect(due(held)).to eq(target)
    end

    it "is due from REMIND_AFTER after seen_at, not from since" do
      expect(described_class::REMIND_AFTER).to eq(300)
      expect(due(held, now - 1)).to be_nil
      expect(due(held, now)).to eq(target)
    end

    it "is due up to BACKGROUND_HOLD after seen_at and not past it" do
      expect(due(held, seen + described_class::BACKGROUND_HOLD)).to eq(target)
      expect(due(held, seen + described_class::BACKGROUND_HOLD + 1)).to be_nil
    end

    it "is not due when seen_at can't be read" do
      expect(due(held(hold(seen_at: "soon")))).to be_nil
      expect(due(held(hold(seen_at: nil)))).to be_nil
    end

    it "is not due when the turn did not report done" do
      expect(due(held(hold.except("reported_done")))).to be_nil
    end

    it "is not due for another reason, or none" do
      expect(due(held(hold.merge("code" => "turn_ended_incomplete")))).to be_nil
      expect(due(held(nil))).to be_nil
    end

    it "is not due while a file is missing, stale or invalid" do
      expect(due(held(hold(details: {"missing" => ["/x/a.md"]})))).to be_nil
      expect(due(held(hold(details: {"stale" => ["/x/a.md"]})))).to be_nil
      expect(due(held(hold(details: {"invalid" => [{"file" => "/x/a.md", "rule" => "symlink"}]})))).to be_nil
      expect(due(held(hold.except("details")))).to be_nil
    end

    it "is not due for a paused run" do
      expect(due(held(paused: {"since" => now.iso8601, "by" => "person"}))).to be_nil
    end

    it "is not due for a parked run, though the park names a pane the run waits on" do
      parked = held(parked: {"pane" => "%1", "expires_at" => (now + 60).iso8601})
      expect(Workspace::WorkflowTurnStuck.waiting_pane(parked)).to eq("%1")
      expect(due(parked)).to be_nil
    end

    it "is not due for an ended run, or a step that is no longer running" do
      expect(due(held(state: "cancelled"))).to be_nil
      run = held
      run["steps"]["a"]["state"] = "passed"
      expect(due(run)).to be_nil
    end

    it "is not due when the run has no pane" do
      expect(due(held(pane: nil))).to be_nil
    end

    it "is due once for an attempt, and again for the next attempt" do
      sent = held(reminder: {"count" => 1, "at" => now.iso8601})
      expect(due(sent, now + described_class::REMIND_RETRY)).to be_nil
      sent["steps"]["a"]["attempts"] << {"n" => 3}
      expect(due(sent)).to eq(pane: "%1", steps: [{step: "a", attempt: 3, seen_at: seen.iso8601}])
    end

    it "is due again REMIND_RETRY after a try that typed nothing, and not before" do
      expect(described_class::REMIND_RETRY).to eq(60)
      tried = held(reminder: {"count" => 0, "tried_at" => now.iso8601, "refused" => "pane_busy"})
      expect(due(tried, now + 59)).to be_nil
      expect(due(tried, now + 60)).to eq(target)
    end

    it "does not wait on a tried_at that is absent or can't be read" do
      expect(due(held(reminder: {"count" => 0}))).to eq(target)
      expect(due(held(reminder: {"count" => 0, "tried_at" => "soon"}))).to eq(target)
    end

    describe "as a wake" do
      it "wakes as :remind from REMIND_AFTER, and as :background once the hold is past its limit" do
        expect(described_class.wakeable?(held, now - 1)).to be_nil
        expect(described_class.wakeable?(held, now)).to eq(:remind)
        expect(described_class.wakeable?(held, seen + described_class::BACKGROUND_HOLD)).to eq(:remind)
        expect(described_class.wakeable?(held, seen + described_class::BACKGROUND_HOLD + 1)).to eq(:background)
      end

      it "does not wake for a claimed or just tried message, but still expires a claimed hold" do
        claimed = held(reminder: {"count" => 1, "at" => now.iso8601})
        tried = held(reminder: {"tried_at" => now.iso8601})

        expect(described_class.wakeable?(claimed, now + 3600)).to be_nil
        expect(described_class.wakeable?(claimed, seen + described_class::BACKGROUND_HOLD + 1)).to eq(:background)
        expect(described_class.wakeable?(tried, now + 59)).to be_nil
        expect(described_class.wakeable?(tried, now + 60)).to eq(:remind)
      end
    end

    describe ".reminder_claimed?" do
      let(:at) { now.iso8601 }
      let(:claim) { {"count" => 1, "at" => at} }

      def claimed?(run, given = at) = described_class.reminder_claimed?(run, target, given)

      it "stands while the step waits on the same pane, attempt, hold and claim" do
        expect(claimed?(held(reminder: claim))).to be(true)
      end

      it "does not stand without that claim on the attempt" do
        expect(claimed?(held)).to be(false)
        expect(claimed?(held(reminder: claim.merge("count" => 0)))).to be(false)
        expect(claimed?(held(reminder: claim), (now + 1).iso8601)).to be(false)
      end

      it "does not stand once the hold, its seen_at, the attempt or the pane changed" do
        expect(claimed?(held(nil, reminder: claim))).to be(false)
        expect(claimed?(held(hold.merge("code" => "turn_ended_incomplete"), reminder: claim))).to be(false)
        expect(claimed?(held(hold(seen_at: now.iso8601), reminder: claim))).to be(false)
        expect(claimed?(held(reminder: claim, pane: "%2"))).to be(false)
        later = held(reminder: claim)
        later["steps"]["a"]["attempts"] << {"n" => 3, "background_reminder" => claim}
        expect(claimed?(later)).to be(false)
      end

      it "does not stand for a parked, paused or ended run, one on another step, or a step a group turn waits to judge" do
        expect(claimed?(held(reminder: claim, parked: {"pane" => "%1"}))).to be(false)
        expect(claimed?(held(reminder: claim, paused: {"by" => "person"}))).to be(false)
        expect(claimed?(held(reminder: claim, state: "cancelled"))).to be(false)
        expect(claimed?(held(reminder: claim, current: "b"))).to be(false)
        expect(claimed?(held(reminder: claim, group_turn: {"siblings" => ["a"]}))).to be(false)
      end
    end

    context "with fan_out siblings" do
      def siblings(a: {}, b: {}, **fields)
        steps = {"a" => a, "b" => b}.to_h { |id, own| [id, step("running", {"n" => 1}).merge("reason" => hold).merge(own)] }
        run = run_with(steps: steps, current: "b", **{"pane" => "%1"}.merge(fields))
        run["definition"]["steps"].each { |each| each["group"] = "checks" }
        run
      end

      let(:both) { {pane: "%1", steps: %w[a b].map { |id| {step: id, attempt: 1, seen_at: seen.iso8601} }} }

      it "answers one target for the siblings that share a pane, the same read on either" do
        run = siblings
        expect(due(run)).to eq(both)
        expect(due(described_class.at_step(run, "a"))).to eq(both)
      end

      it "wakes for a sibling off the cursor, read on its own step" do
        run = siblings(a: {"pane" => "%2"}, b: {"pane" => "%3", "reason" => nil})

        cause, view = described_class.step_wake(run, now)

        expect([cause, view["current"]]).to eq([:remind, "a"])
      end

      it "is not due while a running sibling in the pane is not finished" do
        [nil, hold.except("reported_done"), hold(seen_at: (seen + 1).iso8601), {"code" => "waiting_agent_input", "details" => {}}].each do |reason|
          run = siblings(a: {"reason" => reason})
          expect(due(run)).to be_nil
          expect(due(described_class.at_step(run, "a"))).to be_nil
        end
      end

      it "is not due when a sibling in the pane was already sent its message" do
        expect(due(siblings(a: {"attempts" => [{"n" => 1, "background_reminder" => {"count" => 1}}]}))).to be_nil
      end

      it "leaves out a sibling that passed or has not started" do
        %w[passed pending].each do |state|
          expect(due(siblings(a: {"state" => state, "reason" => nil}))).to eq(pane: "%1", steps: [{step: "b", attempt: 1, seen_at: seen.iso8601}])
        end
      end

      it "is not due for a sibling whose later turn end waits to be judged after another sibling's check" do
        run = siblings(a: {"state" => "checking", "reason" => nil})
        waiting = run.merge("group_turn" => {"group" => "g", "siblings" => ["b"], "background" => []})
        expect(due(described_class.at_step(run, "b"))).to eq(pane: "%1", steps: [{step: "b", attempt: 1, seen_at: seen.iso8601}])
        expect(due(described_class.at_step(waiting, "b"))).to be_nil
      end

      it "judges siblings with their own panes alone" do
        run = siblings(a: {"pane" => "%2", "reason" => nil}, b: {"pane" => "%3"})
        expect(due(run)).to eq(pane: "%3", steps: [{step: "b", attempt: 1, seen_at: seen.iso8601}])
        expect(due(described_class.at_step(run, "a"))).to be_nil
      end
    end
  end

  describe ".reminder_line" do
    def line(produces)
      run = run_with(steps: produces.transform_values { step("running", {"n" => 1}) })
      run["definition"]["steps"].each { |each| each["produces"] = produces[each["id"]] }
      described_class.reminder_line(run, {pane: "%1", steps: produces.keys.map { |id| {step: id, attempt: 1, seen_at: now.iso8601} }})
    end

    let(:ask) { "Stop any background work you no longer need, then end your turn with your status line." }

    it "says the step is done and its files are in place" do
      expect(line("a" => ["a.md"])).to eq("Step a is reported done and its files are in place, but background work from this conversation " \
        "is still running, so the step is being held. #{ask}")
    end

    it "leaves out the files for a step with no produces" do
      expect(line("a" => [])).to eq("Step a is reported done, but background work from this conversation is still running, so the step is being held. #{ask}")
      expect(line("a" => nil)).to eq(line("a" => []))
    end

    it "names every step, and speaks of files only when each has some" do
      expect(line("a" => ["a.md"], "b" => ["b.md"], "c" => ["c.md"])).to eq("Steps a, b and c are reported done and their files are in place, " \
        "but background work from this conversation is still running, so the steps are being held. #{ask}")
      expect(line("a" => ["a.md"], "b" => [])).to start_with("Steps a and b are reported done, but background work")
    end

    it "is one line in every wording" do
      lines = [{"a" => ["a.md"]}, {"a" => []}, {"a" => ["a.md"], "b" => ["b.md"]}, {"a" => [], "b" => []}].map { |each| line(each) }
      expect(lines).to all(satisfy { |each| !each.include?("\n") })
    end
  end

  describe "attempt counts" do
    let(:run) do
      run_with(:steps => {"a" => step("failed", {"n" => 1}, {"n" => 2, "redelivered" => true}), "b" => step("running", {"n" => 1})}, "extra_attempts" => 1)
    end

    it "counts attempts but those the sweep typed again" do
      expect(described_class.attempts_made(run)).to eq(2)
    end

    it "adds extra attempts to the definition's allowance" do
      expect(described_class.attempt_allowance(run)).to eq(4)
      expect(described_class.attempts_spent?(run)).to be(false)
      expect(described_class.extra_attempts_needed(run)).to eq(-1)
    end

    it "is never spent for a definition with no max_attempts" do
      expect(described_class.attempts_spent?(run.merge("definition" => {}))).to be(false)
    end
  end

  describe "step attempt counts" do
    let(:run) do
      run_with(steps: {"a" => step("failed", {"n" => 1}, {"n" => 2, "redelivered" => true}, {"n" => 3}), "b" => step("pending")}).tap do |run|
        run["definition"]["steps"].first["max_attempts"] = 2
        run["steps"]["a"]["extra_attempts"] = 1
      end
    end

    it "counts a step's attempts but those the sweep typed again" do
      expect(described_class.step_attempts_made(run, "a")).to eq(2)
      expect(described_class.step_attempts_made(run, "b")).to eq(0)
    end

    it "adds the step's extra attempts to its cap, and has no allowance without a cap" do
      expect(described_class.step_allowance(run, "a")).to eq(3)
      expect(described_class.step_allowance(run, "b")).to be_nil
    end

    it "is spent at the allowance, and never for a step with no cap or an old run" do
      expect(described_class.step_attempts_spent?(run, "a")).to be(false)
      run["steps"]["a"]["extra_attempts"] = 0
      expect(described_class.step_attempts_spent?(run, "a")).to be(true)
      expect(described_class.step_attempts_spent?(run, "b")).to be(false)
      expect(described_class.step_attempts_spent?(run.merge("definition" => {}), "a")).to be(false)
    end

    it "needs one more than the shortfall" do
      run["steps"]["a"]["extra_attempts"] = 0
      expect(described_class.step_extra_attempts_needed(run, "a")).to eq(1)
      expect(described_class.step_extra_attempts_needed(run, "b")).to be_nil
    end

    it "targets from, else a waiting retry's step, else the current step" do
      expect(described_class.target_step(run, from: "b")).to eq("b")
      expect(described_class.target_step(run.merge("backoff" => {"to" => "b"}))).to eq("b")
      expect(described_class.target_step(run)).to eq("a")
    end
  end

  describe "review round counts" do
    let(:run) do
      run_with(steps: {"a" => step("failed", {"n" => 1}), "b" => step("pending")}).tap do |run|
        run["definition"]["steps"].first["review"] = {"from" => %w[skeptic], "max_rounds" => 2}
        run["definition"]["steps"].last["review"] = {"from" => %w[skeptic]}
      end
    end

    it "allows a step its review's max_rounds, the default when the stored review names none, and nothing without a review" do
      expect(described_class.review_rounds_allowance(run, "a")).to eq(2)
      expect(described_class.review_rounds_allowance(run, "b")).to eq(Workspace::WorkflowReviewSpec::DEFAULT_MAX_ROUNDS)
      run["definition"]["steps"].last.delete("review")
      expect(described_class.review_rounds_allowance(run, "b")).to be_nil
    end

    it "is spent once the step's review_rounds reach its allowance, and never without a review" do
      expect(described_class.review_rounds_spent?(run, "a")).to be false
      run["steps"]["a"]["review_rounds"] = 2
      expect(described_class.review_rounds_spent?(run, "a")).to be true
      run["definition"]["steps"].first.delete("review")
      expect(described_class.review_rounds_spent?(run, "a")).to be false
    end
  end

  describe ".review_rounds_allowance and .review_extra_rounds_needed" do
    let(:run) do
      {"definition" => {"steps" => [{"id" => "a", "review" => {"from" => %w[x], "need" => 1, "max_rounds" => 2}}, {"id" => "b"}]},
       "steps" => {"a" => {"review_rounds" => 3}, "b" => {}}}
    end

    it "adds the step's extra_rounds to max_rounds, and needs the overrun plus one" do
      expect(described_class.review_rounds_allowance(run, "a")).to eq(2)
      expect(described_class.review_extra_rounds_needed(run, "a")).to eq(2)
      run["steps"]["a"]["extra_rounds"] = 2
      expect(described_class.review_rounds_allowance(run, "a")).to eq(4)
      expect(described_class.review_rounds_spent?(run, "a")).to be false
      expect(described_class.review_extra_rounds_needed(run, "a")).to eq(0)
    end

    it "is nil for a step with no review" do
      expect(described_class.review_extra_rounds_needed(run, "b")).to be_nil
    end
  end

  describe ".rejection_limit and .rounds_refuse_resume?" do
    let(:run) do
      run_with(steps: {"a" => step("failed", {"n" => 1}), "b" => step("pending")}).tap do |run|
        run["current"] = "a"
        run["definition"]["max_attempts"] = 5
        run["definition"]["steps"].first["review"] = {"from" => %w[skeptic], "max_rounds" => 2}
        run["steps"]["a"]["review_rounds"] = 1
      end
    end

    it "lets a rejected step try again with rounds and attempts left, and names the first limit spent: run, step, rounds" do
      expect(described_class.rejection_limit(run)).to eq("rounds" => 1, "max_rounds" => 2)
      run["steps"]["a"]["review_rounds"] = 2
      expect(described_class.rejection_limit(run)).to include("limit" => "rounds")
      run["definition"]["steps"].first["max_attempts"] = 1
      expect(described_class.rejection_limit(run)).to include("limit" => "step", "attempts" => 1, "max_attempts" => 1)
      run["definition"]["max_attempts"] = 1
      expect(described_class.rejection_limit(run)).to include("limit" => "run", "attempts" => 1, "max_attempts" => 1)
    end

    it "refuses a plain resume only once the rounds are spent, of a rejected step or a round that would start" do
      run["reason"] = {"code" => "review_rejected"}
      expect(described_class.rounds_refuse_resume?(run)).to be false
      run["steps"]["a"]["review_rounds"] = 2
      expect(described_class.rounds_refuse_resume?(run)).to be true
      run["reason"] = {"code" => "failed_check"}
      expect(described_class.rounds_refuse_resume?(run)).to be false
      run["steps"]["a"].merge!("state" => "reviewing", "review" => {"round" => 2, "ended_at" => "x"})
      run["reason"] = {"code" => "review_incomplete"}
      expect(described_class.rounds_refuse_resume?(run)).to be true
    end
  end

  describe ".starts_attempt?" do
    let(:running) { run_with(steps: {"a" => step("running")}) }

    it "starts one for --from, a failed step, or a running step given a pane" do
      expect(described_class.starts_attempt?(running, from: "a", pane: nil)).to be(true)
      expect(described_class.starts_attempt?(run_with(steps: {"a" => step("failed")}), from: nil, pane: nil)).to be(true)
      expect(described_class.starts_attempt?(running, from: nil, pane: "%1")).to be(true)
    end

    it "does not for a running step with no pane, a check, or a lock wait" do
      expect(described_class.starts_attempt?(running, from: nil, pane: nil)).to be(false)
      expect(described_class.starts_attempt?(run_with(steps: {"a" => step("checking")}), from: nil, pane: nil)).to be(false)
      expect(described_class.starts_attempt?(run_with(:steps => {"a" => step("waiting")}, "reason" => {"code" => "waiting_lock"}), from: nil, pane: nil)).to be(false)
    end
  end

  describe "a step that keeps its own slots (a fan_out group member)" do
    def grouped(lint: {}, test: {}, **fields)
      run = run_with(:steps => {"lint" => step("failed").merge(lint), "test" => step("running").merge(test)}, "state" => "waiting", "reason" => nil, **fields)
      run["definition"]["steps"].each { |each| each["group"] = "checks" }
      run
    end

    let(:waiting) { {"until" => (now + 120).iso8601, "to" => "lint", "pane" => "%4"} }

    it "finds the step's own waiting retry for the tick and the resume" do
      run = grouped(lint: {"backoff" => waiting, "reason" => {"code" => "retry_backoff"}})

      expect(described_class.target_step(run)).to eq("lint")
      expect(described_class.starts_attempt?(run, from: nil, pane: nil)).to be(true)
      expect(described_class.backoff(run, now)).to include(state: :waiting, wait: 120, to: "lint")
      expect(described_class.wakeable?(run, now + 120)).to eq(:backoff)
    end

    it "answers for a sibling from the sibling's own slots" do
      run = grouped(lint: {"backoff" => waiting})

      expect(described_class.target_step(run, step: "test")).to eq("lint")
      expect(described_class.starts_attempt?(run, from: nil, pane: nil, step: "test")).to be(false)
      expect(described_class.starts_attempt?(run, from: nil, pane: "%5", step: "test")).to be(true)
    end

    it "names a hold from the step's own slots, for the step asked about" do
      run = grouped(lint: {"backoff" => waiting.merge("blocked" => "pane_gone")}, test: {"budget_hold" => {"context" => "fresh"}})

      expect(described_class.held_reason(run)).to eq("retry_blocked")
      expect(described_class.held_reason(run, step: "test")).to eq("budget_hold")
      expect(described_class.starts_attempt?(run, from: nil, pane: nil, step: "test")).to be(true)
      expect(described_class.held_reason(grouped(test: {"timeout_hold" => {}}), step: "test")).to eq("timeout_hold")
      expect(described_class.held_reason(grouped(test: {"reason" => {"code" => "waiting_you"}}), step: "test")).to eq("reason")
      expect(described_class.held_reason(grouped(test: {"reason" => {"code" => "waiting_you"}}))).to be_nil
    end

    it "takes a round hold from the step's own slots" do
      run = grouped(test: {"budget_hold" => {"review_round" => 2}})

      expect(described_class.round_hold?(run, step: "test")).to be(true)
      expect(described_class.round_hold?(run)).to be(false)
    end
  end

  describe ".backoff" do
    let(:run) { run_with(:steps => {"a" => step("failed")}, "state" => "waiting", "backoff" => {"until" => (now + 120).iso8601, "to" => "a"}) }

    it "says how long a wait has left, then that it is due" do
      expect(described_class.backoff(run, now)).to include(state: :waiting, wait: 120, to: "a")
      expect(described_class.backoff(run, now + 120)).to include(state: :due, wait: 0)
    end

    it "is nil for a run that is not waiting or has no backoff" do
      expect(described_class.backoff(run.merge("state" => "running"), now)).to be_nil
      expect(described_class.backoff(run.except("backoff"), now)).to be_nil
    end
  end

  describe ".redelivery" do
    let(:run) do
      run_with(:steps => {"a" => step("waiting", {"n" => 1, "outcome" => "not_delivered", "ended_at" => now.iso8601})},
        "state" => "waiting", "reason" => {"code" => "waiting_you", "details" => {"kind" => "dispatch", "error" => "pane_busy"}})
        .tap { |each| each["definition"]["redeliver"] = 2 }
    end

    it "waits out a short first backoff for a busy pane, then is due" do
      expect(described_class.redelivery(run, now)).to include(state: :waiting, wait: 15, retries: 0, limit: 2)
      expect(described_class.redelivery(run, now + 15)).to include(state: :due)
    end

    it "says when the retry is due, waiting or overdue, and gives no time once the retries are spent" do
      expect(described_class.redelivery(run, now)).to include(state: :waiting, due: "2026-10-04T12:00:15Z")
      expect(described_class.redelivery(run, now + 900)).to include(state: :due, due: "2026-10-04T12:00:15Z")
      run["steps"]["a"]["attempts"].last["redelivery"] = 2
      expect(described_class.redelivery(run, now)).to eq(state: :exhausted, retries: 2, limit: 2, wait: 0, code: "pane_busy")
    end

    it "keeps the longer backoffs for a busy pane's later retries" do
      run["steps"]["a"]["attempts"].last["redelivery"] = 1
      expect(described_class.redelivery(run, now)).to include(state: :waiting, wait: 300, retries: 1)
    end

    it "keeps the first backoff for a code other than a busy pane" do
      run["reason"]["details"]["error"] = "restart_in_progress"
      expect(described_class.redelivery(run, now)).to include(state: :waiting, wait: 60, retries: 0)
    end

    it "retries an unconfirmed clear, which proves the line was not typed, after the first backoff" do
      run["reason"]["details"]["error"] = "clear_not_confirmed"
      expect(described_class.redelivery(run, now)).to include(state: :waiting, wait: 60, retries: 0, limit: 2)
      expect(described_class.redelivery(run, now + 60)).to include(state: :due)
      expect(described_class.wakeable?(run, now + 60)).to eq(:redeliver)
      run["steps"]["a"]["attempts"].last["redelivery"] = 2
      expect(described_class.redelivery(run, now)).to include(state: :exhausted)
    end

    it "does not retry an unconfirmed clear whose /clear may still be in the input box" do
      run["reason"]["details"].merge!("error" => "clear_not_confirmed", "reason" => "clear_unsubmitted")
      expect(described_class.redelivery(run, now)).to be_nil
    end

    it "is nil for a context_unknown refusal and for a prompt the daemon could not confirm" do
      run["reason"]["details"]["error"] = "context_unknown"
      expect(described_class.redelivery(run, now)).to be_nil
      run["reason"]["details"].merge!("error" => "not_delivered", "reason" => "prompt_unconfirmed")
      expect(described_class.redelivery(run, now)).to be_nil
    end

    it "wakes the tick once the retry is due, not while it waits" do
      expect(described_class.wakeable?(run, now)).to be_nil
      expect(described_class.wakeable?(run, now + 15)).to eq(:redeliver)
    end

    it "is nil for a code a retry could type twice" do
      run["reason"]["details"]["error"] = "not_delivered"
      expect(described_class.redelivery(run, now)).to be_nil
    end
  end

  describe ".undelivered" do
    def line(error, code: "waiting_you", **details)
      {"code" => code, "details" => {"kind" => "dispatch", "error" => error}.merge(details.transform_keys(&:to_s))}
    end

    def failed(reason, redeliver: 2, **fields)
      run_with(:steps => {"a" => step("waiting", {"n" => 1, "outcome" => "not_delivered", "ended_at" => now.iso8601})}, "state" => "waiting", "reason" => reason)
        .merge(fields.transform_keys(&:to_s)).tap { |run| run["definition"]["redeliver"] = redeliver }
    end

    def park(retries) = {"id" => "p1", "expires_at" => (now + 3600).iso8601, "retries" => retries}

    it "is the code of a failure no retry is for" do
      expect(described_class.undelivered(failed(line("not_delivered")), now)).to eq("not_delivered")
      expect(described_class.undelivered(failed(line("no_such_pane")), now)).to eq("no_such_pane")
    end

    it "is the code of a line whose pane is gone" do
      expect(described_class.undelivered(failed(line("pane_gone", code: "pane_gone")), now)).to eq("pane_gone")
    end

    it "is the code of a listed failure the definition or its reason keeps from being retried" do
      expect(described_class.undelivered(failed(line("pane_busy"), redeliver: 0), now)).to eq("pane_busy")
      expect(described_class.undelivered(failed(line("pane_busy", reason: "prompt_unconfirmed")), now)).to eq("pane_busy")
    end

    it "is nil while a retry waits, is due, or is used up" do
      run = failed(line("pane_busy"))
      expect(described_class.undelivered(run, now)).to be_nil
      expect(described_class.undelivered(run, now + 3600)).to be_nil

      run["steps"]["a"]["attempts"].last["redelivery"] = 2
      expect(described_class.redelivery(run, now)).to include(state: :exhausted)
      expect(described_class.undelivered(run, now)).to be_nil
    end

    it "is nil for a run only created, another kind of wait, another reason and none" do
      [line("not_started"), {"code" => "waiting_you", "details" => {"kind" => "gate"}}, line("not_delivered", code: "failed_check"), nil].each do |reason|
        expect(described_class.undelivered(failed(reason), now)).to be_nil
      end
    end

    it "keeps its answer under a person's parked resume" do
      expect(described_class.undelivered(failed(line("not_delivered"), parked: park(0)), now)).to eq("not_delivered")
      expect(described_class.undelivered(failed(line("pane_busy"), parked: park(0)), now)).to be_nil
    end

    it "is nil under a park made to type the line again" do
      expect(described_class.undelivered(failed(line("no_such_pane"), parked: park(1)), now)).to be_nil
    end

    it "reads a sibling's own line, which a park for the cursor's step does not cover" do
      run = run_with(:steps => {"a" => step("waiting", {"n" => 1}).merge("reason" => line("no_such_pane")), "b" => step("waiting", {"n" => 1}).merge("reason" => line("not_delivered"))},
        "parked" => park(1))
      run["definition"]["steps"].each { |each| each["group"] = "checks" }

      expect(described_class.undelivered(run, now)).to be_nil
      expect(described_class.undelivered(run, now, step: "b")).to eq("not_delivered")
    end

    it "gives the reason's code for a failure stored with no error" do
      expect(described_class.undelivered(failed(line("")), now)).to eq("waiting_you")
    end

    it "is nil for a run that can't be read, and reads a malformed attempt as no retry" do
      [{}, {"current" => "a"}, {"reason" => "x"}, failed("x"), failed({"code" => "waiting_you", "details" => "x"})].each do |run|
        expect(described_class.undelivered(run, now)).to be_nil
      end
      expect(described_class.undelivered(failed(line("pane_busy"), steps: "x"), now)).to eq("pane_busy")
    end
  end

  describe ".sweep_marks" do
    let(:run) do
      run_with(:steps => {"a" => step("running", {"n" => 2})}, "sweep" => {"step" => "a", "attempt" => 2, "stalled" => {}})
    end

    it "gives the marks for the current attempt and nothing for another" do
      expect(described_class.sweep_marks(run)).to eq("step" => "a", "attempt" => 2, "stalled" => {})
      expect(described_class.sweep_marks(run.merge("sweep" => {"step" => "a", "attempt" => 1}))).to eq({})
    end

    it "keeps the budget's interrupt mark" do
      marks = {"step" => "a", "attempt" => 2, "budget_interrupt" => {"state" => "sent", "at" => "2026-10-04T12:00:00Z"}}
      expect(described_class.sweep_marks(run.merge("sweep" => marks))).to eq(marks)
    end
  end

  describe "INTERRUPT_MARK_KEYS" do
    it "gives each interrupt cause its own mark, and neither the budget's nor a hung turn's pauses the clock" do
      expect(described_class::INTERRUPT_MARK_KEYS).to eq("timed_out" => "interrupt", "run_timed_out" => "run_interrupt", "budget_spent" => "budget_interrupt",
        Workspace::WorkflowTurnStuck::CAUSE => "turn_interrupt")
      expect(described_class::STALL_CAUSES).not_to include("budget_spent")
      expect(described_class::STALL_CAUSES).not_to include(Workspace::WorkflowTurnStuck::CAUSE)
    end
  end

  describe ".park_timeout_message" do
    it "names the pane, and adds the lost check only for a checking step" do
      expect(described_class.park_timeout_message("%5")).to start_with("the turn in pane %5 did not end within 1 hour")
      expect(described_class.park_timeout_message("%5")).not_to include("A check that finished")
      expect(described_class.park_timeout_message("%5", checking: true)).to end_with("resume the run to run it again.")
    end
  end

  describe ".fingerprint" do
    let(:run) { run_with(:steps => {"a" => step("running", {"n" => 1})}, "reason" => {"code" => "turn_ended_background", "since" => "t", "seen_at" => "u"}) }

    it "leaves out what a reader cannot see change" do
      other = run.merge("reason" => run["reason"].merge("seen_at" => "v", "details" => {"tasks" => []}))
      expect(described_class.fingerprint(other)).to eq(described_class.fingerprint(run))
    end

    it "changes with the step's state or a park" do
      expect(described_class.fingerprint(run)).not_to eq(described_class.fingerprint(run.merge("parked" => {})))
    end
  end

  describe ".sweep_target?" do
    let(:run) { run_with(steps: {"a" => step("running", {"n" => 1})}) }

    it "needs the step and attempt the sweep saw" do
      expect(described_class.sweep_target?(run, "a", 1, false, now)).to be(true)
      expect(described_class.sweep_target?(run, "b", 1, false, now)).to be(false)
      expect(described_class.sweep_target?(run, "a", 2, false, now)).to be(false)
    end

    it "for a running step needs no park and no reason, except an incomplete turn when allowed" do
      expect(described_class.sweep_target?(run, "a", 1, true, now)).to be(true)
      expect(described_class.sweep_target?(run.merge("parked" => {}), "a", 1, true, now)).to be(false)
      stopped = run.merge("reason" => {"code" => "turn_ended_incomplete"})
      expect(described_class.sweep_target?(stopped, "a", 1, true, now)).to be(false)
      expect(described_class.sweep_target?(stopped, "a", 1, :or_incomplete, now)).to be(true)
    end
  end

  describe "step-scoped steps" do
    let(:hold) { {"allowance" => 10} }
    let(:grouped) do
      run = run_with(steps: {"a" => step("running", {"n" => 1}).merge("budget_hold" => hold), "b" => step("running", {"n" => 1})})
      run.merge("current" => "a", "definition" => {"steps" => [{"id" => "a", "group" => "g1"}, {"id" => "b", "group" => "g1"}]})
    end

    it "reads each step's own holds, so a hold on one does not hold the other" do
      expect(described_class.starts_attempt?(grouped, from: nil, pane: nil, step: "a")).to be(true)
      expect(described_class.starts_attempt?(grouped, from: nil, pane: "%1", step: "b")).to be(true)
      grouped["state"] = "waiting"
      expect(described_class.held_reason(grouped, step: "a")).to eq("budget_hold")
      expect(described_class.held_reason(grouped, step: "b")).to be_nil
    end

    it "answers sweep_target? for the step it is given, not the cursor's" do
      expect(described_class.sweep_target?(grouped, "b", 1, false, now)).to be(true)
      expect(described_class.sweep_target?(grouped, "b", 1, true, now)).to be(true)
      expect(described_class.sweep_target?(grouped.merge("definition" => {"steps" => [{"id" => "a"}, {"id" => "b"}]}), "b", 1, false, now)).to be(false)
    end

    it "reads the given step's own reason, not the cursor's" do
      own = grouped.merge("steps" => grouped["steps"].merge("b" => step("running", {"n" => 1}).merge("reason" => {"code" => "waiting_on_person"})))
      expect(described_class.sweep_target?(own, "b", 1, true, now)).to be(false)
      expect(described_class.sweep_target?(own, "b", 1, :or_incomplete, now)).to be(false)

      incomplete = grouped.merge("reason" => {"code" => "waiting_on_person"},
        "steps" => grouped["steps"].merge("b" => step("running", {"n" => 1}).merge("reason" => {"code" => "turn_ended_incomplete"})))
      expect(described_class.sweep_target?(incomplete, "b", 1, true, now)).to be(false)
      expect(described_class.sweep_target?(incomplete, "b", 1, :or_incomplete, now)).to be(true)
    end

    it "reports the given step in budget_details" do
      expect(described_class.budget_details(grouped, {}, step: "b")["step"]).to eq("b")
      expect(described_class.budget_details(grouped, {})["step"]).to eq("a")
    end
  end

  describe ".left_alone" do
    let(:run) { run_with(steps: {"a" => step("running", {"n" => 1})}) }

    it "says an agent is working when nothing shows the turn over" do
      state = run["steps"]["a"]
      expect(described_class.left_alone(run, state, nil, nil, now, -> { "%1" })).to eq("an agent is working on step a")
      expect(described_class.left_alone(run, state, "%2", nil, now, -> { "%1" })).to be_nil
      expect(described_class.left_alone(run, state, nil, {"step" => "a", "attempt" => 1}, now, -> { "%1" })).to be_nil
    end

    it "names the bound pane while the line is still being delivered" do
      state = step("running", {"n" => 1, "delivery" => "delivering", "started_at" => now.iso8601})
      expect(described_class.left_alone(run, state, nil, nil, now, -> { "%1" })).to eq("step a's line is still being delivered to pane %1")
    end
  end

  describe ".budget_details" do
    it "names the run and step and takes the reading's counts, tokens and extra tokens" do
      reading = {"tokens" => 100, "action" => "hold", "extra_tokens" => 0, "allowance" => 100, "used" => 120, "counted" => 2, "uncounted" => 0,
                 "measured" => true, "spent" => true, "needed" => 21, "suggested" => 100_000}

      expect(described_class.budget_details({"id" => "wr_1", "current" => "plan"}, reading)).to eq("run_id" => "wr_1", "step" => "plan",
        "used" => 120, "allowance" => 100, "counted" => 2, "uncounted" => 0, "needed" => 21, "suggested" => 100_000, "tokens" => 100, "extra_tokens" => 0)
    end
  end

  describe ".stop_reason" do
    let(:details) { {"step" => "a", "attempt" => 1} }
    let(:stored) { {"code" => "turn_ended_incomplete", "since" => "2026-10-04T11:00:00Z", "details" => details} }

    it "keeps the stored since for the same stop" do
      expect(described_class.stop_reason(stored, nil, "turn_ended_incomplete", details, "2026-10-04T12:00:00Z")).to eq(stored)
    end

    it "is fresh for another attempt, or once a newer turn has started" do
      fresh = {"code" => "turn_ended_incomplete", "since" => "2026-10-04T12:00:00Z", "details" => {"step" => "a", "attempt" => 2}}
      expect(described_class.stop_reason(stored, nil, "turn_ended_incomplete", fresh["details"], fresh["since"])).to eq(fresh)
      expect(described_class.stop_reason(stored, Time.utc(2026, 10, 4, 11, 30), "turn_ended_incomplete", details, fresh["since"])).to include("since" => fresh["since"])
    end
  end

  describe ".after_failure" do
    let(:failure) { {"cause" => "check", "code" => "check_failed"} }

    def failed_run(on_fail, loops: {}, attempts: 1)
      run_with(steps: {"verify" => step("failed", *Array.new(attempts) { |index| {"n" => index + 1} })}).merge("loops" => loops).tap do |run|
        run["definition"]["steps"].first["on_fail"] = on_fail if on_fail
      end
    end

    it "stops the first step's failure with no on_fail: there is no earlier step to hand it to" do
      expect(described_class.after_failure(failed_run(nil), failure)).to eq(kind: :stop)
    end

    it "loops back at once, counting the edge, while loops and attempts last" do
      run = failed_run({"goto" => "verify", "max" => 2}, loops: {"verify->verify" => 1})

      expect(described_class.after_failure(run, failure)).to eq(kind: :loop, edge: "verify->verify", to: "verify", count: 2, wait: nil)
    end

    it "carries the on_fail backoff as the wait" do
      run = failed_run({"goto" => "verify", "max" => 2, "backoff" => 30})

      expect(described_class.after_failure(run, failure)).to include(kind: :loop, wait: 30)
    end

    it "stops once the edge's loops are used up, or the run's attempts" do
      expect(described_class.after_failure(failed_run({"goto" => "verify", "max" => 1}, loops: {"verify->verify" => 1}), failure)).to eq(kind: :stop)
      expect(described_class.after_failure(failed_run({"goto" => "verify", "max" => 5}, attempts: 3), failure)).to eq(kind: :stop)
    end

    it "stops on a code or cause on_fail excepts" do
      expect(described_class.after_failure(failed_run({"goto" => "verify", "max" => 2, "except" => ["check_failed"]}), failure)).to eq(kind: :stop)
      expect(described_class.after_failure(failed_run({"goto" => "verify", "max" => 2, "except" => ["check"]}), failure)).to eq(kind: :stop)
    end

    it "stops a permission_wait_timeout under a goto that would loop and that does not except it" do
      dialog = {"cause" => "permission_wait", "code" => "permission_wait_timeout"}

      expect(described_class.after_failure(failed_run({"goto" => "verify", "max" => 5}), dialog)).to eq(kind: :stop)
    end

    it "stops a protected_changed under a goto that would loop and that does not except it" do
      changed = {"cause" => "guard", "guard" => "protected_changed", "code" => "protected_changed"}

      expect(described_class.after_failure(failed_run({"goto" => "verify", "max" => 5}), changed)).to eq(kind: :stop)
    end

    it "stops a permission_wait_timeout ahead of a fan_out group's goto" do
      run = failed_run(nil)
      run["definition"]["steps"].first["group"] = "checks"
      run["definition"]["groups"] = {"checks" => {"on_fail" => {"goto" => "verify", "max" => 5}}}

      expect(described_class.after_failure(run, {"cause" => "permission_wait", "code" => "permission_wait_timeout"})).to eq(kind: :stop)
    end
  end

  describe ".after_failure with on_fail routes" do
    let(:no_commit) { {"cause" => "check", "code" => "no_commit"} }

    def routed_run(routes, on_fail: nil, loops: {}, attempts: 1, current: "verify")
      steps = {"plan" => step("passed", {"n" => 1}), "implement" => step("passed", {"n" => 1}),
               "verify" => step("failed", *Array.new(attempts) { |index| {"n" => index + 1} })}
      run_with(steps: steps, current: current).merge("loops" => loops).tap do |run|
        run["definition"]["max_attempts"] = 20
        verify = run["definition"]["steps"].find { |each| each["id"] == current }
        verify["on_fail_routes"] = routes if routes
        verify["on_fail"] = on_fail if on_fail
      end
    end

    it "loops back to a route's goto on its own edge, with its max and no backoff or context when there is no plain goto" do
      run = routed_run({"no_commit" => {"goto" => "plan", "max" => 2}})

      expect(described_class.after_failure(run, no_commit))
        .to eq(kind: :loop, edge: "verify->plan#no_commit", to: "plan", count: 1, wait: nil, max: 2, context: nil, log_tail: nil, route: "no_commit")
    end

    it "runs the step itself again on retry: step" do
      run = routed_run({"no_commit" => {"retry" => "step", "max" => 1}})

      expect(described_class.after_failure(run, no_commit)).to include(kind: :loop, edge: "verify->verify#no_commit", to: "verify", count: 1, route: "no_commit")
    end

    it "stops on a stop route, even where the plain goto would loop" do
      run = routed_run({"no_commit" => "stop"}, on_fail: {"goto" => "implement", "max" => 5})

      expect(described_class.after_failure(run, no_commit)).to eq(kind: :stop, route: "no_commit")
    end

    it "takes backoff, context and log_tail from the plain goto" do
      on_fail = {"goto" => "implement", "max" => 5, "backoff" => 30, "context" => "continue", "log_tail" => 20}
      run = routed_run({"no_commit" => {"retry" => "step", "max" => 1}}, on_fail: on_fail)

      expect(described_class.after_failure(run, no_commit)).to include(to: "verify", wait: 30, context: "continue", log_tail: 20, max: 1)
    end

    it "falls back to the plain goto once the route's max is spent" do
      run = routed_run({"no_commit" => {"retry" => "step", "max" => 1}}, on_fail: {"goto" => "implement", "max" => 5}, loops: {"verify->verify#no_commit" => 1})

      expect(described_class.after_failure(run, no_commit)).to eq(kind: :loop, edge: "verify->implement", to: "implement", count: 1, wait: nil)
    end

    it "stops a route loop when the run's attempts or the target's own cap are spent" do
      spent = routed_run({"no_commit" => {"goto" => "plan", "max" => 5}}, attempts: 3).tap { |run| run["definition"]["max_attempts"] = 3 }
      capped = routed_run({"no_commit" => {"goto" => "plan", "max" => 5}}).tap { |run| run["definition"]["steps"].first["max_attempts"] = 1 }

      expect(described_class.after_failure(spent, no_commit)).to eq(kind: :stop, route: "no_commit")
      expect(described_class.after_failure(capped, no_commit)).to eq(kind: :stop, limit: :step, step: "plan", route: "no_commit")
    end

    it "lets STOP_CODES stop ahead of a route" do
      changed = {"cause" => "guard", "code" => "protected_changed"}
      run = routed_run({"protected_changed" => {"retry" => "step", "max" => 3}})

      expect(described_class.after_failure(run, changed)).to eq(kind: :stop)
    end

    it "gives today's answer for a code no route names" do
      routed = routed_run({"no_commit" => {"retry" => "step", "max" => 1}}, on_fail: {"goto" => "implement", "max" => 5})
      plain = routed_run(nil, on_fail: {"goto" => "implement", "max" => 5})
      failure = {"cause" => "check", "code" => "check_failed"}

      expect(described_class.after_failure(routed, failure)).to eq(described_class.after_failure(plain, failure))
    end

    it "sends an unnamed code of a goto-less routes step through the implicit move, which stops on the first step" do
      failure = {"cause" => "check", "code" => "check_failed"}
      routes = {"no_commit" => {"retry" => "step", "max" => 1}}

      expect(described_class.after_failure(routed_run(routes), failure)).to eq(kind: :loop, edge: "verify->implement", to: "implement", count: 1, wait: nil)
      expect(described_class.after_failure(routed_run(routes, current: "plan"), failure)).to eq(kind: :stop)
    end

    it "treats a retry: check route as unrouted, whatever its run total, and leaves loops alone" do
      on_fail = {"goto" => "implement", "max" => 5}
      [{}, {"verify#no_commit" => 3}].each do |loops|
        routed = routed_run({"no_commit" => {"retry" => "check", "max" => 2}}, on_fail: on_fail, loops: loops.dup)
        plain = routed_run(nil, on_fail: on_fail, loops: loops.dup)

        expect(described_class.after_failure(routed, no_commit)).to eq(described_class.after_failure(plain, no_commit))
        expect(routed["loops"]).to eq(loops)
      end
    end

    it "stops a route loop whose failure repeats" do
      signed = ->(n) { {"n" => n, "outcome" => "failed", "failure_signature" => {"digest" => "same", "log" => "/logs/verify.#{n}.check.log"}} }
      run = routed_run({"no_commit" => {"retry" => "step", "max" => 5}})
      run["steps"]["verify"]["attempts"] = [signed.call(1), signed.call(2)]

      expect(described_class.after_failure(run, no_commit)).to include(kind: :stop, repeated: an_instance_of(Array))
    end
  end

  describe ".check_retry" do
    let(:verify) { {"id" => "verify", "status" => {"run" => "make check"}, "on_fail_routes" => {"flaky" => {"retry" => "check", "max" => 2}}} }
    let(:flaky) { {"cause" => "check", "code" => "flaky"} }

    def runs(*codes) = {"n" => 1, "check_runs" => codes.map { |code| {"log" => "/logs/verify.1.check.log", "code" => code} }}

    it "runs the check again while the attempt's runs of the code are under the route's max" do
      expect(described_class.check_retry(verify, runs, flaky)).to eq(code: "flaky", edge: "verify#flaky", count: 1, max: 2)
      expect(described_class.check_retry(verify, runs("flaky", "other"), flaky)).to eq(code: "flaky", edge: "verify#flaky", count: 2, max: 2)
      expect(described_class.check_retry(verify, runs("flaky", "flaky"), flaky)).to be_nil
    end

    it "is nil for a code no retry: check route names, and for a failure that is not the check's own" do
      expect(described_class.check_retry(verify, runs, flaky.merge("code" => "check_failed"))).to be_nil
      expect(described_class.check_retry(verify.merge("on_fail_routes" => {"flaky" => {"retry" => "step", "max" => 2}}), runs, flaky)).to be_nil
      expect(described_class.check_retry(verify.merge("on_fail_routes" => {"flaky" => "stop"}), runs, flaky)).to be_nil
      expect(described_class.check_retry(verify.except("on_fail_routes"), runs, flaky)).to be_nil
      expect(described_class.check_retry(verify, runs, flaky.merge("cause" => "guard"))).to be_nil
    end
  end

  describe "a failure that repeats" do
    let(:failure) { {"cause" => "check", "code" => "check_failed"} }

    def signed(n, digest = "same", outcome: "failed", blank: false)
      signature = {"digest" => digest, "log" => "/logs/verify.#{n}.check.log"}
      signature = {"digest" => digest, "blank" => true} if blank
      {"n" => n, "outcome" => outcome, "failure_signature" => signature}
    end

    def blanks(count) = (1..count).map { |n| signed(n, blank: true) }

    def unsigned(n, outcome) = {"n" => n, "outcome" => outcome}

    def verify_run(*attempts, keys: {}, state: {}, **fields)
      run_with(steps: {"implement" => step("passed", {"n" => 1}), "verify" => step("failed", *attempts).merge(state)}, current: "verify", **fields).merge("loops" => {}).tap do |run|
        run["definition"]["max_attempts"] = 20
        run["definition"]["steps"][1].merge!(keys)
      end
    end

    def numbers(run) = described_class.repeated_attempts(run, "verify")&.map { |each| each["attempt"] }

    describe ".repeated_attempts" do
      it "names two equal failures in a row, oldest first, with their logs" do
        expect(described_class.repeated_attempts(verify_run(signed(1), signed(2)), "verify"))
          .to eq([{"attempt" => 1, "log" => "/logs/verify.1.check.log"}, {"attempt" => 2, "log" => "/logs/verify.2.check.log"}])
      end

      it "is nil for one failure, for a step with no attempt, and for two that differ" do
        expect(numbers(verify_run(signed(1)))).to be_nil
        expect(numbers(verify_run)).to be_nil
        expect(numbers(verify_run(signed(1), signed(2, "other")))).to be_nil
      end

      it "needs three when the failures left no log to compare" do
        expect(numbers(verify_run(*blanks(2)))).to be_nil
        expect(described_class.repeated_attempts(verify_run(*blanks(3)), "verify")).to eq([{"attempt" => 1}, {"attempt" => 2}, {"attempt" => 3}])
      end

      %w[not_delivered interrupted cancelled].each do |outcome|
        it "passes over an attempt that ended #{outcome}" do
          expect(numbers(verify_run(signed(1), unsigned(2, outcome), signed(3)))).to eq([1, 3])
        end
      end

      %w[passed overridden].each do |outcome|
        it "ends the row at an attempt that ended #{outcome}" do
          expect(numbers(verify_run(signed(1), unsigned(2, outcome), signed(3)))).to be_nil
          expect(numbers(verify_run(signed(1), signed(2, outcome: outcome), signed(3)))).to be_nil
        end
      end

      it "ends the row at a failure with no signature, as in a run stored before signatures, or with another digest" do
        expect(numbers(verify_run(signed(1), unsigned(2, "failed"), signed(3)))).to be_nil
        expect(numbers(verify_run(signed(1), signed(2, "other"), signed(3)))).to be_nil
        expect(numbers(verify_run(signed(1), signed(2, "other"), signed(3), signed(4)))).to eq([3, 4])
      end

      it "is nil when the last failure has no signature" do
        expect(numbers(verify_run(signed(1), signed(2), unsigned(3, "failed")))).to be_nil
      end

      it "does not look at or before the step's resume mark" do
        expect(numbers(verify_run(signed(1), signed(2), state: {"repeats_after" => 1}))).to be_nil
        expect(numbers(verify_run(signed(1), signed(2), signed(3), state: {"repeats_after" => 1}))).to eq([2, 3])
        expect(numbers(verify_run(signed(1), signed(2), state: {"repeats_after" => 2}))).to be_nil
      end

      it "is nil for a step that says on_repeat: continue, and not for one that says stop" do
        expect(numbers(verify_run(signed(1), signed(2), keys: {"on_repeat" => "continue"}))).to be_nil
        expect(numbers(verify_run(signed(1), signed(2), keys: {"on_repeat" => "stop"}))).to eq([1, 2])
      end
    end

    describe ".after_failure" do
      let(:repeated) { [{"attempt" => 1, "log" => "/logs/verify.1.check.log"}, {"attempt" => 2, "log" => "/logs/verify.2.check.log"}] }

      it "stops an explicit goto, with or without a backoff, that would have looped" do
        [{"goto" => "implement", "max" => 9}, {"goto" => "implement", "max" => 9, "backoff" => 30}].each do |on_fail|
          expect(described_class.after_failure(verify_run(signed(1), keys: {"on_fail" => on_fail}), failure)).to include(kind: :loop)
          expect(described_class.after_failure(verify_run(signed(1), signed(2), keys: {"on_fail" => on_fail}), failure)).to eq(kind: :stop, repeated: repeated)
        end
      end

      it "stops the implicit move to the step before" do
        expect(described_class.after_failure(verify_run(signed(1), signed(2)), failure)).to eq(kind: :stop, repeated: repeated)
      end

      it "stops a require: failure's retry of the step itself" do
        unmet = {"cause" => "require", "require" => "command", "code" => "require_command"}

        expect(described_class.after_failure(verify_run(signed(1), signed(2, "other")), unmet)).to include(kind: :loop, to: "verify")
        expect(described_class.after_failure(verify_run(signed(1), signed(2)), unmet)).to eq(kind: :stop, repeated: repeated)
      end

      it "says a stop repeats, keeping the limit it stopped at" do
        stopping = verify_run(signed(1), signed(2), keys: {"on_fail" => "stop"})
        looped_out = verify_run(signed(1), signed(2), keys: {"on_fail" => {"goto" => "implement", "max" => 1}}).merge("loops" => {"verify->implement" => 1})
        capped = verify_run(signed(1), signed(2), keys: {"max_attempts" => 2})

        expect(described_class.after_failure(stopping, failure)).to eq(kind: :stop, repeated: repeated)
        expect(described_class.after_failure(looped_out, failure)).to eq(kind: :stop, repeated: repeated)
        expect(described_class.after_failure(capped, failure)).to eq(kind: :stop, limit: :step, step: "verify", repeated: repeated)
      end

      it "says a code that always stops repeats only when it does" do
        dialog = {"cause" => "permission_wait", "code" => "permission_wait_timeout"}

        expect(described_class.after_failure(verify_run(*blanks(2)), dialog)).to eq(kind: :stop)
        expect(described_class.after_failure(verify_run(*blanks(3)), dialog)).to eq(kind: :stop, repeated: [{"attempt" => 1}, {"attempt" => 2}, {"attempt" => 3}])
      end

      it "loops on under on_repeat: continue" do
        expect(described_class.after_failure(verify_run(signed(1), signed(2), keys: {"on_repeat" => "continue"}), failure)).to include(kind: :loop, to: "implement")
      end
    end
  end

  describe ".after_failure with no on_fail (the implicit loop)" do
    let(:failure) { {"cause" => "check", "code" => "check_failed"} }

    def implicit_run(attempts: 1, loops: {}, first: false)
      steps = {"plan" => step("passed", {"n" => 1}), "implement" => step("failed", *Array.new(attempts) { |index| {"n" => index + 1} })}
      steps = {"implement" => step("failed", *Array.new(attempts) { |index| {"n" => index + 1} })} if first
      run_with(steps: steps, current: "implement").merge("loops" => loops)
    end

    it "loops back to the step before, with no wait" do
      expect(described_class.after_failure(implicit_run, failure)).to eq(kind: :loop, edge: "implement->plan", to: "plan", count: 1, wait: nil)
    end

    it "counts the edge's loops" do
      expect(described_class.after_failure(implicit_run(loops: {"implement->plan" => 1}), failure)).to include(kind: :loop, to: "plan", count: 2)
    end

    it "stops on the first step's failure" do
      expect(described_class.after_failure(implicit_run(first: true), failure)).to eq(kind: :stop)
    end

    it "stops once the run's attempts are spent" do
      expect(described_class.after_failure(implicit_run(attempts: 3), failure)).to eq(kind: :stop)
    end

    it "stops, naming the step and limit, when the step before has spent its own cap" do
      run = implicit_run
      run["definition"]["steps"][0]["max_attempts"] = 1

      expect(described_class.after_failure(run, failure)).to eq(kind: :stop, limit: :step, step: "plan")
    end

    it "stops, naming the failing step and limit, when it has spent its own cap: the loop would run it again" do
      run = implicit_run
      run["definition"]["steps"][1]["max_attempts"] = 1

      expect(described_class.after_failure(run, failure)).to eq(kind: :stop, limit: :step, step: "implement")
    end

    it "stops on an infrastructural failure: a guard, an unproven proof, a check that could not run, a step past its time" do
      expect(described_class.after_failure(implicit_run, {"cause" => "guard", "code" => "head_moved"})).to eq(kind: :stop)
      expect(described_class.after_failure(implicit_run, {"cause" => "require", "unproven" => true, "code" => "require_commits"})).to eq(kind: :stop)
      expect(described_class.after_failure(implicit_run, {"cause" => "check", "code" => "check_error"})).to eq(kind: :stop)
      expect(described_class.after_failure(implicit_run, {"cause" => "timeout", "code" => "step_timed_out"})).to eq(kind: :stop)
      expect(described_class.after_failure(implicit_run, {"cause" => "permission_wait", "code" => "permission_wait_timeout"})).to eq(kind: :stop)
    end

    it "retries an agent-reported failure and a check that timed out" do
      expect(described_class.after_failure(implicit_run, {"cause" => "reported", "code" => "reported"})).to include(kind: :loop)
      expect(described_class.after_failure(implicit_run, {"cause" => "check", "code" => "check_timed_out"})).to include(kind: :loop)
    end

    it "stops when the step says on_fail: stop" do
      run = implicit_run
      run["definition"]["steps"][1]["on_fail"] = "stop"

      expect(described_class.after_failure(run, failure)).to eq(kind: :stop)
    end

    context "when the step's own require proof fails" do
      let(:unmet) { {"cause" => "require", "require" => "commits", "code" => "require_commits"} }

      it "runs the step itself again on its first require failure" do
        expect(described_class.after_failure(implicit_run, unmet)).to eq(kind: :loop, edge: "implement->implement", to: "implement", count: 1, wait: nil)
      end

      it "retries the first step too, which has no step before" do
        expect(described_class.after_failure(implicit_run(first: true), unmet)).to include(kind: :loop, to: "implement")
      end

      it "goes back to the step before on a repeated require failure" do
        run = implicit_run(loops: {"implement->implement" => 1})

        expect(described_class.after_failure(run, unmet)).to eq(kind: :loop, edge: "implement->plan", to: "plan", count: 1, wait: nil)
      end

      it "stops on a repeated require failure of the first step" do
        expect(described_class.after_failure(implicit_run(first: true).merge("loops" => {"implement->implement" => 1}), unmet)).to eq(kind: :stop)
      end

      it "keeps the step's own cap and the run's attempts" do
        capped = implicit_run
        capped["definition"]["steps"][1]["max_attempts"] = 1

        expect(described_class.after_failure(capped, unmet)).to eq(kind: :stop, limit: :step, step: "implement")
        expect(described_class.after_failure(implicit_run(attempts: 3), unmet)).to eq(kind: :stop)
      end

      it "leaves every other failure going back one step, even after a self retry" do
        run = implicit_run(loops: {"implement->implement" => 1})

        expect(described_class.after_failure(implicit_run, failure)).to include(kind: :loop, to: "plan")
        expect(described_class.after_failure(run, failure)).to include(kind: :loop, to: "plan")
        expect(described_class.after_failure(implicit_run, {"cause" => "reported", "code" => "reported"})).to include(kind: :loop, to: "plan")
      end

      it "leaves an explicit on_fail as it is" do
        goto = implicit_run
        goto["definition"]["steps"][1]["on_fail"] = {"goto" => "plan", "max" => 2}
        stop = implicit_run
        stop["definition"]["steps"][1]["on_fail"] = "stop"

        expect(described_class.after_failure(goto, unmet)).to include(kind: :loop, edge: "implement->plan", to: "plan")
        expect(described_class.after_failure(stop, unmet)).to eq(kind: :stop)
      end
    end
  end

  describe "a fan_out group's failures and join" do
    let(:failure) { {"cause" => "check", "code" => "check_failed"} }
    let(:now) { Time.utc(2026, 10, 4, 12, 0, 0) }

    # plan, then the group checks (lint, test, docs), then report.
    def grouped(states = {}, current: "docs")
      definition = [{"id" => "plan"}, {"id" => "lint", "group" => "checks"}, {"id" => "test", "group" => "checks"},
        {"id" => "docs", "group" => "checks"}, {"id" => "report"}]
      steps = %w[plan lint test docs report].to_h { |id| [id, {"state" => states.fetch(id, "passed"), "attempts" => [{"n" => 1}]}] }
      {"id" => "wr_1", "state" => "running", "current" => current, "loops" => {}, "reason" => nil,
       "definition" => {"max_attempts" => 20, "steps" => definition}, "steps" => steps}
    end

    it "takes the failed step's own on_fail when it is named, not the cursor's" do
      run = grouped({"test" => "failed"}, current: "docs")
      run["definition"]["steps"][2]["on_fail"] = {"goto" => "lint", "max" => 2}
      run["definition"]["steps"][3]["on_fail"] = "stop"

      expect(described_class.after_failure(run, failure, step: "test")).to eq(kind: :loop, edge: "test->lint", to: "lint", count: 1, wait: nil)
      expect(described_class.after_failure(run, failure)).to eq(kind: :stop)
    end

    it "scopes the implicit move to the sibling before, stopping the group's first" do
      expect(described_class.after_failure(grouped, failure, step: "test")).to include(kind: :loop, to: "lint")
      expect(described_class.after_failure(grouped, failure, step: "lint")).to eq(kind: :stop)
    end

    it "skips a group's siblings for the step after it, and stops when no step before the group is in none" do
      expect(described_class.after_failure(grouped, failure, step: "report")).to include(kind: :loop, to: "plan", edge: "report->plan")
      run = grouped
      run["definition"]["steps"].shift
      expect(described_class.after_failure(run, failure, step: "report")).to eq(kind: :stop)
    end

    it "reads a group at rest only when no sibling works, owes, is held or waits out its move" do
      ids = %w[lint test docs]
      expect(described_class.group_at_rest?(grouped({"lint" => "failed"}), ids, now)).to be(true)
      expect(described_class.group_at_rest?(grouped({"test" => "running"}), ids, now)).to be(false)

      gated = grouped
      gated["steps"]["lint"]["gate"] = {"state" => "waiting"}
      expect(described_class.group_at_rest?(gated, ids, now)).to be(false)

      held = grouped
      held["steps"]["test"]["budget_hold"] = {}
      expect(described_class.group_at_rest?(held, ids, now)).to be(false)

      waiting = grouped({"docs" => "failed"})
      waiting["steps"]["docs"].merge!("pending_move" => {"to" => "lint", "until" => "2026-10-04T12:01:00Z"}, "reason" => {"code" => "retry_backoff"})
      expect(described_class.group_at_rest?(waiting, ids, now)).to be(false)
      expect(described_class.group_at_rest?(waiting, ids, now + 61)).to be(true)
      expect(described_class.join_due(waiting, now)).to be_nil
      expect(described_class.join_due(waiting, now + 61)).to eq("checks")
      expect(described_class.wakeable?(waiting.merge("state" => "waiting"), now + 61)).to eq(:join)
    end

    it "reads a skipped sibling at rest and not under way, unless the run is paused" do
      ids = %w[lint test docs]
      run = grouped({"lint" => "skipped"})
      run["steps"]["lint"] = {"state" => "skipped", "attempts" => [], "skip" => {"reason" => "input mode is quick"}}

      expect(described_class.sibling_at_rest?(run, "lint", now)).to be(true)
      expect(described_class.group_at_rest?(run, ids, now)).to be(true)
      expect(described_class.under_way?(run, "lint")).to be(false)
      expect(described_class.group_at_rest?(grouped({"lint" => "skipped", "test" => "running"}), ids, now)).to be(false)
      expect(described_class.sibling_at_rest?(run.merge("paused" => {"by" => "person"}), "lint", now)).to be(false)
    end

    it "classes every per-step slot as owed or not, so a new slot is owed until it is named otherwise" do
      expect(described_class::SIBLING_SLOTS_OWED + described_class::SIBLING_SLOTS_NOT_OWED).to match_array(Workspace::WorkflowRun::PER_STEP_KEYS)
      expect(described_class::SIBLING_SLOTS_OWED & described_class::SIBLING_SLOTS_NOT_OWED).to eq([])
      expect(described_class::SIBLING_SLOTS_OWED).to include("review_retry", "budget_hold", "timeout_hold", "backoff")
      expect(described_class::SIBLING_SLOTS_NOT_OWED).to include("sweep")
    end

    described_class::SIBLING_SLOTS_OWED.each do |key|
      it "reads a sibling holding #{key} as not at rest, while another sibling keeps the run running" do
        run = grouped({"lint" => "running", "test" => "failed"})
        run["steps"]["test"][key] = {"held" => true}

        expect(run["state"]).to eq("running")
        expect(described_class.sibling_at_rest?(run, "test", now)).to be(false)
        expect(described_class.group_at_rest?(run, %w[lint test docs], now)).to be(false)
      end
    end

    it "owes a failed sibling its run once its granted move was applied, while it has attempts left" do
      run = grouped({"docs" => "failed"})
      expect(described_class.relay_owed?(run, "docs")).to be(false)
      run["steps"]["docs"]["attempts"].last["move"] = {"to" => "lint", "count" => 1}
      expect(described_class.relay_owed?(run, "docs")).to be(true)
      run["steps"]["docs"]["pending_move"] = {"to" => "lint"}
      expect(described_class.relay_owed?(run, "docs")).to be(false)
      run["steps"]["docs"].delete("pending_move")
      run["steps"]["docs"]["attempts"].last["move"]["failed"] = "target_failed"
      expect(described_class.relay_owed?(run, "docs")).to be(false)
    end
  end

  describe ".after_failure with a step cap" do
    let(:failure) { {"cause" => "check", "code" => "check_failed"} }

    def two_steps(cap, made, extra: 0)
      run = run_with(steps: {"implement" => step("passed", *Array.new(made) { |index| {"n" => index + 1} }), "verify" => step("failed", {"n" => 1})}, current: "verify")
        .merge("loops" => {})
      run["definition"]["max_attempts"] = 20
      run["definition"]["steps"][0]["max_attempts"] = cap
      run["definition"]["steps"][1]["on_fail"] = {"goto" => "implement", "max" => 5}
      run["steps"]["implement"]["extra_attempts"] = extra
      run
    end

    it "loops into a target with attempts left" do
      expect(described_class.after_failure(two_steps(2, 1), failure)).to include(kind: :loop, to: "implement")
    end

    it "stops, naming the step and limit, when the target's cap is spent" do
      expect(described_class.after_failure(two_steps(2, 2), failure)).to eq(kind: :stop, limit: :step, step: "implement")
    end

    it "loops again once extra attempts cover it" do
      expect(described_class.after_failure(two_steps(2, 2, extra: 1), failure)).to include(kind: :loop)
    end

    it "ignores a target with no cap" do
      expect(described_class.after_failure(two_steps(nil, 4), failure)).to include(kind: :loop)
    end
  end

  describe ".gave_up?" do
    # A failed check's details carry what WorkflowEvaluation stores for one that ran: its exit code and `timed_out`.
    def failure(cause, **details)
      ran = (cause == "check") ? {"exit_code" => 1, "timed_out" => false, "code" => "check_failed"} : {}
      {"code" => "failed_check", "details" => {"cause" => cause}.merge(ran, details.transform_keys(&:to_s)).compact}
    end

    def ended(n = 1, outcome = "failed") = {"n" => n, "ended_at" => "2026-10-04T11:00:00Z", "outcome" => outcome}

    def stopped(reason = failure("check", code: "check_failed"), attempt: ended, step_state: "failed", **fields)
      run_with(steps: {"plan" => step(step_state, attempt), "build" => step("pending")}, reason: reason, state: "waiting", **fields)
        .transform_keys(&:to_s)
    end

    def group(siblings)
      run = run_with(steps: siblings).merge("state" => "waiting")
      run["definition"]["steps"].each { |each| each["group"] = "checks" }
      run
    end

    it "is true for a run stopped on a failed check, an unmet proof or a failure the agent reported" do
      expect(described_class.gave_up?(stopped)).to be(true)
      expect(described_class.gave_up?(stopped(failure("require", code: "require_commits")))).to be(true)
      expect(described_class.gave_up?(stopped(failure("reported", code: "flaky")))).to be(true)
      expect(described_class.gave_up?(Workspace::WorkflowRun.from_h(stopped))).to be(true)
    end

    it "is false for every other cause, one this version does not know included" do
      %w[guard timeout permission_wait something_new].each { |cause| expect(described_class.gave_up?(stopped(failure(cause)))).to be(false), cause }
      expect(described_class.gave_up?(stopped({"code" => "failed_check"}))).to be(false)
    end

    it "is false when the check gave no verdict: killed by a signal, timed out, or a program that could not run" do
      expect(described_class.gave_up?(stopped(failure("check", exit_code: nil)))).to be(false)
      expect(described_class.gave_up?(stopped(failure("check", exit_code: nil, timed_out: true, code: "check_timed_out")))).to be(false)
    end

    it "takes only exit codes 1 to 125 as a verdict, of a check and of a require: command or exec alike" do
      stops = {"check" => ->(code) { failure("check", exit_code: code) },
               "command" => ->(code) { failure("require", require: "command", code: "require_command", exit_code: code) },
               "exec" => ->(code) { failure("require", require: "exec", code: "require_exec", exit_code: code) }}
      stops.each do |kind, stop|
        [1, 125].each { |code| expect(described_class.gave_up?(stopped(stop.call(code)))).to be(true), "#{kind} #{code}" }
        [0, 126, 127, 128, 137, nil].each { |code| expect(described_class.gave_up?(stopped(stop.call(code)))).to be(false), "#{kind} #{code.inspect}" }
      end
    end

    it "takes a before: check's stop, which started no attempt, as given up only on an exit code that is a verdict" do
      before_stop = ->(**details) { {"code" => "failed_check", "details" => {"step" => "plan", "cause" => "before", "code" => "before_failed", "entry" => 1, "timed_out" => false}.merge(details.transform_keys(&:to_s))} }
      stop = ->(reason) { run_with(steps: {"plan" => step("failed"), "build" => step("pending")}, reason: reason, state: "waiting").transform_keys(&:to_s) }

      expect(described_class.gave_up?(stop.call(before_stop.call(exit_code: 1)))).to be(true)
      expect(described_class.gave_up?(stop.call(before_stop.call(exit_code: 127)))).to be(false)
      expect(described_class.gave_up?(stop.call(before_stop.call(exit_code: nil, timed_out: true)))).to be(false)
      expect(described_class.gave_up?(stop.call(before_stop.call(exit_code: nil, error: "no checker is available")))).to be(false)
    end

    it "is false when the check could not run or the proof could not be decided" do
      expect(described_class.gave_up?(stopped(failure("check", code: "check_error", exit_code: nil)))).to be(false)
      expect(described_class.gave_up?(stopped(failure("check", code: "check_failed", error: "no such file")))).to be(false)
      expect(described_class.gave_up?(stopped(failure("require", code: "require_commits", unproven: true)))).to be(false)
    end

    it "is false for a run that goes on, ended, or waits on another reason" do
      expect(described_class.gave_up?(stopped.merge("state" => "running"))).to be(false)
      expect(described_class.gave_up?(stopped.merge("state" => "failed"))).to be(false)
      expect(described_class.gave_up?(stopped(nil))).to be(false)
      expect(described_class.gave_up?(stopped(failure("check").merge("code" => "retry_backoff")))).to be(false)
    end

    it "is false for a paused or parked run, an open attempt, and a waiting gate" do
      expect(described_class.gave_up?(stopped.merge("paused" => {"by" => "person"}))).to be(false)
      expect(described_class.gave_up?(stopped.merge("parked" => {"id" => "p1"}))).to be(false)
      expect(described_class.gave_up?(stopped(attempt: {"n" => 1}))).to be(false)
      gated = stopped
      gated["steps"]["plan"]["gate"] = {"state" => "waiting"}
      expect(described_class.gave_up?(gated)).to be(false)
    end

    context "when the definition leaves the failure to a person" do
      def with_on_fail(on_fail, run = stopped(failure("reported", code: "note_changed")), id: "plan")
        run["definition"]["steps"].find { |each| each["id"] == id }["on_fail"] = on_fail
        run
      end

      it "is false for a step that says on_fail: stop, whatever the failure" do
        %w[check require reported].each { |cause| expect(described_class.gave_up?(with_on_fail("stop", stopped(failure(cause))))).to be(false), cause }
      end

      it "is false for a code or cause the goto excepts, and true for any other" do
        goto = {"goto" => "plan", "max" => 1}

        expect(described_class.gave_up?(with_on_fail(goto.merge("except" => ["note_changed"])))).to be(false)
        expect(described_class.gave_up?(with_on_fail(goto.merge("except" => ["reported"])))).to be(false)
        expect(described_class.gave_up?(with_on_fail(goto.merge("except" => ["no_note"])))).to be(true)
        expect(described_class.gave_up?(with_on_fail(goto))).to be(true)
      end

      it "is false for a code a stop route names, and true for a code another route or none names" do
        routed = ->(routes) { stopped(failure("reported", code: "note_changed")).tap { |run| run["definition"]["steps"].find { |each| each["id"] == "plan" }["on_fail_routes"] = routes } }

        expect(described_class.gave_up?(routed.call("note_changed" => "stop"))).to be(false)
        expect(described_class.gave_up?(routed.call("other" => "stop"))).to be(true)
        expect(described_class.gave_up?(routed.call("note_changed" => {"retry" => "step", "max" => 1}))).to be(true)
      end

      it "is false for a group with one sibling that says stop, or whose group's goto excepts its failure" do
        siblings = -> { group("lint" => step("failed", ended).merge("reason" => failure("check")), "test" => step("failed", ended).merge("reason" => failure("reported", code: "stale"))) }
        excepting = siblings.call
        excepting["definition"]["groups"] = {"checks" => {"on_fail" => {"goto" => "plan", "max" => 1, "except" => ["stale"]}, "steps" => %w[lint test]}}
        own = with_on_fail({"goto" => "lint", "max" => 1}, Marshal.load(Marshal.dump(excepting)), id: "test")

        expect(described_class.gave_up?(with_on_fail("stop", siblings.call, id: "test"))).to be(false)
        expect(described_class.gave_up?(excepting)).to be(false)
        expect(described_class.gave_up?(own)).to be(true)
      end
    end

    it "is true for a fan_out group whose every failed sibling has an allowed cause" do
      run = group("lint" => step("failed", ended).merge("reason" => failure("check")), "test" => step("passed", ended(1, "passed")),
        "docs" => step("failed", ended).merge("reason" => failure("reported")), "skip" => step("skipped"))

      expect(described_class.gave_up?(run)).to be(true)
    end

    context "with a fan_out sibling whose granted retry did not run" do
      def moved(error, **move)
        details = {to: "lint", error: error}.merge(move).transform_keys(&:to_s)
        group("lint" => step("failed", ended).merge("reason" => failure("check")), "test" => step("failed", ended).merge("reason" => failure("reported", move: details)))
      end

      it "is true when the run or the step to run again had no attempt left" do
        expect(described_class.gave_up?(moved("attempts_spent"))).to be(true)
        expect(described_class.gave_up?(moved("attempts_spent", to: "plan", group: "checks"))).to be(true)
      end

      it "is true when another sibling stopped the group" do
        expect(described_class.gave_up?(moved("sibling_stopped", to: "plan", group: "checks"))).to be(true)
      end

      it "is true when the sibling to run again had failed for good, and false for a step outside the group, whose own failure is not read" do
        expect(described_class.gave_up?(moved("target_failed"))).to be(true)
        expect(described_class.gave_up?(moved("target_failed", to: "plan", group: "checks"))).to be(false)
      end

      it "is false for any other error, so a retry that could not be started is still owed" do
        ["pane_not_found", "wrong_session", "not_delivered", "error", "group_move", nil].each do |error|
          expect(described_class.gave_up?(moved(error))).to be(false), error.inspect
        end
      end
    end

    it "is false for a group with one sibling stopped on a disallowed cause, at a gate, at work or still to start" do
      others = [step("failed", ended).merge("reason" => failure("guard")), step("failed", ended), step("running", {"n" => 1}), step("pending"),
        step("passed", ended(1, "passed")).merge("gate" => {"state" => "waiting"}), step("passed", ended(1, "passed")).merge("reason" => {"code" => "waiting_you"})]

      others.each do |other|
        run = group("lint" => step("failed", ended).merge("reason" => failure("check")), "test" => other)
        expect(described_class.gave_up?(run)).to be(false), other.inspect
      end
    end
  end

  describe "accepting a guard stop" do
    def guard_stop(guard, cause: "guard") = {"code" => "failed_check", "details" => {"cause" => cause, "guard" => guard}}

    def stopped(reason, step_state: "failed", state: "waiting", base_sha: "a" * 40)
      run_with(steps: {"plan" => step(step_state, {"n" => 1})}).merge("state" => state, "reason" => reason, "base_sha" => base_sha)
    end

    it "names the guard of each guard stop a person may accept, no_commit with no base_sha too" do
      described_class::ACCEPTABLE_GUARDS.each do |guard|
        expect(described_class.acceptable_guard(stopped(guard_stop(guard)))).to eq(guard)
      end
      expect(described_class.acceptable_guard(stopped(guard_stop("no_commit"), base_sha: nil))).to eq("no_commit")
      expect(described_class::ACCEPTABLE_GUARDS).to match_array(Workspace::WorkflowGuard::CODES + Workspace::WorkflowProtected::CODES)
      expect(described_class.guard_acceptable?(Workspace::WorkflowRun.from_h(stopped(guard_stop("head_moved"))))).to be true
    end

    it "takes no other stop, a warning-only guard, a run not waiting or a step not failed" do
      expect(described_class.acceptable_guard(stopped({"code" => "failed_check", "details" => {"cause" => "check", "code" => "check_failed"}}))).to be_nil
      expect(described_class.acceptable_guard(stopped(guard_stop("config_changed")))).to be_nil
      expect(described_class.acceptable_guard(stopped({"code" => "waiting_you", "details" => {"cause" => "guard", "guard" => "head_moved"}}))).to be_nil
      expect(described_class.acceptable_guard(stopped(guard_stop("head_moved"), state: "running"))).to be_nil
      expect(described_class.acceptable_guard(stopped(guard_stop("head_moved"), step_state: "running"))).to be_nil
      expect(described_class.acceptable_guard(stopped(nil))).to be_nil
      expect(described_class.acceptable_guard(stopped({"code" => "failed_check", "details" => "garbled"}))).to be_nil
      expect(described_class.guard_acceptable?(stopped(nil))).to be false
    end

    it "words the line the next attempt reads before the note" do
      expect(described_class.guard_accepted_line("head_moved", "plan", "0123456789abcdef")).to eq("A person accepted the `head_moved` stop on `plan`; the guard now measures from HEAD `0123456789ab`.")
      expect(described_class.guard_accepted_line("no_commit", "plan", nil)).to eq("A person accepted the `no_commit` stop on `plan`; the checkout has no commit, so the guard has no HEAD to measure from.")
    end
  end

  describe "failure words and codes" do
    it "takes an agent's code, else the engine's" do
      expect(described_class.code_for("reported", "oops")).to eq("code" => "oops", "code_source" => "agent")
      expect(described_class.code_for("reported", nil)).to eq("code" => "reported", "code_source" => "engine")
    end

    it "builds a require failure without its nil fields" do
      failure = described_class.require_failure({"proof" => "commits", "detail" => "none", "code" => "require_commits"})
      expect(failure).to eq("cause" => "require", "require" => "commits", "detail" => "none", "code" => "require_commits", "code_source" => "engine")
    end

    it "words each cause" do
      expect(described_class.failure_text({"cause" => "timeout", "timeout" => 60, "elapsed" => 61})).to eq("the step ran past its 60 second time limit (61 seconds in)")
      expect(described_class.failure_text({"cause" => "guard", "guard" => "head_moved", "base_sha" => "a" * 40, "head" => "b" * 40})).to eq("HEAD moved from #{"a" * 12} to #{"b" * 12} since the run started")
      expect(described_class.failure_text({"cause" => "reported", "summary" => "no"})).to eq("its agent reported failure: no")
      expect(described_class.failure_text({"cause" => "permission_wait", "pane" => "%5", "waited" => 3700})).to eq("its pane %5 waited at a permission dialog nobody answered for 3700 seconds")
      expect(described_class.failure_text({"cause" => "permission_wait", "pane" => "%5", "screen" => true})).to eq("its pane %5 waited at a waiting screen nobody answered")
      expect(described_class.failure_text({"exit_code" => 2, "log" => "l"})).to eq("its check exited 2 (log: l)")
    end

    it "words a before: check's failure by its entry and program, never as the step's check" do
      failed = {"cause" => "before", "code" => "before_failed", "entry" => 2, "program" => "bin/ready", "timed_out" => false, "log" => "l"}

      expect(described_class.failure_text(failed.merge("exit_code" => 4))).to eq("its before check 2 (bin/ready) exited 4 (log: l)")
      expect(described_class.failure_text(failed.merge("timed_out" => true))).to eq("its before check 2 (bin/ready) ran past its time limit (log: l)")
      expect(described_class.failure_text(failed.merge("error" => "no checker is available"))).to eq("its before check 2 (bin/ready) could not be run (no checker is available)")
    end

    it "words a protected_changed failure with each file's owner step, with no base or head" do
      failure = {"cause" => "guard", "guard" => "protected_changed", "paths" => ["acceptance.md", "spec/a_spec.rb"],
                 "protected" => [{"path" => "acceptance.md", "step" => "goals", "kind" => "artifact"}, {"path" => "spec/a_spec.rb", "step" => "tests_first", "kind" => "committed"}]}

      expect(described_class.failure_text(failure)).to eq("files earlier steps protect changed (acceptance.md of goals, spec/a_spec.rb of tests_first)")
    end
  end

  describe "a protected_changed stop" do
    def stopped(details)
      {"id" => "wr_1", "state" => "waiting", "current" => "implement", "base_sha" => nil,
       "reason" => {"code" => "failed_check", "details" => {"cause" => "guard", "guard" => "protected_changed"}.merge(details)},
       "steps" => {"implement" => {"state" => "failed", "attempts" => [{"n" => 1}]}}}
    end

    it "is recoverable with no base commit" do
      expect(described_class.guard_unrecoverable?(stopped("paths" => ["acceptance.md"]))).to be(false)
    end

    it "says to put the files back, or to pass their owner again" do
      run = stopped("paths" => ["acceptance.md"], "protected" => [{"path" => "acceptance.md", "step" => "goals", "kind" => "artifact"}])

      expect(described_class.guard_recovery(run)).to eq("Put acceptance.md back as goals left it, then resume (or run `workflow resume wr_1 --from goals` to pass goals again).")
    end

    it "says to put the files back when the owners are not recorded" do
      expect(described_class.guard_recovery(stopped("paths" => ["a.md", "b.md"]))).to eq("Put a.md, b.md back as the steps that protect them left them, then resume.")
    end
  end

  describe "the round predicates" do
    def reviewing(round = {})
      {"id" => "wr_1", "state" => "running", "current" => "plan", "reason" => nil,
       "steps" => {"plan" => {"state" => "reviewing", "attempts" => [{"n" => 2}],
                              "review" => {"round" => 3, "delivery" => "delivering"}.merge(round)}}}
    end

    let(:delivery) { {"step" => "plan", "attempt" => 2, "round" => 3} }
    let(:recompute) { delivery.merge("try" => 1) }

    it "wants a delivery of the round the run waits on, and a recompute whose try is the round's mark" do
      expect(described_class.round_delivery_wanted?(reviewing, delivery)).to be(true)
      expect(described_class.round_recompute_wanted?(reviewing("delivery" => nil, "recompute" => {"try" => 1}), recompute)).to be(true)
    end

    it "wants neither once the run stopped, parked, ended or moved to another step, attempt or round" do
      judged = reviewing("recompute" => {"try" => 1})
      [[reviewing.merge("reason" => {"code" => "review_incomplete"}), judged.merge("reason" => {"code" => "review_incomplete"}), {}],
        [reviewing.merge("parked" => {"pane" => "%1"}), judged.merge("parked" => {"pane" => "%1"}), {}],
        [reviewing.merge("state" => "cancelled"), judged.merge("state" => "cancelled"), {}],
        [reviewing.merge("current" => "verify"), judged.merge("current" => "verify"), {}],
        [reviewing, judged, {"attempt" => 1}],
        [reviewing, judged, {"round" => 2}]].each do |for_delivery, for_recompute, change|
        expect(described_class.round_delivery_wanted?(for_delivery, delivery.merge(change))).to be(false)
        expect(described_class.round_recompute_wanted?(for_recompute, recompute.merge(change))).to be(false)
      end
    end

    it "wants no delivery of a round no longer delivering or being judged, and no recompute of another try or of none" do
      expect(described_class.round_delivery_wanted?(reviewing("delivery" => "failed"), delivery)).to be(false)
      expect(described_class.round_delivery_wanted?(reviewing("recompute" => {"try" => 1}), delivery)).to be(false)
      expect(described_class.round_recompute_wanted?(reviewing("recompute" => {"try" => 2}), recompute)).to be(false)
      expect(described_class.round_recompute_wanted?(reviewing, recompute.merge("try" => nil))).to be(false)
      expect(described_class.round_recompute_wanted?(reviewing, delivery)).to be(false)
    end
  end

  describe ".rejected_revision" do
    def run_with(*attempts) = {"steps" => {"plan" => {"attempts" => attempts}}}

    it "answers the revision of the step's last decided round when it rejected the step" do
      run = run_with({"n" => 1, "review_outcome" => {"round" => 1, "passed" => false, "revision" => "rev1"}}, {"n" => 2})

      expect(described_class.rejected_revision(run, "plan")).to eq("revision" => "rev1", "round" => 1, "attempt" => 1)
    end

    it "answers nil when the last decided round passed, none was decided, or the outcome has no revision (stored before it was kept)" do
      passed = run_with({"n" => 1, "review_outcome" => {"round" => 1, "passed" => false, "revision" => "rev1"}},
        {"n" => 2, "review_outcome" => {"round" => 2, "passed" => true, "revision" => "rev2"}}, {"n" => 3})

      expect(described_class.rejected_revision(passed, "plan")).to be_nil
      expect(described_class.rejected_revision(run_with({"n" => 1}), "plan")).to be_nil
      expect(described_class.rejected_revision(run_with({"n" => 1, "review_outcome" => {"round" => 1, "passed" => false}}, {"n" => 2}), "plan")).to be_nil
      expect(described_class.rejected_revision({"steps" => {}}, "plan")).to be_nil
    end
  end

  describe ".round_may_have_typed?" do
    it "is true only for a delivery that got as far as typing and then lapsed, failed after typing, or failed without proof nothing went out" do
      typed = {"kick_at" => "2026-11-10T11:00:00.000Z"}

      expect(described_class.round_may_have_typed?(typed, :unknown)).to be(true)
      expect(described_class.round_may_have_typed?(typed.merge("failure" => {"code" => "unreadable_reply"}), :failed)).to be(true)
      expect(described_class.round_may_have_typed?(typed.merge("failure" => {"code" => "error", "typed" => true}), :failed)).to be(true)
      expect(described_class.round_may_have_typed?(typed.merge("failure" => {"code" => "pane_busy"}), :failed)).to be(false)
      expect(described_class.round_may_have_typed?(typed.merge("failure" => {"code" => "not_delivered"}), :failed)).to be(false)
      expect(described_class.round_may_have_typed?({"failure" => {"code" => "connection_failed"}}, :failed)).to be(false)
      expect(described_class.round_may_have_typed?(nil, :unknown)).to be(false)
    end
  end

  it "leaves a round whose end is being judged to .lost_round?, never a delivery again" do
    run = {"current" => "plan", "definition" => {"redeliver" => 2},
           "steps" => {"plan" => {"state" => "reviewing", "review" => {"round" => 1, "delivery" => "failed", "failure" => {"code" => "x", "at" => "2026-11-10T10:00:00Z"},
                                                                       "recompute" => {"started_at" => "2026-11-10T11:59:00Z", "try" => 1}}}}}

    expect(described_class.round_redelivery(run, Time.utc(2026, 11, 10, 12))).to be_nil
  end

  it "lists review_no_change among the review stops" do
    expect(described_class::REVIEW_STOPS).to include("review_no_change")
  end

  describe "a round's time limit" do
    def reviewed(review)
      {"current" => "plan", "definition" => {"steps" => [{"id" => "plan", "review" => review}.compact]}}
    end

    let(:round) { {"round" => 1, "started_at" => "2026-10-04T11:30:00.000Z", "kick_at" => "2026-10-04T11:45:00.000Z"} }

    it "reads the step's review.timeout, the default for a stored review without one" do
      expect(described_class.review_timeout(reviewed({"from" => ["a"], "timeout" => 600}))).to eq(600)
      expect(described_class.review_timeout(reviewed({"from" => ["a"]}))).to eq(Workspace::WorkflowReviewSpec::DEFAULT_TIMEOUT)
      expect(described_class.review_timeout(reviewed(nil))).to eq(Workspace::WorkflowReviewSpec::DEFAULT_TIMEOUT)
    end

    it "measures every reading from the round's start, never from when its line went out" do
      run = reviewed({"from" => ["a"], "timeout" => 1799})

      expect(described_class.round_elapsed(run, round, now)).to eq(1800)
      expect(described_class.round_timed_out?(run, round, now)).to be(true)
      expect(described_class.typed_review_timed_out?(run, round, now)).to be(true)
      expect(described_class.round_timed_out?(reviewed({"from" => ["a"], "timeout" => 1800}), round, now)).to be(false)
      expect(described_class.typed_review_timed_out?(reviewed({"from" => ["a"], "timeout" => 1800}), round, now)).to be(false)
    end

    it "says a typed round's press was missed only past twice its review timeout, from the round's start" do
      expect(described_class.typed_press_missed?(reviewed({"from" => ["a"], "timeout" => 900}), round, now)).to be(false)
      expect(described_class.typed_press_missed?(reviewed({"from" => ["a"], "timeout" => 899}), round, now)).to be(true)
      expect(described_class.typed_press_missed?(reviewed({"from" => ["a"], "timeout" => 60}), round.merge("started_at" => nil), now)).to be(true)
    end

    it "takes a start that can't be read as not timed out for the sweep and status, and as timed out for a typed round's wait" do
      run = reviewed({"from" => ["a"], "timeout" => 60})
      bad = round.merge("started_at" => "not a time")

      expect(described_class.round_elapsed(run, bad, now)).to be_nil
      expect(described_class.round_elapsed(run, nil, now)).to be_nil
      expect(described_class.round_timed_out?(run, bad, now)).to be(false)
      expect(described_class.typed_review_timed_out?(run, bad, now)).to be(true)
    end

    it "leaves out the spans the run was paused on the step, an open one running to now, and no other reason's" do
      run = reviewed({"from" => ["a"], "timeout" => 1200}).merge(
        "steps" => {"plan" => {"attempts" => [{"n" => 1, "reasons" => [{"code" => "paused", "since" => "2026-10-04T11:35:00Z", "until" => "2026-10-04T11:40:00Z"},
          {"code" => "failed_check", "since" => "2026-10-04T11:41:00Z", "until" => "2026-10-04T11:44:00Z"}]}]}},
        "reasons" => [{"code" => "paused", "since" => "2026-10-04T11:45:00Z", "until" => "2026-10-04T11:50:00Z", "step" => "plan"},
          {"code" => "paused", "since" => "2026-10-04T11:30:00Z", "until" => "2026-10-04T11:59:00Z", "step" => "other"}]
      )

      expect(described_class.round_elapsed(run, round, now)).to eq(1800 - 600)
      expect(described_class.round_timed_out?(run, round, now)).to be(false)

      open = run.merge("paused" => {"since" => "2026-10-04T11:55:00Z", "by" => "person"})
      expect(described_class.round_elapsed(open, round, now)).to eq(1800 - 600 - 300)
      expect(described_class.round_elapsed(open, round, now + 3600)).to eq(1800 - 600 - 300)
    end

    it "measures a step's attempt from its start less the pause spans, nil for a start that can't be read" do
      attempt = {"n" => 1, "started_at" => "2026-10-04T11:30:00Z", "reasons" => [{"code" => "paused", "since" => "2026-10-04T11:40:00Z", "until" => "2026-10-04T11:50:00Z"}]}
      run = {"current" => "plan", "steps" => {"plan" => {"attempts" => [attempt]}}}

      expect(described_class.step_elapsed(run, attempt, now)).to eq(1200)
      expect(described_class.step_elapsed(run, attempt.merge("started_at" => "bad"), now)).to be_nil
      expect(described_class.step_elapsed(run, nil, now)).to be_nil
    end

    it "lists a step's paused entries, its attempts' and the run's for it, plus the pause under way on the current step" do
      run = {"current" => "plan", "paused" => {"since" => "2026-10-04T11:55:00Z"},
             "steps" => {"plan" => {"attempts" => [{"reasons" => [{"code" => "paused", "since" => "a"}, {"code" => "parked", "since" => "b"}]}]}},
             "reasons" => [{"code" => "paused", "since" => "c", "step" => "plan"}, {"code" => "paused", "since" => "d", "step" => "build"}]}

      expect(described_class.pause_spans(run, "plan").map { |entry| entry["since"] }).to eq(["a", "c", "2026-10-04T11:55:00Z"])
      expect(described_class.pause_spans(run, "build").map { |entry| entry["since"] }).to eq(["d"])
    end
  end

  describe "a round's sweep marks" do
    it "keeps them on the round, apart from the attempt's own" do
      expect(described_class.round_sweep_marks({"sweep" => {"interrupt" => {"state" => "sent"}}})).to eq("interrupt" => {"state" => "sent"})
      expect(described_class.round_sweep_marks({"sweep" => "junk"})).to eq({})
      expect(described_class.round_sweep_marks(nil)).to eq({})
    end

    it "names the cause the round was interrupted for, a pending press too, the round's own first" do
      mark = ->(state) { {"state" => state, "at" => "2026-10-04T11:59:30Z"} }

      expect(described_class.round_interrupted({"sweep" => {"run_interrupt" => mark.call("sent"), "interrupt" => mark.call("pending")}}, now)).to eq("review_timed_out")
      expect(described_class.round_interrupted({"sweep" => {"run_interrupt" => mark.call("sent")}}, now)).to eq("run_timed_out")
      expect(described_class.round_interrupted({"sweep" => {"stalled" => {"review_timed_out" => "x"}}}, now)).to be_nil
      expect(described_class.round_interrupted({}, now)).to be_nil
      expect(described_class.round_interrupted({"sweep" => {"stalled" => {"permission_wait" => "x"}}}, now)).to eq("permission_wait")
    end

    it "no longer counts a pending press older than the claim's hold, left by a sweep that died before it pressed" do
      stale = {"state" => "pending", "at" => (now - described_class::INTERRUPT_CLAIM_SECONDS).utc.iso8601}
      fresh = stale.merge("at" => (now - described_class::INTERRUPT_CLAIM_SECONDS + 1).utc.iso8601)

      expect(described_class.round_interrupted({"sweep" => {"interrupt" => stale}}, now)).to be_nil
      expect(described_class.round_interrupted({"sweep" => {"interrupt" => fresh}}, now)).to eq("review_timed_out")
      expect(described_class.round_interrupted({"sweep" => {"interrupt" => {"state" => "pending", "at" => "junk"}}}, now)).to be_nil
      expect(described_class::INTERRUPT_CLAIM_SECONDS).to eq(Workspace::WorkflowRecovery::INTERRUPT_CLAIM_SECONDS)
    end
  end

  describe ".restart_refusal" do
    let(:open_attempt) { {"n" => 1, "started_at" => now.iso8601(3)} }
    let(:run) { run_with(:steps => {"plan" => step("running", open_attempt)}, "id" => "r1") }

    def refusal(run, bound, at: now)
      described_class.restart_refusal(run, run["steps"][run["current"]], at, bound)
    end

    it "refuses a step that is not running, naming a plain resume" do
      stopped = run_with(:steps => {"plan" => step("failed", open_attempt)}, "id" => "r1")
      error = refusal(stopped, "idle")
      expect(error.code).to eq("no_open_attempt")
      expect(error.details).to include("state" => "failed", "step" => "plan")
      expect(error.message).to include("workspace workflow resume r1", "Nothing was changed.")
    end

    it "refuses a running step with no attempt or an ended one" do
      none = run_with(:steps => {"plan" => step("running")}, "id" => "r1")
      ended = run_with(:steps => {"plan" => step("running", open_attempt.merge("ended_at" => now.iso8601))}, "id" => "r1")
      expect(refusal(none, "idle").code).to eq("no_open_attempt")
      expect(refusal(ended, "idle").code).to eq("no_open_attempt")
    end

    it "refuses while the line is being typed, whatever the pane" do
      typing = run_with(:steps => {"plan" => step("running", open_attempt.merge("delivery" => "delivering"))}, "id" => "r1")
      error = refusal(typing, "idle")
      expect(error.code).to eq("step_still_working")
      expect(error.details["reason"]).to eq("delivering")
    end

    %w[gone shell failed idle].each do |bound|
      it "allows a restart when the bound pane is #{bound}" do
        expect(refusal(run, bound)).to be_nil
      end
    end

    it "allows an unknown pane when an agent_gone or pane_gone stall is open" do
      %w[agent_gone pane_gone].each do |cause|
        stalled = run_with(:steps => {"plan" => step("running", open_attempt.merge("stalls" => [{"cause" => cause, "since" => now.iso8601}]))}, "id" => "r1")
        expect(refusal(stalled, "unknown")).to be_nil
      end
    end

    it "refuses an unknown pane with no stall, a closed stall or a turn_failed stall" do
      closed = run_with(:steps => {"plan" => step("running", open_attempt.merge("stalls" => [{"cause" => "agent_gone", "until" => now.iso8601}]))}, "id" => "r1")
      failed = run_with(:steps => {"plan" => step("running", open_attempt.merge("stalls" => [{"cause" => "turn_failed"}]))}, "id" => "r1")
      [run, closed, failed].each do |candidate|
        error = refusal(candidate, "unknown")
        expect(error.code).to eq("step_still_working")
        expect(error.details["reason"]).to eq("unknown")
        expect(error.message).to include("Nothing was changed.")
      end
    end

    it "refuses a busy pane even with an open stall" do
      stalled = run_with(:steps => {"plan" => step("running", open_attempt.merge("stalls" => [{"cause" => "agent_gone"}]))}, "id" => "r1")
      [run, stalled].each do |candidate|
        error = refusal(candidate, "busy")
        expect(error.code).to eq("step_still_working")
        expect(error.details["reason"]).to eq("working")
      end
    end
  end
  describe ".infra_retry" do
    let(:scheduled) { now }
    let(:window) { described_class::INFRA_RETRY_CLAIM_WINDOW }

    def stalled_run(mark, cause: "agent_gone", stall: {}, step_state: "running", **fields)
      sweep = {"step" => "build", "attempt" => 1, "stalled" => {cause => scheduled.iso8601}}.merge(stall)
      sweep["infra_retry"] = mark if mark
      run_with(steps: {"build" => step(step_state, {"n" => 1, "started_at" => (scheduled - 600).iso8601})}, **fields.merge("sweep" => sweep))
    end

    def mark(n: 1, **fields)
      due = scheduled + described_class::REDELIVER_BACKOFF[n - 1]
      {"cause" => "agent_gone", "n" => n, "max" => 2, "scheduled_at" => scheduled.iso8601, "due" => due.iso8601}.merge(fields.transform_keys(&:to_s))
    end

    it "waits before the first retry is due and is due 60s after it was scheduled" do
      run = stalled_run(mark)
      expect(described_class.infra_retry(run, scheduled + 59)).to include(state: :waiting, wait: 1, n: 1, max: 2, cause: "agent_gone")
      expect(described_class.infra_retry(run, scheduled + 60)).to include(state: :due, wait: 0, due: (scheduled + 60).iso8601)
      expect(described_class.wakeable?(run, scheduled + 59)).to be_nil
      expect(described_class.wakeable?(run, scheduled + 60)).to eq(:infra_retry)
    end

    it "waits 300s for the second retry" do
      run = stalled_run(mark(n: 2))
      expect(described_class.infra_retry(run, scheduled + 299)).to include(state: :waiting)
      expect(described_class.wakeable?(run, scheduled + 300)).to eq(:infra_retry)
    end

    it "takes the due time from scheduled_at when the stored one cannot be read" do
      run = stalled_run(mark(n: 2, due: "garbled"))
      expect(described_class.infra_retry(run, scheduled + 299)).to include(state: :waiting, due: (scheduled + 300).iso8601)
    end

    it "does not wake while a claim is younger than the window and wakes once it is older" do
      claimed = mark(claimed_at: (scheduled + 60).iso8601, claimed_by: {"pid" => 41, "started" => "x"})
      run = stalled_run(claimed)
      expect(described_class.infra_retry(run, scheduled + 60 + window - 1)).to include(state: :claimed, claimed_by: {"pid" => 41, "started" => "x"})
      expect(described_class.wakeable?(run, scheduled + 60 + window - 1)).to be_nil
      expect(described_class.infra_retry(run, scheduled + 60 + window)).to include(state: :stale_claim)
      expect(described_class.wakeable?(run, scheduled + 60 + window)).to eq(:infra_retry)
    end

    it "does not wake after the retries gave up" do
      run = stalled_run(mark(given_up: {"at" => scheduled.iso8601, "reason" => "retries_spent"}))
      expect(described_class.infra_retry(run, scheduled + 600)).to include(state: :exhausted, reason: "retries_spent")
      expect(described_class.wakeable?(run, scheduled + 600)).to be_nil
    end

    it "does not wake when the step is not running" do
      expect(described_class.wakeable?(stalled_run(mark, step_state: "checking"), scheduled + 60)).not_to eq(:infra_retry)
    end

    it "does not wake a paused or parked run" do
      expect(described_class.wakeable?(stalled_run(mark, "paused" => {"since" => scheduled.iso8601}), scheduled + 60)).to be_nil
      expect(described_class.wakeable?(stalled_run(mark, "parked" => {"expires_at" => (scheduled + 3600).iso8601}), scheduled + 60)).to eq(:parked)
    end

    it "ranks after a due backoff" do
      run = stalled_run(mark, "state" => "waiting", "backoff" => {"until" => scheduled.iso8601, "to" => "build"})
      expect(described_class.wakeable?(run, scheduled + 60)).to eq(:backoff)
    end

    it "reads nil for a run without the mark or the counts" do
      run = stalled_run(nil)
      expect(described_class.infra_retry(run, scheduled + 600)).to be_nil
      expect(described_class.wakeable?(run, scheduled + 600)).to be_nil
      expect(described_class.infra_retries(run, "build")).to eq(0)
      expect(described_class.infra_retries(run.merge("infra_retries" => {"build" => 2}), "build")).to eq(2)
    end

    it "waits 60s, then 300s, then 900s for every retry past the third, and 60s for an n below 1" do
      expect([1, 2, 3, 4, 9].map { |n| described_class.infra_retry_wait(n) }).to eq([60, 300, 900, 900, 900])
      expect(described_class.infra_retry_wait(0)).to eq(60)
    end

    it "reads nil for a mark left on an earlier attempt" do
      run = stalled_run(mark)
      run["sweep"]["attempt"] = 0
      expect(described_class.infra_retry(run, scheduled + 60)).to be_nil
    end

    it "is ended when the mark has ended" do
      run = stalled_run(mark(ended: {"at" => scheduled.iso8601, "reason" => "daemon_respawned"}))
      expect(described_class.infra_retry(run, scheduled + 60)).to include(state: :ended)
      expect(described_class.wakeable?(run, scheduled + 60)).to be_nil
    end

    it "is ended when its stall was recovered though the mark has no ended" do
      run = stalled_run(mark, stall: {"recovered" => {"agent_gone" => (scheduled + 30).iso8601}})
      expect(described_class.infra_retry(run, scheduled + 60)).to include(state: :ended)
      expect(described_class.wakeable?(run, scheduled + 60)).to be_nil
    end

    it "is ended when its stalls entry has an until though the mark has no ended" do
      run = stalled_run(mark, stall: {"stalled" => {}})
      run["steps"]["build"]["attempts"].last["stalls"] = [{"cause" => "agent_gone", "since" => scheduled.iso8601, "until" => (scheduled + 30).iso8601}]
      expect(described_class.infra_retry(run, scheduled + 60)).to include(state: :ended)
      expect(described_class.wakeable?(run, scheduled + 60)).to be_nil
    end

    it "is due while its stalls entry is still open" do
      run = stalled_run(mark, stall: {"stalled" => {}})
      run["steps"]["build"]["attempts"].last["stalls"] = [{"cause" => "agent_gone", "since" => scheduled.iso8601}]
      expect(described_class.infra_retry(run, scheduled + 60)).to include(state: :due)
    end

    it "is ended, not exhausted, when a given-up mark's stall closed" do
      run = stalled_run(mark(given_up: {"reason" => "retries_spent"}), stall: {"recovered" => {"agent_gone" => scheduled.iso8601}})
      expect(described_class.infra_retry(run, scheduled + 60)).to include(state: :ended)
    end

    it "reads the release count, nil when the mark has none" do
      expect(described_class.infra_retry(stalled_run(mark), scheduled + 60)).to include(released: nil)
      expect(described_class.infra_retry(stalled_run(mark(released: 1)), scheduled + 60)).to include(released: 1, state: :due)
    end
  end
end
