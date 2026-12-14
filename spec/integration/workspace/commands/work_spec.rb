require "spec_helper"
require "tmpdir"
require "stringio"

RSpec.describe Workspace::Commands::Work do
  let(:dir) { Dir.mktmpdir("work-spec") }
  let(:path) { File.join(dir, "situations.json") }
  let(:reader) { instance_double(Workspace::WorkReader, items_for: {}, project_items_for: {}) }
  let(:output) { StringIO.new }

  after { FileUtils.remove_entry(dir) }

  def command
    described_class.new(reader: reader, run_store: instance_double(Workspace::WorkflowRunStore, going: []), status: instance_double(Workspace::WorkflowStatus),
      scope: instance_double(Workspace::StatusScope), task_store: instance_double(Workspace::TaskStore, latest_by_workspace: {}),
      queue_workspaces: -> { [] }, plan_workspaces: -> { [] }, digest_store: Workspace::DigestStore.new(path: path), output: output)
  end

  it "reads the digest cursor and counts from the saved file" do
    File.write(path, JSON.generate("revision" => 3, "situations" => {"k" => {"key" => "k", "class" => "need", "state" => "open", "refs" => {}, "rev" => 3}}))
    document = command.document
    expect(document["digest"]).to include("cursor" => "d1.3")
    expect(document["digest"]["counts"]["need"]).to eq(1)
    expect(document["complete"]).to be(true)
  end

  it "is all zero when the file is missing" do
    expect(command.document["digest"]).to include("cursor" => "d1.0")
  end

  it "warns when the file is not readable as a digest" do
    File.write(path, "{not json")
    expect(command.document["warnings"]).to eq([{"source" => "digest"}])
  end

  describe "with real queue stores" do
    def store(file, **owner)
      Workspace::WorkQueueStore.new(path: File.join(dir, file), history: Workspace::WorkQueueHistory.new(path: File.join(dir, "#{file}.history.jsonl")), **owner)
    end

    it "lists a workspace queue item and a project queue item, each with its queue and position" do
      ws = store("ws.json", workspace: "alpha")
      ws.add(kind: "go", spec: {"text" => "first"})
      ws.add(kind: "go", spec: {"text" => "second"})
      pj = store("pj.json", project: "proj")
      pj.add(kind: "go", spec: {"text" => "project one"})
      status = instance_double(Workspace::WorkflowStatus, runs: {"runs" => []})
      goal_reader = instance_double(Workspace::GoalReader, read: {"state" => "none"})
      real = Workspace::WorkReader.new(status: status, goal_reader_for: ->(_) { goal_reader }, queue_store_for: ->(_) { ws },
        run_store: instance_double(Workspace::WorkflowRunStore, going: []), socket_block: instance_double(Workspace::TmuxSocketBlock, for: {"socket" => nil, "session" => "alpha"}),
        project_queue_names: -> { ["proj"] }, project_queue_store_for: ->(_) { pj })
      command = described_class.new(reader: real, run_store: instance_double(Workspace::WorkflowRunStore, going: []), status: instance_double(Workspace::WorkflowStatus),
        scope: instance_double(Workspace::StatusScope), task_store: instance_double(Workspace::TaskStore, latest_by_workspace: {}),
        queue_workspaces: -> { ["alpha"] }, plan_workspaces: -> { [] }, digest_store: Workspace::DigestStore.new(path: path), output: output)
      queue_items = command.document["items"].select { |item| item["kind"] == "queue" }
      expect(queue_items.map { |item| item.values_at("queue", "position") }).to contain_exactly(
        [{"workspace" => "alpha"}, 1], [{"workspace" => "alpha"}, 2], [{"project" => "proj"}, 1]
      )
      expect(queue_items.map { |item| item["id"] }).to include(match(/\Aqueue:@proj:/))
    end
  end
end
