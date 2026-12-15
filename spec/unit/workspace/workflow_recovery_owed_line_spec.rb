require "spec_helper"

# A step line owed past the delivery window whose typing never began, settled by the tick's `:retype` and the sweep's
# {Workspace::WorkflowRecovery#settle_line}: typed again on the same attempt, or its recorded refusal's settle finished.
RSpec.describe Workspace::WorkflowRecovery, "an owed step line" do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:long_ago) { (now - Workspace::WorkflowTransitions::DELIVERY_WINDOW - 60).utc.iso8601(3) }
  let(:store) { RecordingRunStore.new }
  let(:busy) { [] }
  let(:change) { RecordingRunChange.new(store.runs, busy: busy) }
  let(:dispatch) { RecordingDispatch.new }
  let(:progress) { RecordingProgress.new(dispatch: dispatch) }
  let(:evaluation) { RecordingEvaluation.new(store.runs) }
  let(:rows) { {"%3" => {"pane_id" => "%3", "kind" => "claude", "state" => "idle", "idle_seconds" => 60}} }
  let(:panes) { RecordingWorkflowPanes.new(rows: rows) }
  let(:line) { {"step" => "build", "attempt" => 1, "workspace" => "app", "pane" => "%3", "text" => "Do build.", "fresh" => false, "cause" => "first"} }
  let(:entry) { {"kind" => "line", "key" => "build.1", "since" => long_ago, "claimed_at" => nil, "claim" => 1, "line" => line} }

  def recovery(with_panes: panes)
    described_class.new(change: change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, panes: with_panes, clock: -> { now })
  end

  def stored(attempt: {}, owed: [entry])
    store.runs["wr_1"] = {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "worktree" => "/work/app", "state" => "running", "current" => "build",
                          "pane" => "%3", "loops" => {}, "pending_context" => [], "reason" => nil,
                          "definition" => {"id" => "flow", "steps" => [{"id" => "build", "produces" => []}]},
                          "steps" => {"build" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => long_ago, "delivery" => "delivering"}.merge(attempt)]}},
                          "owed" => owed}
  end

  def refused(claim: 1, attempt: 1)
    store.record_event("wr_1", "step_dispatched", "ts" => long_ago, "step" => "build", "attempt" => attempt, "pane" => "%3", "delivered" => false,
      "code" => "pane_busy", "error" => "pane_busy", "claim" => claim)
  end

  def run = store.runs["wr_1"]

  describe "#tick" do
    it "types the line again on the same attempt under a raised claim once the pane reads settled" do
      stored

      expect(recovery.tick("wr_1", actor: "daemon")).to be_a(Workspace::WorkflowRun)

      expect(change.deliveries).to eq([line])
      expect(run["owed"]).to eq([entry.merge("claim" => 2, "claimed_at" => now.utc.iso8601(3), "tries" => 1)])
      expect(run["steps"]["build"]["attempts"]).to eq([{"n" => 1, "started_at" => long_ago, "delivery" => "delivering", "delivering_since" => now.utc.iso8601(3)}])
      expect(progress.calls).to eq([])
      expect(change.calls).to eq([[:call, "wr_1", {nonblocking: true, actor: "daemon", cause: "tick"}]])
    end

    it "types nothing while the pane is not settled, so a later tick looks again" do
      rows["%3"] = rows["%3"].merge("state" => "working")
      stored
      before = Marshal.load(Marshal.dump(run))

      expect(recovery.tick("wr_1", actor: "daemon")).to be_nil

      expect(change.deliveries).to eq([])
      expect(run).to eq(before)
    end

    it "finishes the settle of a refusal recorded under the entry's claim, without reading the pane" do
      stored
      refused

      recovery(with_panes: RecordingWorkflowPanes.new).tick("wr_1", actor: "daemon")

      event = store.events("wr_1")["events"].first
      expect(dispatch.calls).to eq([[:settle_refused, "wr_1", line.merge("claim" => 1), event]])
      expect(run).not_to have_key("owed")
      expect(run["steps"]["build"]["attempts"].last).to include("outcome" => "not_delivered", "code" => "pane_busy", "ended_at" => long_ago)
      expect(change.deliveries).to eq([])
    end

    it "types the line again when the refusal recorded was under another claim" do
      stored
      refused(claim: 7)

      recovery.tick("wr_1", actor: "daemon")

      expect(dispatch.calls).to eq([])
      expect(change.deliveries).to eq([line])
    end

    it "leaves an attempt marked typing_at, or a run file that owes no entry, to the sweep's path" do
      stored(attempt: {"typing_at" => long_ago})
      expect(recovery.tick("wr_1", actor: "daemon")).to be_nil

      stored(owed: nil)
      run.delete("owed")
      expect(recovery.tick("wr_1", actor: "daemon")).to be_nil

      expect(change.deliveries).to eq([])
      expect(dispatch.calls).to eq([])
    end
  end

  describe "a fan_out sibling off the cursor" do
    def grouped
      stored(owed: [entry.merge("key" => "test.1", "line" => line.merge("step" => "test"))])
      run["definition"]["steps"] = [{"id" => "build", "group" => "checks", "produces" => []}, {"id" => "test", "group" => "checks", "produces" => []}]
      run["steps"]["build"]["attempts"].first.delete("delivery")
      run["steps"]["test"] = {"state" => "running", "attempts" => [{"n" => 1, "started_at" => long_ago, "delivery" => "delivering"}]}
    end

    it "types the sibling's line again and leaves the cursor on the step it was on" do
      grouped

      recovery.tick("wr_1", actor: "daemon")

      expect(change.deliveries).to eq([line.merge("step" => "test")])
      expect(run["current"]).to eq("build")
      expect(run["steps"]["test"]["attempts"].last).to include("delivering_since" => now.utc.iso8601(3))
      expect(run["owed"].first).to include("claim" => 2)
    end

    it "settles the sibling's recorded refusal with the cursor where it was" do
      grouped
      store.record_event("wr_1", "step_dispatched", "ts" => long_ago, "step" => "test", "attempt" => 1, "delivered" => false, "code" => "pane_busy", "claim" => 1)

      expect(recovery.settle_line("wr_1", actor: "sweep", step: "test", attempt: 1, ready: false)).to eq(:refusal_settled)

      expect(dispatch.calls.first[0..2]).to eq([:settle_refused, "wr_1", line.merge("step" => "test", "claim" => 1)])
      expect(run["current"]).to eq("build")
      expect(run["steps"]["test"]["attempts"].last).to include("outcome" => "not_delivered")
    end
  end

  describe "#settle_line" do
    it "answers :retyped after the change that raises the claim and registers the line" do
      stored

      expect(recovery.settle_line("wr_1", actor: "sweep", step: "build", attempt: 1, ready: true)).to eq(:retyped)

      expect(change.calls).to eq([[:call, "wr_1", {nonblocking: true, actor: "sweep", cause: "owed_line"}]])
      expect(change.deliveries).to eq([line])
      expect(run["owed"].first).to include("claim" => 2, "tries" => 1)
    end

    it "answers :refusal_settled for a recorded refusal, whether or not the pane is ready" do
      stored
      refused

      expect(recovery.settle_line("wr_1", actor: "sweep", step: "build", attempt: 1, ready: false)).to eq(:refusal_settled)
      expect(run["steps"]["build"]["attempts"].last["outcome"]).to eq("not_delivered")
    end

    it "answers :not_ready, changing nothing, when the pane is not settled and no refusal was recorded" do
      stored

      expect(recovery.settle_line("wr_1", actor: "sweep", step: "build", attempt: 1, ready: false)).to eq(:not_ready)
      expect(change.calls).to eq([])
    end

    it "answers :busy while another process changes the run" do
      stored
      busy << "wr_1"

      expect(recovery.settle_line("wr_1", actor: "sweep", step: "build", attempt: 1, ready: true)).to eq(:busy)
      expect(change.deliveries).to eq([])
    end

    it "answers :moved_on for another attempt, and for a line no longer owed as read" do
      stored
      expect(recovery.settle_line("wr_1", actor: "sweep", step: "build", attempt: 2, ready: true)).to eq(:moved_on)

      stored(attempt: {"typing_at" => long_ago})
      expect(recovery.settle_line("wr_1", actor: "sweep", step: "build", attempt: 1, ready: true)).to eq(:moved_on)
      expect(change.deliveries).to eq([])
    end

    it "loses its claim to a change that took the line between the read and the lock, typing nothing" do
      stored
      # Another process's retype, made after this one read the run and before it took the lock.
      racing = Class.new(RecordingRunChange) do
        def initialize(runs, before:)
          super(runs)
          @before = before
        end

        def call(run_id, **options, &block)
          @before.call
          super
        end
      end
      racing_change = racing.new(store.runs, before: -> { run["owed"] = [entry.merge("claim" => 2, "claimed_at" => now.utc.iso8601(3), "tries" => 1)] })

      outcome = described_class.new(change: racing_change, store: store, dispatch: dispatch, progress: progress, evaluation: evaluation, panes: panes, clock: -> { now })
        .settle_line("wr_1", actor: "sweep", step: "build", attempt: 1, ready: true)

      expect(outcome).to eq(:moved_on)
      expect(racing_change.deliveries).to eq([])
      expect(run["owed"].first).to include("claim" => 2, "tries" => 1)
    end
  end
end
