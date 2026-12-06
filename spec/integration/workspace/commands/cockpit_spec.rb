require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::Commands::Cockpit do
  let(:dir) { Dir.mktmpdir("ws-cockpit") }
  let(:config) do
    state = dir
    Class.new(Workspace::Config) { define_method(:state_dir) { state } }.new
  end
  let(:hook_dir) { File.join(dir, "hooks") }
  let(:store) { Workspace::DigestStore.new(path: File.join(config.digest_dir, "situations.json")) }
  let(:reads) do
    run_store = Workspace::WorkflowRunStore.new(dir: File.join(dir, "runs"), archive_dir: File.join(dir, "archive"))
    Workspace::DigestReads.new(config: config, run_store: run_store,
      inbox_store_factory: ->(path:, scope:) { Workspace::InboxStore.new(path: path, scope: scope, error_output: StringIO.new) },
      ask_store_factory: ->(path) { Workspace::AskStore.new(path: path, error_output: StringIO.new) },
      queue_store_factory: ->(name) do
        Workspace::WorkQueueStore.new(path: config.work_queue_path(name), workspace: name,
          history: Workspace::WorkQueueHistory.new(path: config.work_queue_history_path(name)))
      end)
  end

  # The follow thread and each sleep it takes, recorded around the cockpit's own sleeper.
  let(:sleeps) { Queue.new }
  let(:follow_threads) { Queue.new }
  let(:digest_factory) do
    slept = sleeps
    threads = follow_threads
    lambda do |output:, sleeper:|
      Workspace::Commands::DigestCommand.new(store: store, fold: Workspace::DigestFold.new, reads: reads,
        local_reads: reads, output: output,
        stream_factory: -> { Workspace::EventStream.new(lifecycle_path: File.join(dir, "events.jsonl"), hook_dir: hook_dir) },
        sleeper: ->(seconds) {
          threads << Thread.current if slept.empty?
          slept << seconds
          sleeper.call(seconds)
        })
    end
  end

  # Reads as a timeout until the follow thread has slept once (or 2s pass), then presses q.
  let(:terminal) do
    slept = sleeps
    Class.new do
      attr_reader :frames, :closed

      define_method(:initialize) do
        @frames = []
        @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      end

      def open
        yield self
      ensure
        @closed = true
      end

      def size
        [20, 100]
      end

      def draw(frame)
        @frames << frame
      end

      define_method(:read_key) do |timeout:|
        return "q" unless slept.empty? && Process.clock_gettime(Process::CLOCK_MONOTONIC) < @deadline
        sleep 0.005
        nil
      end
    end.new
  end

  let(:command) do
    described_class.new(digest_factory: digest_factory, view: Workspace::CockpitView.new, terminal_factory: -> { terminal },
      output: StringIO.new)
  end

  before { FileUtils.mkdir_p(hook_dir) }
  after { FileUtils.remove_entry(dir) }

  it "quits on q while the real digest follows and prints nothing, and its thread ends" do
    runner = Thread.new { command.call(tty: true, color: false) }
    runner.report_on_exception = false

    expect(runner.join(3)).not_to be_nil
    runner.value
    expect(sleeps).not_to be_empty
    expect(follow_threads.size).to eq(1)
    expect(follow_threads.pop.join(1)).not_to be_nil
    expect(terminal.closed).to be(true)
    expect(terminal.frames.last).to include("Nothing is waiting on you")
  ensure
    runner&.kill
    runner&.join(1)
  end
end
