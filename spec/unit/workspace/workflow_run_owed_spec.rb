require "spec_helper"

RSpec.describe Workspace::WorkflowRun, "#owed" do
  let(:entry) { {"kind" => "alert", "key" => "wr_1/a/gate", "since" => "2026-10-04T12:00:00Z"} }

  def run(owed) = described_class.from_h({"id" => "wr_1", "owed" => owed})

  it "leaves out items that are not Hashes, so a settle never meets one" do
    expect(run([1, entry, "x", nil]).owed).to eq([entry])
  end

  it "is empty with no owed list or one that is not an Array" do
    expect(described_class.from_h({"id" => "wr_1"}).owed).to eq([])
    expect(run("junk").owed).to eq([])
  end
end
