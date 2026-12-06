RSpec.describe Workspace::GoalWatch do
  let(:now) { [100.0] }
  let(:goal) { [{"state" => "working", "waiting_on" => nil, "step" => "plan", "next_event" => "turn_end", "reason_code" => "a"}] }
  let(:reader) { double("reader") }
  let(:event_log) { instance_double(Workspace::EventLog, record: true) }
  let(:watch) { described_class.new(workspace: "proj", reader: reader, event_log: event_log, clock: -> { now.first }) }

  before { allow(reader).to receive(:read) { goal.first } }

  def set(**changes)
    goal[0] = goal.first.merge(changes.transform_keys(&:to_s))
  end

  it "records nothing for the baseline read" do
    watch.scan
    expect(event_log).not_to have_received(:record)
  end

  it "records one line with the payload when a hook event is followed by a scan that sees a change" do
    watch.scan
    set(state: "waiting", waiting_on: "person", reason_code: "b")
    now[0] += described_class::DEBOUNCE
    watch.session_event({})
    watch.scan
    expect(event_log).to have_received(:record).once.with(
      type: "goal_changed", project: "proj",
      data: {"workspace" => "proj", "state" => "waiting", "waiting_on" => "person", "step" => "plan",
             "next_event" => "turn_end", "reason" => {"code" => "b"}}
    )
  end

  it "reads nothing on a tick before any scan" do
    watch.tick
    expect(reader).not_to have_received(:read)
    expect(event_log).not_to have_received(:record)
  end

  it "does not read on a scan when no hook event came since the last read" do
    watch.scan
    watch.scan
    watch.scan
    expect(reader).to have_received(:read).once
  end

  it "re-reads on a tick once the baseline exists and records a change" do
    watch.scan
    set(state: "waiting")
    now[0] += described_class::DEBOUNCE
    watch.tick
    expect(reader).to have_received(:read).twice
    expect(event_log).to have_received(:record).once.with(hash_including(data: hash_including("state" => "waiting")))
  end

  it "skips a read that starts while another is in flight, giving one read and no double record" do
    watch.scan
    set(state: "waiting")
    now[0] += described_class::DEBOUNCE
    reads = 0
    allow(reader).to receive(:read) do
      reads += 1
      watch.tick
      watch.session_event({})
      watch.scan
      goal.first
    end
    watch.tick
    expect(reads).to eq(1)
    expect(event_log).to have_received(:record).once
  end

  it "clears the dirty mark on the scan that reads it" do
    watch.scan
    watch.session_event({})
    watch.scan
    watch.scan
    expect(reader).to have_received(:read).twice
  end

  it "retries on the next scan after a hook-marked read fails" do
    watch.scan
    set(state: "waiting")
    watch.session_event({})
    allow(reader).to receive(:read).and_raise(Workspace::Error.new("boom"))
    watch.scan
    allow(reader).to receive(:read) { goal.first }
    now[0] += described_class::DEBOUNCE
    watch.scan
    expect(event_log).to have_received(:record).once
  end

  it "sends a change held by the debounce on a later tick" do
    watch.scan
    set(state: "waiting")
    now[0] += described_class::DEBOUNCE
    watch.tick
    set(state: "done")
    now[0] += 1
    watch.tick
    expect(event_log).to have_received(:record).once
    now[0] += described_class::DEBOUNCE
    watch.tick
    expect(event_log).to have_received(:record).twice
    expect(event_log).to have_received(:record).with(hash_including(data: hash_including("state" => "done")))
  end

  it "records nothing when the tuple is the same" do
    watch.scan
    watch.session_event({})
    watch.scan
    watch.tick
    expect(event_log).not_to have_received(:record)
  end

  it "records nothing when only the reason code changes" do
    watch.scan
    set(reason_code: "z")
    watch.scan
    expect(event_log).not_to have_received(:record)
  end

  it "writes one line now and one trailing line after the window for two quick changes" do
    watch.scan
    set(state: "waiting")
    now[0] += described_class::DEBOUNCE
    watch.session_event({})
    watch.scan
    now[0] += 1
    set(state: "done")
    watch.session_event({})
    watch.scan
    expect(event_log).to have_received(:record).once
    now[0] += 1
    watch.tick
    expect(event_log).to have_received(:record).once
    now[0] += described_class::DEBOUNCE
    watch.tick
    expect(event_log).to have_received(:record).twice
    expect(event_log).to have_received(:record).with(hash_including(data: hash_including("state" => "done")))
  end

  it "never reads on hook events; the next scan reads once" do
    watch.scan
    set(state: "waiting")
    3.times { watch.session_event({}) }
    expect(reader).to have_received(:read).once
    expect(event_log).not_to have_received(:record)
    watch.scan
    expect(reader).to have_received(:read).twice
    expect(event_log).to have_received(:record).once
  end

  it "keeps watching after a read raises an unexpected error" do
    watch.scan
    set(state: "waiting")
    allow(reader).to receive(:read).and_raise(RuntimeError, "bug")
    watch.session_event({})
    expect { watch.scan }.to raise_error(RuntimeError)
    allow(reader).to receive(:read) { goal.first }
    watch.tick
    expect(event_log).to have_received(:record).once
  end

  it "skips a pass whose read fails and works on the next" do
    watch.scan
    set(state: "waiting")
    allow(reader).to receive(:read).and_raise(Workspace::Error.new("boom"))
    watch.session_event({})
    watch.scan
    expect(event_log).not_to have_received(:record)
    allow(reader).to receive(:read).and_raise(Errno::ENOENT)
    watch.tick
    expect(event_log).not_to have_received(:record)
    allow(reader).to receive(:read) { goal.first }
    watch.tick
    expect(event_log).to have_received(:record).once
  end
end
