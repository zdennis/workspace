require "spec_helper"
require "json"

RSpec.describe Workspace::Commands::DigestCommand do
  let(:now) { Time.utc(2026, 12, 5, 12, 0, 0) }
  let(:clock) { double(now: now) }
  let(:output) { flushing_io.new }
  let(:flushing_io) do
    Class.new(StringIO) do
      def flushes
        @flushes ||= 0
      end

      def flush
        @flushes = flushes + 1
        super
      end
    end
  end
  let(:sleeps) { [] }
  let(:sleeper) { ->(seconds) { sleeps << seconds } }

  # Holds a state in memory the way DigestStore does: the revision goes up when the situations changed.
  let(:store_class) do
    Class.new do
      attr_accessor :state, :busy

      def initialize
        @state = {"version" => 1, "revision" => 0, "events_cursor" => nil, "saved_at" => nil, "situations" => {}}
        @busy = false
      end

      def transaction(now: Time.now)
        before = JSON.generate(@state["situations"])
        result = yield @state
        @state["revision"] += 1 if JSON.generate(@state["situations"]) != before
        result
      end

      def try_transaction(now: Time.now, &block)
        busy ? nil : transaction(now: now, &block)
      end

      def read
        @state
      end
    end
  end
  let(:store) { store_class.new }

  # Gives each read what was queued for it; open records its arguments.
  let(:stream_class) do
    Class.new do
      attr_reader :opened, :gaps
      attr_accessor :queue

      def initialize(queue, gaps)
        @queue = queue
        @gaps = gaps
        @opened = []
      end

      def open(cursor: nil, at: :end)
        @opened << {cursor: cursor, at: at}
        @gaps
      end

      def read(discover: true)
        @queue.shift || []
      end

      def more?
        false
      end

      def cursor_string
        "1.cursor#{@opened.size}"
      end
    end
  end
  let(:gaps) { [] }
  let(:batches) { [[]] }
  let(:stream) { stream_class.new(batches, gaps) }
  let(:full_calls) { [] }
  let(:reads_class) do
    calls = full_calls
    Class.new do
      define_method(:initialize) { |label| @label = label }
      define_method(:begin_batch) {}
      define_method(:for_line) { |_line| {} }
      define_method(:full) do
        calls << @label
        {"runs" => []}
      end
    end
  end
  let(:reads) { reads_class.new(:daemon) }
  let(:local_reads) { reads_class.new(:local) }
  let(:streams_built) { [] }
  let(:command) do
    built = streams_built
    live = stream
    described_class.new(store: store, stream_factory: -> { built << 1 && live }, fold: Workspace::DigestFold.new,
      reads: reads, local_reads: local_reads, output: output, clock: clock, sleeper: sleeper)
  end

  def perm(seq, at: "2026-12-05T11:59:00.000Z")
    {"type" => "permission_requested", "at" => at, "workspace" => "api", "pane_id" => "%1", "boot_id" => "B",
     "seq" => seq, "tool" => "Bash"}
  end

  def resolved(seq)
    {"type" => "permission_resolved", "at" => "2026-12-05T11:59:30.000Z", "workspace" => "api", "pane_id" => "%1",
     "boot_id" => "B", "seq" => seq}
  end

  def json_lines
    output.string.lines.map { |line| JSON.parse(line) }
  end

  describe "one-shot" do
    let(:batches) { [[perm(1)]] }

    it "opens the stream from the start with no cursor, reconciles once and saves the cursor" do
      command.call(json: true)

      expect(stream.opened).to eq([{cursor: nil, at: :start}])
      expect(full_calls).to eq([:daemon])
      expect(store.state["events_cursor"]).to eq("1.cursor1")
      document = JSON.parse(output.string)
      expect(document["situations"].map { |s| s["key"] }).to eq(["perm:%1:1"])
      expect(document["counts"]).to include("need" => 1)
      expect(document["cursor"]).to eq("d1.1")
    end

    it "resumes from the stored cursor and does not reconcile while the last full read is recent" do
      store.state["events_cursor"] = "1.stored"
      store.state["last_reconciled_at"] = "2026-12-05T11:58:00.000Z"

      command.call(json: true)

      expect(stream.opened).to eq([{cursor: "1.stored", at: :start}])
      expect(full_calls).to be_empty
    end

    it "leaves the stored cursor alone when nothing was read" do
      store.state["events_cursor"] = "1.stored"
      stream.queue = [[]]

      command.call(json: true)

      expect(store.state["events_cursor"]).to eq("1.stored")
    end

    it "reconciles once for a batch that holds a gap line, whatever else it holds" do
      store.state["events_cursor"] = "1.stored"
      stream.queue = [[{"type" => "gap"}, perm(1), {"type" => "gap"}]]

      command.call(json: true)

      expect(full_calls).to eq([:daemon])
    end

    it "reconciles once for a gap that opening the stream reported" do
      store.state["events_cursor"] = "1.stored"
      gaps << {"type" => "gap", "cursor" => "1.x"}
      stream.queue = [[]]

      command.call(json: true)

      expect(full_calls).to eq([:daemon])
      expect(store.state["events_cursor"]).to eq("1.cursor1")
    end

    it "reconciles once for a gap that leaves nothing to read, however many runs follow it" do
      store.state["events_cursor"] = "1.stored"
      gaps << {"type" => "gap", "cursor" => "1.stored"}
      allow(stream).to receive(:cursor_string).and_return("1.stored")
      stream.queue = [[], [], []]

      3.times { command.call(json: true) }

      expect(full_calls).to eq([:daemon])
      expect(store.state["events_cursor"]).to eq("1.stored")
    end

    it "stores the exact cursor it wrote as the one a gap was reconciled for, even when lines were read" do
      store.state["events_cursor"] = "1.stored"
      gaps << {"type" => "gap", "cursor" => "1.stored"}
      stream.queue = [[perm(1)], [], []]

      command.call(json: true)

      expect(store.state["events_cursor"]).to eq("1.cursor1")
      expect(store.state["gap_reconciled"]).to eq("1.cursor1")
    end

    it "reconciles for a gap at a cursor other than the one it last reconciled for" do
      store.state["events_cursor"] = "1.stored"
      store.state["gap_reconciled"] = "1.older"
      gaps << {"type" => "gap", "cursor" => "1.stored"}
      allow(stream).to receive(:cursor_string).and_return("1.stored")
      stream.queue = [[]]

      command.call(json: true)

      expect(full_calls).to eq([:daemon])
      expect(store.state["gap_reconciled"]).to eq("1.stored")
    end

    describe "periodic full re-read" do
      before do
        store.state["events_cursor"] = "1.stored"
        stream.queue = [[], [], []]
      end

      it "reconciles when last_reconciled_at is missing, and stamps it" do
        command.call(json: true)

        expect(full_calls).to eq([:daemon])
        expect(store.state["last_reconciled_at"]).to eq("2026-12-05T12:00:00.000Z")
      end

      it "does not reconcile while the last full read is recent" do
        store.state["last_reconciled_at"] = "2026-12-05T11:55:00.000Z"

        command.call(json: true)

        expect(full_calls).to be_empty
        expect(store.state["last_reconciled_at"]).to eq("2026-12-05T11:55:00.000Z")
      end

      it "reconciles once the last full read is more than ten minutes old" do
        store.state["last_reconciled_at"] = "2026-12-05T11:49:00.000Z"

        command.call(json: true)

        expect(full_calls).to eq([:daemon])
        expect(store.state["last_reconciled_at"]).to eq("2026-12-05T12:00:00.000Z")
      end

      it "reconciles when the stamp is later than now" do
        store.state["last_reconciled_at"] = "2026-12-05T12:30:00.000Z"

        command.call(json: true)

        expect(full_calls).to eq([:daemon])
        expect(store.state["last_reconciled_at"]).to eq("2026-12-05T12:00:00.000Z")
      end

      it "treats an unreadable stamp as missing" do
        store.state["last_reconciled_at"] = "soon"

        command.call(json: true)

        expect(full_calls).to eq([:daemon])
      end

      it "never reconciles for age in --strip" do
        command.call(strip: true)

        expect(full_calls).to be_empty
        expect(store.state["last_reconciled_at"]).to be_nil
      end

      it "reconciles for age in a follow batch" do
        command.call(follow: true, json: true, max_polls: 1)

        expect(full_calls).to eq([:daemon])
      end
    end

    it "starts over and reconciles when the stored cursor can't be read" do
      store.state["events_cursor"] = "junk"
      calls = []
      allow(stream).to receive(:open) do |cursor:, at:|
        calls << cursor
        raise Workspace::EventStream::InvalidCursor if cursor
        []
      end

      command.call(json: true)

      expect(calls).to eq(["junk", nil])
      expect(full_calls).to eq([:daemon])
    end

    it "prints the strip line then a line per open situation without --json" do
      command.call

      expect(output.string.lines.map(&:chomp)).to eq(["1 need you", "need  api  permission for Bash  (perm:%1:1)"])
    end

    it "keeps one class in the listed situations only" do
      command.call(json: true, only: "stuck")

      document = JSON.parse(output.string)
      expect(document["situations"]).to eq([])
      expect(document["counts"]).to include("need" => 1)
    end

    it "refuses a bad since before folding or taking the lock" do
      expect { command.call(json: true, since: "nope") }.to raise_error(Workspace::UsageError) { |e| expect(e.code).to eq("invalid_cursor") }
      expect(streams_built).to be_empty
      expect(full_calls).to be_empty
    end

    it "refuses a since that is not a digest cursor" do
      expect { command.call(json: true, since: "1.abc") }.to raise_error(Workspace::UsageError) { |e| expect(e.code).to eq("invalid_cursor") }
    end
  end

  describe "strip" do
    let(:batches) { [[perm(1)]] }

    it "folds with the local reads and prints the strip line" do
      store.state["events_cursor"] = "1.stored"
      store.state["last_reconciled_at"] = "2026-12-05T11:58:00.000Z"

      command.call(strip: true)

      expect(output.string).to eq("1 need you\n")
      expect(full_calls).to be_empty
    end

    it "does no first fold when there is no stored cursor, and prints the saved state" do
      store.state["situations"] = {"k" => {"class" => "stuck", "state" => "open"}}

      command.call(strip: true)

      expect(output.string).to eq("1 stuck\n")
      expect(streams_built).to be_empty
      expect(full_calls).to be_empty
      expect(store.state["events_cursor"]).to be_nil
    end

    it "prints the last saved strip and reads no stream when the lock is busy" do
      store.state["situations"] = {"k" => {"class" => "stuck", "state" => "open"}}
      store.busy = true

      command.call(strip: true)

      expect(output.string).to eq("1 stuck\n")
      expect(streams_built).to be_empty
    end
  end

  describe "saved" do
    let(:batches) { [[perm(1)]] }

    it "prints the saved state's document with its saved_at, folding nothing and taking no lock" do
      store.state["revision"] = 3
      store.state["saved_at"] = "2026-12-05T11:58:00Z"
      store.state["situations"] = {"k" => {"id" => "s_k", "class" => "stuck", "key" => "k", "state" => "open", "rev" => 3, "refs" => {}},
                                   "h" => {"id" => "s_h", "class" => "need", "key" => "h", "state" => "open", "rev" => 2, "refs" => {}}}
      store.busy = true
      allow(store).to receive(:transaction).and_raise("no lock may be taken")

      command.call(saved: true, json: true, only: ["stuck"])

      document = json_lines.first
      expect(document).to include("cursor" => "d1.3", "saved_at" => "2026-12-05T11:58:00Z")
      expect(document["situations"].map { |s| s["key"] }).to eq(["k"])
      expect(document["counts"]).to include("stuck" => 1, "need" => 1)
      expect(streams_built).to be_empty
      expect(full_calls).to be_empty
    end

    it "gives a nil saved_at and the first cursor when nothing was saved" do
      command.call(saved: true, json: true)

      expect(json_lines.first).to include("cursor" => "d1.0", "saved_at" => nil, "situations" => [])
      expect(streams_built).to be_empty
    end
  end

  describe "follow" do
    let(:batches) { [[], [perm(1)], [resolved(1)]] }

    it "prints follow_started with the cursor and counts, then a line per change, flushed" do
      command.call(follow: true, json: true, max_polls: 1)

      lines = json_lines
      expect(lines.map { |l| l["type"] }).to eq(%w[follow_started situation_opened])
      expect(output.flushes).to be >= 2
      expect(lines.first).to include("cursor" => "d1.0", "at" => "2026-12-05T12:00:00.000Z")
      expect(lines.first["counts"]).to include("need" => 0)
      expect(lines.last["situation"]["key"]).to eq("perm:%1:1")
      expect(lines.last["cursor"]).to eq("d1.1")
      expect(sleeps).to eq([])
    end

    it "prints situation_resolved when a later batch resolves it" do
      command.call(follow: true, json: true, max_polls: 2)

      expect(json_lines.map { |l| l["type"] }).to eq(%w[follow_started situation_opened situation_resolved])
    end

    it "ends quietly on a closed pipe" do
      allow(output).to receive(:puts).and_raise(Errno::EPIPE)

      expect { command.call(follow: true, json: true, max_polls: 2) }.not_to raise_error
    end

    it "turns a read failure into a Workspace::Error" do
      allow(stream).to receive(:read).and_raise(Errno::EIO)

      expect { command.call(follow: true, json: true, max_polls: 2) }.to raise_error(Workspace::Error, /could not read the event files/)
    end

    it "prints only the changes in the --class list, with the counts unfiltered" do
      command.call(follow: true, json: true, only: ["stuck"], max_polls: 2)

      lines = json_lines
      expect(lines.map { |l| l["type"] }).to eq(%w[follow_started])
      expect(lines.first["counts"]).to include("need" => 0)
    end

    it "keeps the changes whose class is in the --class list" do
      command.call(follow: true, json: true, only: %w[stuck need], max_polls: 2)

      expect(json_lines.map { |l| l["type"] }).to eq(%w[follow_started situation_opened situation_resolved])
    end

    context "with --since" do
      let(:batches) { [[], [perm(1)]] }

      before do
        store.state["revision"] = 7
        store.state["events_cursor"] = "1.saved"
        store.state["situations"] = {
          "old" => {"key" => "old", "class" => "stuck", "state" => "open", "rev" => 3},
          "a" => {"key" => "a", "class" => "stuck", "state" => "open", "rev" => 6},
          "b" => {"key" => "b", "class" => "fyi", "state" => "open", "rev" => 5},
          "c" => {"key" => "c", "class" => "need", "state" => "handled", "rev" => 7}
        }
      end

      it "prints a catch-up line for each situation after the cursor, oldest first, before the live changes" do
        command.call(follow: true, json: true, since: "d1.4", max_polls: 1)

        lines = json_lines
        expect(lines.map { |l| l["type"] }).to eq(%w[follow_started situation_updated situation_updated situation_resolved situation_opened])
        expect(lines[1..3].map { |l| l["situation"]["key"] }).to eq(%w[b a c])
        expect(lines[1..3].map { |l| l["cursor"] }.uniq).to eq(["d1.7"])
      end

      it "filters the catch-up lines by --class" do
        command.call(follow: true, json: true, since: "d1.4", only: ["stuck"], max_polls: 1)

        expect(json_lines.map { |l| l["situation"] && l["situation"]["key"] }).to eq([nil, "a"])
      end

      it "refuses a bad cursor before printing anything" do
        expect { command.call(follow: true, json: true, since: "nope", max_polls: 1) }
          .to raise_error(Workspace::UsageError) { |e| expect(e.code).to eq("invalid_cursor") }
        expect(output.string).to eq("")
        expect(streams_built).to be_empty
      end
    end
  end
end
