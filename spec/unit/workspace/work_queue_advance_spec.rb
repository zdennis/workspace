require "tmpdir"

RSpec.describe Workspace::WorkQueueAdvance do
  let(:dir) { Dir.mktmpdir }
  let(:now) { Time.utc(2026, 11, 20, 12, 0, 0) }
  let(:clock) { double("clock", now: now) }
  let(:ids) { %w[aaaa1111 bbbb2222 cccc3333].each }
  let(:history) { Workspace::WorkQueueHistory.new(path: File.join(dir, "history.jsonl"), clock: clock) }
  let(:store) { Workspace::WorkQueueStore.new(path: File.join(dir, "work-queue.json"), history: history, clock: clock, id_generator: -> { ids.next }) }
  let(:run_store) { fake_runs.new }
  let(:lock_holder) { double("lock_holder", start_time: "Fri Nov 20 11:00:00 2026", holder_alive?: false) }
  let(:shown) { {} }
  # The status row of a run, for the look and for a park's actions: its gate or stored reason, with +shown+ over it.
  let(:status) do
    double("status").tap do |status|
      allow(status).to receive(:run) do |id, **|
        {"runs" => [{"id" => id, "state" => "waiting", "current" => {"step" => "s1", "attempt" => 1, "reason" => reason_of(run_store.run(id))}.merge(shown), "steps" => [{"id" => "s1"}]}]}
      end
    end
  end
  let(:after_ending) { [] }
  # Ends a waiting run as {WorkflowEngine#fail_run} does, once, then calls what +after_ending+ holds.
  let(:engine) do
    lock = Mutex.new
    double("engine").tap do |engine|
      allow(engine).to receive(:fail_run) do |id, step:, attempt:, **|
        ended = lock.synchronize do
          run = run_store.run(id).to_h
          run["state"] == "waiting" && run_store.add(run.merge("state" => "failed", "reason" => nil, "failure" => {"step" => step, "attempt" => attempt, "cause" => "check"})).to_h
        end
        after_ending.each(&:call)
        ended || nil
      end
    end
  end
  let(:branch_check) { double("branch_check", call: Workspace::WorkQueueBranchCheck::Result.new(safe: true, detail: {})) }
  let(:look) do
    Workspace::WorkQueueLook.new(run_store: run_store, status: status, needs_me: Workspace::WorkflowNeedsMe.new(clock: -> { now }),
      engine: engine, branch_check: branch_check,
      daemon_running: ->(_workspace) { true }, default_stall: -> { 600 }, downtime: nil, clock: -> { now })
  end
  let(:started) { [] }
  let(:starter) do
    lambda do |item, workspace:, checkout:, note:|
      started << {item: item, workspace: workspace, checkout: checkout, note: note}
      run_store.add("id" => "run-#{started.size}", "state" => "running", "workspace" => workspace, "note" => note)
      "run-#{started.size}"
    end
  end
  let(:starters) { {"workflow" => starter, "go" => starter} }
  # An ordinary item that reaches it fails its example.
  let(:worktrees) { instance_double(Workspace::WorkQueueWorktree) }
  let(:checkout) { Workspace::Commands::WorkflowStart::Here.new(workspace: "api-w", path: "/repo/api-w", caller_pane: nil) }
  let(:advance) { described_class.new(store_factory: ->(name) { (name == "api-w") ? store : raise("wrong workspace") }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder, status: status, look: look, clock: clock) }

  after { FileUtils.remove_entry(dir) }

  let(:fake_runs) do
    Class.new do
      def initialize
        @runs = {}
        @finished = []
      end

      def add(hash)
        run = {"current" => "s1", "steps" => {"s1" => {"state" => "running"}}, "definition" => {"steps" => [{"id" => "s1"}]}}.merge(hash)
        run["steps"] = run["steps"].transform_values { |step| {"attempts" => [{"n" => 1}]}.merge(step) }
        @runs[run["id"]] = Workspace::WorkflowRun.from_h(run)
      end

      def archive(id)
        @finished << @runs.delete(id)
      end

      def run(id)
        @runs[id] || @finished.find { |r| r.id == id } || raise(Workspace::Error.new("no run #{id}", code: "unknown_run"))
      end

      def going
        @runs.values.reject { |r| Workspace::WorkflowRunStore::TERMINAL_STATES.include?(r.state) }
      end

      def unarchived = @runs.values

      def finished_since(_time) = @finished

      def delete(id) = @runs.delete(id)
    end
  end

  def reason_of(run)
    return {"code" => "parked", "actions" => [{"action" => "workflow resume", "args" => ["r1"], "needs" => []}]} if Workspace::WorkflowTransitions.parked(run.to_h, now) == :waiting
    if run.current_step.gate_waiting?
      return {"code" => "waiting_you", "details" => {"kind" => "gate"}, "actions" => [{"action" => "workflow approve", "args" => [run.id], "needs" => []}]}
    end
    run.reason && {"details" => {}, "actions" => [{"action" => "workflow status", "args" => [run.id], "needs" => []}]}.merge(run.reason)
  end

  def pass
    advance.call(workspace: "api-w", checkout: checkout)
  end

  # A pass whose look is the block.
  def pass_looking(&block)
    described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder, status: status,
      look: block, clock: clock).call(workspace: "api-w", checkout: checkout)
  end

  def add(kind = "workflow", **options)
    store.add(kind: kind, spec: {"workflow" => "rpiv"}, **options)[1]["id"]
  end

  def enabled_queue(count = 1, **options)
    store.set_enabled(true)
    Array.new(count) { add(**options) }
  end

  def item(id)
    store.snapshot["items"].find { |i| i["id"] == id }
  end

  def actions(row)
    row["next_actions"].map { |a| [a["action"], *a["args"]] }
  end

  def with_run(id, state: "waiting", step: {"state" => "failed"}, **extra)
    run_store.add({"id" => id, "state" => state, "workspace" => "api-w", "steps" => {"s1" => step}}.merge(extra.transform_keys(&:to_s)))
  end

  def started_item(run_state = "running", **run)
    first = enabled_queue(2).first
    pass
    with_run("run-1", state: run_state, **run)
    first
  end

  describe "starting an item" do
    it "claims the first item, starts it outside the lock and records the run" do
      first, second = enabled_queue(2)
      rows = pass
      expect(rows).to eq([{"outcome" => "started", "id" => first, "kind" => "workflow", "reason" => nil, "run_id" => "run-1",
                           "next_actions" => [{"action" => "workflow status", "args" => ["run-1"], "needs" => []}]}])
      call = started.first
      expect(call[:workspace]).to eq("api-w")
      expect(call[:checkout]).to eq(checkout)
      expect(call[:item]["state"]).to eq("starting")
      expect(call[:note]).to eq("Started by work-queue item #{first} (claim #{call[:item]["claim"]})")
      expect(item(first)).to include("state" => "active", "result" => include("run_id" => "run-1"))
      expect(item(first).keys).not_to include("claim", "claimed_at", "claimed_by")
      expect(item(second)["state"]).to eq("queued")
    end

    it "writes the claim fields while the starter runs" do
      first = enabled_queue.first
      seen = nil
      starters["workflow"] = lambda do |_item, **|
        seen = item(first)
        "run-9"
      end
      pass
      expect(seen).to include("state" => "starting", "claimed_at" => "2026-11-20T12:00:00.000Z",
        "claimed_by" => {"pid" => Process.pid, "started" => "Fri Nov 20 11:00:00 2026"})
      expect(seen["claim"]).to match(/\A\h{16}\z/)
    end

    describe "the start branch" do
      let(:branches) { [] }
      let(:branch_of) { ->(path) { branches << [path, item(first_id)&.dig("state")] && "feature" } }
      let(:first_id) { "aaaa1111" }
      let(:advance) do
        described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder,
          status: status, look: look, branch_of: branch_of, clock: clock)
      end

      it "reads the checkout's branch after the claim and before the starter, with the lock free, and records it" do
        enabled_queue
        starters["workflow"] = lambda do |_item, **|
          expect(branches).to eq([["/repo/api-w", "starting"]])
          store.snapshot
          "run-9"
        end
        pass
        expect(item(first_id)).to include("state" => "active", "start_branch" => "feature")
      end

      it "records the branch of a run a failed start still made" do
        enabled_queue
        starters["workflow"] = lambda do |item, **|
          run_store.add("id" => "made", "state" => "running", "workspace" => "api-w", "note" => "Started by work-queue item #{first_id} (claim #{item["claim"]})")
          raise Workspace::Error.new("typing failed", code: "error")
        end
        pass
        expect(item(first_id)).to include("state" => "active", "start_branch" => "feature")
      end

      it "leaves the key out when the branch can't be read" do
        enabled_queue
        branch_of_nil = described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees,
          lock_holder: lock_holder, status: status, look: look, branch_of: ->(_path) {}, clock: clock)
        branch_of_nil.call(workspace: "api-w", checkout: checkout)
        expect(item(first_id).keys).not_to include("start_branch")
      end

      it "gives an adopted item no start branch" do
        enabled_queue(2)
        claim = nil
        store.transaction { |q| claim = q.claim_next(claimed_by: {"pid" => 999_999, "started" => "then"})["claim"] }
        run_store.add("id" => "found", "state" => "running", "workspace" => "api-w", "note" => "Started by work-queue item #{first_id} (claim #{claim})")
        pass
        expect(item(first_id).keys).not_to include("start_branch")
      end
    end

    it "claims with no start time when the process table can't be read" do
      allow(lock_holder).to receive(:start_time).and_raise(Workspace::Error, "ps failed")
      first = enabled_queue.first
      seen = nil
      starters["workflow"] = ->(_item, **) { (seen = item(first)) && "run-9" }
      pass
      expect(seen["claimed_by"]).to eq("pid" => Process.pid, "started" => nil)
    end
  end

  describe "refusing to start" do
    it "refuses a disabled queue, the toggle unset included" do
      add
      expect(pass).to eq([{"outcome" => "unchanged", "id" => nil, "kind" => nil, "reason" => "disabled", "run_id" => nil,
                           "next_actions" => [{"action" => "work-queue enable", "args" => ["--name", "api-w"], "needs" => []}]}])
      store.set_enabled(false)
      expect(pass.first["reason"]).to eq("disabled")
      expect(started).to be_empty
    end

    it "refuses a paused queue" do
      enabled_queue
      store.pause("failed_check")
      row = pass.first
      expect(row).to include("outcome" => "unchanged", "reason" => "paused")
      expect(actions(row)).to eq([["work-queue resume", "--name", "api-w"]])
    end

    it "refuses an empty queue" do
      store.set_enabled(true)
      expect(pass).to eq([{"outcome" => "unchanged", "id" => nil, "kind" => nil, "reason" => "empty", "run_id" => nil, "next_actions" => []}])
    end

    it "refuses while a run is going in the workspace, and not for one in another" do
      first = enabled_queue.first
      with_run("other", state: "running", workspace: "web-w")
      with_run("mine", state: "waiting")
      row = pass.first
      expect(row).to include("outcome" => "unchanged", "reason" => "run_going", "run_id" => "mine")
      expect(actions(row)).to eq([["workflow status", "mine"]])
      expect(item(first)["state"]).to eq("queued")
    end
  end

  describe "reading the current item's run" do
    it "finishes a completed run as succeeded and starts the next in the same pass" do
      first = started_item("completed")
      second = item(store.snapshot["items"].last["id"])["id"]
      rows = pass
      expect(rows.map { |r| [r["outcome"], r["id"], r["run_id"]] }).to eq([["succeeded", first, "run-1"], ["started", second, "run-2"]])
      expect(history.entries.map { |e| [e["id"], e["outcome"]] }).to eq([[first, "succeeded"]])
      expect(store.snapshot["paused"]).to be_nil
    end

    %w[failed cancelled].each do |state|
      it "finishes a #{state} run and pauses" do
        first = started_item(state)
        rows = pass
        expect(rows.first).to include("outcome" => state, "id" => first, "reason" => state)
        expect(actions(rows.first)).to eq([["work-queue resume", "--name", "api-w"]])
        expect(rows.last).to include("outcome" => "unchanged", "reason" => "paused")
        expect(store.snapshot["paused"]["reason"]).to eq(state)
        expect(history.entries.first["outcome"]).to eq(state)
      end

      it "finishes a #{state} run and goes on with on_fail continue" do
        store.set_enabled(true)
        add(on_fail: "continue")
        add
        pass
        with_run("run-1", state: state)
        rows = pass
        expect(rows.map { |r| r["outcome"] }).to eq([state, "started"])
        expect(store.snapshot["paused"]).to be_nil
      end
    end

    it "holds a live park with the run's status actions" do
      first = started_item(parked: {"expires_at" => (now + 60).iso8601})
      row = pass.first
      expect(row).to include("outcome" => "held", "id" => first, "reason" => "parked", "run_id" => "run-1")
      expect(actions(row)).to eq([["workflow resume", "r1"]])
      expect(status).to have_received(:run).with("run-1")
      expect(item(first)).to include("state" => "held", "reason" => "parked")
      expect(store.snapshot["paused"]).to be_nil
    end

    it "reads the park's status actions with the queue's lock released" do
      started_item(parked: {"expires_at" => (now + 60).iso8601})
      free = nil
      allow(status).to receive(:run) do
        File.open("#{store.path}.lock", File::RDWR | File::CREAT) { |f| free = f.flock(File::LOCK_EX | File::LOCK_NB) }
        {"runs" => []}
      end
      pass
      expect(free).to eq(0)
    end

    it "falls back to workflow status when the park's status has no actions" do
      allow(status).to receive(:run).and_return({"runs" => [{"current" => {"reason" => nil}}]})
      started_item(parked: {"expires_at" => (now + 60).iso8601})
      expect(actions(pass.first)).to eq([["workflow status", "run-1"]])
    end

    it "holds a parked run that also carries failed_check as parked, without a pause" do
      started_item(parked: {"expires_at" => (now + 60).iso8601}, reason: {"code" => "failed_check"})
      expect(pass.first["reason"]).to eq("parked")
      expect(store.snapshot["paused"]).to be_nil
    end

    it "reads an expired park by the run's other facts" do
      first = started_item(parked: {"expires_at" => (now - 60).iso8601})
      row = pass.first
      expect(row).to include("outcome" => "active", "id" => first)
      expect(item(first)["state"]).to eq("active")
    end

    it "holds and pauses for an expired park whose status says it ran out of time" do
      first = started_item(parked: {"expires_at" => (now - 60).iso8601})
      shown["reason"] = {"code" => "waiting_you", "details" => {"kind" => "dispatch", "error" => "parked_timeout"}, "actions" => []}
      expect(pass.first).to include("outcome" => "held", "id" => first, "reason" => "waiting_you")
      expect(store.snapshot["paused"]["reason"]).to eq("waiting_you")
    end

    it "holds a run at a gate with a workflow approve next_action" do
      first = started_item(step: {"state" => "passed", "gate" => {"state" => "waiting"}})
      row = pass.first
      expect(row).to include("outcome" => "held", "reason" => "gate", "run_id" => "run-1")
      expect(actions(row)).to eq([["workflow approve", "run-1"]])
      expect(item(first)).to include("state" => "held", "reason" => "gate")
      expect(store.snapshot["paused"]).to be_nil
    end

    %w[failed_check budget_spent run_timed_out].each do |code|
      it "holds a run waiting on #{code} and pauses the queue" do
        first = started_item(reason: {"code" => code})
        row = pass.first
        expect(row).to include("outcome" => "held", "id" => first, "reason" => code)
        expect(actions(row)).to eq([["workflow status", "run-1"], ["work-queue skip", first, "--name", "api-w"]])
        expect(store.snapshot["paused"]["reason"]).to eq(code)
      end
    end

    it "holds a run a person paused without pausing the queue, and keeps one waiting on dispatch active" do
      first = started_item(paused: {"since" => now.iso8601})
      row = pass.first
      expect(row).to include("outcome" => "held", "id" => first, "reason" => "paused", "run_id" => "run-1")
      expect(actions(row)).to eq([["workflow unpause", "run-1"], ["workflow cancel", "run-1"]])
      expect(store.snapshot["paused"]).to be_nil
      with_run("run-1", state: "waiting", reason: {"code" => "waiting_lock"})
      expect(pass.first["outcome"]).to eq("active")
      expect(item(first)["state"]).to eq("active")
    end

    it "asks the look with the queue's lock free" do
      started_item(reason: {"code" => "failed_check"})
      free = nil
      rows = pass_looking do |queue|
        File.open("#{store.path}.lock", File::RDWR | File::CREAT) { |f| free = f.flock(File::LOCK_EX | File::LOCK_NB) }
        look.call(queue)
      end
      expect(rows.first["outcome"]).to eq("held")
      expect(free).to eq(0)
    end

    it "does not pause a resumed queue again for the same stop, and does for another" do
      first = started_item(reason: {"code" => "failed_check"})
      pass
      store.resume
      expect(pass.first).to include("outcome" => "held", "reason" => "failed_check")
      expect(store.snapshot["paused"]).to be_nil

      with_run("run-1", reason: {"code" => "waiting_agent_input"})
      expect(pass.first).to include("outcome" => "held", "reason" => "waiting_agent_input")
      expect(item(first)["reason"]).to eq("waiting_agent_input")
      expect(store.snapshot["paused"]["reason"]).to eq("waiting_agent_input")
    end

    it "drops the look when the run changes before the lock is taken" do
      first = started_item(reason: {"code" => "failed_check"})
      rows = pass_looking do |queue|
        look.call(queue).tap { with_run("run-1", state: "running", step: {"state" => "running", "attempts" => [{"n" => 2}]}) }
      end
      expect(rows.first).to include("outcome" => "active", "id" => first)
      expect(store.snapshot["paused"]).to be_nil
    end

    it "puts a held item back to active once the run moves on" do
      first = started_item(step: {"state" => "passed", "gate" => {"state" => "waiting"}})
      pass
      with_run("run-1", state: "running", step: {"state" => "running"})
      expect(pass.first["outcome"]).to eq("active")
      expect(item(first)).to include("state" => "active", "reason" => nil)
    end

    it "finishes an item whose run has gone as interrupted and pauses" do
      first = started_item
      run_store.delete("run-1")
      row = pass.first
      expect(row).to include("outcome" => "interrupted", "id" => first, "reason" => "unknown_run")
      expect(store.snapshot["paused"]["reason"]).to eq("unknown_run")
    end

    it "finishes a failure-paused item succeeded when its run completes, but starts nothing" do
      first = started_item(reason: {"code" => "failed_check"})
      pass
      with_run("run-1", state: "completed", step: {"state" => "passed"})
      rows = pass
      expect(rows.first).to include("outcome" => "succeeded", "id" => first)
      expect(rows.last).to include("outcome" => "unchanged", "reason" => "paused")
      expect(actions(rows.last)).to eq([["work-queue resume", "--name", "api-w"]])
      expect(started.size).to eq(1)
    end

    it "reconciles a disabled queue's current item" do
      first = started_item("completed")
      store.set_enabled(false)
      rows = pass
      expect(rows.map { |r| [r["outcome"], r["reason"]] }).to eq([["succeeded", nil], ["unchanged", "disabled"]])
      expect(history.entries.map { |e| e["id"] }).to eq([first])
    end
  end

  describe "a starting item left by another pass" do
    def leave_starting
      enabled_queue(2)
      claim = nil
      store.transaction { |q| claim = q.claim_next(claimed_by: {"pid" => 999_999, "started" => "then"})["claim"] }
      claim
    end

    it "changes nothing while its holder is alive" do
      leave_starting
      allow(lock_holder).to receive(:holder_alive?).with(pid: 999_999, started: "then").and_return(true)
      revision = store.snapshot["revision"]
      expect(pass).to eq([{"outcome" => "unchanged", "id" => "aaaa1111", "kind" => "workflow", "reason" => "starting", "run_id" => nil,
                           "next_actions" => [{"action" => "work-queue status", "args" => ["--name", "api-w"], "needs" => [],
                                               "why" => "Item aaaa1111 is being started by another pass; run advance again once its start has landed."}]}])
      expect(store.snapshot).to include("revision" => revision, "paused" => nil)
      expect(started).to be_empty
    end

    it "counts the holder alive when the process table can't be read" do
      leave_starting
      allow(lock_holder).to receive(:holder_alive?).and_raise(Workspace::Error, "ps failed")
      expect(pass.first["reason"]).to eq("starting")
      expect(store.snapshot["paused"]).to be_nil
    end

    it "takes the run a dead holder started as active and reads it in the same pass" do
      claim = leave_starting
      run_store.add("id" => "found", "state" => "waiting", "workspace" => "api-w", "note" => "Started by work-queue item aaaa1111 (claim #{claim})",
        "steps" => {"s1" => {"state" => "passed", "gate" => {"state" => "waiting"}}})
      row = pass.first
      expect(row).to include("outcome" => "held", "id" => "aaaa1111", "reason" => "gate", "run_id" => "found")
      expect(item("aaaa1111")).to include("state" => "held", "result" => include("run_id" => "found"))
      expect(started).to be_empty
    end

    it "finds the dead holder's run among the finished ones" do
      claim = leave_starting
      run_store.add("id" => "done", "state" => "completed", "workspace" => "api-w", "note" => "Started by work-queue item aaaa1111 (claim #{claim})")
      run_store.archive("done")
      expect(pass.map { |r| r["outcome"] }).to eq(%w[succeeded started])
    end

    it "finishes the item interrupted when no run carries its claim, and resume then starts the next once" do
      leave_starting
      run_store.add("id" => "other", "state" => "completed", "workspace" => "api-w", "note" => "Started by work-queue item aaaa1111 (claim nope)")
      rows = pass
      expect(rows.first).to include("outcome" => "interrupted", "id" => "aaaa1111", "reason" => "interrupted")
      expect(actions(rows.first)).to eq([["work-queue history show", "aaaa1111", "--name", "api-w"], ["work-queue resume", "--name", "api-w"]])
      expect(rows.last["reason"]).to eq("paused")
      expect(history.entries.first["outcome"]).to eq("interrupted")
      store.resume
      expect(pass.map { |r| [r["outcome"], r["id"]] }).to eq([["started", "bbbb2222"]])
      expect(store.snapshot["paused"]).to be_nil
      expect(started.size).to eq(1)
    end
  end

  describe "an item with its own worktree" do
    let(:chosen) { {"branch" => "fix-it-aaaa1111", "workspace" => "api.fix-it-aaaa1111", "path" => "/repo/api.fix-it-aaaa1111", "base" => "origin/main", "workflow" => "rpiv", "ref" => nil} }
    let(:made) { [] }

    # Stores the checkout under the claim, as the real one does, then makes the run in its workspace unless the block raises first.
    def worktrees_start
      allow(worktrees).to receive(:call) do |queue, item, checkout:, note:|
        made << {item: item, checkout: checkout, note: note}
        queue.transaction { |q| q.record_checkout(item["id"], claim: item["claim"], checkout: chosen) } unless item["checkout"]
        item["checkout"] ||= chosen
        yield item, note if block_given?
        run_store.add("id" => "wt-#{made.size}", "state" => "running", "workspace" => chosen["workspace"], "note" => note)
        "wt-#{made.size}"
      end
    end

    # A worktree item whose start was killed +times+ times, the last claim still on it.
    def left_by_dead_holder(times = 1)
      times.times do |n|
        store.transaction do |q|
          q.requeue("aaaa1111") if n > 0
          claim = q.claim_next(claimed_by: {"pid" => 999_999, "started" => "then"})["claim"]
          q.record_checkout("aaaa1111", claim: claim, checkout: chosen)
        end
      end
    end

    %w[workflow go].each do |kind|
      it "starts a #{kind} item through the worktree start, with no start branch, and its row names the checkout" do
        worktrees_start
        store.set_enabled(true)
        first = add(kind, worktree: true)
        branches = []
        rows = described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder, status: status,
          look: look, branch_of: ->(path) { branches << path && "feature" }, clock: clock).call(workspace: "api-w", checkout: checkout)

        expect(rows).to eq([{"outcome" => "started", "id" => first, "kind" => kind, "reason" => nil, "run_id" => "wt-1",
                             "next_actions" => [{"action" => "workflow status", "args" => ["wt-1"], "needs" => []}], "checkout" => chosen}])
        expect(made.first).to include(checkout: checkout, note: "Started by work-queue item #{first} (claim #{made.first[:item]["claim"]})")
        expect(item(first)).to include("state" => "active", "checkout" => chosen, "result" => include("run_id" => "wt-1"))
        expect(item(first)).not_to have_key("start_branch")
        expect(branches).to be_empty
        expect(started).to be_empty
      end
    end

    it "finishes a refused start launch_failed, with the checkout it had chosen, and pauses" do
      worktrees_start { raise Workspace::Error.new("the worktree could not be made", code: "start_refused") }
      first = enabled_queue(1, worktree: true).first

      expect(pass.first).to include("outcome" => "launch_failed", "id" => first, "reason" => "start_refused", "checkout" => chosen)
      expect(history.entries.first).to include("outcome" => "launch_failed", "checkout" => chosen)
      expect(store.snapshot["paused"]["reason"]).to eq("launch_failed")
    end

    it "gives a row with no checkout when the start was refused before one was chosen" do
      allow(worktrees).to receive(:call).and_raise(Workspace::Error.new("no network", code: "fetch_failed"))
      enabled_queue(1, worktree: true)

      row = pass.first
      expect(row).to include("outcome" => "launch_failed", "reason" => "fetch_failed")
      expect(row).not_to have_key("checkout")
    end

    it "ends as claim_lost when the start found its claim gone" do
      allow(worktrees).to receive(:call) do
        store.transaction { |q| q.items.first["claim"] = "someone-else" }
        raise Workspace::Error.new("no longer claimed", code: "claim_lost")
      end
      first = enabled_queue(1, worktree: true).first

      expect(pass.first).to include("outcome" => "claim_lost", "id" => first, "run_id" => nil)
      expect(item(first)).to include("state" => "starting", "claim" => "someone-else")
      expect(history.entries).to be_empty
    end

    it "takes a run the start made before it raised" do
      worktrees_start do |_item, note|
        run_store.add("id" => "landed", "state" => "running", "workspace" => "api.fix-it-aaaa1111", "note" => note)
        raise Workspace::Error.new("typing failed", code: "dispatch_failed")
      end
      first = enabled_queue(1, worktree: true).first

      expect(pass.first).to include("outcome" => "active", "id" => first, "run_id" => "landed", "checkout" => chosen)
      expect(item(first)).to include("state" => "active", "checkout" => chosen)
      expect(store.snapshot["paused"]).to be_nil
    end

    it "waits for its run in the other workspace by id, and starts the next item when that ends" do
      worktrees_start
      first, second = enabled_queue(2, worktree: true)
      pass
      expect(pass).to contain_exactly(include("outcome" => "active", "id" => first, "run_id" => "wt-1", "checkout" => chosen))

      with_run("wt-1", state: "completed", workspace: "api.fix-it-aaaa1111")
      expect(pass.map { |r| r.values_at("outcome", "id") }).to eq([["succeeded", first], ["started", second]])
    end

    it "does not start while a run is going in the queue's workspace" do
      worktrees_start
      enabled_queue(1, worktree: true)
      with_run("mine", state: "running")

      expect(pass.first).to include("outcome" => "unchanged", "reason" => "run_going")
      expect(made).to be_empty
      expect(item("aaaa1111")["state"]).to eq("queued")
    end

    it "requeues a start whose process died and starts it again in the same pass, ahead of the next item" do
      worktrees_start
      enabled_queue(2, worktree: true)
      left_by_dead_holder
      old_claim = item("aaaa1111")["claim"]

      rows = pass
      expect(rows.map { |r| r.values_at("outcome", "id", "reason", "run_id") }).to eq([["requeued", "aaaa1111", "interrupted", nil], ["started", "aaaa1111", nil, "wt-1"]])
      expect(rows).to all(include("checkout" => chosen))
      expect(made.first[:item]).to include("checkout" => chosen, "interrupted_starts" => 1)
      expect(made.first[:item]["claim"]).not_to eq(old_claim)
      expect(store.snapshot["paused"]).to be_nil
    end

    it "adopts the run a dead holder made instead of starting again" do
      worktrees_start
      enabled_queue(1, worktree: true)
      left_by_dead_holder
      run_store.add("id" => "found", "state" => "running", "workspace" => "api.fix-it-aaaa1111", "note" => "Started by work-queue item aaaa1111 (claim #{item("aaaa1111")["claim"]})")

      expect(pass).to contain_exactly(include("outcome" => "active", "run_id" => "found", "checkout" => chosen))
      expect(made).to be_empty
    end

    %w[paused disabled run_going].each do |reason|
      it "requeues but starts nothing when the queue is stopped by #{reason}" do
        enabled_queue(1, worktree: true)
        left_by_dead_holder
        case reason
        when "paused" then store.pause("failed_check")
        when "disabled" then store.set_enabled(false)
        when "run_going" then with_run("mine", state: "running")
        end

        expect(pass.map { |r| r.values_at("outcome", "reason") }).to eq([["requeued", "interrupted"], ["unchanged", reason]])
        expect(item("aaaa1111")).to include("state" => "queued", "checkout" => chosen)
      end
    end

    it "requeues but starts nothing at the queue's limit" do
      enabled_queue(1, worktree: true)
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) && q.count_run("earlier", started_at: nil) }
      left_by_dead_holder

      expect(pass.map { |r| r.values_at("outcome", "reason") }).to eq([["requeued", "interrupted"], ["unchanged", "queue_limit_reached"]])
    end

    it "ends the item interrupted and pauses once its starts are used up" do
      enabled_queue(2, worktree: true)
      left_by_dead_holder(Workspace::WorkQueueStore::MAX_STARTS)

      expect(pass.map { |r| r.values_at("outcome", "reason") }).to eq([["interrupted", "interrupted"], ["unchanged", "paused"]])
      expect(history.entries.first).to include("id" => "aaaa1111", "outcome" => "interrupted", "checkout" => chosen)
    end
  end

  describe "an active item found by a pass after the daemon restarted" do
    def restarted_advance
      described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder, status: status, look: look, clock: clock)
    end

    it "re-reads it from its run and never starts it again, nor the next" do
      first = started_item
      rows = restarted_advance.call(workspace: "api-w", checkout: checkout)

      expect(rows).to eq([{"outcome" => "active", "id" => first, "kind" => "workflow", "reason" => nil, "run_id" => "run-1",
                           "next_actions" => [{"action" => "workflow status", "args" => ["run-1"], "needs" => []}]}])
      expect(started.size).to eq(1)
      expect(item("bbbb2222")["state"]).to eq("queued")
    end

    def pane_gone(**mark)
      retried = {"cause" => "pane_gone", "n" => 1, "max" => 2}.merge(mark.transform_keys(&:to_s))
      first = started_item("running", step: {"state" => "running"}, reason: {"code" => "pane_gone", "since" => (now - 60).iso8601},
        sweep: {"step" => "s1", "attempt" => 1, "stalled" => {"pane_gone" => (now - 60).iso8601}, "recovered" => {}, "infra_retry" => retried})
      [first, Workspace::WorkflowTransitions.infra_retry(run_store.run("run-1").to_h, now)[:state]]
    end

    it "holds and pauses for a run whose pane is gone with no restart to come" do
      first, restart = pane_gone(given_up: {"at" => now.iso8601, "reason" => "no_session"})
      expect(restart).to eq(:exhausted)
      rows = restarted_advance.call(workspace: "api-w", checkout: checkout)

      expect(rows.first).to include("outcome" => "held", "id" => first, "reason" => "pane_gone")
      expect(store.snapshot["paused"]["reason"]).to eq("pane_gone")
      expect(started.size).to eq(1)
    end

    it "keeps waiting on a run whose pane is gone while its restart is scheduled" do
      first, restart = pane_gone(due: (now + 60).iso8601)
      expect(restart).to eq(:waiting)
      3.times { restarted_advance.call(workspace: "api-w", checkout: checkout) }

      expect(item(first)).to include("state" => "active", "result" => include("run_id" => "run-1"))
      expect(item("bbbb2222")["state"]).to eq("queued")
      expect(started.size).to eq(1)
      expect(store.snapshot["paused"]).to be_nil
    end

    it "finishes it from its run once that run ends, then starts the next" do
      first = started_item
      with_run("run-1", state: "completed")
      rows = restarted_advance.call(workspace: "api-w", checkout: checkout)

      expect(rows.map { |r| [r["outcome"], r["id"]] }).to eq([["succeeded", first], ["started", "bbbb2222"]])
      expect(started.size).to eq(2)
    end
  end

  describe "the daemon's pass and a person's advance racing" do
    let(:event_log_class) do
      Class.new do
        attr_reader :types

        def initialize
          @types = []
          @lock = Mutex.new
        end

        def record(type:, project:, data: {})
          @lock.synchronize { @types << [type, data["id"]] }
          true
        end
      end
    end
    let(:event_log) { event_log_class.new }
    let(:path) { File.join(dir, "work-queue.json") }

    # Each pass reads the queue through its own store, as two processes would.
    def racer
      own = Workspace::WorkQueueStore.new(path: path, history: history, clock: clock, workspace: "api-w", event_log: event_log)
      described_class.new(store_factory: ->(_name) { own }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder, status: status, look: look, clock: clock)
    end

    it "records each transition once: the finished item, then the next one's start" do
      allow(lock_holder).to receive(:holder_alive?).and_return(true)
      first = started_item
      with_run("run-1", state: "completed")
      racers = [racer, racer]
      threads = racers.map { |each| Thread.new { 5.times { each.call(workspace: "api-w", checkout: checkout) } } }
      threads.each(&:join)

      expect(event_log.types).to eq([["work_queue_item_finished", first], ["work_queue_item_started", "bbbb2222"]])
      expect(started.size).to eq(2)
    end
  end

  describe "going on past a run that gave up" do
    let(:failed) { {"code" => "failed_check", "since" => (now - 60).iso8601, "details" => {"cause" => "check", "exit_code" => 1}} }

    def gave_up
      first = enabled_queue(2, on_fail: "continue").first
      pass
      with_run("run-1", step: {"state" => "failed", "attempts" => [{"n" => 1, "ended_at" => (now - 60).iso8601}]}, reason: failed)
      first
    end

    def expect_gone_on(first)
      expect(history.entries.map { |entry| [entry["id"], entry["outcome"], entry["reason"], entry.dig("result", "error")] }).to eq([[first, "failed", "failed", "s1 failed: check"]])
      expect(item("bbbb2222")).to include("state" => "active", "result" => include("run_id" => "run-2"))
      expect(store.snapshot["paused"]).to be_nil
      expect(started.size).to eq(2)
    end

    it "finishes the item and starts the next in one pass, with git read and the run ended while the queue's lock is free" do
      first = gave_up
      free = []
      look_at_lock = lambda do
        File.open("#{store.path}.lock", File::RDWR | File::CREAT) { |file| free << (file.flock(File::LOCK_EX | File::LOCK_NB) == 0) }
      end
      allow(branch_check).to receive(:call) { look_at_lock.call && Workspace::WorkQueueBranchCheck::Result.new(safe: true, detail: {}) }
      after_ending << look_at_lock

      expect(pass.map { |row| row.values_at("outcome", "id", "reason") }).to eq([["failed", first, "failed"], ["started", "bbbb2222", nil]])
      expect_gone_on(first)
      expect(free).to eq([true, true])
    end

    it "finishes the item with the same error on the next pass when one died after the run ended" do
      first = gave_up
      after_ending << -> { raise Interrupt }
      expect { pass }.to raise_error(Interrupt)
      expect(run_store.run("run-1").state).to eq("failed")
      expect(item(first)["state"]).to eq("active")

      expect(pass.map { |row| row["outcome"] }).to eq(%w[failed started])
      expect_gone_on(first)
      expect(engine).to have_received(:fail_run).once
    end

    it "finishes the item in the same pass when the engine ended the run and then raised" do
      first = gave_up
      after_ending << -> { raise Workspace::Error, "a review window would not close" }

      expect(pass.map { |row| row["outcome"] }).to eq(%w[failed started])
      expect_gone_on(first)
    end

    it "finishes the item once, with the same error, when two passes race" do
      allow(lock_holder).to receive(:holder_alive?).and_return(true)
      first = gave_up
      both = Queue.new
      # Each pass waits here for the other, so both have read the item and the run before either ends it.
      allow(branch_check).to receive(:call) do
        both << true
        Thread.pass until both.size >= 2
        Workspace::WorkQueueBranchCheck::Result.new(safe: true, detail: {})
      end
      look
      advance
      Array.new(2) { Thread.new { pass } }.each(&:join)

      expect_gone_on(first)
    end

    it "records no error for a failed run that names no failure" do
      gave_up
      with_run("run-1", state: "failed")
      pass
      expect(history.entries.first).to include("outcome" => "failed", "result" => include("error" => nil))
    end
  end

  describe "picking by needs" do
    let(:ids) { %w[aaaa1111 bbbb2222 cccc3333 dddd4444].each }
    let(:commit) { "a" * 40 }
    let(:checks) { [] }
    let(:between) { [] }
    let(:on_base) { [commit] }
    let(:problem) { nil }
    # Says what is on the default branch, after calling what +between+ holds.
    let(:merged_check) do
      lambda do |commits, path:, stamp:|
        checks << {commits: commits, path: path, stamp: stamp}
        between.each(&:call)
        Workspace::WorkQueueMergedCheck::Result.new(commits & on_base, problem)
      end
    end
    let(:advance) do
      described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder,
        status: status, look: look, merged_check: merged_check, clock: clock)
    end

    def needing(id, level = "completed", **options)
      add(needs: [{"item" => id, "until" => level}], **options)
    end

    def finished(outcome = "succeeded", **options)
      id = add
      store.transaction { |queue| queue.finish(id, outcome: outcome, **options) }
      id
    end

    def complete(run_id, sha = commit)
      with_run(run_id, state: "completed", step: {"state" => "passed", "attempts" => [{"n" => 1, "ended_at" => now.iso8601, "head" => {"after" => sha}}]})
    end

    def told(rows) = rows.map { |row| row.values_at("outcome", "id", "reason") }

    before { store.set_enabled(true) }

    it "starts an item in the pass that finishes the one it needs, past no check" do
      first = add
      second = needing(first)
      pass
      with_run("run-1", state: "completed")
      expect(told(pass)).to eq([["succeeded", first, nil], ["started", second, nil]])
      expect(checks).to be_empty
    end

    it "leaves an item whose need failed and starts the next, without a pause" do
      first = add(on_fail: "continue")
      second = needing(first)
      third = add
      pass
      with_run("run-1", state: "failed")
      expect(told(pass)).to eq([["failed", first, "failed"], ["started", third, nil]])
      expect(item(second)["state"]).to eq("queued")
      expect(store.snapshot["paused"]).to be_nil
    end

    it "gives one row for the first item that waits when none is ready, and writes nothing" do
      failed = finished("failed")
      second = needing(failed)
      needing(second)
      before = store.snapshot
      expect(pass).to eq([{"outcome" => "unchanged", "id" => second, "kind" => "workflow", "reason" => "need_failed", "run_id" => nil, "next_actions" => [],
                           "blocked_by" => [{"item" => failed, "title" => "rpiv", "until" => "completed", "state" => "failed"}], "problem" => nil}])
      expect(store.snapshot).to eq(before)
      expect(started).to be_empty
    end

    it "starts a later item ahead of an earlier one that needs it" do
      first = add
      second = needing(first)
      store.move(second, top: true)
      expect(told(pass)).to eq([["started", first, nil]])
      expect(item(second)["state"]).to eq("queued")
    end

    it "starts the follower of a merge this pass finished before a later ready item, checking with the lock free" do
      first = add
      second = needing(first, "merged")
      third = add
      pass
      complete("run-1")
      free = nil
      between << -> { File.open("#{store.path}.lock", File::RDWR | File::CREAT) { |file| free = file.flock(File::LOCK_EX | File::LOCK_NB) } }
      expect(told(pass)).to eq([["succeeded", first, nil], ["started", second, nil]])
      expect(checks).to eq([{commits: [commit], path: "/repo/api-w", stamp: "#{store.path}.fetched"}])
      expect(free).to eq(0)
      expect(item(second)["needs"].first["met_at"]).to eq("2026-11-20T12:00:00.000Z")
      expect(item(third)["state"]).to eq("queued")
    end

    context "when the commit is not on the default branch" do
      let(:on_base) { [] }
      let(:problem) { "Could not fetch from origin: no network" }

      it "starts a later ready item instead and leaves the need as it was" do
        second = needing(finished(commit: commit), "merged")
        third = add
        rows = pass
        expect(told(rows)).to eq([["started", third, nil]])
        expect(rows.first.keys).not_to include("blocked_by", "problem")
        expect(item(second)["needs"].first.keys).not_to include("met_at")
      end

      it "says what it waits for and why the check could not look" do
        first = finished(commit: commit)
        second = needing(first, "merged")
        expect(pass).to contain_exactly(include("outcome" => "unchanged", "id" => second, "reason" => "need_waiting", "problem" => problem,
          "blocked_by" => [{"item" => first, "title" => "rpiv", "until" => "merged", "state" => "not_merged", "commit" => commit}]))
        expect(store.snapshot["paused"]).to be_nil
      end

      it "says the check's problem also when the first item that waits has a failed need" do
        second = needing(finished("failed"))
        needing(finished(commit: commit), "merged")
        expect(pass).to contain_exactly(include("id" => second, "reason" => "need_failed", "problem" => problem))
      end
    end

    it "needs no check once a need is proven" do
      second = needing(finished(commit: commit), "merged")
      store.transaction { |queue| queue.meet(queue.items.first["needs"]) }
      expect(told(pass)).to eq([["started", second, nil]])
      expect(checks).to be_empty
    end

    describe "a change between the rounds" do
      let!(:second) { needing(finished(commit: commit), "merged") }
      let!(:third) { add }

      it "starts nothing when another pass is starting an item" do
        between << -> { store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => "then"}) } }
        rows = pass
        expect(told(rows)).to eq([["unchanged", second, "starting"]])
        expect(actions(rows.first)).to eq([["work-queue status", "--name", "api-w"]])
        expect(started).to be_empty
      end

      it "starts nothing when another pass has started an item, and reads no run of it" do
        between << lambda do
          store.transaction do |queue|
            claim = queue.claim_next(claimed_by: {"pid" => 1, "started" => "then"})["claim"]
            queue.record_run(second, claim: claim, run_id: "theirs")
          end
        end
        rows = pass
        expect(rows).to contain_exactly(include("outcome" => "active", "id" => second, "run_id" => "theirs"))
        expect(actions(rows.first)).to eq([["workflow status", "theirs"]])
        expect(item(second)["state"]).to eq("active")
        expect(started).to be_empty
      end

      it "starts nothing when the queue was turned off" do
        between << -> { store.set_enabled(false) }
        expect(told(pass)).to eq([["unchanged", nil, "disabled"]])
        expect(item(second)["needs"].first.keys).not_to include("met_at")
      end

      it "starts nothing when the queue was paused" do
        between << -> { store.pause("failed_check") }
        expect(told(pass)).to eq([["unchanged", nil, "paused"]])
      end

      it "starts nothing when a run began in the workspace" do
        between << -> { with_run("mine", state: "running") }
        expect(told(pass)).to eq([["unchanged", nil, "run_going"]])
      end

      it "starts nothing when the queue reached its limit" do
        between << -> { store.transaction { |queue| queue.set_limits(max_runs: 1, max_tokens: nil) && queue.count_run("theirs", started_at: nil) } }
        expect(told(pass)).to eq([["unchanged", nil, "queue_limit_reached"]])
      end

      it "starts the next ready item when the one it checked for was removed" do
        between << -> { store.remove([second]) }
        expect(told(pass)).to eq([["started", third, nil]])
      end
    end

    it "checks nothing when the queue is off, paused or busy, or an earlier item is ready" do
      first = add
      needing(finished(commit: commit), "merged")
      store.set_enabled(false)
      pass
      store.set_enabled(true)
      store.pause("failed_check")
      pass
      store.resume
      with_run("mine", state: "running")
      pass
      run_store.delete("mine")
      expect(told(pass)).to eq([["started", first, nil]])
      pass
      expect(checks).to be_empty
    end

    describe "reading the history" do
      let(:reads) { [] }
      let(:history) do
        recorded = reads
        Class.new(Workspace::WorkQueueHistory) do
          define_method(:entries) do |**options|
            recorded << options
            super(**options)
          end
        end.new(path: File.join(dir, "history.jsonl"), clock: clock)
      end

      it "reads none for a queue without needs" do
        first = add
        expect(told(pass)).to eq([["started", first, nil]])
        expect(reads).to be_empty
      end

      it "reads it once a round for needs that finished items answer" do
        needing(finished("failed"))
        needing(finished("failed"))
        reads.clear
        pass
        expect(reads.size).to eq(1)
      end
    end
  end

  describe "the item changing during the start" do
    it "writes nothing over a removed item, pauses with claim_lost and reports the run id" do
      first = enabled_queue.first
      starters["workflow"] = lambda do |_item, **|
        store.transaction { |q| q.items.clear }
        "run-7"
      end
      row = pass.first
      expect(row).to include("outcome" => "claim_lost", "id" => first, "reason" => "claim_lost", "run_id" => "run-7")
      expect(actions(row)).to eq([["workflow status", "run-7"], ["work-queue resume", "--name", "api-w"]])
      expect(store.snapshot).to include("items" => [], "paused" => include("reason" => "claim_lost"))
    end

    it "leaves an item carrying another claim as it is" do
      first = enabled_queue.first
      starters["workflow"] = lambda do |_item, **|
        store.transaction { |q| q.items.first["claim"] = "someone-else" }
        "run-7"
      end
      expect(pass.first["reason"]).to eq("claim_lost")
      expect(item(first)).to include("state" => "starting", "claim" => "someone-else")
      expect(history.entries).to be_empty
    end
  end

  describe "a start that raises" do
    def fail_with(error)
      starters["workflow"] = ->(_item, **) { raise error }
      first = enabled_queue.first
      [first, pass]
    end

    it "finishes the item launch_failed with the error's code and pauses" do
      first, rows = fail_with(Workspace::Error.new("no such workflow", code: "unknown_workflow"))
      expect(rows.first).to include("outcome" => "launch_failed", "id" => first, "reason" => "unknown_workflow")
      expect(actions(rows.first)).to eq([["work-queue history show", first, "--name", "api-w"], ["work-queue resume", "--name", "api-w"]])
      expect(history.entries.first).to include("outcome" => "launch_failed", "reason" => "unknown_workflow", "result" => include("error" => "no such workflow"))
      expect(store.snapshot).to include("items" => [], "paused" => include("reason" => "launch_failed"))
    end

    it "gives usage_error for a UsageError with no code" do
      expect(fail_with(Workspace::UsageError.new("bad")).last.first["reason"]).to eq("usage_error")
    end

    it "gives start_failed for a Workspace::Error with no code" do
      expect(fail_with(Workspace::Error.new("broke")).last.first["reason"]).to eq("start_failed")
    end

    it "records the go task route as run_going" do
      go = double("go", call: {"decision" => {"route" => "task"}})
      real = Workspace::WorkQueueStarters.new(workflow: nil, workflow_start: nil, go: go, workflow_project: nil, catalog: nil).to_h
      starters["go"] = real["go"]
      store.set_enabled(true)
      first = store.add(kind: "go", spec: {"argument" => "do it", "text" => true})[1]["id"]
      row = pass.first
      expect(row).to include("outcome" => "launch_failed", "id" => first, "kind" => "go", "reason" => "run_going")
      expect(store.snapshot["paused"]["reason"]).to eq("launch_failed")
    end

    it "takes a run the starter made before it raised, and does not finish the item" do
      starters["workflow"] = lambda do |_item, workspace:, note:, **|
        run_store.add("id" => "made", "state" => "waiting", "workspace" => workspace, "note" => note,
          "steps" => {"s1" => {"state" => "passed", "gate" => {"state" => "waiting"}}})
        raise Workspace::Error.new("dispatch failed", code: "dispatch_failed")
      end
      first = enabled_queue.first
      row = pass.first
      expect(row).to include("outcome" => "held", "id" => first, "reason" => "gate", "run_id" => "made")
      expect(item(first)).to include("state" => "held", "result" => include("run_id" => "made"))
      expect(item(first).keys).not_to include("claim")
      expect(history.entries).to be_empty
      expect(store.snapshot["paused"]).to be_nil
    end

    it "takes a running run the starter made before it raised as active" do
      starters["workflow"] = lambda do |_item, workspace:, note:, **|
        run_store.add("id" => "made", "state" => "running", "workspace" => workspace, "note" => note)
        raise Workspace::Error, "late failure"
      end
      first = enabled_queue.first
      expect(pass.first).to include("outcome" => "active", "id" => first, "run_id" => "made")
    end

    it "finishes an item of a kind with no starter as launch_failed" do
      store.set_enabled(true)
      store.add(kind: "notify", spec: {})
      expect(pass.first).to include("outcome" => "launch_failed", "reason" => "unknown_kind")
    end
  end

  describe "a queue's limits" do
    let(:finished_step) { ->(tokens) { {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed", "usage" => {"input_tokens" => tokens}}]} } }

    def limit(max_runs: nil, max_tokens: nil)
      store.transaction { |q| q.set_limits(max_runs: max_runs, max_tokens: max_tokens) }
    end

    def finish_run(id, tokens = 100)
      with_run(id, state: "completed", step: finished_step.call(tokens))
    end

    it "pauses after the run that reaches max_runs, leaving the next item queued" do
      ids = enabled_queue(3)
      limit(max_runs: 2)
      pass
      finish_run("run-1")
      expect(pass.last).to include("outcome" => "started", "run_id" => "run-2")
      finish_run("run-2")
      rows = pass
      expect(rows.map { |r| r["outcome"] }).to eq(%w[succeeded unchanged])
      expect(rows.last).to include("id" => nil, "reason" => "queue_limit_reached",
        "limits" => include("reached" => true, "runs" => {"used" => 2, "allowed" => 2}))
      expect(actions(rows.last)).to eq([["work-queue enable", "--name", "api-w"]])
      expect(rows.last["next_actions"].first["needs"].map { |n| n["name"] }).to eq(["max_runs"])
      expect(item(ids[2])["state"]).to eq("queued")
      expect(store.snapshot["paused"]).to include("reason" => "queue_limit_reached", "detail" => include("reached" => true))
      expect(started.size).to eq(2)
    end

    it "gives the same row and writes nothing on a repeat pass" do
      enabled_queue(2)
      limit(max_runs: 1)
      pass
      finish_run("run-1")
      first = pass.last
      revision = store.snapshot["revision"]
      expect(pass).to eq([first])
      expect(store.snapshot["revision"]).to eq(revision)
    end

    it "pauses at the token total and starts one token below it" do
      enabled_queue(2)
      limit(max_tokens: 100)
      pass
      finish_run("run-1", 99)
      expect(pass.map { |r| r["outcome"] }).to eq(%w[succeeded started])

      store.transaction { |q| q.finish(q.current["id"], outcome: "succeeded", reason: nil, error: nil) }
      finish_run("run-2", 1)
      store.add(kind: "workflow", spec: {"workflow" => "rpiv"})
      expect(pass.last).to include("reason" => "queue_limit_reached", "limits" => include("tokens" => include("used" => 100, "allowed" => 100)))
    end

    it "still stops at the token limit when a finished run's file is gone" do
      enabled_queue
      limit(max_tokens: 1000)
      pass
      finish_run("run-1", 5000)
      expect(pass.last["reason"]).to eq("empty")
      allow(run_store).to receive(:run).with("run-1").and_raise(Workspace::Error.new("No run", code: "unknown_run"))
      add

      expect(pass.last).to include("reason" => "queue_limit_reached", "limits" => include("tokens" => {"used" => 5000, "allowed" => 1000, "uncounted" => 0}))
      expect(started.size).to eq(1)
    end

    it "does not check the limit while a run is going" do
      enabled_queue
      limit(max_runs: 1)
      pass
      store.transaction { |q| q.finish(q.current["id"], outcome: "succeeded", reason: nil, error: nil) }
      add
      row = pass.first
      expect(row).to include("reason" => "run_going")
      expect(row).not_to have_key("limits")
      expect(store.snapshot["paused"]).to be_nil
    end

    it "calls an empty queue empty at its limit and does not pause it" do
      store.set_enabled(true)
      limit(max_runs: 1)
      store.transaction { |q| q.count_run("run-x", started_at: nil) }
      expect(pass.first["reason"]).to eq("empty")
      expect(store.snapshot["paused"]).to be_nil
    end

    it "counts a run whose claim was lost" do
      enabled_queue
      limit(max_runs: 5)
      starters["workflow"] = lambda do |_item, **|
        store.transaction { |q| q.items.clear }
        "run-7"
      end
      pass
      expect(store.snapshot["limits"]["runs"]).to eq([{"run_id" => "run-7"}])
    end

    it "stores no limits and adds no keys to a queue without limits" do
      enabled_queue
      pass
      finish_run("run-1")
      expect(pass.first.keys).to eq(%w[outcome id kind reason run_id next_actions])
      expect(store.snapshot).not_to have_key("limits")
    end

    it "offers one enable action with needs for an off queue with limits, reached or not" do
      enabled_queue
      limit(max_runs: 3)
      store.set_enabled(false)
      store.transaction { |q| q.set_limits(max_runs: 3, max_tokens: 50) }
      row = pass.first
      expect(row["reason"]).to eq("disabled")
      expect(row["next_actions"].size).to eq(1)
      expect(row["next_actions"].first).to include("action" => "work-queue enable", "why" => "queue_off_with_limits")
      expect(row["next_actions"].first["needs"].map { |n| n["flag"] }).to eq(%w[--max-runs --max-tokens])
      store.transaction { |q| q.pause("queue_limit_reached") }
      expect(pass.first["next_actions"].size).to eq(1)
      expect(pass.first["next_actions"].first["why"]).to eq("queue_off_with_limits")
    end

    it "offers no plain enable for an off queue paused at a limit its file no longer holds" do
      add
      store.pause("queue_limit_reached")
      expect(pass.first).to include("reason" => "disabled",
        "next_actions" => [Workspace::WorkQueueLimits.enable_action(nil, ["--name", "api-w"], why: "queue_off_with_limits")])
    end

    it "keeps the plain enable action for an off queue without limits" do
      add
      expect(actions(pass.first)).to eq([["work-queue enable", "--name", "api-w"]])
    end
  end

  describe "an item on hold" do
    it "is passed over for the next one, and runs in its old place once released" do
      first, second, third = enabled_queue(3)
      store.put_on_hold(first)
      expect(pass.last).to include("outcome" => "started", "id" => second)
      expect(item(first)).to include("state" => "queued")
      store.transaction { |q| q.finish(second, outcome: "cancelled") }
      run_store.archive("run-1")
      store.release(first)
      expect(pass.last).to include("outcome" => "started", "id" => first)
      expect(item(third)["state"]).to eq("queued")
    end

    it "gives the row unchanged with the reason on_hold and the first id when every item is on hold" do
      first, second = enabled_queue(2)
      store.put_on_hold(first)
      store.put_on_hold(second)
      expect(pass).to eq([{"outcome" => "unchanged", "id" => first, "kind" => "workflow", "reason" => "on_hold", "run_id" => nil,
                           "next_actions" => [Workspace::NextAction.build("work-queue release", first, "--name", "api-w")]}])
      expect(started).to be_empty
    end

    it "does not pause a queue at its limit when every item is on hold" do
      first = enabled_queue.first
      store.put_on_hold(first)
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) && q.count_run("run-x", started_at: nil) }
      expect(pass.first).to include("reason" => "on_hold")
      expect(store.snapshot["paused"]).to be_nil
    end

    it "makes a follower of it wait on it" do
      first = enabled_queue.first
      store.add(kind: "workflow", spec: {"workflow" => "rpiv"}, needs: [{"item" => first, "until" => "completed"}])
      store.put_on_hold(first)
      rows = pass
      expect(rows.last).to include("outcome" => "unchanged", "reason" => "need_waiting")
      expect(rows.last["blocked_by"].first).to include("item" => first, "state" => "on_hold")
    end
  end
end
