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
  let(:paused) { situation("run-paused:wr_4", klass: "stuck", workspace: "alpha", reason: "run is paused", refs: {"run" => "wr_4"}) }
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

  # When the saved document was saved; nil reads as no saved state yet.
  let(:saved_at) { "2026-12-06T11:59:00Z" }
  # The saved document the first live frame reads; nil takes the next one-shot document.
  let(:saved_document) { nil }

  let(:digest_factory) do
    docs = documents
    calls = digest_calls
    threads = follow_threads
    slept = sleeps
    script = follow
    saved_doc = saved_document
    stamp = saved_at
    lambda do |output:, sleeper:|
      Class.new do
        define_method(:call) do |json: false, follow: false, only: nil, since: nil, saved: false|
          calls << {json: json, follow: follow, only: only, since: since, saved: saved}
          if follow
            threads << Thread.current
            script.call(output, ->(seconds) {
              slept << seconds
              sleeper.call(seconds)
            })
          elsif saved
            doc = saved_doc || ((docs.size > 1) ? docs.shift : docs.first)
            output.puts JSON.generate(doc.merge("saved_at" => stamp))
          else
            output.puts JSON.generate((docs.size > 1) ? docs.shift : docs.first)
          end
        end
      end.new
    end
  end

  # Scripted keys and recorded frames. A step `{until: -> { ... }, key:}` reads as a timeout until its condition
  # holds (or 2s pass), then gives its key. When the script runs out it gives Ctrl-C, so no loop runs on. Given
  # +ready+, no key comes before it holds for the frames drawn (or 2s pass).
  let(:terminal_class) do
    Class.new do
      attr_reader :frames, :closed, :lines, :prompts

      def initialize(keys, size, ready = nil)
        @keys = keys
        @size = size
        @ready = ready
        @frames = []
        @closed = false
        @lines = []
        @prompts = []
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

      def read_line(prompt, row: nil)
        @prompts << [prompt, row]
        @lines.shift
      end

      def read_key(timeout:)
        if @ready
          @ready_deadline ||= Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
          unless @ready.call(@frames) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > @ready_deadline
            sleep 0.005
            return nil
          end
          @ready = nil
        end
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
  # Whether the scripted keys wait for the first fold to land: the header no longer marks saved or reading state.
  let(:await_fold) { true }
  let(:folded) do
    lambda do |frames|
      frame = frames.last.to_s
      !frame.include?(Workspace::CockpitView::UPDATING) && !frame.include?(Workspace::CockpitView::READING)
    end
  end
  let(:terminal) { terminal_class.new(keys, [20, 100], (folded if await_fold)) }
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

  # The frames drawn once the first fold landed, without the saved frame drawn before it.
  def folded_frames
    terminal.frames.reject do |frame|
      frame.include?(Workspace::CockpitView::UPDATING) || frame.include?(Workspace::CockpitView::READING)
    end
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
      expect(digest_calls).to eq([{json: true, follow: false, only: nil, since: nil, saved: false}])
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
      expect(folded_frames.size).to eq(1)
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

  it "starts the follow thread after the saved document's cursor with the classes asked for" do
    run_cockpit(only: ["need"])

    expect(digest_calls).to eq([
      {json: true, follow: false, only: ["need"], since: nil, saved: true},
      {json: true, follow: true, only: ["need"], since: "d1.5", saved: false}
    ])
  end

  it "moves with j, k and the arrows" do
    selected = ->(name) { -> { last_frame.match?(/^> #{name}/) } }
    keys.replace(["j", {until: selected.call("beta"), key: "k"}, {until: selected.call("alpha"), key: :down},
      {until: selected.call("beta"), key: :up}, {until: selected.call("alpha"), key: "q"}])

    run_cockpit

    marks = folded_frames.map { |frame| plain(frame)[/^> (\w+)/, 1] }
    expect(marks).to eq(%w[alpha beta alpha beta alpha])
  end

  it "toggles the detail block on Enter" do
    keys.replace([:enter, {until: -> { !last_frame.include?("Reason:") }, key: :enter},
      {until: -> { last_frame.include?("Reason:") }, key: "q"}])

    run_cockpit

    expect(folded_frames.map { |frame| frame.include?("Reason:") }).to eq([true, false, true])
  end

  it "does nothing on Esc, a timeout or an unknown key" do
    keys.replace([:escape, nil, :unknown, "q"])

    run_cockpit

    expect(folded_frames.size).to eq(1)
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

  describe "resume, approve and inbox done" do
    let(:workflow_output) { StringIO.new }
    let(:workflow_error_output) { StringIO.new }
    let(:inbox_output) { StringIO.new }
    let(:inbox_error_output) { StringIO.new }
    let(:calls) { [] }
    let(:resume_row) { {"outcome" => "resumed"} }
    let(:workflow_double) do
      recorded = calls
      out = workflow_output
      err = workflow_error_output
      row = resume_row
      Class.new do
        define_method(:resume) do |run:, caller_pane: nil|
          recorded << [:resume, run, caller_pane]
          out.puts "Run #{run} resumed"
          err.puts "Warn: restart hint" if row["hint"]
          row
        end

        define_method(:unpause) do |run:, caller_pane: nil|
          recorded << [:unpause, run, caller_pane]
          raise Workspace::Error, "run is not paused" if row["refuse_unpause"]
          {"outcome" => "unpaused", "message" => "Started the step that was held."}
        end

        define_method(:approve) do |run:, step: nil, caller_pane: nil|
          recorded << [:approve, run, step, caller_pane]
          out.puts "Approved #{step}"
          {"outcome" => "approved"}
        end
      end.new
    end
    let(:inbox_result) { {exit_code: 0, results: [{"id" => "i1", "outcome" => "resolved"}, {"id" => "i2", "outcome" => "resolved"}]} }
    let(:inbox_double) do
      recorded = calls
      result = inbox_result
      Class.new do
        define_method(:done) do |ids, target: {}|
          recorded << [:done, ids, target]
          result
        end
      end.new
    end
    let(:lock_wait) { situation("lock-wait:wr_3:x", klass: "stuck", workspace: "alpha", refs: {"run" => "wr_3"}) }
    let(:inbox_group) { situation("inbox-group:ws", workspace: nil, refs: {"inbox" => %w[i1 i2]}) }
    let(:selection) { [stuck, gate] }
    let(:document) { {"schema_version" => 1, "ok" => true, "cursor" => "d1.5", "situations" => selection, "counts" => {}} }
    let(:command) do
      described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock, workflow: workflow_double, workflow_output: workflow_output,
        workflow_error_output: workflow_error_output, inbox: inbox_double, inbox_output: inbox_output,
        inbox_error_output: inbox_error_output, env: {"TMUX_PANE" => "%1"})
    end

    def wait_for(text, key)
      {until: -> { last_frame.include?(text) }, key: key}
    end

    it "r asks first naming the run, and runs only after y, passing the caller pane" do
      keys.replace(["r", wait_for("Resume run wr_1? (y/N)", "y"), wait_for("Run wr_1 resumed", "q")])

      run_cockpit

      expect(calls).to eq([[:resume, "wr_1", "%1"]])
      expect(output.string).to be_empty
    end

    context "with a paused run" do
      let(:selection) { [paused] }

      it "u declines on n and calls nothing" do
        keys.replace(["u", wait_for("Unpause run wr_4? (y/N)", "n"), wait_for("Cancelled: Unpause run wr_4", "q")])

        run_cockpit

        expect(calls).to eq([])
      end

      it "u calls unpause with the run and caller pane after y" do
        keys.replace(["u", wait_for("Unpause run wr_4? (y/N)", "y"), wait_for("Started the step that was held.", "q")])

        run_cockpit

        expect(calls).to eq([[:unpause, "wr_4", "%1"]])
      end

      it "r is not offered on a paused run" do
        keys.replace(["r", wait_for("not available", "q")])

        run_cockpit

        expect(calls).to eq([])
      end

      it "shows a refused unpause on the status line" do
        resume_row["refuse_unpause"] = true
        keys.replace(["u", wait_for("(y/N)", "y"), wait_for("run is not paused", "q")])

        run_cockpit

        expect(last_frame).to include("run is not paused")
      end
    end

    context "when the feed resolves the confirmed situation" do
      let(:release) { Queue.new }
      let(:follow) do
        gate_queue = release
        resolved = stuck.merge("state" => "resolved", "rev" => 2)
        lambda do |out, sleeper|
          out.puts JSON.generate({"type" => "follow_started", "cursor" => "d1.5", "counts" => {}})
          gate_queue.pop
          out.puts JSON.generate({"type" => "situation_resolved", "cursor" => "d1.6", "situation" => resolved})
          loop { sleeper.call(0.25) }
        rescue Interrupt
          nil
        end
      end

      it "does nothing on y and says the situation changed or resolved" do
        gone = {until: -> {
          release << :go if release.empty? && release.num_waiting > 0
          last_frame.include?("(y/N)") && !last_frame.include?("step plan failed")
        }, key: "y"}
        keys.replace(["r", gone, wait_for("nothing done", "q")])

        run_cockpit

        expect(calls).to be_empty
        expect(last_frame).to include("Resume run wr_1: the situation changed or resolved; nothing done")
      end
    end

    context "when a reload reads a damaged document" do
      let(:broken) do
        Class.new { define_method(:to_json) { |*| "{not json" } }.new
      end
      let(:documents) { [document, broken] }
      let(:follow) do
        lambda do |out, sleeper|
          out.puts JSON.generate({"type" => "follow_started", "cursor" => "d1.5", "counts" => {}})
          out.puts JSON.generate({"type" => "situation_updated", "cursor" => "d1.1", "situation" => stuck})
          loop { sleeper.call(0.25) }
        rescue Interrupt
          nil
        end
      end

      it "shows a status and keeps the key loop going" do
        keys.replace([wait_for("Could not read the digest again", "q")])

        run_cockpit

        expect(last_frame).to include("Could not read the digest again")
      end
    end

    it "runs nothing for n, Esc or any other key, and says it was cancelled" do
      keys.replace(["r", wait_for("(y/N)", "n"), wait_for("Cancelled: Resume run wr_1", "r"),
        wait_for("(y/N)", :escape), wait_for("Cancelled", "r"), wait_for("(y/N)", "Y"), wait_for("Cancelled", "q")])

      run_cockpit

      expect(calls).to be_empty
    end

    it "shows the returned hint on the status line, and a hint written to error_output never reaches the terminal" do
      resume_row["hint"] = "Step restarts from scratch"
      keys.replace(["r", wait_for("(y/N)", "y"), wait_for("Step restarts from scratch", "q")])

      run_cockpit

      expect(last_frame).to include("Step restarts from scratch")
      expect(output.string).to be_empty
      expect(terminal.frames.join).not_to include("Warn:")
    end

    context "with a stuck lock-wait" do
      let(:selection) { [lock_wait] }

      it "does not offer r" do
        keys.replace(["r", wait_for("not available here", "q")])

        run_cockpit

        expect(calls).to be_empty
        expect(last_frame).not_to include("(y/N)")
      end
    end

    it "a approves the gate's step from its key after y" do
      keys.replace(["j", "a", wait_for("Approve step plan of run wr_2? (y/N)", "y"), wait_for("Approved plan", "q")])

      run_cockpit

      expect(calls).to eq([[:approve, "wr_2", "plan", "%1"]])
    end

    it "shows an approve error such as bound_pane, with its hint, and keeps going" do
      allow(workflow_double).to receive(:approve).and_raise(Workspace::Error.new("A gate is passed by a person: this pane is bound.\nRun it from another terminal.", code: "bound_pane"))
      keys.replace(["j", "a", wait_for("(y/N)", "y"), wait_for("Run it from another terminal.", "k"), wait_for("> alpha", "q")])

      run_cockpit

      expect(terminal.frames.map { |f| plain(f) }.find { |f| f.include?("bound") }).to include(" — Run it from another terminal.")
    end

    it "never says Resumed for a failed or unchanged outcome, and shows the outcome and message" do
      resume_row.replace("outcome" => "unchanged", "message" => "Nothing was done: already running.")
      keys.replace(["r", wait_for("(y/N)", "y"), wait_for("Resume unchanged: Nothing was done: already running.", "q")])

      run_cockpit

      expect(terminal.frames.map { |f| plain(f) }.join).not_to include("Resumed wr_1")
    end

    it "shows the message of an error that is not a Workspace::Error and keeps the loop going" do
      allow(workflow_double).to receive(:resume).and_raise(Errno::ENOENT, "run file")
      keys.replace(["r", wait_for("(y/N)", "y"), wait_for("No such file", "j"), wait_for("> beta", "q")])

      run_cockpit

      expect(last_frame).to match(/^> beta/)
    end

    it "shows a resume error on the status line" do
      allow(workflow_double).to receive(:resume).and_raise(Workspace::Error, "run is not active")
      keys.replace(["r", wait_for("(y/N)", "y"), wait_for("run is not active", "q")])

      run_cockpit

      expect(last_frame).to include("run is not active")
    end

    context "with an inbox group" do
      let(:selection) { [inbox_group] }

      it "d asks with the item count and calls done with all ids and target {} though the workspace is nil" do
        keys.replace(["d", wait_for("Mark 2 inbox items done? (y/N)", "y"), wait_for("Marked 2 inbox items done", "q")])

        run_cockpit

        expect(calls).to eq([[:done, %w[i1 i2], {}]])
      end

      it "reports a partial outcome" do
        inbox_result.replace(exit_code: 3, results: [{"id" => "i1", "outcome" => "resolved"}, {"id" => "i2", "outcome" => "failed", "error" => "no such item"}])
        keys.replace(["d", wait_for("(y/N)", "y"), wait_for("1 of 2", "q")])

        run_cockpit

        expect(last_frame).to include("Marked 1 of 2 inbox items done; 1 failed: no such item")
      end

      it "reports a failure" do
        inbox_result.replace(exit_code: 1, results: [{"id" => "i1", "outcome" => "failed", "error" => "store unreadable"}, {"id" => "i2", "outcome" => "failed", "error" => "x"}])
        keys.replace(["d", wait_for("(y/N)", "y"), wait_for("Could not mark done", "q")])

        run_cockpit

        expect(last_frame).to include("Could not mark done: store unreadable")
      end

      it "makes no call when cancelled" do
        keys.replace(["d", wait_for("(y/N)", "n"), wait_for("Cancelled", "q")])

        run_cockpit

        expect(calls).to be_empty
      end
    end

    it "says not available here when the workflow or inbox was not injected" do
      bare = described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock)
      keys.replace(["r", wait_for("not available here", "q")])
      runner = Thread.new { bare.call(tty: true) }
      expect(runner.join(3)).not_to be_nil

      expect(last_frame).to include("not available here")
    end
  end

  describe "answering an ask" do
    let(:ask_output) { StringIO.new }
    let(:ask_error_output) { StringIO.new }
    let(:calls) { [] }
    let(:answer_error) { nil }
    let(:error_only_when_delivering) { false }
    let(:ask_double) do
      recorded = calls
      out = ask_output
      error = answer_error
      only_delivering = error_only_when_delivering
      Class.new do
        define_method(:answer) do |id, answer, working_dir: Dir.pwd, json: false, deliver: false|
          recorded << [:answer, id, answer, working_dir, deliver]
          raise error if error && (deliver || !only_delivering)
          out.puts "Answered #{id}"
          {exit_code: 0}
        end
      end.new
    end
    let(:detected) { {"/tmp/beta-root" => "beta"} }
    let(:detector) do
      map = detected
      detect_calls = calls
      Class.new do
        define_method(:detect) do |dir|
          detect_calls << [:detect, dir]
          map[dir]
        end
      end.new
    end
    let(:roots) { {"beta" => "/tmp/beta-root"} }
    let(:asked) { situation("ask:beta:q1", klass: "default", workspace: "beta", reason: "Ship it now?", refs: {"ask" => "q1", "pane" => "%4"}) }
    let(:document) { {"schema_version" => 1, "ok" => true, "cursor" => "d1.5", "situations" => [asked], "counts" => {}} }
    let(:command) do
      described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock, ask: ask_double, ask_output: ask_output, ask_error_output: ask_error_output,
        workspace_root: ->(name) { roots[name] }, project_detector: detector)
    end

    def wait_for(text, key)
      {until: -> { last_frame.include?(text) }, key: key}
    end

    it "i shows the question, reads a line and answers in the asking workspace's checkout, not the cockpit's" do
      terminal.lines << "yes, ship"
      keys.replace(["i", wait_for("Answered q1", "q")])

      Dir.mktmpdir { |elsewhere| Dir.chdir(elsewhere) { run_cockpit } }

      expect(calls).to eq([[:detect, "/tmp/beta-root"], [:answer, "q1", "yes, ship", "/tmp/beta-root", true]])
      expect(terminal.prompts.first.first).to include("beta asks: Ship it now?")
      expect(terminal.prompts.first.last).to eq(19)
      expect(output.string).to be_empty
    end

    it "makes no call for an empty line or Esc, and says it was cancelled" do
      terminal.lines.concat(["  ", nil])
      keys.replace(["i", wait_for("Cancelled: answer to q1", "i"), wait_for("Cancelled", "q")])

      run_cockpit

      expect(calls.none? { |c| c.first == :answer }).to be(true)
      expect(terminal.prompts.size).to eq(2)
    end

    context "when the workspace is gone" do
      let(:roots) { {} }

      it "says it can't reach its questions and makes no call" do
        keys.replace(["i", wait_for("can't reach beta's questions", "q")])

        run_cockpit

        expect(calls).to be_empty
        expect(terminal.prompts).to be_empty
      end
    end

    context "when the checkout belongs to another workspace" do
      let(:detected) { {"/tmp/beta-root" => "gamma"} }

      it "says it can't reach its questions and makes no answer call" do
        keys.replace(["i", wait_for("can't reach beta's questions", "q")])

        run_cockpit

        expect(calls).to eq([[:detect, "/tmp/beta-root"]])
        expect(terminal.prompts).to be_empty
      end
    end

    context "when the ask has no pane" do
      let(:answer_error) { Workspace::Error.new("Question 'q1' wasn't asked from a tmux pane.\nAnswer it without --deliver.", code: "no_pane") }
      let(:error_only_when_delivering) { true }

      it "answers again without delivery and says it was not typed" do
        terminal.lines << "fine"
        keys.replace(["i", wait_for("Answered q1 (not typed: no pane)", "q")])

        run_cockpit

        expect(calls.select { |c| c.first == :answer }).to eq([
          [:answer, "q1", "fine", "/tmp/beta-root", true],
          [:answer, "q1", "fine", "/tmp/beta-root", false]
        ])
      end
    end

    context "when delivery fails for another reason" do
      let(:answer_error) { Workspace::Error.new("pane %4 is gone", code: "stale_pane") }

      it "shows the error and does not answer again" do
        terminal.lines << "fine"
        keys.replace(["i", wait_for("pane %4 is gone", "q")])

        run_cockpit

        expect(calls.count { |c| c.first == :answer }).to eq(1)
      end
    end

    context "when the ask was already answered" do
      let(:answer_error) { Workspace::Error.new("Question 'q1' is already answered.\nSee `workspace ask list`.", code: "x") }

      it "shows the error on the status line" do
        terminal.lines << "late"
        keys.replace(["i", wait_for("already answered", "q")])

        run_cockpit

        expect(last_frame).to include("Question 'q1' is already answered. — See `workspace ask list`.")
      end
    end

    it "says not available here when the ask collaborators were not injected" do
      bare = described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock)
      keys.replace(["i", wait_for("not available here", "q")])
      runner = Thread.new { bare.call(tty: true) }
      expect(runner.join(3)).not_to be_nil

      expect(terminal.prompts).to be_empty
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

  describe "the Work section" do
    def work_item(id, title, queue: {"workspace" => "ws"}, position: 1)
      {"id" => id, "kind" => "queue", "state" => "queued", "title" => title, "workspace" => "ws", "project" => "proj",
       "queue" => queue, "position" => position, "tmux" => {},
       "reason" => {"code" => "queued", "text" => "waiting", "since" => "2026-12-06T11:00:00Z"}}
    end

    let(:first_items) { [work_item("queue:ws:1", "first job")] }
    let(:work_reads) { [] }
    let(:work_items) do
      reads = work_reads
      items = first_items
      lambda do
        reads << 1
        items
      end
    end

    it "once draws the work rows with their queue and position" do
      bare = described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock, work_items: work_items)

      bare.call(once: true, height: 30)

      expect(work_reads.size).to eq(1)
      expect(output.string).to include("WORK (1)").and include("first job").and include("ws#1")
    end

    it "once says work is partial when the work document is not complete" do
      bare = described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock, work_items: -> { {"items" => first_items, "complete" => false} })

      bare.call(once: true, height: 30)

      expect(output.string).to include("first job").and include("work partial")
    end

    it "once shows a failing read on the status line and no rows" do
      bare = described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock, work_items: -> { raise Workspace::Error, "queue file unreadable" })

      bare.call(once: true, height: 30)

      expect(output.string).to include("Could not read work: queue file unreadable")
      expect(output.string).not_to include("WORK (")
    end

    context "the first live frame, while the fold and the full work read are blocked" do
      let(:fold_gate) { Queue.new }
      let(:work_gate) { Queue.new }
      let(:saved_document) { {"schema_version" => 1, "ok" => true, "cursor" => "d1.4", "situations" => [stuck], "counts" => {}} }
      let(:follow) do
        gate = fold_gate
        opened = gate_situation
        lambda do |out, sleeper|
          gate.pop
          out.puts JSON.generate({"type" => "follow_started", "cursor" => "d1.5", "counts" => {}})
          out.puts JSON.generate({"type" => "situation_updated", "situation" => opened, "cursor" => "d1.5"})
          loop { sleeper.call(0.25) }
        rescue Interrupt
          nil
        end
      end
      let(:gate_situation) { gate }
      let(:first_reads) { [] }
      let(:await_fold) { false }
      let(:calls) { [] }
      let(:workflow_output) { StringIO.new }
      let(:wq_output) { StringIO.new }
      let(:workflow_double) do
        recorded = calls
        out = workflow_output
        Class.new do
          define_method(:approve) do |run:, step: nil, caller_pane: nil|
            recorded << [:approve, run, step]
            out.puts "Approved #{step}"
            {"outcome" => "approved"}
          end
        end.new
      end
      let(:work_queue_double) do
        recorded = calls
        out = wq_output
        Class.new do
          define_method(:hold) do |id:, name: nil, project: nil|
            recorded << [:hold, id, name]
            out.puts "Held #{id}"
            []
          end
        end.new
      end
      let(:command) do
        gate = work_gate
        reads = work_reads
        quick = first_reads
        described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
          output: output, clock: clock, work_interval: 60,
          workflow: workflow_double, workflow_output: workflow_output, workflow_error_output: StringIO.new,
          work_queue: work_queue_double, work_queue_output: wq_output, work_queue_error_output: StringIO.new,
          work_items: lambda {
            reads << 1
            gate.pop
            [work_item("queue:ws:1", "full job")]
          },
          first_work_items: lambda {
            quick << 1
            [work_item("queue:ws:1", "quick job")]
          })
      end

      # Waits until both readers are blocked, keeps the frames drawn so far, then releases both.
      def release_when_blocked(drawn)
        lambda do
          next false unless fold_gate.num_waiting > 0 && work_gate.num_waiting > 0
          drawn.replace(terminal.frames.map { |frame| plain(frame) }) if drawn.empty?
          fold_gate << :go if fold_gate.empty?
          work_gate << :go if work_gate.empty?
          true
        end
      end

      it "is drawn from the saved state before either returns, and the rows fill in after release" do
        drawn = []
        keys.replace([{until: release_when_blocked(drawn), key: nil},
          {until: -> { last_frame.include?("beta") && last_frame.include?("full job") }, key: "q"}])

        run_cockpit

        expect(drawn).not_to be_empty
        expect(drawn.first).to include("alpha").and include("quick job")
        expect(drawn.first).not_to include("beta")
        expect(drawn.first).not_to include("full job")
        expect(drawn.first).not_to include(described_class::READING)
        expect(last_frame).to include("alpha").and include("beta").and include("full job")
        expect(last_frame).not_to include("quick job")
        expect(first_reads.size).to eq(1)
        expect(work_reads.size).to eq(1)
        expect(digest_calls.first).to include(saved: true, follow: false)
        expect(digest_calls.last).to include(follow: true, since: "d1.4")
        expect(digest_calls.count { |c| !c[:follow] }).to eq(1)
        follow_thread_ended
      end

      it "marks the header as saved and updating until the fold lands" do
        drawn = []
        keys.replace([{until: release_when_blocked(drawn), key: nil},
          {until: -> { last_frame.include?("beta") }, key: "q"}])

        run_cockpit

        expect(drawn.first.lines.first).to include("1 stuck · saved 1m ago, #{Workspace::CockpitView::UPDATING}")
        expect(last_frame.lines.first).not_to include(Workspace::CockpitView::UPDATING)
      end

      context "with a gate in the saved state" do
        let(:saved_document) { {"schema_version" => 1, "ok" => true, "cursor" => "d1.4", "situations" => [gate], "counts" => {}} }

        it "a then y calls nothing and says it is still reading until the fold lands, then approves" do
          before_fold = nil
          asked_before_fold = nil
          release_fold = lambda do
            next false unless last_frame.include?(described_class::STILL_READING)
            before_fold = calls.dup
            asked_before_fold = terminal.frames.any? { |frame| frame.include?("(y/N)") }
            fold_gate << :go if fold_gate.empty?
            work_gate << :go if work_gate.empty?
            true
          end
          keys.replace([{until: -> { fold_gate.num_waiting > 0 }, key: "a"},
            {until: release_fold, key: "y"},
            {until: -> { !last_frame.include?(Workspace::CockpitView::UPDATING) }, key: "a"},
            {until: -> { last_frame.include?("Approve step plan of run wr_2? (y/N)") }, key: "y"},
            {until: -> { last_frame.include?("Approved plan") }, key: "q"}])

          run_cockpit

          expect(before_fold).to eq([])
          expect(asked_before_fold).to be(false)
          expect(calls).to eq([[:approve, "wr_2", "plan"]])
        end
      end

      it "refuses a work row's key until the full work read lands, after the fold has" do
        keys.replace([{until: -> {
          fold_gate << :go if fold_gate.empty? && fold_gate.num_waiting > 0
          work_gate.num_waiting > 0 && !last_frame.include?(Workspace::CockpitView::UPDATING)
        }, key: "j"},
          {until: -> { last_frame.match?(/^> beta/) }, key: "j"},
          {until: -> { last_frame.match?(/^> ws .*quick job/) }, key: "h"},
          {until: -> {
            next false unless last_frame.include?(described_class::STILL_READING)
            work_gate << :go if work_gate.empty?
            true
          }, key: nil},
          {until: -> { last_frame.include?("full job") }, key: "h"},
          {until: -> { last_frame.include?("(y/N)") }, key: "y"},
          {until: -> { last_frame.include?("Held 1") }, key: "q"}])

        run_cockpit

        expect(calls).to eq([[:hold, "1", "ws"]])
      end

      context "with no saved state and no cursor" do
        let(:saved_at) { nil }
        let(:saved_document) { {"schema_version" => 1, "ok" => true, "situations" => [], "counts" => {}} }

        it "shows the empty groups and says it is reading, then the fold fills it from the first revision" do
          drawn = []
          keys.replace([{until: release_when_blocked(drawn), key: nil},
            {until: -> { last_frame.include?("beta") && last_frame.include?("full job") }, key: "q"}])

          run_cockpit

          expect(drawn.first).to include(described_class::READING)
          expect(drawn.first.lines.first).to include(Workspace::CockpitView::READING)
          expect(drawn.first).not_to include(Workspace::DigestDocument::ALL_CLEAR)
          expect(drawn.first).not_to include("alpha")
          expect(last_frame).to include("beta").and include("full job")
          expect(last_frame).not_to include(described_class::READING)
          expect(digest_calls.last).to include(follow: true, since: "d1.0")
          follow_thread_ended
        end
      end
    end

    context "while live, after a digest change" do
      let(:release) { Queue.new }
      let(:reads) { Queue.new }
      let(:follow) do
        gate = release
        lambda do |out, sleeper|
          out.puts JSON.generate({"type" => "follow_started", "cursor" => "d1.5", "counts" => {}})
          gate.pop
          out.puts JSON.generate({"type" => "situation_updated", "cursor" => "d1.6", "situation" => stuck.merge("rev" => 2)})
          loop { sleeper.call(0.25) }
        rescue Interrupt
          nil
        end
      end
      let(:command) do
        queue = reads
        described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
          output: output, clock: clock, work_interval: 60, work_items: -> { queue.pop })
      end

      it "rereads the items and shows a new queued item" do
        reads << [work_item("queue:ws:1", "first job")]
        reads << [work_item("queue:ws:1", "first job"), work_item("queue:ws:2", "second job", position: 2)]
        keys.replace([{until: -> {
          release << :go if release.empty? && release.num_waiting > 0
          last_frame.include?("first job")
        }, key: :down}, {until: -> { last_frame.include?("second job") }, key: "q"}])

        run_cockpit

        expect(last_frame).to include("WORK (2)").and include("second job").and include("ws#2")
        follow_thread_ended
      end

      it "keeps the old rows and shows the error when a reread fails" do
        reads << [work_item("queue:ws:1", "first job")]
        reads << StandardError.new("boom")
        failing = Class.new do
          def initialize(queue) = @queue = queue

          def call
            item = @queue.pop
            raise item if item.is_a?(Exception)
            item
          end
        end.new(reads)
        failing_command = described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
          output: output, clock: clock, work_interval: 60, work_items: failing)
        keys.replace([{until: -> {
          release << :go if release.empty? && release.num_waiting > 0
          last_frame.include?("Could not read work: boom")
        }, key: "q"}])

        runner = Thread.new { failing_command.call(tty: true) }
        runner.report_on_exception = false
        expect(runner.join(3)).not_to be_nil
        expect(last_frame).to include("first job").and include("Could not read work: boom")
        follow_thread_ended
      end
    end

    context "when digest changes come while a reread is running" do
      let(:lines) { Queue.new }
      let(:read_gate) { Queue.new }
      let(:work_threads) { [] }
      let(:follow) do
        gate = lines
        lambda do |out, sleeper|
          out.puts JSON.generate({"type" => "follow_started", "cursor" => "d1.5", "counts" => {}})
          (1..5).each do |n|
            gate.pop
            out.puts JSON.generate({"type" => "situation_updated", "cursor" => "d1.#{5 + n}",
                                    "situation" => stuck.merge("rev" => 1 + n, "reason" => "change #{n}")})
          end
          loop { sleeper.call(0.25) }
        rescue Interrupt
          nil
        end
      end
      let(:command) do
        reads = work_reads
        gate = read_gate
        threads = work_threads
        source = lambda do
          reads << 1
          case reads.size
          when 1 then [work_item("queue:ws:1", "first job")]
          when 2
            threads << Thread.current
            gate.pop
            [work_item("queue:ws:1", "second read")]
          else [work_item("queue:ws:1", "read #{reads.size}")]
          end
        end
        described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
          output: output, clock: clock, work_interval: 60, work_items: source)
      end

      it "makes one reread for the whole burst, not one per change" do
        keys.replace([
          {until: -> { lines.num_waiting > 0 }, key: nil},
          {until: -> {
            lines << :go if lines.empty? && lines.num_waiting > 0 && work_reads.size == 1
            read_gate.num_waiting > 0
          }, key: nil},
          {until: -> {
            lines << :go if lines.empty? && lines.num_waiting > 0
            last_frame.include?("change 5")
          }, key: nil},
          {until: -> {
            read_gate << :go if read_gate.num_waiting > 0
            last_frame.include?("read 3") && work_threads.first.status == "sleep"
          }, key: "q"}
        ])

        run_cockpit

        expect(last_frame).to include("read 3")
        expect(work_reads.size).to eq(3)
        expect(work_threads.first.join(1)).not_to be_nil
        follow_thread_ended
      end
    end

    context "when the work source raises something other than a StandardError" do
      let(:command) do
        reads = work_reads
        source = lambda do
          reads << 1
          raise NotImplementedError, "loader broke" if reads.size > 1
          [work_item("queue:ws:1", "first job")]
        end
        described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
          output: output, clock: clock, work_interval: 0.01, work_items: source)
      end

      it "says the work feed stopped, keeps the rows and makes no more reads" do
        keys.replace([{until: -> { last_frame.include?("Work feed stopped") }, key: "q"}])

        run_cockpit

        expect(last_frame).to include("Work feed stopped: loader broke").and include("first job")
        expect(work_reads.size).to eq(2)
        follow_thread_ended
      end
    end

    context "when a reread hangs at quit" do
      let(:blocked) { Queue.new }
      let(:work_threads) { [] }
      let(:command) do
        reads = work_reads
        hang = blocked
        threads = work_threads
        source = lambda do
          reads << 1
          return [work_item("queue:ws:1", "first job")] if reads.size == 1
          threads << Thread.current
          hang.pop
        end
        described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
          output: output, clock: clock, work_interval: 0.01, join_timeout: 0.05, work_items: source)
      end

      it "returns within the join limit and leaves no work thread behind" do
        quit_at = nil
        keys.replace([{until: -> {
          next false unless blocked.num_waiting > 0
          quit_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        }, key: "q"}])

        run_cockpit

        expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - quit_at).to be < 0.9
        expect(work_threads.first.alive?).to be(false)
        expect(work_reads.size).to eq(2)
        follow_thread_ended
      end
    end
  end

  context "when the follow thread ends before its first line" do
    let(:saved_at) { nil }
    let(:saved_document) { {"schema_version" => 1, "ok" => true, "situations" => [], "counts" => {}} }
    let(:await_fold) { false }
    let(:ending) { nil }
    let(:follow) do
      raised = ending
      lambda do |_out, _sleeper|
        raise raised if raised
        nil
      end
    end

    it "stops saying it is reading and says the feed stopped" do
      keys.replace([{until: -> { last_frame.include?(described_class::FEED_ENDED) }, key: "q"}])

      run_cockpit

      expect(last_frame).to include(described_class::FEED_ENDED)
      expect(last_frame).not_to include(Workspace::CockpitView::READING)
      expect(last_frame).not_to include(described_class::READING)
      follow_thread_ended
    end

    context "on an Interrupt the cockpit did not ask for" do
      let(:ending) { Interrupt }

      it "stops saying it is reading and says the feed stopped" do
        keys.replace([{until: -> { last_frame.include?(described_class::FEED_ENDED) }, key: "q"}])

        run_cockpit

        expect(last_frame).to include(described_class::FEED_ENDED)
        expect(last_frame).not_to include(Workspace::CockpitView::READING)
        follow_thread_ended
      end
    end
  end

  context "when the follow thread raises something other than a StandardError" do
    let(:follow) do
      lambda do |out, _sleeper|
        out.puts JSON.generate({"type" => "follow_started", "cursor" => "d1.5", "counts" => {}})
        raise NotImplementedError, "digest loader broke"
      end
    end

    it "shows the live feed stopped on the status line" do
      keys.replace([{until: -> { last_frame.include?("Live feed stopped") }, key: "q"}])

      run_cockpit

      expect(last_frame).to include("Live feed stopped: digest loader broke")
      follow_thread_ended
    end
  end
  context "when the follow thread ends before the first fold, over a saved gate" do
    let(:saved_document) { {"schema_version" => 1, "ok" => true, "cursor" => "d1.4", "situations" => [gate], "counts" => {}} }
    let(:await_fold) { false }
    let(:calls) { [] }
    let(:follow) { ->(_out, _sleeper) {} }
    let(:workflow_double) do
      recorded = calls
      Class.new do
        define_method(:approve) do |run:, step: nil, caller_pane: nil|
          recorded << [:approve, run, step]
          {"outcome" => "approved"}
        end
      end.new
    end
    let(:command) do
      described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock, workflow: workflow_double, workflow_output: StringIO.new,
        workflow_error_output: StringIO.new)
    end

    it "keeps a and y inert, says why, and stops saying updating" do
      keys.replace([{until: -> { last_frame.include?(described_class::FEED_ENDED) }, key: "a"},
        {until: -> { last_frame.include?("#{described_class::FEED_ENDED}; nothing was done.") }, key: "y"},
        {until: -> { terminal.frames.size > 3 && last_frame.include?(described_class::FEED_ENDED) }, key: "q"}])

      run_cockpit

      expect(calls).to be_empty
      expect(terminal.frames.none? { |frame| frame.include?("(y/N)") }).to be(true)
      expect(terminal.frames.any? { |frame| plain(frame).include?("#{described_class::FEED_ENDED}; nothing was done.") }).to be(true)
      expect(last_frame).not_to include(described_class::STILL_READING)
      expect(last_frame).not_to include(Workspace::CockpitView::UPDATING)
      expect(last_frame).to include("beta")
    end
  end

  context "when the follow thread ends before the first fold, with no saved state" do
    let(:saved_at) { nil }
    let(:saved_document) { {"schema_version" => 1, "ok" => true, "situations" => [], "counts" => {}} }
    let(:await_fold) { false }
    let(:follow) { ->(_out, _sleeper) {} }

    it "says the digest could not be read, not all clear" do
      keys.replace([{until: -> { last_frame.include?(described_class::FEED_ENDED) }, key: "q"}])

      run_cockpit

      expect(last_frame.lines.first).to include(Workspace::CockpitView::UNREAD)
      expect(last_frame).to include("Nothing to show: #{Workspace::CockpitView::UNREAD}.")
      expect(last_frame).not_to include(Workspace::DigestDocument::ALL_CLEAR)
      expect(last_frame).not_to include(Workspace::CockpitView::READING)
    end
  end

  describe "a work row before the full work read lands" do
    def queued(title, pane: nil)
      {"id" => "queue:ws:1", "kind" => "queue", "state" => "queued", "title" => title, "workspace" => "ws",
       "project" => "proj", "queue" => {"workspace" => "ws"}, "position" => 1, "tmux" => pane ? {"pane" => pane} : {},
       "reason" => {"code" => "queued", "text" => "waiting", "since" => "2026-12-06T11:00:00Z"}}
    end

    let(:saved_document) { {"schema_version" => 1, "ok" => true, "cursor" => "d1.4", "situations" => [], "counts" => {}} }
    let(:work_gate) { Queue.new }
    let(:calls) { [] }
    let(:first_pane) { nil }
    let(:full_read) { -> { work_gate.pop } }
    let(:focus_double) do
      recorded = calls
      Class.new do
        define_method(:call) do |project, **options|
          recorded << [:focus, project, options]
        end
      end.new
    end
    let(:command) do
      read = full_read
      pane = first_pane
      described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock, work_interval: 60, join_timeout: 0.2, focus: focus_double,
        focus_output: StringIO.new, work_items: -> { read.call },
        first_work_items: -> { [queued("quick job", pane: pane)] })
    end

    context "when the full read fails" do
      let(:full_read) { -> { raise StandardError, "boom" } }

      it "shows the work error on a gated key, not still reading" do
        keys.replace([{until: -> { last_frame.include?("Could not read work: boom") }, key: "h"},
          {until: -> { last_frame.include?("Could not read work: boom; nothing was done.") }, key: "q"}])

        run_cockpit

        expect(last_frame).not_to include(described_class::STILL_READING)
        expect(last_frame).not_to include("(y/N)")
      end
    end

    context "when the first row has a pane" do
      let(:first_pane) { "%9" }

      it "lets f focus it" do
        keys.replace([{until: -> { last_frame.include?("quick job") }, key: "f"},
          {until: -> { calls.any? }, key: "q"}])

        run_cockpit

        expect(calls).to eq([[:focus, "ws", {pane: "%9"}]])
        expect(last_frame).not_to include(described_class::STILL_READING)
      end
    end
  end

  describe "the item keys of a work row" do
    let(:calls) { [] }
    let(:wq_output) { StringIO.new }
    let(:wq_error_output) { StringIO.new }
    let(:workflow_output) { StringIO.new }
    let(:workflow_error_output) { StringIO.new }
    let(:document) { {"schema_version" => 1, "ok" => true, "cursor" => "d1.5", "situations" => [], "counts" => {}} }
    let(:move_error) { nil }
    let(:row) { {} }
    let(:work_queue_double) do
      recorded = calls
      out = wq_output
      refuse = move_error
      Class.new do
        %i[hold release skip].each do |verb|
          define_method(verb) do |id:, name: nil, project: nil|
            recorded << [verb, {id: id, name: name, project: project}]
            out.puts "#{verb} done for #{id}"
            out.puts "second line"
            []
          end
        end

        define_method(:move) do |id:, name: nil, project: nil, top: false, if_revision: nil, before: nil, after: nil, bottom: false|
          recorded << [:move, {id: id, name: name, project: project, top: top, if_revision: if_revision}]
          raise refuse if refuse
          out.puts "Moved #{id} to position 1"
          []
        end
      end.new
    end
    let(:workflow_double) do
      recorded = calls
      Class.new do
        define_method(:pause) do |run:, interrupt: false, reason: nil, caller_pane: nil|
          recorded << [:pause, {run: run, interrupt: interrupt, reason: reason, caller_pane: caller_pane}]
          {"outcome" => "paused", "message" => "Paused. Nothing new starts.\nRun it again."}
        end

        define_method(:unpause) do |run:, caller_pane: nil|
          recorded << [:unpause, {run: run, caller_pane: caller_pane}]
          {"outcome" => "unpaused", "message" => "Started the step that was held."}
        end
      end.new
    end
    let(:reads) { [] }
    let(:work_items) do
      list = [row]
      seen = reads
      lambda do
        seen << 1
        list
      end
    end
    let(:command) do
      described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
        output: output, clock: clock, work_interval: 60, work_items: work_items,
        work_queue: work_queue_double, work_queue_output: wq_output, work_queue_error_output: wq_error_output,
        workflow: workflow_double, workflow_output: workflow_output, workflow_error_output: workflow_error_output,
        env: {"TMUX_PANE" => "%1"})
    end

    def queue_row(id, queue:, position: 1, state: "queued", code: "queued", revision: 4, queued_ahead: position - 1)
      {"id" => id, "kind" => "queue", "state" => state, "title" => "job #{id}", "workspace" => queue["workspace"], "project" => "proj",
       "queue" => queue, "position" => position, "queued_ahead" => queued_ahead, "queue_revision" => revision, "tmux" => {}, "run" => nil,
       "reason" => {"code" => code, "text" => "waits", "since" => "2026-12-06T11:00:00Z"}}
    end

    def run_row(code: "working")
      {"id" => "run:wr_9", "kind" => "run", "state" => "running", "title" => "a run", "workspace" => "ws", "project" => "proj",
       "queue" => nil, "tmux" => {}, "run" => {"id" => "wr_9"}, "reason" => {"code" => code, "text" => "going", "since" => nil}}
    end

    def wait_for(text, key)
      {until: -> { last_frame.include?(text) }, key: key}
    end

    context "with a queued item of a workspace queue at position 2" do
      let(:row) { queue_row("queue:ws:abc", queue: {"workspace" => "ws"}, position: 2) }

      it "h calls nothing on n" do
        keys.replace([wait_for("job queue:ws:abc", "h"), wait_for("Hold queue item abc? (y/N)", "n"), wait_for("Cancelled: Hold queue item abc", "q")])

        run_cockpit

        expect(calls).to eq([])
      end

      it "h holds the item in its own workspace queue after y" do
        keys.replace([wait_for("job queue:ws:abc", "h"), wait_for("Hold queue item abc? (y/N)", "y"), wait_for("hold done for abc", "x"), {until: -> { reads.size >= 2 }, key: "q"}])

        run_cockpit

        expect(calls).to eq([[:hold, {id: "abc", name: "ws", project: nil}]])
        expect(reads.size).to be >= 2
      end

      it "t asks, then moves to top with the revision the item was read at" do
        keys.replace([wait_for("job queue:ws:abc", "t"), wait_for("Move queue item abc to the top of its queue? (y/N)", "y"), wait_for("Moved abc to position 1", "q")])

        run_cockpit

        expect(calls).to eq([[:move, {id: "abc", name: "ws", project: nil, top: true, if_revision: 4}]])
      end

      it "t calls nothing on n" do
        keys.replace([wait_for("job queue:ws:abc", "t"), wait_for("(y/N)", "n"), wait_for("Cancelled: Move", "q")])

        run_cockpit

        expect(calls).to eq([])
      end

      it "u and s are not offered" do
        keys.replace([wait_for("job queue:ws:abc", "s"), wait_for("not available", "u"), wait_for("not available", "q")])

        run_cockpit

        expect(calls).to eq([])
      end

      context "when the queue moved on" do
        let(:move_error) { Workspace::Error.new("The queue changed since it was read (revision 5).\nRun `workspace work-queue list` and try again.", code: "stale_revision") }

        it "shows the stale revision error on the status line" do
          keys.replace([wait_for("job queue:ws:abc", "t"), wait_for("(y/N)", "y"), wait_for("The queue changed since it was read", "q")])

          run_cockpit

          expect(calls.size).to eq(1)
          expect(last_frame).to include("The queue changed since it was read (revision 5).")
        end
      end
    end

    context "with a queued item on hold in a project queue" do
      let(:row) { queue_row("queue:@app:p7", queue: {"project" => "app"}, code: "on_hold") }

      it "u releases it with project: and no name" do
        keys.replace([wait_for("job queue:@app:p7", "u"), wait_for("Release queue item p7 from hold? (y/N)", "y"), wait_for("release done for p7", "q")])

        run_cockpit

        expect(calls).to eq([[:release, {id: "p7", name: nil, project: "app"}]])
      end

      it "u calls nothing on n" do
        keys.replace([wait_for("job queue:@app:p7", "u"), wait_for("(y/N)", "n"), wait_for("Cancelled", "q")])

        run_cockpit

        expect(calls).to eq([])
      end
    end

    context "with an item held for a person in a project queue" do
      let(:row) { queue_row("queue:@app:h1", queue: {"project" => "app"}, state: "needs_you", code: "held") }

      it "s skips it after y and not after n" do
        keys.replace([wait_for("job queue:@app:h1", "s"), wait_for("Skip queue item h1? (y/N)", "n"), wait_for("Cancelled", "s"), wait_for("(y/N)", "y"), wait_for("skip done for h1", "q")])

        run_cockpit

        expect(calls).to eq([[:skip, {id: "h1", name: nil, project: "app"}]])
      end
    end

    context "with a workspace queue item held for a person, shown by a queue-held situation" do
      let(:row) { queue_row("queue:ws:h2", queue: {"workspace" => "ws"}, state: "needs_you", code: "held") }
      let(:document) do
        {"schema_version" => 1, "ok" => true, "cursor" => "d1.5", "counts" => {},
         "situations" => [{"id" => "s_h", "class" => "stuck", "key" => "queue-held:ws:h2", "workspace" => "ws", "refs" => {},
                           "reason" => "held item", "count" => 1, "first_seen" => "2026-12-06T11:00:00Z", "last_seen" => "2026-12-06T11:00:00Z", "state" => "open", "rev" => 1}]}
      end

      it "s skips it in the workspace queue after y" do
        keys.replace([wait_for("queue-held:ws:h2", "s"), wait_for("Skip queue item h2? (y/N)", "y"), wait_for("skip done for h2", "q")])

        run_cockpit

        expect(calls).to eq([[:skip, {id: "h2", name: "ws", project: nil}]])
      end
    end

    context "with a running run" do
      let(:row) { run_row }

      it "P pauses it after y, with the caller pane and no interrupt" do
        keys.replace([wait_for("a run", "P"), wait_for("Pause run wr_9? (y/N)", "y"), wait_for("Paused. Nothing new starts.", "q")])

        run_cockpit

        expect(calls).to eq([[:pause, {run: "wr_9", interrupt: false, reason: nil, caller_pane: "%1"}]])
      end

      it "P calls nothing on n" do
        keys.replace([wait_for("a run", "P"), wait_for("(y/N)", "n"), wait_for("Cancelled: Pause run wr_9", "q")])

        run_cockpit

        expect(calls).to eq([])
      end
    end

    context "when the item changes before y" do
      let(:state) { {row: queue_row("queue:ws:abc", queue: {"workspace" => "ws"}, position: 2), changed: false} }
      let(:after_change) { Queue.new }
      let(:work_items) do
        shared = state
        signal = after_change
        lambda do
          flagged = shared[:changed]
          row = shared[:row]
          signal << 1 if flagged
          [row]
        end
      end
      let(:command) do
        described_class.new(digest_factory: digest_factory, view: view, terminal_factory: terminal_factory,
          output: output, clock: clock, work_interval: 0.01, work_items: work_items,
          work_queue: work_queue_double, work_queue_output: wq_output, work_queue_error_output: wq_error_output)
      end

      # Changes the row once, when the overlay first shows, then blocks until a work read that saw the change has
      # run, so the answer comes before the loop's own drain.
      def change_during_overlay(row_changes, answer)
        shared = state
        signal = after_change
        changed = false
        {until: -> {
          next false unless last_frame.include?("(y/N)")
          unless changed
            changed = true
            shared.update(row: shared[:row].merge(row_changes))
            shared[:changed] = true
          end
          !signal.pop(timeout: 5).nil?
        }, key: answer}
      end

      it "does nothing when a read that arrived while the overlay was open put the item on hold" do
        keys.replace([wait_for("ws#2", "h"), change_during_overlay({"reason" => {"code" => "on_hold", "text" => "held", "since" => nil}, "on_hold" => true}, "y"),
          wait_for("the item changed or is gone; nothing done", "q")])

        run_cockpit

        expect(calls).to eq([])
      end

      it "does nothing when a read that arrived while the overlay was open dropped the item" do
        keys.replace([wait_for("ws#2", "h"), change_during_overlay({"state" => "done"}, "y"),
          wait_for("the item changed or is gone; nothing done", "q")])

        run_cockpit

        expect(calls).to eq([])
      end

      it "still holds after y when only the queue's revision changed" do
        keys.replace([wait_for("ws#2", "h"), change_during_overlay({"queue_revision" => 9}, "y"),
          wait_for("hold done for abc", "q")])

        run_cockpit

        expect(calls).to eq([[:hold, {id: "abc", name: "ws", project: nil}]])
      end

      it "does nothing when the item moved to another place" do
        shared = state
        keys.replace([
          wait_for("ws#2", "t"),
          {until: -> { last_frame.include?("(y/N)") && shared.update(row: shared[:row].merge("position" => 3, "queued_ahead" => 2)) }, key: nil},
          wait_for("ws#3", "y"),
          wait_for("the item changed or is gone; nothing done", "q")
        ])

        run_cockpit

        expect(calls).to eq([])
      end

      it "moves with the revision the person confirmed when the queue's revision changed since" do
        shared = state
        keys.replace([
          wait_for("ws#2", "t"),
          {until: -> { last_frame.include?("(y/N)") && shared.update(row: shared[:row].merge("queue_revision" => 5)) }, key: nil},
          {until: -> { sleep 0.1 }, key: "y"},
          wait_for("Moved abc", "q")
        ])

        run_cockpit

        expect(calls.map { |c| [c[0], c[1][:if_revision]] }).to eq([[:move, 4]])
      end
    end
  end
end
