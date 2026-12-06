require "tmpdir"

RSpec.describe Workspace::Commands::Events do
  let(:root) { Dir.mktmpdir }
  let(:lifecycle) { File.join(root, ".workspace-events.jsonl") }
  let(:hook_dir) { File.join(root, ".events") }
  let(:output) { StringIO.new }
  let(:clock) { double(now: Time.utc(2026, 10, 17, 13, 0, 0)) }
  let(:writes) { [] }
  let(:sleeper) { ->(_seconds) { writes.shift&.call } }
  let(:command) do
    described_class.new(output: output, clock: clock, sleeper: sleeper,
      stream_factory: -> { Workspace::EventStream.new(lifecycle_path: lifecycle, hook_dir: hook_dir, clock: clock) })
  end

  before { FileUtils.mkdir_p(hook_dir) }
  after { FileUtils.remove_entry(root) }

  def hook(type, seq, tool: "Bash")
    File.open(File.join(hook_dir, "proj.jsonl"), "a") do |f|
      f.puts JSON.generate("type" => type, "at" => "2026-10-17T12:00:0#{seq}.000Z", "workspace" => "proj", "pane_id" => "%1",
        "boot_id" => "B", "seq" => seq, "tool" => tool)
    end
  end

  def life(type)
    File.open(lifecycle, "a") do |f|
      f.puts JSON.generate("timestamp" => "2026-10-17T12:00:05.000Z", "type" => type, "project" => "proj", "data" => {"workspace" => "proj", "status" => "active"})
    end
  end

  def json_lines
    output.string.lines.map { |line| JSON.parse(line) }
  end

  it "prints what is kept as one document with the cursor after it" do
    hook("tool_started", 1)
    life("plan_changed")

    command.call(json: true)

    document = JSON.parse(output.string)
    expect(document).to include("schema_version" => 1, "ok" => true)
    expect(document["events"].map { |e| e["type"] }).to eq(%w[tool_started plan_changed])
    expect(document["cursor"]).to eq(document["events"].last["cursor"])
  end

  describe "the one-shot document" do
    let(:recording_io) do
      Class.new(StringIO) do
        def sizes
          @sizes ||= []
        end

        def write(text)
          sizes << text.bytesize
          super
        end
      end
    end

    it "is written in pieces no bigger than the buffer plus a line, across several reads, and parses whole" do
      40.times { |n| hook("tool_started", n % 10) }
      out = recording_io.new
      paged = described_class.new(output: out, clock: clock, sleeper: sleeper, write_buffer: 512,
        stream_factory: -> { Workspace::EventStream.new(lifecycle_path: lifecycle, hook_dir: hook_dir, clock: clock, max_read: 700) })

      paged.call(json: true)

      document = JSON.parse(out.string)
      expect(document.keys).to eq(%w[schema_version ok events cursor more])
      expect(document).to include("schema_version" => 1, "ok" => true, "more" => false)
      expect(document["events"].size).to eq(40)
      expect(document["cursor"]).to eq(document["events"].last["cursor"])
      line_size = document["events"].map { |e| JSON.generate(e).bytesize }.max + 1
      expect(out.sizes.size).to be > 2
      expect(out.sizes.max).to be < 512 + line_size
    end

    it "gives an empty events list when nothing is kept" do
      command.call(json: true)

      expect(JSON.parse(output.string)).to include("events" => [], "more" => false)
      expect(output.string).to end_with("}\n")
    end

    it "turns a write the output refuses into an error, not a crash" do
      hook("tool_started", 1)
      allow(output).to receive(:write).and_raise(Errno::EINVAL)

      expect { command.call(json: true) }.to raise_error(Workspace::Error, /could not write the events/)
    end

    it "turns a read that fails into an error" do
      stream = instance_double(Workspace::EventStream, open: [], cursor_string: "1.x")
      allow(stream).to receive(:read).and_raise(Errno::EIO)
      failing = described_class.new(output: output, clock: clock, sleeper: sleeper, stream_factory: -> { stream })

      expect { failing.call(json: true) }.to raise_error(Workspace::Error, /could not read the event files/)
    end

    it "stops quietly when the reader goes away" do
      hook("tool_started", 1)
      allow(output).to receive(:write).and_raise(Errno::EPIPE)

      expect { command.call(json: true) }.not_to raise_error
      expect { command.call }.not_to raise_error
    end
  end

  describe "limit" do
    def hook_in(workspace, type, second, seq)
      File.open(File.join(hook_dir, "#{workspace}.jsonl"), "a") do |f|
        f.puts JSON.generate("type" => type, "at" => format("2026-10-17T12:00:%02d.000Z", second), "workspace" => workspace,
          "pane_id" => "%1", "boot_id" => "B", "seq" => seq)
      end
    end

    before do
      12.times do |n|
        hook_in(%w[alpha beta gamma][n % 3], n.even? ? "tool_started" : "tool_finished", n, n)
      end
    end

    def page(**options)
      output.reopen(+"")
      command.call(json: true, **options)
      JSON.parse(output.string)
    end

    def pages(limit, **options)
      documents = [page(limit: limit, **options)]
      documents << page(limit: limit, since: documents.last["cursor"], **options) while documents.last["more"]
      documents
    end

    it "reads in pages that join to exactly the unlimited read, more true on all but the last" do
      all = page["events"]
      documents = pages(5)

      expect(documents.map { |d| d["events"].size }).to eq([5, 5, 2])
      expect(documents.map { |d| d["more"] }).to eq([true, true, false])
      expect(documents.flat_map { |d| d["events"] }).to eq(all)
      expect(documents.first["cursor"]).to eq(documents.first["events"].last["cursor"])
    end

    it "says more: false when the last page is exactly full" do
      expect(pages(6).map { |d| [d["events"].size, d["more"]] }).to eq([[6, true], [6, false]])
    end

    it "pages with --types and with --name" do
      started = page(types: ["tool_started"])["events"]
      expect(pages(2, types: ["tool_started"]).flat_map { |d| d["events"] }).to eq(started)

      beta = page(name: "beta")["events"]
      expect(pages(3, name: "beta").flat_map { |d| d["events"] }).to eq(beta)
    end

    it "says more: false with a cursor over every line read when a filter drops the lines after a full page" do
      document = page(limit: 6, types: ["tool_started"])

      expect(document["events"].size).to eq(6)
      expect(document["more"]).to be(false)
      expect(document["cursor"]).to eq(page["cursor"])
      expect(page(since: document["cursor"])["events"]).to be_empty
    end

    it "prints every gap line without counting it" do
      cursor = page(limit: 2)["cursor"]
      %w[alpha beta].each do |workspace|
        path = File.join(hook_dir, "#{workspace}.jsonl")
        2.times do |n|
          File.rename(path, "#{path}.1")
          hook_in(workspace, "tool_started", 30 + n, 30 + n)
        end
      end

      document = page(limit: 1, since: cursor)
      expect(document["events"].map { |e| e["type"] }).to eq(%w[gap gap tool_started])
      expect(document["more"]).to be(true)
    end

    it "caps readable lines too" do
      output.reopen(+"")
      command.call(limit: 4)

      expect(output.string.lines.size).to eq(4)
    end
  end

  it "keeps only the types asked for, and its cursor still covers the lines left out" do
    hook("tool_started", 1)
    hook("tool_finished", 2)

    command.call(json: true, types: ["tool_started"])
    document = JSON.parse(output.string)
    expect(document["events"].map { |e| e["type"] }).to eq(%w[tool_started])

    output.reopen(+"")
    command.call(json: true, since: document["cursor"])
    expect(JSON.parse(output.string)["events"]).to eq([])
  end

  it "hands the stream its filter, so lines left out get no cursor built, and reads unfiltered without one" do
    stream = instance_double(Workspace::EventStream, open: [], read: [], more?: false, cursor_string: "1.x")
    filtered = described_class.new(output: output, clock: clock, sleeper: sleeper, stream_factory: -> { stream })

    filtered.call(json: true, types: ["tool_started"], name: "proj")
    filtered.call(json: true)

    expect(stream).to have_received(:read).with(discover: false, select: nil)
    keeps = ->(select) do
      select.respond_to?(:call) && select.call("type" => "tool_started", "workspace" => "proj") &&
        !select.call("type" => "tool_finished", "workspace" => "proj") && !select.call("type" => "tool_started", "workspace" => "other") &&
        select.call("type" => "gap", "workspace" => "other")
    end
    expect(stream).to have_received(:read).with(discover: false, select: satisfy(&keeps))
  end

  it "follows: a follow_started line with a cursor first, then each new line as it is written" do
    hook("tool_started", 1)
    writes << -> { hook("tool_finished", 2) } << -> { life("plan_changed") }

    command.call(follow: true, json: true, max_polls: 3)

    lines = json_lines
    expect(lines.first).to include("type" => "follow_started", "source" => "stream", "at" => "2026-10-17T13:00:00.000Z")
    expect(lines.first["cursor"]).to start_with("1.")
    expect(lines.drop(1).map { |l| [l["source"], l["type"]] }).to eq([%w[hook tool_finished], %w[lifecycle plan_changed]])
  end

  it "resumes from a follower's last cursor without repeating or dropping a line" do
    hook("tool_started", 1)
    command.call(follow: true, json: true, max_polls: 1)
    cursor = json_lines.first["cursor"]
    hook("tool_finished", 2)

    output.reopen(+"")
    command.call(follow: true, json: true, since: cursor, max_polls: 1)

    expect(json_lines.map { |l| [l["type"], l["seq"]] }).to eq([["follow_started", nil], ["tool_finished", 2]])
  end

  it "always prints gap lines, whatever --types says" do
    hook("tool_started", 1)
    command.call(json: true)
    cursor = JSON.parse(output.string)["cursor"]
    path = File.join(hook_dir, "proj.jsonl")
    2.times do |n|
      File.rename(path, "#{path}.1")
      hook("tool_started", 3 + n)
    end

    output.reopen(+"")
    command.call(json: true, since: cursor, types: ["plan_changed"])

    expect(JSON.parse(output.string)["events"].map { |e| e["type"] }).to eq(["gap"])
  end

  it "prints readable lines without --json" do
    hook("tool_started", 1, tool: "Edit")
    life("plan_changed")

    command.call

    expect(output.string.lines.map(&:chomp)).to eq([
      "2026-10-17T12:00:01.000Z  proj  tool_started  pane_id=%1  tool=Edit",
      "2026-10-17T12:00:05.000Z  proj  plan_changed  workspace=proj  status=active"
    ])
  end

  it "blanks control characters in readable lines" do
    hook("tool_started", 1, tool: "Ed\e[31mit")

    command.call

    expect(output.string).to include("tool=Ed [31mit")
    expect(output.string).not_to include("\e")
  end

  it "reports a file that can't be read mid-follow as an error" do
    stream = instance_double(Workspace::EventStream, open: [], cursor_string: "1.x")
    allow(stream).to receive(:read).and_raise(Errno::EIO)
    failing = described_class.new(output: output, clock: clock, sleeper: sleeper, stream_factory: -> { stream })

    expect { failing.call(follow: true, json: true, max_polls: 1) }.to raise_error(Workspace::Error, /could not read the event files/)
  end

  describe "--name" do
    def hook_for(workspace, type, seq)
      File.open(File.join(hook_dir, "#{workspace}.jsonl"), "a") do |f|
        f.puts JSON.generate("type" => type, "at" => "2026-10-17T12:00:0#{seq}.000Z", "workspace" => workspace, "pane_id" => "%1",
          "boot_id" => "B", "seq" => seq, "tool" => "Bash")
      end
    end

    before do
      hook_for("proj", "tool_started", 1)
      hook_for("proj-feature", "tool_started", 2)
      hook_for("other", "tool_finished", 3)
      life("plan_changed")
    end

    it "keeps only that workspace's hook and lifecycle lines, by exact name" do
      command.call(json: true, name: "proj")

      events = JSON.parse(output.string)["events"]
      expect(events.map { |e| [e["type"], e["workspace"]] }).to eq([%w[tool_started proj], %w[plan_changed proj]])
    end

    it "combines with --types" do
      command.call(json: true, name: "proj", types: ["plan_changed"])

      expect(JSON.parse(output.string)["events"].map { |e| e["type"] }).to eq(%w[plan_changed])
    end

    it "combines with --since, and the cursor still covers the lines left out" do
      command.call(json: true, name: "other")
      cursor = JSON.parse(output.string)["cursor"]
      hook_for("proj", "tool_finished", 4)
      hook_for("other", "tool_started", 5)
      output.reopen(+"")

      command.call(json: true, name: "other", since: cursor)

      expect(JSON.parse(output.string)["events"].map { |e| [e["type"], e["workspace"]] }).to eq([%w[tool_started other]])
    end

    it "filters a follower, and still prints follow_started" do
      writes << -> do
        hook_for("proj", "tool_finished", 4)
        hook_for("other", "tool_finished", 5)
      end

      command.call(follow: true, json: true, name: "proj", max_polls: 2)

      lines = output.string.lines.map { |l| JSON.parse(l) }
      expect(lines.map { |l| [l["type"], l["workspace"]] }).to eq([["follow_started", nil], %w[tool_finished proj]])
    end
  end

  it "stops quietly when the reader goes away" do
    allow(output).to receive(:puts).and_raise(Errno::EPIPE)

    expect { command.call(follow: true, json: true, max_polls: 1) }.not_to raise_error
  end

  it "refuses a cursor it can't read" do
    expect { command.call(json: true, since: "bogus") }.to raise_error(Workspace::EventStream::InvalidCursor)
  end
end
