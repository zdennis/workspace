require "tmpdir"

RSpec.describe Workspace::WorkQueueProjectAdvance do
  let(:dir) { Dir.mktmpdir }
  let(:now) { Time.utc(2026, 11, 20, 12, 0, 0) }
  let(:clock) { double("clock", now: now) }
  let(:ids) { %w[aaaa1111 bbbb2222 cccc3333].each }
  let(:history) { Workspace::WorkQueueHistory.new(path: File.join(dir, "history.jsonl"), clock: clock) }
  let(:store) { Workspace::WorkQueueStore.new(path: File.join(dir, "work-queue.json"), history: history, clock: clock, id_generator: -> { ids.next }) }
  let(:run_store) { fake_runs.new }
  let(:lock_holder) { double("lock_holder", start_time: "Fri Nov 20 11:00:00 2026", holder_alive?: true, alive?: true) }
  let(:status) { double("status", run: {"runs" => [{"current" => {"reason" => {"actions" => [{"action" => "workflow resume", "args" => ["r1"], "needs" => []}]}}}]}) }
  let(:decisions) { [Workspace::WorkQueueLook::Decision.new(outcome: :going)] }
  # Answers the current item and run as they stand, with the first of +decisions+.
  let(:look) do
    double("look").tap do |look|
      allow(look).to receive(:call) do |queue|
        item = queue.snapshot["items"].find { |each| %w[active held].include?(each["state"]) }
        run = item && run_store.run(item.dig("result", "run_id"))
        run && Workspace::WorkQueueLook::Seen.new(item_id: item["id"], item_state: item["state"], item_reason: item["reason"], run_id: run.id,
          fingerprint: Workspace::WorkQueueLook.fingerprint(run), decision: decisions.first)
      end
    end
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
  let(:catalog) { double("catalog", member_at: nil) }
  let(:lock_namespace) { double("lock_namespace", resolve: {key: "ns", display: "app", dir: File.join(dir, "locks", "ns")}) }
  let(:workflow_catalog) { double("workflow_catalog") }
  # The main checkout is always there and free; only an item with a worktree of its own starts from it.
  let(:agent_up) { %w[app.main app app.wt] }
  let(:agent_running) { ->(name) { agent_up.include?(name) } }
  let(:lock_names) { ->(_item, _project) { [] } }
  let(:root) { member("app.main", "/repo/main", "main") }
  let(:main) { member("app", "/repo/app", "worktree") }
  let(:worktree) { member("app.wt", "/repo/app.wt", "worktree") }
  let(:members) { [root, main, worktree] }
  let(:project) { Workspace::ProjectCatalog::Project.new(name: "app", id: "/repo/main/.git", path: root.path, vcs: "git", members: members) }
  # What is checked out in each member, and each read of one with whether the queue's lock was free then.
  let(:branches) { {"/repo/main" => "main", "/repo/app" => "topic", "/repo/app.wt" => "topic-wt"} }
  let(:branch_reads) { [] }
  # What happens right after a branch was read, once each.
  let(:after_read) { [] }
  let(:member_rule) do
    git = instance_double(Workspace::Git)
    allow(git).to receive(:worktree_branch) do |path|
      branch_reads << [path, lock_free?]
      after_read.shift&.call
      branches[path]
    end
    protected_branch = instance_double(Workspace::ProtectedBranch)
    allow(protected_branch).to receive(:call) { |branch, _project| {reason: "default_branch", path: nil} if branch == "main" }
    Workspace::WorkQueueMemberRule.new(git: git, protected_branch: protected_branch)
  end
  let(:advance) do
    described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder, status: status, look: look,
      catalog: catalog, member_rule: member_rule, lock_namespace: lock_namespace, workflow_catalog: workflow_catalog, agent_running: agent_running,
      here: ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) },
      lock_names: lock_names, clock: clock)
  end

  after { FileUtils.remove_entry(dir) }

  let(:fake_runs) do
    Class.new do
      def initialize
        @runs = {}
        @finished = []
      end

      def add(hash)
        run = {"current" => "s1", "steps" => {"s1" => {"state" => "running", "attempts" => [{"n" => 1}]}}, "definition" => {"steps" => [{"id" => "s1"}]}}.merge(hash)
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
    end
  end

  def member(workspace, path, kind)
    Workspace::ProjectCatalog::Member.new(workspace: workspace, path: path, kind: kind, configured: true, exists: true)
  end

  def lock_free?
    File.open("#{store.path}.lock", File::RDWR | File::CREAT) { |file| file.flock(File::LOCK_EX | File::LOCK_NB) == 0 }
  end

  def pass
    advance.call(project: project, members: members)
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

  def write_locks(holder_worktree, name = "devenv")
    lock_dir = File.join(dir, "locks", "ns")
    FileUtils.mkdir_p(lock_dir)
    File.write(File.join(lock_dir, "locks.json"), JSON.generate(
      name => {"holder" => {"kind" => "agent", "pid" => Process.pid, "started" => "then", "worktree" => holder_worktree}}
    ))
  end

  describe "refusals" do
    it "refuses a disabled queue" do
      add
      rows = pass
      expect(rows).to eq([{"outcome" => "unchanged", "id" => nil, "kind" => nil, "workspace" => nil, "reason" => "disabled", "run_id" => nil,
                           "next_actions" => [{"action" => "work-queue enable", "args" => ["--project", "app"], "needs" => []}]}])
      expect(started).to be_empty
    end

    it "refuses a paused queue" do
      enabled_queue
      store.pause("failed_check")
      rows = pass
      expect(rows.first).to include("outcome" => "unchanged", "reason" => "paused")
      expect(actions(rows.first)).to eq([["work-queue resume", "--project", "app"]])
    end

    it "refuses an empty queue" do
      store.set_enabled(true)
      expect(pass).to eq([{"outcome" => "unchanged", "id" => nil, "kind" => nil, "workspace" => nil, "reason" => "empty", "run_id" => nil, "next_actions" => []}])
    end
  end

  describe "limits" do
    def finished_run(id, tokens, workspace: "app")
      run_store.add("id" => id, "state" => "completed", "workspace" => workspace,
        "steps" => {"s1" => {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed", "usage" => {"input_tokens" => tokens}}]}})
    end

    def limit_action(row)
      row["next_actions"].first
    end

    it "pauses after max_runs runs with the next item still queued, and says the same on the next pass" do
      first, second = enabled_queue(2)
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
      expect(pass.map { |r| r["outcome"] }).to eq(["started"])
      finished_run("run-1", 100)
      rows = pass
      expect(rows.map { |r| [r["outcome"], r["id"], r["reason"]] }).to eq([["succeeded", first, nil], ["unchanged", nil, "queue_limit_reached"]])
      expect(rows.last["workspace"]).to be_nil
      expect(rows.last["limits"]).to include("reached" => true, "runs" => {"used" => 1, "allowed" => 1})
      expect(item(second)["state"]).to eq("queued")
      expect(store.snapshot["paused"]).to include("reason" => "queue_limit_reached")
      expect(pass).to eq([rows.last])
      expect(started.size).to eq(1)
    end

    it "carries --project NAME in the enable action and needs a figure per limit" do
      enabled_queue(2)
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: 5000) }
      pass
      finished_run("run-1", 100)
      action = limit_action(pass.last)
      expect(action).to include("action" => "work-queue enable", "args" => ["--project", "app"], "why" => "queue_limit_reached")
      expect(action["needs"].map { |n| n["name"] }).to eq(%w[max_runs max_tokens])
      expect(actions(pass.last)).not_to include(["work-queue resume", "--project", "app"])
    end

    it "pauses at the token total and starts one token below it" do
      enabled_queue(2)
      store.transaction { |q| q.set_limits(max_runs: nil, max_tokens: 100) }
      pass
      finished_run("run-1", 100)
      expect(pass.last).to include("reason" => "queue_limit_reached")
      expect(started.size).to eq(1)
    end

    it "still stops at the token limit when a finished run's file is gone" do
      enabled_queue
      store.transaction { |q| q.set_limits(max_runs: nil, max_tokens: 1000) }
      pass
      finished_run("run-1", 5000)
      expect(pass.last["reason"]).to eq("empty")
      allow(run_store).to receive(:run).with("run-1").and_raise(Workspace::Error.new("No run", code: "unknown_run"))
      add

      expect(pass.last).to include("reason" => "queue_limit_reached", "limits" => include("tokens" => {"used" => 5000, "allowed" => 1000, "uncounted" => 0}))
      expect(started.size).to eq(1)
    end

    it "starts the next item while tokens stay below the limit" do
      enabled_queue(2)
      store.transaction { |q| q.set_limits(max_runs: nil, max_tokens: 101) }
      pass
      finished_run("run-1", 100)
      expect(pass.map { |r| r["outcome"] }).to eq(%w[succeeded started])
    end

    it "answers with the limit before no_destination" do
      enabled_queue(2)
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
      pass
      finished_run("run-1", 100)
      agent_up.clear
      expect(pass.last).to include("reason" => "queue_limit_reached")
    end

    it "leaves a going run alone and an empty queue at its limit as empty" do
      enabled_queue
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
      pass
      expect(pass.map { |r| r["outcome"] }).to eq(["active"])
      expect(store.snapshot["paused"]).to be_nil
      finished_run("run-1", 100)
      expect(pass.map { |r| [r["outcome"], r["reason"]] }).to eq([["succeeded", nil], ["unchanged", "empty"]])
      expect(store.snapshot["paused"]).to be_nil
    end

    it "counts the run of a lost claim" do
      first = enabled_queue.first
      store.transaction { |q| q.set_limits(max_runs: 5, max_tokens: nil) }
      starters["workflow"] = lambda do |item, **|
        store.transaction { |q| q.finish(item["id"], outcome: "skipped") }
        run_store.add("id" => "made", "state" => "running", "workspace" => "app")
        "made"
      end
      expect(pass.first).to include("outcome" => "claim_lost", "id" => first)
      expect(store.snapshot["limits"]["runs"]).to eq([{"run_id" => "made"}])
    end

    it "offers one enable action with needs for an off queue that holds limits" do
      add
      store.transaction { |q| q.set_limits(max_runs: 3, max_tokens: nil) }
      row = pass.first
      expect(row).to include("reason" => "disabled")
      expect(row["next_actions"].size).to eq(1)
      expect(limit_action(row)).to include("action" => "work-queue enable", "args" => ["--project", "app"], "why" => "queue_off_with_limits")
      expect(limit_action(row)["needs"]).not_to be_empty
    end

    it "offers no plain enable for an off queue paused at a limit its file no longer holds" do
      add
      store.pause("queue_limit_reached")
      expect(pass.first).to include("reason" => "disabled",
        "next_actions" => [Workspace::WorkQueueLimits.enable_action(nil, ["--project", "app"], why: "queue_off_with_limits")])
    end

    it "records the pause event under the project, with no workspace" do
      events = []
      event_log = double("event_log")
      allow(event_log).to receive(:record) { |type:, project:, data:| events << [type, project, data] }
      project_store = Workspace::WorkQueueStore.new(path: File.join(dir, "p.json"), history: history, clock: clock, id_generator: -> { ids.next },
        project: "app", event_log: event_log)
      project_store.set_enabled(true)
      project_store.add(kind: "workflow", spec: {"workflow" => "rpiv"})
      project_store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
      project_store.transaction { |q| q.count_run("run-1", started_at: nil) }
      finished_run("run-1", 10)
      advance_over = described_class.new(store_factory: ->(_name) { project_store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder,
        status: status, look: look, catalog: catalog, member_rule: member_rule, lock_namespace: lock_namespace, workflow_catalog: workflow_catalog, agent_running: agent_running,
        here: ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) },
        lock_names: lock_names, clock: clock)
      advance_over.call(project: project, members: members)
      paused = events.find { |type, *| type == "work_queue_paused" }
      expect(paused[1]).to eq("app")
      expect(paused[2]).to include("reason" => "queue_limit_reached", "project" => "app")
      expect(paused[2]).not_to have_key("workspace")
    end

    it "keeps a queue without limits exactly as before" do
      enabled_queue
      expect(pass.first.keys).to eq(%w[outcome id kind workspace reason run_id next_actions])
    end
  end

  describe "picking the destination" do
    it "starts in the first member in order, with the destination in the starter call and note" do
      first = enabled_queue.first
      rows = pass
      expect(rows).to eq([{"outcome" => "started", "id" => first, "kind" => "workflow", "workspace" => "app", "reason" => nil, "run_id" => "run-1",
                           "next_actions" => [{"action" => "workflow status", "args" => ["run-1"], "needs" => []}]}])
      call = started.first
      expect(call[:workspace]).to eq("app")
      expect(call[:checkout]).to eq(Workspace::Commands::WorkflowStart::Here.new(workspace: "app", path: "/repo/app", caller_pane: nil))
      expect(call[:note]).to eq("Started by work-queue item #{first} (claim #{call[:item]["claim"]}) in app")
      expect(item(first)).to include("state" => "active", "result" => include("run_id" => "run-1"))
    end

    it "skips a member a going run occupies and a member whose daemon is down" do
      enabled_queue
      run_store.add("id" => "going", "state" => "running", "workspace" => "app")
      agent_up.replace(%w[app.wt])
      rows = pass
      expect(rows.first["workspace"]).to eq("app.wt")
      expect(started.first[:workspace]).to eq("app.wt")
    end

    it "skips a member where a live holder holds a lock the workflow's uses name" do
      enabled_queue
      allow(lock_names).to receive(:call).and_return(["devenv"])
      allow(catalog).to receive(:member_at).with(project, "/repo/app").and_return(main)
      write_locks("/repo/app")
      rows = pass
      expect(rows.first["workspace"]).to eq("app.wt")
      expect(started.first[:workspace]).to eq("app.wt")
    end

    it "counts a stale holder as no conflict" do
      enabled_queue
      allow(lock_names).to receive(:call).and_return(["devenv"])
      allow(catalog).to receive(:member_at).with(project, "/repo/app").and_return(main)
      allow(lock_holder).to receive(:alive?).and_return(false)
      write_locks("/repo/app")
      expect(pass.first["workspace"]).to eq("app")
    end

    it "collects the uses names from the definition when no collector is injected" do
      definition = Workspace::WorkflowDefinition.parse(<<~YAML, id: "rpiv", source: "global", path: "/defs/rpiv.yml")
        steps:
          build:
            prompt: Build.
            uses: devenv
      YAML
      allow(workflow_catalog).to receive(:find).with("rpiv", project: "app").and_return(definition)
      collectorless = described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder,
        status: status, look: look, catalog: catalog, member_rule: member_rule, lock_namespace: lock_namespace, workflow_catalog: workflow_catalog, agent_running: agent_running,
        here: ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) },
        lock_names: nil, clock: clock)
      enabled_queue
      allow(catalog).to receive(:member_at).with(project, "/repo/app").and_return(main)
      write_locks("/repo/app")
      expect(collectorless.call(project: project, members: members).first["workspace"]).to eq("app.wt")
    end

    it "leaves the item queued with no_destination when no member qualifies, without pausing" do
      enabled_queue
      agent_up.clear
      rows = pass
      expect(rows).to eq([{"outcome" => "unchanged", "id" => "aaaa1111", "kind" => "workflow", "workspace" => nil, "reason" => "no_destination",
                           "run_id" => nil, "next_actions" => []}])
      expect(item("aaaa1111")["state"]).to eq("queued")
      expect(store.snapshot["paused"]).to be_nil
      expect(started).to be_empty
    end

    it "names the first queued item when none of them is claimable" do
      enabled_queue(target: "other-ws")
      expect(pass.first).to include("outcome" => "unchanged", "id" => "aaaa1111", "reason" => "no_destination")
      expect(started).to be_empty
    end
  end

  describe "a pinned item" do
    it "starts in its target member only, even when an earlier member qualifies" do
      first = enabled_queue(target: "app.wt").first
      rows = pass
      expect(rows.first).to include("outcome" => "started", "id" => first, "workspace" => "app.wt", "run_id" => "run-1")
      expect(started.first[:workspace]).to eq("app.wt")
      expect(started.first[:checkout].path).to eq("/repo/app.wt")
      expect(started.first[:note]).to end_with(" in app.wt")
    end

    it "waits for its target member while the queue holds it" do
      enabled_queue(target: "app.wt")
      agent_up.replace(%w[app])
      expect(pass.first).to include("outcome" => "unchanged", "id" => "aaaa1111", "reason" => "no_destination")
      expect(started).to be_empty
      expect(item("aaaa1111")["state"]).to eq("queued")
    end
  end

  describe "reconciling the current item" do
    it "finishes a completed run and starts the next, each row telling where an item landed" do
      first = enabled_queue(2).first
      pass
      run_store.add("id" => "run-1", "state" => "completed", "workspace" => "app.wt")
      rows = pass
      expect(rows.map { |r| [r["outcome"], r["id"], r["workspace"]] }).to eq([["succeeded", first, nil], ["started", "bbbb2222", "app"]])
      expect(item("bbbb2222")["state"]).to eq("active")
    end

    it "reconciles a starting item left by another pass as the per-workspace pass does" do
      enabled_queue
      store.transaction { |q| q.claim_next(claimed_by: {"pid" => 999_999, "started" => "then"}) }
      allow(lock_holder).to receive(:holder_alive?).with(pid: 999_999, started: "then").and_return(true)
      rows = pass
      expect(rows.first).to include("outcome" => "unchanged", "id" => "aaaa1111", "reason" => "starting")
      expect(actions(rows.first)).to eq([["work-queue status", "--project", "app"]])
      expect(started).to be_empty
    end

    def hold(reason, **fields)
      decisions[0] = Workspace::WorkQueueLook::Decision.new(outcome: :hold, reason: reason, next_actions: [Workspace::NextAction.build("workflow resume", "run-1")], **fields)
    end

    it "holds and pauses for the look's stop, and not again once the queue is resumed" do
      first = enabled_queue(2).first
      pass
      hold("waiting_agent_input", pause: true)
      rows = pass
      expect(rows.size).to eq(1)
      expect(rows.first).to include("outcome" => "held", "id" => first, "reason" => "waiting_agent_input", "run_id" => "run-1", "workspace" => nil)
      expect(actions(rows.first)).to eq([["workflow resume", "run-1"], ["work-queue skip", first, "--project", "app"]])
      expect(store.snapshot["paused"]).to include("reason" => "waiting_agent_input")

      store.resume
      expect(pass.first).to include("outcome" => "held", "reason" => "waiting_agent_input")
      expect(store.snapshot["paused"]).to be_nil
      expect(look).to have_received(:call).with(store).exactly(3).times
    end

    it "holds at a gate without pausing, keeps the hold when the look is unknown, and goes on once it is going" do
      first = enabled_queue.first
      pass
      hold("gate", detail: {"step" => "s2"})
      expect(pass.first).to include("outcome" => "held", "reason" => "gate")
      expect(item(first)).to include("state" => "held", "reason" => "gate", "detail" => {"step" => "s2"})
      expect(store.snapshot["paused"]).to be_nil

      decisions[0] = Workspace::WorkQueueLook::Decision.new(outcome: :unknown)
      row = pass.first
      expect(row).to include("outcome" => "held", "reason" => "gate")
      expect(actions(row)).to eq([["workflow approve", "run-1", "--step", "s2"]])

      decisions[0] = Workspace::WorkQueueLook::Decision.new(outcome: :going)
      expect(pass.first).to include("outcome" => "active", "id" => first)
      expect(item(first)["state"]).to eq("active")
    end

    it "ends a parked run's held row with the run's own actions and the workspace key" do
      first = enabled_queue.first
      pass
      run_store.add("id" => "run-1", "state" => "waiting", "workspace" => "app.wt",
        "parked" => {"expires_at" => (now + 60).iso8601})
      rows = pass
      expect(rows.first).to include("outcome" => "held", "id" => first, "reason" => "parked", "run_id" => "run-1", "workspace" => nil)
      expect(actions(rows.first)).to eq([["workflow resume", "r1"]])
    end
  end

  describe "the start's failure paths" do
    it "records launch_failed when the picked member's checkout is gone between pick and start" do
      flaky = double("member", workspace: "app", path: "/repo/app", kind: "worktree")
      allow(flaky).to receive(:exists).and_return(true, true, false)
      members.replace([flaky, worktree])
      first = enabled_queue.first
      rows = pass
      expect(rows).to eq([{"outcome" => "launch_failed", "id" => first, "kind" => "workflow", "workspace" => "app", "reason" => "destination_gone",
                           "run_id" => nil, "next_actions" => [{"action" => "work-queue history show", "args" => [first, "--project", "app"], "needs" => []},
                             {"action" => "work-queue resume", "args" => ["--project", "app"], "needs" => []}]}])
      expect(history.entries.first).to include("id" => first, "outcome" => "launch_failed", "reason" => "destination_gone")
      expect(store.snapshot["paused"]).to include("reason" => "launch_failed")
      expect(started).to be_empty
    end

    {Workspace::Error.new("no", code: "checkout_has_run") => "checkout_has_run", Workspace::Error.new("no") => "start_failed",
     Workspace::UsageError.new("no") => "usage_error"}.each do |error, reason|
      it "finishes the item launch_failed as #{reason} when its starter raises and made no run" do
        first = enabled_queue.first
        starters["workflow"] = ->(_item, **) { raise error }
        expect(pass.first).to include("outcome" => "launch_failed", "id" => first, "reason" => reason, "workspace" => "app")
        expect(store.snapshot["paused"]).to include("reason" => "launch_failed")
      end
    end

    it "records launch_failed for a kind with no starter" do
      starters.delete("workflow")
      first = enabled_queue.first
      rows = pass
      expect(rows.first).to include("outcome" => "launch_failed", "id" => first, "reason" => "unknown_kind", "workspace" => "app")
      expect(started).to be_empty
    end

    it "records the run a failed start made, and claim_lost when the claim no longer matches" do
      first = enabled_queue.first
      claim_item = nil
      starters["workflow"] = lambda do |item, **|
        claim_item = item
        store.transaction { |q| q.finish(item["id"], outcome: "skipped") }
        run_store.add("id" => "made", "state" => "running", "workspace" => "app")
        "made"
      end
      rows = pass
      expect(rows).to eq([{"outcome" => "claim_lost", "id" => first, "kind" => "workflow", "workspace" => "app", "reason" => "claim_lost", "run_id" => "made",
                           "next_actions" => [{"action" => "workflow status", "args" => ["made"], "needs" => []},
                             {"action" => "work-queue resume", "args" => ["--project", "app"], "needs" => []}]}])
      expect(store.snapshot["paused"]).to include("reason" => "claim_lost")
      expect(claim_item["state"]).to eq("starting")
    end
  end

  describe "the start branch" do
    let(:reads) { [] }
    let(:advance) do
      described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder, status: status, look: look,
        catalog: catalog, member_rule: member_rule, lock_namespace: lock_namespace, workflow_catalog: workflow_catalog, agent_running: agent_running,
        here: ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) },
        lock_names: lock_names, branch_of: ->(path) { store.snapshot && reads << path && "topic" }, clock: clock)
    end

    it "reads the picked member's checkout before the starter runs, with the lock free, and records it" do
      first = enabled_queue.first
      starters["workflow"] = lambda do |_item, **|
        expect(reads).to eq(["/repo/app"])
        "run-1"
      end
      pass
      expect(item(first)).to include("state" => "active", "start_branch" => "topic")
    end

    it "records the branch of a run a failed start still made" do
      first = enabled_queue.first
      starters["workflow"] = lambda do |item, workspace:, **|
        run_store.add("id" => "made", "state" => "running", "workspace" => workspace, "note" => "Started by work-queue item #{item["id"]} (claim #{item["claim"]}) in #{workspace}")
        raise Workspace::Error.new("typing failed", code: "error")
      end
      pass
      expect(item(first)).to include("start_branch" => "topic")
    end

    it "gives no start_branch when no reader is injected" do
      first = enabled_queue.first
      advance_without = described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder,
        status: status, look: look, catalog: catalog, member_rule: member_rule, lock_namespace: lock_namespace, workflow_catalog: workflow_catalog, agent_running: agent_running,
        here: ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) },
        lock_names: lock_names, clock: clock)
      advance_without.call(project: project, members: members)
      expect(item(first).keys).not_to include("start_branch")
    end
  end

  describe "an item with its own worktree" do
    let(:root) { member("app", "/repo/app", "main") }
    let(:members) { [root, worktree] }
    let(:chosen) { {"branch" => "fix-it-aaaa1111", "workspace" => "app.fix-it-aaaa1111", "path" => "/repo/app.fix-it-aaaa1111", "base" => "origin/main", "workflow" => "rpiv", "ref" => nil} }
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
      it "starts a #{kind} item from the picked member through the worktree start, with no start branch" do
        worktrees_start
        store.set_enabled(true)
        first = add(kind, worktree: true, target: "app.wt")
        branches = []
        rows = described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder, status: status, look: look,
          catalog: catalog, member_rule: member_rule, lock_namespace: lock_namespace, workflow_catalog: workflow_catalog, agent_running: agent_running,
          here: ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) },
          lock_names: lock_names, branch_of: ->(path) { branches << path && "topic" }, clock: clock).call(project: project, members: members)

        expect(rows).to eq([{"outcome" => "started", "id" => first, "kind" => kind, "workspace" => "app.wt", "reason" => nil, "run_id" => "wt-1",
                             "next_actions" => [{"action" => "workflow status", "args" => ["wt-1"], "needs" => []}], "checkout" => chosen}])
        expect(made.first).to include(checkout: have_attributes(workspace: "app.wt", path: "/repo/app.wt"),
          note: "Started by work-queue item #{first} (claim #{made.first[:item]["claim"]}) in app.wt")
        expect(item(first)).to include("state" => "active", "checkout" => chosen)
        expect(item(first)).not_to have_key("start_branch")
        expect(branches).to be_empty
        expect(started).to be_empty
      end
    end

    it "finishes a refused start launch_failed, with the checkout it had chosen, and pauses" do
      worktrees_start { raise Workspace::Error.new("the worktree could not be made", code: "start_refused") }
      first = enabled_queue(1, worktree: true).first

      expect(pass.first).to include("outcome" => "launch_failed", "id" => first, "reason" => "start_refused", "workspace" => "app", "checkout" => chosen)
      expect(history.entries.first).to include("outcome" => "launch_failed", "checkout" => chosen)
      expect(store.snapshot["paused"]["reason"]).to eq("launch_failed")
    end

    it "ends as claim_lost when the start found its claim gone" do
      allow(worktrees).to receive(:call) do
        store.transaction { |q| q.items.first["claim"] = "someone-else" }
        raise Workspace::Error.new("no longer claimed", code: "claim_lost")
      end
      first = enabled_queue(1, worktree: true).first

      expect(pass.first).to include("outcome" => "claim_lost", "id" => first, "run_id" => nil)
      expect(item(first)).to include("state" => "starting", "claim" => "someone-else")
    end

    it "takes a run the start made before it raised" do
      worktrees_start do |_item, note|
        run_store.add("id" => "landed", "state" => "running", "workspace" => "app.fix-it-aaaa1111", "note" => note)
        raise Workspace::Error.new("typing failed", code: "dispatch_failed")
      end
      first = enabled_queue(1, worktree: true).first

      expect(pass.first).to include("outcome" => "active", "id" => first, "run_id" => "landed", "checkout" => chosen)
      expect(store.snapshot["paused"]).to be_nil
    end

    it "waits for its run in the other workspace by id, and starts the next item when that ends" do
      worktrees_start
      first, second = enabled_queue(2, worktree: true)
      pass
      expect(pass).to contain_exactly(include("outcome" => "active", "id" => first, "run_id" => "wt-1"))

      run_store.add("id" => "wt-1", "state" => "completed", "workspace" => "app.fix-it-aaaa1111")
      expect(pass.map { |r| r.values_at("outcome", "id") }).to eq([["succeeded", first], ["started", second]])
    end

    it "requeues a start whose process died and starts it again in the same pass" do
      allow(lock_holder).to receive(:holder_alive?).and_return(false)
      worktrees_start
      enabled_queue(2, worktree: true)
      left_by_dead_holder

      rows = pass
      expect(rows.map { |r| r.values_at("outcome", "id", "reason", "workspace") }).to eq([["requeued", "aaaa1111", "interrupted", nil], ["started", "aaaa1111", nil, "app"]])
      expect(rows).to all(include("checkout" => chosen))
      expect(made.first[:item]).to include("checkout" => chosen)
      expect(store.snapshot["paused"]).to be_nil
    end

    it "requeues but starts nothing on a paused queue" do
      allow(lock_holder).to receive(:holder_alive?).and_return(false)
      enabled_queue(1, worktree: true)
      left_by_dead_holder
      store.pause("failed_check")

      expect(pass.map { |r| r.values_at("outcome", "reason") }).to eq([["requeued", "interrupted"], ["unchanged", "paused"]])
      expect(item("aaaa1111")).to include("state" => "queued", "checkout" => chosen)
    end

    it "ends the item interrupted and pauses once its starts are used up" do
      allow(lock_holder).to receive(:holder_alive?).and_return(false)
      enabled_queue(1, worktree: true)
      left_by_dead_holder(Workspace::WorkQueueStore::MAX_STARTS)

      expect(pass.map { |r| r.values_at("outcome", "reason") }).to eq([["interrupted", "interrupted"], ["unchanged", "paused"]])
    end
  end

  describe "a worktree made for an item" do
    let(:kept) { {"branch" => "fix-it-aaaa1111", "workspace" => "app.wt", "path" => "/repo/app.wt", "base" => "origin/main", "workflow" => "rpiv", "ref" => nil} }
    let(:agent_up) { %w[app app.wt] }

    # The first item, claimed and given the checkout, then either put back in the queue or finished into the history.
    def keep_checkout(finish: false)
      store.set_enabled(true)
      add(worktree: true, target: "gone")
      store.transaction do |q|
        claim = q.claim_next(claimed_by: {"pid" => Process.pid, "started" => "then"})["claim"]
        q.record_checkout("aaaa1111", claim: claim, checkout: kept)
        finish ? q.finish("aaaa1111", outcome: "failed", reason: "failed_check", claim: claim) : q.requeue("aaaa1111")
      end
    end

    [["a queued item", false], ["a finished item", true]].each do |name, finish|
      it "keeps an ordinary item out of the checkout of #{name}" do
        keep_checkout(finish: finish)
        add
        members.replace([worktree, main])
        rows = pass.select { |r| r["outcome"] == "started" }
        expect(rows.map { |r| r["workspace"] }).to eq(["app"])
      end

      it "leaves it queued as with no free member when only #{name}'s checkout is left" do
        keep_checkout(finish: finish)
        store.put_on_hold("aaaa1111") unless finish
        add
        members.replace([worktree])
        rows = pass.reject { |r| r["id"] == "aaaa1111" }
        expect(rows.map { |r| r.values_at("outcome", "reason") }).to include(["unchanged", "no_destination"])
        expect(started).to be_empty
      end

      it "still starts an item pinned to the checkout of #{name} by name" do
        keep_checkout(finish: finish)
        add(target: "app.wt")
        members.replace([main, worktree])
        expect(pass.select { |r| r["outcome"] == "started" }.map { |r| r["workspace"] }).to eq(["app.wt"])
      end
    end

    it "still starts an item with its own worktree from such a checkout, since the item does not run there" do
      keep_checkout(finish: true)
      second = add(worktree: true)
      members.replace([worktree])
      allow(worktrees).to receive(:call).and_return("wt-1")

      expect(pass.last).to include("outcome" => "started", "id" => second, "workspace" => "app.wt")
    end

    it "keeps the next item out of the checkout of one that fails in the same pass" do
      store.set_enabled(true)
      add(worktree: true, on_fail: "continue")
      add
      store.transaction do |q|
        claim = q.claim_next(claimed_by: {"pid" => Process.pid, "started" => "then"})["claim"]
        q.record_checkout("aaaa1111", claim: claim, checkout: kept)
        q.record_run("aaaa1111", claim: claim, run_id: "run-1")
      end
      run_store.add("id" => "run-1", "state" => "failed", "workspace" => "app.wt")
      members.replace([worktree, main])

      expect(pass.map { |r| r.values_at("outcome", "id", "workspace") }).to eq([["failed", "aaaa1111", nil], ["started", "bbbb2222", "app"]])
    end
  end

  describe "picking by needs" do
    let(:ids) { %w[aaaa1111 bbbb2222 cccc3333 dddd4444].each }
    let(:commit) { "a" * 40 }
    let(:checks) { [] }
    let(:between) { [] }
    let(:on_base) { [commit] }
    let(:problem) { nil }
    # The commits are looked for in the main checkout.
    let(:root) { member("app.main", "/repo/app", "main") }
    let(:main) { member("app", "/repo/app.topic", "worktree") }
    let(:branches) { {"/repo/app" => "main", "/repo/app.topic" => "topic", "/repo/app.wt" => "topic-wt"} }
    # Says what is on the default branch, after calling what +between+ holds.
    let(:merged_check) do
      lambda do |commits, path:, stamp:|
        checks << {commits: commits, path: path, stamp: stamp}
        between.each(&:call)
        Workspace::WorkQueueMergedCheck::Result.new(commits & on_base, problem)
      end
    end
    let(:advance) do
      described_class.new(store_factory: ->(_name) { store }, run_store: run_store, starters: starters, worktrees: worktrees, lock_holder: lock_holder, status: status, look: look,
        catalog: catalog, member_rule: member_rule, lock_namespace: lock_namespace, workflow_catalog: workflow_catalog, agent_running: agent_running,
        here: ->(member) { Workspace::Commands::WorkflowStart::Here.new(workspace: member.workspace, path: member.path, caller_pane: nil) },
        lock_names: lock_names, merged_check: merged_check, clock: clock)
    end

    def needing(id, level = "completed", **options)
      add(needs: [{"item" => id, "until" => level}], **options)
    end

    def finished(outcome = "succeeded", **options)
      id = add
      store.transaction { |queue| queue.finish(id, outcome: outcome, **options) }
      id
    end

    def end_run(state, **fields)
      run_store.add({"id" => "run-1", "state" => state, "workspace" => "app"}.merge(fields))
    end

    def told(rows) = rows.map { |row| row.values_at("outcome", "id", "workspace", "reason") }

    before { store.set_enabled(true) }

    it "starts an item in the pass that finishes the one it needs, past no check" do
      first = add
      second = needing(first)
      pass
      end_run("completed")
      expect(told(pass)).to eq([["succeeded", first, nil, nil], ["started", second, "app", nil]])
      expect(checks).to be_empty
    end

    it "leaves an item whose need failed and starts the next, without a pause" do
      first = add(on_fail: "continue")
      second = needing(first)
      third = add
      pass
      end_run("failed")
      expect(told(pass)).to eq([["failed", first, nil, "failed"], ["started", third, "app", nil]])
      expect(item(second)["state"]).to eq("queued")
      expect(store.snapshot["paused"]).to be_nil
    end

    it "gives the need's reason, not no_destination, for the first item that waits, and writes nothing" do
      failed = finished("failed")
      second = needing(failed)
      needing(second)
      agent_up.clear
      before = store.snapshot
      expect(pass).to eq([{"outcome" => "unchanged", "id" => second, "kind" => "workflow", "workspace" => nil, "reason" => "need_failed", "run_id" => nil, "next_actions" => [],
                           "blocked_by" => [{"item" => failed, "title" => "rpiv", "until" => "completed", "state" => "failed"}], "problem" => nil}])
      expect(store.snapshot).to eq(before)
      expect(started).to be_empty
    end

    it "starts a later item ahead of an earlier one that needs it" do
      first = add
      second = needing(first)
      store.move(second, top: true)
      expect(told(pass)).to eq([["started", first, "app", nil]])
      expect(item(second)["state"]).to eq("queued")
    end

    it "ends the pass at a ready item with no free member, past one that waits and before a later one that has a member" do
      needing(finished("failed"))
      third = add(target: "app")
      add(target: "app.wt")
      agent_up.delete("app")
      expect(told(pass)).to eq([["unchanged", third, nil, "no_destination"]])
      expect(started).to be_empty
    end

    it "passes over an item pinned to a member that is gone and starts a later ready one" do
      add(target: "gone")
      second = add
      expect(told(pass)).to eq([["started", second, "app", nil]])
    end

    it "looks for no commit of an item pinned to a member that is gone, and says no_destination when only such items are left" do
      second = needing(finished(commit: commit), "merged", target: "gone")
      expect(told(pass)).to eq([["unchanged", second, nil, "no_destination"]])
      expect(checks).to be_empty
    end

    it "starts the follower of a merge this pass finished before a later ready item, checking the project's path with the lock free" do
      first = add
      second = needing(first, "merged")
      third = add
      pass
      end_run("completed", "steps" => {"s1" => {"state" => "passed", "attempts" => [{"n" => 1, "ended_at" => now.iso8601, "head" => {"after" => commit}}]}})
      free = nil
      between << -> { File.open("#{store.path}.lock", File::RDWR | File::CREAT) { |file| free = file.flock(File::LOCK_EX | File::LOCK_NB) } }
      expect(told(pass)).to eq([["succeeded", first, nil, nil], ["started", second, "app", nil]])
      expect(checks).to eq([{commits: [commit], path: "/repo/app", stamp: "#{store.path}.fetched"}])
      expect(free).to eq(0)
      expect(item(second)["needs"].first["met_at"]).to eq("2026-11-20T12:00:00.000Z")
      expect(item(third)["state"]).to eq("queued")
    end

    it "says no_destination once for an item the check made ready when no member is free" do
      second = needing(finished(commit: commit), "merged")
      agent_up.clear
      expect(told(pass)).to eq([["unchanged", second, nil, "no_destination"]])
      expect(item(second)["needs"].first).to include("met_at")
    end

    context "when the commit is not on the default branch" do
      let(:on_base) { [] }
      let(:problem) { "Could not fetch from origin: no network" }

      it "starts a later ready item instead and leaves the need as it was" do
        second = needing(finished(commit: commit), "merged")
        third = add
        rows = pass
        expect(told(rows)).to eq([["started", third, "app", nil]])
        expect(rows.first.keys).not_to include("blocked_by", "problem")
        expect(item(second)["needs"].first.keys).not_to include("met_at")
      end

      it "says what it waits for and why the check could not look" do
        first = finished(commit: commit)
        second = needing(first, "merged")
        expect(pass).to contain_exactly(include("outcome" => "unchanged", "id" => second, "workspace" => nil, "reason" => "need_waiting", "problem" => problem,
          "blocked_by" => [{"item" => first, "title" => "rpiv", "until" => "merged", "state" => "not_merged", "commit" => commit}]))
        expect(store.snapshot["paused"]).to be_nil
      end
    end

    describe "a change between the rounds" do
      let!(:second) { needing(finished(commit: commit), "merged") }
      let!(:third) { add }

      it "starts nothing when another pass is starting an item" do
        between << -> { store.transaction { |queue| queue.claim_next(claimed_by: {"pid" => 1, "started" => "then"}) } }
        rows = pass
        expect(told(rows)).to eq([["unchanged", second, nil, "starting"]])
        expect(actions(rows.first)).to eq([["work-queue status", "--project", "app"]])
        expect(started).to be_empty
      end

      it "starts nothing when another pass has started an item, and reads no run of it" do
        between << lambda do
          store.transaction do |queue|
            claim = queue.claim_next(claimed_by: {"pid" => 1, "started" => "then"})["claim"]
            queue.record_run(second, claim: claim, run_id: "theirs")
          end
        end
        expect(pass).to contain_exactly(include("outcome" => "active", "id" => second, "workspace" => nil, "run_id" => "theirs"))
        expect(item(second)["state"]).to eq("active")
        expect(started).to be_empty
      end

      it "starts nothing when the queue was turned off" do
        between << -> { store.set_enabled(false) }
        expect(told(pass)).to eq([["unchanged", nil, nil, "disabled"]])
        expect(item(second)["needs"].first.keys).not_to include("met_at")
      end

      it "starts nothing when the queue was paused" do
        between << -> { store.pause("failed_check") }
        expect(told(pass)).to eq([["unchanged", nil, nil, "paused"]])
      end

      it "starts nothing when the queue reached its limit" do
        between << -> { store.transaction { |queue| queue.set_limits(max_runs: 1, max_tokens: nil) && queue.count_run("theirs", started_at: nil) } }
        expect(told(pass)).to eq([["unchanged", nil, nil, "queue_limit_reached"]])
      end

      it "starts in another member when a run began in the first" do
        between << -> { run_store.add("id" => "mine", "state" => "running", "workspace" => "app") }
        expect(told(pass)).to eq([["started", second, "app.wt", nil]])
      end

      it "starts the next ready item when the one it checked for was removed" do
        between << -> { store.remove([second]) }
        expect(told(pass)).to eq([["started", third, "app", nil]])
      end
    end

    it "reads each member's branch once when a merge check forces a second round" do
      second = needing(finished(commit: commit), "merged")
      expect(told(pass)).to eq([["started", second, "app", nil]])
      expect(checks.size).to eq(1)
      expect(branch_reads).to eq([["/repo/app.topic", true], ["/repo/app.wt", true]])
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

      it "reads it once for both the needs and the checkouts items left" do
        second = needing(finished)
        reads.clear
        expect(told(pass)).to eq([["started", second, "app", nil]])
        expect(reads).to eq([{prune: false}])
      end

      it "reads it at most once a round for the checkouts items left, however many items and members ask" do
        second = needing(finished(commit: commit), "merged")
        add
        add(target: "app.wt")
        between << -> { reads << :second_round }
        reads.clear
        expect(told(pass)).to eq([["started", second, "app", nil]])
        expect(reads).to eq([{prune: false}, :second_round, {prune: false}])
      end
    end
  end

  describe "the members an item may run in" do
    def told(rows) = rows.map { |row| row.values_at("outcome", "id", "workspace", "reason") }

    def worktree_starts
      allow(worktrees).to receive(:call) do |_queue, item, note:, **|
        run_store.add("id" => "wt-1", "state" => "running", "workspace" => "app.own-#{item["id"]}", "note" => note)
        "wt-1"
      end
    end

    # Finishes a first item that was given +workspace+ as the worktree of its own.
    def leave_worktree(workspace)
      add(worktree: true)
      store.transaction do |q|
        claim = q.claim_next(claimed_by: {"pid" => Process.pid, "started" => "then"})["claim"]
        q.record_checkout("aaaa1111", claim: claim, checkout: {"workspace" => workspace, "path" => "/repo/#{workspace}", "branch" => "fix-it"})
        q.finish("aaaa1111", outcome: "succeeded", claim: claim)
      end
    end

    before { store.set_enabled(true) }

    it "passes over the main checkout though it is free" do
      members.replace([root, worktree])
      first = add
      expect(told(pass)).to eq([["started", first, "app.wt", nil]])
    end

    it "passes over a member on the default branch and one with no branch" do
      branches["/repo/app"] = "main"
      first = add
      expect(told(pass)).to eq([["started", first, "app.wt", nil]])

      store.transaction { |q| q.finish(first, outcome: "cancelled") }
      run_store.archive("run-1")
      branches.delete("/repo/app.wt")
      second = add
      expect(told(pass)).to eq([["unchanged", second, nil, "no_destination"]])
    end

    it "still starts an item with a worktree of its own from the main checkout, and reads no branch for it" do
      worktree_starts
      first = add(worktree: true)
      expect(told(pass)).to eq([["started", first, "app.main", nil]])
      expect(branch_reads).to be_empty
    end

    it "still starts an item with a worktree of its own when the first one can run in no member" do
      worktree_starts
      leave_worktree("app.wt")
      members.replace([root, worktree])
      add
      third = add(worktree: true)
      expect(told(pass)).to eq([["started", third, "app.main", nil]])
    end

    it "starts the next item when one is pinned to a member that moved to the default branch" do
      branches["/repo/app"] = "main"
      add(target: "app")
      second = add
      expect(told(pass)).to eq([["started", second, "app.wt", nil]])
    end

    [false, true].each do |own|
      it "starts the next item when one #{"with a worktree of its own " if own}is pinned to a member whose directory is gone" do
        main.exists = false
        add(target: "app", worktree: own)
        second = add
        expect(told(pass)).to eq([["started", second, "app.wt", nil]])
      end
    end

    it "ends the pass at an item whose one member has no daemon, though a later item could start" do
      agent_up.delete("app")
      first = add(target: "app")
      add
      expect(told(pass)).to eq([["unchanged", first, nil, "no_destination"]])
    end

    describe "reading the branches" do
      it "reads each linked member once, with the queue's lock free" do
        add(target: "gone")
        add
        add
        expect(pass.last).to include("outcome" => "started")
        expect(branch_reads).to eq([["/repo/app", true], ["/repo/app.wt", true]])
      end

      it "reads only the member that a pinned item names" do
        add(target: "app.wt")
        pass
        expect(branch_reads).to eq([["/repo/app.wt", true]])
      end

      it "reads none while the queue is off, paused, on hold or busy with a going run" do
        first = add
        store.set_enabled(false)
        pass
        store.set_enabled(true)
        store.pause("failed_check")
        pass
        store.resume
        store.put_on_hold(first)
        pass
        expect(branch_reads).to be_empty

        store.release(first)
        add
        pass
        branch_reads.clear
        expect(pass.first).to include("outcome" => "active")
        expect(branch_reads).to be_empty
      end

      it "reads them before the lock in the pass after a run that ended, and starts the next item" do
        decisions[0] = Workspace::WorkQueueLook::Decision.new(outcome: :unknown)
        first, second = [add, add]
        pass
        run_store.add("id" => "run-1", "state" => "completed", "workspace" => "app")
        branch_reads.clear
        expect(told(pass)).to eq([["succeeded", first, nil, nil], ["started", second, "app", nil]])
        expect(branch_reads).to eq([["/repo/app", true], ["/repo/app.wt", true]])
      end

      it "reads under the lock only what an item added meanwhile needs" do
        add(target: "app.wt")
        after_read << -> { add(position: :top) }
        expect(pass.last).to include("outcome" => "started", "id" => "bbbb2222", "workspace" => "app")
        expect(branch_reads).to eq([["/repo/app.wt", true], ["/repo/app", false]])
      end
    end
  end

  it "leaves the per-workspace pass's rows without a workspace key" do
    ws_store = Workspace::WorkQueueStore.new(path: File.join(dir, "ws-queue.json"), history: history, clock: clock, id_generator: -> { ids.next })
    ws_store.set_enabled(true)
    ws_store.add(kind: "workflow", spec: {"workflow" => "rpiv"})
    checkout = Workspace::Commands::WorkflowStart::Here.new(workspace: "app", path: "/repo/app", caller_pane: nil)
    ws_advance = Workspace::WorkQueueAdvance.new(store_factory: ->(_name) { ws_store }, run_store: run_store, starters: starters, worktrees: worktrees,
      lock_holder: lock_holder, status: status, look: look, clock: clock)
    rows = ws_advance.call(workspace: "app", checkout: checkout)
    expect(rows.first).to include("outcome" => "started")
    expect(rows.first.keys).not_to include("workspace")
  end

  describe "an item on hold" do
    it "is passed over for the next one, and runs in its old place once released" do
      first, second, third = enabled_queue(3)
      store.put_on_hold(first)
      expect(pass.last).to include("outcome" => "started", "id" => second)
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
      expect(pass).to eq([{"outcome" => "unchanged", "id" => first, "kind" => "workflow", "workspace" => nil, "reason" => "on_hold", "run_id" => nil,
                           "next_actions" => [Workspace::NextAction.build("work-queue release", first, "--project", "app")]}])
      expect(started).to be_empty
    end

    it "does not pause a queue at its limit when every item is on hold" do
      first = enabled_queue.first
      store.put_on_hold(first)
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) && q.count_run("run-x", started_at: nil) }
      expect(pass.first).to include("reason" => "on_hold")
      expect(store.snapshot["paused"]).to be_nil
    end
  end
end
