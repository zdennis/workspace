require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::InboxDerived do
  let(:tmpdir) { Dir.mktmpdir("ws-inbox-derived") }
  let(:now) { Time.utc(2026, 10, 16, 12, 0, 0) }
  let(:error_output) { StringIO.new }

  after { FileUtils.remove_entry(tmpdir) if File.directory?(tmpdir) }

  let(:ask_store_for) do
    dir = tmpdir
    ->(workspace, sink = StringIO.new) { Workspace::AskStore.new(path: File.join(dir, "asks", workspace, "asks.json"), error_output: sink) }
  end

  def pane(id, state, since: "2026-10-16T11:50:00Z", message: nil)
    {"pane_id" => id, "index" => 1, "kind" => "claude", "title" => "Claude Code", "state" => state, "state_since" => since,
     "waiting_message" => message, "agents" => []}
  end

  # Mirrors AgentSnapshotClient#fetch: a Hash reply, or Unavailable with its reason.
  let(:daemon_replies) do
    {
      "api" => {"workspace" => "api", "panes" => [pane("%1", "working")]},
      "api.worktree-a" => {"workspace" => "api-wt-a", "panes" => [pane("%5", "waiting", message: "Allow Bash?"), pane("%6", "idle")]},
      "api.worktree-b" => {"workspace" => "api-wt-b", "panes" => []},
      "api.worktree-c" => Workspace::AgentSnapshotClient::Unavailable.new("none", reason: :no_daemon)
    }
  end
  let(:fetch_calls) { Queue.new }
  let(:snapshot_client) do
    table = daemon_replies
    calls = fetch_calls
    Class.new do
      define_method(:fetch) do |name, timeout: nil|
        calls << [name, timeout]
        reply = table.fetch(name)
        raise reply if reply.is_a?(Exception)
        reply
      end
    end.new
  end

  let(:tmux_sessions) { %w[api api-wt-a api-wt-b] }
  let(:tmux) do
    table = tmux_sessions
    Class.new do
      define_method(:sessions) do |strict: false|
        raise table if table.is_a?(Exception)
        table
      end
      define_method(:session_name_for) { |name| name.sub(".worktree-", "-wt-") }
      define_method(:custom_socket_option) { |_name| nil }
    end.new
  end

  let(:plan_paths) { Hash.new { |_, name| File.join(tmpdir, "notes", name, "IMPLEMENTATION_PLAN.md") } }
  let(:plan) do
    table = plan_paths
    Class.new do
      define_method(:path_for) do |name|
        value = table[name]
        raise value if value.is_a?(Exception)
        value
      end
    end.new
  end
  let(:plan_state) { Workspace::PlanState.new(clock: -> { now }) }
  let(:plan_config) { Class.new { define_method(:stall_seconds_for) { |_name| 300 } }.new }

  def write_plan(workspace, text)
    path = plan_paths[workspace]
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
    path
  end

  let(:blocked_plan) do
    <<~MD
      ---
      plan: 1
      title: Ship it
      status: active
      ---
      # Ship it

      ## Tasks

      - [x] T1 First
      - [!] T2 Waiting on access
    MD
  end

  # Mirrors WorkflowStatus#runs: {"runs" => [...], "warnings" => [strings]}.
  def workflow_run(id, workspace:, code:, kind:, gate: "waiting", step: "plan", since: "2026-10-16T11:30:00Z")
    {"id" => id, "workflow" => "rpiv", "title" => "Fix login", "workspace" => workspace, "project" => "api", "state" => "waiting",
     "current" => {"step" => step, "attempt" => 1, "state" => "passed",
                   "reason" => {"code" => code, "since" => since, "details" => {"kind" => kind, "step" => step}, "actions" => []},
                   "flags" => []},
     "steps" => [{"id" => "research", "title" => "Research", "state" => "passed", "attempts" => 1, "gate" => nil},
       {"id" => step, "title" => "Plan", "state" => "passed", "attempts" => 1, "gate" => gate}]}
  end
  let(:workflow_reply) do
    {"runs" => [workflow_run("r-gate", workspace: "api.worktree-c", code: "waiting_you", kind: "gate"),
      workflow_run("r-prompt", workspace: "api.worktree-c", code: "waiting_you", kind: "prompt"),
      workflow_run("r-lock", workspace: "api.worktree-c", code: "waiting_lock", kind: nil),
      workflow_run("r-other", workspace: "elsewhere", code: "waiting_you", kind: "gate")],
     "warnings" => []}
  end
  let(:needs_me) { Workspace::WorkflowNeedsMe.new(clock: -> { now }) }
  let(:workflow_status) do
    reply = workflow_reply
    Class.new do
      define_method(:runs) do |workspace: nil, all: false|
        raise reply if reply.is_a?(Exception)
        reply
      end
    end.new
  end

  let(:lock_dir) { File.join(tmpdir, "locks", "api-0123") }
  let(:lock_namespace) do
    dir = lock_dir
    Class.new { define_method(:resolve) { |cwd:| {key: "/src/api/.git", display: "api", dir: dir} } }.new
  end

  def holder(**extra)
    {"kind" => "agent", "pid" => 4411, "started" => "x", "pane" => "%12", "worktree" => "api.worktree-a", "task" => nil,
     "acquired_at" => "2026-10-16T10:00:00Z", "idle_since" => nil, "stale" => false}.merge(extra.transform_keys(&:to_s))
  end

  def waiter(stale: false)
    {"waiter_pid" => 5120, "waiter_started" => "y", "agent_pid" => 4502, "pane" => "%13", "worktree" => "api.worktree-b",
     "task" => nil, "enqueued_at" => "2026-10-16T10:05:00Z", "stale" => stale}
  end

  # Mirrors LockStore#status: name => {"holder", "queue"}, each record annotated with `stale`.
  let(:lock_entries) do
    {
      "edit" => {"holder" => holder(stale: true), "queue" => [waiter]},
      "nobody-waits" => {"holder" => holder(stale: true), "queue" => [waiter(stale: true)]},
      "free" => {"holder" => nil, "queue" => []},
      "being-cleared" => {"holder" => holder(stale: true, clearing: {"pid" => 1, "started" => "z"}), "queue" => [waiter]},
      "idle-agent" => {"holder" => holder(idle_since: now.to_i - 301, acquired_at: "2026-10-16T09:00:00Z"), "queue" => [waiter]},
      "idle-briefly" => {"holder" => holder(idle_since: now.to_i - 10), "queue" => [waiter]},
      "devenv" => {"holder" => holder(kind: "process", idle_since: now.to_i - 9999), "queue" => [waiter]}
    }
  end
  let(:lock_store_for) do
    entries = lock_entries
    ->(_dir) do
      Class.new do
        define_method(:status) do |name = nil|
          raise entries if entries.is_a?(Exception)
          entries
        end
      end.new
    end
  end
  let(:lock_config) { Class.new { define_method(:idle_grace_for) { |_name| 300 } }.new }

  let(:project) do
    Workspace::ProjectCatalog::Project.new(name: "api", id: "/src/api/.git", path: "/src/api", vcs: "git", members: [])
  end
  let(:workspaces) { %w[api api.worktree-a api.worktree-b api.worktree-c] }

  subject(:derived) do
    described_class.new(snapshot_client: snapshot_client, tmux: tmux, ask_store_for: ask_store_for, plan: plan, plan_state: plan_state,
      plan_config: plan_config, workflow_status: workflow_status, needs_me: needs_me, lock_namespace: lock_namespace, lock_store_for: lock_store_for,
      lock_config: lock_config, clock: -> { now }, agent_timeout: 0.25)
  end

  def read(**opts)
    derived.rows(workspaces: workspaces, projects: [project], **opts)
  end

  before { FileUtils.mkdir_p(lock_dir) }

  context "with one of each source waiting on a person" do
    let(:lock_entries) { {"edit" => {"holder" => holder(stale: true), "queue" => [waiter]}} }
    let!(:ask) { ask_store_for.call("api").add(question: "Which port?", default: "3000", pane: "%1") }
    let!(:plan_path) { write_plan("api.worktree-b", blocked_plan) }

    it "has one row per source with the Design ids and fingerprints" do
      result = read
      sha = Digest::SHA1.hexdigest("/src/api/.git")[0, 12]

      expect(result[:rows].map { |row| [row["id"], row["fingerprint"]] }).to contain_exactly(
        ["ask:api:#{ask["id"]}", ask["asked_at"]],
        ["pane:waiting:api.worktree-a:%5", "2026-10-16T11:50:00Z"],
        ["plan:blocked:api.worktree-b", File.mtime(plan_path).utc.iso8601],
        ["workflow:waiting_you:r-gate", "plan:2026-10-16T11:30:00Z"],
        ["lock:stale:#{sha}:edit", "2026-10-16T10:00:00Z"]
      )
      expect(result[:rows]).to all(include("derived" => true, "state" => "open", "type" => "alert"))
      expect(result[:warnings]).to eq([])
    end

    it "gives each row its scope, title, links and time" do
      rows = read[:rows].to_h { |row| [row["kind"], row] }

      expect(rows["ask"]).to include("scope" => {"kind" => "workspace", "key" => "api", "name" => "api"}, "title" => "Which port?",
        "updated_at" => ask["asked_at"])
      expect(rows["ask"]["links"]).to include("pane" => "%1")
      expect(rows["pane_waiting"]).to include("body" => "Allow Bash?", "links" => a_hash_including("pane" => "%5"))
      expect(rows["plan_blocked"]).to include("title" => "Plan blocked in api.worktree-b", "body" => "Ship it")
      expect(rows["workflow_waiting_you"]).to include("scope" => a_hash_including("key" => "api.worktree-c"),
        "links" => a_hash_including("run_id" => "r-gate", "step" => a_kind_of(String), "attempt" => a_kind_of(Integer)))
      expect(rows["lock_stale"]).to include("scope" => {"kind" => "project", "key" => "/src/api/.git", "name" => "api"},
        "links" => a_hash_including("pane" => "%12"))
    end

    it "leaves out a waiting pane of a review window" do
      daemon_replies["api.worktree-a"]["panes"] << pane("%9", "waiting", message: "Allow Write?").merge("window" => 1, "review" => "r:plan:1")

      expect(read[:rows].select { |row| row["kind"] == "pane_waiting" }.map { |row| row["links"]["pane"] }).to eq(["%5"])
    end

    it "leaves out the waiting row of a pane with an open permission item, and only that pane" do
      keys = ["permission:api.worktree-a:%5:main", "permission:api.worktree-a:%50:main", "permission:other:%5:main"]
      expect(read(open_keys: keys)[:rows].map { |row| row["kind"] }).not_to include("pane_waiting")
      expect(read(open_keys: ["permission:api.worktree-a:%6:main"])[:rows].map { |row| row["kind"] }).to include("pane_waiting")
    end

    it "hides the row for the key PermissionEscalationDesk writes, so the two formats cannot drift" do
      store = Workspace::InboxStore.new(path: File.join(tmpdir, "esc.json"), scope: "workspace:api.worktree-a", error_output: StringIO.new)
      policy = instance_double(Workspace::PermissionPolicyConfig, configured?: true)
      desk = Workspace::PermissionEscalationDesk.new(inbox_store: store, policy_config: policy, workspace: "api.worktree-a", project: "api",
        monitor: nil, clock: -> { now })
      desk.session_event({"event" => "permission_request", "pane_id" => "%5", "decision" => "ask", "tool" => "Bash", "input" => "ls"})
      keys = store.list.map { |item| item["dedupe_key"] }
      expect(keys).not_to be_empty

      expect(read(open_keys: keys)[:rows].map { |row| row["kind"] }).not_to include("pane_waiting")
      expect(read[:rows].map { |row| row["kind"] }).to include("pane_waiting")
    end

    it "leaves out an ask once it is withdrawn" do
      ask_store_for.call("api").withdraw(ask["id"])

      expect(read[:rows].map { |row| row["kind"] }).not_to include("ask")
    end

    it "reads the daemons in parallel, each with its own timeout, and skips a stopped workspace's" do
      read
      calls = []
      calls << fetch_calls.pop until fetch_calls.empty?

      expect(calls).to contain_exactly(["api", 0.25], ["api.worktree-a", 0.25], ["api.worktree-b", 0.25])
    end

    it "has every daemon read in flight at once" do
      arrived = Queue.new
      release = Queue.new
      gate = Class.new do
        define_method(:fetch) do |name, timeout: nil|
          arrived << name
          release.pop(timeout: 2) || raise(Workspace::AgentSnapshotClient::Unavailable.new("serial", reason: :timeout))
          {"panes" => []}
        end
      end.new
      reader = described_class.new(snapshot_client: gate, tmux: tmux, ask_store_for: ask_store_for, plan: plan, plan_state: plan_state,
        plan_config: plan_config, workflow_status: workflow_status, needs_me: needs_me, lock_namespace: lock_namespace, lock_store_for: lock_store_for,
        lock_config: lock_config, clock: -> { now })
      opener = Thread.new do
        3.times { arrived.pop(timeout: 2) }
        3.times { release << true }
      end

      result = reader.rows(workspaces: workspaces, projects: [])
      opener.join

      expect(result[:warnings].map { |w| w["code"] }).not_to include("daemons_unavailable")
    end

    context "when a daemon times out" do
      let(:daemon_replies) do
        super().merge("api.worktree-a" => Workspace::AgentSnapshotClient::Unavailable.new("slow", reason: :timeout))
      end

      it "warns daemons_unavailable and leaves that workspace's panes out" do
        result = read

        expect(result[:rows].map { |row| row["kind"] }).to contain_exactly("ask", "plan_blocked", "workflow_waiting_you", "lock_stale")
        expect(result[:warnings]).to contain_exactly(a_hash_including("code" => "daemons_unavailable", "workspace" => "api.worktree-a"))
        expect(result[:warnings].first["message"]).to include("timeout")
      end
    end
  end

  it "reads nothing when there is nothing to read" do
    tmux_reads = 0
    allow(tmux).to receive(:sessions) { tmux_reads += 1 }

    expect(derived.rows(workspaces: [], projects: [])).to eq(rows: [], warnings: [])
    expect(fetch_calls).to be_empty
    expect(tmux_reads).to eq(0)
  end

  describe "plans" do
    it "counts a stalled plan (owner pane idle past plan.stall_seconds)" do
      write_plan("api.worktree-a", blocked_plan.sub("status: active", "status: active\nowner_pane: \"%6\"").sub("[!] T2", "[ ] T2"))
      daemon_replies["api.worktree-a"]["panes"][1]["state_since"] = "2026-10-16T11:00:00Z"

      row = read[:rows].find { |r| r["kind"] == "plan_stalled" }

      expect(row).to include("id" => "plan:stalled:api.worktree-a", "links" => a_hash_including("plan_task" => "T2"))
    end

    it "leaves out a plan that is waiting, working, idle or done, and one blocked while a question is open" do
      write_plan("api", blocked_plan)
      ask_store_for.call("api").add(question: "Which port?", default: "3000")
      write_plan("api.worktree-c", blocked_plan.sub("[!] T2", "[x] T2"))

      expect(read[:rows].map { |r| r["kind"] }).not_to include("plan_blocked", "plan_stalled")
    end

    it "warns plan_unreadable when a plan can't be located" do
      plan_paths["api.worktree-b"] = Workspace::Error.new("notes.dir is not readable")

      result = read

      expect(result[:warnings]).to include(a_hash_including("code" => "plan_unreadable", "workspace" => "api.worktree-b"))
    end
  end

  describe "questions" do
    it "warns questions_unreadable and adds no question rows when the store raises" do
      broken = ->(_workspace, _sink) { raise Workspace::Error, "locked out" }
      reader = described_class.new(snapshot_client: snapshot_client, tmux: tmux, ask_store_for: broken, plan: plan,
        plan_state: plan_state, plan_config: plan_config, workflow_status: workflow_status, needs_me: needs_me, lock_namespace: lock_namespace,
        lock_store_for: lock_store_for, lock_config: lock_config, clock: -> { now })

      result = reader.rows(workspaces: ["api"], projects: [])

      expect(result[:rows].map { |r| r["kind"] }).not_to include("ask")
      expect(result[:warnings]).to include(a_hash_including("code" => "questions_unreadable", "workspace" => "api"))
    end

    it "warns questions_unreadable when the store file is not valid JSON, rather than reading it as empty" do
      path = File.join(tmpdir, "asks", "api", "asks.json")
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "{not json")

      result = read

      expect(result[:rows].map { |r| r["kind"] }).not_to include("ask")
      expect(result[:warnings]).to include(a_hash_including("code" => "questions_unreadable", "workspace" => "api"))
    end

    it "keeps a long or multi-line question's title to one line of 200 characters" do
      ask_store_for.call("api").add(question: "#{"x" * 300}\nsecond line", default: "no")

      row = read[:rows].find { |r| r["kind"] == "ask" }

      expect(row["title"]).to eq("#{"x" * 197}...")
      expect(row["body"]).to include("second line")
    end
  end

  describe "workflow gates" do
    it "counts only a gate still waiting, in the workspaces read" do
      expect(read[:rows].select { |r| r["kind"] == "workflow_waiting_you" }.map { |r| r["id"] }).to eq(["workflow:waiting_you:r-gate"])
    end

    it "skips a gate whose step's own gate is no longer waiting" do
      workflow_reply["runs"] = [workflow_run("r-gate", workspace: "api.worktree-c", code: "waiting_you", kind: "gate", gate: "approved")]

      expect(read[:rows].map { |r| r["kind"] }).not_to include("workflow_waiting_you")
    end

    it "passes the workflow warnings on and warns workflow_unreadable when the runs can't be read" do
      workflow_reply["warnings"] = ["The run file /x.json can't be read"]
      expect(read[:warnings]).to include({"code" => "workflow_unreadable", "message" => "The run file /x.json can't be read"})
    end

    context "when WorkflowStatus raises" do
      let(:workflow_reply) { Workspace::Error.new("runs dir unreadable") }

      it "warns workflow_unreadable and adds no workflow rows" do
        result = read

        expect(result[:rows].map { |r| r["kind"] }).not_to include("workflow_waiting_you")
        expect(result[:warnings]).to include(a_hash_including("code" => "workflow_unreadable"))
      end
    end
  end

  describe "failed checks, lock waits and stalls" do
    def attention
      read[:rows].select { |r| r["kind"].start_with?("workflow_") && !%w[workflow_waiting_you workflow_undelivered].include?(r["kind"]) }
    end

    def failed_run(id, since: "2026-10-16T11:00:00Z", attempt: 1)
      run = workflow_run(id, workspace: "api.worktree-c", code: "failed_check", kind: nil, since: since)
      run["current"]["attempt"] = attempt
      run["current"]["reason"]["details"] = {"code" => "tests_failed"}
      run["current"]["reason"]["actions"] = [{"action" => "workflow resume", "args" => [id], "needs" => []}]
      run
    end

    def stuck_run(id, code: "stalled", cause: "no_output", since: "2026-10-16T11:10:00Z")
      run = workflow_run(id, workspace: "api.worktree-c", code: "x", kind: nil)
      run["state"] = "running"
      run["current"].delete("reason")
      run["current"]["stuck"] = {"code" => code, "cause" => cause, "since" => since,
                                 "actions" => [{"action" => "workflow resume", "args" => [id], "needs" => []}]}
      run
    end

    it "says in the body of a stalled row that the agent looks hung, for the cursor's step and for a fan_out sibling" do
      run = stuck_run("r-1", cause: "turn_stuck")
      run["current"]["stuck"].merge!("pane" => "%5", "turn_stuck_state" => "standing")
      sibling = stuck_run("r-2")
      hang = run["current"]["stuck"]
      sibling["current"].delete("stuck")
      sibling["steps"] << {"id" => "lint", "state" => "running", "group" => "checks", "attempt" => 1, "flags" => [], "stuck" => hang}
      workflow_reply["runs"] = [run, sibling]

      expect(attention.map { |r| [r["title"], r["body"]] }).to contain_exactly(
        *%w[plan lint].map do |step|
          ["Workflow Fix login: step #{step} stalled (turn_stuck)", "Pane %5's agent was recorded as hung at 2026-10-16T11:10:00Z. The agent daemon has no current reading of the pane " \
            "and may have restarted. #{Workspace::WorkflowStatus::HUNG_FIX}"]
        end
      )
    end

    it "says in the body that a live park is carried out by itself, naming no resume" do
      run = stuck_run("r-1", cause: "turn_stuck")
      run["current"]["stuck"].merge!("pane" => "%5", "turn_stuck_state" => "hung")
      run["current"]["parked"] = {"pane" => "%5", "from" => "plan", "requested_at" => "2026-10-16T11:00:00Z", "expires_at" => "2026-10-16T13:00:00Z"}
      workflow_reply["runs"] = [run]

      expect(attention.map { |r| r["body"] }).to eq(["Pane %5's agent looks hung since 2026-10-16T11:10:00Z. #{Workspace::WorkflowStatus::PARKED_HUNG_FIX}"])
    end

    it "adds a row for a failed check with the suggestion in the body" do
      workflow_reply["runs"] = [failed_run("r-1")]

      expect(attention).to contain_exactly(a_hash_including(
        "id" => "workflow:failed_check:r-1", "kind" => "workflow_failed_check", "derived" => true, "state" => "open",
        "fingerprint" => "plan:1:2026-10-16T11:00:00Z", "title" => "Workflow Fix login: the check of step plan failed (tests_failed)",
        "body" => nil, "created_at" => "2026-10-16T11:00:00Z",
        "links" => a_hash_including("run_id" => "r-1", "step" => "plan", "attempt" => 1,
          "next_action" => Workspace::NextAction.build("workflow resume", "r-1"))
      ))
    end

    it "adds the repeat to the title and leaves the id and fingerprint alone" do
      run = failed_run("r-1")
      run["current"]["reason"]["details"].merge!("repeated" => true, "repeated_attempts" => [{"attempt" => 1}, {"attempt" => 2}])
      workflow_reply["runs"] = [run]

      expect(attention).to contain_exactly(a_hash_including(
        "id" => "workflow:failed_check:r-1", "fingerprint" => "plan:1:2026-10-16T11:00:00Z",
        "title" => "Workflow Fix login: the check of step plan failed (tests_failed): the same failure twice"
      ))
    end

    it "adds a row for a run held by its token budget, with the --extra-tokens it needs as data" do
      run = workflow_run("r-1", workspace: "api.worktree-c", code: "budget_spent", kind: "budget")
      need = {"name" => "extra_tokens", "flag" => "--extra-tokens", "min" => 501, "suggested" => 100_000}
      run["current"]["reason"]["actions"] = [{"action" => "workflow resume", "args" => ["r-1"], "needs" => [need]}]
      workflow_reply["runs"] = [run]

      expect(attention).to contain_exactly(a_hash_including(
        "id" => "workflow:budget_spent:r-1", "kind" => "workflow_budget_spent", "title" => "Workflow Fix login: step plan was not started, the token budget is used",
        "body" => nil, "links" => a_hash_including("run_id" => "r-1", "next_action" => {"action" => "workflow resume", "args" => ["r-1"], "needs" => [need]})
      ))
    end

    it "adds a row for a run held by its timeout" do
      run = workflow_run("r-1", workspace: "api.worktree-c", code: "run_timed_out", kind: "timeout")
      workflow_reply["runs"] = [run]

      expect(attention).to contain_exactly(a_hash_including(
        "id" => "workflow:run_timed_out:r-1", "kind" => "workflow_run_timed_out", "title" => "Workflow Fix login: step plan was not started, the run's time limit is used"
      ))
    end

    it "keeps command text out of the title and body, and escapes run text in the title" do
      run = failed_run("r-1")
      run["title"] = "x\e[31m; rm -rf ~\nsecond"
      run["current"]["reason"]["actions"] = [{"action" => "workflow resume", "args" => ["r-1", "--from", "a; b\n"], "needs" => [{"name" => "extra_attempts", "flag" => "--extra-attempts", "min" => 2}]}]
      workflow_reply["runs"] = [run]

      row = attention.first
      expect(row["title"]).not_to match(/[\e\n]/)
      expect(row["body"]).to be_nil
      expect(row["links"]["next_action"]["needs"]).to eq([{"name" => "extra_attempts", "flag" => "--extra-attempts", "min" => 2}])
    end

    it "gives a new fingerprint when only the attempt changes" do
      workflow_reply["runs"] = [failed_run("r-1", attempt: 1)]
      first = attention.first["fingerprint"]
      workflow_reply["runs"] = [failed_run("r-1", attempt: 2)]

      expect(attention.first["fingerprint"]).not_to eq(first)
    end

    it "adds no row for a lock wait with no since" do
      run = workflow_run("r-1", workspace: "api.worktree-c", code: "waiting_lock", kind: nil)
      run["current"]["reason"].delete("since")
      workflow_reply["runs"] = [run]

      expect(attention).to be_empty
    end

    it "reads a stored run with no current, title or attempt without failing" do
      bare = {"id" => "r-9", "workflow" => "rpiv", "workspace" => "api.worktree-c", "state" => "running"}
      stuck = stuck_run("r-8")
      stuck.delete("title")
      stuck["current"].delete("attempt")
      workflow_reply["runs"] = [bare, stuck]

      result = read
      expect(result[:warnings]).to be_empty
      expect(result[:rows].map { |r| r["id"] }).to include("workflow:stalled:r-8")
    end

    it "gives a new failure of the same run a new fingerprint" do
      workflow_reply["runs"] = [failed_run("r-1")]
      first = attention.first["fingerprint"]
      workflow_reply["runs"] = [failed_run("r-1", since: "2026-10-16T11:20:00Z", attempt: 2)]

      expect(attention.first["fingerprint"]).not_to eq(first)
    end

    it "adds a lock wait row only past the thirty minutes WorkflowNeedsMe uses" do
      workflow_reply["runs"] = [workflow_run("r-1", workspace: "api.worktree-c", code: "waiting_lock", kind: nil, since: "2026-10-16T11:30:00Z")]
      expect(attention).to be_empty

      workflow_reply["runs"] = [workflow_run("r-1", workspace: "api.worktree-c", code: "waiting_lock", kind: nil, since: "2026-10-16T11:29:00Z")]
      expect(attention.map { |r| r["id"] }).to eq(["workflow:waiting_lock:r-1"])
    end

    it "adds rows for a stalled run and an idle run" do
      workflow_reply["runs"] = [stuck_run("r-1"), stuck_run("r-2", code: "idle")]

      expect(attention.map { |r| [r["id"], r["kind"]] }).to contain_exactly(
        ["workflow:stalled:r-1", "workflow_stalled"], ["workflow:idle:r-2", "workflow_idle"]
      )
    end

    it "adds a stalled row for a run whose agent turn failed on an API error" do
      workflow_reply["runs"] = [stuck_run("r-1", cause: "turn_failed")]

      expect(attention.map { |r| [r["id"], r["kind"]] }).to eq([["workflow:stalled:r-1", "workflow_stalled"]])
    end

    it "leaves a run in another workspace, a finished run and a gate to their own rows" do
      finished = failed_run("r-3").merge("state" => "completed")
      workflow_reply["runs"] = [failed_run("r-1").merge("workspace" => "elsewhere"), finished,
        workflow_run("r-4", workspace: "api.worktree-c", code: "waiting_you", kind: "gate")]

      expect(attention).to be_empty
      expect(read[:rows].map { |r| r["id"] }).to include("workflow:waiting_you:r-4")
    end

    it "gives one row for a run, never a second for its gate, undelivered or prompt reason" do
      workflow_reply["runs"] = [failed_run("r-1")]

      expect(read[:rows].count { |r| r.dig("links", "run_id") == "r-1" }).to eq(1)
    end

    it "warns workflow_unreadable and still shows the gates when the rule can't read a run" do
      broken = Class.new { def rows(_runs) = raise("odd run") }.new
      reader = described_class.new(snapshot_client: snapshot_client, tmux: tmux, ask_store_for: ask_store_for, plan: plan,
        plan_state: plan_state, plan_config: plan_config, workflow_status: workflow_status, needs_me: broken,
        lock_namespace: lock_namespace, lock_store_for: lock_store_for, lock_config: lock_config, clock: -> { now })

      result = reader.rows(workspaces: workspaces, projects: [])

      expect(result[:warnings]).to include(a_hash_including("code" => "workflow_unreadable"))
      expect(result[:rows].map { |r| r["id"] }).to include("workflow:waiting_you:r-gate")
    end
  end

  describe "undelivered workflow steps" do
    def dispatch_run(id, code:, error: "not_started", since: "2026-10-16T11:00:00Z", message: "The line did not reach the agent.")
      run = workflow_run(id, workspace: "api.worktree-c", code: code, kind: "dispatch", since: since)
      run["current"]["reason"]["details"].merge!("error" => error, "message" => message)
      run
    end

    def undelivered
      read[:rows].select { |r| r["kind"] == "workflow_undelivered" }
    end

    it "adds a row for a waiting_you dispatch reason" do
      workflow_reply["runs"] = [dispatch_run("r-1", code: "waiting_you")]

      expect(undelivered).to contain_exactly(a_hash_including(
        "id" => "workflow:undelivered:r-1", "derived" => true, "state" => "open", "fingerprint" => "plan:2026-10-16T11:00:00Z",
        "title" => "Workflow Fix login: step plan was not started", "body" => "The line did not reach the agent.",
        "created_at" => "2026-10-16T11:00:00Z",
        "scope" => a_hash_including("kind" => "workspace", "key" => "api.worktree-c"),
        "links" => a_hash_including("run_id" => "r-1", "step" => "plan", "attempt" => 1)
      ))
    end

    describe "in a pane whose agent looks hung" do
      let(:words) { "Pane %5's agent looks hung since 2026-10-16T10:30:00Z, so the step's line was not typed. #{Workspace::WorkflowStatus::HUNG_FIX}" }

      def hung_run(error, message, **details)
        run = dispatch_run("r-1", code: "waiting_you", error: error, message: message)
        run["current"]["reason"]["details"].merge!({"pane" => "%5", "turn_stuck" => true, "turn_stuck_since" => "2026-10-16T10:30:00Z", "turn_stuck_state" => "hung"}.merge(details.transform_keys(&:to_s)))
        run
      end

      it "leads the body with the hang, then the stored message" do
        workflow_reply["runs"] = [hung_run("clear_not_confirmed", "The /clear did not land.")]

        expect(undelivered.map { |r| r["body"] }).to eq(["#{words} The /clear did not land."])
      end

      it "says the hang once when the stored message says it too" do
        workflow_reply["runs"] = [hung_run("pane_busy", "the agent in pane %5 looks hung", reason: "turn_stuck")]

        expect(undelivered.map { |r| r["body"] }).to eq([words])
      end
    end

    it "adds a row for the stored pane_gone of an undelivered line" do
      workflow_reply["runs"] = [dispatch_run("r-1", code: "pane_gone", error: "pane_gone")]

      expect(undelivered.map { |r| r["id"] }).to eq(["workflow:undelivered:r-1"])
    end

    it "adds a row for a parked_timeout past its expiry" do
      workflow_reply["runs"] = [dispatch_run("r-1", code: "waiting_you", error: "parked_timeout")]

      expect(undelivered.size).to eq(1)
    end

    it "adds no row for a pane_gone status worked out itself (no kind), a pane_busy wait or a gate" do
      workflow_reply["runs"] = [workflow_run("r-1", workspace: "api.worktree-c", code: "pane_gone", kind: nil),
        dispatch_run("r-2", code: "pane_busy"), workflow_run("r-3", workspace: "api.worktree-c", code: "waiting_you", kind: "gate")]

      expect(undelivered).to be_empty
      expect(read[:rows].map { |r| r["id"] }).to include("workflow:waiting_you:r-3")
    end

    it "changes the fingerprint with since" do
      workflow_reply["runs"] = [dispatch_run("r-1", code: "waiting_you", since: "2026-10-16T11:00:00Z")]
      first = undelivered.first["fingerprint"]
      workflow_reply["runs"] = [dispatch_run("r-1", code: "waiting_you", since: "2026-10-16T11:30:00Z")]

      expect(undelivered.first["fingerprint"]).not_to eq(first)
    end

    it "adds no row for a run in another workspace" do
      workflow_reply["runs"] = [dispatch_run("r-1", code: "waiting_you").merge("workspace" => "elsewhere")]

      expect(undelivered).to be_empty
    end

    context "through the real WorkflowStatus" do
      let(:run_panes) { FakeWorkflowPanes.new }
      let(:run_clock) { [Time.utc(2026, 10, 16, 12, 0, 0)] }
      let(:run_store) do
        Workspace::WorkflowRunStore.new(dir: File.join(tmpdir, "runs"), archive_dir: File.join(tmpdir, "archive"), clock: -> { run_clock.first })
      end
      let(:workflow_status) do
        asks = Class.new { define_method(:list) { |open_only: false| [] } }.new
        client = Class.new { define_method(:fetch) { |_name, timeout: nil| {"panes" => [{"pane_id" => "%5", "kind" => "claude", "state" => "working"}]} } }.new
        Workspace::WorkflowStatus.new(store: run_store, panes: run_panes, snapshot_client: client, ask_store_for: ->(_w) { asks },
          gate_note: Class.new { define_method(:find) { |_run| nil } }.new, clock: -> { run_clock.first })
      end

      def stored_run(reason:, parked: nil)
        run = run_store.create({
          "workflow" => "rpiv", "title" => "Fix login", "workspace" => "api.worktree-c", "project" => "api", "worktree" => "/src/api",
          "state" => "waiting", "created_at" => "2026-10-16T11:00:00Z", "started_at" => "2026-10-16T11:00:00Z", "ended_at" => nil,
          "current" => "plan", "pane" => "%5", "loops" => {}, "reason" => reason, "parked" => parked, "artifacts_dir" => "/x",
          "definition" => {"steps" => [{"id" => "plan", "title" => "Plan", "timeout" => nil}]},
          "steps" => {"plan" => {"state" => "waiting", "attempts" => [{"n" => 1, "started_at" => "2026-10-16T11:00:00Z"}]}}
        })
        run_panes.bind(workspace: "api.worktree-c", pane: "%5", run_id: run["id"])
        run
      end

      let(:park) do
        {"id" => "abc", "from" => "plan", "note" => nil, "pane" => nil, "turn_over" => nil,
         "requested_at" => "2026-10-16T11:30:00Z", "expires_at" => "2026-10-16T12:30:00Z", "retries" => 0}
      end

      def reason(error, code: "waiting_you")
        {"code" => code, "since" => "2026-10-16T11:10:00Z",
         "details" => {"kind" => "dispatch", "step" => "plan", "pane" => "%5", "error" => error, "message" => "m"}}
      end

      it "shows no row while a park is live over a pane_busy reason" do
        stored_run(reason: reason("pane_busy", code: "pane_busy"), parked: park)

        expect(undelivered).to be_empty
      end

      it "shows no row while a park is live over a not_started reason" do
        stored_run(reason: reason("not_started"), parked: park)

        expect(undelivered).to be_empty
      end

      it "shows a not_started reason that no park hides" do
        stored_run(reason: reason("not_started"))

        expect(undelivered.size).to eq(1)
      end

      it "shows a parked_timeout worked out at read time past the expiry, with no daemon" do
        run = stored_run(reason: reason("pane_busy", code: "pane_busy"), parked: park)
        run_panes.daemon = false
        run_clock[0] += 3600

        expect(undelivered.map { |r| [r["id"], r["links"]["step"]] }).to eq([["workflow:undelivered:#{run["id"]}", "plan"]])
      end

      it "keeps the gate row, not this one, for a park expired at a waiting gate" do
        gate = {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "gate", "step" => "plan", "artifacts" => []}}
        run = stored_run(reason: gate, parked: park)
        edit_run(run_store, run["id"]) { |r| r["steps"]["plan"].merge!("state" => "passed", "gate" => {"state" => "waiting"}) }
        run_clock[0] += 3600

        expect(undelivered).to be_empty
        expect(read[:rows].map { |r| r["kind"] }).to include("workflow_waiting_you")
      end
    end
  end

  describe "locks" do
    it "counts a dead holder or an agent idle past the grace, with a live waiter; never a process holder or one being cleared" do
      rows = read[:rows].select { |r| r["kind"] == "lock_stale" }

      expect(rows.map { |r| r["id"].split(":").last }).to contain_exactly("edit", "idle-agent")
      expect(rows.find { |r| r["id"].end_with?(":idle-agent") }["fingerprint"]).to eq("2026-10-16T09:00:00Z:#{now.to_i - 301}")
    end

    it "reads no lock store for a project that has never held a lock" do
      FileUtils.rm_rf(lock_dir)

      expect(read[:rows].map { |r| r["kind"] }).not_to include("lock_stale")
      expect(Dir.exist?(lock_dir)).to be(false)
    end

    context "when the lock store can't be read" do
      let(:lock_entries) { Workspace::Error.new("Could not access lock store") }

      it "warns locks_unreadable and adds no lock rows" do
        result = read

        expect(result[:rows].map { |r| r["kind"] }).not_to include("lock_stale")
        expect(result[:warnings]).to include(a_hash_including("code" => "locks_unreadable", "project" => "api"))
      end
    end
  end

  context "when tmux can't be asked" do
    let(:tmux_sessions) { Workspace::Error.new("no server") }

    it "asks every workspace's daemon and warns tmux_unavailable" do
      result = read
      calls = []
      calls << fetch_calls.pop until fetch_calls.empty?

      expect(calls.map(&:first)).to contain_exactly(*workspaces)
      expect(result[:warnings]).to include(a_hash_including("code" => "tmux_unavailable"))
      expect(result[:warnings]).to include(a_hash_including("code" => "daemons_unavailable", "workspace" => "api.worktree-c"))
    end
  end

  describe "a step being reviewed" do
    def reviewing_run(code:, details:)
      run = workflow_run("r-review", workspace: "api.worktree-c", code: code, kind: nil, step: "build")
      run["current"]["reason"]["details"] = details
      run["current"]["state"] = "reviewing"
      run
    end

    it "gives a stopped round a workflow_waiting_you row, fingerprinted by step and time, with the run linked" do
      workflow_reply["runs"] = [reviewing_run(code: "review_incomplete", details: {"step" => "build", "round" => 1})]

      row = read[:rows].find { |r| r["kind"] == "workflow_waiting_you" }

      expect(row).to include("id" => "workflow:waiting_you:r-review", "fingerprint" => "build:review_incomplete:1:2026-10-16T11:30:00Z", "title" => "Workflow Fix login: step build, its review stopped (review_incomplete)")
      expect(row["links"]).to include("run_id" => "r-review", "step" => "build", "attempt" => 1)
    end

    it "gives a later, different stop of the same step a new fingerprint, so an ack does not carry over" do
      workflow_reply["runs"] = [reviewing_run(code: "review_incomplete", details: {"step" => "build", "round" => 1})]
      first = read[:rows].find { |r| r["kind"] == "workflow_waiting_you" }["fingerprint"]
      workflow_reply["runs"] = [reviewing_run(code: "review_stale", details: {"step" => "build", "round" => 1})]

      expect(read[:rows].find { |r| r["kind"] == "workflow_waiting_you" }["fingerprint"]).not_to eq(first)
    end

    it "gives no row to a review code that is not a stop of a round" do
      workflow_reply["runs"] = [reviewing_run(code: "review_custom_socket", details: {"step" => "build"})]

      expect(read[:rows].map { |r| r["kind"] }).not_to include("workflow_waiting_you")
    end

    it "gives a review pane's permission prompt the run's row, since review panes get no pane row" do
      workflow_reply["runs"] = [reviewing_run(code: "waiting_you", details: {"kind" => "prompt", "role" => "reviewer", "step" => "build", "pane" => "%9"})]

      expect(read[:rows].map { |r| r["title"] }).to include("Workflow Fix login: step build, its review pane waits for an answer")
    end

    it "gives a review pane's permission request the run's row too" do
      workflow_reply["runs"] = [reviewing_run(code: "waiting_you", details: {"kind" => "permission", "role" => "reviewer", "step" => "build", "pane" => "%9"})]

      expect(read[:rows].map { |r| r["title"] }).to include("Workflow Fix login: step build, its review pane waits for an answer")
    end

    it "gives a review pane's prompt the run's row for a round whose delivery failed after its line may have been typed" do
      run = reviewing_run(code: "waiting_you", details: {"kind" => "prompt", "role" => "reviewer", "step" => "build", "pane" => "%9"})
      run["current"]["review"] = {"round" => 1, "delivery" => "failed", "pane" => "%9"}
      workflow_reply["runs"] = [run]

      expect(read[:rows].map { |r| r["title"] }).to include("Workflow Fix login: step build, its review pane waits for an answer")
    end

    it "escapes a run's text in the title" do
      workflow_reply["runs"] = [reviewing_run(code: "review_incomplete", details: {"step" => "build"}).tap { |run| run["title"] = "bad\e[31m" }]

      expect(read[:rows].find { |r| r["kind"] == "workflow_waiting_you" }["title"]).not_to include("\e")
    end
  end

  context "with a fan_out sibling off the cursor waiting at its gate" do
    let(:lock_entries) { {} }
    let(:workflow_reply) do
      gate = {"code" => "waiting_you", "since" => "2026-10-16T11:40:00Z", "details" => {"kind" => "gate", "step" => "lint"}, "actions" => []}
      run = {"id" => "r-group", "workflow" => "flow", "title" => "Checks", "workspace" => "api.worktree-c", "project" => "api", "state" => "running",
             "current" => {"step" => "test", "attempt" => 1, "state" => "running", "reason" => nil, "flags" => []},
             "steps" => [{"id" => "lint", "title" => "Lint", "state" => "passed", "attempts" => 1, "gate" => "waiting", "group" => "checks", "attempt" => 1, "reason" => gate, "flags" => []},
               {"id" => "test", "title" => "Test", "state" => "running", "attempts" => 1, "gate" => nil, "group" => "checks", "attempt" => 1, "reason" => nil, "flags" => []}]}
      {"runs" => [run], "warnings" => []}
    end

    it "gives the sibling a gate row of its own, its id naming the step" do
      rows = read[:rows].select { |row| row["kind"] == "workflow_waiting_you" }

      expect(rows.map { |row| [row["id"], row["fingerprint"], row["links"]["step"]] }).to eq([["workflow:waiting_you:r-group:lint", "lint:2026-10-16T11:40:00Z", "lint"]])
      expect(rows.first["title"]).to eq("Workflow Checks waits for approval at lint")
    end
  end
end
