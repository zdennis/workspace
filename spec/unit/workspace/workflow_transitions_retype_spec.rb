require "spec_helper"

# A step line owed past the delivery window whose typing never began: `.retype` and the `:retype` wake.
RSpec.describe Workspace::WorkflowTransitions, ".retype" do
  let(:now) { Time.utc(2026, 11, 10, 12, 0, 0) }
  let(:window) { described_class::DELIVERY_WINDOW }
  let(:long_ago) { (now - window - 60).utc.iso8601(3) }
  let(:line) { {"step" => "build", "attempt" => 1, "workspace" => "app", "pane" => "%3", "text" => "Do build.", "fresh" => false} }

  def entry(**fields)
    {"kind" => "line", "key" => "build.1", "since" => long_ago, "claimed_at" => nil, "claim" => 1, "line" => line}.merge(fields.transform_keys(&:to_s))
  end

  def run_hash(attempt: {}, owed: [entry], **fields)
    {"id" => "wr_1", "workspace" => "app", "state" => "running", "current" => "build", "pane" => "%3", "reason" => nil,
     "definition" => {"steps" => [{"id" => "build"}]},
     "steps" => {"build" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => long_ago, "delivery" => "delivering"}.merge(attempt)]}},
     "owed" => owed}.merge(fields.transform_keys(&:to_s))
  end

  it "answers the entry of a delivering, unmarked attempt past the window whose entry is due, and wakes :retype" do
    run = run_hash

    expect(described_class.retype(run, now)).to eq(entry)
    expect(described_class.wakeable?(run, now)).to eq(:retype)
  end

  it "answers nil for a paused, parked or ended run" do
    expect(described_class.retype(run_hash(paused: {"by" => "person"}), now)).to be_nil
    expect(described_class.retype(run_hash(parked: {"expires_at" => (now + 60).utc.iso8601}), now)).to be_nil
    %w[completed failed cancelled].each { |state| expect(described_class.retype(run_hash(state: state), now)).to be_nil }
  end

  it "answers nil for a step that is not running or holds a reason" do
    checking = run_hash.tap { |run| run["steps"]["build"]["state"] = "checking" }

    expect(described_class.retype(checking, now)).to be_nil
    expect(described_class.retype(run_hash(reason: {"code" => "waiting_you"}), now)).to be_nil
  end

  it "answers nil for an attempt that is not delivering, is marked typing_at, or is still within the window" do
    expect(described_class.retype(run_hash(attempt: {"delivery" => nil}), now)).to be_nil
    expect(described_class.retype(run_hash(attempt: {"typing_at" => long_ago}), now)).to be_nil
    expect(described_class.retype(run_hash(attempt: {"delivering_since" => (now - 10).utc.iso8601(3)}), now)).to be_nil
  end

  it "answers nil for an entry not yet due, one claimed within the window, or one for another attempt" do
    expect(described_class.retype(run_hash(owed: [entry(since: (now - 10).utc.iso8601(3))]), now)).to be_nil
    expect(described_class.retype(run_hash(owed: [entry(claimed_at: (now - 10).utc.iso8601(3))]), now)).to be_nil
    expect(described_class.retype(run_hash(owed: [entry(key: "build.2")]), now)).to be_nil
  end

  it "answers the entry again once its claim is older than the window" do
    claimed = entry(claimed_at: long_ago, claim: 2, tries: 1)

    expect(described_class.retype(run_hash(owed: [claimed]), now)).to eq(claimed)
  end

  it "stops at the tries limit, so the sweep's idle path stops the step for a person" do
    limit = described_class::REDELIVER_BACKOFF.size

    expect(described_class.retype(run_hash(owed: [entry(tries: limit - 1)]), now)).not_to be_nil
    expect(described_class.retype(run_hash(owed: [entry(tries: limit)]), now)).to be_nil
    expect(described_class.wakeable?(run_hash(owed: [entry(tries: limit)]), now)).to be_nil
  end

  it "answers nil for an entry with no line to type" do
    expect(described_class.retype(run_hash(owed: [entry(line: nil)]), now)).to be_nil
  end

  it "answers nil for an older run file, which owes nothing" do
    older = run_hash.tap { |run| run.delete("owed") }

    expect(described_class.retype(older, now)).to be_nil
    expect(described_class.wakeable?(older, now)).to be_nil
  end

  it "wakes a fan_out sibling off the cursor for :retype, read on its own step" do
    run = run_hash(owed: [entry(key: "test.1", line: line.merge("step" => "test"))]).tap do |hash|
      hash["definition"]["steps"] = [{"id" => "build", "group" => "checks"}, {"id" => "test", "group" => "checks"}]
      hash["steps"]["build"]["attempts"].first.delete("delivery")
      hash["steps"]["test"] = {"state" => "running", "attempts" => [{"n" => 1, "started_at" => long_ago, "delivery" => "delivering"}]}
    end

    cause, view = described_class.step_wake(run, now)

    expect(described_class::SIBLING_WAKES).to include(:retype)
    expect(cause).to eq(:retype)
    expect(view["current"]).to eq("test")
  end
end
