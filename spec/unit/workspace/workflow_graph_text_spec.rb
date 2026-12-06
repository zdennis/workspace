require "spec_helper"

RSpec.describe Workspace::WorkflowGraphText do
  describe ".node_title" do
    it "is the title alone for a node with no origin and no state" do
      expect(described_class.node_title({"title" => "Plan", "annotations" => {}})).to eq("Plan")
    end

    it "names the extends: parent a step came from" do
      expect(described_class.node_title({"title" => "Research", "annotations" => {"origin" => "rpiv"}})).to eq("Research (from rpiv)")
    end

    it "puts the origin before a run's state" do
      node = {"title" => "Implement", "annotations" => {"origin" => "rpiv"}, "state" => "passed", "passes" => 3, "attempts" => 3}
      expect(described_class.node_title(node)).to eq("Implement (from rpiv) [passed x3]")
    end

    it "adds a skipped state" do
      expect(described_class.node_title({"title" => "Lint", "annotations" => {}, "state" => "skipped", "passes" => 0, "attempts" => 0})).to eq("Lint [skipped]")
    end

    describe ".mark_for" do
      {"current" => "▶", "passed" => "✓", "failed" => "✗", "waiting" => "◆", "pending" => "·", "skipped" => "-"}.each do |state, mark|
        it "marks #{state} as #{mark}" do
          expect(described_class.mark_for(state)).to eq(mark)
        end
      end

      it "has no mark for a node without a state or with an unknown one" do
        expect(described_class.mark_for(nil)).to be_nil
        expect(described_class.mark_for("running")).to be_nil
      end

      # Each mark's codepoint, with its East Asian Width class copied by hand from Unicode's EastAsianWidth.txt
      # (N neutral, A ambiguous, Na narrow). W and F would be two columns in every terminal and break the boxes,
      # so a new or changed mark must be looked up there and added here with its class.
      width_classes = {0x2713 => "N", 0x2717 => "N", 0x25B6 => "A", 0x25C6 => "A", 0x00B7 => "A", 0x002D => "Na"}

      it "uses only marks whose codepoints are listed with a one-column width class" do
        expect(described_class::MARKS.values.map { |mark| mark.codepoints }).to all(have_attributes(size: 1))
        expect(described_class::MARKS.values.map(&:ord)).to match_array(width_classes.keys)
        expect(width_classes.values).to all(satisfy { |width_class| !%w[W F].include?(width_class) })
      end

      it "has exactly the marks whose classes are held above" do
        expect(described_class::MARKS.values).to match_array(%w[✓ ✗ ▶ ◆ · -])
      end
    end
  end
end
