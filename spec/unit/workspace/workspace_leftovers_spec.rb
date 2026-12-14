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

  describe "the queue items of a workspace that is to go" do
    let(:runs) { {} }
    let(:run_store) do
      double("run_store", unarchived: [], finished_since: [], unreadable: []).tap do |store|
        allow(store).to receive(:run) { |id| runs.fetch(id) { raise Workspace::Error.new("No workflow run #{id}.", code: "unknown_run", details: {"run_id" => id}) } }
      end
    end
    let(:lock_holder) { double("lock_holder", holder_alive?: false) }
    let(:reconcile) { Workspace::WorkQueueReconcile.new(run_store: run_store, lock_holder: lock_holder, status: double("status")) }
    let(:projects) { {} }
    let(:own) { queue_store_for.call("gone") }
    let(:app) { project_queue("app") }
    let(:own_queue) { {"workspace" => "gone"} }
    let(:app_queue) { {"project" => "app"} }
    subject(:leftovers) do
      described_class.new(inbox_for: inbox_for, ask_store_for: ask_store_for, event_log: event_log, queue_store_for: queue_store_for,
        project_queues: -> { projects }, reconcile: reconcile, run_store: run_store)
    end

    def project_queue(name)
      projects[name] ||= Workspace::WorkQueueStore.new(path: File.join(tmpdir, "project-#{name}.json"), project: name, event_log: event_log,
        history: Workspace::WorkQueueHistory.new(path: File.join(tmpdir, "project-history-#{name}.jsonl")))
    end

    def add(store, workflow = "rpiv", **options) = store.add(kind: "workflow", spec: {"workflow" => workflow}, **options)[1]["id"]

    # Adds an item and claims it, which needs every item before it finished.
    def claim(store, **options)
      id = add(store, **options)
      token = store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => "t0"}, where: ->(item) { item["id"] == id })["claim"] }
      [id, token]
    end

    def activate(store, run_id, **options)
      id, token = claim(store, **options)
      store.transaction { |queue| queue.record_run(id, claim: token, run_id: run_id) }
      id
    end

    def hold(store, id, reason, pause: false)
      store.transaction do |queue|
        queue.hold(id, reason: reason)
        queue.pause(reason) if pause
      end
    end

    def a_run(id, state: "running", workspace: "gone", **fields)
      runs[id] = Workspace::WorkflowRun.from_h({"id" => id, "state" => state, "workspace" => workspace, "steps" => {}}.merge(fields.transform_keys(&:to_s)))
    end

    def unreadable_run(id)
      allow(run_store).to receive(:run).with(id).and_raise(Workspace::Error.new("can't be read", code: "unknown_run", details: {"run_id" => id, "path" => "/runs/#{id}.json"}))
    end

    def asked(ends_runs: true) = leftovers.queued_work("gone", ends_runs: ends_runs)

    def ended(ends_runs: true) = leftovers.cancel_queued("gone", ends_runs: ends_runs)

    def history(store) = store.history.entries.map { |entry| [entry["id"], entry["outcome"], entry["reason"], entry.dig("result", "run_id")] }

    def nothing = {items: [], starting: [], unreadable: []}

    def entry(id, outcome, reason, run_id: nil, queue: own_queue)
      {"id" => id, "what" => "rpiv", "outcome" => outcome, "reason" => reason, "run_id" => run_id, "queue" => queue}
    end

    describe "a queued item, one on hold included" do
      let!(:ids) { [add(own), add(own, "bugfix")].tap { |_, held| own.put_on_hold(held) } }

      it "refuses" do
        expect(asked).to eq(nothing.merge(items: [
          {"id" => ids[0], "state" => "queued", "what" => "rpiv", "queue" => own_queue},
          {"id" => ids[1], "state" => "queued", "what" => "bugfix", "queue" => own_queue}
        ]))
        expect(asked(ends_runs: false)).to eq(asked)
      end

      it "is cancelled, and the queue's pause lifted" do
        own.pause("failed")

        expect(ended).to eq(items: [entry(ids[0], "cancelled", "workspace_gone"), entry(ids[1], "cancelled", "workspace_gone").merge("what" => "bugfix")],
          runs_going: [], warnings: [])
        expect(own.snapshot).to include("items" => [], "paused" => nil)
        expect(history(own)).to eq(ids.map { |id| [id, "cancelled", "workspace_gone", nil] })
      end
    end

    describe "who ended the items" do
      let!(:ids) { [add(own)] }
      let(:agent) { {actor: "agent", via: {"kind" => "claude", "pane" => "%7", "session" => nil}} }

      it "writes the actor and via on the history entries it ends" do
        leftovers.cancel_queued("gone", ends_runs: true, **agent)

        expect(own.history.entries.map { |e| e.slice("actor", "via") }).to eq([{"actor" => "agent", "via" => agent[:via]}])
      end

      it "writes none when no caller is given" do
        leftovers.cancel_queued("gone", ends_runs: true)

        expect(own.history.entries.first.keys).not_to include("actor", "via")
      end

      it "writes them on the entries clear cancels" do
        leftovers.clear("gone", reason: "workspace_killed", queue: true, **agent)

        expect(own.history.entries.map { |e| [e["reason"], e["actor"], e["via"]] }).to eq([["workspace_killed", "agent", agent[:via]]])
      end
    end

    describe "a queued item of a project's queue" do
      let!(:pinned) { add(app, target: "gone") }
      let!(:others) { [add(app), add(app, target: "any"), add(app, target: "gone-too")] }

      it "refuses only when pinned to the workspace" do
        expect(asked).to eq(nothing.merge(items: [{"id" => pinned, "state" => "queued", "what" => "rpiv", "queue" => app_queue}]))
      end

      it "is cancelled only when pinned, the others and the queue's pause staying" do
        app.pause("failed")

        expect(ended).to eq(items: [entry(pinned, "cancelled", "workspace_gone", queue: app_queue)], runs_going: [], warnings: [])
        expect(app.snapshot["items"].map { |item| item["id"] }).to eq(others)
        expect(app.snapshot["paused"]).to include("reason" => "failed")
      end
    end

    describe "a starting item whose claimant is alive" do
      let!(:id) { claim(own).first }

      before { allow(lock_holder).to receive(:holder_alive?).and_return(true) }

      it "refuses as a start under way, apart from the rest" do
        expect(asked).to eq(nothing.merge(starting: [{"id" => id, "state" => "starting", "what" => "rpiv", "queue" => own_queue}]))
      end

      it "stays as it is, with a warning that names it and its queue, while the others end" do
        queued = add(own)
        pinned, = claim(app, target: "gone")
        before = own.snapshot["items"].first

        result = ended

        expect(result).to eq(items: [entry(queued, "cancelled", "workspace_gone")], runs_going: [], warnings: [
          "Item #{id} is still being started by another process, so it was left in the queue of gone.",
          "Item #{pinned} is still being started by another process, so it was left in the queue of project app."
        ])
        expect(own.snapshot["items"]).to eq([before])
        expect(app.snapshot["items"]).to match([include("id" => pinned, "state" => "starting")])
      end
    end

    describe "a starting item whose claimant died" do
      let!(:id) { claim(own).first }

      def made(**fields)
        token = own.snapshot["items"].first["claim"]
        run = a_run("r1", note: "Started by work-queue item #{id} (claim #{token})", **fields)
        allow(run_store).to receive(:unarchived).and_return([run])
      end

      it "refuses when it made no run, and is cancelled" do
        expect(asked).to eq(nothing.merge(items: [{"id" => id, "state" => "starting", "what" => "rpiv", "queue" => own_queue}]))
        expect(ended[:items]).to eq([entry(id, "cancelled", "workspace_gone")])
      end

      it "is skipped, with a warning that names the files, when a run file can't be read, as its run may be in it" do
        allow(run_store).to receive(:unreadable).and_return(["/runs/wr_9.json"])

        expect(asked[:items]).to eq([{"id" => id, "state" => "starting", "what" => "rpiv", "queue" => own_queue}])
        expect(ended).to eq(items: [entry(id, "skipped", "workspace_gone")], runs_going: [], warnings: [
          "Item #{id} in the queue of gone was being started by a process that is gone, and any run it made can't be told, as these run files can't be read: /runs/wr_9.json. Such a run may still be going; the item is recorded as skipped."
        ])
      end

      it "is judged by the run it made, which history names" do
        made(workspace: "gone-own")

        expect(asked[:items]).to eq([{"id" => id, "state" => "starting", "what" => "rpiv", "queue" => own_queue, "run_id" => "r1", "run_workspace" => "gone-own"}])
        expect(ended[:items]).to eq([entry(id, "skipped", "workspace_gone", run_id: "r1")])
        expect(history(own)).to eq([[id, "skipped", "workspace_gone", "r1"]])
      end

      it "does not refuse when that run has ended, and ends as it did" do
        made(state: "completed")

        expect(asked).to eq(nothing)
        expect(ended[:items]).to eq([entry(id, "succeeded", nil, run_id: "r1")])
      end
    end

    describe "a current item whose run has ended" do
      it "goes ahead, and ends as the run did, with its failure" do
        id = activate(own, "r1")
        a_run("r1", state: "failed", failure: {"step" => "verify", "cause" => "check"})

        expect(asked).to eq(nothing)
        expect(asked(ends_runs: false)).to eq(nothing)
        expect(ended).to eq(items: [entry(id, "failed", "failed", run_id: "r1")], runs_going: [], warnings: [])
        expect(own.history.entries.last.dig("result", "error")).to eq("verify failed: check")
        expect(own.snapshot["paused"]).to be_nil
      end

      it "is succeeded for a run that completed, also held and without ends_runs" do
        id = activate(own, "r1")
        hold(own, id, "stalled", pause: true)
        a_run("r1", state: "completed")

        expect(ended(ends_runs: false)[:items]).to eq([entry(id, "succeeded", nil, run_id: "r1")])
        expect(own.snapshot["paused"]).to be_nil
      end
    end

    describe "a current item whose run is going in the workspace itself" do
      let!(:id) { activate(own, "r1") }

      before { a_run("r1") }

      it "goes ahead when the command ends its runs, and is cancelled" do
        expect(asked).to eq(nothing)
        expect(ended).to eq(items: [entry(id, "cancelled", "workspace_gone", run_id: "r1")], runs_going: [], warnings: [])
      end

      it "refuses when the command leaves the run going, and is skipped with the run named" do
        hold(own, id, "gate")

        expect(asked(ends_runs: false)).to eq(nothing.merge(items: [
          {"id" => id, "state" => "held", "what" => "rpiv", "queue" => own_queue, "run_id" => "r1", "run_workspace" => "gone"}
        ]))
        expect(ended(ends_runs: false)).to eq(items: [entry(id, "skipped", "workspace_gone", run_id: "r1")],
          runs_going: [{"run_id" => "r1", "workspace" => "gone", "id" => id, "queue" => own_queue}], warnings: [])
      end
    end

    [true, false].each do |ends_runs|
      it "refuses for a run going in the item's own workspace, and skips the item, with ends_runs #{ends_runs}" do
        id = activate(own, "r1", worktree: true)
        a_run("r1", workspace: "gone-own")

        expect(asked(ends_runs: ends_runs)).to eq(nothing.merge(items: [
          {"id" => id, "state" => "active", "what" => "rpiv", "queue" => own_queue, "run_id" => "r1", "run_workspace" => "gone-own"}
        ]))
        expect(ended(ends_runs: ends_runs)).to eq(items: [entry(id, "skipped", "workspace_gone", run_id: "r1")],
          runs_going: [{"run_id" => "r1", "workspace" => "gone-own", "id" => id, "queue" => own_queue}], warnings: [])
      end

      it "goes ahead for a run whose file is missing, and ends the item interrupted, with ends_runs #{ends_runs}" do
        id = activate(own, "r1")

        expect(asked(ends_runs: ends_runs)).to eq(nothing)
        expect(ended(ends_runs: ends_runs)).to eq(items: [entry(id, "interrupted", "unknown_run", run_id: "r1")], runs_going: [], warnings: [])
      end

      it "refuses for a run that can't be read, and skips the item with a warning, with ends_runs #{ends_runs}" do
        id = activate(own, "r1")
        unreadable_run("r1")

        expect(asked(ends_runs: ends_runs)).to eq(nothing.merge(items: [
          {"id" => id, "state" => "active", "what" => "rpiv", "queue" => own_queue, "run_id" => "r1", "run_workspace" => nil}
        ]))
        expect(ended(ends_runs: ends_runs)).to eq(items: [entry(id, "skipped", "workspace_gone", run_id: "r1")], runs_going: [],
          warnings: ["Run r1 of item #{id} in the queue of gone can't be read, so it may still be going; the item is recorded as skipped."])
      end
    end

    it "ends an active item that has no run id as interrupted" do
      id = activate(own, nil)

      expect(asked).to eq(nothing)
      expect(ended[:items]).to eq([entry(id, "interrupted", "unknown_run")])
    end

    describe "the pause of a project's queue after its pinned current item ended" do
      let(:paused) { app.snapshot["paused"]&.fetch("reason") }

      it "pauses for a failed and a cancelled run, as a pass would" do
        %w[failed cancelled].each do |state|
          activate(app, "r1", target: "gone")
          a_run("r1", state: state)
          ended
          expect(app.snapshot["paused"]).to include("reason" => state)
          app.resume
        end
      end

      it "pauses for a run whose file is missing, also with on_fail continue" do
        activate(app, "r1", target: "gone", on_fail: "continue")
        ended
        expect(paused).to eq("unknown_run")
      end

      it "goes on after a failed run with on_fail continue, and after one that completed" do
        activate(app, "r1", target: "gone", on_fail: "continue")
        a_run("r1", state: "failed")
        ended
        activate(app, "r2", target: "gone")
        a_run("r2", state: "completed")
        ended

        expect(history(app).map { |row| row[1] }).to eq(%w[failed succeeded])
        expect(paused).to be_nil
      end

      it "goes on after an item whose run it leaves going or the command ends" do
        {"gone-own" => "skipped", "gone" => "cancelled"}.each do |workspace, outcome|
          activate(app, "r1", target: "gone")
          a_run("r1", workspace: workspace)
          expect(ended[:items].first).to include("outcome" => outcome, "queue" => app_queue)
          expect(app.snapshot["paused"]).to be_nil
        end
      end

      it "is lifted when the held item that caused it is the one that ended" do
        id = activate(app, "r1", target: "gone")
        hold(app, id, "stalled", pause: true)
        a_run("r1")
        ended
        expect(paused).to be_nil
      end

      it "gives way to the pause of the run's own end when the held item's run failed" do
        id = activate(app, "r1", target: "gone")
        hold(app, id, "stalled", pause: true)
        a_run("r1", state: "failed")
        ended
        expect(paused).to eq("failed")
      end

      it "stays when the held item did not cause it" do
        app.pause("launch_failed")
        id = activate(app, "r1", target: "gone")
        hold(app, id, "gate")
        a_run("r1")
        ended
        expect(paused).to eq("launch_failed")
      end
    end

    it "judges again when it ends the items, so a run that ended since the look is recorded as it ended" do
      id = activate(own, "r1", worktree: true)
      a_run("r1", workspace: "gone-own")
      expect(asked[:items].size).to eq(1)
      a_run("r1", workspace: "gone-own", state: "completed")

      expect(ended).to eq(items: [entry(id, "succeeded", nil, run_id: "r1")], runs_going: [], warnings: [])
    end

    it "only reads when it looks, and makes no file where there is no queue" do
      expect(asked).to eq(nothing)
      expect(ended).to eq(items: [], runs_going: [], warnings: [])
      expect(Dir.children(tmpdir)).to be_empty

      add(own)
      add(app)
      FileUtils.rm(Dir.glob(File.join(tmpdir, "*.lock")))
      before = Dir.children(tmpdir).to_h { |file| [file, File.binread(File.join(tmpdir, file))] }
      asked
      expect(Dir.children(tmpdir).to_h { |file| [file, File.binread(File.join(tmpdir, file))] }).to eq(before)
    end

    it "takes no lock on a project's queue that has no item pinned to the workspace" do
      add(app)
      expect(app).not_to receive(:transaction)
      ended
    end

    it "names a queue that can't be read, and goes on with the others" do
      File.write(own.path, "{not json")
      File.write(project_queue("bad").path, JSON.generate("items" => [{"id" => "i1", "target" => "gone", "state" => "active", "result" => "oops"}]))
      pinned = add(app, target: "gone")

      look = asked
      expect(look[:items].map { |item| item["id"] }).to eq([pinned])
      expect(look[:unreadable]).to match([
        {"queue" => own_queue, "path" => own.path, "message" => include("is not valid JSON")},
        {"queue" => {"project" => "bad"}, "path" => projects["bad"].path, "message" => be_a(String)}
      ])

      result = ended
      expect(result[:items].map { |item| item["id"] }).to eq([pinned])
      expect(result[:warnings]).to match([start_with("Could not end the items of gone in the queue of gone: "),
        start_with("Could not end the items of gone in the queue of project bad: ")])
      expect(File.read(own.path)).to eq("{not json")
    end

    describe "when the history can't be written" do
      # A directory where the file should be.
      def break_history(*files) = files.each { |file| Dir.mkdir(File.join(tmpdir, "#{file}.jsonl")) }

      it "says that the items left the queue, with their ids and the run left going, and goes on with the others" do
        active = activate(own, "r1")
        queued = add(own)
        pinned = add(app, target: "gone")
        a_run("r1", workspace: "gone-own")
        break_history("history-gone", "project-history-app")

        result = ended

        expect(result).to match(items: [], runs_going: [], warnings: [
          match(/\AItems #{active}, #{queued} of gone were taken out of the queue of gone, but could not be written to its history: Is a directory .*\/history-gone\.jsonl/),
          "Run r1 of item #{active} was left going in 'gone-own'.",
          match(/\AItem #{pinned} of gone was taken out of the queue of project app, but could not be written to its history: Is a directory .*\/project-history-app\.jsonl/)
        ])
        expect([own, app].map { |store| store.snapshot["items"] }).to eq([[], []])
      end

      it "names a run that can't be read" do
        id = activate(own, "r1")
        unreadable_run("r1")
        break_history("history-gone")

        expect(ended[:warnings]).to match([start_with("Item #{id} of gone was taken out of the queue of gone, but"),
          "Run r1 of item #{id} in the queue of gone can't be read, so it may still be going."])
      end

      it "does not count an item that stays, as its start is under way, among those taken out" do
        starting, = claim(own)
        queued = add(own)
        allow(lock_holder).to receive(:holder_alive?).and_return(true)
        break_history("history-gone")

        expect(ended[:warnings]).to match([start_with("Item #{queued} of gone was taken out of the queue of gone, but"),
          "Item #{starting} is still being started by another process, so it was left in the queue of gone."])
        expect(own.peek["items"].map { |item| item["id"] }).to eq([starting])
      end
    end

    describe "when only some of the writes after the queue's fail" do
      it "gives the items the history took as ended, with the run left going, and names only the others as lost" do
        saved = activate(own, "r1")
        lost = add(own)
        a_run("r1", workspace: "gone-own")
        writes = 0
        allow(File).to receive(:rename).and_wrap_original do |rename, from, to|
          raise Errno::ENOSPC, to if to.end_with?("history-gone.jsonl") && (writes += 1) > 1
          rename.call(from, to)
        end

        expect(ended).to match(items: [entry(saved, "skipped", "workspace_gone", run_id: "r1")],
          runs_going: [{"run_id" => "r1", "workspace" => "gone-own", "id" => saved, "queue" => own_queue}],
          warnings: [start_with("Item #{lost} of gone was taken out of the queue of gone, but could not be written to its history: No space left on device")])
        expect(history(own).map(&:first)).to eq([saved])
      end

      it "gives every item as ended when the history took them all, and says that a later step failed" do
        id = add(own)
        allow(event_log).to receive(:record).and_raise(Errno::EIO, "events.jsonl")

        expect(ended).to match(items: [entry(id, "cancelled", "workspace_gone")], runs_going: [],
          warnings: [match(/\AA step after the queue of gone and its history were written failed: .*events\.jsonl/)])
        expect(history(own).map(&:first)).to eq([id])
      end
    end

    it "says that the items could not be ended when the queue can't be written, as they are still in it" do
      id = add(own)
      allow(Workspace::AtomicFile).to receive(:write).and_raise(Errno::ENOSPC)

      expect(ended).to match(items: [], runs_going: [], warnings: [start_with("Could not end the items of gone in the queue of gone: ")])
      expect(own.peek["items"].map { |item| item["id"] }).to eq([id])
    end

    it "cuts a long summary short" do
      own.add(kind: "go", spec: {"argument" => "fix it " * 40})
      expect(asked[:items].first["what"].length).to eq(80)
    end

    it "gives the flags that address a queue" do
      expect(described_class.queue_flags(own_queue)).to eq(["--name", "gone"])
      expect(described_class.queue_flags(app_queue)).to eq(["--project", "app"])
    end
  end
end
