require "spec_helper"

RSpec.describe Workspace::BundleSettings do
  def plan(current, wanted, recorded = {}, repair: true, interrupted: false)
    described_class.plan(current: deep_freeze(current), wanted: deep_freeze(wanted), recorded: deep_freeze(recorded), repair: repair, interrupted: interrupted)
  end

  def undo(current, recorded)
    described_class.undo(current: deep_freeze(current), recorded: deep_freeze(recorded))
  end

  def deep_freeze(value)
    case value
    when Hash then value.each_value { |inner| deep_freeze(inner) }
    when Array then value.each { |inner| deep_freeze(inner) }
    end
    value.freeze
  end

  def owned(*values) = {"values" => values, "ownership" => "owned"}

  def shared(*values) = {"values" => values, "ownership" => "shared"}

  def test_key(value) = {"commands" => {"test" => value}}

  def outcomes(result) = result.rows.to_h { |row| [row.key, row.outcome] }

  describe ".plan" do
    it "sets a key that isn't there, beside what the person has" do
      result = plan({"hooks" => {}, "commands" => {"lint" => "mine"}}, test_key("bin/test"))
      row = result.rows.first
      expect(row).to have_attributes(key: "commands.test", outcome: :set, old: nil, new: "bin/test", wanted: "bin/test", ownership: "owned", values: ["bin/test"])
      expect(result.settings).to eq("hooks" => {}, "commands" => {"lint" => "mine", "test" => "bin/test"})
      expect(result).to be_change
    end

    it "sets a false value, and leaves a person's false alone" do
      expect(plan({}, {"notes" => {"instructions" => false}}).settings).to eq("notes" => {"instructions" => false})
      result = plan({"notes" => {"instructions" => false}}, {"notes" => {"instructions" => true}})
      expect(result.rows.first).to have_attributes(outcome: :kept, old: false, new: false, wanted: true)
    end

    it "takes a null value or parent for a key that isn't there, and a null in the bundle for a key it doesn't hold" do
      expect(plan(test_key(nil), test_key("a")).settings).to eq(test_key("a"))
      expect(plan({"commands" => nil}, test_key("a")).settings).to eq(test_key("a"))
      expect(plan({}, test_key(nil)).rows).to be_empty
    end

    it "is unchanged for a value the bundle wrote" do
      result = plan(test_key("a"), test_key("a"), {"commands.test" => owned("a")})
      expect(result.rows.first).to have_attributes(outcome: :unchanged, old: "a", new: "a", ownership: "owned", values: ["a"])
      expect(result).not_to be_change
      expect(result.settings).to eq(test_key("a"))
    end

    it "shares a value that was already there and the same, and goes on sharing it" do
      first = plan(test_key("a"), test_key("a"))
      expect(first.rows.first).to have_attributes(outcome: :shared, ownership: "shared", values: ["a"])
      expect(first).not_to be_change
      again = plan(test_key("a"), test_key("a"), first.installed_record)
      expect(again.installed_record).to eq(first.installed_record)
    end

    it "shares the bundle's new value when the person had already changed the key to it" do
      result = plan(test_key("b"), test_key("b"), {"commands.test" => owned("a")})
      expect(result.rows.first).to have_attributes(outcome: :shared, ownership: "shared", values: ["b"])
    end

    it "replaces a value the bundle wrote, listing the new one first" do
      result = plan(test_key("a"), test_key("b"), {"commands.test" => owned("a")})
      expect(result.rows.first).to have_attributes(outcome: :set, old: "a", new: "b", ownership: "owned", values: ["b", "a"])
      expect(result.settings).to eq(test_key("b"))
    end

    it "keeps a different value the person had, and doesn't list it" do
      result = plan(test_key("mine"), test_key("a"))
      expect(result.rows.first).to have_attributes(outcome: :kept, old: "mine", new: "mine", wanted: "a", ownership: nil, values: [])
      expect(result.settings).to eq(test_key("mine"))
      expect(result.installing_record).to eq({})
      expect(result.installed_record).to eq({})
    end

    it "keeps a value the person changed, with the record as it was" do
      recorded = {"commands.test" => owned("a")}
      result = plan(test_key("mine"), test_key("b"), recorded)
      expect(outcomes(result)).to eq("commands.test" => :kept)
      expect(result.settings).to eq(test_key("mine"))
      expect(result.installed_record).to eq(recorded)
    end

    it "keeps a shared value when the bundle moves on, since the bundle never wrote it" do
      result = plan(test_key("a"), test_key("b"), {"commands.test" => shared("a")})
      expect(result.rows.first).to have_attributes(outcome: :kept, old: "a", wanted: "b", ownership: "shared")
      expect(result.settings).to eq(test_key("a"))
    end

    it "compares a list as one value" do
      wanted = {"start" => {"copy_files" => [".env", "b"]}}
      key = "start.copy_files"
      expect(outcomes(plan({"start" => {"copy_files" => [".env"]}}, wanted))).to eq(key => :kept)
      expect(outcomes(plan({"start" => {"copy_files" => [".env", "b"]}}, wanted))).to eq(key => :shared)
      result = plan({"start" => {"copy_files" => [".env"]}}, wanted, {key => owned([".env"])})
      expect(result.settings).to eq(wanted)
      expect(result.rows.first.values).to eq([[".env", "b"], [".env"]])
    end

    it "keeps a value that stands where the bundle needs a mapping, or a mapping where it has a value" do
      blocked = plan({"commands" => "x"}, test_key("x"), {"commands.test" => owned("x")})
      expect(blocked.rows.first).to have_attributes(outcome: :kept, old: "x", new: "x", wanted: "x")
      expect(blocked.settings).to eq("commands" => "x")
      expect(outcomes(plan({"commands" => ["x"]}, test_key("x")))).to eq("commands.test" => :kept)
      expect(outcomes(plan(test_key({"deep" => 1}), test_key("x")))).to eq("commands.test" => :kept)
    end

    describe "a recorded key that is gone" do
      [["owned", "owned"], ["shared", "shared"]].each do |name, ownership|
        it "is written again with repair when it was #{name}" do
          result = plan({}, test_key("b"), {"commands.test" => {"values" => ["a"], "ownership" => ownership}})
          expect(result.rows.first).to have_attributes(outcome: :set, old: nil, new: "b", ownership: "owned")
        end

        it "stays gone without repair, also the next time, when it was #{name}" do
          recorded = {"commands.test" => {"values" => ["a"], "ownership" => ownership}}
          result = plan({}, test_key("b"), recorded, repair: false)
          expect(result.rows.first).to have_attributes(outcome: :absent, old: nil, new: nil, wanted: "b")
          expect(result.settings).to eq({})
          expect(result.installed_record).to eq(recorded)
        end
      end

      it "doesn't stop a key that is new in the bundle from being written without repair" do
        expect(plan({}, test_key("a"), repair: false).settings).to eq(test_key("a"))
      end
    end

    describe "a recorded key the bundle no longer holds" do
      it "is unset while it holds the bundle's value, and stays listed until that is done" do
        result = plan(test_key("a").merge("hooks" => {}), {}, {"commands.test" => owned("a")})
        expect(result.rows.first).to have_attributes(outcome: :unset, old: "a", new: nil, wanted: nil, ownership: "owned")
        expect(result.settings).to eq("hooks" => {})
        expect(result.installing_record).to eq("commands.test" => owned("a"))
        expect(result.installed_record).to eq({})
      end

      it "is kept when the person changed it or had it already, and is listed no more" do
        [owned("a"), shared("mine")].each do |entry|
          result = plan(test_key("mine"), {}, {"commands.test" => entry})
          expect(result.rows.first).to have_attributes(outcome: :kept, old: "mine", new: "mine")
          expect(result.settings).to eq(test_key("mine"))
          expect(result.installed_record).to eq({})
        end
      end

      it "is absent when it is gone already" do
        result = plan({}, {}, {"commands.test" => owned("a")})
        expect(outcomes(result)).to eq("commands.test" => :absent)
        expect(result).not_to be_change
      end

      it "gives way to a key below it" do
        result = plan({"commands" => "a"}, test_key("b"), {"commands" => owned("a")})
        expect(outcomes(result)).to eq("commands" => :unset, "commands.test" => :set)
        expect(result.settings).to eq(test_key("b"))
      end
    end

    it "prunes only the parents an unset leaves empty" do
      current = {"workflows" => {"by_ref" => {"github_pr" => "x"}, "packs" => ["p"]}, "agent" => {"commands" => {"claude" => "c"}}, "layouts" => {}}
      result = plan(current, {}, {"workflows.by_ref.github_pr" => owned("x"), "agent.commands.claude" => owned("c")})
      expect(result.settings).to eq("workflows" => {"packs" => ["p"]}, "layouts" => {})
    end

    it "sorts the rows by key" do
      result = plan({}, {"notes" => {"instructions" => true}, "commands" => {"test" => "a"}}, {"dev.command" => owned("x")})
      expect(result.rows.map(&:key)).to eq(%w[commands.test dev.command notes.instructions])
    end

    describe "after an interrupted install" do
      it "takes a key that was written for the bundle's, not for a shared one" do
        installing = plan({}, test_key("a")).installing_record
        result = plan(test_key("a"), test_key("a"), installing)
        expect(result.rows.first).to have_attributes(outcome: :unchanged, ownership: "owned")
      end

      it "finishes a change whichever of the listed values is there" do
        installing = plan(test_key("a"), test_key("b"), {"commands.test" => owned("a")}).installing_record
        %w[a b].each do |there|
          result = plan(test_key(there), test_key("b"), installing)
          expect(result.settings).to eq(test_key("b"))
          expect(result.installed_record).to eq("commands.test" => owned("b"))
        end
      end

      it "writes a missing key without repair, unless it was planned to stay out" do
        taken_out = plan({}, test_key("b"), {"commands.test" => owned("a")}, repair: false).installing_record
        expect(taken_out).to eq("commands.test" => owned("a").merge("absent" => true))

        again = plan({}, test_key("b"), taken_out, repair: false, interrupted: true)
        expect(outcomes(again)).to eq("commands.test" => :absent)
        expect(again.installing_record).to eq(taken_out)
        expect(again.installed_record).to eq("commands.test" => owned("a"))
        expect(outcomes(plan({}, test_key("b"), {"commands.test" => owned("a")}, repair: false, interrupted: true))).to eq("commands.test" => :set)
      end

      it "writes a key that was planned to stay out with repair, and marks it no more" do
        result = plan({}, test_key("b"), {"commands.test" => owned("a").merge("absent" => true)}, repair: true, interrupted: true)
        expect(outcomes(result)).to eq("commands.test" => :set)
        expect(result.installing_record).to eq("commands.test" => owned("b", "a"))
      end

      it "still lists every earlier value when the bundle changes again" do
        result = plan(test_key("a"), test_key("c"), {"commands.test" => owned("b", "a")})
        expect(result.installing_record).to eq("commands.test" => owned("c", "b", "a"))
      end
    end
  end

  describe ".undo" do
    let(:start) { {"hooks" => {"post_launch" => "x"}, "commands" => {"lint" => "mine", "test" => "same"}, "dev" => {"command" => "other"}} }
    let(:wanted) do
      {"commands" => {"lint" => "theirs", "test" => "same"}, "dev" => {"command" => "other"},
       "start" => {"copy_files" => [".env"]}, "workflows" => {"by_ref" => {"github_pr" => "x"}}}
    end

    it "gives back the starting settings after a plan, from either record" do
      result = plan(start, wanted)
      [result.installing_record, result.installed_record].each do |recorded|
        expect(undo(result.settings, recorded).settings).to eq(start)
        expect(undo(start, recorded).settings).to eq(start)
      end
    end

    it "unsets the bundle's, keeps shared and changed values, and names what is gone" do
      recorded = {"a.one" => owned("1"), "a.two" => owned("2"), "b" => shared("3"), "c" => owned("4")}
      result = undo({"a" => {"one" => "1", "two" => "edited"}, "b" => "3"}, recorded)
      expect(outcomes(result)).to eq("a.one" => :unset, "a.two" => :kept, "b" => :kept, "c" => :absent)
      expect(result.settings).to eq("a" => {"two" => "edited"}, "b" => "3")
    end

    it "takes back any value an interrupted install listed" do
      %w[a b].each { |there| expect(undo(test_key(there), {"commands.test" => owned("b", "a")}).settings).to eq({}) }
    end

    it "leaves a value alone that took the place of the key's mapping" do
      result = undo({"commands" => "a"}, {"commands.test" => owned("a")})
      expect(outcomes(result)).to eq("commands.test" => :kept)
      expect(result.settings).to eq("commands" => "a")
    end
  end
end
