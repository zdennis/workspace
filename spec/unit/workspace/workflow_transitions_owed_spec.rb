require "spec_helper"

# An alert a change owed and its process never sent: `.owed_due?` and the `:owed` wake.
RSpec.describe Workspace::WorkflowTransitions, ".owed_due?" do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:window) { described_class::DELIVERY_WINDOW }

  def alert(ago:, kind: "alert", claimed_ago: nil)
    {"kind" => kind, "key" => "wr_1/build/finished", "since" => (now - ago).utc.iso8601(3), "claimed_at" => claimed_ago && (now - claimed_ago).utc.iso8601(3)}
  end

  def run_hash(owed, **fields)
    {"id" => "wr_1", "workspace" => "app", "state" => "waiting", "current" => "build", "reason" => nil, "definition" => {"steps" => [{"id" => "build"}]},
     "steps" => {"build" => {"state" => "passed", "attempts" => [{"n" => 1}]}}, "owed" => owed}.merge(fields.transform_keys(&:to_s))
  end

  it "wakes :owed for a run whose alert is past the delivery window and unclaimed" do
    run = run_hash([alert(ago: window + 1)])

    expect(described_class.owed_due?(run, now)).to be(true)
    expect(described_class.wakeable?(run, now)).to eq(:owed)
    expect(described_class.step_wake(run, now)&.first).to eq(:owed)
  end

  it "wakes :owed for a review inbox item past the delivery window" do
    expect(described_class.wakeable?(run_hash([alert(ago: window + 1, kind: "inbox")]), now)).to eq(:owed)
  end

  it "does not wake for an alert inside the window, one freshly claimed, a line entry or an older file" do
    [[alert(ago: window - 1)], [alert(ago: window + 1, claimed_ago: 10)], [alert(ago: window + 1, kind: "line")], nil].each do |owed|
      run = run_hash(owed)

      expect(described_class.owed_due?(run, now)).to be(false)
      expect(described_class.wakeable?(run, now)).to be_nil
    end
  end

  it "wakes a paused run for nothing, its alert left to the sweep" do
    expect(described_class.wakeable?(run_hash([alert(ago: window + 1)], paused: {"by" => "person"}), now)).to be_nil
  end
end
