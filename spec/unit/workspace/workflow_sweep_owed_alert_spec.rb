require "spec_helper"

# The sweep's rows for what going and ended runs still owe past the delivery window: settled through the engine
# ({Workspace::WorkflowEngine#settle_owed}), one row per entry.
RSpec.describe Workspace::WorkflowSweep, "owed alerts and expired entries" do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:window) { Workspace::WorkflowTransitions::DELIVERY_WINDOW }
  let(:due) { (now - window - 1).utc.iso8601(3) }
  let(:alert) { {"kind" => "alert", "key" => "wr_9/plan/finished", "since" => due, "claimed_at" => nil, "episode" => {"event" => "finished"}} }

  def ended_run(id = "wr_9", owed: [alert], workspace: "app")
    Workspace::WorkflowRun.from_h("id" => id, "workspace" => workspace, "state" => "completed", "current" => "plan", "reason" => nil,
      "definition" => {"steps" => [{"id" => "plan"}]}, "steps" => {"plan" => {"state" => "passed", "attempts" => [{"n" => 1}]}}, "owed" => owed)
  end

  let(:finished) { [ended_run] }
  let(:store) do
    instance_double(Workspace::WorkflowRunStore, going: [], unreadable: [], finished_since: finished).tap do |double|
      allow(double).to receive(:run) { |id| finished.find { |each| each.id == id } }
    end
  end
  let(:engine) { instance_double(Workspace::WorkflowEngine) }
  let(:sweep) do
    described_class.new(store: store, engine: engine, panes: RecordingWorkflowPanes.new, interrupter: ->(*) {},
      reviews: instance_double(Workspace::WorkflowReviewSweep, orphan_rows: []), clock: -> { now })
  end

  def settles(id, rows, dry_run: false)
    allow(engine).to receive(:settle_owed).with(id, dry_run: dry_run).and_return(rows)
  end

  it "settles an ended run's owed alert from the archive of the last day, and reports it settled, owed_alert" do
    settles("wr_9", [{"kind" => "alert", "key" => "wr_9/plan/finished", "outcome" => "sent"}])

    rows = sweep.call

    expect(store).to have_received(:finished_since).with(now - Workspace::WorkflowOwed::OWED_MAX_AGE)
    expect(rows).to eq([{"workspace" => "app", "outcome" => "settled", "reason" => "owed_alert", "cause" => "owed_alert", "run_id" => "wr_9", "step" => "plan",
                         "attempt" => 1, "action" => nil, "message" => "the alert wr_9/plan/finished was owed and never sent; sent it"}])
    expect(Workspace::WorkflowSweepActions.new(store: store, panes: RecordingWorkflowPanes.new, status: nil, clock: -> { now }).call(rows, run: nil, name: nil)).to eq([])
  end

  it "reports an entry cleared unsent as owed_expired and an ended run's line as owed_dropped" do
    finished.replace([ended_run(owed: [alert.merge("since" => (now - Workspace::WorkflowOwed::OWED_MAX_AGE - 1).utc.iso8601(3)), {"kind" => "line", "key" => "plan.1", "since" => due}])])
    settles("wr_9", [{"kind" => "alert", "key" => "wr_9/plan/finished", "outcome" => "expired"}, {"kind" => "line", "key" => "plan.1", "outcome" => "dropped"}])

    rows = sweep.call

    expect(rows.map { |row| row.values_at("outcome", "reason") }).to eq([%w[settled owed_expired], %w[settled owed_dropped]])
    expect(rows.first["message"]).to include("owed longer than 24 hours", "cleared it unsent")
    expect(rows.last["message"]).to include("the run has ended")
  end

  it "reports a review inbox item the settle posted as owed_inbox, and one an ended run dropped as owed_dropped" do
    item = {"kind" => "inbox", "key" => "review:wr_9:plan", "since" => now.utc.iso8601(3), "claimed_at" => nil, "payload" => {"step" => "plan"}}
    finished.replace([ended_run(owed: [item])])
    # The engine's answer for each entry: the sweep names the reason by the entry's kind and outcome.
    settles("wr_9", [{"kind" => "inbox", "key" => "review:wr_9:plan", "outcome" => "sent"}, {"kind" => "inbox", "key" => "review:wr_9:build", "outcome" => "dropped"}])

    rows = sweep.call

    expect(rows.map { |row| row.values_at("outcome", "reason", "message") }).to eq([
      ["settled", "owed_inbox", "the inbox review:wr_9:plan was owed and never sent; sent it"],
      ["settled", "owed_dropped", "the inbox review:wr_9:build was owed, but the run has ended; cleared it"]
    ])
  end

  it "asks no settle of a run with nothing to settle now: an alert inside the window, or none" do
    finished.replace([ended_run("wr_8", owed: [alert.merge("since" => now.utc.iso8601(3))]), ended_run("wr_7", owed: nil)])
    allow(engine).to receive(:settle_owed)

    expect(sweep.call).to eq([])
    expect(engine).not_to have_received(:settle_owed)
  end

  it "says what it would settle on a dry run" do
    settles("wr_9", [{"kind" => "alert", "key" => "wr_9/plan/finished", "outcome" => "sent"}], dry_run: true)

    expect(sweep.call(dry_run: true).map { |row| row.values_at("outcome", "reason", "action", "message") })
      .to eq([["dry_run", "owed_alert", "settle", "the alert wr_9/plan/finished was owed and never sent; would send it"]])
  end

  it "keeps to the workspace asked for, and leaves a run the caller refuses alone" do
    finished.replace([ended_run("wr_9"), ended_run("wr_8", workspace: "other")])
    settles("wr_9", [{"kind" => "alert", "key" => "wr_9/plan/finished", "outcome" => "sent"}])
    allow(engine).to receive(:settle_owed).with("wr_8", dry_run: false)

    expect(sweep.call(workspace: "app").map { |row| row["run_id"] }).to eq(["wr_9"])
    expect(sweep.call(allow: ->(_run) { "left alone" })).to eq([])
    expect(engine).not_to have_received(:settle_owed).with("wr_8", dry_run: false)
  end

  it "settles a named ended run without reading the archive's list" do
    settles("wr_9", [{"kind" => "alert", "key" => "wr_9/plan/finished", "outcome" => "sent"}])

    rows = sweep.call(run: "wr_9")

    expect(rows.map { |row| row.values_at("outcome", "reason") }).to eq([%w[nothing finished], %w[settled owed_alert]])
    expect(store).not_to have_received(:finished_since)
  end

  it "reports a failed row when the settle can't write the run file" do
    allow(engine).to receive(:settle_owed).and_raise(Workspace::Error.new("cannot write", code: "store_error"))

    expect(sweep.call.map { |row| row.values_at("outcome", "reason") }).to eq([%w[failed store_error]])
  end

  it "settles nothing on a budget-only pass" do
    allow(engine).to receive(:settle_owed)

    sweep.call(budget_only: true)

    expect(engine).not_to have_received(:settle_owed)
  end
end
