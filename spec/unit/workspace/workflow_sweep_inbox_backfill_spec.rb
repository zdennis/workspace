require "spec_helper"
require "tmpdir"
require "stringio"

RSpec.describe Workspace::WorkflowSweep, "inbox backfill" do
  let(:dir) { Dir.mktmpdir }
  let(:last_path) { File.join(dir, ".workflows", "sweep-last.json") }
  let(:now) { Time.utc(2026, 1, 2, 3, 4, 5) }
  let(:going_run) { instance_double(Workspace::WorkflowRun, id: "r_going", workspace: "app", state: "going") }
  let(:store) { instance_double(Workspace::WorkflowRunStore, going: [], unreadable: [], finished_since: []) }
  let(:reviews) { instance_double(Workspace::WorkflowReviewSweep, orphan_rows: []) }
  let(:run_inbox) { instance_double(Workspace::WorkflowRunInbox) }
  let(:error_output) { StringIO.new }
  let(:record) do
    {"id" => "i1", "type" => "review_request", "scope" => {"name" => "app"}, "links" => {"run_id" => "r_done"}}
  end
  let(:found) { {resolved: [{record: record, scope_label: "workspace:app"}], skipped: []} }

  def build(**opts)
    described_class.new(store: store, engine: nil, panes: nil, interrupter: ->(*) {}, reviews: reviews, clock: -> { now },
      last_path: last_path, run_inbox: run_inbox, error_output: error_output, **opts)
  end

  def stored = JSON.parse(File.read(last_path))

  before do
    allow(run_inbox).to receive(:backfill).and_return(found)
  end

  after { FileUtils.remove_entry(dir) }

  it "resolves on the first full pass, reports a row per item and marks the pass" do
    rows = build.call

    expect(rows.size).to eq(1)
    expect(rows.first).to include("outcome" => "inbox_resolved", "reason" => "inbox_resolved", "run_id" => "r_done", "workspace" => "app")
    expect(rows.first["message"]).to include("i1")
    expect(rows.first).to include("item_id" => "i1", "item_type" => "review_request", "scope" => "workspace:app")
    expect(stored["inbox_backfill_at"]).to eq("2026-01-02T03:04:05Z")
    expect(run_inbox).to have_received(:backfill).with(ended: anything, dry_run: false).once
  end

  it "does not walk the inbox on the second pass, so a newly opened item of an ended run stays open" do
    build.call
    rows = build.call

    expect(rows).to eq([])
    expect(run_inbox).to have_received(:backfill).once
  end

  it "keeps the mark when a later pass rewrites the file" do
    build.call
    build.call(workspace: "app")

    expect(stored["inbox_backfill_at"]).to eq("2026-01-02T03:04:05Z")
    expect(stored["last"]["scope"]).to eq("workspace" => "app")
  end

  it "reports a dry run without marking and without writing" do
    rows = build.call(dry_run: true)

    expect(rows.first).to include("outcome" => "dry_run", "reason" => "inbox_resolved")
    expect(run_inbox).to have_received(:backfill).with(ended: anything, dry_run: true)
    expect(File.exist?(last_path)).to be(false)
  end

  it "skips run-scoped, workspace-scoped and budget-only passes" do
    allow(store).to receive(:run).and_return(instance_double(Workspace::WorkflowRun, id: "r1", workspace: "app", state: "completed", current: nil, step: nil, owed: []))

    build.call(run: "r1")
    build.call(workspace: "app")
    build.call(budget_only: true)

    expect(run_inbox).not_to have_received(:backfill)
  end

  it "does nothing without a run inbox" do
    sweep = described_class.new(store: store, engine: nil, panes: nil, interrupter: ->(*) {}, reviews: reviews, last_path: last_path)

    expect(sweep.call).to eq([])
    expect(stored).not_to have_key("inbox_backfill_at")
  end

  it "reports what it resolved but does not mark when a scope could not be read, so a later pass tries again" do
    allow(run_inbox).to receive(:backfill).and_return(found.merge(skipped: ["project:p1"]))

    expect(build.call.size).to eq(1)
    expect(stored).not_to have_key("inbox_backfill_at")
    build.call
    expect(run_inbox).to have_received(:backfill).twice
  end

  it "does not backfill without a sweep-last path to mark" do
    expect(build(last_path: nil).call).to eq([])
    expect(run_inbox).not_to have_received(:backfill)
  end

  it "warns and does not mark when the backfill raises" do
    allow(run_inbox).to receive(:backfill).and_raise(IOError)

    expect(build.call).to eq([])
    expect(error_output.string).to include("could not resolve the inbox items")
    expect(stored).not_to have_key("inbox_backfill_at")
  end

  describe "the ended callable" do
    def ended_for(id)
      captured = nil
      allow(run_inbox).to receive(:backfill) { |ended:, dry_run:| (captured = ended) && {resolved: [], skipped: []} }
      build.call
      captured.call(id)
    end

    it "treats a terminal run as ended" do
      allow(store).to receive(:run).with("r1").and_return(instance_double(Workspace::WorkflowRun, state: "completed"))

      expect(ended_for("r1")).to be(true)
    end

    it "treats a going run as not ended" do
      allow(store).to receive(:run).with("r1").and_return(going_run)

      expect(ended_for("r1")).to be(false)
    end

    it "treats an unknown run as ended" do
      allow(store).to receive(:run).with("r1").and_raise(Workspace::Error.new("no run", code: "unknown_run"))

      expect(ended_for("r1")).to be(true)
    end

    it "does not treat a run file that exists but can't be read as ended" do
      error = Workspace::Error.new("damaged", code: "unknown_run", details: {"run_id" => "r1", "path" => "/x/r1.json"})
      allow(store).to receive(:run).with("r1").and_raise(error)

      expect(ended_for("r1")).to be(false)
    end

    it "does not treat another error as ended" do
      allow(store).to receive(:run).with("r1").and_raise(Workspace::Error.new("bad", code: "unreadable_run"))

      expect(ended_for("r1")).to be(false)
    end

    it "reads each run once for the pass" do
      allow(store).to receive(:run).with("r1").and_return(going_run)
      captured = nil
      allow(run_inbox).to receive(:backfill) { |ended:, dry_run:| (captured = ended) && {resolved: [], skipped: []} }
      build.call
      2.times { captured.call("r1") }

      expect(store).to have_received(:run).with("r1").once
    end
  end

  it "gives next_actions no entry for the resolved rows" do
    rows = build.call
    actions = Workspace::WorkflowSweepActions.new(store: store, panes: nil, status: nil)

    expect(actions.call(rows, run: nil, name: nil)).to eq([])
  end
end
