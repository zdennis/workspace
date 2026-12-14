require "spec_helper"

RSpec.describe Workspace::WorkQueueLook do
  let(:now) { Time.utc(2026, 12, 13, 13, 0, 0) }
  let(:item) { {"id" => "i1", "state" => "active", "reason" => nil, "result" => {"run_id" => "wr_1"}} }
  let(:queue) { instance_double(Workspace::WorkQueueStore, snapshot: {"items" => [{"id" => "i0", "state" => "queued"}, item]}) }
  let(:stored) { run_hash }
  let(:shown) { status_row }
  let(:run_store) { instance_double(Workspace::WorkflowRunStore) }
  let(:status) { instance_double(Workspace::WorkflowStatus) }
  let(:daemon) { [true] }
  let(:stall) { [600] }
  let(:downtime) { instance_double(Workspace::WorkflowDowntime, spans: []) }
  let(:engine) { instance_double(Workspace::WorkflowEngine, fail_run: nil) }
  let(:branch_check) { instance_double(Workspace::WorkQueueBranchCheck) }
  let(:margin) { described_class::SWEEP_MARGIN }
  let(:cancel) { {"action" => "workflow cancel", "args" => ["wr_1"], "needs" => []} }

  subject(:look) do
    described_class.new(run_store: run_store, status: status, needs_me: Workspace::WorkflowNeedsMe.new(clock: -> { now }),
      engine: engine, branch_check: branch_check,
      daemon_running: ->(workspace) { workspace == "app" && daemon.first }, default_stall: -> { stall.first }, downtime: downtime, clock: -> { now })
  end

  before do
    allow(run_store).to receive(:run).with("wr_1") { Workspace::WorkflowRun.from_h(stored) }
    allow(status).to receive(:run).with("wr_1", asks: false) { {"runs" => [shown], "warnings" => []} }
  end

  def ago(seconds) = (now - seconds).iso8601

  def step_hash(state = "running", attempt: {}, **slots)
    {"state" => state, "attempts" => [{"n" => 1, "started_at" => ago(7200)}.merge(attempt)]}.merge(slots.transform_keys(&:to_s))
  end

  def run_hash(step: step_hash, definition: {}, **fields)
    {"id" => "wr_1", "workspace" => "app", "state" => "running", "current" => "build", "definition" => {"steps" => [{"id" => "build"}]}.merge(definition),
     "steps" => {"build" => step}}.merge(fields.transform_keys(&:to_s))
  end

  def status_row(current: {}, steps: [{"id" => "build"}], step: "build")
    {"id" => "wr_1", "workflow" => "rpiv", "workspace" => "app", "state" => "running",
     "current" => {"step" => step, "attempt" => 1, "state" => "running", "reason" => nil, "flags" => []}.merge(current), "steps" => steps}
  end

  def reason(code, since: ago(3600), **details)
    {"code" => code, "since" => since, "details" => details.transform_keys(&:to_s), "actions" => [cancel]}
  end

  def stuck(code, since, cause: nil) = {"code" => code, "cause" => cause, "since" => since, "actions" => [cancel]}

  def marks(**fields) = {"step" => "build", "attempt" => 1, "stalled" => {}, "recovered" => {}}.merge(fields.transform_keys(&:to_s))

  def see(stored: nil, shown: nil)
    allow(run_store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h(stored)) if stored
    allow(status).to receive(:run).with("wr_1", asks: false).and_return({"runs" => [shown], "warnings" => []}) if shown
    look.call(queue).decision
  end

  def going = have_attributes(outcome: :going, hold?: false, reason: nil, pause: false, detail: nil, next_actions: [])

  def unknown = have_attributes(outcome: :unknown, hold?: false, reason: nil, pause: false, detail: nil, next_actions: [])

  def stopped(reason) = have_attributes(outcome: :hold, hold?: true, reason: reason, pause: true, detail: nil, next_actions: [cancel])

  def gated(detail = nil) = have_attributes(outcome: :hold, reason: "gate", pause: false, detail: detail)

  describe "what it saw" do
    it "names the item, its run and a fingerprint, and reads the status with no open question" do
      item.merge!("state" => "held", "reason" => "stalled")

      expect(look.call(queue)).to have_attributes(item_id: "i1", item_state: "held", item_reason: "stalled", run_id: "wr_1",
        fingerprint: described_class.fingerprint(Workspace::WorkflowRun.from_h(stored)), decision: going)
      expect(status).to have_received(:run).with("wr_1", asks: false).once
    end

    it "is nil with no current item, an item with no run, or a run that can't be read" do
      expect(look.call(instance_double(Workspace::WorkQueueStore, snapshot: {"items" => [{"id" => "i0", "state" => "queued"}]}))).to be_nil

      allow(run_store).to receive(:run).and_raise(Workspace::Error.new("gone", code: "unknown_run"))
      expect(look.call(queue)).to be_nil

      item["result"] = nil
      expect(look.call(queue)).to be_nil
    end

    describe ".fingerprint" do
      def print(hash) = described_class.fingerprint(Workspace::WorkflowRun.from_h(hash))

      it "changes with the pause, the reason, the attempt and a sibling's gate, and with nothing else" do
        base = group_run
        expect(print(base)).to eq(print(base.merge("loops" => {"a" => 1})))
        others = [base.merge("paused" => {"since" => ago(5), "by" => "zach"}),
          group_run(lint: step_hash(reason: {"code" => "turn_ended_incomplete"})),
          group_run(lint: step_hash(attempt: {"n" => 2})),
          group_run(spec: step_hash("passed", gate: {"state" => "waiting"})),
          group_run(spec: step_hash("passed", gate: {"state" => "approved"}))]
        expect([base, *others].map { |each| print(each) }.uniq.size).to eq(6)
      end
    end
  end

  describe "what it could not see" do
    it "is unknown when the status can't be read" do
      [Workspace::Error.new("no"), Errno::ENOENT.new("tmux")].each do |error|
        allow(status).to receive(:run).and_raise(error)
        expect(look.call(queue).decision).to unknown
      end
    end

    it "is unknown when the status has no row, or one with no current step" do
      allow(status).to receive(:run).and_return({"runs" => [], "warnings" => []})
      expect(look.call(queue).decision).to unknown
      expect(see(shown: status_row.except("current"))).to unknown
    end

    it "is unknown when the run ended or moved to another step between the two reads" do
      expect(see(shown: status_row.merge("state" => "completed"))).to unknown
      expect(see(shown: status_row(step: "ship"))).to unknown
    end

    it "is unknown for a finished run and a parked resume, which the pass reads from the run" do
      expect(see(stored: run_hash(state: "failed"))).to unknown
      expect(see(stored: run_hash(parked: {"expires_at" => (now + 60).iso8601}), shown: status_row(current: {"reason" => reason("waiting_you", kind: "prompt")}))).to unknown
    end

    it "judges a parked resume past its time" do
      expect(see(stored: run_hash(parked: {"expires_at" => ago(60)}), shown: status_row(current: {"reason" => reason("waiting_you", kind: "dispatch")}))).to stopped("waiting_you")
    end

    context "when a pane was not read" do
      let(:unread) { {"pane_unread" => true} }
      let(:stop) { {"reason" => reason("failed_check")} }
      let(:gate) { {"reason" => reason("waiting_you", kind: "gate")} }

      it "is unknown with no row, for an active and a held item" do
        expect(see(shown: status_row(current: unread))).to unknown
        item["state"] = "held"
        expect(see(shown: status_row(current: unread))).to unknown
      end

      it "still holds an active item for a stop, and is unknown for a held one" do
        expect(see(shown: status_row(current: unread.merge(stop)))).to stopped("failed_check")
        item["state"] = "held"
        expect(see(shown: status_row(current: unread.merge(stop)))).to unknown
      end

      it "is unknown for an incomplete turn, which the agent may have gone on from, unless a sibling is stopped too" do
        incomplete = unread.merge("reason" => reason("turn_ended_incomplete"))

        expect(see(shown: status_row(current: incomplete))).to unknown
        expect(see(stored: group_run, shown: group_row(lint: incomplete, spec: stop))).to stopped("failed_check")
      end

      it "is unknown for a gate" do
        expect(see(shown: status_row(current: unread.merge(gate)))).to unknown
      end

      it "is unknown when the pane is a sibling's" do
        expect(see(stored: group_run, shown: group_row(spec: unread))).to unknown
        expect(see(stored: group_run, shown: group_row(lint: gate, spec: unread))).to unknown
      end
    end
  end

  it "holds a paused run without pausing the queue, whatever it holds back" do
    paused = status_row(current: {"reason" => reason("paused", held: {"code" => "failed_check"})})

    expect(see(shown: paused)).to have_attributes(outcome: :hold, reason: "paused", pause: false, next_actions: [cancel])
  end

  it "is going for a lock wait of any length" do
    expect(see(shown: status_row(current: {"reason" => reason("waiting_lock", since: ago(60))}))).to going
    expect(see(shown: status_row(current: {"reason" => reason("waiting_lock", since: ago(86_400))}))).to going
  end

  it "is going for a retry that waits out its backoff, and for a hold for background tasks" do
    expect(see(shown: status_row(current: {"reason" => reason("retry_backoff")}))).to going
    expect(see(shown: status_row(current: {"reason" => reason("turn_ended_background")}))).to going
  end

  describe "an automatic restart" do
    def restart(cause: "agent_gone", held: nil, **mark)
      mark = {"cause" => cause, "n" => 1, "max" => 2}.merge(mark.transform_keys(&:to_s))
      stored = run_hash(sweep: marks(stalled: {cause => ago(7000)}, infra_retry: mark))
      state = Workspace::WorkflowTransitions.infra_retry(stored, now)[:state]
      infra = {"infra_retry" => {"state" => Workspace::WorkflowStatus::INFRA_RETRY_STATES.fetch(state)}}
      shows = (cause == "agent_gone") ? {"stuck" => stuck("stalled", ago(7000), cause: cause)} : {"reason" => reason("pane_gone", **{held: held}.compact)}
      see(stored: stored, shown: status_row(current: infra.merge(shows)))
    end

    %w[agent_gone pane_gone].each do |cause|
      held_as = (cause == "agent_gone") ? "stalled" : "pane_gone"

      it "is going while a restart over #{cause} waits, is claimed, or is overdue by less than the margin" do
        expect(restart(cause: cause, due: (now + 60).iso8601)).to going
        expect(restart(cause: cause, due: ago(60), claimed_at: ago(10))).to going
        expect(restart(cause: cause, due: ago(margin - 1))).to going
        expect(restart(cause: cause, due: ago(margin - 1), claimed_at: ago(300))).to going
      end

      it "holds once a restart over #{cause} is overdue by the margin, has no time to go by, or was given up" do
        expect(restart(cause: cause, due: ago(margin))).to stopped(held_as)
        expect(restart(cause: cause, due: ago(margin), claimed_at: ago(300))).to stopped(held_as)
        expect(restart(cause: cause, due: "soon")).to stopped(held_as)
        expect(restart(cause: cause, due: ago(60), given_up: {"reason" => "attempts_spent"})).to stopped(held_as)
      end
    end

    it "is going over a stop the gone pane covers" do
      expect(restart(cause: "pane_gone", due: (now + 60).iso8601, held: {"code" => "waiting_agent_input"})).to going
    end

    it "holds a stall with restarts off, and a failed turn" do
      %w[agent_gone turn_failed].each do |cause|
        expect(see(stored: run_hash(sweep: marks(stalled: {cause => ago(60)})), shown: status_row(current: {"stuck" => stuck("stalled", ago(60), cause: cause), "infra_retry" => nil}))).to stopped("stalled")
      end
    end

    it "reads a sibling's restart from the sibling, not the cursor's step" do
      mark = {"cause" => "agent_gone", "n" => 1, "max" => 2, "due" => ago(margin)}
      sweep = marks(step: "spec", stalled: {"agent_gone" => ago(7000)}, infra_retry: mark)
      entry = {"stuck" => stuck("stalled", ago(7000), cause: "agent_gone"), "infra_retry" => {"state" => "scheduled"}}

      expect(see(stored: group_run(spec: step_hash(sweep: sweep)), shown: group_row(spec: entry))).to stopped("stalled")
      mark["due"] = ago(margin - 1)
      expect(see(stored: group_run(spec: step_hash(sweep: sweep)), shown: group_row(spec: entry))).to going
    end
  end

  describe "a gone pane" do
    let(:gone) { status_row(current: {"reason" => reason("pane_gone", since: ago(60))}) }

    it "is going until the sweep has looked, only while the daemon runs" do
      expect(see(shown: gone)).to going
      daemon[0] = false
      expect(see(shown: gone)).to stopped("pane_gone")
    end

    it "holds once it is recorded with no restart, and when the pane went again after it came back" do
      expect(see(stored: run_hash(sweep: marks(stalled: {"pane_gone" => ago(60)})), shown: gone)).to stopped("pane_gone")
      expect(see(stored: run_hash(sweep: marks(stalled: {"pane_gone" => ago(600)}, recovered: {"pane_gone" => ago(300)})), shown: gone)).to stopped("pane_gone")
    end

    it "is going when only an earlier attempt or another cause is recorded" do
      expect(see(stored: run_hash(sweep: marks(attempt: 0, stalled: {"pane_gone" => ago(600)})), shown: gone)).to going
      expect(see(stored: run_hash(sweep: marks(stalled: {"agent_gone" => ago(600)})), shown: gone)).to going
    end

    it "reads a sibling's record from the sibling" do
      lost = {"reason" => reason("pane_gone", since: ago(60))}
      recorded = step_hash(sweep: marks(step: "spec", stalled: {"pane_gone" => ago(60)}))

      expect(see(stored: group_run, shown: group_row(spec: lost))).to going
      expect(see(stored: group_run(spec: recorded), shown: group_row(spec: lost))).to stopped("pane_gone")
    end

    it "holds when the step is not running, which the sweep does not look at" do
      expect(see(stored: run_hash(step: step_hash("waiting")), shown: gone)).to stopped("pane_gone")
    end

    it "holds at once over a stored stop, under that stop's name" do
      covered = status_row(current: {"reason" => reason("pane_gone", since: ago(60), held: {"code" => "waiting_agent_input"})})

      expect(see(shown: covered)).to stopped("waiting_agent_input")
    end
  end

  describe "a stored stop under a wait read from the pane" do
    def covered(code, since, kind) = status_row(current: {"reason" => reason("waiting_you", since: since, kind: kind, held: {"code" => code})})

    Workspace::WorkflowStatus::PANE_KINDS.each do |kind|
      it "gives a #{kind} its 10 seconds over an incomplete turn, then holds under the turn's name" do
        expect(see(shown: covered("turn_ended_incomplete", ago(9), kind))).to going
        expect(see(shown: covered("turn_ended_incomplete", ago(10), kind))).to stopped("turn_ended_incomplete")
      end

      it "holds at once under any other stop's name when a #{kind} covers it" do
        expect(see(shown: covered("waiting_agent_input", ago(1), kind))).to stopped("waiting_agent_input")
      end
    end

    it "holds at once for a gone pane over an incomplete turn" do
      gone = status_row(current: {"reason" => reason("pane_gone", since: ago(1), held: {"code" => "turn_ended_incomplete"})})

      expect(see(shown: gone)).to stopped("turn_ended_incomplete")
    end
  end

  describe "a line to be typed again" do
    let(:shows) { status_row(current: {"reason" => reason("waiting_you", kind: "dispatch", error: "no_daemon")}) }

    def undelivered(ended, stalled: {}, retries: 0)
      run_hash(step: step_hash("waiting", attempt: {"outcome" => "not_delivered", "ended_at" => ended, "redelivery" => retries}), state: "waiting",
        definition: {"redeliver" => 2}, reason: {"code" => "waiting_you", "details" => {"kind" => "dispatch", "error" => "no_daemon"}}, sweep: marks(stalled: stalled))
    end

    it "is going while it waits out its 60 second backoff and until it is overdue by the margin" do
      expect(see(stored: undelivered(ago(10)), shown: shows)).to going
      expect(see(stored: undelivered(ago(60 + margin - 1)), shown: shows)).to going
      expect(see(stored: undelivered(ago(60 + margin)), shown: shows)).to stopped("waiting_you")
    end

    it "holds with the pane recorded as gone, the retries spent, or an end that can't be read" do
      expect(see(stored: undelivered(ago(10), stalled: {"pane_gone" => ago(5)}), shown: shows)).to stopped("waiting_you")
      expect(see(stored: undelivered(ago(70), stalled: {"pane_gone" => ago(5)}), shown: shows)).to stopped("waiting_you")
      expect(see(stored: undelivered(ago(70), retries: 2), shown: shows)).to stopped("waiting_you")
      expect(see(stored: undelivered("lately"), shown: shows)).to stopped("waiting_you")
    end
  end

  describe "an idle turn" do
    def idle(since, definition: {}) = see(stored: run_hash(definition: definition), shown: status_row(current: {"stuck" => stuck("idle", since)}))

    it "is going inside the stall limit and the margin after it, then holds" do
      expect(idle(ago(60))).to going
      expect(idle(ago(600 + margin - 1))).to going
      expect(idle(ago(600 + margin))).to stopped("idle")
      expect(idle(nil)).to stopped("idle")
    end

    it "takes the definition's stall over the default" do
      expect(idle(ago(1800 + margin - 1), definition: {"stall" => 1800})).to going
      expect(idle(ago(1800 + margin), definition: {"stall" => 1800})).to stopped("idle")
    end

    it "holds after 10 seconds with no limit" do
      stall[0] = nil
      expect(idle(ago(9))).to going
      expect(idle(ago(10))).to stopped("idle")
    end
  end

  describe "a step the sweep interrupted" do
    Workspace::WorkflowTransitions::INTERRUPT_MARK_KEYS.each_key do |cause|
      it "is going inside the margin after #{cause}, then holds" do
        expect(see(shown: status_row(current: {"stuck" => stuck("stalled", ago(margin - 1), cause: cause)}))).to going
        expect(see(shown: status_row(current: {"stuck" => stuck("stalled", ago(margin), cause: cause)}))).to stopped("stalled")
      end
    end

    # `workflows.turn_stuck` is not read here, so the queue waits the margin on a hung step whose sweep presses nothing too.
    it "gives a hung turn the same two sweeps, whatever workflows.turn_stuck says" do
      expect(see(shown: status_row(current: {"stuck" => stuck("stalled", ago(599), cause: "turn_stuck")}))).to going
      expect(see(shown: status_row(current: {"stuck" => stuck("stalled", ago(600), cause: "turn_stuck")}))).to stopped("stalled")
    end

    it "holds with no time to go by, and at once for any other cause" do
      expect(see(shown: status_row(current: {"stuck" => stuck("stalled", nil, cause: "timed_out")}))).to stopped("stalled")
      expect(see(shown: status_row(current: {"stuck" => stuck("stalled", ago(1), cause: "permission_wait")}))).to stopped("stalled")
    end
  end

  describe "time the run could not use" do
    let(:idle) { {"stuck" => stuck("idle", ago(7200))} }
    let(:pressed) { {"stuck" => stuck("stalled", ago(7200), cause: "timed_out")} }
    let(:overdue) { marks(stalled: {"agent_gone" => ago(7200)}, infra_retry: {"cause" => "agent_gone", "n" => 1, "max" => 2, "due" => ago(7200)}) }
    let(:restarting) { {"stuck" => stuck("stalled", ago(7200), cause: "agent_gone"), "infra_retry" => {"state" => "scheduled"}} }

    def all_three(**fields)
      [see(stored: run_hash(**fields), shown: status_row(current: idle)), see(stored: run_hash(**fields), shown: status_row(current: pressed)),
        see(stored: run_hash(**fields, sweep: overdue), shown: status_row(current: restarting))]
    end

    it "holds each of them when none is cut" do
      expect(all_three).to match([stopped("idle"), stopped("stalled"), stopped("stalled")])
    end

    it "cuts the machine's downtime" do
      allow(downtime).to receive(:spans).with(now).and_return([{"since" => ago(7190), "until" => ago(60)}])

      expect(all_three).to all(going)
    end

    it "cuts a person's pause" do
      paused = {"reasons" => [{"code" => "paused", "since" => ago(7190), "until" => ago(60)}]}

      expect(all_three(step: step_hash(attempt: paused))).to all(going)
    end

    it "cuts a pause kept on the cursor's step from a sibling's clock" do
      paused = {"reasons" => [{"code" => "paused", "since" => ago(7190), "until" => ago(60)}]}

      expect(see(stored: group_run(lint: step_hash(attempt: paused)), shown: group_row(spec: idle))).to going
      expect(see(stored: group_run(spec: step_hash(attempt: paused)), shown: group_row(lint: idle))).to going
      expect(see(stored: group_run, shown: group_row(spec: idle))).to stopped("idle")
    end

    it "reads the clock as it is when no downtime is kept" do
      bare = described_class.new(run_store: run_store, status: status, needs_me: Workspace::WorkflowNeedsMe.new(clock: -> { now }),
        engine: engine, branch_check: branch_check,
        daemon_running: ->(_) { true }, default_stall: -> { 600 }, downtime: nil, clock: -> { now })
      allow(status).to receive(:run).and_return({"runs" => [status_row(current: idle)]})

      expect(bare.call(queue).decision).to stopped("idle")
    end
  end

  describe "a gate" do
    let(:gate) { {"reason" => reason("waiting_you", kind: "gate").merge("actions" => [approve])} }
    let(:approve) { {"action" => "workflow approve", "args" => ["wr_1", "--step", "spec", "--attempt", "1"], "needs" => []} }
    let(:stop) { {"reason" => reason("turn_ended_incomplete", since: ago(30))} }

    it "holds without pausing the queue, and names no step for the cursor's own" do
      expect(see(shown: status_row(current: gate))).to gated
    end

    it "names a sibling's step while the cursor's still works" do
      decision = see(stored: group_run, shown: group_row(spec: gate))

      expect(decision).to gated({"step" => "spec"})
      expect(decision.next_actions).to eq([approve])
    end

    it "gives way to another sibling's stop, whichever the cursor is on and however much longer the gate has waited" do
      expect(see(stored: group_run, shown: group_row(lint: gate, spec: stop))).to stopped("turn_ended_incomplete")
      expect(see(stored: group_run, shown: group_row(lint: stop, spec: gate))).to stopped("turn_ended_incomplete")
    end

    it "wins over a sibling that is going" do
      waits = {"reason" => reason("waiting_lock", since: ago(86_400))}

      expect(see(stored: group_run, shown: group_row(lint: waits, spec: gate))).to gated({"step" => "spec"})
    end
  end

  it "names the stop that has waited longest when two siblings are stopped" do
    newer = {"reason" => reason("failed_check", since: ago(30))}
    older = {"reason" => reason("waiting_agent_input", since: ago(300))}

    expect(see(stored: group_run, shown: group_row(lint: newer, spec: older))).to stopped("waiting_agent_input")
  end

  describe "anything else" do
    Workspace::WorkflowStatus::PANE_KINDS.each do |kind|
      it "holds a #{kind} once it is 10 seconds old, or has no time to go by" do
        expect(see(shown: status_row(current: {"reason" => reason("waiting_you", since: ago(9), kind: kind)}))).to going
        expect(see(shown: status_row(current: {"reason" => reason("waiting_you", since: ago(10), kind: kind)}))).to stopped("waiting_you")
        expect(see(shown: status_row(current: {"reason" => reason("waiting_you", since: nil, kind: kind)}))).to stopped("waiting_you")
      end
    end

    it "holds a stored stop at once, under its own code" do
      (%w[failed_check budget_spent run_timed_out waiting_agent_input turn_ended_incomplete a_code_added_later] + Workspace::WorkflowTransitions::REVIEW_STOPS).each do |code|
        expect(see(shown: status_row(current: {"reason" => reason(code, since: ago(0))}))).to stopped(code)
      end
      expect(see(shown: status_row(current: {"reason" => reason("waiting_you", since: ago(0), kind: "dispatch")}))).to stopped("waiting_you")
    end

    it "is going with no row" do
      expect(see).to going
    end
  end

  describe "a run that gave up under --on-fail continue" do
    let(:since) { ago(30) }
    let(:failed) { {"code" => "failed_check", "since" => since, "details" => {"cause" => "check", "code" => "check_failed", "exit_code" => 1}} }
    let(:stored) { run_hash(step: step_hash("failed", attempt: {"n" => 3, "ended_at" => since}), state: "waiting", reason: failed) }
    let(:shown) { status_row(current: {"reason" => reason("failed_check", since: since)}) }
    let(:dirty) { {"problem" => "dirty", "paths" => ["a.rb"]} }
    let(:snapshots) { [queue_of(item)] }

    before do
      item.merge!("on_fail" => "continue", "start_branch" => "feature/x")
      # The first read of the queue, then the next; the last one is given again.
      allow(queue).to receive(:snapshot) { (snapshots.size > 1) ? snapshots.shift : snapshots.first }
      checkout(true)
    end

    def queue_of(*items, paused: nil) = {"paused" => paused && {"reason" => paused, "at" => ago(5)}, "items" => items}

    def checkout(safe, detail = {})
      allow(branch_check).to receive(:call).and_return(Workspace::WorkQueueBranchCheck::Result.new(safe: safe, detail: detail))
    end

    def decision = look.call(queue).decision

    def in_the_way(detail)
      have_attributes(outcome: :hold, reason: "failed_work_on_branch", pause: true, detail: detail,
        next_actions: [{"action" => "workflow status", "args" => ["wr_1"], "needs" => []}])
    end

    def not_ended = expect(engine).not_to(have_received(:fail_run))

    it "ends the run as it was read, once the checkout is found as the item left it, and leaves the rest to the pass" do
      expect(decision).to unknown

      expect(branch_check).to have_received(:call).with(have_attributes(id: "wr_1"), branch: "feature/x").once
      expect(engine).to have_received(:fail_run).with("wr_1", step: "build", attempt: 3, since: since, actor: "daemon").once
      expect(status).not_to have_received(:run)
    end

    it "ends the run of an item held for another reason, and of a queue that is off or paused for another reason" do
      snapshots.replace([queue_of(item.merge("state" => "held", "reason" => "turn_ended_incomplete"), paused: "turn_ended_incomplete")])
      expect(decision).to unknown
      expect(engine).to have_received(:fail_run).once
    end

    it "holds for what is in the way, and does not end the run" do
      checkout(false, dirty)

      expect(decision).to in_the_way(dirty)
      not_ended
    end

    it "holds as unreadable when git can't be run" do
      allow(branch_check).to receive(:call).and_raise(Errno::ENOENT.new("git"))

      expect(decision).to in_the_way({"problem" => "unreadable"})
      not_ended
    end

    it "asks neither git nor the engine under --on-fail stop, or with no on_fail" do
      ["stop", nil].each do |mode|
        item["on_fail"] = mode
        expect(decision).to stopped("failed_check")
      end
      expect(branch_check).not_to have_received(:call)
      not_ended
    end

    it "asks neither for a run that has not given up, which keeps its own name" do
      [failed.merge("details" => {"cause" => "guard"}), failed.merge("details" => {"cause" => "timeout"}), failed.merge("code" => "budget_spent"),
        failed.merge("code" => "run_timed_out")].each do |stop|
        expect(see(stored: stored.merge("reason" => stop), shown: status_row(current: {"reason" => reason(stop["code"])}))).to stopped(stop["code"])
      end
      expect(branch_check).not_to have_received(:call)
      not_ended
    end

    describe "of a worktree item" do
      before { item["worktree"] = true }

      it "ends the run without asking about the checkout" do
        expect(decision).to unknown

        expect(branch_check).not_to have_received(:call)
        expect(engine).to have_received(:fail_run).with("wr_1", step: "build", attempt: 3, since: since, actor: "daemon").once
      end

      it "still holds while the queue is paused over its leftover work" do
        snapshots.replace([queue_of(item.merge("state" => "held", "reason" => "failed_work_on_branch"), paused: "failed_work_on_branch")])

        expect(decision).to in_the_way({"problem" => "cleared"})
        expect(branch_check).not_to have_received(:call)
        not_ended
      end

      it "still holds and pauses for a question, a spent budget, spent review rounds and a timeout" do
        %w[waiting_agent_input budget_spent run_timed_out].push(*Workspace::WorkflowTransitions::REVIEW_STOPS).each do |code|
          expect(see(stored: run_hash, shown: status_row(current: {"reason" => reason(code, since: ago(0))}))).to stopped(code)
        end
        expect(branch_check).not_to have_received(:call)
        not_ended
      end

      it "does not end the run of an item skipped meanwhile" do
        snapshots.replace([queue_of(item), queue_of])

        expect(decision).to unknown
        not_ended
      end

      it "asks the check of an item without worktree" do
        item["worktree"] = nil

        expect(decision).to unknown
        expect(branch_check).to have_received(:call).once
      end
    end

    it "does not end the run of an item skipped, cancelled or changed while git was read" do
      [queue_of, queue_of({"id" => "i2", "state" => "queued"}), queue_of(item.merge("state" => "held", "reason" => "paused"))].each do |later|
        snapshots.replace([queue_of(item), later])
        expect(decision).to unknown
      end
      not_ended
    end

    it "is unknown when the engine finds the run resumed meanwhile, or can't end it" do
      expect(decision).to unknown

      allow(engine).to receive(:fail_run).and_raise(Workspace::Error.new("busy"))
      expect(decision).to unknown
    end

    describe "already held for what was in the way" do
      let(:held) { item.merge("state" => "held", "reason" => "failed_work_on_branch", "detail" => dirty) }

      it "keeps the run while the queue is paused, and says the checkout is clear" do
        snapshots.replace([queue_of(held, paused: "failed_work_on_branch")])
        expect(decision).to in_the_way({"problem" => "cleared"})

        snapshots.replace([queue_of(held, paused: "cancelled")])
        expect(decision).to in_the_way({"problem" => "cleared"})
        not_ended
      end

      it "keeps the run while the queue is paused over it, though a pause of the run renamed the hold" do
        snapshots.replace([queue_of(held.merge("reason" => "paused"), paused: "failed_work_on_branch")])

        expect(decision).to in_the_way({"problem" => "cleared"})
        not_ended
      end

      %w[paused parked].each do |renamed|
        it "keeps the run when a #{renamed} hold hid what was in the way and the queue is paused for an earlier stop" do
          snapshots.replace([queue_of(held.merge("reason" => renamed), paused: "waiting_you")])

          expect(decision).to in_the_way({"problem" => "cleared"})
          not_ended
        end

        it "ends the run after a #{renamed} hold once the queue is not paused" do
          snapshots.replace([queue_of(held.merge("reason" => renamed))])

          expect(decision).to unknown
          expect(engine).to have_received(:fail_run).once
        end
      end

      it "brings what is in the way up to date" do
        snapshots.replace([queue_of(held, paused: "failed_work_on_branch")])
        checkout(false, {"problem" => "switched"})

        expect(decision).to in_the_way({"problem" => "switched"})
      end

      it "ends the run once the queue is resumed and the checkout is clear" do
        snapshots.replace([queue_of(held)])

        expect(decision).to unknown
        expect(engine).to have_received(:fail_run).once
      end

      it "keeps the run when the queue pauses between the two reads" do
        snapshots.replace([queue_of(held), queue_of(held, paused: "failed_work_on_branch")])

        expect(decision).to unknown
        not_ended
      end

      it "goes by the other rules once the run no longer stands as given up" do
        snapshots.replace([queue_of(held, paused: "failed_work_on_branch")])

        expect(see(stored: run_hash, shown: status_row)).to going
        expect(see(stored: run_hash(state: "waiting"), shown: status_row(current: {"reason" => reason("waiting_agent_input")}))).to stopped("waiting_agent_input")
        not_ended
      end
    end
  end

  def group_run(lint: step_hash, spec: step_hash)
    run_hash(definition: {"steps" => [{"id" => "lint", "group" => "checks"}, {"id" => "spec", "group" => "checks"}]}, current: "lint", steps: {"lint" => lint, "spec" => spec})
  end

  def group_row(lint: {}, spec: {})
    entries = {"lint" => lint, "spec" => spec}.map do |id, fields|
      {"id" => id, "state" => "running", "group" => "checks", "group_state" => "running", "attempt" => 1, "reason" => nil, "flags" => []}.merge(fields)
    end
    status_row(current: lint, steps: entries, step: "lint")
  end
end
