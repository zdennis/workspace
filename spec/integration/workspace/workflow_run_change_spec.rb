require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkflowRunChange do
  around do |example|
    Dir.mktmpdir("wf-run-change") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:now) { Time.utc(2026, 10, 4, 12, 0, 0) }
  let(:store) do
    Interceptable.subclass(Workspace::WorkflowRunStore, :record_event, :change_owed)
      .new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now }, id_generator: -> { "wr_1" })
  end
  let(:attempt_record) { Workspace::WorkflowAttemptRecord.new(guard: nil, clock: -> { now }) }
  let(:event_log) { CLITestHelpers::FakeEventLog.new }
  let(:spawned) { [] }
  let(:alert_config) { instance_double(Workspace::AlertConfig, for_workspace: {notify: "notify-me", workflow: ["gate"]}) }
  let(:alerts) do
    Interceptable.subclass(Workspace::WorkflowAlerts, :marks, :episodes, :send_episode)
      .new(alert_config: alert_config, spawner: ->(argv, env, _log) { spawned << [argv, env] }, error_output: StringIO.new)
  end
  let(:delivered) { [] }
  let(:deliver) do
    lambda do |run_id, delivery|
      delivered << [run_id, delivery, locked?(run_id)]
      :typed
    end
  end
  let(:change) { described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, alerts: alerts, event_log: event_log) }
  let!(:run_id) do
    store.create({"workflow" => "wf", "workspace" => "app", "state" => "running", "current" => "a", "reason" => nil,
                  "definition" => {"id" => "wf", "steps" => [{"id" => "a"}]},
                  "steps" => {"a" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => now.iso8601}]}}})["id"]
  end

  # The run with the change +edit+ makes to a working copy of it, as a block returns it.
  def edited(run)
    work = run.thawed
    yield work
    Workspace::WorkflowRun.from_h(work)
  end

  # Stands in for WorkflowReviewSummary#post_owed: runs the block given the run and the payload, answering what it answers.
  def poster(&on_post)
    Struct.new(:on_post) { def post_owed(run, payload) = on_post.call(run, payload) }.new(on_post)
  end

  # Whether another change of the run would have to wait: the run's lock is held.
  def locked?(id)
    edit_run(store, id, nonblocking: true) { true }.nil?
  end

  describe "#call" do
    it "writes the run the block returns under the run's lock and returns it as stored" do
      held = nil
      result = change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
        held = locked?(run_id)
        edited(run) { |work| work["note"] = "changed" }
      end

      expect(held).to be(true)
      expect(result).to be_a(Workspace::WorkflowRun)
      expect(result.note).to eq("changed")
      expect(stored_run(store, run_id)["note"]).to eq("changed")
    end

    it "gives the block the stored run as a frozen WorkflowRun, and stores it as read when the block returns nil" do
      given = nil
      before = File.read(File.join(@dir, "runs", "#{run_id}.json"))
      result = change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
        given = run
        nil
      end

      expect(given).to be_a(Workspace::WorkflowRun)
      expect(given).to be_frozen
      expect(given.to_h).to be_frozen
      expect(result.to_h).to eq(given.to_h)
      expect(File.read(File.join(@dir, "runs", "#{run_id}.json"))).to eq(before)
    end

    it "refuses a block that returns something other than a run, and writes nothing" do
      before = File.read(File.join(@dir, "runs", "#{run_id}.json"))

      expect { change.call(run_id, actor: "engine", cause: "test") { |run, _ctx| run.thawed } }.to raise_error(TypeError, /returned Hash/)
      expect(File.read(File.join(@dir, "runs", "#{run_id}.json"))).to eq(before)
    end

    it "gives every call a Context of its own" do
      contexts = []
      change.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
        ctx.deliver({"pane" => "%1"})
        contexts << ctx
        nil
      end
      change.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
        contexts << ctx
        nil
      end

      expect(contexts.uniq(&:object_id).size).to eq(2)
      expect(contexts.last.delivery).to be_nil
    end

    it "hands a registered review round back on the context and runs nothing for it" do
      seen = nil
      result = change.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
        ctx.review({"round" => 1})
        seen = ctx
        nil
      end

      expect(seen.review).to eq("round" => 1)
      expect(result).to be_a(Workspace::WorkflowRun)
      expect(delivered).to eq([])
    end

    it "types a registered line through deliver once the lock is given up, and returns what deliver returns" do
      result = change.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
        ctx.deliver({"step" => "a", "pane" => "%1"})
        nil
      end

      expect(result).to eq(:typed)
      expect(delivered).to eq([[run_id, {"step" => "a", "pane" => "%1", "claim" => 1}, false]])
    end

    describe "owed lines" do
      let(:change) { described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, alerts: alerts, event_log: event_log, clock: -> { now }) }
      let(:line) { {"step" => "a", "attempt" => 1, "workspace" => "app", "pane" => "%1", "text" => "Read it.", "fresh" => false, "cause" => "first"} }

      it "owes each registered line in the change's own write, claim 1, and hands the line on with that claim" do
        file = nil
        deliver = lambda do |id, delivery|
          file = stored_run(store, id)
          delivered << [id, delivery]
          :typed
        end
        owing = described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, clock: -> { now })

        owing.call(run_id, actor: "engine", cause: "test") do |run, ctx|
          ctx.deliver(line)
          edited(run) { |work| work["steps"]["a"]["attempts"].last["delivery"] = "delivering" }
        end

        expect(file["owed"]).to eq([{"kind" => "line", "key" => "a.1", "since" => "2026-10-04T12:00:00.000Z", "claimed_at" => nil, "claim" => 1, "line" => line}])
        expect(file.dig("steps", "a", "attempts", 0, "delivery")).to eq("delivering")
        expect(delivered).to eq([[run_id, line.merge("claim" => 1)]])
      end

      it "keys a composed line by its first step and that step's attempt" do
        composed = {"step" => "a", "steps" => ["a", "b"], "attempts" => {"a" => 1, "b" => 2}, "pane" => "%1", "text" => "x", "fresh" => true}
        change.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
          ctx.deliver(composed)
          nil
        end

        expect(stored_run(store, run_id)["owed"].map { |entry| [entry["key"], entry["claim"]] }).to eq([["a.1", 1]])
      end

      it "keeps the higher claim, the since and the claim stamp of an entry already owed under the key, and drops an old claim the line carried" do
        edit_run(store, run_id) do |run|
          run["owed"] = [{"kind" => "line", "key" => "a.1", "since" => "2026-10-04T11:00:00.000Z", "claimed_at" => "2026-10-04T11:30:00.000Z", "claim" => 3, "tries" => 1, "line" => line}]
        end

        change.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
          ctx.deliver(line.merge("claim" => 1))
          nil
        end

        expect(stored_run(store, run_id)["owed"]).to eq([{"kind" => "line", "key" => "a.1", "since" => "2026-10-04T11:00:00.000Z", "claimed_at" => "2026-10-04T11:30:00.000Z",
                                                          "claim" => 3, "tries" => 1, "line" => line}])
        expect(delivered.map { |_id, delivery, _locked| delivery["claim"] }).to eq([3])
      end

      it "owes nothing for a change that registers no line, leaving the run with no owed key" do
        change.call(run_id, actor: "engine", cause: "test") { |_run, _ctx| nil }

        expect(stored_run(store, run_id)).not_to have_key("owed")
      end
    end

    it "lets deliver make a change of its own after the first one is written" do
      nested = nil
      nested = described_class.new(store: store, attempt_record: attempt_record, alerts: alerts, event_log: event_log,
        deliver: ->(id, _delivery) { nested.call(id, actor: "engine", cause: "test") { |run, _ctx| edited(run) { |work| work["typed"] = true } } })

      result = nested.call(run_id, actor: "engine", cause: "test") do |run, ctx|
        ctx.deliver({"step" => "a"})
        edited(run) { |work| work["dispatched"] = true }
      end

      expect(result.to_h.values_at("dispatched", "typed")).to eq([true, true])
      expect(stored_run(store, run_id).values_at("dispatched", "typed")).to eq([true, true])
    end

    it "never runs a check: one registered is only handed back through the Context" do
      registered = nil
      result = change.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
        ctx.check({"step" => "a", "command" => "true"})
        registered = ctx.check
        nil
      end

      expect(registered).to eq({"step" => "a", "command" => "true"})
      expect(result.id).to eq(run_id)
      expect(delivered).to be_empty
    end

    describe "owed follow-ups" do
      let(:seen) { [] }
      let(:posts) do
        poster do |stored, payload|
          seen << [stored["note"], locked?(run_id), stored_run(store, run_id)["owed"]&.map { |each| each["key"] }, payload]
          payload["ok"]
        end
      end
      let(:change) { described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, alerts: alerts, event_log: event_log, review_summary: posts, clock: -> { now }) }

      it "stores each in the change's own write and posts it once the lock is given up, with the run as stored, keeping one whose post fails" do
        result = change.call(run_id, actor: "engine", cause: "test") do |run, ctx|
          ctx.owe("inbox", "review:#{run_id}:a", {"ok" => false})
          ctx.owe("inbox", "review:#{run_id}:b", {"ok" => true})
          edited(run) { |work| work["note"] = "changed" }
        end

        keys = ["review:#{run_id}:a", "review:#{run_id}:b"]
        expect(seen).to eq([["changed", false, keys, {"ok" => false}], ["changed", false, keys, {"ok" => true}]])
        expect(result.note).to eq("changed")
        expect(stored_run(store, run_id)["owed"]).to eq([{"kind" => "inbox", "key" => "review:#{run_id}:a", "payload" => {"ok" => false}, "since" => now.utc.iso8601(3), "claimed_at" => nil}])
        expect(store.calls_to(:change_owed).size).to eq(1)
      end

      it "keeps the last of two owed under one key" do
        change.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
          ctx.owe("inbox", "review:#{run_id}:a", {"ok" => true, "round" => 1})
          ctx.owe("inbox", "review:#{run_id}:a", {"ok" => true, "round" => 2})
          nil
        end

        expect(seen.map(&:last)).to eq([{"ok" => true, "round" => 2}])
        expect(stored_run(store, run_id)).not_to have_key("owed")
      end

      it "sends the change's alerts before what it owed" do
        order = []
        alerts.on(:send_episode) do |original, episode, run|
          order << :alert
          original.call(episode, run)
        end
        posting = described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, alerts: alerts, review_summary: poster { |*| order << :inbox }, clock: -> { now })

        posting.call(run_id, actor: "engine", cause: "test") do |run, ctx|
          ctx.owe("inbox", "review:#{run_id}:a", {})
          edited(run) { |work| work["steps"]["a"]["gate"] = {"state" => "waiting"} }
        end

        expect(order).to eq(%i[alert inbox])
        expect(stored_run(store, run_id)).not_to have_key("owed")
      end

      it "keeps the entry when the process dies posting it" do
        dying = described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, review_summary: poster { |*| raise NoMemoryError, "killed" }, clock: -> { now })

        expect {
          dying.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
            ctx.owe("inbox", "review:#{run_id}:a", {})
            nil
          end
        }.to raise_error(NoMemoryError)
        expect(stored_run(store, run_id)["owed"].map { |each| each["key"] }).to eq(["review:#{run_id}:a"])
      end

      it "keeps the entry with no poster, for a settle" do
        plain = described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, clock: -> { now })

        plain.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
          ctx.owe("inbox", "review:#{run_id}:a", {})
          nil
        end

        expect(stored_run(store, run_id)["owed"].map { |each| each["key"] }).to eq(["review:#{run_id}:a"])
      end

      it "refuses a kind no send knows, and an alert, which the change owes itself" do
        context = described_class::Context.new("engine", "test")

        expect { context.owe("alert", "k", {}) }.to raise_error(ArgumentError, /can't owe "alert"/)
        expect { context.owe("note", "k", {}) }.to raise_error(ArgumentError)
        expect(context.owes).to eq([])
      end

      it "stores and posts nothing when the block raises" do
        expect do
          change.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
            ctx.owe("inbox", "review:#{run_id}:a", {"ok" => true})
            raise Workspace::Error.new("refused", code: "refused")
          end
        end.to raise_error(Workspace::Error)
        expect(seen).to be_empty
        expect(stored_run(store, run_id)).not_to have_key("owed")
      end
    end

    it "returns nil and runs no block when nonblocking finds the run busy" do
      ran = false
      inner = :not_called
      change.call(run_id, actor: "engine", cause: "test") do |_run, _ctx|
        inner = change.call(run_id, actor: "engine", cause: "test", nonblocking: true) { ran = true }
        nil
      end

      expect(inner).to be_nil
      expect(ran).to be(false)
    end

    it "writes workflow_changed when what a reader sees moved, and nothing when it did not" do
      change.call(run_id, actor: "engine", cause: "test") { |run, _ctx| edited(run) { |work| work["state"] = "waiting" } }
      change.call(run_id, actor: "engine", cause: "test") { |run, _ctx| edited(run) { |work| work["note"] = "unseen" } }

      expect(event_log.events).to eq([{"type" => "workflow_changed", "project" => "app",
                                       "data" => {"run_id" => run_id, "workflow" => "wf", "workspace" => "app", "state" => "waiting", "step" => "a", "reason" => nil}}])
    end

    it "reads the alert marks and episodes inside the lock and sends each once the lock is given up" do
      seen = []
      alerts.on(:marks) do |original, run|
        seen << [:marks, locked?(run_id)]
        original.call(run)
      end
      alerts.on(:episodes) do |original, before, run|
        seen << [:episodes, locked?(run_id), before[:gate]]
        original.call(before, run)
      end
      alerts.on(:send_episode) do |original, episode, run|
        seen << [:send_episode, locked?(run_id), episode["event"]]
        original.call(episode, run)
      end

      change.call(run_id, actor: "engine", cause: "test") { |run, _ctx| edited(run) { |work| work["steps"]["a"]["gate"] = {"state" => "waiting"} } }

      # The second marks is the changed run's, read by episodes.
      expect(seen).to eq([[:marks, true], [:episodes, true, nil], [:marks, true], [:send_episode, false, "gate"]])
      expect(spawned.size).to eq(1)
      expect(spawned.first[1]).to include("WORKSPACE_ALERT_EVENT" => "gate")
    end

    describe "owed alerts" do
      let(:change) { described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, alerts: alerts, event_log: event_log, clock: -> { now }) }
      let(:gate) { ->(run, _ctx) { edited(run) { |work| work["steps"]["a"]["gate"] = {"state" => "waiting"} } } }
      let(:owed_entry) do
        {"kind" => "alert", "key" => "#{run_id}/a/gate", "since" => now.utc.iso8601(3), "claimed_at" => nil,
         "episode" => {"event" => "gate", "step" => "a", "causes" => [], "undelivered" => false, "key" => "#{run_id}/a/gate"}}
      end

      it "owes each episode in the change's own write and clears it once sent, in one more write" do
        stored = nil
        alerts.on(:send_episode) do |original, episode, run|
          stored = stored_run(store, run_id)["owed"]
          original.call(episode, run)
        end

        change.call(run_id, actor: "engine", cause: "test", &gate)

        expect(stored).to eq([owed_entry])
        expect(spawned.size).to eq(1)
        expect(stored_run(store, run_id)).not_to have_key("owed")
        expect(store.calls_to(:change_owed).size).to eq(1)
      end

      it "keeps the entry when the process dies sending it" do
        alerts.on(:send_episode) { |*| raise NoMemoryError, "killed" }

        expect { change.call(run_id, actor: "engine", cause: "test", &gate) }.to raise_error(NoMemoryError)
        expect(stored_run(store, run_id)["owed"]).to eq([owed_entry])
        expect(stored_run(store, run_id)["steps"]["a"]["gate"]).to eq("state" => "waiting")
      end

      it "owes nothing and still makes the change when the alerts raise" do
        alerts.on(:episodes) { |*| raise "alerts broke" }

        result = change.call(run_id, actor: "engine", cause: "test", &gate)

        expect(result.step("a").gate).to eq("state" => "waiting")
        expect(stored_run(store, run_id)).not_to have_key("owed")
        expect(spawned).to eq([])
        expect(store.calls_to(:change_owed)).to eq([])
      end

      it "owes and writes nothing more for a change that starts no episode" do
        change.call(run_id, actor: "engine", cause: "test") { |run, _ctx| edited(run) { |work| work["note"] = "quiet" } }

        expect(stored_run(store, run_id)).not_to have_key("owed")
        expect(store.calls_to(:change_owed)).to eq([])
      end

      it "keeps an entry a later change owed under the same key while the first was being sent" do
        later = owed_entry.merge("since" => (now + 1).utc.iso8601(3))
        alerts.on(:send_episode) do |original, episode, run|
          store.change_owed(run_id) { |owed| Workspace::WorkflowOwed.entries(Workspace::WorkflowOwed.add({"owed" => owed}, later)) }
          original.call(episode, run)
        end

        change.call(run_id, actor: "engine", cause: "test", &gate)

        expect(stored_run(store, run_id)["owed"]).to eq([later])
      end

      it "sends the alerts even when workflow_changed raises" do
        allow(event_log).to receive(:record).and_raise("event log broke")

        change.call(run_id, actor: "engine", cause: "test") { |run, _ctx| edited(run) { |work| work.merge!("state" => "waiting") && work["steps"]["a"]["gate"] = {"state" => "waiting"} } }

        expect(spawned.size).to eq(1)
        expect(stored_run(store, run_id)).not_to have_key("owed")
      end
    end

    it "keeps the attempt's reasons: a reason the block sets opens on the attempt that is open" do
      change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
        edited(run) do |work|
          work["state"] = "waiting"
          work["reason"] = {"code" => "waiting_you", "since" => now.iso8601, "details" => {}}
        end
      end

      expect(stored_run(store, run_id)["steps"]["a"]["attempts"].last["reasons"]).to eq([{"code" => "waiting_you", "since" => now.iso8601, "until" => nil}])
    end
  end

  describe "#call with a run inbox" do
    let(:inbox) { Workspace::InboxStore.new(path: File.join(@dir, "inbox.json"), clock: -> { now }) }
    let(:inbox_events) { CLITestHelpers::FakeEventLog.new }
    let(:error_output) { StringIO.new }
    let(:inbox_for) { ->(_name) { inbox } }
    let(:run_inbox) { Workspace::WorkflowRunInbox.new(inbox_for: inbox_for, event_log: inbox_events, error_output: error_output) }
    let(:change) do
      described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, event_log: event_log, run_inbox: run_inbox)
    end

    def raise_item(key: "review:wr_1:a")
      inbox.upsert({"type" => "review_request", "title" => "Review", "dedupe_key" => key, "links" => {"run_id" => run_id}}, reopen: true)
    end

    def inbox_changes
      inbox_events.events.select { |each| each["type"] == "inbox_changed" }
    end

    it "resolves the run's items once, on the change that completes it" do
      raise_item

      change.call(run_id, actor: "engine", cause: "test") { |run, _ctx| edited(run) { |work| work["state"] = "completed" } }

      expect(inbox.list.first).to include("state" => "done", "done_reason" => "run_ended")
      expect(inbox_changes.size).to eq(1)
    end

    it "resolves the run's items on a cancel" do
      raise_item

      change.call(run_id, actor: "person", cause: "cancel") { |run, _ctx| edited(run) { |work| work["state"] = "cancelled" } }

      expect(inbox.list.first).to include("state" => "done", "done_reason" => "run_ended")
    end

    it "leaves the items alone on a change that does not end the run" do
      raise_item

      change.call(run_id, actor: "engine", cause: "test") { |run, _ctx| edited(run) { |work| work["state"] = "waiting" } }

      expect(inbox.list.first["state"]).to eq("open")
      expect(inbox_changes).to be_empty
    end

    it "resolves after an owed inbox post that reopens the review request" do
      raise_item
      inbox.resolve_all(by: {"kind" => "person"}, done_reason: "approved") { |_| true }
      change = described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, event_log: event_log, run_inbox: run_inbox,
        review_summary: poster { |*| raise_item })

      change.call(run_id, actor: "engine", cause: "test") do |run, ctx|
        ctx.owe("inbox", "review:wr_1:a", {})
        edited(run) { |work| work["state"] = "completed" }
      end

      expect(inbox.list.first).to include("state" => "done", "done_reason" => "run_ended")
      expect(inbox_changes.size).to eq(1)
    end

    it "keeps the change when the inbox can't be read" do
      raise_item
      broken = Workspace::WorkflowRunInbox.new(inbox_for: ->(_name) { raise IOError, "no inbox" }, event_log: inbox_events, error_output: error_output)
      change = described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, run_inbox: broken)

      result = change.call(run_id, actor: "engine", cause: "test") { |run, _ctx| edited(run) { |work| work["state"] = "completed" } }

      expect(result.state).to eq("completed")
      expect(error_output.string).to include("could not resolve the inbox items of run #{run_id}")
    end
  end

  describe "#call when the history can't be written" do
    it "still saves the run and the loss shows in event_errors" do
      log_path = File.join(@dir, "event-errors.log")
      failing = Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now }, event_errors_path: log_path)
      FileUtils.mkdir_p(failing.events_path(run_id))
      failing_change = described_class.new(store: failing, attempt_record: attempt_record, deliver: deliver, alerts: alerts, event_log: event_log)

      failing_change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
        failing_change.event(run, "step_reported", "step" => "a")
        edited(run) { |work| work["note"] = "changed" }
      end

      expect(stored_run(failing, run_id)["note"]).to eq("changed")
      expect(failing.event_errors(run_id).map { |entry| [entry["type"], entry["errno"]] }).to eq([%w[step_reported EISDIR]])
    end
  end

  describe "#event" do
    def lines(id = run_id)
      File.exist?(store.events_path(id)) ? File.readlines(store.events_path(id)).map { |line| JSON.parse(line) } : []
    end

    it "queues a line written inside the block and writes it once the run is stored, still under the lock" do
      seen = nil
      store.on(:record_event) do |original, *args|
        seen = [File.exist?(File.join(@dir, "runs", "#{run_id}.json")) && stored_run(store, run_id)["note"], locked?(run_id)]
        original.call(*args)
      end
      inside = nil
      change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
        change.event(run, "step_reported", "step" => "a")
        inside = lines
        edited(run) { |work| work["note"] = "changed" }
      end

      expect(inside).to eq([])
      expect(seen).to eq(["changed", true])
      expect(lines).to eq([{"ts" => now.iso8601(3), "type" => "step_reported", "step" => "a", "from_state" => "running", "to_state" => "running", "actor" => "engine", "cause" => "test"}])
    end

    it "gives a queued line the change's from_state and to_state, and keeps a key the event has of its own" do
      change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
        change.event(run.to_h, "step_failed", "step" => "a", "to_state" => "own")
        change.event(run, "run_failed")
        edited(run) { |work| work["state"] = "failed" }
      end

      expect(lines.map { |line| line.values_at("type", "from_state", "to_state") }).to eq([%w[step_failed running own], %w[run_failed running failed]])
      expect(store.events_path(run_id)).to start_with(File.join(@dir, "archive"))
    end

    it "writes the change's actor on every queued line, and keeps an actor the event has of its own" do
      change.call(run_id, actor: "sweep", cause: "test") do |run, _ctx|
        change.event(run, "step_stalled", "step" => "a")
        change.event(run, "noted", "actor" => "own")
        nil
      end

      expect(lines.map { |line| line["actor"] }).to eq(%w[sweep own])
    end

    it "writes the change's via on every queued line when given, nil included, and keeps a via the event has of its own" do
      change.call(run_id, actor: "person", cause: "test", via: "cockpit") do |run, _ctx|
        change.event(run, "noted")
        change.event(run, "own", "via" => "own")
        nil
      end
      change.call(run_id, actor: "person", cause: "test", via: nil) { |run, _ctx| change.event(run, "empty") && nil }

      expect(lines.map { |line| line.fetch("via", :absent) }).to eq(["cockpit", "own", nil])
    end

    it "writes no via when none is passed" do
      change.call(run_id, actor: "person", cause: "test") do |run, _ctx|
        change.event(run, "noted")
        nil
      end

      expect(lines.first).not_to have_key("via")
    end

    it "accepts each of engine, agent, person, sweep and daemon, and refuses any other actor before it changes anything" do
      %w[engine agent person sweep daemon].each { |actor| expect { change.call(run_id, actor: actor, cause: "test") { nil } }.not_to raise_error }
      ran = false
      expect { change.call(run_id, actor: "robot", cause: "test") { ran = true } }.to raise_error(ArgumentError, /unknown actor "robot"/)
      expect { change.call(run_id, actor: nil, cause: "test") { ran = true } }.to raise_error(ArgumentError)
      expect(ran).to be(false)
    end

    it "writes the change's cause on every queued line, and keeps a cause the event has of its own" do
      change.call(run_id, actor: "sweep", cause: "sweep_stall") do |run, _ctx|
        change.event(run, "step_stalled", "step" => "a")
        change.event(run, "step_failed", "cause" => "own")
        nil
      end

      expect(lines.map { |line| line["cause"] }).to eq(%w[sweep_stall own])
    end

    it "refuses a missing, empty or non-string cause before it changes anything" do
      ran = false
      expect { change.call(run_id, actor: "engine") { ran = true } }.to raise_error(ArgumentError, /missing keyword: :cause/)
      expect { change.call(run_id, actor: "engine", cause: "") { ran = true } }.to raise_error(ArgumentError, /needs a cause/)
      expect { change.call(run_id, actor: "engine", cause: :tick) { ran = true } }.to raise_error(ArgumentError, /needs a cause/)
      expect(ran).to be(false)
    end

    it "writes no line when the block raises after queueing one" do
      expect do
        change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
          change.event(run, "attempts_extended", "step" => "a")
          raise Workspace::Error.new("refused", code: "refused")
        end
      end.to raise_error(Workspace::Error, "refused")

      expect(lines).to eq([])
    end

    it "writes no line when the store can't write the run" do
      expect do
        change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
          change.event(run, "budget_extended", "step" => "a")
          edited(run) { |work| work["note"] = Float::NAN }
        end
      end.to raise_error(Workspace::Error)

      expect(lines).to eq([])
    end

    it "writes a line for another run at once" do
      other = Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now }, id_generator: -> { "wr_2" })
        .create({"workflow" => "wf", "state" => "running"})["id"]
      inside = nil
      change.call(run_id, actor: "engine", cause: "test") do |_run, _ctx|
        change.event({"id" => other}, "noted")
        inside = lines(other)
        nil
      end

      expect(inside).to eq([{"ts" => now.iso8601(3), "type" => "noted"}])
    end

    it "writes queued lines before the step_dispatched line deliver writes" do
      typing = described_class.new(store: store, attempt_record: attempt_record, alerts: alerts, event_log: event_log,
        deliver: ->(id, delivery) { store.record_event(id, "step_dispatched", "step" => delivery["step"]) })
      typing.call(run_id, actor: "engine", cause: "test") do |run, ctx|
        typing.event(run, "step_dispatching", "step" => "a")
        ctx.deliver({"step" => "a"})
        nil
      end

      expect(lines.map { |line| line["type"] }).to eq(%w[step_dispatching step_dispatched])
    end

    it "writes a line from an owed post at once, and keeps the outer queue past a nested change of the same run" do
      after = nil
      noticing = nil
      notice = poster do |stored, _|
        noticing.event(stored, "noticed")
        after = lines.map { |line| line["type"] }
      end
      noticing = described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, event_log: event_log, review_summary: notice)
      noticing.call(run_id, actor: "engine", cause: "test") do |run, ctx|
        noticing.call(run_id, actor: "engine", cause: "test", nonblocking: true) { nil }
        noticing.event(run, "late")
        ctx.owe("inbox", "review:wr_1:a", {})
        nil
      end

      expect(after).to eq(%w[late noticed])
      expect(lines.map { |line| line.key?("from_state") }).to eq([true, false])
    end

    it "keeps the lines of changes one after the other in change order, each from_state the last to_state" do
      change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
        change.event(run, "first")
        edited(run) { |work| work["state"] = "waiting" }
      end
      change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
        change.event(run, "second")
        edited(run) { |work| work["state"] = "running" }
      end

      expect(lines.map { |line| line.values_at("type", "from_state", "to_state") }).to eq([%w[first running waiting], %w[second waiting running]])
    end

    it "writes no line for a nonblocking change that finds the run busy" do
      inner = :not_called
      change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
        inner = change.call(run_id, actor: "engine", cause: "test", nonblocking: true) { |busy, _inner_ctx| change.event(busy, "never") }
        nil
      end

      expect(inner).to be_nil
      expect(lines).to eq([])
    end

    it "keeps the stored change and the other lines when writing one queued line raises" do
      store.on(:record_event) do |original, id, type, data|
        raise IOError, "disk gone" if type == "broken"
        original.call(id, type, data)
      end
      result = change.call(run_id, actor: "engine", cause: "test") do |run, _ctx|
        change.event(run, "broken")
        change.event(run, "kept")
        edited(run) { |work| work["note"] = "stored" }
      end

      expect(result.note).to eq("stored")
      expect(stored_run(store, run_id)["note"]).to eq("stored")
      expect(lines.map { |line| line["type"] }).to eq(["kept"])
    end

    it "writes Context#event lines as it writes queued ones" do
      change.call(run_id, actor: "engine", cause: "test") do |_run, ctx|
        ctx.event("step_reported", "step" => "a")
        nil
      end

      expect(lines.map { |line| line.values_at("type", "from_state") }).to eq([%w[step_reported running]])
    end
  end
  describe "#settle_owed" do
    let(:clock_at) { [now] }
    let(:change) { described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, alerts: alerts, event_log: event_log, clock: -> { clock_at.first }) }
    let(:window) { Workspace::WorkflowTransitions::DELIVERY_WINDOW }

    def entry(kind, key, since: now, **rest)
      {"kind" => kind, "key" => key, "since" => since.utc.iso8601(3), "claimed_at" => nil}.merge(rest.transform_keys(&:to_s))
    end

    def alert(key = "#{run_id}/a/finished", **rest)
      entry("alert", key, **rest).merge("episode" => {"event" => "finished", "step" => "a", "causes" => [], "undelivered" => false, "key" => key})
    end

    def owe(*entries)
      store.change_owed(run_id) { |_| entries }
    end

    def finish
      change.call(run_id, actor: "engine", cause: "test") { |run, _ctx| edited(run) { |work| work.merge!("state" => "completed", "ended_at" => now.iso8601) } }
      spawned.clear
      store.calls_to(:change_owed).clear
    end

    before { allow(alert_config).to receive(:for_workspace).and_return({notify: "notify-me", workflow: %w[gate finished]}) }

    it "sends a due alert, claimed under the lock first, and clears it after" do
      owe(alert)
      clock_at[0] = now + window + 1
      claimed = nil
      alerts.on(:send_episode) do |original, episode, run|
        claimed = stored_run(store, run_id)["owed"]
        original.call(episode, run)
      end

      expect(change.settle_owed(run_id)).to eq([{"kind" => "alert", "key" => "#{run_id}/a/finished", "outcome" => "sent"}])
      expect(claimed).to eq([alert.merge("claimed_at" => (now + window + 1).utc.iso8601(3))])
      expect(spawned.map { |(_, env)| env["WORKSPACE_ALERT_EVENT"] }).to eq(["finished"])
      expect(stored_run(store, run_id)).not_to have_key("owed")
    end

    it "leaves an alert inside the delivery window, and one another settler claimed, taking no lock" do
      owe(alert, alert("#{run_id}/a/gate", since: now - window - 5, claimed_at: now.utc.iso8601(3)))
      store.calls_to(:change_owed).clear

      expect(change.settle_owed(run_id)).to eq([])
      expect(store.calls_to(:change_owed)).to eq([])
      expect(spawned).to eq([])
    end

    it "sends an alert once when a second settler looks while the first is sending" do
      owe(alert)
      clock_at[0] = now + window + 1
      inner = nil
      alerts.on(:send_episode) do |original, episode, run|
        inner ||= change.settle_owed(run_id)
        original.call(episode, run)
      end

      change.settle_owed(run_id)

      expect(inner).to eq([])
      expect(spawned.size).to eq(1)
    end

    it "clears an entry older than the owed age unsent" do
      owe(alert)
      clock_at[0] = now + Workspace::WorkflowOwed::OWED_MAX_AGE + 1

      expect(change.settle_owed(run_id)).to eq([{"kind" => "alert", "key" => "#{run_id}/a/finished", "outcome" => "expired"}])
      expect(spawned).to eq([])
      expect(stored_run(store, run_id)).not_to have_key("owed")
    end

    it "settles an ended run in its archived file: sends its alert and drops its line, leaving a going run's line" do
      line = entry("line", "a.1", claim: 1, line: {"step" => "a", "attempt" => 1})
      owe(line)
      clock_at[0] = now + window + 1
      expect(change.settle_owed(run_id)).to eq([])
      expect(stored_run(store, run_id)["owed"]).to eq([line])

      finish
      owe(line, alert)

      expect(store.going).to eq([])
      expect(change.settle_owed(run_id)).to eq([{"kind" => "line", "key" => "a.1", "outcome" => "dropped"}, {"kind" => "alert", "key" => "#{run_id}/a/finished", "outcome" => "sent"}])
      expect(spawned.size).to eq(1)
      expect(stored_run(store, run_id)).not_to have_key("owed")
      expect(stored_run(store, run_id)["state"]).to eq("completed")
    end

    it "says what it would settle on a dry run and changes and sends nothing" do
      owe(alert)
      clock_at[0] = now + window + 1
      store.calls_to(:change_owed).clear

      expect(change.settle_owed(run_id, dry_run: true)).to eq([{"kind" => "alert", "key" => "#{run_id}/a/finished", "outcome" => "sent"}])
      expect(store.calls_to(:change_owed)).to eq([])
      expect(spawned).to eq([])
    end

    describe "an owed inbox item" do
      let(:posted) { [] }
      let(:answer) { [true] }
      let(:change) do
        described_class.new(store: store, attempt_record: attempt_record, deliver: deliver, alerts: alerts, event_log: event_log, clock: -> { clock_at.first },
          review_summary: poster { |run, payload| (posted << [run["state"], payload]) && answer.first })
      end
      let(:item) { entry("inbox", "review:#{run_id}:a", payload: {"step" => "a", "round" => 1}) }

      it "posts a due one of a going run from the run as it is now, claimed first, and clears it" do
        owe(item)
        clock_at[0] = now + window + 1

        expect(change.settle_owed(run_id)).to eq([{"kind" => "inbox", "key" => "review:#{run_id}:a", "outcome" => "sent"}])
        expect(posted).to eq([["running", {"step" => "a", "round" => 1}]])
        expect(stored_run(store, run_id)).not_to have_key("owed")
      end

      it "keeps one whose post fails for a later settle" do
        owe(item)
        clock_at[0] = now + window + 1
        answer[0] = false

        expect(change.settle_owed(run_id)).to eq([])
        expect(stored_run(store, run_id)["owed"].map { |each| each["key"] }).to eq(["review:#{run_id}:a"])
        answer[0] = true
        clock_at[0] = now + 2 * window + 2
        expect(change.settle_owed(run_id).map { |each| each["outcome"] }).to eq(["sent"])
        expect(posted.size).to eq(2)
      end

      it "clears one of an ended run without posting it, so the review request its end resolved stays resolved" do
        finish
        owe(item)

        expect(change.settle_owed(run_id)).to eq([{"kind" => "inbox", "key" => "review:#{run_id}:a", "outcome" => "dropped"}])
        expect(posted).to eq([])
        expect(stored_run(store, run_id)).not_to have_key("owed")
      end

      it "drops one of a run that ended after the first read, judging the run again under the lock" do
        owe(item)
        clock_at[0] = now + window + 1
        ended = false
        store.on(:change_owed) do |original, *args, **options, &block|
          unless ended
            ended = true
            finish
          end
          original.call(*args, **options, &block)
        end

        expect(change.settle_owed(run_id)).to eq([{"kind" => "inbox", "key" => "review:#{run_id}:a", "outcome" => "dropped"}])
        expect(posted).to eq([])
        expect(stored_run(store, run_id)).not_to have_key("owed")
      end
    end

    it "keeps a claimed alert when the process dies sending it, and sends it once its claim lapses" do
      owe(alert)
      clock_at[0] = now + window + 1
      alerts.on(:send_episode) { |*| raise NoMemoryError, "killed" }
      expect { change.settle_owed(run_id) }.to raise_error(NoMemoryError)
      alerts.on(:send_episode) { |original, episode, run| original.call(episode, run) }

      expect(change.settle_owed(run_id)).to eq([])
      clock_at[0] = now + 2 * window + 2
      expect(change.settle_owed(run_id).map { |each| each["outcome"] }).to eq(["sent"])
      expect(spawned.size).to eq(1)
    end
  end
end
