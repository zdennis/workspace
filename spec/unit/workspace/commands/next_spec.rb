require "spec_helper"
require "stringio"

RSpec.describe Workspace::Commands::Next do
  let(:output) { StringIO.new }
  let(:reader) { instance_double(Workspace::WorkReader) }
  let(:going) { [] }
  let(:run_store) { instance_double(Workspace::WorkflowRunStore, going: going) }
  let(:status) { instance_double(Workspace::WorkflowStatus) }
  let(:scope) { instance_double(Workspace::StatusScope) }
  let(:catalog_projects) { [] }
  let(:catalog) { instance_double(Workspace::ProjectCatalog, all: catalog_projects) }
  let(:results) { {} }

  before do
    allow(reader).to receive(:items_for) do |names|
      names.to_h { |name| [name, results.fetch(name, Workspace::WorkReader::Result.new(items: [], skipped: []))] }
    end
  end

  def command
    described_class.new(reader: reader, run_store: run_store, status: status, scope: scope, catalog: catalog, output: output)
  end

  def item(id, state, workspace: "alpha", actions: [])
    {"id" => id, "state" => state, "workspace" => workspace, "title" => "T #{id}",
     "reason" => {"code" => "c_#{id}"}, "actions" => actions}
  end

  def result(*items, skipped: [])
    Workspace::WorkReader::Result.new(items: items, skipped: skipped)
  end

  def run(workspace)
    instance_double(Workspace::WorkflowRun, workspace: workspace)
  end

  def project(name, *workspaces)
    members = workspaces.map do |workspace|
      Workspace::ProjectCatalog::Member.new(workspace: workspace, path: "/#{workspace}", kind: "worktree", configured: true, exists: true)
    end
    Workspace::ProjectCatalog::Project.new(name: name, id: name, path: "/#{name}", vcs: "git", members: members)
  end

  def scope_kind(kind, workspace: nil, project: nil)
    Workspace::StatusScope::Scope.new(kind: kind, workspace: workspace, project: project)
  end

  describe "default scope" do
    let(:catalog_projects) { [project("acme", "a-main", "b-main")] }
    let(:going) { [run("a-run"), run("elsewhere")] }

    it "resolves with project: true and reads the current project's members and its going-run workspaces" do
      allow(scope).to receive(:resolve).with(name: nil, project: true, all: nil, working_dir: "/w")
        .and_return(scope_kind(:project, project: project("acme", "a-main", "b-main")))
      allow(status).to receive(:in_project?) { |stored, _| stored.workspace == "a-run" }
      command.document(working_dir: "/w")
      expect(reader).to have_received(:items_for).with(%w[a-main a-run b-main])
    end

    it "names the project on each workspace entry and nil for one in no project" do
      allow(scope).to receive(:resolve).and_return(scope_kind(:project, project: project("acme", "a-main")))
      allow(status).to receive(:in_project?) { |stored, _| stored.workspace == "a-run" }
      document = command.document
      expect(document["workspaces"].map { |entry| [entry["workspace"], entry["project"]] })
        .to eq([["a-main", "acme"], ["a-run", nil]])
    end
  end

  describe "--all" do
    let(:catalog_projects) { [project("acme", "a-main"), project("bold", "b-main", "b-wt")] }
    let(:going) { [run("a-run"), run("b-main"), run("solo")] }

    before do
      allow(scope).to receive(:resolve).with(name: nil, project: nil, all: true, working_dir: "/w").and_return(scope_kind(:all))
      allow(status).to receive(:in_project?) do |stored, proj|
        expected = {"acme" => "a-run", "bold" => "b-main"}.fetch(proj.name)
        stored.workspace == expected
      end
    end

    it "unions every project's members and in-project going runs with every going run's workspace, sorted uniq" do
      command.document(all: true, working_dir: "/w")
      expect(reader).to have_received(:items_for).with(%w[a-main a-run b-main b-wt solo])
    end

    it "keeps a run whose workspace belongs to no project, with project nil" do
      results["solo"] = result(item("s1", "needs_you", workspace: "solo"))
      entry = command.document(all: true, working_dir: "/w")["workspaces"].find { |each| each["workspace"] == "solo" }
      expect(entry["project"]).to be_nil
      expect(entry["items"].map { |each| each["id"] }).to eq(%w[s1])
    end
  end

  describe "--project NAME" do
    let(:going) { [run("a-run"), run("other")] }

    it "yields the named project's workspaces" do
      allow(scope).to receive(:resolve).with(name: nil, project: "acme", all: nil, working_dir: "/w")
        .and_return(scope_kind(:project, project: project("acme", "a-main", "a-wt")))
      allow(status).to receive(:in_project?) { |stored, _| stored.workspace == "a-run" }
      command.document(project: "acme", working_dir: "/w")
      expect(reader).to have_received(:items_for).with(%w[a-main a-run a-wt])
    end
  end

  describe "--name WORKSPACE" do
    it "yields just that workspace, even an unknown one" do
      allow(scope).to receive(:resolve).with(name: "w", project: nil, all: nil, working_dir: nil)
        .and_return(scope_kind(:workspace, workspace: "w"))
      command.document(name: "w")
      expect(reader).to have_received(:items_for).with(%w[w])
    end
  end

  describe "scope refusals" do
    it "raises when more than one scope flag is given" do
      detector = instance_double(Workspace::ProjectDetector)
      real_scope = Workspace::StatusScope.new(project_detector: detector, catalog: catalog)
      next_command = described_class.new(reader: reader, run_store: run_store, status: status, scope: real_scope, catalog: catalog, output: output)
      expect { next_command.document(name: "w", project: "p") }.to raise_error(Workspace::UsageError, /only one of --name, --project and --all/i)
    end

    it "refuses an empty --project before resolving" do
      allow(scope).to receive(:resolve)
      expect { command.document(project: "") }.to raise_error(Workspace::UsageError, /--project needs a project name/)
      expect(scope).not_to have_received(:resolve)
    end
  end

  describe "entries" do
    before do
      allow(scope).to receive(:resolve).and_return(scope_kind(:workspace, workspace: "alpha"))
    end

    it "counts dormant items and leaves them out, ordering the rest needs_you first then by WorkItems::STATES" do
      results["alpha"] = result(item("a", "queued"), item("b", "dormant"), item("c", "needs_you"), item("d", "running"), item("e", "dormant"))
      document = command.document
      expect(document["workspaces"].first["items"].map { |each| each["id"] }).to eq(%w[c d a])
      expect(document["dormant"]).to eq(2)
    end

    it "sorts an unknown state last and breaks a tie within one state by id" do
      results["alpha"] = result(item("z", "queued"), item("a", "mystery"), item("b", "queued"))
      expect(command.document["workspaces"].first["items"].map { |each| each["id"] }).to eq(%w[b z a])
    end

    it "carries a needs_you item's needs-me actions through unchanged" do
      actions = Workspace::WorkItems.actions([Workspace::NextAction.build("workflow approve", "r1", why: "A step waits for approval")])
      results["alpha"] = result(item("c", "needs_you", actions: actions))
      entry = command.document["workspaces"].first
      expect(entry["items"].first["actions"]).to eq(actions)
      expect(actions.first).to include("label" => "A step waits for approval", "argv" => %w[workspace workflow approve r1], "needs" => [])
    end

    it "carries a queue item's WorkQueueItem actions through" do
      actions = Workspace::WorkItems.actions(Workspace::WorkQueueItem.item_actions({"id" => "1", "state" => "queued", "spec" => {}}, ["--name", "alpha"]))
      results["alpha"] = result(item("queue:alpha:1", "queued", actions: actions))
      entry = command.document["workspaces"].first
      expect(entry["items"].first["actions"]).to eq(actions)
      expect(actions.first["argv"]).to eq(%w[workspace work-queue rm 1 --name alpha])
    end

    it "leaves an item with no actions an empty list" do
      results["alpha"] = result(item("d", "running"))
      expect(command.document["workspaces"].first["items"].first["actions"]).to eq([])
    end

    it "sorts the workspace entries by name" do
      allow(scope).to receive(:resolve).and_return(scope_kind(:all))
      allow(run_store).to receive(:going).and_return([run("beta"), run("alpha")])
      allow(reader).to receive(:items_for).and_return({"alpha" => result, "beta" => result})
      expect(command.document["workspaces"].map { |entry| entry["workspace"] }).to eq(%w[alpha beta])
    end
  end

  describe "warnings" do
    before do
      allow(scope).to receive(:resolve).and_return(scope_kind(:workspace, workspace: "alpha"))
    end

    it "yields a warning per skipped own source and complete: false, never a crash" do
      results["alpha"] = result(item("c", "needs_you"), skipped: ["goal", "queue"])
      document = command.document
      expect(document["warnings"]).to eq([{"workspace" => "alpha", "source" => "goal"}, {"workspace" => "alpha", "source" => "queue"}])
      expect(document["complete"]).to be(false)
    end

    it "reports a source every workspace shares once" do
      allow(scope).to receive(:resolve).and_return(scope_kind(:all))
      allow(status).to receive(:in_project?).and_return(false)
      allow(run_store).to receive(:going).and_return([run("alpha"), run("beta")])
      results["alpha"] = result(skipped: ["runs"])
      results["beta"] = result(skipped: ["runs"])
      document = command.document
      expect(document["warnings"]).to eq([{"source" => "runs"}])
      expect(document["complete"]).to be(false)
    end
  end

  describe "--json" do
    before do
      allow(scope).to receive(:resolve).and_return(scope_kind(:workspace, workspace: "alpha"))
      results["alpha"] = result(item("c", "needs_you"), item("b", "dormant"))
    end

    it "prints the document as one JSON line with the pinned key names" do
      command.call(json: true, project: nil, name: nil, all: nil, working_dir: nil)
      expect(output.string.lines.size).to eq(1)
      parsed = JSON.parse(output.string)
      expect(parsed.keys).to eq(%w[schema_version ok workspaces dormant warnings complete])
      expect(parsed).to include("schema_version" => 1, "ok" => true, "dormant" => 1, "complete" => true)
      expect(parsed["workspaces"].first.keys).to eq(%w[workspace project items])
      expect(parsed["workspaces"].first["items"].first).to eq(item("c", "needs_you"))
    end
  end

  describe "table" do
    before do
      allow(scope).to receive(:resolve).and_return(scope_kind(:workspace, workspace: "alpha"))
    end

    def call_text
      command.call(json: false, project: nil, name: nil, all: nil, working_dir: nil)
      output.string
    end

    it "prints one block per workspace, the name on its own line and its rows indented" do
      allow(scope).to receive(:resolve).and_return(scope_kind(:all))
      allow(status).to receive(:in_project?).and_return(false)
      allow(run_store).to receive(:going).and_return([run("alpha"), run("beta")])
      results["alpha"] = result(item("a1", "running"))
      results["beta"] = result(item("b1", "queued"))

      lines = call_text.lines.map(&:chomp)

      expect(lines[0]).to eq("alpha")
      expect(lines[1]).to start_with("  running").and include("a1")
      expect(lines[2]).to eq("beta")
      expect(lines[3]).to start_with("  queued").and include("b1")
    end

    it "lists a workspace's needs-you rows first, shown as `needs you`" do
      results["alpha"] = result(item("q1", "queued"), item("n1", "needs_you"))

      rows = call_text.lines.map(&:chomp).grep(/^  /)

      expect(rows.first).to start_with("  needs you")
      expect(rows.first).to include("n1")
      expect(rows.last).to start_with("  queued")
    end

    it "renders the next action from the first action's argv and its needs flags" do
      actions = Workspace::WorkItems.actions([Workspace::NextAction.build("workflow approve", "r1",
        needs: [Workspace::NextAction.need("note", "--note"), Workspace::NextAction.need("reason", nil)], why: "A step waits for approval")])
      results["alpha"] = result(item("n1", "needs_you", actions: actions))

      rows = call_text.lines.map(&:chomp).grep(/^  /)

      expect(rows.first).to include("workspace workflow approve r1 --note NOTE -- REASON")
    end

    it "shows - for an item with no actions" do
      results["alpha"] = result(item("d1", "running"))

      expect(call_text.lines.map(&:chomp).grep(/^  /).last).to end_with("  -")
    end

    it "gives a workspace with nothing in flight one clear line instead of dropping it" do
      allow(scope).to receive(:resolve).and_return(scope_kind(:all))
      allow(status).to receive(:in_project?).and_return(false)
      allow(run_store).to receive(:going).and_return([run("alpha"), run("beta")])
      results["alpha"] = result(item("a1", "running"))

      lines = call_text.lines.map(&:chomp)

      expect(lines).to include("beta: nothing in flight.")
    end

    it "prints Nothing in flight. when no workspace has any listed item" do
      expect(call_text.lines.first).to eq("Nothing in flight.\n")
    end

    it "prints a warning per skipped source with the workspace named" do
      results["alpha"] = result(item("a1", "running"), skipped: ["queue"])

      expect(call_text).to include("Warning: alpha: could not read queue; its work may be missing or partial.")
    end

    it "prints the dormant count and the completeness in one summary line" do
      results["alpha"] = result(item("a1", "running"), item("d1", "dormant"), item("d2", "dormant"))

      expect(call_text).to include("2 dormant. all clear.")
    end

    it "marks the summary incomplete when a read was skipped" do
      results["alpha"] = result(skipped: ["queue"])

      expect(call_text).to include("0 dormant. the listing is incomplete.")
    end
  end
end
