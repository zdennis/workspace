require "spec_helper"
require "stringio"

RSpec.describe Workspace::Commands::Work do
  let(:output) { StringIO.new }
  let(:reader) { instance_double(Workspace::WorkReader) }
  let(:going) { [] }
  let(:run_store) { instance_double(Workspace::WorkflowRunStore, going: going) }
  let(:status) { instance_double(Workspace::WorkflowStatus) }
  let(:scope) { instance_double(Workspace::StatusScope) }
  let(:tasks) { {} }
  let(:task_store) { instance_double(Workspace::TaskStore, latest_by_workspace: tasks) }
  let(:digest_state) { {"revision" => 0, "situations" => {}} }
  let(:digest_store) { instance_double(Workspace::DigestStore, read: digest_state, damaged?: false) }
  let(:results) { {} }

  before do
    allow(reader).to receive(:items_for) { |names| names.to_h { |name| [name, results.fetch(name, Workspace::WorkReader::Result.new(items: [], skipped: []))] } }
    allow(reader).to receive(:project_items_for) { |_projects = nil, **| {} }
  end

  def command(queues: [], plans: [])
    described_class.new(reader: reader, run_store: run_store, status: status, scope: scope, task_store: task_store,
      queue_workspaces: -> { queues }, plan_workspaces: -> { plans }, digest_store: digest_store, output: output)
  end

  def item(id, state, since: nil, workspace: "alpha")
    {"id" => id, "state" => state, "workspace" => workspace, "title" => "T #{id}", "reason" => {"code" => "c_#{id}", "since" => since}}
  end

  def result(*items, skipped: [])
    Workspace::WorkReader::Result.new(items: items, skipped: skipped)
  end

  def run(workspace)
    instance_double(Workspace::WorkflowRun, workspace: workspace)
  end

  describe "project queues" do
    let(:project_item) { item("queue:@proj:q1", "queued").merge("workspace" => nil, "project" => "proj", "queue" => {"project" => "proj"}, "position" => 1) }
    let(:found) { instance_double(Workspace::ProjectCatalog::Project, name: "proj", members: []) }

    before { allow(scope).to receive(:resolve).and_return(Struct.new(:project).new(found)) }

    it "lists every project's queue items when unscoped, with the ids of the listed runs to skip" do
      results["alpha"] = result(item("goal:alpha", "running").merge("run" => {"id" => "wr_1"}))
      allow(reader).to receive(:project_items_for).and_return({"proj" => result(project_item)})
      document = command(queues: ["alpha"]).document
      expect(reader).to have_received(:project_items_for).with(nil, listed: ["wr_1"])
      expect(document["items"].map { |i| i["id"] }).to contain_exactly("goal:alpha", "queue:@proj:q1")
    end

    it "reads only the named project under --project" do
      allow(reader).to receive(:project_items_for).and_return({"proj" => result(project_item)})
      document = command.document(project: "proj")
      expect(reader).to have_received(:project_items_for).with(["proj"], listed: [])
      expect(document["items"].map { |i| i["id"] }).to eq(["queue:@proj:q1"])
    end

    it "warns about a project queue that could not be read" do
      allow(reader).to receive(:project_items_for).and_return({"proj" => result(skipped: ["queue"])})
      document = command.document
      expect(document["warnings"]).to eq([{"project" => "proj", "source" => "queue"}])
      expect(document["complete"]).to be(false)
    end
  end

  describe ".parse_since" do
    let(:now) { Time.utc(2026, 12, 6, 12) }

    it "reads a window back from now" do
      expect(described_class.parse_since("2h", now: now)).to eq(Time.utc(2026, 12, 6, 10))
      expect(described_class.parse_since("1d", now: now)).to eq(Time.utc(2026, 12, 5, 12))
    end

    it "reads an ISO-8601 time" do
      expect(described_class.parse_since("2026-12-01T00:00:00Z", now: now)).to eq(Time.utc(2026, 12, 1))
    end

    it "raises a usage error for anything else" do
      expect { described_class.parse_since("d1.4", now: now) }.to raise_error(Workspace::UsageError, /--since/)
      expect { described_class.parse_since("0m", now: now) }.to raise_error(Workspace::UsageError)
    end
  end

  describe "default scope" do
    let(:going) { [run("alpha"), run("beta")] }
    let(:tasks) { {"gamma" => {"workspace" => "gamma"}, "old" => {"workspace" => "old", "outcome" => "finished"}} }

    it "reads every workspace with a going run, a queue, an active task or a plan, once each" do
      command(queues: %w[delta alpha], plans: %w[epsilon]).document
      expect(reader).to have_received(:items_for).with(%w[alpha beta delta epsilon gamma])
    end
  end

  describe "project scope" do
    let(:member) { Struct.new(:workspace) }
    let(:project) { instance_double(Workspace::ProjectCatalog::Project, name: "proj", members: [member.new("p-main"), member.new(nil)]) }
    let(:going) { [run("p-wt"), run("other")] }

    it "reads the project's members and the going runs that belong to it" do
      allow(scope).to receive(:resolve).with(name: nil, project: "p", all: nil, working_dir: "/w").and_return(Workspace::StatusScope::Scope.new(kind: :project, project: project))
      allow(status).to receive(:in_project?) { |stored, _| stored.workspace == "p-wt" }
      command.document(project: "p", working_dir: "/w")
      expect(reader).to have_received(:items_for).with(%w[p-main p-wt])
    end

    it "applies --since to a project's items too" do
      allow(scope).to receive(:resolve).and_return(Workspace::StatusScope::Scope.new(kind: :project, project: project))
      allow(status).to receive(:in_project?).and_return(false)
      results["p-main"] = result(item("old", "running", since: "2026-12-06T08:00:00Z", workspace: "p-main"), item("new", "running", since: "2026-12-06T11:00:00Z", workspace: "p-main"))
      expect(command.document(project: "p", since: Time.utc(2026, 12, 6, 10))["items"].map { |i| i["id"] }).to eq(%w[new])
    end

    it "lets an unknown project's error through" do
      allow(scope).to receive(:resolve).and_raise(Workspace::Error.new("no", code: "unknown_workspace"))
      expect { command.document(project: "zzz") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workspace") }
    end

    it "refuses an empty project name" do
      expect { command.document(project: "") }.to raise_error(Workspace::UsageError, /--project/)
    end
  end

  describe "items" do
    let(:going) { [run("alpha")] }

    it "counts dormant items and leaves them out, ordering the rest by state" do
      results["alpha"] = result(item("a", "queued"), item("b", "dormant"), item("c", "needs_you"), item("d", "running"), item("e", "dormant"))
      document = command.document
      expect(document["items"].map { |i| i["id"] }).to eq(%w[c d a])
      expect(document["dormant"]).to eq(2)
      expect(document).to include("schema_version" => 1, "ok" => true)
    end

    it "filters by --since, keeping an item with no timestamp or an unreadable one" do
      results["alpha"] = result(item("old", "running", since: "2026-12-06T08:00:00Z"), item("new", "running", since: "2026-12-06T11:00:00Z"),
        item("none", "waiting"), item("junk", "waiting", since: "soon"))
      kept = command.document(since: Time.utc(2026, 12, 6, 10))["items"].map { |i| i["id"] }
      expect(kept).to eq(%w[new junk none])
    end

    it "leaves the dormant count alone when --since is given" do
      results["alpha"] = result(item("b", "dormant", since: "2020-01-01T00:00:00Z"))
      expect(command.document(since: Time.utc(2026, 1, 1))["dormant"]).to eq(1)
    end

    it "keeps an item exactly at the cutoff" do
      results["alpha"] = result(item("edge", "running", since: "2026-12-06T10:00:00Z"), item("before", "running", since: "2026-12-06T09:59:59Z"))
      expect(command.document(since: Time.utc(2026, 12, 6, 10))["items"].map { |i| i["id"] }).to eq(%w[edge])
    end

    it "orders by state, workspace then id, with an unknown state last" do
      results["alpha"] = result(item("z", "running"), item("b", "running"), item("x", "mystery"), item("y", "needs_you"))
      results["beta"] = result(item("a", "running", workspace: "beta"))
      allow(run_store).to receive(:going).and_return([run("alpha"), run("beta")])
      expect(command.document["items"].map { |i| i["id"] }).to eq(%w[y b z a x])
    end

    it "reports each skipped source as a warning" do
      results["alpha"] = result(item("a", "running"), skipped: %w[queue goal])
      document = command.document
      expect(document["warnings"]).to eq([{"workspace" => "alpha", "source" => "queue"}, {"workspace" => "alpha", "source" => "goal"}])
      expect(document["complete"]).to be(false)
    end

    it "reports a source every workspace shares once, without a workspace" do
      allow(run_store).to receive(:going).and_return([run("alpha"), run("beta")])
      results["alpha"] = result(skipped: %w[runs marks])
      results["beta"] = result(skipped: %w[runs marks queue])
      expect(command.document["warnings"]).to eq([{"source" => "runs"}, {"source" => "marks"}, {"workspace" => "beta", "source" => "queue"}])
    end

    it "gives an empty warnings array and complete when nothing was skipped" do
      document = command.document
      expect(document["warnings"]).to eq([])
      expect(document["complete"]).to be(true)
    end
  end

  describe "digest block" do
    it "comes from the saved state without a fold or a lock" do
      state = {"revision" => 7, "situations" => {"k" => {"key" => "k", "class" => "need", "state" => "open", "rev" => 7}}}
      allow(digest_store).to receive(:read).and_return(state)
      digest = command.document["digest"]
      expect(digest["cursor"]).to eq("d1.7")
      expect(digest["counts"]).to include("need" => 1, "stuck" => 0)
    end

    it "is all zero and complete when the digest has never run" do
      document = command.document
      expect(document["digest"]["cursor"]).to eq("d1.0")
      expect(document["digest"]["counts"].values.uniq).to eq([0])
      expect(document["complete"]).to be(true)
    end

    it "warns, not all clear, when the digest file is damaged" do
      allow(digest_store).to receive(:damaged?).and_return(true)
      expect(command.document).to include("warnings" => [{"source" => "digest"}], "complete" => false)
      command.call
      expect(output.string).to include("Warning: could not read digest")
      expect(output.string).not_to include("all clear")
    end
  end

  describe "#call" do
    let(:going) { [run("alpha")] }

    before { results["alpha"] = result(item("a", "needs_you"), item("b", "dormant"), skipped: %w[queue]) }

    it "prints the document as one JSON line" do
      command.call(json: true)
      parsed = JSON.parse(output.string)
      expect(parsed["items"].map { |i| i["id"] }).to eq(%w[a])
      expect(parsed["digest"]["cursor"]).to eq("d1.0")
    end

    it "prints a row per item, a warning per skip, then the counts" do
      command.call
      lines = output.string.lines.map(&:chomp)
      expect(lines[0]).to match(/\Aneeds_you +a  T a  c_a\z/)
      expect(lines).to include("Warning: alpha: could not read queue; its work may be missing or partial.")
      expect(lines.last).to eq("1 dormant. Digest d1.0: all clear.")
    end

    it "prints a warning for a project queue that could not be read, naming the project" do
      allow(reader).to receive(:project_items_for).and_return({"proj" => result(skipped: ["queue"])})
      allow(scope).to receive(:resolve).and_return(Struct.new(:project).new(nil))
      command.call
      expect(output.string.lines.map(&:chomp)).to include("Warning: project proj: could not read queue; its work may be missing or partial.")
    end

    it "escapes terminal control text in a row" do
      results["alpha"] = result(item("a", "running").merge("title" => "x\e[2Jy"))
      command.call
      expect(output.string).to include("x\\e[2Jy")
      expect(output.string).not_to include("\e")
    end

    it "says so when there is no work" do
      results.clear
      command.call
      expect(output.string).to start_with("No work in progress.")
    end
  end
end
