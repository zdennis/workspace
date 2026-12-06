require "spec_helper"

RSpec.describe Workspace::CaptureText do
  def self.armor(text) = [text].pack("m0").tr("+/", "-_").delete("=")

  it "leaves Module#hash alone so the module can be a hash key" do
    expect({described_class => 1}[described_class]).to eq(1)
  end

  describe ".lines" do
    it "scrubs invalid UTF-8" do
      result = described_class.lines("ok \xFF bad\nnext".b)
      expect(result.map(&:valid_encoding?)).to all(be true)
      expect(result.first).to start_with("ok ")
    end

    it "drops trailing empty lines but keeps inner ones" do
      expect(described_class.lines("a\n\nb\n\n\n")).to eq(["a", "", "b"])
    end

    it "gives no lines for nil or blank input" do
      expect(described_class.lines(nil)).to eq([])
      expect(described_class.lines("\n\n")).to eq([])
    end
  end

  describe ".cap" do
    it "returns everything untruncated when within the caps" do
      expect(described_class.cap(%w[a b c], max_lines: 10)).to eq([%w[a b c], false])
    end

    it "keeps the tail of the line cap and sets truncated" do
      expect(described_class.cap(%w[a b c d], max_lines: 2)).to eq([%w[c d], true])
    end

    it "keeps the tail of the byte cap and sets truncated" do
      big = "x" * 100_000
      kept, truncated = described_class.cap([big, big, big, "end"])
      expect(truncated).to be true
      expect(kept.last).to eq("end")
      expect(kept.size).to be < 4
      expect(JSON.generate(kept).bytesize).to be <= described_class::MAX_BYTES
    end

    it "cuts one over-long line to its tail at a character boundary so it fits" do
      line = "head" + ("é" * described_class::MAX_BYTES) + "tail"
      kept, truncated = described_class.cap([line])
      expect(truncated).to be true
      expect(kept.size).to eq(1)
      expect(kept.first).to end_with("tail")
      expect(kept.first).not_to start_with("head")
      expect(kept.first.valid_encoding?).to be true
      expect(JSON.generate(kept).bytesize).to be <= described_class::MAX_BYTES
    end

    it "fits an over-long line that JSON-escapes to more bytes" do
      line = "\n\"" * described_class::MAX_BYTES
      kept, = described_class.cap([line])
      expect(kept.first).not_to be_empty
      expect(JSON.generate(kept).bytesize).to be <= described_class::MAX_BYTES
    end

    it "never returns no lines for a non-empty screen" do
      kept, = described_class.cap(["x" * (described_class::MAX_BYTES * 2)])
      expect(kept.size).to eq(1)
    end

    it "returns an empty untruncated result for an empty screen" do
      expect(described_class.cap([])).to eq([[], false])
    end
  end

  describe "cursor" do
    it "round trips the pane id and the lines' hash" do
      cursor = described_class.cursor("%7", %w[a b])
      expect(cursor).to start_with("c1.")
      expect(described_class.decode(cursor)).to eq(pane: "%7", hash: described_class.digest(%w[a b]))
    end

    it "hashes 16 hex characters of the emitted lines" do
      expect(described_class.digest(%w[a b])).to match(/\A\h{16}\z/)
      expect(described_class.digest(%w[a b])).not_to eq(described_class.digest(%w[a b c]))
    end

    it "hashes the capped lines, not the raw capture" do
      raw = %w[a b c d]
      capped, = described_class.cap(raw, max_lines: 2)
      expect(described_class.decode(described_class.cursor("%1", capped))[:hash]).to eq(described_class.digest(%w[c d]))
    end

    {
      "a bad prefix" => "x9.abcd",
      "bad base64" => "c1.!!!not base64!!!",
      "bad JSON" => "c1.#{armor("not json")}",
      "JSON of the wrong shape" => "c1.#{armor("[1]")}",
      "a missing hash" => "c1.#{armor('{"p":"%1"}')}"
    }.each do |name, cursor|
      it "raises a usage error for #{name}" do
        expect { described_class.decode(cursor) }.to raise_error(Workspace::UsageError) { |e| expect(e.code).to eq("usage") }
      end
    end

    {
      "a non-pane id" => '{"p":"evil","h":"0123456789abcdef"}',
      "a pane with invalid UTF-8" => "{\"p\":\"%1\xFF\",\"h\":\"0123456789abcdef\"}".b,
      "a non-string pane" => '{"p":7,"h":"0123456789abcdef"}',
      "a short hash" => '{"p":"%1","h":"abc"}'
    }.each do |name, json|
      it "raises a usage error for #{name}" do
        expect { described_class.decode("c1.#{[json].pack("m0").tr("+/", "-_").delete("=")}") }.to raise_error(Workspace::UsageError)
      end
    end

    it "raises a usage error for nil" do
      expect { described_class.decode(nil) }.to raise_error(Workspace::UsageError)
    end
  end

  describe ".diff" do
    it "resets, not appends, a short old screen that shifted its top (alt-screen redraw)" do
      old = (1..24).map { |i| "l#{i}" }
      new = (2..25).map { |i| "l#{i}" }
      expect(described_class.diff(old, new, full: false)).to eq(reset: new)
      expect(described_class.diff(old, new, full: true)).to eq(append: ["l25"])
    end

    it "appends below a short old screen without a scroll" do
      expect(described_class.diff(%w[a b c], %w[a b c d], full: false)).to eq(append: %w[d])
    end
    it "is nil for an unchanged screen" do
      expect(described_class.diff(%w[a b], %w[a b], full: true)).to be_nil
    end

    it "appends lines added below without scrolling" do
      expect(described_class.diff(%w[a b c], %w[a b c d e], full: true)).to eq(append: %w[d e])
    end

    it "appends only the new lines when the top scrolled off" do
      expect(described_class.diff(%w[a b c d e], %w[c d e f g], full: true)).to eq(append: %w[f g])
    end

    it "uses the smallest scroll that fits" do
      expect(described_class.diff(%w[a a a a], %w[a a a a b], full: true)).to eq(append: %w[b])
    end

    it "resets on a redraw" do
      expect(described_class.diff(%w[a b c], %w[x y z], full: true)).to eq(reset: %w[x y z])
    end

    it "resets on a shrink" do
      expect(described_class.diff(%w[a b c], %w[c], full: true)).to eq(reset: %w[c])
    end

    it "resets on a clear" do
      expect(described_class.diff(["x", "y", "$ "], ["$ "], full: true)).to eq(reset: ["$ "])
    end

    it "resets when the screen is erased" do
      expect(described_class.diff(%w[a b], [], full: true)).to eq(reset: [])
    end

    it "resets on a one-line accidental overlap" do
      expect(described_class.diff(["a", "b", "$ "], ["$ ", "p", "q"], full: true)).to eq(reset: ["$ ", "p", "q"])
    end

    it "resets on a two-line accidental overlap with a longer old screen" do
      expect(described_class.diff(%w[a b c d], %w[c d p q], full: true)).to eq(reset: %w[c d p q])
    end

    it "appends to a one-line old screen that a two-line new screen extends" do
      expect(described_class.diff(["$ "], ["$ ", "ls"], full: true)).to eq(append: ["ls"])
    end

    it "appends everything to an empty old screen" do
      expect(described_class.diff([], %w[a b], full: true)).to eq(append: %w[a b])
    end

    it "resets when the new screen is shorter even if it overlaps" do
      expect(described_class.diff(%w[a b c d], %w[c d e], full: true)).to eq(reset: %w[c d e])
    end
  end
end
