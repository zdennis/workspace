# frozen_string_literal: true

RSpec.describe Workspace::WorkQueueReconcile do
  let(:dir) { Dir.mktmpdir }
  let(:now) { Time.utc(2026, 12, 11, 9, 0, 0) }
  let(:clock) { double("clock", now: now) }
  let(:run_store) { fake_runs.new }
  let(:status) { double("status") }
  let(:reconcile) { described_class.new(run_store: run_store, lock_holder: lock_holder, status: status, clock: clock) }

  after { FileUtils.remove_entry(dir) }

  let(:fake_runs) do
    Class.new do
      def initialize
        @runs = {}
        @finished = []
      end

      def add(hash)
        run = {"current" => "s1", "steps" => {"s1" => {"state" => "running"}}}.merge(hash)
        @runs[run["id"]] = Workspace::WorkflowRun.from_h(run)
      end

      def finish(id)
        @finished << @runs.delete(id)
      end

      def unarchived = @runs.values

      def finished_since(_time) = @finished
    end
  end

  describe "#holder_alive?" do
    let(:lock_holder) { double("lock_holder", holder_alive?: true) }

    it "is the lock holder's answer for the claim's pid and start time" do
      expect(reconcile.holder_alive?("pid" => 417, "started" => "t0")).to be(true)
    end

    it "reads a missing claim as an empty one" do
      expect(lock_holder).to receive(:holder_alive?).with(pid: nil, started: nil)
      reconcile.holder_alive?(nil)
    end

    it "counts an unreadable process table as alive, so a pass never adopts a live claim" do
      broken = double("lock_holder")
      allow(broken).to receive(:holder_alive?).and_raise(Workspace::Error.new("no /proc", code: "internal_error"))
      broken_reconcile = described_class.new(run_store: run_store, lock_holder: broken, status: status, clock: clock)
      expect(broken_reconcile.holder_alive?("pid" => 417, "started" => "t0")).to be(true)
    end
  end

  describe "#own_start_time" do
    let(:lock_holder) { double("lock_holder", start_time: "Fri Dec 11 09:00:00 2026") }

    it "is the calling process's start time" do
      expect(reconcile.own_start_time).to eq("Fri Dec 11 09:00:00 2026")
    end

    it "is nil when the process table can't be read" do
      broken = double("lock_holder")
      allow(broken).to receive(:start_time).and_raise(Workspace::Error.new("no /proc", code: "internal_error"))
      broken_reconcile = described_class.new(run_store: run_store, lock_holder: broken, status: status, clock: clock)
      expect(broken_reconcile.own_start_time).to be_nil
    end
  end

  describe "#claimed_run" do
    let(:lock_holder) { double("lock_holder") }
    let(:item) { {"id" => "aaaa1111", "claim" => "tok1", "claimed_at" => "2026-12-11T08:00:00Z"} }

    it "finds the unarchived run whose note carries the item's claim mark" do
      run_store.add("id" => "r1", "state" => "running", "workspace" => "api-w", "note" => "Started by work-queue item aaaa1111 (claim tok1) in api-w")
      expect(reconcile.claimed_run(item).id).to eq("r1")
    end

    it "finds a finished run too" do
      run_store.add("id" => "r2", "state" => "completed", "workspace" => "api-w", "note" => "Started by work-queue item aaaa1111 (claim tok1) in api-w")
      run_store.finish("r2")
      expect(reconcile.claimed_run(item).id).to eq("r2")
    end

    it "is nil when no run carries the mark" do
      run_store.add("id" => "r3", "state" => "running", "workspace" => "api-w", "note" => "Started by hand")
      expect(reconcile.claimed_run(item)).to be_nil
    end

    it "reads a claimed_at it cannot parse as the epoch and still asks" do
      run_store.add("id" => "r4", "state" => "running", "workspace" => "api-w", "note" => "x (claim tok1) y")
      expect(reconcile.claimed_run(item.merge("claimed_at" => "not-a-time")).id).to eq("r4")
    end
  end

  describe "#parked_row" do
    let(:lock_holder) { double("lock_holder") }
    let(:row) { {"outcome" => "held", "reason" => "parked", "run_id" => "r1"} }
    let(:actions) { [{"action" => "workflow status", "args" => ["r1"], "needs" => []}] }

    it "takes the run's own next actions" do
      allow(status).to receive(:run).with("r1").and_return("runs" => [{"current" => {"reason" => {"actions" => actions}}}])
      expect(reconcile.parked_row(row)["next_actions"]).to eq(actions)
    end

    it "falls back to a status action when the run's own are empty" do
      allow(status).to receive(:run).with("r1").and_return("runs" => [{"current" => {"reason" => {"actions" => []}}}])
      expect(reconcile.parked_row(row)["next_actions"]).to eq([Workspace::NextAction.build("workflow status", "r1")])
    end

    it "falls back to a status action when the run's status can't be read" do
      allow(status).to receive(:run).with("r1").and_raise(Workspace::Error.new("no run r1", code: "unknown_run"))
      expect(reconcile.parked_row(row)["next_actions"]).to eq([Workspace::NextAction.build("workflow status", "r1")])
    end
  end

  it "is the failure reasons both passes hold and pause on" do
    expect(described_class::FAILURE_REASONS).to eq(%w[failed_check budget_spent run_timed_out])
    expect(Workspace::WorkQueueAdvance::FAILURE_REASONS).to eq(described_class::FAILURE_REASONS)
  end
end
