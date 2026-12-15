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

  # Whether the terminal presses q, given the frames drawn so far; by default once the follow thread has slept
  # and a frame from its first fold is drawn.
  let(:quit_when) do
    slept = sleeps
    ->(frames) { !slept.empty? && !frames.last.to_s.include?(Workspace::CockpitView::READING) }
  end
  # Reads as a timeout until +quit_when+ holds (or 2s pass), then presses q.
  let(:terminal) do
    quit = quit_when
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
        return "q" if quit.call(@frames) || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= @deadline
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

  def hook(type, seq, pane: "%1", **fields)
    File.open(File.join(hook_dir, "api.jsonl"), "a") do |file|
      file.puts JSON.generate({"type" => type, "at" => format("2026-12-05T11:00:%02d.000Z", seq), "workspace" => "api",
                               "pane_id" => pane, "boot_id" => "B", "seq" => seq}.merge(fields.transform_keys(&:to_s)))
    end
  end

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

  context "over a saved digest" do
    let(:quit_when) { ->(frames) { frames.last.to_s.include?("2 need you") } }

    it "draws the first frame from it, then the fold adds what came since" do
      hook("permission_requested", 1, tool: "Bash")
      digest_factory.call(output: StringIO.new, sleeper: ->(_seconds) {}).call(json: true)
      hook("permission_requested", 2, pane: "%2", tool: "Bash")
      runner = Thread.new { command.call(tty: true, color: false) }
      runner.report_on_exception = false

      expect(runner.join(3)).not_to be_nil
      runner.value
      expect(terminal.frames.first).to include("%1")
      expect(terminal.frames.first).not_to include(described_class::READING)
      expect(terminal.frames.last).to include("2 need you")
    ensure
      runner&.kill
      runner&.join(1)
    end
  end

  context "with --once over seeded situations" do
    let(:output) { StringIO.new }
    let(:once_command) do
      described_class.new(digest_factory: digest_factory, view: Workspace::CockpitView.new,
        terminal_factory: -> { raise "--once opens no terminal" }, output: output)
    end

    it "prints one frame of the folded situations at the given size" do
      hook("permission_requested", 1, tool: "Bash")

      once_command.call(once: true, width: 100, height: 20)

      lines = output.string.lines.map(&:chomp)
      expect(lines.size).to eq(20)
      expect(lines.map(&:length).max).to be <= 100
      expect(output.string).to include("api").and include("%1")
      expect(output.string).not_to include("\e[")
      expect(store.read["situations"].values.map { |s| s["key"] }).to eq(["perm:%1:1"])
    end

    it "lists only the asked classes" do
      hook("permission_requested", 1, tool: "Bash")

      once_command.call(once: true, width: 100, height: 20, only: ["stuck"])

      expect(output.string).to include("Nothing is waiting on you")
      expect(output.string).not_to include("%1")
    end
  end

  context "answering an ask from another workspace" do
    let(:root_a) { File.join(dir, "a") }
    let(:root_b) { File.join(dir, "b") }
    let(:roots) { {"a" => root_a, "b" => root_b} }
    let(:detector) { Workspace::ProjectDetector.new(state: nil, project_config: nil) }
    let(:delivered) { [] }
    let(:pane_sender) do
      typed = delivered
      Class.new do
        def locate(_name, pane) = {id: pane}

        def server_pid(_pane) = "4242"

        define_method(:deliver) do |name:, pane:, body:|
          typed << {name: name, pane: pane, body: body}
          {"pane" => pane, "submitted" => true}
        end
      end.new
    end
    let(:ask_output) { StringIO.new }
    let(:ask_error_output) { StringIO.new }
    let(:ask) do
      Workspace::Commands::Ask.new(config: config, project_detector: detector, pane_sender: pane_sender,
        env: {"TMUX_PANE" => "%7", "TMUX" => "/tmp/sock,4242,0"}, output: ask_output, error_output: ask_error_output)
    end
    # Once the first fold lands (or 2s pass), opens the selected ask, types the answer and quits.
    let(:answer_terminal) do
      Class.new do
        attr_reader :frames, :prompts

        define_method(:initialize) do
          @frames = []
          @prompts = []
          @keys = ["i", "q"]
          @deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
        end

        def open
          yield self
        end

        def size
          [20, 100]
        end

        def draw(frame)
          @frames << frame
        end

        def read_key(timeout:)
          if @frames.last.to_s.include?(Workspace::CockpitView::UPDATING) && Process.clock_gettime(Process::CLOCK_MONOTONIC) < @deadline
            sleep 0.005
            return nil
          end
          @keys.shift || "q"
        end

        def read_line(prompt, row: nil)
          @prompts << prompt
          "use the staging bucket"
        end
      end.new
    end
    let(:answer_command) do
      described_class.new(digest_factory: digest_factory, view: Workspace::CockpitView.new, terminal_factory: -> { answer_terminal },
        output: StringIO.new, ask: ask, ask_output: ask_output, ask_error_output: ask_error_output,
        workspace_root: ->(name) { roots[name] }, project_detector: detector)
    end

    before do
      roots.each do |name, root|
        FileUtils.mkdir_p(root)
        File.write(File.join(root, Workspace::ProjectDetector::MARKER_FILE), name)
      end
    end

    it "stores the answer in the asking workspace's questions, not the one the cockpit runs in" do
      ask.call(question: "Which bucket?", default: "prod", working_dir: root_a)
      a_id = Workspace::AskStore.new(path: config.ask_state_path("a"), error_output: StringIO.new).list.first["id"]
      ask.answer(a_id, "prod is fine", working_dir: root_a)
      a_before = File.read(config.ask_state_path("a"))
      ask.call(question: "Which bucket for staging?", default: "prod", working_dir: root_b)
      b_store = Workspace::AskStore.new(path: config.ask_state_path("b"), error_output: StringIO.new)
      b_id = b_store.list.first["id"]
      # An earlier digest run saved the ask, so the first frame lists it before any key is read.
      digest_factory.call(output: StringIO.new, sleeper: ->(_seconds) {}).call(json: true)

      Dir.chdir(root_a) { answer_command.call(tty: true, color: false) }

      answered = b_store.list.find { |record| record["id"] == b_id }
      expect(answered).to include("status" => "answered", "answer" => "use the staging bucket")
      expect(delivered).to eq([{name: "b", pane: "%7", body: "use the staging bucket"}])
      expect(File.read(config.ask_state_path("a"))).to eq(a_before)
      expect(answer_terminal.prompts.first).to include("b asks: Which bucket for staging?")
      expect(answer_terminal.frames.last).to include("Typed the answer into pane %7")
    end
  end

  context "with --once over a workspace queue and a project queue" do
    def queue_store(file, **owner)
      Workspace::WorkQueueStore.new(path: File.join(dir, file), history: Workspace::WorkQueueHistory.new(path: File.join(dir, "#{file}.history.jsonl")), **owner)
    end

    it "shows both with their queue and position" do
      ws = queue_store("ws.json", workspace: "alpha")
      ws.add(kind: "go", spec: {"text" => "first task"})
      ws.add(kind: "go", spec: {"text" => "second task"})
      pj = queue_store("pj.json", project: "proj")
      pj.add(kind: "go", spec: {"text" => "project task"})
      goal_reader = instance_double(Workspace::GoalReader, read: {"state" => "none"})
      reader = Workspace::WorkReader.new(status: instance_double(Workspace::WorkflowStatus, runs: {"runs" => []}),
        goal_reader_for: ->(_) { goal_reader }, queue_store_for: ->(_) { ws },
        run_store: instance_double(Workspace::WorkflowRunStore, going: []),
        socket_block: instance_double(Workspace::TmuxSocketBlock, for: {"socket" => nil, "session" => "alpha"}),
        project_queue_names: -> { ["proj"] }, project_queue_store_for: ->(_) { pj })
      work = Workspace::Commands::Work.new(reader: reader, run_store: instance_double(Workspace::WorkflowRunStore, going: []),
        status: instance_double(Workspace::WorkflowStatus), scope: instance_double(Workspace::StatusScope),
        task_store: instance_double(Workspace::TaskStore, latest_by_workspace: {}), queue_workspaces: -> { ["alpha"] },
        plan_workspaces: -> { [] }, digest_store: store, output: StringIO.new)
      out = StringIO.new
      cockpit = described_class.new(digest_factory: digest_factory, view: Workspace::CockpitView.new,
        terminal_factory: -> { raise "--once opens no terminal" }, output: out, work_items: -> { work.document.fetch("items") })

      cockpit.call(once: true, width: 100, height: 30)

      expect(out.string).to include("WORK (3)")
      expect(out.string).to include("first task").and include("alpha#1")
      expect(out.string).to include("second task").and include("alpha#2")
      expect(out.string).to include("project task").and include("@proj#1")
    end
  end
end
