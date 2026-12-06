require "spec_helper"
require "json"
require "stringio"

RSpec.describe Workspace::Commands::Cockpit do
  let(:now) { Time.utc(2026, 12, 6, 12, 0, 0) }
  let(:clock) { double(now: now) }
  let(:view) { Workspace::CockpitView.new(clock: clock) }
  let(:output) { StringIO.new }

  def situation(key, klass: "need", workspace: "ws", reason: "why", refs: {}, rev: 1)
    {"id" => "s_#{key}", "class" => klass, "key" => key, "workspace" => workspace, "refs" => refs,
     "reason" => reason, "count" => 1, "first_seen" => "2026-12-06T11:30:00Z", "last_seen" => "2026-12-06T11:30:00Z",
     "state" => "open", "notified_at" => nil, "rev" => rev}
  end

  let(:stuck) { situation("run-stuck:wr_1:x", klass: "stuck", workspace: "alpha", reason: "step plan failed", refs: {"run" => "wr_1"}) }
  let(:gate) { situation("gate:wr_2:plan", workspace: "beta", reason: "gate plan waits", refs: {"run" => "wr_2"}) }
  let(:document) { {"schema_version" => 1, "ok" => true, "cursor" => "d1.5", "situations" => [stuck, gate], "counts" => {}} }

  # Each one-shot read takes the next document; the last one repeats.
  let(:documents) { [document] }
  # What the follow call does with its output and sleeper; by default the quiet digest: `follow_started`, then
  # only sleeps, ending on Interrupt as DigestCommand#follow_changes does.
  let(:follow) do
    lambda do |out, sleeper|
      out.puts JSON.generate({"type" => "follow_started", "cursor" => "d1.5", "counts" => {}})
      loop { sleeper.call(0.25) }
    rescue Interrupt
      nil
    end
  end
  let(:digest_calls) { [] }
  let(:follow_threads) { [] }
  let(:sleeps) { Queue.new }

  let(:digest_factory) do
    docs = documents
    calls = digest_calls
    threads = follow_threads
    slept = sleeps
    script = follow
    lambda do |output:, sleeper:|
      Class.new do
        define_method(:call) do |json: false, follow: false, only: nil, since: nil|
          calls << {json: json, follow: follow, only: only, since: since}
          if follow
            threads << Thread.current
            script.call(output, ->(seconds) {
              slept << seconds
              sleeper.call(seconds)
            })
          else
            output.puts JSON.generate((docs.size > 1) ? docs.shift : docs.first)
          end
        end
      end.new
    end
  end

  # Scripted keys and recorded frames. A step `{until: -> { ... }, key:}` reads as a timeout until its condition
  # holds (or 2s pass), then gives its key. When the script runs out it gives Ctrl-C, so no loop runs on.
  let(:terminal_class) do
    Class.new do
      attr_reader :frames, :closed

      def initialize(keys, size)
        @keys = keys
        @size = size
        @frames = []
        @closed = false
      end

      def open
        yield self
      ensure
        @closed = true
      end

      attr_reader :size

      def draw(frame)
        @frames << frame
      end

      def read_key(timeout:)
        step = @keys.first
        return :interrupt if step.nil? && @keys.empty?
        return @keys.shift unless step.is_a?(Hash)
        @deadline ||= Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        unless step[:until].call || Process.clock_gettime(Process::CLOCK_MONOTONIC) > @deadline
          sleep 0.005
          return nil
        end
        @deadline = nil
        @keys.shift[:key]
      end
    end
  end
  let(:keys) { ["q"] }
  let(:terminal) { terminal_class.new(keys, [20, 100]) }
  let(:terminal_factory) { -> { terminal } }

  let(:command) do
    described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
      output: output, clock: clock)
  end

  def plain(frame)
    frame.gsub(/\e\[[0-9;]*m/, "")
  end

  def last_frame
    plain(terminal.frames.last.to_s)
  end

  # Runs the interactive cockpit on a thread joined inside the example, so a loop that never quits fails the
  # example instead of hanging it.
  def run_cockpit(**options)
    runner = Thread.new { command.call(tty: true, **options) }
    runner.report_on_exception = false
    expect(runner.join(3)).not_to be_nil, "the cockpit did not return"
    runner.value
  ensure
    runner&.kill
    runner&.join(1)
  end

  def follow_thread_ended
    follow_threads.each { |thread| expect(thread.join(1)).not_to be_nil }
    expect(follow_threads).not_to be_empty
  end

  describe "once" do
    it "prints one frame of the document at 100x40 without color or a terminal" do
      factory_calls = []
      command = described_class.new(digest_factory: digest_factory, view: view,
        terminal_factory: -> { factory_calls << 1 }, output: output, clock: clock)

      command.call(once: true)

      expected = view.render(Workspace::CockpitModel.new(document), width: 100, height: 40, now: now)
      expect(output.string).to eq("#{expected}\n")
      expect(output.string).not_to include("\e[")
      expect(output.string.lines.size).to eq(40)
      expect(factory_calls).to be_empty
      expect(digest_calls).to eq([{json: true, follow: false, only: nil, since: nil}])
    end

    it "takes the size, the classes and color" do
      command.call(once: true, width: 80, height: 12, only: ["stuck"], color: true)

      expect(output.string.lines.size).to eq(12)
      expect(output.string.lines.map { |l| l.chomp.gsub(/\e\[[0-9;]*m/, "").length }.max).to be <= 80
      expect(output.string).to include("\e[1m")
      expect(digest_calls.first[:only]).to eq(["stuck"])
    end
  end

  it "refuses without a terminal and opens none" do
    opened = []
    command = described_class.new(digest_factory: digest_factory, view: view,
      terminal_factory: -> { opened << 1 }, output: output, clock: clock)

    expect { command.call(tty: false) }.to raise_error(Workspace::UsageError, /needs a terminal.*--once/)
    expect(opened).to be_empty
    expect(digest_calls).to be_empty
  end

  describe "quitting" do
    it "quits on q, closes the terminal and joins the follow thread" do
      run_cockpit

      expect(terminal.closed).to be(true)
      expect(terminal.frames.size).to eq(1)
      expect(last_frame.split("\n", -1).size).to eq(20)
      expect(last_frame).to include("alpha")
      expect(terminal.frames.last).to include("\e[7m")
      follow_thread_ended
    end

    it "quits on Ctrl-C" do
      keys.replace([:interrupt])

      run_cockpit

      expect(terminal.closed).to be(true)
      follow_thread_ended
    end

    it "quits a quiet digest within one poll once it sleeps" do
      keys.replace([{until: -> { !sleeps.empty? }, key: "q"}])
      run_cockpit

      expect(sleeps).not_to be_empty
      expect(follow_threads.size).to eq(1)
      expect(follow_threads.first.join(1)).not_to be_nil
    end
  end

  it "starts the follow thread after the document's cursor with the classes asked for" do
    run_cockpit(only: ["need"])

    expect(digest_calls).to eq([
      {json: true, follow: false, only: ["need"], since: nil},
      {json: true, follow: true, only: ["need"], since: "d1.5"}
    ])
  end

  it "moves with j, k and the arrows" do
    selected = ->(name) { -> { last_frame.match?(/^> #{name}/) } }
    keys.replace(["j", {until: selected.call("beta"), key: "k"}, {until: selected.call("alpha"), key: :down},
      {until: selected.call("beta"), key: :up}, {until: selected.call("alpha"), key: "q"}])

    run_cockpit

    marks = terminal.frames.map { |frame| plain(frame)[/^> (\w+)/, 1] }
    expect(marks).to eq(%w[alpha beta alpha beta alpha])
  end

  it "toggles the detail block on Enter" do
    keys.replace([:enter, {until: -> { !last_frame.include?("Reason:") }, key: :enter},
      {until: -> { last_frame.include?("Reason:") }, key: "q"}])

    run_cockpit

    expect(terminal.frames.map { |frame| frame.include?("Reason:") }).to eq([true, false, true])
  end

  it "does nothing on Esc, a timeout or an unknown key" do
    keys.replace([:escape, nil, :unknown, "q"])

    run_cockpit

    expect(terminal.frames.size).to eq(1)
    expect(digest_calls.size).to eq(2)
    follow_thread_ended
  end

  describe "focus and peek" do
    let(:focus_output) { StringIO.new }
    let(:calls) { [] }
    let(:focus_double) do
      recorded = calls
      out = focus_output
      Class.new do
        define_method(:call) do |project, **options|
          recorded << [:focus, project, options]
          out.puts "Focusing #{project}, pane #{options[:pane]}..."
        end
      end.new
    end
    let(:capture) { "ok" }
    let(:tmux_double) do
      recorded = calls
      text = capture
      Class.new do
        define_method(:capture_pane_by_id) do |pane, **options|
          recorded << [:capture, pane, options]
          text
        end

        define_method(:select_pane) { |*| recorded << [:select_pane] }
      end.new
    end
    let(:pane_stuck) { situation("waiting:%9", klass: "stuck", workspace: "alpha", reason: "agent waits", refs: {"pane" => "%9"}) }
    let(:document) { {"schema_version" => 1, "ok" => true, "cursor" => "d1.5", "situations" => [pane_stuck, gate], "counts" => {}} }
    let(:command) do
      described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock, focus: focus_double, focus_output: focus_output, tmux: tmux_double)
    end

    it "f focuses the workspace and pane and shows the printed line on the status line" do
      keys.replace(["f", {until: -> { last_frame.include?("Focusing alpha") }, key: "q"}])

      run_cockpit

      expect(calls).to eq([[:focus, "alpha", {pane: "%9"}]])
      expect(last_frame).to include("Focusing alpha, pane %9...")
      expect(output.string).to be_empty
    end

    it "f shows a Workspace::Error message on the status line and keeps going" do
      allow(focus_double).to receive(:call).and_raise(Workspace::Error, "'alpha' runs headless, so it has no iTerm window.\nAttach to its tmux session instead: tmux attach -t alpha")
      keys.replace(["f", {until: -> { last_frame.include?("tmux attach -t alpha") }, key: "j"},
        {until: -> { last_frame.match?(/^> beta/) }, key: "q"}])

      run_cockpit

      expect(last_frame).to match(/^> beta/)
      shown = plain(terminal.frames.find { |f| f.include?("tmux attach") })
      expect(shown).to include("runs headless")
      expect(shown).to include(" — Attach to its tmux session instead: tmux attach -t alpha")
    end

    it "p opens the peek overlay with the captured text, escaped, and Esc closes it without calling anything" do
      allow(tmux_double).to receive(:capture_pane_by_id).and_return("line one\e[31mred\e]0;title\a\n")
      keys.replace(["p", {until: -> { last_frame.include?("line one") }, key: :escape},
        {until: -> { !last_frame.include?("line one") }, key: "q"}])

      run_cockpit

      peeked = plain(terminal.frames.find { |frame| frame.include?("line one") })
      expect(peeked).to include("alpha %9")
      expect(peeked).to include("Esc to close")
      expect(terminal.frames.find { |frame| frame.include?("line one") }).not_to include("\e[31m")
      expect(tmux_double).to have_received(:capture_pane_by_id).with("%9", lines: 40).once
      expect(calls).to be_empty
    end

    it "p shows a tmux error on the status line and opens no overlay" do
      allow(tmux_double).to receive(:capture_pane_by_id).and_raise(Workspace::Error, "tmux is not running")
      keys.replace(["p", {until: -> { last_frame.include?("tmux is not running") }, key: "q"}])

      run_cockpit

      expect(last_frame).to include("tmux is not running")
      expect(last_frame).not_to include("┌")
    end

    it "clears the status line on the next key" do
      keys.replace(["j", "f", {until: -> { last_frame.include?("not available here") }, key: "k"},
        {until: -> { !last_frame.include?("not available here") }, key: "q"}])

      run_cockpit

      expect(last_frame).not_to include("not available here")
    end

    it "p with a gone pane names it on the status line and opens no overlay" do
      allow(tmux_double).to receive(:capture_pane_by_id).and_return(nil)
      keys.replace(["p", {until: -> { last_frame.include?("pane %9 is gone") }, key: "q"}])

      run_cockpit

      expect(last_frame).to include("pane %9 is gone")
      expect(last_frame).not_to include("┌")
    end

    it "Esc and action keys inside the overlay reach no double" do
      keys.replace(["p", {until: -> { last_frame.include?("┌") }, key: "f"}, "j", :escape,
        {until: -> { !last_frame.include?("┌") }, key: "q"}])

      run_cockpit

      expect(calls.map(&:first)).to eq([:capture])
    end

    it "shows not available here for a key the selection does not offer, and does nothing" do
      keys.replace(["j", "f", "p", "r", {until: -> { last_frame.include?("not available here") }, key: "q"}])

      run_cockpit

      expect(last_frame).to include("not available here")
      expect(calls).to be_empty
    end

    it "shows not available here when focus or tmux was not injected" do
      bare = described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock)
      keys.replace(["f", {until: -> { last_frame.include?("not available here") }, key: "q"}])
      runner = Thread.new { bare.call(tty: true) }
      expect(runner.join(3)).not_to be_nil

      expect(last_frame).to include("not available here")
    end
  end

  context "when the digest prints a change" do
    let(:opened) { situation("waiting:%9", workspace: "gamma", reason: "agent waits", refs: {"pane" => "%9"}) }
    let(:follow) do
      line = opened
      lambda do |out, sleeper|
        out.puts JSON.generate({"type" => "follow_started", "cursor" => "d1.5", "counts" => {}})
        sleeper.call(0.25)
        # Written in two pieces, as a buffered IO may hand it over.
        out.write(JSON.generate({"type" => "situation_opened", "situation" => line, "cursor" => "d1.6"}))
        out.write("\n")
        loop { sleeper.call(0.25) }
      rescue Interrupt
        nil
      end
    end

    it "draws it in the next frame" do
      keys.replace([{until: -> { last_frame.include?("gamma") }, key: "q"}])

      run_cockpit

      expect(terminal.frames.first).not_to include("gamma")
      expect(last_frame).to include("gamma")
      expect(last_frame).to include("1 stuck · 2 need you")
      follow_thread_ended
    end
  end

  context "when the follow thread raises" do
    let(:follow) do
      lambda do |out, _sleeper|
        out.puts JSON.generate({"type" => "follow_started", "cursor" => "d1.5", "counts" => {}})
        raise Workspace::Error, "could not read the event files (boom)"
      end
    end

    it "shows the error on the status line, keeps it after a key and keeps the loop going" do
      keys.replace([{until: -> { last_frame.include?("boom") }, key: "j"},
        {until: -> { last_frame.match?(/^> beta/) }, key: "q"}])

      run_cockpit

      expect(last_frame).to include("Live feed stopped: could not read the event files (boom)")
      expect(last_frame).to match(/^> beta/)
      follow_thread_ended
    end
  end

  context "when a follow line shows the revision went backwards" do
    let(:reset) { situation("waiting:%7", workspace: "delta", reason: "after reset", refs: {"pane" => "%7"}) }
    let(:documents) { [document, {"cursor" => "d1.1", "situations" => [reset], "counts" => {}}] }
    let(:follow) do
      lambda do |out, sleeper|
        out.puts JSON.generate({"type" => "follow_started", "cursor" => "d1.5", "counts" => {}})
        out.puts JSON.generate({"type" => "situation_updated", "situation" => stuck, "cursor" => "d1.0"})
        loop { sleeper.call(0.25) }
      rescue Interrupt
        nil
      end
    end

    it "reads the document again" do
      keys.replace([{until: -> { last_frame.include?("delta") }, key: "q"}])

      run_cockpit

      expect(last_frame).to include("delta")
      expect(last_frame).not_to include("alpha")
      expect(digest_calls.count { |c| !c[:follow] }).to eq(2)
      follow_thread_ended
    end
  end
end
