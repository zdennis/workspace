require "spec_helper"
require "tmpdir"
require "stringio"

RSpec.describe Workspace::Commands::WorkQueue, "#graph" do
  let(:dir) { Dir.mktmpdir }
  let(:clock) { double("clock", now: Time.utc(2026, 11, 20, 12, 0, 0)) }
  let(:histories) { Hash.new { |hash, name| hash[name] = Workspace::WorkQueueHistory.new(path: File.join(dir, "#{name}-history.jsonl"), clock: clock) } }
  let(:ids) { %w[aaaa1111 bbbb2222 cccc3333].each }
  let(:store) { Workspace::WorkQueueStore.new(path: File.join(dir, "w.json"), history: histories["w"], clock: clock, id_generator: -> { ids.next }) }
  let(:project_store) { Workspace::WorkQueueStore.new(path: File.join(dir, "api.json"), history: histories["api"], clock: clock, id_generator: -> { ids.next }, project: "api") }
  let(:project) { Workspace::ProjectCatalog::Project.new(name: "api", members: [Workspace::ProjectCatalog::Member.new(workspace: "w", path: "/repo/w")]) }
  let(:checkout) { double("checkout", resolve: {"workspace" => "w", "path" => "/repo/w", "branch" => "f"}) }
  let(:status_scope) { double("status_scope", resolve: Workspace::StatusScope::Scope.new(kind: :project, project: project)) }
  let(:output) { StringIO.new }
  let(:command) do
    described_class.new(store_factory: ->(_) { store }, history_factory: ->(name) { histories[name] }, advance: double, decisions: double,
      run_store: double, checkout: checkout, go: double, status_scope: status_scope, agent_ensurer: ->(name:) {}, agent_running: ->(_) { false },
      workflow_catalog: double, workflow_project: double,
      clock: clock, working_dir: "/repo/w", output: output, error_output: StringIO.new, input: Workspace::PromptInput.new(StringIO.new),
      project_store_factory: ->(_) { project_store })
  end

  after { FileUtils.remove_entry(dir) }

  def add_to(target, needs: [])
    target.add(kind: "go", spec: {"argument" => "x"}, needs: needs)[1]["id"]
  end

  it "draws a workspace's queue, with the workspace in the document" do
    first = add_to(store)
    second = add_to(store, needs: [{"item" => first, "until" => "completed"}])

    result = command.graph

    expect(result["workspace"]).to eq("w")
    expect(result["graph"]["nodes"].map { |n| [n["id"], n["state"]] }).to eq([[first, "queued"], [second, "need_waiting"]])
    expect(result["graph"]["edges"]).to eq([{"from" => second, "to" => first, "until" => "completed", "state" => "queued", "met" => false}])
    expect(output.string).to include("needs · #{first}")
  end

  it "draws a project's own queue, with the project in the document" do
    add_to(project_store)

    result = command.graph(project: true)

    expect(result["project"]).to eq("api")
    expect(result).not_to have_key("workspace")
    expect(result["graph"]["nodes"].size).to eq(1)
  end

  it "says so for an empty queue" do
    command.graph

    expect(output.string).to include("The queue is empty.")
  end

  it "shows a need unknown, not failed, when the history can't be read" do
    histories["w"].append("id" => "old1", "outcome" => "succeeded", "kind" => "go", "spec" => {"argument" => "x"}, "finished_at" => "2026-11-20T11:00:00Z")
    id = add_to(store, needs: [{"item" => "old1", "until" => "completed"}])
    allow(histories["w"]).to receive(:entries).and_raise(Errno::EACCES)

    result = command.graph

    expect(result["graph"]["edges"].first).to include("from" => id, "state" => "unknown", "met" => false)
  end

  it "refuses --project when no project queue was wired" do
    bare = described_class.new(store_factory: ->(_) { store }, history_factory: ->(_) { histories["w"] }, advance: double, decisions: double,
      run_store: double, checkout: checkout, go: double, status_scope: status_scope, agent_ensurer: ->(name:) {}, agent_running: ->(_) { false },
      workflow_catalog: double, workflow_project: double, clock: clock, working_dir: "/repo/w", output: output, error_output: StringIO.new, input: Workspace::PromptInput.new(StringIO.new))

    expect { bare.graph(project: true) }.to raise_error(Workspace::Error, /no project queue was wired/)
  end
end
