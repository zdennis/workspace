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

      def run(id) = @runs.fetch(id)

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

  describe "#taken_row" do
    let(:lock_holder) { double("lock_holder") }

    def taken(**item)
      row = reconcile.taken_row({"id" => "aaaa1111", "kind" => "workflow", "reason" => nil}.merge(item.transform_keys(&:to_s)), "api-w")
      [*row.values_at("outcome", "reason", "run_id"), row["next_actions"].map { |action| [action["action"], *action["args"]] }]
    end

    it "says how the item another pass took stands, without reading its run" do
      expect(taken(state: "starting")).to eq(["unchanged", "starting", nil, [["work-queue status", "--name", "api-w"]]])
      expect(taken(state: "active", result: {"run_id" => "r1"})).to eq(["active", nil, "r1", [["workflow status", "r1"]]])
      expect(taken(state: "held", reason: "gate", result: {"run_id" => "r1"})).to eq(["held", "gate", "r1", [["workflow approve", "r1"]]])
      expect(taken(state: "active")).to eq(["active", nil, nil, []])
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

  describe "#reconcile of a claim whose holder died" do
    let(:lock_holder) { double("lock_holder", holder_alive?: false) }
    let(:chosen) { {"branch" => "fix-it-aaaa1111", "path" => "/repo/api.fix-it-aaaa1111"} }
    let(:store) do
      Workspace::WorkQueueStore.new(path: File.join(dir, "work-queue.json"), clock: clock, id_generator: -> { "aaaa1111" },
        history: Workspace::WorkQueueHistory.new(path: File.join(dir, "history.jsonl"), clock: clock))
    end

    def claim(**options)
      store.add(kind: "workflow", spec: {"workflow" => "rpiv"}, **options)
      claim_again
    end

    def claim_again
      store.transaction do |queue|
        token = queue.claim_next(claimed_by: {"pid" => 1, "started" => "t0"})["claim"]
        queue.record_checkout("aaaa1111", claim: token, checkout: chosen) if queue.current["worktree"]
      end
    end

    def rows = [].tap { |rows| store.transaction { |queue| reconcile.reconcile(queue, "api-w", rows) } }

    it "puts a worktree item back in the queue, with no pause and nothing for a person to do" do
      claim(worktree: true)

      expect(rows).to eq([{"outcome" => "requeued", "id" => "aaaa1111", "kind" => "workflow", "reason" => "interrupted", "run_id" => nil,
                           "next_actions" => [], "checkout" => chosen}])
      expect(store.snapshot).to include("paused" => nil, "items" => [include("state" => "queued", "checkout" => chosen)])
    end

    it "ends it interrupted and pauses at the last start it has" do
      claim(worktree: true)
      outcomes = Array.new(Workspace::WorkQueueStore::MAX_STARTS) do |n|
        claim_again if n > 0
        rows.first["outcome"]
      end

      expect(outcomes).to eq(%w[requeued requeued interrupted])
      expect(store.snapshot).to include("paused" => include("reason" => "interrupted"), "items" => [])
    end

    it "leaves a worktree item alone while its holder is alive" do
      allow(lock_holder).to receive(:holder_alive?).and_return(true)
      claim(worktree: true)

      expect(rows.first).to include("outcome" => "unchanged", "reason" => "starting", "checkout" => chosen)
      expect(store.snapshot["items"].first["state"]).to eq("starting")
    end

    it "ends any other item interrupted, as it always did" do
      claim

      expect(rows.first).to include("outcome" => "interrupted", "reason" => "interrupted")
      expect(rows).to be_empty
      expect(store.snapshot["paused"]["reason"]).to eq("interrupted")
    end
  end

  describe "#check_run" do
    let(:lock_holder) { double("lock_holder") }
    let(:look) { Workspace::WorkQueueLook }
    let(:gate) { {"state" => "passed", "attempts" => [{"n" => 1}], "gate" => {"state" => "waiting"}} }
    let(:store) do
      Workspace::WorkQueueStore.new(path: File.join(dir, "work-queue.json"), clock: clock, id_generator: -> { "aaaa1111" },
        history: Workspace::WorkQueueHistory.new(path: File.join(dir, "history.jsonl"), clock: clock))
    end

    before do
      store.add(kind: "workflow", spec: {"workflow" => "rpiv"})
      store.transaction do |queue|
        claim = queue.claim_next(claimed_by: {"pid" => 1, "started" => "t0"})["claim"]
        queue.record_run("aaaa1111", claim: claim, run_id: "r1")
      end
      a_run
    end

    def a_run(step: {"state" => "running", "attempts" => [{"n" => 1}]}, **fields)
      run_store.add({"id" => "r1", "state" => "waiting", "workspace" => "api-w", "definition" => {"steps" => [{"id" => "s1"}]},
                     "steps" => {"s1" => step}}.merge(fields.transform_keys(&:to_s)))
    end

    def item = store.snapshot["items"].first

    def held(reason, detail: nil) = store.transaction { |queue| queue.hold("aaaa1111", reason: reason, detail: detail) }

    # What the look saw of the item and run as they stand now.
    def seen(outcome, **fields)
      look::Seen.new(item_id: item["id"], item_state: item["state"], item_reason: item["reason"], run_id: "r1",
        fingerprint: look.fingerprint(run_store.run("r1")), decision: look::Decision.new(outcome: outcome, **fields))
    end

    def check(seen = nil) = store.transaction { |queue| reconcile.check_run(queue, queue.current, "api-w", seen: seen) }

    def argv(row) = row["next_actions"].map { |each| [each["action"], *each["args"]] }

    describe "the final commit of a succeeded run" do
      let(:sha1) { "a" * 40 }
      let(:sha2) { "b" * 40 }

      def attempt(n, ended, after) = {"n" => n, "started_at" => "2026-12-14T09:00:00Z", "ended_at" => ended, "head" => {"before" => "c" * 40, "after" => after}}

      def finish_run(steps, state: "completed")
        a_run(state: state, steps: steps)
        check
        history_entry
      end

      def history_entry = store.history.entries.last

      it "is the head.after of the attempt that ended last, across steps" do
        steps = {"s1" => {"state" => "passed", "attempts" => [attempt(1, "2026-12-14T10:00:00Z", sha2)]},
                 "s2" => {"state" => "passed", "attempts" => [attempt(1, "2026-12-14T09:30:00Z", sha1)]}}
        expect(finish_run(steps)["commit"]).to eq(sha2)
      end

      it "is left out when the last attempt has no head.after" do
        steps = {"s1" => {"state" => "passed", "attempts" => [attempt(1, "2026-12-14T09:30:00Z", sha1)]},
                 "s2" => {"state" => "passed", "attempts" => [attempt(1, "2026-12-14T10:00:00Z", nil)]}}
        expect(finish_run(steps)).not_to have_key("commit")
      end

      it "is left out when an attempt's time can't be read" do
        steps = {"s1" => {"state" => "passed", "attempts" => [attempt(1, "later", sha1), attempt(2, "2026-12-14T10:00:00Z", sha2)]}}
        expect(finish_run(steps)).not_to have_key("commit")
      end

      it "is left out when an attempt has no end time" do
        steps = {"s1" => {"state" => "passed", "attempts" => [attempt(1, nil, sha1), attempt(2, "2026-12-14T10:00:00Z", sha2)]}}
        expect(finish_run(steps)).not_to have_key("commit")
      end

      it "is not recorded for a failed run" do
        steps = {"s1" => {"state" => "failed", "attempts" => [attempt(1, "2026-12-14T10:00:00Z", sha1)]}}
        expect(finish_run(steps, state: "failed")).not_to have_key("commit")
      end
    end

    describe "#finish_ended and #pause_after" do
      let(:sha) { "a" * 40 }

      def finish_ended = store.transaction { |queue| reconcile.finish_ended(queue, queue.current, run_store.run("r1")) }

      def pause_after(entry) = store.transaction { |queue| reconcile.pause_after(queue, entry) }

      it "finishes the item of a completed run as succeeded, with its final commit" do
        a_run(state: "completed", step: {"state" => "passed", "attempts" => [{"n" => 1, "ended_at" => "2026-12-14T10:00:00Z", "head" => {"after" => sha}}]})

        expect(finish_ended).to include("id" => "aaaa1111", "outcome" => "succeeded", "reason" => nil, "commit" => sha, "result" => include("run_id" => "r1"))
        expect(store.snapshot).to include("items" => [], "paused" => nil)
      end

      it "finishes the item of a failed run as failed, with the failure, and does not pause the queue" do
        a_run(state: "failed", failure: {"step" => "verify", "cause" => "check"})
        expect(finish_ended).to include("outcome" => "failed", "reason" => "failed", "result" => include("error" => "verify failed: check"))
        expect(store.snapshot).to include("items" => [], "paused" => nil)
      end

      it "pauses for an interrupted item always and a failed or cancelled one unless it continues" do
        stops = {["interrupted", "continue"] => true, ["failed", "stop"] => true, ["cancelled", "stop"] => true,
                 ["failed", "continue"] => false, ["cancelled", "continue"] => false, ["succeeded", "stop"] => false}
        stops.each do |(outcome, on_fail), expected|
          expect(pause_after("outcome" => outcome, "on_fail" => on_fail, "reason" => "why-#{outcome}")).to be(expected)
          expect(store.snapshot["paused"]&.fetch("reason")).to eq(expected ? "why-#{outcome}" : nil)
          store.resume
        end
      end
    end

    it "holds a run whose own step waits at a gate with no look, an unknown one and one out of date, without pausing" do
      looks = {none: -> {}, unknown: -> { seen(:unknown) }, stale: -> { seen(:going).with(fingerprint: ["other"]) }}
      looks.each_value do |made|
        a_run(step: gate)
        row = check(made.call)
        expect(row).to include("outcome" => "held", "reason" => "gate", "run_id" => "r1")
        expect(argv(row)).to eq([["workflow approve", "r1"]])
        expect(item).to include("state" => "held", "reason" => "gate")
        expect(store.snapshot["paused"]).to be_nil
        store.transaction { |queue| queue.unhold("aaaa1111") }
      end
    end

    it "builds the skip action with the queue's own flags" do
      project_reconcile = described_class.new(run_store: run_store, lock_holder: lock_holder, status: status, clock: clock, queue_flags: ->(name) { ["--project", name] })
      a_run(step: gate)
      held("stalled")
      row = store.transaction { |queue| project_reconcile.check_run(queue, queue.current, "app", seen: nil) }

      expect(argv(row)).to eq([["workflow status", "r1"], ["work-queue skip", "aaaa1111", "--project", "app"]])
    end

    it "keeps an item held for another stop under its reason when the look can't be used, though its step waits at a gate" do
      a_run(step: gate)
      held("stalled")
      before = store.snapshot
      [nil, seen(:unknown), seen(:going).with(fingerprint: ["other"])].each do |look|
        row = check(look)
        expect(row).to include("outcome" => "held", "reason" => "stalled")
        expect(argv(row)).to eq([["workflow status", "r1"], ["work-queue skip", "aaaa1111", "--name", "api-w"]])
      end
      expect(store.snapshot).to eq(before)
    end

    it "keeps an active item active when the look can't be used" do
      expect(check(seen(:unknown))).to include("outcome" => "active")
      expect(check).to include("outcome" => "active")
      expect(item["state"]).to eq("active")
    end

    it "does not use a look at another item, state, reason or run, or at a run since moved on" do
      stop = seen(:hold, reason: "failed_check", pause: true)
      others = {item_id: "bbbb2222", item_state: "held", item_reason: "gate", run_id: "r2", fingerprint: ["other"]}
      others.each { |field, value| expect(check(stop.with(field => value))).to include("outcome" => "active") }
      expect(store.snapshot["paused"]).to be_nil

      expect(check(stop)).to include("outcome" => "held", "reason" => "failed_check")
      expect(store.snapshot["paused"]["reason"]).to eq("failed_check")
    end

    it "does not use a look once the run file is too damaged to compare" do
      stop = seen(:hold, reason: "failed_check", pause: true)
      a_run(step: {"state" => "running"})

      expect(check(stop)).to include("outcome" => "active")
    end

    it "pauses only when the decision says so, whatever the reason" do
      check(seen(:hold, reason: "failed_check", pause: false))
      expect(item).to include("state" => "held", "reason" => "failed_check")
      expect(store.snapshot["paused"]).to be_nil
    end

    it "names the stop over the gate of the run's own step" do
      a_run(step: gate)
      expect(check(seen(:hold, reason: "turn_ended_incomplete", pause: true))).to include("reason" => "turn_ended_incomplete")
      expect(store.snapshot["paused"]["reason"]).to eq("turn_ended_incomplete")
    end

    it "brings the detail of an unchanged hold up to date" do
      check(seen(:hold, reason: "gate", detail: {"step" => "lint"}))
      check(seen(:hold, reason: "gate", detail: {"step" => "test"}))
      expect(item["detail"]).to eq("step" => "test")

      check(seen(:hold, reason: "gate"))
      expect(item).to include("state" => "held", "reason" => "gate")
      expect(item).not_to have_key("detail")
    end

    it "reads a person's pause and a live park from the run, ahead of the look" do
      a_run(paused: {"since" => now.iso8601})
      expect(check(seen(:hold, reason: "failed_check", pause: true))).to include("outcome" => "held", "reason" => "paused")

      a_run(paused: {"since" => now.iso8601}, parked: {"expires_at" => (now + 60).iso8601})
      expect(check(seen(:going))).to include("outcome" => "held", "reason" => "parked")
      expect(store.snapshot["paused"]).to be_nil
    end
  end
end
