require "spec_helper"

RSpec.describe Workspace::DigestFold do
  subject(:fold) { described_class.new }

  let(:now) { Time.utc(2026, 12, 5, 12, 0, 0) }
  let(:state) { {"revision" => 4, "events_cursor" => nil, "situations" => {}} }

  def hook(type, **fields)
    {"type" => type, "at" => "2026-12-05T11:00:00.000Z", "workspace" => "ws", "pane_id" => "%1",
     "boot_id" => "b1", "seq" => 1, "source" => "hook"}.merge(fields.transform_keys(&:to_s))
  end

  def life(type, workspace: "ws", **data)
    {"type" => type, "at" => "2026-12-05T11:00:00.000Z", "timestamp" => "2026-12-05T11:00:00.000Z", "project" => workspace,
     "workspace" => workspace, "source" => "lifecycle", "data" => data.transform_keys(&:to_s)}
  end

  def kinds(changes)
    changes.map { |change| [change[:kind], change[:situation]["key"]] }
  end

  def keys(klass = nil)
    state["situations"].select { |_, s| s["state"] != "handled" && (klass.nil? || s["class"] == klass) }.keys
  end

  describe "dropped types" do
    it "drops tool events and anything off the allow-list" do
      %w[tool_started tool_finished subagent_started prompt_submitted session_started agent_status workflow_advance_started].each do |type|
        expect(fold.fold(state, hook(type), now: now)).to eq([])
      end
      expect(state["situations"]).to be_empty
    end

    it "allows the 24 listed types plus gap, the three lock wait ends and worktree_finished" do
      expect(described_class::ALLOWED_TYPES.size).to eq(28)
      expect(described_class::ALLOWED_TYPES).to include("worktree_finished")
      expect(described_class::ALLOWED_TYPES).to include("lock_released", "gap", "lock_wait_gave_up", "lock_wait_cleared", "lock_wait_abandoned")
    end

    it "reads a gap and an unused type without changing anything" do
      expect(fold.fold(state, {"type" => "gap", "source" => "stream"}, now: now)).to eq([])
      expect(fold.fold(state, life("workflow_run_skipped", run_id: "r1"), now: now)).to eq([])
    end
  end

  describe "perm:<pane>:<seq>" do
    it "opens a need situation with the full shape" do
      changes = fold.fold(state, hook("permission_requested", seq: 7, tool: "Bash", agent_id: nil), now: now)
      expect(kinds(changes)).to eq([[:opened, "perm:%1:7"]])
      expect(changes.first[:situation]).to include(
        "class" => "need", "workspace" => "ws", "count" => 1, "state" => "open", "notified_at" => nil, "rev" => 5,
        "first_seen" => "2026-12-05T11:00:00.000Z", "reason" => "permission for Bash",
        "refs" => include("pane" => "%1", "request_seq" => 7, "boot_id" => "b1", "inbox" => [])
      )
      expect(changes.first[:situation]["id"]).to match(/\As_\h{12}\z/)
    end

    it "bumps count and last_seen only on a repeated request" do
      fold.fold(state, hook("permission_requested", seq: 7), now: now)
      changes = fold.fold(state, hook("permission_requested", seq: 7, at: "2026-12-05T11:05:00.000Z"), now: now)
      expect(kinds(changes)).to eq([[:updated, "perm:%1:7"]])
      expect(changes.first[:situation]).to include("count" => 2, "last_seen" => "2026-12-05T11:05:00.000Z", "first_seen" => "2026-12-05T11:00:00.000Z")
    end

    it "resolves by pane and agent" do
      fold.fold(state, hook("permission_requested", seq: 7, agent_id: "a1"), now: now)
      expect(fold.fold(state, hook("permission_resolved", agent_id: "other"), now: now)).to eq([])
      changes = fold.fold(state, hook("permission_resolved", agent_id: "a1"), now: now)
      expect(kinds(changes)).to eq([[:resolved, "perm:%1:7"]])
      expect(changes.first[:situation]).to include("state" => "handled", "rev" => 5)
    end

    it "treats a resolve with no match, and an out-of-order one, as a no-op" do
      expect(fold.fold(state, hook("permission_resolved"), now: now)).to eq([])
      fold.fold(state, hook("permission_requested", seq: 3), now: now)
      fold.fold(state, hook("permission_resolved"), now: now)
      expect(fold.fold(state, hook("permission_resolved"), now: now)).to eq([])
    end

    it "resolves when the agent state leaves waiting, or the session ends" do
      fold.fold(state, hook("permission_requested", seq: 1), now: now)
      expect(kinds(fold.fold(state, life("agent_state", pane_id: "%1", state: "working"), now: now))).to eq([[:resolved, "perm:%1:1"]])
      fold.fold(state, hook("permission_requested", seq: 2), now: now)
      expect(kinds(fold.fold(state, hook("session_ended", kind: "claude", reason: "exit"), now: now))).to eq([[:resolved, "perm:%1:2"]])
    end

    it "resolves an older boot's request when a new boot asks" do
      fold.fold(state, hook("permission_requested", seq: 5, boot_id: "b1"), now: now)
      changes = fold.fold(state, hook("permission_requested", seq: 1, boot_id: "b2"), now: now)
      expect(kinds(changes)).to eq([[:resolved, "perm:%1:5"], [:opened, "perm:%1:1"]])
    end

    it "never opens for a policy decision seen in the same batch" do
      lines = [hook("permission_requested", seq: 2), hook("permission_resolved", seq: 3, by: "policy", wait_ms: 0, outcome: "approved")]
      expect(fold.fold_batch(state, lines, now: now)).to eq([])
      expect(state["situations"]).to be_empty
    end

    it "resolves normally when a person's decision follows" do
      lines = [hook("permission_requested", seq: 2), hook("permission_resolved", seq: 3, by: "tool_use", wait_ms: 4000)]
      expect(kinds(fold.fold_batch(state, lines, now: now))).to eq([[:opened, "perm:%1:2"], [:resolved, "perm:%1:2"]])
    end

    it "resolves a request opened by an earlier batch even when the decision is a policy's" do
      fold.fold_batch(state, [hook("permission_requested", seq: 2)], now: now)
      changes = fold.fold_batch(state, [hook("permission_resolved", seq: 3, by: "hang_guard", wait_ms: 0)], now: now)
      expect(kinds(changes)).to eq([[:resolved, "perm:%1:2"]])
    end
  end

  describe "waiting:<pane>" do
    it "opens on a notification and resolves when the pane stops waiting" do
      expect(kinds(fold.fold(state, hook("notification", notification_type: "elicitation_dialog"), now: now))).to eq([[:opened, "waiting:%1"]])
      expect(kinds(fold.fold(state, life("agent_state", pane_id: "%1", state: "idle"), now: now))).to eq([[:resolved, "waiting:%1"]])
    end

    it "opens no wait for a notification that does not mean waiting when no pane fact says otherwise" do
      %w[idle_prompt auth_success].each { |type| fold.fold(state, hook("notification", notification_type: type), now: now) }
      fold.fold(state, hook("notification"), now: now)
      expect(keys).to be_empty
    end

    it "opens a wait for an idle_prompt notification when the pane fact says it waits" do
      pane = {"pane_id" => "%1", "state" => "waiting", "waiting_reason" => "input"}
      fold.fold(state, hook("notification", notification_type: "idle_prompt"), now: now, facts: {"pane" => pane})
      expect(keys).to eq(["waiting:%1"])
    end

    it "opens on a waiting agent_state or agent_alert, but not on an idle alert" do
      fold.fold(state, life("agent_alert", pane_id: "%2", kind: "idle"), now: now)
      expect(keys).to be_empty
      fold.fold(state, life("agent_alert", pane_id: "%2", kind: "waiting"), now: now)
      fold.fold(state, life("agent_state", pane_id: "%3", state: "waiting"), now: now)
      expect(keys).to contain_exactly("waiting:%2", "waiting:%3")
    end

    it "does not open while a permission is open on the pane, and a permission closes an open wait" do
      fold.fold(state, hook("permission_requested", seq: 1), now: now)
      fold.fold(state, life("agent_state", pane_id: "%1", state: "waiting"), now: now)
      expect(keys).to eq(["perm:%1:1"])

      other = {"revision" => 0, "situations" => {}}
      fold.fold(other, life("agent_state", pane_id: "%1", state: "waiting"), now: now)
      changes = fold.fold(other, hook("permission_requested", seq: 1), now: now)
      expect(kinds(changes)).to eq([[:resolved, "waiting:%1"], [:opened, "perm:%1:1"]])
    end

    it "trusts the re-read pane over a stale event" do
      changes = fold.fold(state, life("agent_state", pane_id: "%1", state: "waiting"), facts: {"pane" => {"state" => "idle"}}, now: now)
      expect(changes).to eq([])
      fold.fold(state, life("agent_state", pane_id: "%1", state: "waiting"), facts: {"pane" => {"state" => "waiting", "waiting_reason" => "permission"}}, now: now)
      expect(keys).to be_empty
    end
  end

  describe "run-stuck, gate, progress and done" do
    def changed(reason: nil, step: "plan", state_name: "running", **extra)
      life("workflow_changed", run_id: "r1", workflow: "rpiv", state: state_name, step: step, reason: reason, **extra)
    end

    it "opens run-stuck for a stuck reason and resolves it when the reason changes" do
      expect(kinds(fold.fold(state, changed(reason: "failed_check"), now: now))).to include([:opened, "run-stuck:r1:failed_check"])
      changes = fold.fold(state, changed(reason: "pane_gone"), now: now)
      expect(kinds(changes)).to eq([[:resolved, "run-stuck:r1:failed_check"], [:opened, "run-stuck:r1:pane_gone"]])
      expect(state["situations"]["run-stuck:r1:pane_gone"]["class"]).to eq("stuck")
    end

    it "ignores reasons that are not stuck" do
      fold.fold(state, changed(reason: "retry_backoff"), now: now)
      expect(keys("stuck")).to be_empty
    end

    it "resolves run-stuck when the run ends" do
      fold.fold(state, changed(reason: "failed_check"), now: now)
      changes = fold.fold(state, changed(state_name: "failed"), facts: {"run" => {"terminal" => true, "state" => "failed"}}, now: now)
      expect(kinds(changes)).to eq([[:resolved, "run-stuck:r1:failed_check"], [:resolved, "progress:r1"]])
    end

    it "opens a gate only when the re-read shows one waiting, and moves it with the step" do
      fold.fold(state, changed(reason: "waiting_you"), now: now)
      expect(keys).not_to include("gate:r1:plan")

      facts = {"run" => {"gate_waiting" => true, "step" => "plan", "reason" => "waiting_you"}}
      expect(kinds(fold.fold(state, changed(reason: "waiting_you"), facts: facts, now: now))).to include([:opened, "gate:r1:plan"])
      expect(keys("need")).to eq(["gate:r1:plan"])

      moved = fold.fold(state, changed(step: "implement"), facts: {"run" => {"gate_waiting" => false, "step" => "implement"}}, now: now)
      expect(kinds(moved)).to include([:resolved, "gate:r1:plan"])
    end

    it "resolves a gate on a step or reason change when nothing was re-read" do
      fold.fold(state, changed(reason: "waiting_you"), facts: {"run" => {"gate_waiting" => true}}, now: now)
      expect(keys).to include("gate:r1:plan")
      expect(kinds(fold.fold(state, changed(step: "implement", reason: nil), now: now))).to include([:resolved, "gate:r1:plan"])
    end

    it "replaces progress in place, and only when the step moves" do
      fold.fold(state, changed, now: now)
      expect(state["situations"]["progress:r1"]).to include("class" => "progress", "reason" => "step plan")
      expect(fold.fold(state, changed, now: now)).to eq([])
      expect(kinds(fold.fold(state, changed(step: "implement"), now: now))).to eq([[:updated, "progress:r1"]])
    end

    it "opens done for a completed run" do
      fold.fold(state, changed, now: now)
      changes = fold.fold(state, changed(state_name: "completed"), facts: {"run" => {"terminal" => true, "state" => "completed"}}, now: now)
      expect(kinds(changes)).to eq([[:resolved, "progress:r1"], [:opened, "done:r1"]])
    end

    it "re-reads the run for a non-zero process exit, and ignores a clean one or no facts" do
      exited = life("workflow_process_exited", run_id: "r1", kind: "agent", exit_code: 1)
      facts = {"run" => {"state" => "running", "reason" => "agent_gone", "step" => "plan"}}
      expect(fold.fold(state, exited, now: now)).to eq([])
      expect(fold.fold(state, life("workflow_process_exited", run_id: "r1", exit_code: 0), facts: facts, now: now)).to eq([])
      expect(kinds(fold.fold(state, exited, facts: facts, now: now))).to eq([[:opened, "run-stuck:r1:agent_gone"]])
    end

    describe "every stored stop reason" do
      def going(code, kind: nil, since: "2026-12-05T11:00:00Z", gate: false)
        {"id" => "r1", "workspace" => "ws", "state" => "waiting", "step" => "plan", "reason" => code,
         "reason_kind" => kind, "reason_since" => since, "paused" => nil, "gate_waiting" => gate, "terminal" => false}
      end

      stuck = [["waiting_you", "dispatch"], ["waiting_you", "review"], ["waiting_you", "delivery"], ["failed_check", nil],
        ["budget_spent", nil], ["run_timed_out", nil], ["turn_ended_incomplete", nil], ["pane_gone", nil], ["agent_gone", nil],
        ["step_timed_out", nil]]
      stuck.each do |code, kind|
        it "opens one run-stuck situation for #{code} #{kind}".strip do
          fold.reconcile(state, {"runs" => [going(code, kind: kind)]}, now: now)
          expect(keys).to eq(["run-stuck:r1:#{code}"])
          expect(keys("stuck")).to eq(["run-stuck:r1:#{code}"])
        end
      end

      it "judges a run without reading the machine clock" do
        allow(Time).to receive(:now).and_raise("clock read")
        fold.reconcile(state, {"runs" => [going("failed_check"), going("waiting_lock", since: "2026-12-05T08:00:00Z").merge("id" => "r2")]}, now: now)
        expect(keys).to eq(["run-stuck:r1:failed_check"])
      end

      def park(expires) = {"id" => "p1", "pane" => "%1", "expires_at" => expires}

      it "opens nothing while a resume is parked and waiting, though the stored reason stays" do
        fold.reconcile(state, {"runs" => [going("failed_check").merge("parked" => park("2026-12-05T12:30:00Z"))]}, now: now)
        expect(keys).to be_empty
      end

      it "still hides a park at the very moment it expires" do
        fold.reconcile(state, {"runs" => [going("failed_check").merge("parked" => park(now.utc.iso8601))]}, now: now)
        expect(keys).to be_empty
      end

      it "opens run-stuck as waiting_you once a parked resume is past its limit" do
        fold.reconcile(state, {"runs" => [going("failed_check").merge("parked" => park("2026-12-05T11:00:00Z"))]}, now: now)
        expect(keys).to eq(["run-stuck:r1:waiting_you"])
      end

      it "opens only the gate when the park is past its limit and a gate waits" do
        fold.reconcile(state, {"runs" => [going("waiting_you", kind: "gate", gate: true).merge("parked" => park("2026-12-05T11:00:00Z"))]}, now: now)
        expect(keys).to eq(["gate:r1:plan"])
      end

      it "reads a park with no or an unreadable limit as past it, as the shared rule does" do
        [park(nil), park("soon")].each do |p|
          fold.reconcile(state, {"runs" => [going("failed_check").merge("parked" => p)]}, now: now)
          expect(keys).to eq(["run-stuck:r1:waiting_you"])
        end
      end

      describe "one fixture holding a run per stored code" do
        let(:codes) do
          stuck.map { |code, kind| [code, kind, false] } + [["review_no_change", nil, false], ["waiting_you", "gate", true],
            ["turn_ended_background", nil, false], ["retry_backoff", nil, false], ["waiting_lock", nil, false]]
        end
        let(:fixture) do
          codes.each_with_index.map do |(code, kind, gate), i|
            going(code, kind: kind, gate: gate, since: "2026-12-05T11:50:00Z").merge("id" => "r#{i + 1}")
          end
        end
        let(:expected) do
          stuck_ids = stuck.each_index.map { |i| "run-stuck:r#{i + 1}:#{stuck[i][0]}" }
          gate_id = "gate:r#{stuck.size + 2}:plan"
          (stuck_ids + ["run-stuck:r#{stuck.size + 1}:review_no_change", gate_id]).sort
        end

        it "opens exactly the stuck codes once and the gate, then reconciles again with no changes" do
          fold.reconcile(state, {"runs" => fixture}, now: now)
          expect(keys.sort).to eq(expected)
          expect(fold.reconcile(state, {"runs" => fixture}, now: now)).to eq([])
          expect(keys.sort).to eq(expected)
        end

        it "opens the same keys when each run arrives as a workflow_changed line" do
          fixture.each do |run|
            fold.fold(state, life("workflow_changed", run_id: run["id"], workflow: "rpiv", state: "waiting", step: "plan", reason: run["reason"]),
              facts: {"run" => run}, now: now)
          end
          expect(keys.reject { |key| key.start_with?("progress:") }.sort).to eq(expected)
          expect(fold.reconcile(state, {"runs" => fixture}, now: now)).to eq([])
        end
      end

      it "opens only the gate for a waiting_you gate" do
        fold.reconcile(state, {"runs" => [going("waiting_you", kind: "gate", gate: true)]}, now: now)
        expect(keys).to eq(["gate:r1:plan"])
      end

      [["turn_ended_background", nil], ["retry_backoff", nil], ["waiting_lock", nil]].each do |code, _|
        it "opens nothing for #{code}" do
          fold.reconcile(state, {"runs" => [going(code, since: "2026-12-05T08:00:00Z")]}, now: now)
          expect(keys).to be_empty
        end
      end
    end

    describe "a paused run" do
      let(:pause) { {"since" => "2026-12-05T11:30:00Z", "by" => "person"} }

      def view(paused: nil, reason: "failed_check", state_name: "waiting", terminal: false)
        {"id" => "r1", "workspace" => "ws", "state" => state_name, "step" => "plan", "reason" => reason, "reason_kind" => nil,
         "reason_since" => "2026-12-05T11:00:00Z", "paused" => paused, "gate_waiting" => false, "terminal" => terminal}
      end

      it "opens one run-paused need, and no run-stuck for the stop it holds, from a workflow_changed line" do
        fold.fold(state, changed(reason: "failed_check"), facts: {"run" => view}, now: now)
        expect(keys("stuck")).to eq(["run-stuck:r1:failed_check"])
        changes = fold.fold(state, changed(reason: "failed_check"), facts: {"run" => view(paused: pause)}, now: now)
        expect(kinds(changes)).to eq([[:resolved, "run-stuck:r1:failed_check"], [:opened, "run-paused:r1"]])
        expect(state["situations"]["run-paused:r1"]).to include("class" => "need", "reason" => "paused", "refs" => include("run" => "r1"))
        expect(keys("stuck")).to be_empty
        expect(keys("need")).to eq(["run-paused:r1"])
      end

      it "is picked up by the reconcile when no workflow_changed line came (the fingerprint ignores paused)" do
        fold.reconcile(state, {"runs" => [view]}, now: now)
        changes = fold.reconcile(state, {"runs" => [view(paused: pause)]}, now: now)
        expect(kinds(changes)).to eq([[:resolved, "run-stuck:r1:failed_check"], [:opened, "run-paused:r1"]])
        expect(fold.reconcile(state, {"runs" => [view(paused: pause)]}, now: now)).to eq([])
      end

      it "opens no run-stuck while paused, whatever stop reason follows" do
        fold.reconcile(state, {"runs" => [view(paused: pause, reason: "pane_gone")]}, now: now)
        expect(keys).to eq(["run-paused:r1"])
      end

      it "resolves run-paused on unpause and shows the stop again" do
        fold.reconcile(state, {"runs" => [view(paused: pause)]}, now: now)
        changes = fold.reconcile(state, {"runs" => [view]}, now: now)
        expect(kinds(changes)).to eq([[:resolved, "run-paused:r1"], [:opened, "run-stuck:r1:failed_check"]])
      end

      it "resolves run-paused when the run ends, by line or by reconcile" do
        fold.reconcile(state, {"runs" => [view(paused: pause)]}, now: now)
        changes = fold.fold(state, changed(state_name: "failed"), facts: {"run" => {"terminal" => true, "state" => "failed"}}, now: now)
        expect(kinds(changes)).to include([:resolved, "run-paused:r1"])
        fold.reconcile(state, {"runs" => [view(paused: pause)]}, now: now)
        expect(kinds(fold.reconcile(state, {"runs" => []}, now: now))).to eq([[:resolved, "run-paused:r1"]])
      end
    end

    it "treats an unknown run as ended" do
      fold.fold(state, changed(reason: "failed_check"), now: now)
      fold.fold(state, changed, facts: {"run" => {"terminal" => true}}, now: now)
      expect(keys("stuck")).to be_empty
    end
  end

  describe "ask:<ws>:<id>" do
    it "opens a default situation, then resolves on answer or withdrawal" do
      changes = fold.fold(state, life("ask_created", id: "a1", pane_id: "%4"), facts: {"asks" => [{"id" => "a1", "question" => "Use X?", "pane_id" => "%4"}]}, now: now)
      expect(kinds(changes)).to eq([[:opened, "ask:ws:a1"]])
      expect(changes.first[:situation]).to include("class" => "default", "reason" => "Use X?", "refs" => include("ask" => "a1", "pane" => "%4"))
      expect(kinds(fold.fold(state, life("ask_answered", id: "a1"), now: now))).to eq([[:resolved, "ask:ws:a1"]])
      fold.fold(state, life("ask_created", id: "a2"), now: now)
      expect(kinds(fold.fold(state, life("ask_withdrawn", id: "a2"), now: now))).to eq([[:resolved, "ask:ws:a2"]])
    end

    it "opens an ask with the time it was asked as first_seen, and an update does not move it" do
      ask = {"workspace" => "ws", "id" => "a1", "question" => "Q?", "asked_at" => "2026-12-05T11:00:00Z"}
      fold.reconcile(state, {"asks" => [ask]}, now: now)
      situation = state["situations"]["ask:ws:a1"]
      expect(situation).to include("first_seen" => "2026-12-05T11:00:00.000Z", "last_seen" => "2026-12-05T12:00:00.000Z")
      fold.reconcile(state, {"asks" => [ask.merge("question" => "Q2?")]}, now: now + 60)
      expect(state["situations"]["ask:ws:a1"]).to include("reason" => "Q2?", "first_seen" => "2026-12-05T11:00:00.000Z")
    end

    it "resolves an ask the re-read no longer lists" do
      fold.fold(state, life("ask_created", id: "a1"), now: now)
      changes = fold.fold(state, life("ask_answered", id: "a1"), facts: {"asks" => []}, now: now)
      expect(kinds(changes)).to eq([[:resolved, "ask:ws:a1"]])
    end
  end

  describe "queue-held:<ws>:<item>" do
    it "opens on held, resolves on finished, and tracks pause from a re-read" do
      expect(kinds(fold.fold(state, life("work_queue_item_held", id: "i1", reason: "parked"), now: now))).to eq([[:opened, "queue-held:ws:i1"]])
      expect(kinds(fold.fold(state, life("work_queue_item_finished", id: "i1"), now: now))).to eq([[:resolved, "queue-held:ws:i1"]])

      paused = {"queue" => {"workspace" => "ws", "paused" => true, "held" => []}}
      expect(kinds(fold.fold(state, life("work_queue_paused", reason: "manual"), facts: paused, now: now))).to eq([[:opened, "queue-held:ws:paused"]])
    end

    it "resolves a hold the queue snapshot no longer shows (unhold writes no event)" do
      fold.fold(state, life("work_queue_item_held", id: "i1", reason: "gate"), now: now)
      facts = {"queue" => {"workspace" => "ws", "paused" => false, "held" => []}}
      expect(kinds(fold.fold(state, life("work_queue_item_held", id: "i2"), facts: facts, now: now))).to eq([[:resolved, "queue-held:ws:i1"]])
    end

    it "keeps queue progress per workspace, apart from plan progress" do
      fold.fold(state, life("plan_progress", current: "Task 2"), now: now)
      fold.fold(state, life("work_queue_item_started", id: "i1"), now: now)
      expect(keys("progress")).to contain_exactly("progress:plan:ws", "progress:queue:ws")
      fold.fold(state, life("work_queue_item_finished", id: "i1"), now: now)
      expect(keys("progress")).to eq(["progress:plan:ws"])
    end
  end

  describe "a workspace that ended" do
    def open_everything
      fold.fold(state, hook("permission_requested", tool: "Bash"), now: now)
      fold.fold(state, hook("notification", pane_id: "%2", notification_type: "elicitation_dialog"), now: now)
      fold.fold(state, life("ask_created", id: "a1"), now: now)
      fold.fold(state, life("work_queue_item_held", id: "i1", reason: "gate"), now: now)
      inbox = {"scope" => "workspace:ws", "workspace" => "ws", "items" => [{"id" => "n1", "type" => "alert", "title" => "Boom", "state" => "open"}]}
      fold.fold(state, life("inbox_changed", scope: "workspace"), facts: {"inbox" => inbox}, now: now)
      fold.fold(state, hook("permission_requested", workspace: "other", pane_id: "%9", tool: "Bash"), now: now)
    end

    it "resolves that workspace's permissions and waits on worktree_finished, and leaves asks, queue holds and inbox groups open" do
      open_everything
      expect(keys.size).to eq(6)

      changes = fold.fold(state, life("worktree_finished", outcome: "merged"), now: now)

      expect(changes.map { |change| change[:kind] }).to include(:resolved)
      expect(keys - ["done:ws"]).to contain_exactly("perm:%9:1", "ask:ws:a1", "queue-held:ws:i1", keys.find { |k| k.start_with?("inbox-group:") })
    end

    it "still opens done for worktree_finished" do
      fold.fold(state, life("worktree_finished", outcome: "merged"), now: now)
      expect(keys("done")).to eq(["done:ws"])
    end

    it "reads the workspace from the lifecycle project when the data has none" do
      open_everything
      line = life("worktree_finished").tap { |l| l.delete("workspace") }
      fold.fold(state, line, now: now)
      expect(keys - ["done:ws"]).to contain_exactly("perm:%9:1", "ask:ws:a1", "queue-held:ws:i1", keys.find { |k| k.start_with?("inbox-group:") })
      expect(keys).to include("done:ws")
    end
  end

  describe "lock-wait:<repo>:<lock>" do
    def wait_started
      life("lock_wait_started", workspace: "repo", lock: "devenv", run_id: "r1")
    end

    it "opens as fyi and resolves on each ending type, lock_released included" do
      %w[lock_acquired lock_released lock_takeover lock_wait_gave_up lock_wait_cleared lock_wait_abandoned].each do |type|
        fold.fold(state, wait_started, now: now)
        expect(kinds(fold.fold(state, life(type, workspace: "repo", lock: "devenv"), now: now))).to eq([[:resolved, "lock-wait:repo:devenv"]])
      end
      expect(state["situations"].size).to eq(1)
    end

    it "opens again after a resolve, as a new situation" do
      first = fold.fold(state, wait_started, now: now).first[:situation]["id"]
      fold.fold(state, life("lock_released", workspace: "repo", lock: "devenv"), now: now)
      again = fold.fold(state, wait_started.merge("at" => "2026-12-05T11:30:00.000Z"), now: now)
      expect(kinds(again)).to eq([[:opened, "lock-wait:repo:devenv"]])
      expect(again.first[:situation]["id"]).not_to eq(first)
    end

    it "becomes stuck after 30 minutes" do
      fold.fold(state, wait_started, now: now)
      expect(fold.tick(state, now: Time.utc(2026, 12, 5, 11, 20, 0))).to eq([])
      changes = fold.tick(state, now: Time.utc(2026, 12, 5, 11, 40, 0))
      expect(kinds(changes)).to eq([[:updated, "lock-wait:repo:devenv"]])
      expect(state["situations"]["lock-wait:repo:devenv"]["class"]).to eq("stuck")
      expect(fold.tick(state, now: Time.utc(2026, 12, 5, 11, 41, 0))).to eq([])
    end

    it "is resolved by dev_stopped for the lock" do
      fold.fold(state, wait_started, now: now)
      expect(kinds(fold.fold(state, life("dev_stopped", workspace: "repo", lock: "devenv"), now: now))).to eq([[:resolved, "lock-wait:repo:devenv"]])
    end
  end

  describe "inbox-group" do
    def item(id, type, title, **extra)
      {"id" => id, "type" => type, "title" => title, "state" => "open"}.merge(extra.transform_keys(&:to_s))
    end

    def inbox(*items)
      {"inbox" => {"scope" => "workspace:ws", "workspace" => "ws", "items" => items}}
    end

    let(:changed) { life("inbox_changed", id: "i1", scope: "workspace", scope_key: "ws", state: "open", change: "created") }

    it "groups items by type and dedupe key or title, with the class by type" do
      facts = inbox(item("i1", "alert", "Disk"), item("i2", "note", "Hello"), item("i3", "note", "Hello"), item("i4", "todo", "Do", dedupe_key: "k"),
        item("i5", "review_request", "Review", dedupe_key: "review:r1:plan", run_id: "r1", run_terminal: false))
      fold.fold(state, changed, facts: facts, now: now)
      groups = state["situations"].values.to_h { |s| [s["key"].delete_prefix("inbox-group:workspace:ws:"), [s["class"], s["count"]]] }
      expect(groups).to eq("alert:Disk" => ["need", 1], "note:Hello" => ["fyi", 2], "todo:k" => ["fyi", 1], "review_request:review:r1:plan" => ["default", 1])
      expect(state["situations"].values.find { |s| s["count"] == 2 }["refs"]["inbox"]).to eq(%w[i2 i3])
    end

    it "updates a group whose members changed and resolves one that emptied" do
      fold.fold(state, changed, facts: inbox(item("i1", "note", "Hi"), item("i2", "note", "Hi")), now: now)
      expect(kinds(fold.fold(state, changed, facts: inbox(item("i1", "note", "Hi"), item("i2", "note", "Hi")), now: now))).to eq([])
      expect(kinds(fold.fold(state, changed, facts: inbox(item("i1", "note", "Hi")), now: now))).to eq([[:updated, "inbox-group:workspace:ws:note:Hi"]])
      expect(kinds(fold.fold(state, changed, facts: inbox(item("i1", "note", "Hi", state: "done")), now: now))).to eq([[:resolved, "inbox-group:workspace:ws:note:Hi"]])
    end

    it "does not count a review_request whose run has ended or is unknown" do
      facts = inbox(item("i1", "review_request", "Review", run_id: "r1", run_terminal: true), item("i2", "review_request", "Gone", run_id: "r9"))
      expect(fold.fold(state, changed, facts: facts, now: now)).to eq([])
    end

    it "resolves a review_request group once its run ends" do
      going = inbox(item("i1", "review_request", "Review", run_id: "r1", run_terminal: false))
      fold.fold(state, changed, facts: going, now: now)
      ended = inbox(item("i1", "review_request", "Review", run_id: "r1", run_terminal: true))
      expect(fold.fold(state, changed, facts: ended, now: now).map { |c| c[:kind] }).to eq([:resolved])
    end

    it "does nothing without a re-read" do
      expect(fold.fold(state, changed, now: now)).to eq([])
    end
  end

  describe "progress and done from other events" do
    it "keeps plan progress per workspace and counts repeats" do
      fold.fold(state, life("plan_progress", current: "T2"), now: now)
      changes = fold.fold(state, life("plan_progress", current: "T3"), now: now)
      expect(changes.first[:situation]).to include("key" => "progress:plan:ws", "count" => 2, "reason" => "T3")
    end

    it "opens done for a finished worktree, and ages progress and done out after a day" do
      fold.fold(state, life("worktree_finished", outcome: "merged"), now: now)
      fold.fold(state, life("plan_progress", current: "T2"), now: now)
      expect(keys("done")).to eq(["done:ws"])
      later = Time.utc(2026, 12, 6, 12, 0, 1)
      expect(kinds(fold.tick(state, now: later))).to contain_exactly([:resolved, "done:ws"], [:resolved, "progress:plan:ws"])
    end
  end

  describe "#reconcile" do
    it "replaces store-backed situations with the full read" do
      fold.fold(state, life("ask_created", id: "old"), now: now)
      fold.fold(state, life("work_queue_item_held", id: "gone"), now: now)
      fold.fold(state, life("workflow_changed", run_id: "ended", state: "running", step: "s", reason: "failed_check"), now: now)
      facts = {
        "runs" => [{"id" => "r1", "workspace" => "ws", "state" => "running", "step" => "plan", "reason" => "pane_gone", "gate_waiting" => false}],
        "asks" => [{"workspace" => "ws", "id" => "a1", "question" => "Q?"}],
        "inbox" => [{"scope" => "global", "workspace" => nil, "items" => [{"id" => "i1", "type" => "alert", "title" => "T", "state" => "open"}]}],
        "queues" => [{"workspace" => "ws", "paused" => false, "held" => [{"id" => "h1", "reason" => "gate"}]}]
      }
      changes = fold.reconcile(state, facts, now: now)
      expect(kinds(changes)).to include([:resolved, "ask:ws:old"], [:resolved, "queue-held:ws:gone"], [:resolved, "run-stuck:ended:failed_check"],
        [:opened, "run-stuck:r1:pane_gone"], [:opened, "ask:ws:a1"], [:opened, "inbox-group:global:alert:T"], [:opened, "queue-held:ws:h1"])
      expect(fold.reconcile(state, facts, now: now)).to eq([])
    end

    it "leaves the state unchanged when the same runs are reconciled again, gate and stuck included" do
      facts = {"runs" => [
        {"id" => "r1", "workspace" => "ws", "state" => "running", "step" => "plan", "reason" => "waiting_you", "gate_waiting" => true},
        {"id" => "r2", "workspace" => "ws", "state" => "running", "step" => "plan", "reason" => "pane_gone", "gate_waiting" => false}
      ]}
      later = now + 60
      fold.reconcile(state, facts, now: now)
      expect(keys).to include("gate:r1:plan", "run-stuck:r2:pane_gone")
      before = Marshal.load(Marshal.dump(state))
      expect(fold.reconcile(state, facts, now: later)).to eq([])
      expect(state).to eq(before)
    end

    it "leaves event-only situations alone when their facts are not given" do
      fold.fold(state, hook("permission_requested", seq: 1), now: now)
      expect(fold.reconcile(state, {"asks" => []}, now: now)).to eq([])
      expect(keys).to eq(["perm:%1:1"])
    end

    it "keeps a situation's workspace and reason when a later read gives none" do
      scope = {"scope" => "workspace:ws", "workspace" => "ws", "items" => [{"id" => "i1", "type" => "alert", "title" => "T", "state" => "open"}]}
      fold.reconcile(state, {"inbox" => [scope]}, now: now)
      later = {"scope" => "workspace:ws", "workspace" => nil, "items" => [{"id" => "i1", "type" => "alert", "title" => "T", "state" => "open"}]}
      expect(fold.reconcile(state, {"inbox" => [later]}, now: now)).to eq([])
      expect(state["situations"]["inbox-group:workspace:ws:alert:T"]).to include("workspace" => "ws", "reason" => "T")
    end

    it "resolves waits for panes that no longer wait and opens ones the events missed" do
      fold.fold(state, life("agent_state", pane_id: "%1", state: "waiting"), now: now)
      fold.fold(state, hook("permission_requested", pane_id: "%2", seq: 1), now: now)
      panes = [{"pane_id" => "%3", "workspace" => "ws", "state" => "waiting", "waiting_reason" => "question"},
        {"pane_id" => "%2", "workspace" => "ws", "state" => "waiting", "waiting_reason" => "permission"}]
      changes = fold.reconcile(state, {"panes" => panes}, now: now)
      expect(kinds(changes)).to contain_exactly([:resolved, "waiting:%1"], [:opened, "waiting:%3"])
      expect(keys).to contain_exactly("perm:%2:1", "waiting:%3")
    end
  end

  describe "state handling" do
    it "never touches revision or the events cursor, and stamps rev with the next revision" do
      fold.fold(state, hook("permission_requested"), now: now)
      expect(state).to include("revision" => 4, "events_cursor" => nil)
      expect(state["situations"].values.first["rev"]).to eq(5)
    end

    it "stamps now on a line with no usable time" do
      fold.fold(state, hook("permission_requested", at: "junk"), now: now)
      expect(state["situations"].values.first["first_seen"]).to eq("2026-12-05T12:00:00.000Z")
    end

    it "hands out copies, so later folds do not change returned situations" do
      first = fold.fold(state, hook("permission_requested"), now: now).first[:situation]
      fold.fold(state, hook("permission_resolved"), now: now)
      expect(first["state"]).to eq("open")
    end
  end
end
