require "spec_helper"

RSpec.describe Workspace::WorkflowTurnStuck do
  let(:early) { "2026-12-04T12:00:00.000Z" }
  let(:mark) { "2026-12-04T12:30:00.000Z" }
  let(:later) { "2026-12-04T12:30:00.001Z" }
  let(:record) { {"since" => mark, "last_event_at" => early, "step" => "build", "attempt" => 1} }

  describe ".state" do
    it "is :hung for a marked row, with a record or none" do
      row = {"turn_stuck" => true, "turn_stuck_since" => mark, "unstuck_at" => nil}

      expect(described_class.state(nil, row)).to eq(:hung)
      expect(described_class.state(record, row)).to eq(:hung)
      expect(described_class.state(record, row.merge("unstuck_at" => later))).to eq(:hung)
    end

    it "is :cleared for a record with later proof in an unmarked row" do
      expect(described_class.state(record, {"turn_stuck" => false, "unstuck_at" => later})).to eq(:cleared)
    end

    it "is :standing for a record with no row, or a row with no proof later than it" do
      [nil, {"turn_stuck" => false, "unstuck_at" => nil}, {"unstuck_at" => "soon"}, {"unstuck_at" => mark}, {"unstuck_at" => early}].each do |row|
        expect(described_class.state(record, row)).to eq(:standing), row.inspect
      end
    end

    it "is :standing for a record whose since can't be read" do
      [nil, "then", 5].each { |since| expect(described_class.state(record.merge("since" => since), {"unstuck_at" => later})).to eq(:standing) }
    end

    it "is nil with no record and no mark" do
      expect(described_class.state(nil, nil)).to be_nil
      expect(described_class.state(nil, {"turn_stuck" => false, "unstuck_at" => later})).to be_nil
    end
  end

  describe ".hung?" do
    it "is true while the hang is marked or stands, and false once cleared or with none" do
      expect(described_class.hung?(nil, {"turn_stuck" => true})).to be(true)
      expect(described_class.hung?(record, nil)).to be(true)
      expect(described_class.hung?(record, {"unstuck_at" => later})).to be(false)
      expect(described_class.hung?(nil, {"turn_stuck" => false})).to be(false)
    end
  end

  describe ".stall_open?" do
    it "is true only for a pane stalled and not recovered" do
      marks = {"stuck_panes" => {"%5" => {"stalled" => mark}, "%6" => {"stalled" => mark, "recovered" => later}}}

      expect(%w[%5 %6 %7].map { |pane| described_class.stall_open?(marks, pane) }).to eq([true, false, false])
      expect(described_class.stall_open?({}, "%5")).to be(false)
    end
  end

  describe ".since" do
    let(:row) { {"turn_stuck" => true, "turn_stuck_since" => "2026-12-04T14:00:00.000Z", "unstuck_at" => nil} }

    it "is the record's own time while that hang goes on" do
      expect(described_class.since(record, row)).to eq(mark)
      expect(described_class.since(record, nil)).to eq(mark)
    end

    it "is the row's mark with no record, or one that ended before the mark" do
      expect(described_class.since(nil, row)).to eq("2026-12-04T14:00:00.000Z")
      expect(described_class.since(record, row.merge("unstuck_at" => later))).to eq("2026-12-04T14:00:00.000Z")
    end
  end

  describe ".record" do
    it "is the run's entry for the pane, and nil for another pane, no pane or a value that is no Hash" do
      expect(described_class.record({"hung_panes" => {"%5" => record}}, "%5")).to eq(record)
      expect(described_class.record({"hung_panes" => {"%5" => record}}, "%6")).to be_nil
      expect(described_class.record({"hung_panes" => {"%5" => record}}, nil)).to be_nil
      expect(described_class.record({"hung_panes" => {"%5" => "x"}}, "%5")).to be_nil
      expect(described_class.record({"hung_panes" => []}, "%5")).to be_nil
      expect(described_class.record({}, "%5")).to be_nil
    end
  end

  describe ".waiting_pane" do
    def run(state: "waiting", step: {}, **rest)
      {"id" => "wr_1", "state" => state, "current" => "build", "pane" => "%5",
       "steps" => {"build" => {"state" => "waiting", "attempts" => [{"n" => 1}]}.merge(step)}}.merge(rest.transform_keys(&:to_s))
    end

    def dispatch_reason(error, pane: "%5")
      {"code" => "waiting_you", "details" => {"kind" => "dispatch", "error" => error, "pane" => pane}.compact}
    end

    it "is the parked pane of a parked resume, or the step's own when the park names none" do
      expect(described_class.waiting_pane(run(parked: {"pane" => "%9"}))).to eq("%9")
      expect(described_class.waiting_pane(run(parked: {"pane" => nil}, step: {"state" => "running"}))).to eq("%5")
    end

    it "is the bound pane of a running step with no stored reason" do
      expect(described_class.waiting_pane(run(state: "running", step: {"state" => "running"}))).to eq("%5")
    end

    %w[turn_ended_background turn_ended_incomplete].each do |code|
      it "is the bound pane of a running step held on #{code}, whose agent may be in another turn" do
        expect(described_class.waiting_pane(run(step: {"state" => "running"}, reason: {"code" => code, "details" => {}}))).to eq("%5")
      end

      it "is nil for a step that no longer runs and a paused run, held on #{code}" do
        reason = {"code" => code, "details" => {}}

        expect(described_class.waiting_pane(run(step: {"state" => "checking"}, reason: reason))).to be_nil
        expect(described_class.waiting_pane(run(step: {"state" => "running"}, reason: reason, paused: {"since" => early}))).to be_nil
      end
    end

    it "is a running fan_out sibling's own pane" do
      stored = run(state: "running", step: {"state" => "running", "pane" => "%7"}, definition: {"steps" => [{"id" => "build", "group" => "g"}]})

      expect(described_class.waiting_pane(stored)).to eq("%7")
    end

    %w[pane_busy clear_not_confirmed restart_in_progress no_daemon not_delivered connection_failed parked_timeout].each do |error|
      it "is the pane a line could not be typed into with error #{error}" do
        expect(described_class.waiting_pane(run(reason: dispatch_reason(error, pane: "%6")))).to eq("%6")
      end
    end

    it "falls back to the step's pane for a dispatch reason that names none" do
      expect(described_class.waiting_pane(run(reason: dispatch_reason("pane_busy", pane: nil)))).to eq("%5")
    end

    it "is nil for a run that was only created" do
      expect(described_class.waiting_pane(run(reason: dispatch_reason("not_started")))).to be_nil
    end

    it "is nil for a paused or ended run, whatever its step" do
      running = {"state" => "running"}

      expect(described_class.waiting_pane(run(paused: {"since" => early}, step: running))).to be_nil
      %w[completed failed cancelled].each { |state| expect(described_class.waiting_pane(run(state: state, step: running))).to be_nil }
    end

    it "is nil for a gate, a check, a review round, a backoff, and a budget or timeout hold" do
      reason = dispatch_reason("pane_busy")

      expect(described_class.waiting_pane(run(step: {"state" => "passed", "gate" => {"state" => "waiting"}}, reason: reason))).to be_nil
      expect(described_class.waiting_pane(run(step: {"state" => "checking"}))).to be_nil
      expect(described_class.waiting_pane(run(step: {"state" => "reviewing"}, reason: reason))).to be_nil
      expect(described_class.waiting_pane(run(backoff: {"to" => "build", "blocked" => "pane_gone"}, reason: reason))).to be_nil
      expect(described_class.waiting_pane(run(budget_hold: {"context" => nil}, reason: reason))).to be_nil
      expect(described_class.waiting_pane(run(timeout_hold: {"context" => nil}, reason: reason))).to be_nil
    end

    it "is nil for a step held for another reason, or with no step to read" do
      expect(described_class.waiting_pane(run(step: {"state" => "running"}, reason: {"code" => "failed_check", "details" => {}}))).to be_nil
      expect(described_class.waiting_pane(run(reason: {"code" => "waiting_lock"}))).to be_nil
      expect(described_class.waiting_pane({})).to be_nil
    end
  end

  describe ".own_turn?" do
    def run(step: {"state" => "running"}, **rest)
      {"id" => "wr_1", "state" => "running", "current" => "build", "pane" => "%5", "steps" => {"build" => step}}.merge(rest.transform_keys(&:to_s))
    end

    it "is true for a running step with no reason, and for one held until its agent's next turn ends" do
      expect(described_class.own_turn?(run)).to be(true)
      %w[turn_ended_background turn_ended_incomplete].each { |code| expect(described_class.own_turn?(run(reason: {"code" => code}))).to be(true) }
    end

    it "is false for any other reason, a parked resume and a step that is not running" do
      expect(described_class.own_turn?(run(reason: {"code" => "failed_check"}))).to be(false)
      expect(described_class.own_turn?(run(reason: {"code" => "waiting_you", "details" => {"kind" => "dispatch"}}))).to be(false)
      expect(described_class.own_turn?(run(parked: {"pane" => "%5"}))).to be(false)
      expect(described_class.own_turn?(run(step: {"state" => "checking"}))).to be(false)
      expect(described_class.own_turn?({})).to be(false)
    end
  end
end
