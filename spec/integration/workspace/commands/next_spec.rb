require "spec_helper"
require "tmpdir"
require "stringio"

RSpec.describe Workspace::Commands::Next do
  # `Commands::Next` over a real {WorkReader} and {WorkItems}, with real tmpdir-backed run and work-queue
  # stores; the collaborators that need a live tmux or agent daemon (status rows, the goal reader, the tmux
  # block) are doubles returning the shapes those reads give.
  let(:dir) { Dir.mktmpdir("next-integration") }
  let(:output) { StringIO.new }
  let(:runs_dir) { File.join(dir, "runs") }
  let(:archive_dir) { File.join(dir, "archive") }
  let(:run_store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir) }
  let(:queue_path) { File.join(dir, "work-queue.json") }
  let(:history) { Workspace::WorkQueueHistory.new(path: File.join(dir, "work-queue-history.jsonl")) }
  let(:queue_store) { Workspace::WorkQueueStore.new(path: queue_path, history: history, id_generator: -> { "q1" }) }
  let(:run_rows) { [] }
  let(:goal) { @goal }
  let(:goal_reader) { instance_double(Workspace::GoalReader, read: goal) }
  let(:tmux) { {"socket" => {"kind" => "name", "value" => "default"}, "session" => "alpha"} }
  let(:catalog) { instance_double(Workspace::ProjectCatalog, all: []) }

  let(:status) do
    rows = run_rows
    instance_double(Workspace::WorkflowStatus).tap do |stub|
      allow(stub).to receive(:runs) do |workspace: nil, all: false|
        {"runs" => rows.select { |row| workspace.nil? || row["workspace"] == workspace }, "warnings" => []}
      end
    end
  end

  after { FileUtils.remove_entry(dir) }

  def reader
    Workspace::WorkReader.new(status: status, goal_reader_for: ->(_) { goal_reader }, queue_store_for: ->(_) { queue_store },
      run_store: run_store, socket_block: instance_double(Workspace::TmuxSocketBlock, for: tmux), project_of: ->(_) {})
  end

  def command
    scope = Workspace::StatusScope.new(project_detector: instance_double(Workspace::ProjectDetector), catalog: catalog)
    described_class.new(reader: reader, run_store: run_store, status: status, scope: scope, catalog: catalog, output: output)
  end

  def create_run
    run_store.create("workflow" => "rpiv", "workspace" => "alpha", "state" => "running", "current" => "plan",
      "created_at" => "2026-12-06T10:00:00Z", "pane" => "%5", "title" => "Ship it",
      "definition" => {"id" => "rpiv", "steps" => [{"id" => "plan", "prompt" => "go"}]},
      "steps" => {"plan" => {"state" => "running", "attempts" => []}})
  end

  def run_row_for(stored)
    {"id" => stored["id"], "workflow" => "rpiv", "title" => "Ship it", "workspace" => "alpha", "state" => "running",
     "created_at" => "2026-12-06T10:00:00Z", "pane" => "%5",
     "current" => {"step" => "plan", "attempt" => 1, "state" => "running", "flags" => []}}
  end

  def working_goal
    {"state" => "working", "waiting_on" => "agent", "step" => "plan", "next_event" => nil, "reason_code" => nil, "title" => "Ship it"}
  end

  it "prints a block over the real run and queue files: the run's goal item, then the queued item with its action" do
    stored = create_run
    run_rows << run_row_for(stored)
    @goal = working_goal
    queue_store.add(kind: "go", spec: {"text" => "do it"})

    command.call(json: false, name: "alpha")

    lines = output.string.lines.map(&:chomp)
    expect(lines.first).to eq("alpha")
    expect(lines).to include(a_string_matching(/^  running\s+goal:alpha  Ship it/))
    expect(lines).to include(a_string_matching(/^  queued\s+queue:alpha:q1  .*workspace work-queue rm q1 --name alpha$/))
    expect(lines.last).to eq("0 dormant. all clear.")
  end

  it "builds the same document as the JSON path over the real stores" do
    stored = create_run
    run_rows << run_row_for(stored)
    @goal = working_goal
    queue_store.add(kind: "go", spec: {"text" => "do it"})

    document = command.document(name: "alpha")

    entry = document["workspaces"].first
    expect(entry).to include("workspace" => "alpha", "project" => nil)
    expect(entry["items"].map { |item| item["id"] }).to eq(["goal:alpha", "queue:alpha:q1"])
    expect(document).to include("dormant" => 0, "warnings" => [], "complete" => true)
  end

  it "marks the run's item from the real stored run file's definition" do
    stored = create_run
    run_rows << run_row_for(stored)

    item = command.document(name: "alpha")["workspaces"].first["items"].first

    expect(item).to include("id" => "run:#{stored["id"]}", "workspace" => "alpha")
    expect(item["run"]["dots"]).to be_a(String)
  end

  it "warns and completes false, without a crash, when the queue file is not a work queue document" do
    File.write(queue_path, "{not json")

    document = command.document(name: "alpha")

    expect(document["warnings"]).to eq([{"workspace" => "alpha", "source" => "queue"}])
    expect(document["complete"]).to be(false)
    command.call(json: false, name: "alpha")
    expect(output.string).to include("Warning: alpha: could not read queue; its work may be missing or partial.")
    expect(output.string).to include("0 dormant. the listing is incomplete.")
  end
end
