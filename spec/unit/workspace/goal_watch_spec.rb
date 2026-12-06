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

  it "records one line with the payload when the goal changes" do
    watch.scan
    set(state: "waiting", waiting_on: "person", reason_code: "b")
    now[0] += described_class::DEBOUNCE
    watch.session_event({})
    expect(event_log).to have_received(:record).once.with(
      type: "goal_changed", project: "proj",
      data: {"workspace" => "proj", "state" => "waiting", "waiting_on" => "person", "step" => "plan",
             "next_event" => "turn_end", "reason" => {"code" => "b"}}
    )
  end

  it "records nothing when the tuple is the same" do
    watch.scan
    watch.session_event({})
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
    now[0] += 1
    set(state: "done")
    watch.scan
    expect(event_log).to have_received(:record).once
    now[0] += 1
    watch.scan
    expect(event_log).to have_received(:record).once
    now[0] += described_class::DEBOUNCE
    watch.scan
    expect(event_log).to have_received(:record).twice
    expect(event_log).to have_received(:record).with(hash_including(data: hash_including("state" => "done")))
  end

  it "reads at most once per window on hook events, leaving the change to the next scan" do
    watch.scan
    set(state: "waiting")
    3.times { watch.session_event({}) }
    expect(reader).to have_received(:read).once
    expect(event_log).not_to have_received(:record)
    watch.scan
    expect(event_log).to have_received(:record).once
  end

  it "keeps watching after a read raises an unexpected error" do
    watch.scan
    set(state: "waiting")
    allow(reader).to receive(:read).and_raise(RuntimeError, "bug")
    expect { watch.scan }.to raise_error(RuntimeError)
    allow(reader).to receive(:read) { goal.first }
    watch.scan
    expect(event_log).to have_received(:record).once
  end

  it "skips a pass whose read fails and works on the next" do
    watch.scan
    set(state: "waiting")
    allow(reader).to receive(:read).and_raise(Workspace::Error.new("boom"))
    watch.scan
    expect(event_log).not_to have_received(:record)
    allow(reader).to receive(:read).and_raise(Errno::ENOENT)
    watch.tick
    expect(event_log).not_to have_received(:record)
    allow(reader).to receive(:read) { goal.first }
    watch.scan
    expect(event_log).to have_received(:record).once
  end
end
