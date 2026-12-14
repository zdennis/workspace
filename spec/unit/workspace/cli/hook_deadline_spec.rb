require "spec_helper"
require "stringio"

RSpec.describe Workspace::CLI::HookDeadline do
  subject(:deadline) do
    described_class.new(error_output: error_output, clock: -> { @now }, sleeper: sleeper, terminator: -> { ended << :ended })
  end

  let(:error_output) { StringIO.new }
  let(:ended) { Queue.new }
  let(:slept) { Queue.new }
  let(:gate) { Queue.new }
  let(:sleeper) {
    ->(seconds) {
      slept << seconds
      gate.pop
    }
  }

  before { @now = 100.0 }
  after { deadline.cancel }

  def next_sleep = slept.pop(timeout: 5)

  def pass_time = gate << true

  def ended? = ended.pop(timeout: 5) == :ended

  def never_ended? = ended.pop(timeout: 0.05).nil?

  it "ends the process once the time passes, after one line on stderr" do
    deadline.start(20)
    expect(next_sleep).to eq(20.0)
    expect(ended).to be_empty
    pass_time

    expect(ended?).to be(true)
    expect(error_output.string).to eq("workspace session-event: gave up after 20 seconds; the agent goes on without this hook\n")
  end

  it "does not end the process after cancel" do
    deadline.start(20)
    next_sleep
    deadline.cancel
    pass_time

    expect(never_ended?).to be(true)
    expect(error_output.string).to eq("")
  end

  describe "#tighten" do
    it "counts the shorter limit from the start" do
      deadline.start(20)
      next_sleep
      @now += 5
      deadline.tighten(8)
      expect(next_sleep).to eq(3.0)
      pass_time

      expect(ended?).to be(true)
      expect(error_output.string).to include("after 8 seconds")
    end

    it "ends the process at once when the shorter limit has already passed" do
      deadline.start(20)
      next_sleep
      @now += 9
      deadline.tighten(8)

      expect(ended?).to be(true)
      expect(slept).to be_empty
    end

    it "never moves the end later" do
      deadline.start(8)
      next_sleep
      deadline.tighten(20)
      pass_time

      expect(ended?).to be(true)
      expect(slept).to be_empty
      expect(error_output.string).to include("after 8 seconds")
    end

    it "starts nothing before start or after cancel" do
      deadline.tighten(8)
      deadline.start(20)
      next_sleep
      deadline.cancel
      deadline.tighten(8)

      expect(never_ended?).to be(true)
      expect(slept).to be_empty
    end
  end

  it "ends the process when stderr is closed" do
    error_output.close
    deadline.start(20)
    pass_time

    expect(ended?).to be(true)
  end

  it "ends the process without the line when stderr is a full pipe" do
    reader, writer = IO.pipe
    loop { break if writer.write_nonblock("x" * 4096, exception: false) == :wait_writable }
    full = described_class.new(error_output: writer, clock: -> { @now }, sleeper: sleeper, terminator: -> { ended << :ended })
    full.start(20)
    pass_time

    expect(ended?).to be(true)
  ensure
    full&.cancel
    reader&.close
    writer&.close
  end
end
