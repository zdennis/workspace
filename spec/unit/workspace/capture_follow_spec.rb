require "spec_helper"

RSpec.describe Workspace::CaptureFollow do
  let(:flushing_output) do
    Class.new(StringIO) do
      attr_reader :flushes

      def flush
        @flushes = (@flushes || 0) + 1
        self
      end
    end
  end
  let(:output) { flushing_output.new }
  let(:sessions) { ["app"] }
  let(:details) { [{id: "%7", window: 1, index: 0}] }
  let(:pane) { {id: "%7", window: 1, index: 0, kind: "claude", state: "working"} }
  let(:sleeps) { [] }
  let(:sleeper) { ->(seconds) { sleeps << seconds } }

  def screen(*lines) = lines.map { |line| "#{line}\n" }.join

  def follow(captures, lines: 5, since: nil, interval: 1.0, sleeper: self.sleeper, tmux: nil, polls: captures.size)
    tmux ||= FakeTmux.new(sessions: sessions, details: details, captures: captures)
    described_class.new(tmux: tmux, output: output, sleeper: sleeper)
      .call(session_name: "app", pane: pane, lines: lines, interval: interval, since: since, max_polls: polls)
    records
  end

  def records = output.string.lines.map { |line| JSON.parse(line) }

  def cursor(lines) = Workspace::CaptureText.cursor("%7", lines)

  describe "the first message" do
    it "is the capped tail with reset true when no --since is given" do
      result = follow([screen("a", "b")])

      expect(result).to eq([{"type" => "lines", "pane" => {"id" => "%7", "window" => 1, "index" => 0, "kind" => "claude", "state" => "working"},
                             "seq" => 1, "text" => ["a", "b"], "reset" => true, "truncated" => false, "cursor" => cursor(["a", "b"])}])
    end

    it "is the tail with reset true after a --since for this pane whose screen has changed" do
      result = follow([screen("a", "b", "c")], since: cursor(["a", "b"]))

      expect(result.map { |r| r.values_at("seq", "text", "reset") }).to eq([[1, ["a", "b", "c"], true]])
    end

    it "is nothing after a matching --since, and the next change is an append with reset false" do
      result = follow([screen("a", "b"), screen("a", "b", "c")], since: cursor(["a", "b"]))

      expect(result.map { |r| r.values_at("seq", "text", "reset", "cursor") }).to eq([[1, ["c"], false, cursor(["a", "b", "c"])]])
    end

    it "hashes the --lines window, so a cursor from another window mismatches and gives a reset tail" do
      hundred = (1..100).map { |n| "line #{n}" }
      result = follow([hundred.map { |l| "#{l}\n" }.join], lines: 50, since: cursor(hundred))

      expect(result.first.values_at("text", "reset", "cursor")).to eq([hundred.last(50), true, cursor(hundred.last(50))])
    end

    it "refuses a --since for another pane as a usage error" do
      other = Workspace::CaptureText.cursor("%8", ["a"])

      expect { follow([screen("a")], since: other) }.to raise_error(Workspace::UsageError) { |e| expect(e.code).to eq("usage") }
      expect(output.string).to eq("")
    end

    it "refuses a malformed --since as a usage error" do
      expect { follow([screen("a")], since: "nope") }.to raise_error(Workspace::UsageError) { |e| expect(e.code).to eq("usage") }
    end
  end

  describe "later polls" do
    it "sends only the new lines with reset false on an append" do
      result = follow([screen("a", "b"), screen("a", "b", "c", "d")])

      expect(result.last.values_at("seq", "text", "reset", "truncated", "cursor")).to eq([2, ["c", "d"], false, false, cursor(["a", "b", "c", "d"])])
    end

    it "sends only the new lines with reset false when a full window scrolls" do
      result = follow([screen("a", "b", "c", "d"), screen("b", "c", "d", "e")], lines: 4)

      expect(result.last.values_at("text", "reset")).to eq([["e"], false])
    end

    it "sends the screen with reset true on a redraw" do
      result = follow([screen("a", "b", "c"), screen("x", "y", "z")])

      expect(result.last.values_at("text", "reset")).to eq([["x", "y", "z"], true])
    end

    it "sends the screen with reset true on a shrink" do
      result = follow([screen("a", "b", "c"), screen("c")])

      expect(result.last.values_at("text", "reset")).to eq([["c"], true])
    end

    it "sends the screen with reset true on a clear" do
      result = follow([screen("x", "y", "$ "), screen("$ ")])

      expect(result.last.values_at("text", "reset")).to eq([["$ "], true])
    end

    it "sends a reset, not an append, when a short screen is redrawn with its last lines on top" do
      result = follow([screen("a", "b", "c"), screen("b", "c", "d")], lines: 5)

      expect(result.last.values_at("text", "reset")).to eq([["b", "c", "d"], true])
    end

    it "sends nothing while the screen is unchanged" do
      result = follow([screen("a"), screen("a"), screen("a")])

      expect(result.size).to eq(1)
      expect(sleeps).to eq([1.0, 1.0])
    end

    it "sends output that pushes the screen past the byte cap as a capped reset with truncated true" do
      big = "x" * 200_000
      result = follow([screen("a", big), screen("a", big, big)], lines: 10)

      expect(result.last.values_at("text", "reset", "truncated")).to eq([[big], true, true])
    end

    it "sends a reset when the byte cap drops head lines from a screen shorter than --lines" do
      big = ->(c) { c * 50_000 }
      first = %w[a b c d e].map(&big)
      result = follow([screen(*first), screen(*first, big.call("f"))], lines: 100)

      expect(result.last["reset"]).to eq(true)
      client = result.last["text"]
      expect(Workspace::CaptureText.digest(client)).to eq(Workspace::CaptureText.decode(result.last["cursor"])[:hash])
    end

    it "keeps every message within the line and byte caps" do
      big = "y" * 100_000
      result = follow([screen(*Array.new(8) { |n| "#{big}#{n}" }), screen(*Array.new(9) { |n| "#{big}#{n}" })], lines: 10)

      result.each do |record|
        expect(record["text"].size).to be <= 10
        expect(JSON.generate(record["text"]).bytesize).to be <= Workspace::CaptureText::MAX_BYTES
      end
    end

    it "flushes every line it writes" do
      follow([screen("a"), screen("a", "b")])

      expect(output.flushes).to eq(2)
    end

    it "skips a poll whose read fails while the pane is still listed" do
      result = follow([screen("a"), nil, screen("a", "b")])

      expect(result.map { |r| r.values_at("type", "text") }).to eq([["lines", ["a"]], ["lines", ["b"]]])
    end

    it "raises an interval below the floor to 0.25 seconds" do
      follow([screen("a"), screen("a")], interval: 0.1)

      expect(sleeps).to eq([0.25])
    end
  end

  describe "endings" do
    it "ends with pane_gone and the last emitted cursor when the pane is no longer listed" do
      tmux = FakeTmux.new(sessions: sessions, details: details, captures: [screen("a"), nil])
      result = follow([], tmux: tmux, polls: nil, sleeper: ->(_) { tmux.details = [{id: "%9", window: 0, index: 0}] })

      expect(result.last).to eq("type" => "follow_ended", "pane" => result.first["pane"], "reason" => "pane_gone", "cursor" => cursor(["a"]))
    end

    it "ends with session_gone when the session is no longer listed" do
      tmux = FakeTmux.new(sessions: sessions, details: details, captures: [screen("a"), nil])
      result = follow([], tmux: tmux, polls: nil, sleeper: ->(_) { sessions.clear })

      expect(result.last.values_at("type", "reason", "cursor")).to eq(["follow_ended", "session_gone", cursor(["a"])])
    end

    it "asks for sessions strictly and does not end session_gone when listing them fails" do
      tmux = FakeTmux.new(sessions: sessions, sessions_error: Workspace::Error.new("tmux list-sessions failed"), details: details, captures: [screen("a"), nil, nil])
      result = follow([], tmux: tmux, polls: 3)

      expect(result.map { |r| r["type"] }).to eq(["lines"])
      expect(tmux.sessions_strict_args).to eq([true, true])
    end

    it "ends with interrupted and a null cursor on Interrupt before the --since cursor is read" do
      allow(Workspace::CaptureText).to receive(:decode).and_raise(Interrupt)
      result = follow([screen("a")], since: "x")

      expect(result).to eq([{"type" => "follow_ended", "pane" => JSON.parse(JSON.generate(pane)), "reason" => "interrupted", "cursor" => "x"}])
    end

    it "ends with interrupted and a null cursor on Interrupt before any state exists and no --since" do
      allow(Workspace::CaptureText).to receive(:cap).and_raise(Interrupt)
      result = follow([screen("a")])

      expect(result.last.values_at("reason", "cursor")).to eq(["interrupted", nil])
    end

    it "ends with interrupted and the last cursor on Interrupt" do
      result = follow([screen("a")], polls: nil, sleeper: ->(_) { raise Interrupt })

      expect(result.last.values_at("type", "reason", "cursor")).to eq(["follow_ended", "interrupted", cursor(["a"])])
    end

    it "ends with interrupted on TERM's default SignalException" do
      result = follow([screen("a")], polls: nil, sleeper: ->(_) { raise SignalException, "TERM" })

      expect(result.last.values_at("reason")).to eq(["interrupted"])
    end

    it "keeps polling when the pane listing comes back empty, as a failed tmux read does" do
      details.clear
      result = follow([screen("a"), nil, screen("a", "b")])

      expect(result.map { |r| r["type"] }).to eq(["lines", "lines"])
    end

    it "carries a null cursor when nothing was emitted" do
      details.replace([{id: "%9", window: 0, index: 0}])
      result = follow([nil])

      expect(result).to eq([{"type" => "follow_ended", "pane" => result.first["pane"], "reason" => "pane_gone", "cursor" => nil}])
    end

    it "carries the --since cursor when it matched and nothing was emitted" do
      since = cursor(["a"])
      result = follow([screen("a")], polls: nil, since: since, sleeper: ->(_) { raise Interrupt })

      expect(result).to eq([{"type" => "follow_ended", "pane" => JSON.parse(JSON.generate(pane)), "reason" => "interrupted", "cursor" => since}])
    end

    it "writes nothing more and returns quietly once the reader has gone" do
      closing = Class.new(StringIO) do
        def puts(*)
          raise Errno::EPIPE if string.size.positive?
          super
        end
      end.new
      tmux = FakeTmux.new(sessions: sessions, details: details, captures: [screen("a"), screen("a", "b")])

      expect {
        described_class.new(tmux: tmux, output: closing, sleeper: sleeper).call(session_name: "app", pane: pane, lines: 5, max_polls: 3)
      }.not_to raise_error
      expect(closing.string.lines.size).to eq(1)
      expect(sleeps).to eq([1.0])
    end
  end
end
