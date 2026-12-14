require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkspaceLeftovers do
  let(:tmpdir) { Dir.mktmpdir("ws-leftovers") }
  let(:error_output) { StringIO.new }
  let(:events) { [] }
  let(:event_log) { double("event_log").tap { |log| allow(log).to receive(:record) { |**args| events << args } } }
  let(:inbox_path) { ->(name) { File.join(tmpdir, "workspace-#{name}.json") } }
  let(:ask_path) { ->(name) { File.join(tmpdir, "asks-#{name}.json") } }
  let(:inbox_for) do
    ->(name) { Workspace::InboxStore.new(path: inbox_path.call(name), scope: "workspace:#{name}", error_output: error_output) }
  end
  let(:ask_store_for) { ->(name) { Workspace::AskStore.new(path: ask_path.call(name), error_output: error_output) } }
  let(:queue_path) { ->(name) { File.join(tmpdir, "queue-#{name}.json") } }
  let(:queue_store_for) do
    ->(name) { Workspace::WorkQueueStore.new(path: queue_path.call(name), history: Workspace::WorkQueueHistory.new(path: File.join(tmpdir, "history-#{name}.jsonl")), workspace: name, event_log: event_log) }
  end
  subject(:leftovers) { described_class.new(inbox_for: inbox_for, ask_store_for: ask_store_for, event_log: event_log, queue_store_for: queue_store_for) }

  after { FileUtils.remove_entry(tmpdir) if File.directory?(tmpdir) }

  def add_item(title)
    inbox_for.call("gone").add({"type" => "note", "title" => title, "scope" => {"kind" => "workspace", "key" => "gone", "name" => "gone"}})
  end

  describe "#clear" do
    it "resolves open and snoozed inbox items and leaves done and dismissed ones" do
      open_item = add_item("open")
      snoozed = add_item("snoozed")
      done = add_item("done")
      dismissed = add_item("dismissed")
      store = inbox_for.call("gone")
      store.transition(snoozed["id"], to: "snoozed", snooze_until: (Time.now + 3600).utc.iso8601)
      store.transition(done["id"], to: "done")
      store.transition(dismissed["id"], to: "dismissed")

      result = leftovers.clear("gone", reason: "workspace_killed")

      expect(result).to eq(inbox: 2, asks: 0, warnings: [])
      states = inbox_for.call("gone").list.to_h { |r| [r["id"], r] }
      expect(states[open_item["id"]]).to include("state" => "done", "done_reason" => "workspace_killed")
      expect(states[snoozed["id"]]).to include("state" => "done", "done_reason" => "workspace_killed")
      expect(states[done["id"]]["done_reason"]).to be_nil
      expect(states[dismissed["id"]]["state"]).to eq("dismissed")
    end

    it "logs one inbox_changed event per resolved item" do
      item = add_item("open")

      leftovers.clear("gone", reason: "workspace_killed")

      expect(events).to eq([{type: "inbox_changed", project: "gone",
                             data: {"id" => item["id"], "scope" => "workspace", "scope_key" => "gone",
                                    "state" => "done", "change" => "resolved", "done_reason" => "workspace_killed"}}])
    end

    it "withdraws open questions only and logs ids and pane, never the text" do
      store = ask_store_for.call("gone")
      open_record = store.add(question: "secret question?", default: "yes", pane: "%4")
      answered = store.add(question: "answered one", default: "no")
      store.answer(answered["id"], "fine")

      result = leftovers.clear("gone", reason: "workspace_killed")

      expect(result).to eq(inbox: 0, asks: 1, warnings: [])
      statuses = store.list.to_h { |r| [r["id"], r["status"]] }
      expect(statuses).to eq(open_record["id"] => "withdrawn", answered["id"] => "answered")
      expect(events).to eq([{type: "ask_withdrawn", project: "gone",
                             data: {"id" => open_record["id"], "workspace" => "gone", "pane_id" => "%4"}}])
      expect(events.to_s).not_to include("secret question")
    end

    it "reports zero counts and writes no data file when the stores are missing" do
      result = leftovers.clear("gone", reason: "workspace_killed")

      expect(result).to eq(inbox: 0, asks: 0, warnings: [])
      expect(Dir.children(tmpdir)).to be_empty
      expect(events).to be_empty
    end

    it "still returns the counts and prints a line when the event log raises" do
      add_item("open")
      ask_store_for.call("gone").add(question: "q", default: "d")
      failing = double("event_log")
      allow(failing).to receive(:record).and_raise(IOError, "disk full")
      leftovers = described_class.new(inbox_for: inbox_for, ask_store_for: ask_store_for, event_log: failing, error_output: error_output)

      result = leftovers.clear("gone", reason: "workspace_killed")

      expect(result).to eq(inbox: 1, asks: 1, warnings: [])
      expect(error_output.string).to include("could not log the resolution of an inbox item of gone (IOError)")
      expect(error_output.string).to include("could not log the withdrawal of a question of gone (IOError)")
    end

    it "warns about a corrupt asks file and still clears the inbox" do
      add_item("open")
      File.write(ask_path.call("gone"), "{not json")

      result = leftovers.clear("gone", reason: "workspace_killed")

      expect(result[:inbox]).to eq(1)
      expect(result[:asks]).to eq(0)
      expect(result[:warnings].size).to eq(1)
      expect(result[:warnings].first).to start_with("Could not withdraw questions for gone: ")
    end

    it "warns about an inbox store that cannot be read and still withdraws questions" do
      ask_store_for.call("gone").add(question: "q", default: "d")
      broken = ->(_name) { raise Workspace::Error, "boom" }
      leftovers = described_class.new(inbox_for: broken, ask_store_for: ask_store_for, event_log: event_log)

      result = leftovers.clear("gone", reason: "workspace_killed")

      expect(result).to eq(inbox: 0, asks: 1, warnings: ["Could not resolve the inbox items of gone: boom"])
    end

    it "touches nothing outside the workspace's own inbox file" do
      add_item("open")
      project_file = File.join(tmpdir, "project-app.json")
      Workspace::InboxStore.new(path: project_file, scope: "project:app", error_output: error_output)
        .add({"type" => "note", "title" => "keep", "scope" => {"kind" => "project", "key" => "app", "name" => "app"}})
      before = File.binread(project_file)

      leftovers.clear("gone", reason: "workspace_killed")

      expect(File.binread(project_file)).to eq(before)
    end

    it "records the reason as the resolver's kind and as done_reason" do
      item = add_item("open")

      leftovers.clear("gone", reason: "workspace_pruned")

      record = inbox_for.call("gone").list.find { |r| r["id"] == item["id"] }
      expect(record).to include("done_reason" => "workspace_pruned", "resolved_by" => {"kind" => "workspace_pruned"})
    end

    it "turns a system call error into a warning and still runs the other half" do
      ask_store_for.call("gone").add(question: "q", default: "d")
      denied = ->(_name) { raise Errno::EACCES, "inbox.json" }
      leftovers = described_class.new(inbox_for: denied, ask_store_for: ask_store_for, event_log: event_log)

      result = leftovers.clear("gone", reason: "workspace_killed")

      expect(result[:asks]).to eq(1)
      expect(result[:inbox]).to eq(0)
      expect(result[:warnings]).to eq(["Could not resolve the inbox items of gone: #{Errno::EACCES.new("inbox.json").message}"])
    end

    it "works without an event log" do
      add_item("open")

      result = described_class.new(inbox_for: inbox_for, ask_store_for: ask_store_for).clear("gone", reason: "workspace_killed")

      expect(result[:inbox]).to eq(1)
    end

    describe "queue: true" do
      def queue_two
        store = queue_store_for.call("gone")
        store.add(kind: "workflow", spec: {"workflow" => "rpiv"})
        store.add(kind: "workflow", spec: {"workflow" => "rpiv"})
        store.pause("failed_work_on_branch")
        store
      end

      it "cancels every queue item with the reason, logs one event for each and lifts the pause" do
        store = queue_two
        ids = store.snapshot["items"].map { |item| item["id"] }
        events.clear

        result = leftovers.clear("gone", reason: "workspace_gone", queue: true)

        expect(result).to eq(inbox: 0, asks: 0, queue: 2, warnings: [])
        expect(store.snapshot).to include("items" => [], "paused" => nil)
        expect(store.history.entries.map { |e| [e["outcome"], e["reason"]] }).to eq([["cancelled", "workspace_gone"]] * 2)
        finished = events.select { |event| event[:type] == "work_queue_item_finished" }
        expect(finished).to match(ids.map { |id|
          {type: "work_queue_item_finished", project: "gone",
           data: {"id" => id, "outcome" => "cancelled", "reason" => "workspace_gone", "run_id" => nil, "workspace" => "gone"}}
        })
      end

      it "leaves the queue alone when not asked" do
        store = queue_two

        result = leftovers.clear("gone", reason: "workspace_gone")

        expect(result.keys).to eq(%i[inbox asks warnings])
        expect(store.snapshot["items"].size).to eq(2)
      end

      it "makes no file when the queue file does not exist" do
        result = leftovers.clear("gone", reason: "workspace_gone", queue: true)

        expect(result).to eq(inbox: 0, asks: 0, queue: 0, warnings: [])
        expect(Dir.children(tmpdir)).to be_empty
      end

      it "makes no file and no count when no queue store is wired" do
        bare = described_class.new(inbox_for: inbox_for, ask_store_for: ask_store_for, event_log: event_log)

        expect(bare.clear("gone", reason: "workspace_gone", queue: true)).to eq(inbox: 0, asks: 0, queue: 0, warnings: [])
      end

      it "warns about an item of an odd shape and still says what else it closed" do
        ask_store_for.call("gone").add(question: "q", default: "d")
        File.write(queue_path.call("gone"), JSON.generate("items" => [{"id" => "i1", "state" => "queued", "result" => "oops"}]))

        result = leftovers.clear("gone", reason: "workspace_gone", queue: true)

        expect(result).to include(asks: 1, queue: 0, warnings: [start_with("Could not cancel the queue items of gone: ")])
      end

      it "warns about a corrupt queue and still closes questions and inbox items" do
        add_item("open")
        ask_store_for.call("gone").add(question: "q", default: "d")
        File.write(queue_path.call("gone"), "{not json")

        result = leftovers.clear("gone", reason: "workspace_gone", queue: true)

        expect(result).to include(inbox: 1, asks: 1, queue: 0)
        expect(result[:warnings].size).to eq(1)
        expect(result[:warnings].first).to start_with("Could not cancel the queue items of gone: ")
      end
    end
  end
end
