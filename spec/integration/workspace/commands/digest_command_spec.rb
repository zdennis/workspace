require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::Commands::DigestCommand do
  let(:dir) { Dir.mktmpdir("ws-digest-command") }
  let(:config) do
    state = dir
    Class.new(Workspace::Config) { define_method(:state_dir) { state } }.new
  end
  let(:lifecycle) { File.join(dir, "events.jsonl") }
  let(:hook_dir) { File.join(dir, "hooks") }
  let(:store) { Workspace::DigestStore.new(path: File.join(config.digest_dir, "situations.json")) }
  let(:output) { StringIO.new }
  let(:writes) { [] }
  let(:sleeper) { ->(_seconds) { writes.shift&.call } }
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
  let(:command) do
    described_class.new(store: store, fold: Workspace::DigestFold.new, reads: counting_reads, local_reads: reads, output: output,
      sleeper: sleeper, stream_factory: -> { Workspace::EventStream.new(lifecycle_path: lifecycle, hook_dir: hook_dir) })
  end

  let(:full_calls) { [] }
  let(:counting_reads) do
    inner = reads
    calls = full_calls
    Class.new do
      define_method(:begin_batch) { inner.begin_batch }
      define_method(:for_line) { |line| inner.for_line(line) }
      define_method(:full) { inner.full.tap { calls << 1 } }
    end.new
  end

  before { FileUtils.mkdir_p(hook_dir) }
  after { FileUtils.remove_entry(dir) }

  def hook(type, seq, **fields)
    File.open(File.join(hook_dir, "api.jsonl"), "a") do |file|
      file.puts JSON.generate({"type" => type, "at" => format("2026-12-05T11:00:%02d.000Z", seq), "workspace" => "api",
                               "pane_id" => "%1", "boot_id" => "B", "seq" => seq}.merge(fields.transform_keys(&:to_s)))
    end
  end

  def run_json(**options)
    output.reopen(+"")
    command.call(json: true, **options)
    JSON.parse(output.string)
  end

  it "neither drops nor replays lines across invocations" do
    hook("permission_requested", 1, tool: "Bash")
    hook("tool_started", 2)

    first = run_json
    expect(first["situations"].map { |s| s["key"] }).to eq(["perm:%1:1"])
    expect(first["counts"]).to include("need" => 1)
    count = first["situations"].first["count"]

    again = run_json
    expect(again["situations"].first["count"]).to eq(count)
    expect(again["cursor"]).to eq(first["cursor"])

    hook("permission_requested", 3, tool: "Edit")
    third = run_json
    expect(third["situations"].map { |s| s["key"] }).to contain_exactly("perm:%1:1", "perm:%1:3")
    expect(third["situations"].find { |s| s["key"] == "perm:%1:1" }["count"]).to eq(count)
    expect(store.read["events_cursor"]).to start_with("1.")
  end

  it "reconciles once for a gap and does not replay what it already folded" do
    hook("permission_requested", 1, tool: "Bash")
    first = run_json
    full_calls.clear

    # A cursor from a log that was since replaced reads as a gap on the next fold.
    cursor = Workspace::EventStream.decode_cursor(store.read["events_cursor"])
    cursor["h"]["api"]["i"] += 1_000_000
    store.transaction { |saved| saved["events_cursor"] = Workspace::EventStream.encode_cursor(cursor) }

    hook("tool_started", 2)
    document = run_json

    expect(full_calls.size).to eq(1)
    expect(document["situations"].map { |s| [s["key"], s["count"]] }).to eq([["perm:%1:1", first["situations"].first["count"]]])
    run_json
    expect(full_calls.size).to eq(1)
  end

  it "reconciles once for a gap with nothing new to read, however many runs follow" do
    hook("permission_requested", 1, tool: "Bash")
    run_json
    full_calls.clear

    cursor = Workspace::EventStream.decode_cursor(store.read["events_cursor"])
    cursor["h"]["api"]["i"] += 1_000_000
    store.transaction { |saved| saved["events_cursor"] = Workspace::EventStream.encode_cursor(cursor) }

    3.times { run_json }

    expect(full_calls.size).to eq(1)
  end

  it "follows a permission pair as opened then resolved" do
    hook("tool_started", 1)
    writes << -> { hook("permission_requested", 2, tool: "Bash") }
    writes << -> { hook("permission_resolved", 3, by: "user", wait_ms: 4000) }

    command.call(follow: true, json: true, max_polls: 3)

    lines = output.string.lines.map { |line| JSON.parse(line) }
    expect(lines.map { |l| l["type"] }).to eq(%w[follow_started situation_opened situation_resolved])
    expect(lines.last["situation"]).to include("key" => "perm:%1:2", "state" => "handled")
    expect(lines.last["cursor"]).to eq("d1.2")
    expect(store.read["situations"]["perm:%1:2"]["state"]).to eq("handled")
  end

  it "prints the strip line from the saved file while another process holds the lock" do
    hook("permission_requested", 1, tool: "Bash")
    run_json
    output.reopen(+"")
    held = Queue.new
    release = Queue.new
    holder = Thread.new { store.transaction { held << true && release.pop } }
    held.pop

    command.call(strip: true)
    release << true
    holder.join

    expect(output.string).to eq("1 need you\n")
  end
end
