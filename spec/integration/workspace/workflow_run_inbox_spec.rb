require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkflowRunInbox do
  let(:dir) { Dir.mktmpdir("ws-run-inbox") }
  let(:err) { StringIO.new }
  let(:events) { [] }
  let(:event_log) { double("EventLog").tap { |log| allow(log).to receive(:record) { |**event| events << event } } }
  let(:now) { Time.utc(2026, 10, 16, 12, 0, 0) }
  let(:stores) { {} }
  let(:inbox_for) { ->(name) { store_at(File.join(dir, "workspace", "#{name}.json"), "workspace:#{name}") } }
  let(:inbox) { described_class.new(inbox_for: inbox_for, event_log: event_log, inbox_dir: dir, error_output: err) }
  let(:api_scope) { {"kind" => "workspace", "key" => "api", "name" => "api"} }

  after { FileUtils.remove_entry(dir) if File.directory?(dir) }

  def store_at(path, label)
    Workspace::InboxStore.new(path: path, scope: label, clock: -> { now }, error_output: err)
  end

  def add(store, type:, run_id: "wr_1", scope: api_scope, **extra)
    links = run_id ? {"run_id" => run_id} : {}
    store.add({"type" => type, "scope" => scope, "title" => "t", "links" => links}.merge(extra))
  end

  def run_in(state, id: "wr_1", workspace: "api")
    Workspace::WorkflowRun.new("id" => id, "state" => state, "workspace" => workspace)
  end

  describe "#resolve" do
    let(:store) { inbox_for.call("api") }

    it "resolves the run's review requests and alerts, snoozed ones included" do
      review = add(store, type: "review_request")
      alert = add(store, type: "alert")
      snoozed = add(store, type: "alert")
      store.transition(snoozed["id"], to: "snoozed", snooze_until: "2026-10-17T00:00:00Z")

      changed = inbox.resolve(run_in("completed"))

      expect(changed.map { |r| r["id"] }).to match_array([review["id"], alert["id"], snoozed["id"]])
      expect(store.list.map { |r| [r["state"], r["done_reason"], r["resolved_by"]] }.uniq).to eq([["done", "run_ended", {"kind" => "run_ended"}]])
    end

    it "leaves other types, other runs, items without a run id, and resolved items alone" do
      todo = add(store, type: "todo")
      note = add(store, type: "note")
      other = add(store, type: "review_request", run_id: "wr_2")
      bare = add(store, type: "alert", run_id: nil)
      done = add(store, type: "alert")
      store.transition(done["id"], to: "done")
      dismissed = add(store, type: "alert")
      store.transition(dismissed["id"], to: "dismissed")

      expect(inbox.resolve(run_in("failed"))).to eq([])

      states = store.list.to_h { |r| [r["id"], r["state"]] }
      expect(states).to include(todo["id"] => "open", note["id"] => "open", other["id"] => "open", bare["id"] => "open",
        done["id"] => "done", dismissed["id"] => "dismissed")
      expect(store.find(done["id"])["done_reason"]).to be_nil
    end

    it "resolves nothing for a run that is going" do
      item = add(store, type: "review_request")

      expect(inbox.resolve(run_in("running"))).to eq([])
      expect(store.find(item["id"])["state"]).to eq("open")
    end

    it "writes one inbox_changed event per item, with the reason" do
      item = add(store, type: "review_request")

      inbox.resolve(run_in("cancelled"))

      expect(events).to eq([{type: "inbox_changed", project: "api",
                             data: {"id" => item["id"], "scope" => "workspace", "scope_key" => "api", "state" => "done",
                                    "change" => "resolved", "done_reason" => "run_ended"}}])
    end

    it "does not raise when the event log raises" do
      add(store, type: "alert")
      allow(event_log).to receive(:record).and_raise(IOError)

      expect(inbox.resolve(run_in("completed")).size).to eq(1)
      expect(err.string.lines.size).to eq(1)
    end

    it "does not raise when the store raises, and warns in one line" do
      broken = ->(_) { raise Workspace::Error, "boom" }
      quiet = described_class.new(inbox_for: broken, event_log: event_log, error_output: err)

      expect(quiet.resolve(run_in("completed"))).to eq([])
      expect(err.string.lines.size).to eq(1)
      expect(events).to eq([])
    end
  end

  describe "#backfill" do
    let(:project_scope) { {"kind" => "project", "key" => "p1", "name" => "proj"} }
    let(:global_scope) { {"kind" => "global", "key" => nil, "name" => nil} }
    let(:ended) { ->(id) { id == "wr_1" } }
    let(:stores_by_label) do
      {
        "workspace:api" => store_at(File.join(dir, "workspace", "api.json"), "workspace:api"),
        "project:proj-1" => store_at(File.join(dir, "project", "proj-1.json"), "project:proj-1"),
        "global" => store_at(File.join(dir, "global.json"), "global")
      }
    end

    before do
      add(stores_by_label["workspace:api"], type: "review_request")
      add(stores_by_label["project:proj-1"], type: "alert", scope: project_scope)
      add(stores_by_label["global"], type: "alert", scope: global_scope)
      add(stores_by_label["global"], type: "alert", run_id: "wr_2", scope: global_scope)
      add(stores_by_label["global"], type: "todo", scope: global_scope)
    end

    it "resolves ended runs' items in workspace, project and global files" do
      rows = inbox.backfill(ended: ended)[:resolved]

      expect(rows.map { |r| r[:scope_label] }).to eq(%w[workspace:api project:proj-1 global])
      expect(rows.map { |r| r[:record]["state"] }.uniq).to eq(["done"])
      expect(stores_by_label["global"].list.map { |r| r["state"] }).to eq(%w[done open open])
      expect(events.map { |e| e[:data]["done_reason"] }).to eq(%w[run_ended] * 3)
      expect(events.map { |e| e[:project] }).to eq(["api", "proj", ""])
    end

    it "lists matches on a dry run without writing or logging" do
      before_text = Dir.glob(File.join(dir, "**", "*.json")).sort.to_h { |p| [p, File.read(p)] }

      rows = inbox.backfill(ended: ended, dry_run: true)[:resolved]

      expect(rows.size).to eq(3)
      expect(Dir.glob(File.join(dir, "**", "*.json")).sort.to_h { |p| [p, File.read(p)] }).to eq(before_text)
      expect(events).to eq([])
    end

    it "skips a scope that raises and carries on" do
      calls = 0
      factory = lambda do |path:, scope:, error_output:|
        calls += 1
        raise Workspace::Error, "boom" if scope == "workspace:api"
        Workspace::InboxStore.new(path: path, scope: scope, error_output: error_output)
      end
      guarded = described_class.new(inbox_for: inbox_for, event_log: event_log, inbox_dir: dir, store_factory: factory, error_output: err)

      result = guarded.backfill(ended: ended)

      expect(result[:resolved].map { |r| r[:scope_label] }).to eq(%w[project:proj-1 global])
      expect(result[:skipped]).to eq(%w[workspace:api])
      expect(calls).to eq(3)
      expect(err.string.lines.size).to eq(1)
    end

    it "resolves nothing without an inbox directory" do
      dirless = described_class.new(inbox_for: inbox_for, event_log: event_log, error_output: err)

      expect(dirless.backfill(ended: ended)).to eq(resolved: [], skipped: [])
      expect(stores_by_label["workspace:api"].list.map { |r| r["state"] }).to eq(%w[open])
    end
  end
end
