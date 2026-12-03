require "spec_helper"

RSpec.describe Workspace::WorkflowSweep, "a skipped step" do
  let(:now) { Time.utc(2026, 1, 2, 3, 4, 5) }
  let(:store) { instance_double(Workspace::WorkflowRunStore, going: [run], unreadable: [], run: run) }
  let(:sweep) do
    described_class.new(store: store, engine: nil, panes: nil, interrupter: ->(*) {},
      reviews: instance_double(Workspace::WorkflowReviewSweep, orphan_rows: []), clock: -> { now })
  end
  let(:run) do
    Workspace::WorkflowRun.from_h("id" => "wr_s", "workspace" => "app", "state" => "running", "current" => "a",
      "definition" => {"steps" => [{"id" => "a"}]},
      "steps" => {"a" => {"state" => "skipped", "attempts" => [], "skip" => {"reason" => "r", "since" => "2026-01-02T03:00:00Z"}}})
  end

  it "reaches the not_running row, which recovers nothing" do
    row = sweep.call(run: "wr_s", dry_run: true).first

    expect(row).to include("outcome" => "nothing", "reason" => "not_running")
    expect(row["message"]).to include("(skipped)")
  end
end
