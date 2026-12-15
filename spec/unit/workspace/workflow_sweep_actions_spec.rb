require "spec_helper"

RSpec.describe Workspace::WorkflowSweepActions do
  let(:store) { instance_double(Workspace::WorkflowRunStore) }
  let(:panes) { instance_double(Workspace::WorkflowPanes, pane_of: "%7", review_pane_of: "%9") }
  let(:status) { instance_double(Workspace::WorkflowStatus, limit_needs: []) }
  let(:stored) { Workspace::WorkflowRun.from_h("id" => "wr_1", "workspace" => "api.worktree-x", "state" => "running", "current" => "plan", "steps" => {"plan" => {"state" => "running"}}) }

  subject(:actions) { described_class.new(store: store, panes: panes, status: status) }

  before { allow(store).to receive(:run).and_return(stored) }

  def row(reason, **rest)
    {"workspace" => "api.worktree-x", "outcome" => "nothing", "reason" => reason, "message" => "m", "run_id" => "wr_1", "step" => "plan", "attempt" => 1, "cause" => nil, "action" => nil}.merge(rest)
  end

  def call(rows, run: nil, name: nil)
    actions.call(rows, run: run, name: name)
  end

  it "is an empty array when nothing needs a person" do
    expect(call([])).to eq([])
    expect(call([row("healthy"), row("backoff"), row("already_recorded"), row("daemon_owns")])).to eq([])
  end

  it "gives no action for an owed line the pass settled, or one whose pane is not idle yet" do
    settled = [row("owed_line", "outcome" => "settled", "cause" => "owed_line"), row("owed_refusal", "outcome" => "settled", "cause" => "owed_line")]

    expect(call(settled + [row("pane_busy", "cause" => "owed_line")])).to eq([])
  end

  it "resumes a held run" do
    expect(call([row("held")])).to eq([{"action" => "workflow resume", "args" => ["wr_1"], "needs" => [], "why" => "held"}])
  end

  it "unpauses a paused run" do
    expect(call([row("paused")])).to eq([{"action" => "workflow unpause", "args" => ["wr_1"], "needs" => [], "why" => "paused"}])
  end

  it "gives no action for a held or recorded row without a run id" do
    expect(call([row("held", "run_id" => nil), row(nil, "outcome" => "recorded", "run_id" => nil, "cause" => "pane_gone")])).to eq([])
  end

  it "resumes a run whose budget is spent with the needs workflow status gives" do
    need = Workspace::NextAction.need("extra_tokens", "--extra-tokens", "min" => 10, "suggested" => 20)
    allow(status).to receive(:limit_needs).with(stored).and_return([need])

    expect(call([row("budget_spent")])).to eq([{"action" => "workflow resume", "args" => ["wr_1"], "needs" => [need], "why" => "budget_spent"}])
  end

  it "resumes a timed out run with the limit needs, and a blocked retry with a pane need and a cancel" do
    time = Workspace::NextAction.need("extra_time", "--extra-time", "min" => 60, "suggested" => 120)
    allow(status).to receive(:limit_needs).and_return([time])

    expect(call([row("run_timed_out")]).first["needs"]).to eq([time])
    blocked = call([row("retry_blocked")])
    expect(blocked.map { |each| each["action"] }).to eq(["workflow resume", "workflow cancel"])
    expect(blocked.first["needs"]).to eq([{"name" => "pane", "flag" => "--pane"}, time])
  end

  it "launches a stopped workspace by its name" do
    expect(call([row("workspace_stopped", "cause" => "daemon_down")])).to eq([{"action" => "launch", "args" => ["api.worktree-x"], "needs" => [], "why" => "workspace_stopped"}])
  end

  it "gives no launch for a row without a workspace" do
    expect(call([row("workspace_stopped", "workspace" => nil)])).to eq([])
  end

  it "focuses the pane a prompt waits on, and the review pane while reviewing" do
    expect(call([row("prompt")])).to eq([{"action" => "focus", "args" => ["api.worktree-x", "--pane", "%7"], "needs" => [], "why" => "prompt"}])
    expect(call([row("waiting_permission")]).first).to include("action" => "focus", "why" => "waiting_permission")
    reviewing = Workspace::WorkflowRun.from_h("id" => "wr_1", "workspace" => "api.worktree-x", "state" => "running", "current" => "plan", "steps" => {"plan" => {"state" => "reviewing"}})
    allow(store).to receive(:run).and_return(reviewing)

    expect(call([row("prompt")]).first["args"]).to eq(["api.worktree-x", "--pane", "%9"])
  end

  it "resumes or cancels a recorded stall, with its cause as why" do
    expect(call([row(nil, "outcome" => "recorded", "cause" => "pane_gone")])).to eq([
      {"action" => "workflow resume", "args" => ["wr_1"], "needs" => [], "why" => "pane_gone"},
      {"action" => "workflow cancel", "args" => ["wr_1"], "needs" => [], "why" => "pane_gone"}
    ])
  end

  describe "a step whose pane has a hung turn" do
    let(:three) do
      [{"action" => "focus", "args" => ["api.worktree-x", "--pane", "%5"], "needs" => [], "why" => "turn_stuck"},
        {"action" => "workflow resume", "args" => ["wr_1"], "needs" => [], "why" => "turn_stuck"},
        {"action" => "workflow cancel", "args" => ["wr_1"], "needs" => [], "why" => "turn_stuck"}]
    end
    let(:running) { {"id" => "wr_1", "workspace" => "api.worktree-x", "state" => "running", "current" => "plan", "pane" => "%5", "steps" => {"plan" => {"state" => "running"}}} }

    it "focuses the pane first, then resumes or cancels, when it is recorded and on a later pass" do
      allow(store).to receive(:run).and_return(Workspace::WorkflowRun.from_h(running))

      expect(call([row(nil, "outcome" => "recorded", "cause" => "turn_stuck", "action" => "record")])).to eq(three)
      expect(call([row("already_recorded", "cause" => "turn_stuck")])).to eq(three)
    end

    it "gives the same for a pane the daemon was asked to press and did not, and none once it pressed" do
      allow(store).to receive(:run).and_return(Workspace::WorkflowRun.from_h(running))

      %w[no_interrupt_key interrupt_refused interrupt_unconfirmed refused].each do |reason|
        expect(call([row(reason, "cause" => "turn_stuck")])).to eq(three)
      end
      expect(call([row(nil, "outcome" => "interrupted", "cause" => "turn_stuck", "action" => "interrupt")])).to eq([])
      expect(call([row("no_interrupt_key", "cause" => "timed_out"), row("refused", "cause" => "timed_out")])).to eq([])
    end

    it "focuses the pane an undelivered line could not be typed into" do
      undelivered = running.merge("state" => "waiting", "pane" => "%7", "steps" => {"plan" => {"state" => "waiting"}},
        "reason" => {"code" => "waiting_you", "details" => {"kind" => "dispatch", "error" => "clear_not_confirmed", "pane" => "%5"}})
      allow(store).to receive(:run).and_return(Workspace::WorkflowRun.from_h(undelivered))

      expect(call([row(nil, "outcome" => "recorded", "cause" => "turn_stuck")])).to eq(three)
    end

    it "offers no resume while a live park waits on the pane, and the three again past the park's limit" do
      parked = ->(expires) { Workspace::WorkflowRun.from_h(running.merge("parked" => {"id" => "p1", "from" => "plan", "pane" => "%5", "requested_at" => "2026-10-04T12:00:00Z", "expires_at" => expires})) }
      rows = [row(nil, "outcome" => "recorded", "cause" => "turn_stuck")]

      allow(store).to receive(:run).and_return(parked.call((Time.now + 3600).utc.iso8601))
      expect(call(rows)).to eq([three.first, three.last])
      allow(store).to receive(:run).and_return(parked.call("2026-10-04T13:00:00Z"))
      expect(call(rows)).to eq(three)
    end

    it "gives no focus for a run that can't be read" do
      allow(store).to receive(:run).and_raise(Workspace::Error.new("gone", code: "unknown_run"))

      expect(call([row(nil, "outcome" => "recorded", "cause" => "turn_stuck")]).map { |each| each["action"] }).to eq(["workflow resume", "workflow cancel"])
    end
  end

  describe "a recorded stall with an automatic restart" do
    it "gives a scheduled restart a wait, not a resume or cancel" do
      result = call([row(nil, "outcome" => "recorded", "cause" => "pane_gone", "action" => "infra_retry_scheduled")])

      expect(result).to eq([{"action" => "workflow status", "args" => ["wr_1"], "needs" => [], "why" => "wait: the step restarts on its own (pane closed); no action needed"}])
    end

    it "includes the due time when the run's mark has one" do
      run = Workspace::WorkflowRun.from_h("id" => "wr_1", "workspace" => "api.worktree-x", "state" => "running", "current" => "plan",
        "sweep" => {"step" => "plan", "attempt" => 1, "stalled" => {"agent_gone" => "2026-10-04T12:41:00Z"}, "recovered" => {},
                    "infra_retry" => {"cause" => "agent_gone", "n" => 1, "max" => 2, "scheduled_at" => "2026-10-04T12:41:00Z", "due" => "2026-10-04T12:42:00Z"}},
        "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1}]}})
      allow(store).to receive(:run).and_return(run)

      result = call([row(nil, "outcome" => "recorded", "cause" => "agent_gone", "action" => "infra_retry_scheduled")])

      expect(result.first["why"]).to eq("wait: the step restarts on its own (agent exited) at 2026-10-04T12:42:00Z; no action needed")
    end

    it "gives a later pass's already_recorded row for the same stall no action" do
      expect(call([row("already_recorded", "cause" => "pane_gone", "action" => "infra_retry_scheduled")])).to eq([])
    end
  end

  describe "a recorded stall and a step restart" do
    def open_run(stalled, ended_at: nil)
      attempt = {"n" => 1, "ended_at" => ended_at}.compact
      Workspace::WorkflowRun.from_h("id" => "wr_1", "workspace" => "api.worktree-x", "state" => "running", "current" => "plan",
        "sweep" => {"step" => "plan", "attempt" => 1, "stalled" => stalled, "recovered" => {}},
        "steps" => {"plan" => {"state" => "running", "attempts" => [attempt]}})
    end

    %w[pane_gone agent_gone].each do |cause|
      it "offers it for an open #{cause} stall" do
        allow(store).to receive(:run).and_return(open_run({cause => "2026-10-04T12:41:00Z"}))

        expect(call([row(nil, "outcome" => "recorded", "cause" => cause)])).to eq([
          {"action" => "workflow resume", "args" => ["wr_1"], "needs" => [], "why" => cause},
          {"action" => "workflow resume", "args" => ["wr_1", "--restart-step"], "needs" => [], "why" => cause},
          {"action" => "workflow cancel", "args" => ["wr_1"], "needs" => [], "why" => cause}
        ])
      end
    end

    it "gives restarts that ran out resume, resume --restart-step and cancel" do
      allow(store).to receive(:run).and_return(open_run({"pane_gone" => "2026-10-04T12:41:00Z"}))
      result = call([row(nil, "outcome" => "recorded", "cause" => "pane_gone", "action" => "infra_retries_exhausted")])

      expect(result.map { |each| each["args"] }).to eq([["wr_1"], ["wr_1", "--restart-step"], ["wr_1"]])
    end

    it "does not offer it while the attempt's line is still being typed" do
      now = Time.utc(2026, 10, 4, 13, 0, 0)
      run = Workspace::WorkflowRun.from_h("id" => "wr_1", "workspace" => "api.worktree-x", "state" => "running", "current" => "plan",
        "sweep" => {"step" => "plan", "attempt" => 1, "stalled" => {"pane_gone" => "2026-10-04T12:41:00Z"}, "recovered" => {}},
        "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "delivery" => "delivering", "delivering_since" => "2026-10-04T12:59:50Z"}]}})
      allow(store).to receive(:run).and_return(run)
      timed = described_class.new(store: store, panes: panes, status: status, clock: -> { now })

      result = timed.call([row(nil, "outcome" => "recorded", "cause" => "pane_gone")], run: nil, name: nil)

      expect(result.map { |each| each["args"] }).to eq([["wr_1"], ["wr_1"]])
    end

    it "does not offer it when the attempt is closed" do
      allow(store).to receive(:run).and_return(open_run({"pane_gone" => "2026-10-04T12:41:00Z"}, ended_at: "2026-10-04T12:45:00Z"))

      expect(call([row(nil, "outcome" => "recorded", "cause" => "pane_gone")]).map { |each| each["args"] }).to eq([["wr_1"], ["wr_1"]])
    end
  end

  describe "a stop at a dialog nobody answered (cause permission_wait)" do
    def dialog_actions(stored_run, row_fields)
      allow(store).to receive(:run).and_return(Workspace::WorkflowRun.from_h(stored_run))
      call([row(nil, "cause" => "permission_wait", "action" => "fail", **row_fields)])
    end

    it "focuses the pane the failed step's reason names, then offers resume and cancel" do
      failed = {"id" => "wr_1", "workspace" => "api.worktree-x", "state" => "waiting", "current" => "plan",
                "reason" => {"code" => "failed_check", "details" => {"cause" => "permission_wait", "code" => "permission_wait_timeout", "pane" => "%5"}},
                "steps" => {"plan" => {"state" => "failed"}}}

      expect(dialog_actions(failed, "outcome" => "timed_out")).to eq([
        {"action" => "focus", "args" => ["api.worktree-x", "--pane", "%5"], "needs" => [], "why" => "permission_wait"},
        {"action" => "workflow resume", "args" => ["wr_1"], "needs" => [], "why" => "permission_wait"},
        {"action" => "workflow cancel", "args" => ["wr_1"], "needs" => [], "why" => "permission_wait"}
      ])
    end

    it "focuses a stopped round's review pane" do
      stopped = {"id" => "wr_1", "workspace" => "api.worktree-x", "state" => "waiting", "current" => "plan",
                 "reason" => {"code" => "review_incomplete", "details" => {"step" => "plan"}},
                 "steps" => {"plan" => {"state" => "reviewing", "review" => {"round" => 1, "pane" => "%9"}}}}

      found = dialog_actions(stopped, "outcome" => "stopped", "action" => "evaluate")

      expect(found.map { |each| [each["action"], each["args"]] }).to eq([["focus", ["api.worktree-x", "--pane", "%9"]], ["workflow resume", ["wr_1"]], ["workflow cancel", ["wr_1"]]])
    end

    it "offers resume and cancel with no focus when the pane can't be read, and nothing for a round decided on its verdicts" do
      allow(store).to receive(:run).and_raise(Workspace::Error.new("gone", code: "unknown_run"))

      expect(call([row(nil, "outcome" => "timed_out", "cause" => "permission_wait")]).map { |each| each["action"] }).to eq(["workflow resume", "workflow cancel"])
      expect(call([row(nil, "outcome" => "evaluated", "cause" => "permission_wait")])).to eq([])
    end
  end

  it "suggests the real sweep once after a dry run, saying how many changes it would make" do
    dry = row(nil, "outcome" => "dry_run", "action" => "record")

    expect(call([dry, dry], name: "app")).to eq([{"action" => "workflow sweep", "args" => ["--name", "app"], "needs" => [],
                                                  "why" => "dry run: would make 2 changes; run without --dry-run to apply them"}])
    expect(call([dry], run: "wr_1").first["why"]).to eq("dry run: would make 1 change; run without --dry-run to apply it")
  end

  it "gives none for a refused row, a failed row or a closed orphan review window" do
    orphan = row(nil, "outcome" => "closed", "workspace" => "some-session", "cause" => "orphan_review_window")

    expect(call([row("refused"), row("unreadable_run", "outcome" => "failed", "workspace" => nil, "run_id" => nil), orphan])).to eq([])
  end

  it "gives no action for the row whose run or pane cannot be read, and still the others" do
    allow(store).to receive(:run).with("wr_bad").and_raise(Workspace::Error.new("unreadable"))
    allow(store).to receive(:run).with("wr_2").and_return(stored)

    result = call([row("budget_spent", "run_id" => "wr_bad"), row("prompt", "run_id" => "wr_bad"), row("retry_blocked", "run_id" => "wr_bad"), row("held", "run_id" => "wr_2")])

    expect(result.map { |each| each["args"] }).to eq([["wr_2"]])
    allow(panes).to receive(:pane_of).and_raise(Workspace::Error.new("no pane"))
    expect(call([row("prompt"), row("held")]).map { |each| each["action"] }).to eq(["workflow resume"])
  end
end
