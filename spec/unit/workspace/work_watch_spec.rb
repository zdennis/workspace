RSpec.describe Workspace::WorkWatch do
  let(:now) { [100.0] }
  let(:items) { [[item("goal:proj", "running", "working")]] }
  let(:skipped) { [[]] }
  let(:reader) { double("reader") }
  let(:event_log) { instance_double(Workspace::EventLog, record: true) }
  let(:watch) { described_class.new(workspace: "proj", reader: reader, event_log: event_log, clock: -> { now.first }) }

  before do
    allow(reader).to receive(:items) { Workspace::WorkReader::Result.new(items: items.first, skipped: skipped.first) }
  end

  def item(id, state, code)
    {"id" => id, "state" => state, "reason" => {"code" => code}}
  end

  def change(*list)
    items[0] = list
  end

  def expected(id, state, code)
    {type: "work_changed", project: "proj", data: {"workspace" => "proj", "id" => id, "state" => state, "reason" => {"code" => code}}}
  end

  it "records nothing for the baseline read" do
    watch.scan
    expect(event_log).not_to have_received(:record)
  end

  it "records a state change as one line" do
    watch.scan
    change(item("goal:proj", "needs_you", "stuck"))
    now[0] += described_class::DEBOUNCE
    watch.session_event({})
    watch.scan
    expect(event_log).to have_received(:record).once.with(**expected("goal:proj", "needs_you", "stuck"))
  end

  it "records a changed reason code alone" do
    watch.scan
    change(item("goal:proj", "running", "other"))
    watch.tick
    expect(event_log).to have_received(:record).once.with(**expected("goal:proj", "running", "other"))
  end

  it "records one line for a new item and none for the unchanged one" do
    watch.scan
    change(item("goal:proj", "running", "working"), item("run:wr_1", "waiting", "waiting_lock"))
    watch.tick
    expect(event_log).to have_received(:record).once.with(**expected("run:wr_1", "waiting", "waiting_lock"))
  end

  it "records a gone item with state gone and its last code" do
    watch.scan
    change
    watch.tick
    expect(event_log).to have_received(:record).once.with(**expected("goal:proj", "gone", "working"))
  end

  it "records nothing when nothing changed" do
    watch.scan
    watch.session_event({})
    watch.scan
    watch.tick
    expect(event_log).not_to have_received(:record)
  end

  it "reads nothing on a tick before any scan" do
    watch.tick
    expect(reader).not_to have_received(:items)
  end

  it "holds a change inside the debounce window and sends it on a later tick" do
    watch.scan
    change(item("goal:proj", "waiting", "a"))
    now[0] += described_class::DEBOUNCE
    watch.tick
    change(item("goal:proj", "done", "b"))
    now[0] += 1
    watch.tick
    expect(event_log).to have_received(:record).once
    now[0] += described_class::DEBOUNCE
    watch.tick
    expect(event_log).to have_received(:record).twice
    expect(event_log).to have_received(:record).with(**expected("goal:proj", "done", "b"))
  end

  it "skips the whole pass and keeps the baseline when a source was skipped" do
    watch.scan
    change
    skipped[0] = ["queue"]
    watch.tick
    expect(event_log).not_to have_received(:record)
    skipped[0] = []
    change(item("goal:proj", "running", "working"))
    watch.tick
    expect(event_log).not_to have_received(:record)
  end

  it "does not take a baseline from a read that skipped a source" do
    skipped[0] = ["goal"]
    watch.scan
    skipped[0] = []
    change(item("goal:proj", "needs_you", "stuck"))
    watch.scan
    expect(event_log).not_to have_received(:record)
  end

  it "skips the pass when the reader raises a Workspace::Error and retries on the next scan" do
    watch.scan
    change(item("goal:proj", "waiting", "a"))
    now[0] += described_class::DEBOUNCE
    allow(reader).to receive(:items).and_raise(Workspace::Error.new("boom"))
    watch.session_event({})
    watch.scan
    expect(event_log).not_to have_received(:record)
    allow(reader).to receive(:items) { Workspace::WorkReader::Result.new(items: items.first, skipped: []) }
    watch.scan
    expect(event_log).to have_received(:record).once
  end

  it "does not read on a hook event until a scan" do
    watch.scan
    watch.session_event({})
    expect(reader).to have_received(:items).once
    watch.scan
    expect(reader).to have_received(:items).twice
  end

  it "does not read on a scan with a baseline and no hook event" do
    watch.scan
    watch.scan
    watch.scan
    expect(reader).to have_received(:items).once
  end

  it "retries on the next scan after a SystemCallError" do
    watch.scan
    change(item("goal:proj", "waiting", "a"))
    watch.session_event({})
    allow(reader).to receive(:items).and_raise(Errno::ENOENT)
    watch.scan
    expect(event_log).not_to have_received(:record)
    allow(reader).to receive(:items) { Workspace::WorkReader::Result.new(items: items.first, skipped: []) }
    watch.scan
    expect(event_log).to have_received(:record).once
  end

  it "lets an unexpected error reach the caller and clears the in-flight mark" do
    watch.scan
    change(item("goal:proj", "waiting", "a"))
    allow(reader).to receive(:items).and_raise(RuntimeError, "bug")
    expect { watch.tick }.to raise_error(RuntimeError, "bug")
    allow(reader).to receive(:items) { Workspace::WorkReader::Result.new(items: items.first, skipped: []) }
    watch.tick
    expect(event_log).to have_received(:record).once
  end

  it "skips a read that starts while another is in flight" do
    watch.scan
    change(item("goal:proj", "waiting", "a"))
    now[0] += described_class::DEBOUNCE
    reads = 0
    allow(reader).to receive(:items) do
      reads += 1
      watch.tick
      watch.session_event({})
      watch.scan
      Workspace::WorkReader::Result.new(items: items.first, skipped: [])
    end
    watch.tick
    expect(reads).to eq(1)
    expect(event_log).to have_received(:record).once
  end
end
