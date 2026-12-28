require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::WorkflowStatus do
  around do |example|
    Dir.mktmpdir("wf-status") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:now) { [Time.utc(2026, 10, 4, 13, 0, 0)] }
  let(:ids) { %w[wr_1 wr_2 wr_3] }
  let(:store) do
    Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now.first }, id_generator: -> { ids.shift })
  end
  let(:panes) { FakeWorkflowPanes.new }
  let(:snapshot) { {"panes" => [{"pane_id" => "%5", "kind" => "claude", "state" => "working"}]} }
  let(:snapshot_client) { instance_double(Workspace::AgentSnapshotClient) }
  let(:asks) { [] }
  let(:ask_store) do
    instance_double(Workspace::AskStore).tap do |store|
      allow(store).to receive(:list).with(open_only: true) { asks }
    end
  end
  let(:notes_dir) { File.join(@dir, "notes") }
  let(:notes) { instance_double(Workspace::Commands::Notes, info: {"dir" => notes_dir}) }
  let(:snapshot_timeout) { described_class::SNAPSHOT_TIMEOUT }
  let(:list_grace) { described_class::LIST_GRACE }
  subject(:status) do
    described_class.new(store: store, panes: panes, snapshot_client: snapshot_client, ask_store_for: ->(_workspace) { ask_store },
      gate_note: Workspace::WorkflowGateNote.new(notes: notes), clock: -> { now.first },
      snapshot_timeout: snapshot_timeout, list_grace: list_grace,
      recovery_entry: ->(_workspace, _pane) { @recovery_entry }, live_usage: live_usage)
  end

  let(:live_usage) { instance_double(Workspace::WorkflowLiveUsage, reading: nil) }

  before do
    allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0) { snapshot }
  end

  def create(state: "running", step_state: "running", reason: nil, workspace: "app", pane: "%5", bound: true, timeout: nil, **rest)
    run = store.create({
      "workflow" => "rpiv", "title" => "RPIV", "workspace" => workspace, "project" => "app", "worktree" => "/src/app", "task" => "t1",
      "inputs" => {"task" => "X-1"}, "state" => state, "created_at" => "2026-10-04T12:00:00Z", "started_at" => "2026-10-04T12:00:00Z",
      "ended_at" => nil, "current" => "plan", "pane" => pane, "loops" => {}, "reason" => reason, "artifacts_dir" => "/src/app/.workflow/wr",
      "definition" => {"steps" => [{"id" => "research", "title" => "Research", "timeout" => nil}, {"id" => "plan", "title" => "Plan", "timeout" => timeout}]},
      "steps" => {"research" => {"state" => "passed", "attempts" => [{"n" => 1}]},
                  "plan" => {"state" => step_state, "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:30:00Z"}, {"n" => 2, "started_at" => "2026-10-04T12:40:00Z"}]}}
    }.merge(rest.transform_keys(&:to_s)))
    panes.bind(workspace: workspace, pane: pane, run_id: run["id"]) if bound
    run
  end

  def current(id = "wr_1")
    status.run(id)["runs"].first["current"]
  end

  def action(name, *args, needs: [])
    {"action" => name, "args" => args, "needs" => needs}
  end

  describe "current.refusal" do
    let(:refusal) { {"error" => "pane_busy", "message" => "busy", "reason" => "working", "seen" => {"state" => "working", "changed_by" => "screen"}} }

    def refused_run(**rest)
      run = create(**rest)
      edit_run(store, run["id"]) { |stored| stored["steps"]["plan"]["attempts"].last["refusal"] = refusal }
    end

    it "shows what a refused continue line saw while the run waits to type it again" do
      refused_run(continue_pending: {"step" => "plan", "attempt" => 2, "pane" => "%5", "since" => "2026-10-04T12:41:00Z"})

      expect(current["refusal"]).to eq(refusal)
    end

    it "has no key once the line went out, though the attempt keeps the refusal" do
      refused_run

      expect(current).not_to have_key("refusal")
    end

    it "has no key when the attempt was never refused" do
      create(continue_pending: {"step" => "plan", "attempt" => 2, "pane" => "%5", "since" => "2026-10-04T12:41:00Z"})

      expect(current).not_to have_key("refusal")
    end

    it "has no key for a finished run" do
      refused_run(continue_pending: {"step" => "plan", "attempt" => 2, "pane" => "%5", "since" => "2026-10-04T12:41:00Z"})
      edit_run(store, "wr_1") { |run| run.merge!("state" => "completed", "ended_at" => "2026-10-04T12:59:00Z") }

      expect(current).not_to have_key("refusal")
    end
  end

  it "shows the current attempt's proofs, and no key for an attempt with none" do
    create
    expect(current).not_to have_key("proofs")
    proofs = [{"proof" => "command", "log" => "/l", "exit_code" => 3}]
    edit_run(store, "wr_1") { |run| run["steps"]["plan"]["attempts"].last["proofs"] = proofs }
    expect(current["proofs"]).to eq(proofs)
  end

  it "says where the run's definition was read from, and gives no keys for a run that does not say" do
    create(definition_source: "project", definition_path: "/src/app/.config/workflows/rpiv.yml")

    result = status.run("wr_1")

    expect(result["runs"].first).to include("definition_source" => "project", "definition_path" => "/src/app/.config/workflows/rpiv.yml")

    create(state: "parked", workspace: "other", pane: nil, bound: false)

    result = status.run("wr_2")
    expect(result["runs"].first).not_to have_key("definition_path")
    expect(result["runs"].first).not_to have_key("definition_source")
  end

  it "shows a run an agent is working on, with no reason" do
    create

    result = status.run("wr_1")

    expect(result["warnings"]).to eq([])
    expect(result["runs"]).to eq([{
      "id" => "wr_1", "workflow" => "rpiv", "title" => "RPIV", "workspace" => "app", "project" => "app", "worktree" => "/src/app", "state" => "running",
      "created_at" => "2026-10-04T12:00:00Z", "started_at" => "2026-10-04T12:00:00Z", "ended_at" => nil, "cancelled_by" => nil,
      "current" => {"step" => "plan", "attempt" => 2, "state" => "running", "reason" => nil, "flags" => [], "infra_retry" => nil},
      "steps" => [{"id" => "research", "title" => "Research", "state" => "passed", "attempts" => 1, "gate" => nil, "gate_note" => nil, "gate_file" => nil, "note_changed" => false},
        {"id" => "plan", "title" => "Plan", "state" => "running", "attempts" => 2, "gate" => nil, "gate_note" => nil, "gate_file" => nil, "note_changed" => false}],
      "base_sha" => nil, "pane" => "%5", "task" => "t1", "inputs" => {"task" => "X-1"}, "loops" => {}, "artifacts_dir" => "/src/app/.workflow/wr",
      "events_path" => File.join(@dir, "runs", "wr_1.events.jsonl"), "guard_warnings" => []
    }])
  end

  it "lists the guard's warnings of every attempt, oldest first" do
    create
    edit_run(store, "wr_1") do |run|
      run["steps"]["research"]["attempts"].last["warnings"] = [{"code" => "config_changed", "at" => "2026-10-04T12:10:00Z", "message" => "m"}]
      run["steps"]["plan"]["attempts"].last["warnings"] = [{"code" => "config_changed", "at" => "2026-10-04T12:20:00Z", "message" => "n"}]
    end

    expect(status.run("wr_1")["runs"].first["guard_warnings"]).to eq([
      {"code" => "config_changed", "at" => "2026-10-04T12:10:00Z", "message" => "m", "step" => "research", "attempt" => 1},
      {"code" => "config_changed", "at" => "2026-10-04T12:20:00Z", "message" => "n", "step" => "plan", "attempt" => 2}
    ])
  end

  it "says pane_gone when the pane an agent should be working in is not there, and how to get going again" do
    create(bound: false)

    expect(status.run("wr_1")["runs"].first["state"]).to eq("waiting")
    expect(current["reason"]).to eq("code" => "pane_gone", "since" => "2026-10-04T12:40:00Z",
      "details" => {"step" => "plan", "pane" => "%5", "workspace" => "app"},
      "actions" => [action("launch", "app"), action("workflow resume", "wr_1"), action("workflow cancel", "wr_1")])
    expect(snapshot_client).not_to have_received(:fetch)
  end

  it "offers a step restart for a gone pane whose open attempt has a pane_gone stall" do
    create(bound: false)
    edit_run(store, "wr_1") { |run| run["sweep"] = {"step" => "plan", "attempt" => 2, "stalled" => {"pane_gone" => "2026-10-04T12:41:00Z"}, "recovered" => {}} }

    expect(current["reason"]["actions"]).to eq([action("launch", "app"), action("workflow resume", "wr_1"),
      action("workflow resume", "wr_1", "--restart-step"), action("workflow cancel", "wr_1")])
  end

  it "offers no step restart for a gone pane with a closed attempt, nor for a healthy running run" do
    create(bound: false)
    edit_run(store, "wr_1") do |run|
      run["sweep"] = {"step" => "plan", "attempt" => 2, "stalled" => {"pane_gone" => "2026-10-04T12:41:00Z"}, "recovered" => {}}
      run["steps"]["plan"]["attempts"].last["ended_at"] = "2026-10-04T12:45:00Z"
    end
    expect(current["reason"]["actions"].map { |each| each["args"] }).not_to include(["wr_1", "--restart-step"])

    create
    expect(status.run("wr_2")["runs"].first["current"]["reason"]).to be_nil
  end

  it "offers no step restart while the attempt's line is still being typed" do
    create(bound: false)
    edit_run(store, "wr_1") do |run|
      run["sweep"] = {"step" => "plan", "attempt" => 2, "stalled" => {"pane_gone" => "2026-10-04T12:41:00Z"}, "recovered" => {}}
      run["steps"]["plan"]["attempts"].last.merge!("delivery" => "delivering", "delivering_since" => "2026-10-04T12:59:50Z")
    end

    expect(current["reason"]["actions"].map { |each| each["args"] }).not_to include(["wr_1", "--restart-step"])
  end

  it "says waiting_you when the pane shows a permission prompt" do
    create
    snapshot["panes"].first.merge!("state" => "waiting", "waiting_since" => "2026-10-04T12:50:00Z", "waiting_message" => "Claude needs your permission to use Bash")

    expect(current["reason"]).to eq("code" => "waiting_you", "since" => "2026-10-04T12:50:00Z",
      "details" => {"kind" => "prompt", "step" => "plan", "pane" => "%5", "message" => "Claude needs your permission to use Bash"},
      "actions" => [action("focus", "app", "--pane", "%5")])
  end

  it "puts a permission prompt before a stored turn_ended_incomplete" do
    create(state: "waiting", reason: {"code" => "turn_ended_incomplete", "since" => "t", "details" => {"step" => "plan", "missing" => ["x"]}})
    snapshot["panes"].first.merge!("state" => "waiting", "waiting_since" => "2026-10-04T12:50:00Z", "waiting_message" => "Allow?")

    expect(current["reason"]["details"]).to include("kind" => "prompt")
  end

  it "looks at the pane while the step's check runs, too" do
    create(step_state: "checking")
    snapshot["panes"].first.merge!("state" => "waiting", "waiting_since" => "2026-10-04T12:50:00Z", "waiting_message" => "Allow?")

    expect(current["reason"]["details"]).to include("kind" => "prompt")
  end

  it "says waiting_you with kind permission when the pane waits on a permission request" do
    create
    snapshot["panes"].first.merge!("state" => "waiting", "waiting_since" => "2026-10-04T12:50:00Z", "waiting_message" => "Claude needs your permission to use Bash",
      "waiting_reason" => "waiting_permission", "waiting_tool" => "Bash", "waiting_input" => "rm -rf x",
      "waits" => [{"agent_id" => "a", "tool" => "Bash", "input" => "rm -rf x", "permission" => true, "since" => "2026-10-04T12:50:00Z"}])

    expect(current["reason"]).to eq("code" => "waiting_you", "since" => "2026-10-04T12:50:00Z",
      "details" => {"kind" => "permission", "reason" => "waiting_permission", "step" => "plan", "pane" => "%5",
                    "message" => "Claude needs your permission to use Bash", "tool" => "Bash", "summary" => "rm -rf x"},
      "actions" => [action("focus", "app", "--pane", "%5")])
  end

  it "falls back to the pane row's waiting_tool and waiting_input when its waits do not name the permission request" do
    create
    snapshot["panes"].first.merge!("state" => "waiting", "waiting_since" => "2026-10-04T12:50:00Z", "waiting_message" => "Allow?",
      "waiting_reason" => "waiting_permission", "waiting_tool" => "Edit", "waiting_input" => "a.rb", "waits" => [])

    expect(current["reason"]["details"]).to include("kind" => "permission", "tool" => "Edit", "summary" => "a.rb")
  end

  it "says waiting_you when a question asked from the run's pane is open, with the answer as something the caller supplies" do
    create
    asks << {"id" => "a1b2c3", "question" => "Postgres or sqlite?", "asked_at" => "2026-10-04T12:45:00Z", "status" => "open", "pane" => "%5"}

    expect(current["reason"]).to eq("code" => "waiting_you", "since" => "2026-10-04T12:45:00Z",
      "details" => {"kind" => "ask", "step" => "plan", "ask" => "a1b2c3", "question" => "Postgres or sqlite?"},
      "actions" => [action("ask answer", "a1b2c3", "--name", "app", needs: [{"name" => "answer", "flag" => nil}]), action("focus", "app", "--pane", "%5")])
  end

  describe "with the workspace's real question store, read by a process with no UTF-8 locale" do
    let(:ask_path) { File.join(@dir, "asks.json") }
    let(:ask_store) { Workspace::AskStore.new(path: ask_path, error_output: StringIO.new) }

    it "shows the run, and a question from its pane, though the store holds non-ASCII text" do
      create
      ask_store.add(question: "Où ça ?", default: "ici", pane: "%9")
      ask_store.add(question: "Déjà fait — on continue ?", default: "oui", pane: "%5")

      result = without_utf8_locale { status.run("wr_1") }

      expect(result["warnings"]).to eq([])
      expect(result["runs"].first["current"]["reason"]["details"]).to include("kind" => "ask", "question" => "Déjà fait — on continue ?")
      expect(without_utf8_locale { status.runs }["runs"].size).to eq(1)
    end

    it "warns and goes on without the question when the store's bytes are not UTF-8" do
      create
      File.binwrite(ask_path, "[{\"id\":\"a1\",\"question\":\"caf\xC3\",\"status\":\"open\",\"pane\":\"%5\"}]".b)

      result = without_utf8_locale { status.run("wr_1") }

      expect(result["runs"].first["current"]["reason"]).to be_nil
      expect(result["warnings"]).to eq(["The questions of 'app' could not be read (the file is not UTF-8 text), so an open question would not show here."])
    end
  end

  it "is not held by a question another pane of the workspace asked" do
    create
    asks << {"id" => "a1b2c3", "question" => "Postgres or sqlite?", "asked_at" => "2026-10-04T12:45:00Z", "status" => "open", "pane" => "%9"}
    asks << {"id" => "d4e5f6", "question" => "From outside tmux?", "asked_at" => "2026-10-04T12:46:00Z", "status" => "open", "pane" => nil}

    run = status.run("wr_1")["runs"].first

    expect(run["state"]).to eq("running")
    expect(run["current"]["reason"]).to be_nil
  end

  describe "a stored turn_ended_background" do
    let(:hold) do
      {"code" => "turn_ended_background", "since" => "2026-10-04T12:50:00Z", "seen_at" => "2026-10-04T12:55:00Z",
       "details" => {"step" => "plan", "attempt" => 2, "missing" => [], "stale" => [], "tasks" => [{"id" => "k12345678", "type" => "subagent"}]}}
    end

    it "reads running with no reason and only background_work whatever the idle pane shows" do
      create(state: "waiting", reason: hold)
      snapshot["panes"].first["state"] = "idle"
      now[0] = Time.utc(2026, 10, 4, 13, 30, 0)

      result = status.run("wr_1")["runs"].first

      expect(result["state"]).to eq("running")
      expect(result["current"]).to include("reason" => nil, "flags" => ["background_work"])
    end

    it "reads waiting_you with kind permission and no background_work flag when the pane waits on a permission request" do
      create(state: "waiting", reason: hold)
      snapshot["panes"].first.merge!("state" => "waiting", "waiting_since" => "2026-10-04T13:00:00Z", "waiting_message" => "Claude needs your permission to use Bash",
        "waiting_reason" => "waiting_permission",
        "waits" => [{"agent_id" => "a", "tool" => "Bash", "input" => "rm -rf x", "permission" => true, "since" => "2026-10-04T13:00:00Z"}])
      now[0] = Time.utc(2026, 10, 4, 13, 30, 0)

      result = status.run("wr_1")["runs"].first

      expect(result["state"]).to eq("waiting")
      expect(result["current"]["reason"]).to include("code" => "waiting_you")
      expect(result["current"]["reason"]["details"]).to include("kind" => "permission", "tool" => "Bash", "summary" => "rm -rf x")
      expect(result["current"]["flags"]).not_to include("background_work")
    end

    it "still says pane_gone when the pane is closed" do
      create(state: "waiting", reason: hold, bound: false)

      expect(current["reason"]).to include("code" => "pane_gone")
    end
  end

  describe "a stored waiting_agent_input" do
    it "offers focus, resume and cancel" do
      create(state: "waiting", reason: {"code" => "waiting_agent_input", "since" => "2026-10-04T12:50:00Z",
                                        "details" => {"step" => "plan", "attempt" => 1, "state" => "needs_input", "detail" => "which database?"}})
      snapshot["panes"].first["state"] = "idle"

      expect(current["reason"]).to include("code" => "waiting_agent_input",
        "actions" => [action("focus", "app", "--pane", "%5"), action("workflow resume", "wr_1"), action("workflow cancel", "wr_1")])
    end
  end

  describe "current.status_report" do
    let(:report) { {"state" => "needs_input", "detail" => "which database?", "at" => "2026-10-04T12:50:00Z", "source" => "report"} }

    def with_report(**args)
      create(**args).tap do |run|
        edit_run(store, run["id"]) { |stored| stored["steps"]["plan"]["attempts"].last["status_report"] = report }
      end
    end

    it "shows the report of a held run beside the reason with its state and detail" do
      with_report(state: "waiting", reason: {"code" => "waiting_agent_input", "since" => "2026-10-04T12:50:00Z",
                                             "details" => {"step" => "plan", "attempt" => 2, "state" => "needs_input", "detail" => "which database?"}})
      snapshot["panes"].first["state"] = "idle"

      expect(current).to include("status_report" => report.slice("state", "detail", "at"))
      expect(current["reason"]["details"]).to include("state" => "needs_input", "detail" => "which database?")
    end

    it "shows the report of a run that is not held" do
      with_report

      expect(current).to include("status_report" => report.slice("state", "detail", "at"))
    end

    it "has no status_report key when the attempt reported nothing" do
      create

      expect(current).not_to have_key("status_report")
    end
  end

  describe "a stored turn_ended_incomplete" do
    let(:incomplete) do
      {"code" => "turn_ended_incomplete", "since" => "2026-10-04T12:50:00Z",
       "details" => {"step" => "plan", "attempt" => 2, "missing" => ["/src/app/.workflow/wr/plan.md"]}}
    end

    it "is kept when the pane is idle" do
      create(state: "waiting", reason: incomplete)
      snapshot["panes"].first["state"] = "idle"

      expect(current["reason"]).to include("code" => "turn_ended_incomplete",
        "actions" => [action("focus", "app", "--pane", "%5"), action("workflow resume", "wr_1"), action("workflow cancel", "wr_1")])
    end

    it "is kept when the pane waits on nothing a person must answer" do
      create(state: "waiting", reason: incomplete)
      snapshot["panes"].first["state"] = "done"

      expect(current["reason"]).to include("code" => "turn_ended_incomplete")
    end

    it "is hidden while the pane is working, and the run reads running" do
      create(state: "waiting", reason: incomplete)

      result = status.run("wr_1")["runs"].first

      expect(result["current"]["reason"]).to be_nil
      expect(result["state"]).to eq("running")
    end

    describe "for its first 10 seconds" do
      before { snapshot["panes"].first.merge!("state" => "idle", "state_since" => "2026-10-04T12:00:00Z") }

      def stopped_at(since)
        incomplete.merge("since" => since)
      end

      it "reads running at 5 seconds, with no reason and no idle flag" do
        create(state: "waiting", reason: stopped_at("2026-10-04T12:59:55Z"))

        result = status.run("wr_1")["runs"].first

        expect(result["current"]["reason"]).to be_nil
        expect(result["state"]).to eq("running")
        expect(result["current"]["flags"]).to eq([])
      end

      it "shows the reason at 11 seconds" do
        create(state: "waiting", reason: stopped_at("2026-10-04T12:59:49Z"))

        result = status.run("wr_1")["runs"].first

        expect(result["current"]["reason"]).to include("code" => "turn_ended_incomplete")
        expect(result["state"]).to eq("waiting")
      end

      it "keeps showing a repeat Stop whose since is past the window" do
        create(state: "waiting", reason: stopped_at("2026-10-04T12:50:00Z"))
        now[0] = Time.utc(2026, 10, 4, 13, 0, 3)

        expect(current["reason"]).to include("code" => "turn_ended_incomplete", "since" => "2026-10-04T12:50:00Z")
      end

      it "shows a reason whose since does not parse, and raises nothing" do
        create(state: "waiting", reason: stopped_at("t"))

        expect(current["reason"]).to include("code" => "turn_ended_incomplete", "since" => "t")
      end

      it "reads as waiting on a person to GoalState, which does not hide it" do
        create(state: "waiting", reason: stopped_at("2026-10-04T12:59:55Z"))
        row = status.run("wr_1")["runs"].first
        member = {"plan" => nil, "spine" => {"exists" => true, "stages" => 2, "counts" => {"in_progress" => 1, "pending" => 1}},
                  "running" => true, "daemon" => {"up" => true}, "questions" => []}

        goal = Workspace::GoalState.new(name: "app", member: member, run: row, turn: {"state" => "idle"}, pane: nil, plan_present: false)

        expect(goal).to have_attributes(state: "idle", waiting_on: "person")
      end
    end

    it "is hidden in the --json document's current reason too" do
      create(state: "running", reason: incomplete)

      document = JSON.parse(JSON.generate(status.runs))

      expect(document["runs"].first["current"]["reason"]).to be_nil
      expect(document["runs"].first["state"]).to eq("running")
    end
  end

  it "does not look at the pane for a run that waits at a gate, for a lock or on a failed step" do
    gate = {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "gate", "step" => "plan", "artifacts" => []}}
    lock = {"code" => "waiting_lock", "since" => "t", "details" => {"resource" => "test-db", "holder" => {"run_id" => "wr_9", "kind" => "run"}}}
    failed = {"code" => "failed_check", "since" => "t", "details" => {"step" => "plan", "cause" => "check"}}
    create(state: "waiting", step_state: "passed", reason: gate, bound: false)
    create(state: "waiting", step_state: "waiting", reason: lock, bound: false)
    create(state: "waiting", step_state: "failed", reason: failed, bound: false)

    # A gate is rejected with a note: the caller supplies it after `--note`; it is never in `args`. Both name the
    # step and attempt they were offered for, so a stale one can't pass a later gate.
    at = ["--step", "plan", "--attempt", "2"]
    expect(current("wr_1")["reason"]).to eq(gate.merge("details" => gate["details"].merge("gate_file" => nil, "gate_file_error" => nil),
      "actions" => [action("workflow approve", "wr_1", *at),
        action("workflow reject", "wr_1", *at, needs: [{"name" => "note", "flag" => "--note"}]), action("workflow cancel", "wr_1")]))
    expect(current("wr_2")["reason"]["actions"]).to eq([action("workflow status", "wr_9"), action("lock status", "test-db", "--name", "app"), action("workflow cancel", "wr_2")])
    expect(current("wr_3")["reason"]["actions"]).to eq([action("workflow resume", "wr_3"),
      action("workflow resume", "wr_3", "--from", "plan"), action("workflow cancel", "wr_3")])
    expect(snapshot_client).not_to have_received(:fetch)
  end

  it "offers a resume (which skips the wait) and a cancel for a retry waiting out its backoff, without looking at the pane" do
    wait = {"code" => "retry_backoff", "since" => "t", "details" => {"step" => "plan", "to" => "plan", "until" => "2026-10-04T13:05:00Z", "seconds" => 300.0}}
    create(state: "waiting", step_state: "failed", reason: wait, bound: false)

    expect(current("wr_1")["reason"]["actions"]).to eq([action("workflow resume", "wr_1"), action("workflow cancel", "wr_1")])
    expect(snapshot_client).not_to have_received(:fetch)
  end

  it "offers a resume that names a pane for a retry held because its pane is no longer the run's" do
    held = {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "dispatch", "step" => "plan", "error" => "pane_has_run", "pane" => "%5"}}
    create(state: "waiting", step_state: "failed", reason: held, bound: false)
    edit_run(store, "wr_1") { |run| run["backoff"] = {"until" => "t", "to" => "plan", "blocked" => "pane_has_run"} }

    expect(current("wr_1")["reason"]["actions"]).to eq(
      [action("workflow resume", "wr_1", needs: [{"name" => "pane", "flag" => "--pane"}]), action("workflow cancel", "wr_1")]
    )
  end

  it "offers `dev down` when the lock is held by a dev environment, which is what frees it" do
    lock = {"code" => "waiting_lock", "since" => "t",
            "details" => {"resource" => "devenv", "holder" => {"pid" => 700, "kind" => "process", "worktree" => "/src/app-tax"}}}
    agent = {"code" => "waiting_lock", "since" => "t", "details" => {"resource" => "test-db", "holder" => {"pid" => 800, "kind" => "agent"}}}
    create(state: "waiting", step_state: "waiting", reason: lock, bound: false)
    create(state: "waiting", step_state: "waiting", reason: agent, bound: false)

    expect(current("wr_1")["reason"]["actions"]).to eq([action("dev down", "--name", "app"), action("lock status", "devenv", "--name", "app"), action("workflow cancel", "wr_1")])
    expect(current("wr_2")["reason"]["actions"]).to eq([action("lock status", "test-db", "--name", "app"), action("workflow cancel", "wr_2")])
  end

  it "offers resume and cancel for a step that could not be started" do
    create(state: "waiting", step_state: "waiting", reason: {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "dispatch", "step" => "plan"}})

    expect(current["reason"]["actions"]).to eq([action("workflow resume", "wr_1"), action("workflow cancel", "wr_1")])
  end

  it "gives every action `needs`, and never a placeholder among its args" do
    reasons = [
      {"code" => "waiting_you", "details" => {"kind" => "gate", "step" => "plan", "artifacts" => []}},
      {"code" => "waiting_you", "details" => {"kind" => "dispatch", "step" => "plan"}},
      {"code" => "waiting_lock", "details" => {"resource" => "devenv", "holder" => {"run_id" => "wr_9", "kind" => "process"}}},
      {"code" => "failed_check", "details" => {"step" => "plan"}},
      {"code" => "pane_gone", "details" => {"kind" => "dispatch", "step" => "plan"}}
    ]
    ids.push("wr_4", "wr_5", "wr_6")
    reasons.each { |reason| create(state: "waiting", step_state: "waiting", reason: reason.merge("since" => "t"), bound: false) }
    create
    asks << {"id" => "a1", "question" => "Q?", "asked_at" => "t", "status" => "open", "pane" => "%5"}

    actions = status.runs["runs"].flat_map { |run| run["current"]["reason"]["actions"] }

    expect(actions.size).to be > 12
    expect(actions.map(&:keys).uniq).to eq([%w[action args needs]])
    expect(actions.flat_map { |each| each["args"] }.grep(/\A[A-Z]+\z/)).to eq([])
    expect(actions.flat_map { |each| each["needs"] }.uniq).to eq([{"name" => "note", "flag" => "--note"}, {"name" => "answer", "flag" => nil}])
  end

  it "flags a step that has run past its timeout, and stops nothing" do
    create(timeout: 1200)
    expect(current["flags"]).to eq([])

    now[0] += 1
    expect(current["flags"]).to eq(["timed_out"])
    expect(current["reason"]).to be_nil
  end

  it "leaves the time the run was paused on the step out of its timeout, as the sweep does, and no other reason's" do
    create(timeout: 1200)
    span = {"since" => "2026-10-04T12:45:00Z", "until" => "2026-10-04T12:55:00Z"}
    edit_run(store, "wr_1") { |run| run["steps"]["plan"]["attempts"].last["reasons"] = [span.merge("code" => "paused")] }
    now[0] += 1
    expect(current["flags"]).to eq([])

    now[0] += 600
    expect(current["flags"]).to eq(["timed_out"])

    now[0] -= 600
    edit_run(store, "wr_1") { |run| run["steps"]["plan"]["attempts"].last["reasons"] = [span.merge("code" => "failed_check")] }
    expect(current["flags"]).to eq(["timed_out"])
  end

  it "does not flag a step past its timeout that no agent is on any more: one at a gate, or one that failed" do
    now[0] += 3600
    create(timeout: 60, state: "waiting", step_state: "passed", reason: {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "gate", "artifacts" => []}})

    expect(current["flags"]).to eq([])
  end

  describe "an attempt whose line was on its way to the agent" do
    def delivering
      create
      edit_run(store, "wr_1") { |run| run["steps"]["plan"]["attempts"].last["delivery"] = "delivering" }
    end

    it "flags it delivering, and not idle, while the line may still be on its way" do
      delivering
      snapshot["panes"].first["state"] = "idle"
      now[0] = Time.utc(2026, 10, 4, 12, 40, 0) + Workspace::WorkflowEngine::DELIVERY_WINDOW

      expect(current).to include("state" => "running", "reason" => nil, "flags" => ["delivering"])
    end

    it "says waiting_you, kind delivery, once the window is past and the pane's agent has ended its turn" do
      delivering
      snapshot["panes"].first["state"] = "idle"
      now[0] = Time.utc(2026, 10, 4, 12, 40, 1) + Workspace::WorkflowEngine::DELIVERY_WINDOW

      expect(current).to include("state" => "running", "flags" => [])
      expect(current["reason"]).to eq(
        "code" => "waiting_you", "since" => "2026-10-04T12:40:00Z",
        "details" => {"kind" => "delivery", "step" => "plan", "attempt" => 2, "pane" => "%5", "workspace" => "app"},
        "actions" => [action("focus", "app", "--pane", "%5"), action("workflow resume", "wr_1"),
          action("workflow resume", "wr_1", "--from", "plan"), action("workflow cancel", "wr_1")]
      )
      expect(status.run("wr_1")["runs"].first["state"]).to eq("waiting")
    end

    it "says pane_gone, not delivery, when the pane itself is gone" do
      delivering
      panes.stale << "wr_1"
      now[0] = Time.utc(2026, 10, 4, 12, 40, 1) + Workspace::WorkflowEngine::DELIVERY_WINDOW

      expect(current["reason"]).to include("code" => "pane_gone")
    end

    it "says nothing more while the pane's agent is working: it had the line" do
      delivering
      now[0] = Time.utc(2026, 10, 4, 12, 40, 1) + Workspace::WorkflowEngine::DELIVERY_WINDOW

      expect(current).to include("reason" => nil, "flags" => [])
    end
  end

  it "flags a step that reads running while its pane's agent is idle: the turn ended and nothing saw it" do
    create
    snapshot["panes"].first["state"] = "idle"

    expect(current).to include("state" => "running", "reason" => nil, "flags" => ["idle"])
  end

  it "does not flag idle a pane within the grace after the attempt started, and flags it after" do
    create
    snapshot["panes"].first["state"] = "idle"
    now[0] = Time.utc(2026, 10, 4, 12, 40, 5)
    expect(current["flags"]).to eq([])

    now[0] = Time.utc(2026, 10, 4, 12, 40, 45)
    expect(current["flags"]).to eq(["idle"])
  end

  it "pins the idle grace boundary: 29s is inside it, exactly 30s is out" do
    create
    snapshot["panes"].first["state"] = "idle"
    now[0] = Time.utc(2026, 10, 4, 12, 40, 29)
    expect(current["flags"]).to eq([])

    now[0] = Time.utc(2026, 10, 4, 12, 40, 30)
    expect(current["flags"]).to eq(["idle"])
  end

  it "does not flag idle a pane showing a failed turn, nor say a lost delivery for it" do
    create
    snapshot["panes"].first.merge!("state" => "idle", "turn_failed" => true)
    expect(current["flags"]).to eq([])

    edit_run(store, "wr_1") { |run| run["steps"]["plan"]["attempts"].last["delivery"] = "delivering" }
    now[0] = Time.utc(2026, 10, 4, 12, 40, 1) + Workspace::WorkflowEngine::DELIVERY_WINDOW
    expect(current).to include("state" => "running", "reason" => nil, "flags" => [])
  end

  it "flags idle a pane that is done, once it has been quiet long enough for the turn's end to have been handled" do
    create
    snapshot["panes"].first.merge!("state" => "done", "state_since" => "2026-10-04T12:59:51Z")
    expect(current["flags"]).to eq([])

    snapshot["panes"].first["state_since"] = "2026-10-04T12:59:50Z"
    expect(current["flags"]).to eq(["idle"])
  end

  it "does not flag idle a step that has a reason, or one whose check runs" do
    create(state: "waiting", reason: {"code" => "turn_ended_incomplete", "since" => "t", "details" => {"step" => "plan", "missing" => ["x"]}})
    create(step_state: "checking", pane: "%6")
    snapshot["panes"].first["state"] = "idle"
    snapshot["panes"] << {"pane_id" => "%6", "kind" => "claude", "state" => "idle"}

    expect(current("wr_1")["flags"]).to eq([])
    expect(current("wr_2")["flags"]).to eq([])
  end

  describe "a run whose workspace has no agent daemon" do
    before { panes.daemon = false }

    it "warns that it will not move, what it keeps, and the two ways out, for a step an agent is on or a run queued for a lock" do
      create
      create(state: "waiting", step_state: "waiting", pane: "%6", bound: false,
        reason: {"code" => "waiting_lock", "since" => "t", "details" => {"resource" => "test-db", "holder" => {"run_id" => "wr_9"}}})
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no", reason: :no_daemon))

      warnings = status.runs["warnings"]

      expect(warnings).to include(
        "Workflow run wr_1 will not move: 'app' has no agent daemon running. It keeps the locks it holds and its place in a queue. " \
        "Launch the workspace and run `workspace workflow resume wr_1`, or end it with `workspace workflow cancel wr_1`."
      )
      expect(warnings.grep(/Workflow run wr_2 will not move/).size).to eq(1)
    end

    it "warns for a retry waiting out its backoff, which only a timer or the sweep starts" do
      create(state: "waiting", step_state: "failed", bound: false,
        reason: {"code" => "retry_backoff", "since" => "t", "details" => {"step" => "plan", "to" => "plan", "until" => "2026-10-04T13:05:00Z", "seconds" => 300.0}})

      expect(status.runs["warnings"].grep(/Workflow run wr_1 will not move/).size).to eq(1)
    end

    it "does not warn for a run that waits for a person, or a finished one" do
      create(state: "waiting", step_state: "passed", bound: false, reason: {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "gate", "artifacts" => []}})
      create(pane: "%6")
      edit_run(store, "wr_2") { |run| run.merge!("state" => "completed", "ended_at" => "2026-10-04T12:59:00Z") }

      expect(status.runs(all: true)["warnings"]).to eq([])
    end
  end

  it "warns, and goes on, when the workspace's daemon doesn't answer" do
    create
    allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no", reason: :timeout))

    result = status.run("wr_1")

    expect(result["runs"].first["current"]["reason"]).to be_nil
    expect(result["warnings"]).to eq(["The agent daemon for 'app' did not answer, so a permission prompt in its panes would not show here."])
  end

  it "shows a finished run with no reason and no pane" do
    create
    edit_run(store, "wr_1") { |run| run.merge!("state" => "cancelled", "ended_at" => "2026-10-04T12:59:00Z", "cancelled_by" => "kill", "reason" => nil) }

    run = status.run("wr_1")["runs"].first

    expect(run).to include("state" => "cancelled", "cancelled_by" => "kill", "pane" => nil, "events_path" => File.join(@dir, "archive", "wr_1.events.jsonl"))
    expect(run["current"]).to include("reason" => nil, "flags" => [])
  end

  it "shows why a run ended as failed, and no failure key on any other run" do
    create
    expect(status.run("wr_1")["runs"].first).not_to have_key("failure")

    failure = {"step" => "plan", "attempt" => 1, "code" => "check_failed", "cause" => "check"}
    edit_run(store, "wr_1") { |run| run.merge!("state" => "failed", "ended_at" => "2026-10-04T12:59:00Z", "reason" => nil, "failure" => failure) }
    expect(status.run("wr_1")["runs"].first).to include("state" => "failed", "failure" => failure)
  end

  it "shows the run's worktree, running or archived, and null when the run file has none" do
    create
    expect(status.run("wr_1")["runs"].first["worktree"]).to eq("/src/app")

    edit_run(store, "wr_1") { |run| run.merge!("state" => "cancelled", "ended_at" => "2026-10-04T12:59:00Z", "reason" => nil) }
    expect(status.run("wr_1")["runs"].first["worktree"]).to eq("/src/app")

    create.tap { |r| edit_run(store, r["id"]) { |run| run.delete("worktree") } }
    expect(status.run("wr_2")["runs"].first["worktree"]).to be_nil
  end

  describe "#runs" do
    before do
      create
      create(workspace: "other", pane: "%7")
      create(pane: "%8")
      edit_run(store, "wr_3") { |run| run.merge!("state" => "completed", "ended_at" => "2026-10-04T12:59:00Z") }
      allow(snapshot_client).to receive(:fetch).with("other", timeout: 1.0).and_return("panes" => [])
    end

    it "lists the runs still going" do
      expect(status.runs["runs"].map { |run| run["id"] }).to eq(%w[wr_1 wr_2])
    end

    it "lists one workspace's runs" do
      expect(status.runs(workspace: "other")["runs"].map { |run| run["id"] }).to eq(["wr_2"])
    end

    it "leaves out a run whose file can't be read as a run, or can't be shown, with a warning naming each and a way out that works" do
      no_steps = File.join(@dir, "runs", "wr_2.json")
      File.write(no_steps, JSON.generate(JSON.parse(File.read(no_steps)).except("steps")))
      unreadable = File.join(@dir, "runs", "wr_7.json")
      File.write(unreadable, "{not json")
      # Whole enough to be a run, and still not showable: its attempt's start is not a time.
      ids.push("wr_4")
      create(pane: "%9", timeout: 60)
      odd = File.join(@dir, "runs", "wr_4.json")
      run = JSON.parse(File.read(odd))
      run["steps"]["plan"]["attempts"].last["started_at"] = "yesterday"
      File.write(odd, JSON.generate(run))

      result = status.runs

      expect(result["runs"].map { |each| each["id"] }).to eq(["wr_1"])
      way_out = "free a lock with `workspace lock clear NAME`, or delete the file."
      expect(result["warnings"]).to eq([
        "The run file #{no_steps} can't be read, so its run is not shown. What it held stays held: #{way_out}",
        "The run file #{unreadable} can't be read, so its run is not shown. What it held stays held: #{way_out}",
        "Workflow run wr_4 can't be shown: its run file is malformed. What it holds stays held: #{way_out}"
      ])
      expect(result["warnings"].join).not_to include("cancel")
      expect(result["unreadable"]).to eq(3)
      expect { status.run("wr_2") }.to raise_error(Workspace::Error) { |error|
        expect(error.code).to eq("unknown_run")
        expect(error.details).to eq("run_id" => "wr_2", "path" => no_steps)
      }
    end

    it "adds finished runs with all" do
      expect(status.runs(all: true)["runs"].map { |run| [run["id"], run["state"]] }).to eq([%w[wr_1 running], %w[wr_2 running], %w[wr_3 completed]])
    end

    describe "with going and since" do
      let(:ids) { %w[wr_1 wr_2 wr_3 wr_4 wr_5] }
      let(:presented) { [] }

      def ids_of(**options)
        status.runs(**options)["runs"].map { |run| run["id"] }
      end

      def finish(id, **times)
        edit_run(store, id) { |run| run.merge!({"state" => "completed"}.merge(times)) }
      end

      before do
        allow(snapshot_client).to receive(:fetch).and_return("panes" => [])
        allow(store).to receive(:events_path) do |id|
          presented << id
          "/events/#{id}"
        end
      end

      it "drops finished runs with going, even with all, and never presents them" do
        expect(ids_of(all: true, going: true)).to eq(%w[wr_1 wr_2])
        expect(presented).to eq(%w[wr_1 wr_2])
      end

      it "keeps going runs and finished runs that ended since, and drops older ones without presenting them" do
        create(pane: "%9")
        create(pane: "%10")
        finish("wr_4", "ended_at" => "2026-10-03T12:00:00Z")

        expect(ids_of(all: true, since: Time.utc(2026, 10, 4, 12, 30))).to eq(%w[wr_1 wr_2 wr_5 wr_3])
        expect(presented).not_to include("wr_4")
      end

      it "reads finished runs of the workspace with since even when all is false" do
        create(pane: "%9")
        create(pane: "%10")
        finish("wr_4", "ended_at" => "2026-10-03T12:00:00Z")

        expect(ids_of(workspace: "app", since: Time.utc(2026, 10, 4, 12, 30))).to eq(%w[wr_1 wr_5 wr_3])
        expect(presented).not_to include("wr_4")
      end

      it "keeps a run that ended exactly at since" do
        expect(ids_of(since: Time.utc(2026, 10, 4, 12, 59))).to include("wr_3")
      end

      it "falls back to created_at for a finished run with no ended_at" do
        create(pane: "%9")
        finish("wr_4", "ended_at" => nil)

        expect(ids_of(since: Time.utc(2026, 10, 4, 11, 0))).to include("wr_4")
        expect(ids_of(since: Time.utc(2026, 10, 4, 12, 30))).not_to include("wr_4")
      end

      it "drops a finished run whose time can't be read, without presenting it" do
        create(pane: "%9")
        finish("wr_4", "ended_at" => "yesterday")

        expect(ids_of(since: Time.utc(2026, 10, 1))).to eq(%w[wr_1 wr_2 wr_3])
        expect(presented).not_to include("wr_4")
      end

      it "drops a finished run with neither ended_at nor created_at, without presenting it" do
        create(pane: "%9")
        finish("wr_4", "ended_at" => nil, "created_at" => nil)

        expect(ids_of(since: Time.utc(2026, 10, 1))).to eq(%w[wr_1 wr_2 wr_3])
        expect(presented).not_to include("wr_4")
      end
    end
  end

  describe "a gate's note" do
    let(:artifacts) { File.join(@dir, "artifacts") }
    let(:note_path) { File.join(notes_dir, "2026-10-29-pr-7-feedback.md") }
    let(:gate) { {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "gate", "step" => "plan", "artifacts" => [File.join(artifacts, "triage.md")]}} }

    # A run waiting at the plan gate, whose first file is triage.md, written with +first_line+.
    def gated(first_line, gate_state: {"state" => "waiting"})
      FileUtils.mkdir_p([artifacts, notes_dir])
      File.write(File.join(artifacts, "triage.md"), "#{first_line}\nfix 1\n")
      File.write(note_path, "# Triage\n")
      run = create(state: "waiting", step_state: "passed", reason: gate, bound: false)
      edit_run(store, run["id"]) do |stored|
        stored["artifacts_dir"] = artifacts
        stored["definition"]["steps"].last["produces"] = ["triage.md", "other.md"]
        stored["steps"]["plan"]["gate"] = gate_state
      end
    end

    it "names the waiting gate's note with its sha256, read now" do
      gated("note: 2026-10-29-pr-7-feedback.md")

      result = status.run("wr_1")

      expect(result["runs"].first["current"]["reason"]["details"]["gate_file"])
        .to eq("name" => "2026-10-29-pr-7-feedback.md", "path" => note_path, "sha256" => Digest::SHA256.hexdigest("# Triage\n"))
      expect(result["warnings"]).to eq([])
    end

    it "gives gate_file null when the gate's first file has no note: line" do
      gated("fix 1, answer 2")

      result = status.run("wr_1")

      expect(result["runs"].first["current"]["reason"]["details"]).to include("gate_file" => nil, "gate_file_error" => nil)
      expect(result["warnings"]).to eq([])
    end

    it "gives gate_file null with a warning when the note can't be read" do
      gated("note: 2026-10-29-pr-7-feedback.md")
      File.delete(note_path)

      result = status.run("wr_1")

      expect(result["runs"].first["current"]["reason"]["details"]).to include("gate_file" => nil, "gate_file_error" => "gate_note_unreadable")
      expect(result["warnings"]).to eq(["The gate of step plan in run wr_1 has no note that can be read: 2026-10-29-pr-7-feedback.md no such file in the notes directory."])
    end

    it "shows the text the person gave to approve a gate as gate_note, null for a run stored without one" do
      gated("note: 2026-10-29-pr-7-feedback.md")
      row = -> { status.run("wr_1")["runs"].first["steps"].find { |step| step["id"] == "plan" } }
      edit_run(store, "wr_1") { |run| run["steps"]["plan"]["gate"] = {"state" => "approved", "note" => "Cut gap 3.\nKeep the rest."} }
      expect(row.call).to include("gate" => "approved", "gate_note" => "Cut gap 3.\nKeep the rest.", "gate_file" => nil)
      edit_run(store, "wr_1") { |run| run["steps"]["plan"]["gate"] = {"state" => "approved"} }
      expect(row.call).to include("gate" => "approved", "gate_note" => nil)
    end

    it "shows the hash approve recorded on the step's row, and note_changed once the note's bytes differ" do
      gated("note: 2026-10-29-pr-7-feedback.md")
      recorded = {"path" => note_path, "sha256" => Digest::SHA256.hexdigest("# Triage\n")}
      edit_run(store, "wr_1") { |run| run["steps"]["plan"]["gate"] = {"state" => "approved", "file" => recorded} }

      row = -> { status.run("wr_1")["runs"].first["steps"].find { |step| step["id"] == "plan" } }

      expect(row.call).to include("gate" => "approved", "gate_file" => recorded, "note_changed" => false)
      File.write(note_path, "# Triage\n\nEdited after approval.\n")
      expect(row.call).to include("gate_file" => recorded, "note_changed" => true)
      File.delete(note_path)
      expect(row.call).to include("note_changed" => true)
    end
  end

  it "raises unknown_run for an id no run has" do
    expect { status.run("wr_9") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_run") }
  end

  describe "a failed step's guard code" do
    def accept_forms
      note = [{"name" => "note", "flag" => "--note"}]
      [action("workflow resume", "wr_1", "--accept-guard", needs: note), action("workflow resume", "wr_1", "--accept-guard", "--retry", needs: note)]
    end

    def failed(details)
      reason = {"code" => "failed_check", "since" => "t", "details" => {"step" => "plan"}.merge(details)}
      create(state: "waiting", step_state: "failed", reason: reason, bound: false, base_sha: "abc123")
    end

    it "offers only cancel for no_commit when the run recorded no base commit" do
      reason = {"code" => "failed_check", "since" => "t", "details" => {"step" => "plan", "cause" => "guard", "guard" => "no_commit", "code" => "no_commit"}}
      create(state: "waiting", step_state: "failed", reason: reason, bound: false, base_sha: nil)

      expect(current["reason"]["actions"]).to eq([action("workflow cancel", "wr_1")] + accept_forms)
      expect(current["reason"]).not_to have_key("recovery")
    end

    %w[no_commit head_moved hooks_changed hidden_changed].each do |code|
      it "offers resume, resume --from and cancel for #{code}, with what to put back first" do
        failed("cause" => "guard", "guard" => code, "code" => code, "code_source" => "engine")

        expect(current["reason"]["actions"]).to eq([action("workflow resume", "wr_1"), action("workflow resume", "wr_1", "--from", "plan")] + accept_forms + [action("workflow cancel", "wr_1")])
        expect(current["reason"]["recovery"]).to match(/then resume/)
        expect(current["reason"]["recovery"]).to include("abc123") if code == "head_moved"
      end
    end

    %w[tracked_changed operation_in_progress].each do |code|
      it "offers resume, resume --from and cancel for #{code}, which the person can clear or a resume now passes" do
        failed("cause" => "guard", "guard" => code, "code" => code, "code_source" => "engine")

        expect(current["reason"]["actions"]).to eq([action("workflow resume", "wr_1"), action("workflow resume", "wr_1", "--from", "plan")] + accept_forms + [action("workflow cancel", "wr_1")])
      end
    end

    it "offers no accept-guard form for a guard cause resume --accept-guard does not take" do
      failed("cause" => "guard", "guard" => "config_changed", "code" => "config_changed", "code_source" => "engine")

      expect(current["reason"]["actions"]).to eq([action("workflow resume", "wr_1"), action("workflow resume", "wr_1", "--from", "plan"), action("workflow cancel", "wr_1")])
    end

    it "offers no accept-guard form for a failed check that is not a guard stop" do
      failed("code" => "test")

      expect(current["reason"]["actions"].flat_map { |each| each["args"] }).not_to include("--accept-guard")
    end

    describe "a token budget" do
      let(:steps) { [{"id" => "research", "title" => "Research", "timeout" => nil}, {"id" => "plan", "title" => "Plan", "timeout" => nil}] }

      def budgeted(used, state: "waiting", reason: nil, extra: nil, usage: {"input_tokens" => used}, **rest)
        create(state: state, step_state: "pending", reason: reason, bound: false, extra_tokens: extra,
          definition: {"max_attempts" => 6, "budget" => {"tokens" => 1000, "action" => "stop"}, "steps" => steps},
          steps: {"research" => {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed", "usage" => usage}]}, "plan" => {"state" => "pending", "attempts" => []}},
          **rest)
      end

      let(:held) { {"code" => "budget_spent", "since" => "2026-10-04T12:30:00Z", "details" => {"kind" => "budget", "step" => "plan", "used" => 1500, "allowance" => 1000}} }

      it "shows the budget as a minimum, and offers resume only with --extra-tokens" do
        budgeted(1500, reason: held, budget_hold: {})
        row = status.run("wr_1")["runs"].first

        expect(row["budget"]).to eq("tokens" => 1000, "action" => "stop", "extra_tokens" => 0, "allowance" => 1000, "used" => 1500, "counted" => 1, "uncounted" => 0, "estimated" => 0,
          "measured" => true, "spent" => true, "minimum" => true, "live" => nil, "live_spent" => false)
        need = [{"name" => "extra_tokens", "flag" => "--extra-tokens", "min" => 501, "suggested" => 100_000}]
        expect(row["current"]["reason"]["actions"]).to eq([action("workflow resume", "wr_1", needs: need), action("workflow cancel", "wr_1")])
      end

      it "shows the live figure beside the stored one, and live_spent once their sum reaches the allowance" do
        budgeted(600)
        allow(live_usage).to receive(:reading).and_return(300)
        budget = status.run("wr_1")["runs"].first["budget"]

        expect(budget).to include("used" => 600, "spent" => false, "live" => 300, "live_spent" => false)

        allow(live_usage).to receive(:reading).and_return(400)
        budget = status.run("wr_1")["runs"].first["budget"]

        expect(budget).to include("used" => 600, "spent" => false, "live" => 400, "live_spent" => true)
      end

      it "shows live as null when the reader has no figure" do
        budgeted(600)

        expect(status.run("wr_1")["runs"].first["budget"]).to include("live" => nil, "live_spent" => false)
      end

      it "offers resume with --extra-tokens alone for a held review round, which asks no attempt allowance" do
        create(state: "waiting", reason: held.merge("details" => held["details"].merge("review_round" => 1)), bound: false, budget_hold: {"review_round" => 1},
          definition: {"max_attempts" => 1, "budget" => {"tokens" => 1000, "action" => "stop"}, "steps" => steps},
          steps: {"research" => {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed", "usage" => {"input_tokens" => 1500}}]},
                  "plan" => {"state" => "reviewing", "review" => {"round" => 1, "delivery" => nil}, "attempts" => [{"n" => 1, "outcome" => "checks_passed"}]}})
        row = status.run("wr_1")["runs"].first

        need = [{"name" => "extra_tokens", "flag" => "--extra-tokens", "min" => 501, "suggested" => 100_000}]
        expect(row["current"]["reason"]["code"]).to eq("budget_spent")
        expect(row["current"]["reason"]["actions"]).to eq([action("workflow resume", "wr_1", needs: need), action("workflow cancel", "wr_1")])
      end

      it "stops asking once --extra-tokens was recorded" do
        budgeted(1500, reason: held, budget_hold: {}, extra: 600)

        expect(status.run("wr_1")["runs"].first["current"]["reason"]["actions"].first).to eq(action("workflow resume", "wr_1"))
        expect(status.run("wr_1")["runs"].first["budget"]).to include("allowance" => 1600, "spent" => false, "extra_tokens" => 600)
      end

      it "asks for --extra-tokens on a failed step's resume too, and reports uncounted attempts" do
        budgeted(0, state: "waiting", usage: nil, reason: {"code" => "failed_check", "since" => "t", "details" => {"step" => "plan", "cause" => "check"}})
        edit_run(store, "wr_1") { |stored| stored["steps"]["plan"] = {"state" => "failed", "attempts" => [{"n" => 1, "outcome" => "failed", "usage" => {"input_tokens" => 2000}}]} }
        row = status.run("wr_1")["runs"].first

        expect(row["budget"]).to include("used" => 2000, "counted" => 1, "uncounted" => 1, "spent" => true)
        expect(row["current"]["reason"]["actions"].first["needs"].map { |need| need["name"] }).to eq(["extra_tokens"])
      end

      it "says a budget is not measured when no attempt could be counted, and asks for nothing" do
        budgeted(0, usage: nil, state: "running", reason: nil)
        row = status.run("wr_1")["runs"].first

        expect(row["budget"]).to include("used" => 0, "counted" => 0, "uncounted" => 1, "measured" => false, "spent" => false, "minimum" => true)
      end

      it "leaves the key out for a run without a budget" do
        create

        expect(status.run("wr_1")["runs"].first).not_to have_key("budget")
      end

      it "is listed by --needs-me with the resume that needs --extra-tokens" do
        budgeted(1500, reason: held, budget_hold: {})
        rows = Workspace::WorkflowNeedsMe.new.rows(status.run("wr_1")["runs"])

        expect(rows.map { |row| [row["code"], row["step"]] }).to eq([["budget_spent", "plan"]])
        expect(rows.first["next_action"]["needs"]).to eq([{"name" => "extra_tokens", "flag" => "--extra-tokens", "min" => 501, "suggested" => 100_000}])
      end
    end

    describe "a run timeout" do
      let(:timed) { {"code" => "run_timed_out", "since" => "2026-10-04T12:55:00Z", "details" => {"kind" => "timeout", "step" => "plan"}} }

      def timed_run(timeout: 1200, **rest)
        create(state: "waiting", step_state: "pending", reason: timed, bound: false,
          definition: {"max_attempts" => 6, "timeout" => timeout, "timeout_action" => "hold", "steps" => [{"id" => "research", "title" => "Research", "timeout" => nil}, {"id" => "plan", "title" => "Plan", "timeout" => nil}]},
          **rest)
      end

      it "shows the deadline and offers resume only with --extra-time" do
        timed_run
        row = status.run("wr_1")["runs"].first

        expect(row["deadline"]).to eq("timeout" => 1200, "action" => "hold", "extra_seconds" => 0, "limit" => 1200, "used" => 1800.0, "spent" => true, "clock" => "wall")
        need = [{"name" => "extra_time", "flag" => "--extra-time", "min" => 601, "suggested" => 900}]
        expect(row["current"]["reason"]["actions"]).to eq([action("workflow resume", "wr_1", needs: need), action("workflow cancel", "wr_1")])
      end

      it "reads the clock as active once a heartbeat file exists" do
        heartbeat = File.join(@dir, "heartbeat")
        downtime = Workspace::WorkflowDowntime.new(heartbeat_path: heartbeat, downtime_path: File.join(@dir, "downtime"), downtime_after: -> { 60 }, clock: -> { now.first })
        timed_run
        wall = status.run("wr_1")["runs"].first["deadline"]["clock"]
        File.write(heartbeat, "x")
        active = described_class.new(store: store, panes: panes, snapshot_client: snapshot_client, ask_store_for: ->(_) { ask_store },
          gate_note: Workspace::WorkflowGateNote.new(notes: notes), clock: -> { now.first }, recovery_entry: ->(*) {}, downtime: downtime)

        expect([wall, active.run("wr_1")["runs"].first["deadline"]["clock"]]).to eq(%w[wall active])
      end

      it "has no deadline row without a timeout, and no need while time remains" do
        timed_run(timeout: 7200)
        row = status.run("wr_1")["runs"].first

        expect(row["deadline"]).to include("spent" => false, "limit" => 7200)
        expect(row["current"]["reason"]["actions"].first["needs"]).to eq([])
        create(state: "running")
        expect(status.run("wr_2")["runs"].first).not_to have_key("deadline")
      end

      it "reads the time need from the deadline when the budget is spent too" do
        timed_run(steps: {"research" => {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed", "usage" => {"input_tokens" => 1500}, "started_at" => "2026-10-04T12:30:00Z"}]}, "plan" => {"state" => "pending", "attempts" => []}})
        edit_run(store, "wr_1") do |run|
          run["definition"]["budget"] = {"tokens" => 1000, "action" => "stop"}
          run["reason"] = {"code" => "budget_spent", "since" => "2026-10-04T12:55:00Z", "details" => {"kind" => "budget", "step" => "plan", "run_timed_out" => {"kind" => "timeout"}}}
        end
        needs = status.run("wr_1")["runs"].first["current"]["reason"]["actions"].first["needs"]

        expect(needs.map { |each| each["name"] }).to eq(%w[extra_tokens extra_time])
      end

      it "gives limit_needs for a spent deadline, a spent budget, and none when neither is spent" do
        timed_run
        expect(status.limit_needs(store.run("wr_1"))).to eq([{"name" => "extra_time", "flag" => "--extra-time", "min" => 601, "suggested" => 900}])
        budgeted_run = create(state: "waiting", step_state: "pending", reason: nil, bound: false,
          definition: {"max_attempts" => 6, "budget" => {"tokens" => 1000, "action" => "stop"}, "steps" => [{"id" => "research", "title" => "Research", "timeout" => nil}, {"id" => "plan", "title" => "Plan", "timeout" => nil}]},
          steps: {"research" => {"state" => "passed", "attempts" => [{"n" => 1, "outcome" => "passed", "usage" => {"input_tokens" => 1500}}]}, "plan" => {"state" => "pending", "attempts" => []}})
        expect(status.limit_needs(store.run(budgeted_run["id"]))).to eq([{"name" => "extra_tokens", "flag" => "--extra-tokens", "min" => 501, "suggested" => 100_000}])
        calm = create(state: "running")
        expect(status.limit_needs(store.run(calm["id"]))).to eq([])
      end

      it "is listed by --needs-me" do
        timed_run

        expect(Workspace::WorkflowNeedsMe.new.rows(status.run("wr_1")["runs"]).map { |row| row["code"] }).to eq(["run_timed_out"])
      end
    end

    describe "once the run has made all its attempts" do
      let(:extra) { [{"name" => "extra_attempts", "flag" => "--extra-attempts", "min" => 1}] }

      def spent_run(max, reason)
        steps = [{"id" => "research", "title" => "Research", "timeout" => nil}, {"id" => "plan", "title" => "Plan", "timeout" => nil}]
        create(state: "waiting", step_state: "failed", reason: reason, bound: false, definition: {"max_attempts" => max, "steps" => steps})
      end

      it "offers resume and resume --from for a failed check only with --extra-attempts, read live rather than from the details" do
        spent_run(3, {"code" => "failed_check", "since" => "t", "details" => {"step" => "plan", "cause" => "check", "attempts" => 99, "max_attempts" => 99}})

        expect(current["reason"]["actions"]).to eq([action("workflow resume", "wr_1", needs: extra),
          action("workflow resume", "wr_1", "--from", "plan", needs: extra), action("workflow cancel", "wr_1")])
      end

      it "asks for the step's shortfall when only the step has spent its own cap" do
        steps = [{"id" => "research", "title" => "Research", "timeout" => nil}, {"id" => "plan", "title" => "Plan", "timeout" => nil, "max_attempts" => 1}]
        create(state: "waiting", step_state: "failed", reason: {"code" => "failed_check", "since" => "t", "details" => {"step" => "plan", "cause" => "check"}},
          bound: false, definition: {"max_attempts" => 9, "steps" => steps})

        resume = current["reason"]["actions"].find { |each| each["action"] == "workflow resume" }
        expect(resume["needs"]).to eq([{"name" => "extra_attempts", "flag" => "--extra-attempts", "min" => 2}])
      end

      it "stops asking once the allowance was raised" do
        run = spent_run(3, {"code" => "failed_check", "since" => "t", "details" => {"step" => "plan", "cause" => "check", "attempts" => 3, "max_attempts" => 3}})
        edit_run(store, run["id"]) { |stored| stored["extra_attempts"] = 1 }

        expect(current["reason"]["actions"].first).to eq(action("workflow resume", "wr_1"))
      end

      {
        "a delivery's resume and --from" => [{"code" => "waiting_you", "since" => "t", "details" => {"kind" => "delivery", "step" => "plan"}}, 2],
        "a parked resume that ended" => [{"code" => "waiting_you", "since" => "t", "details" => {"kind" => "dispatch", "error" => "attempts_spent"}}, 1],
        "a gone pane" => [{"code" => "pane_gone", "since" => "t", "details" => {}}, 1],
        "a retry's backoff" => [{"code" => "retry_backoff", "since" => "t", "details" => {"step" => "plan"}}, 1]
      }.each do |name, (reason, count)|
        it "asks for it on #{name}" do
          spent_run(3, reason)

          resumes = current["reason"]["actions"].select { |each| each["action"] == "workflow resume" }
          expect(resumes.size).to eq(count)
          expect(resumes.map { |each| each["needs"] }).to all(eq(extra))
        end
      end

      it "asks for it on a held retry, which also needs a pane" do
        run = spent_run(3, {"code" => "retry_backoff", "since" => "t", "details" => {"step" => "plan"}})
        edit_run(store, run["id"]) { |stored| stored["backoff"] = {"blocked" => "pane_gone", "to" => "research"} }

        expect(current["reason"]["actions"].first["needs"]).to eq([{"name" => "pane", "flag" => "--pane"}] + extra)
      end

      it "asks for it on a gate's reject, alongside the note" do
        gate = {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "gate", "step" => "plan", "artifacts" => []}}
        steps = [{"id" => "research", "title" => "Research", "timeout" => nil}, {"id" => "plan", "title" => "Plan", "timeout" => nil}]
        create(state: "waiting", step_state: "passed", reason: gate, bound: false, definition: {"max_attempts" => 3, "steps" => steps})

        actions = current["reason"]["actions"]
        expect(actions.find { |each| each["action"] == "workflow reject" }["needs"]).to eq([{"name" => "note", "flag" => "--note"}] + extra)
        expect(actions.find { |each| each["action"] == "workflow approve" }["needs"]).to eq([])
      end

      # A stored reason on a step that reads running shows through status while the agent's pane is bound and not hidden.
      def actions_of(reason, step_state, bound: true)
        run = spent_run(3, reason)
        panes.bind(workspace: "app", pane: "%5", run_id: run["id"]) if bound
        edit_run(store, run["id"]) { |stored| stored["steps"]["plan"]["state"] = step_state }
        status.run(run["id"])["runs"].first.dig("current", "reason", "actions").select { |each| each["action"] == "workflow resume" }
      end

      it "leaves a plain resume unmarked for a running step, which it would only look at, but marks --from" do
        delivery = {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "delivery", "step" => "plan"}}

        expect(actions_of(delivery, "running")).to eq([action("workflow resume", "wr_1"), action("workflow resume", "wr_1", "--from", "plan", needs: extra)])
        # An incomplete turn shows only once the pane has stopped working.
        allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0).and_return({"panes" => [{"pane_id" => "%5", "kind" => "claude", "state" => "idle"}]})
        expect(actions_of({"code" => "turn_ended_incomplete", "since" => "t", "details" => {}}, "running")).to eq([action("workflow resume", "wr_2")])
      end

      it "leaves a parked resume's plain resume over a checking step unmarked" do
        reason = {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "dispatch", "error" => "parked_timeout"}}

        expect(actions_of(reason, "checking")).to eq([action("workflow resume", "wr_1")])
        expect(actions_of(reason, "failed")).to eq([action("workflow resume", "wr_2", needs: extra)])
      end

      it "keeps a gone pane's resume marked over a running step, since it needs --pane" do
        expect(actions_of({"code" => "pane_gone", "since" => "t", "details" => {}}, "running", bound: false)).to eq([action("workflow resume", "wr_1", needs: extra)])
      end

      it "takes the minimum from the overrun and from a stored extra_attempts" do
        run = spent_run(3, {"code" => "failed_check", "since" => "t", "details" => {"step" => "plan", "cause" => "check"}})
        edit_run(store, run["id"]) { |stored| stored["extra_attempts"] = 2 }
        expect(current["reason"]["actions"].first["needs"]).to eq([])

        edit_run(store, run["id"]) { |stored| stored["steps"]["plan"]["attempts"] += [{"n" => 3}, {"n" => 4}, {"n" => 5}] }
        # made 6 of 5: one below the minimum of 2 is refused by the engine, exactly at it is not
        expect(current["reason"]["actions"].first["needs"].first).to include("min" => 2)
        expect(Workspace::WorkflowEngine.extra_attempts_needed(stored_run(store, "wr_1"))).to eq(2)
      end

      it "does not ask while attempts are left" do
        spent_run(6, {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "delivery", "step" => "plan"}})

        expect(current["reason"]["actions"].flat_map { |each| each["needs"] }).to eq([])
      end
    end

    it "offers resume for a failed check" do
      failed("cause" => "check", "code" => "check_failed", "code_source" => "engine")

      expect(current["reason"]["actions"].map { |each| each["action"] }).to eq(["workflow resume", "workflow resume", "workflow cancel"])
    end

    it "shows the run's base_sha in its row" do
      failed("cause" => "guard", "guard" => "head_moved")

      expect(status.run("wr_1")["runs"].first["base_sha"]).to eq("abc123")
    end

    it "shows an agent's code with its source" do
      failed("cause" => "reported", "code" => "not_reproduced", "code_source" => "agent")

      expect(current["reason"]["details"]).to include("code" => "not_reproduced", "code_source" => "agent")
    end
  end

  describe "a parked resume" do
    let(:stored_reason) do
      {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "dispatch", "step" => "plan", "pane" => "%5", "error" => "pane_busy", "message" => "busy"}}
    end
    let(:park) do
      {"id" => "abc", "from" => "plan", "note" => "the secret word", "pane" => nil, "turn_over" => nil,
       "requested_at" => "2026-10-04T12:30:00Z", "expires_at" => "2026-10-04T13:30:00Z", "retries" => 0}
    end

    def parked_run(state: "waiting", step_state: "waiting", reason: stored_reason, park_fields: {}, **rest)
      create(state: state, step_state: step_state, reason: reason, parked: park.merge(park_fields), **rest)
    end

    it "hides the stored reason, shows the flag, and never the note" do
      parked_run

      result = status.run("wr_1")

      expect(current["reason"]).to be_nil
      expect(current["flags"]).to eq(["parked"])
      expect(current["parked"]).to eq("pane" => "%5", "from" => "plan", "requested_at" => "2026-10-04T12:30:00Z", "expires_at" => "2026-10-04T13:30:00Z")
      expect(result.to_json).not_to include("secret")
    end

    it "adds no parked key for a run with no park" do
      create

      expect(current).not_to have_key("parked")
    end

    it "shows the park's target as the run's pane" do
      parked_run(park_fields: {"pane" => "%9"})

      expect(status.run("wr_1")["runs"].first["pane"]).to eq("%9")
      expect(current["parked"]).to include("pane" => "%9")
    end

    it "still shows a permission prompt" do
      parked_run(state: "running", step_state: "running", reason: nil)
      snapshot["panes"].first.merge!("state" => "waiting", "waiting_since" => "2026-10-04T12:50:00Z", "waiting_message" => "Claude needs your permission")

      expect(current["reason"]).to include("code" => "waiting_you")
      expect(current["reason"]["details"]).to include("kind" => "prompt", "pane" => "%5")
    end

    it "shows a permission prompt on a run with no binding yet, from its pane" do
      parked_run(bound: false)
      snapshot["panes"].first.merge!("state" => "waiting", "waiting_since" => "2026-10-04T12:50:00Z", "waiting_message" => "Claude needs your permission")

      expect(current["reason"]["details"]).to include("kind" => "prompt", "pane" => "%5")
    end

    it "does not read a run with no binding yet as pane_gone" do
      parked_run(state: "running", step_state: "running", reason: nil, bound: false)

      expect(current["reason"]).to be_nil
    end

    it "shows parked_timeout past expires_at, worked out when read" do
      parked_run
      now[0] += 3600

      expect(current["reason"]).to include("code" => "waiting_you", "since" => "2026-10-04T13:30:00Z")
      expect(current["reason"]["details"]).to eq("kind" => "dispatch", "step" => "plan", "pane" => "%5", "workspace" => "app", "error" => "parked_timeout",
        "message" => Workspace::WorkflowEngine.park_timeout_message("%5"))
      expect(current["reason"]["actions"]).to eq([action("workflow resume", "wr_1"), action("workflow cancel", "wr_1")])
      expect(current["flags"]).to eq([])
      expect(current).not_to have_key("parked")
    end

    it "keeps the gate reason of an expired park at a waiting gate" do
      gate = {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "gate", "step" => "plan", "artifacts" => []}}
      steps = {"research" => {"state" => "passed", "attempts" => [{"n" => 1}]},
               "plan" => {"state" => "passed", "gate" => {"state" => "waiting"}, "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:30:00Z"}]}}
      parked_run(reason: gate, step_state: "passed", steps: steps)
      now[0] += 3600

      expect(current["reason"]["code"]).to eq("waiting_you")
      expect(current["reason"]["details"]).to include("kind" => "gate")
      expect(current["reason"]["details"]).not_to include("error" => "parked_timeout")
    end

    it "names the unrecorded check in the timeout of a checking step" do
      parked_run(state: "running", step_state: "checking", reason: nil)
      now[0] += 3600

      expect(status.run("wr_1")["runs"].first["state"]).to eq("waiting")
      expect(current["reason"]["details"]["message"]).to eq(Workspace::WorkflowEngine.park_timeout_message("%5", checking: true))
    end

    it "warns that a parked run will not move with no daemon" do
      parked_run
      panes.daemon = false

      expect(status.run("wr_1")["warnings"].first).to include("Workflow run wr_1 will not move")
    end
  end

  describe "a rejected gate" do
    it "shows as rejected on the step's row" do
      run = create(state: "running", step_state: "running")
      edit_run(store, run["id"]) { |stored| stored["steps"]["plan"]["gate"] = {"state" => "rejected", "attempt" => 1} }

      expect(status.run("wr_1")["runs"].first["steps"].last["gate"]).to eq("rejected")
    end
  end

  describe "#in_project" do
    let(:ids) { %w[wr_1 wr_2 wr_3 wr_4 wr_5 wr_6 wr_7] }
    let(:member) { Workspace::ProjectCatalog::Member }
    let(:project) do
      Workspace::ProjectCatalog::Project.new(name: "app", id: "/src/app/.git", path: "/src/app", vcs: "git",
        members: [member.new(workspace: "app", kind: "main"), member.new(workspace: "app.worktree-x", kind: "worktree")])
    end

    def finish(id, ended_at)
      edit_run(store, id) { |run| run.merge!("state" => "completed", "ended_at" => ended_at) }
    end

    def ids_in(project)
      status.in_project(project)["runs"].map { |run| run["id"] }
    end

    before do
      allow(snapshot_client).to receive(:fetch).and_return("panes" => [])
    end

    it "reads no finished run with going, at either scope" do
      create(workspace: "app", bound: false)
      expect(store).not_to receive(:finished)

      expect(status.in_project(project, going: true)["runs"].map { |run| run["id"] }).to eq(["wr_1"])
      expect(status.runs(all: true, going: true)["runs"].map { |run| run["id"] }).to eq(["wr_1"])
    end

    it "drops finished runs with going, and runs that ended before since, without presenting them" do
      create(workspace: "app", bound: false)
      create(workspace: "app", bound: false)
      create(workspace: "app", bound: false)
      finish("wr_2", "2026-10-04T12:50:00Z")
      finish("wr_3", "2026-10-03T12:00:00Z")
      presented = []
      allow(store).to receive(:events_path) do |id|
        presented << id
        "/events/#{id}"
      end

      expect(status.in_project(project, going: true)["runs"].map { |run| run["id"] }).to eq(["wr_1"])
      expect(presented).to eq(["wr_1"])

      presented.clear
      expect(status.in_project(project, since: Time.utc(2026, 10, 4, 12, 30))["runs"].map { |run| run["id"] }).to eq(%w[wr_1 wr_2])
      expect(presented).to eq(%w[wr_1 wr_2])
    end

    it "lists a member's active runs, then its finished runs, leaving out another project's" do
      create(workspace: "app", project: "renamed-since", bound: false)
      create(workspace: "app.worktree-x", bound: false)
      create(workspace: "other", project: "other", bound: false)
      finish("wr_1", "2026-10-04T12:50:00Z")

      expect(ids_in(project)).to eq(%w[wr_2 wr_1])
    end

    it "keeps the finished run of a worktree that is no longer a member" do
      create(workspace: "app.worktree-gone", project: "app", bound: false)
      create(workspace: "other.worktree-z", project: "other", bound: false)
      finish("wr_1", "2026-10-04T12:50:00Z")
      finish("wr_2", "2026-10-04T12:51:00Z")

      expect(ids_in(project)).to eq(%w[wr_1])
    end

    it "matches a run by its stored project when the workspace name is not a member's" do
      create(workspace: "renamed", project: "app", bound: false)

      expect(ids_in(project)).to eq(["wr_1"])
    end

    it "matches the name prefix of a worktree workspace when the stored project differs" do
      create(workspace: "Notes.worktree-y", project: "notes", bound: false)
      notes = Workspace::ProjectCatalog::Project.new(name: "Notes", id: "/src/n/.git", path: "/src/n", vcs: "git", members: [])

      expect(ids_in(notes)).to eq(["wr_1"])
      expect(ids_in(project)).to eq([])
    end

    it "names a malformed run in a warning and shows the rest" do
      create(workspace: "app", bound: false)
      create(workspace: "app", bound: false)
      path = File.join(@dir, "runs", "wr_2.json")
      run = JSON.parse(File.read(path))
      run["steps"]["plan"]["attempts"].last["started_at"] = "yesterday"
      run["definition"]["steps"].last["timeout"] = 60
      File.write(path, JSON.generate(run))
      allow(panes).to receive(:alive?).and_return(true)

      result = status.in_project(project)

      expect(result["runs"].map { |each| each["id"] }).to eq(["wr_1"])
      expect(result["warnings"].join).to include("Workflow run wr_2 can't be shown")
    end

    it "says by #in_project? whether one stored run belongs, by member, stored project or worktree prefix" do
      expect(status.in_project?({"workspace" => "app"}, project)).to be true
      expect(status.in_project?({"workspace" => "elsewhere", "project" => "app"}, project)).to be true
      expect(status.in_project?({"workspace" => "app.worktree-y"}, project)).to be true
      expect(status.in_project?({"workspace" => "other", "project" => "other"}, project)).to be false
    end

    it "does not match a run with no workspace to a member with none" do
      bare = Workspace::ProjectCatalog::Project.new(name: "app", id: "/src/app/.git", path: "/src/app", vcs: "git", members: [member.new(workspace: nil, kind: "main")])
      expect(status.in_project?({"workspace" => nil}, bare)).to be false
    end

    it "leaves #runs for a workspace on the runs still going, oldest first" do
      create(workspace: "app", bound: false, created_at: "2026-10-04T12:10:00Z")
      create(workspace: "app", bound: false, created_at: "2026-10-04T12:05:00Z")
      create(workspace: "app", bound: false)
      finish("wr_3", "2026-10-04T12:50:00Z")

      expect(status.runs(workspace: "app")["runs"].map { |run| run["id"] }).to eq(%w[wr_2 wr_1])
    end
  end
  describe "current.turn_failed" do
    let(:since) { "2026-10-04T12:45:00Z" }
    let(:entry) { nil }

    before do
      snapshot["panes"].first.merge!("state" => "idle", "turn_failed" => true, "turn_failed_since" => since, "session_id" => "s1")
      @recovery_entry = entry
    end

    it "is absent when the pane's turn has not failed" do
      create
      snapshot["panes"].first.delete("turn_failed")
      expect(current).not_to have_key("turn_failed")
    end

    it "has the JSON shape and no attempts without a recovery entry" do
      create
      expect(current["turn_failed"]).to eq("since" => since, "attempts" => nil, "max_attempts" => 12, "gave_up" => false)
    end

    context "with an entry of the pane's session" do
      let(:entry) { {"session_id" => "s1", "phase" => "waiting", "attempts" => 4} }

      it "shows its attempts" do
        create
        expect(current["turn_failed"]).to include("attempts" => 4, "gave_up" => false)
      end
    end

    context "with an entry of another session" do
      let(:entry) { {"session_id" => "other", "phase" => "gave_up", "attempts" => 12, "gave_up_at" => "2026-10-04T12:50:00Z"} }

      it "ignores it" do
        create
        expect(current["turn_failed"]).to include("attempts" => nil, "gave_up" => false)
      end
    end

    it "shows a give-up made at or after the failure, and ignores an older one" do
      create
      @recovery_entry = {"session_id" => "s1", "phase" => "gave_up", "attempts" => 12, "gave_up_at" => "2026-10-04T12:45:00Z"}
      expect(current["turn_failed"]).to include("attempts" => 12, "gave_up" => true)
      @recovery_entry = {"session_id" => "s1", "phase" => "gave_up", "attempts" => 12, "gave_up_at" => "2026-10-04T12:30:00Z"}
      expect(current["turn_failed"]).to include("attempts" => nil, "gave_up" => false)
    end

    it "shows a failure with no turn_failed_since, taking the time from the entry of the session when it has one" do
      create
      snapshot["panes"].first.delete("turn_failed_since")
      expect(current["turn_failed"]).to include("since" => nil, "attempts" => nil)
      @recovery_entry = {"session_id" => "s1", "phase" => "waiting", "attempts" => 2, "failed_at" => "2026-10-04T12:44:00Z"}
      expect(current["turn_failed"]).to include("since" => "2026-10-04T12:44:00Z", "attempts" => 2)
    end

    it "is absent for a run that has a reason" do
      create(state: "waiting", step_state: "waiting", reason: {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "gate", "step" => "plan", "artifacts" => []}})
      expect(current).not_to have_key("turn_failed")
    end

    it "is absent for a parked run" do
      create(parked: {"id" => "abc", "from" => "plan", "note" => "n", "pane" => nil, "turn_over" => nil, "requested_at" => "2026-10-04T12:30:00Z", "expires_at" => "2026-10-04T13:30:00Z", "retries" => 0})
      expect(current).not_to have_key("turn_failed")
    end

    it "is absent for a finished run" do
      create
      edit_run(store, "wr_1") { |run| run.merge!("state" => "completed", "ended_at" => "2026-10-04T12:50:00Z") }
      expect(status.run("wr_1")["runs"].first["current"]).not_to have_key("turn_failed")
    end

    it "sits beside a stuck stall noted for the cause turn_failed" do
      create
      edit_run(store, "wr_1") { |run| run["sweep"] = {"step" => "plan", "attempt" => 2, "stalled" => {"turn_failed" => since}, "recovered" => {}} }
      expect(current["stuck"]).to include("code" => "stalled", "cause" => "turn_failed", "since" => since)
      expect(current["turn_failed"]).to include("since" => since)
    end
  end

  describe "current.stuck" do
    def mark(stalled: {}, recovered: {}, step: "plan", attempt: 2)
      edit_run(store, "wr_1") { |run| run["sweep"] = {"step" => step, "attempt" => attempt, "stalled" => stalled, "recovered" => recovered} }
    end

    let(:stall) { {"agent_gone" => "2026-10-04T12:41:00Z"} }

    before { snapshot["panes"].first["state"] = "idle" }

    it "is absent for a run stored without sweep marks" do
      create
      expect(current).not_to have_key("stuck")
    end

    it "shows a stall the sweep noted, with its time and a resume" do
      create
      mark(stalled: stall)

      expect(current["stuck"]).to eq("code" => "stalled", "cause" => "agent_gone", "since" => "2026-10-04T12:41:00Z",
        "actions" => [action("workflow resume", "wr_1"), action("workflow resume", "wr_1", "--restart-step"), action("workflow cancel", "wr_1")])
    end

    it "offers no restart for a pane_gone stall on a closed attempt" do
      create
      edit_run(store, "wr_1") { |run| run["steps"]["plan"]["attempts"].last["ended_at"] = "2026-10-04T12:45:00Z" }
      mark(stalled: {"pane_gone" => "2026-10-04T12:41:00Z"})

      expect(current["stuck"]["actions"]).to eq([action("workflow resume", "wr_1"), action("workflow cancel", "wr_1")])
    end

    it "is absent for a stale mark on a pane that is working again" do
      create
      snapshot["panes"].first["state"] = "working"
      mark(stalled: stall)
      expect(current).not_to have_key("stuck")
    end

    it "keeps the stall listed when the pane can't be read" do
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::Error.new("down", code: "daemon_unavailable"))
      create
      mark(stalled: stall)
      expect(current["stuck"]).to include("code" => "stalled")
    end

    it "is absent for a stall the sweep has since ended, even when the pane can't be read" do
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::Error.new("down", code: "daemon_unavailable"))
      create
      mark(stalled: stall, recovered: {"agent_gone" => "2026-10-04T12:50:00Z"})
      expect(current).not_to have_key("stuck")
    end

    it "is absent for a step that is checking, or a line still on its way" do
      create(step_state: "checking")
      mark(stalled: stall)
      expect(current).not_to have_key("stuck")
      edit_run(store, "wr_1") { |run| run["steps"]["plan"]["state"] = "running" }
      allow(Workspace::WorkflowEngine).to receive(:delivery).and_return(:delivering)
      expect(current).not_to have_key("stuck")
    end

    it "is absent while a turn_ended_background hold stands" do
      create(state: "waiting", reason: {"code" => "turn_ended_background", "since" => "2026-10-04T12:00:00Z", "details" => {}})
      mark(stalled: stall)
      expect(current).not_to have_key("stuck")
    end

    it "leaves out a stall that was put right, and marks of another attempt" do
      create
      mark(stalled: stall, recovered: {"agent_gone" => "2026-10-04T12:42:00Z"})
      expect(current).not_to have_key("stuck")
      mark(stalled: stall, attempt: 1)
      expect(current).not_to have_key("stuck")
    end

    it "shows an idle pane on a running step as idle, once the turn's end is known" do
      create
      snapshot["panes"].first["main_turn_over_since"] = "2026-10-04T12:45:00Z"

      expect(current["flags"]).to eq(["idle"])
      expect(current["stuck"]).to include("code" => "idle", "cause" => nil, "since" => "2026-10-04T12:45:00Z")
    end

    it "is not stuck while the idle pane has no turn end yet" do
      create
      expect(current["flags"]).to eq(["idle"])
      expect(current).not_to have_key("stuck")
    end

    it "is absent for a live parked resume, whatever the marks say" do
      create(parked: {"from" => "%9", "requested_at" => "2026-10-04T12:55:00Z", "expires_at" => "2026-10-04T13:30:00Z", "pane" => "%5"})
      mark(stalled: stall)
      expect(current["flags"]).to include("parked")
      expect(current).not_to have_key("stuck")
    end

    it "is absent while a reason shows" do
      create(bound: false)
      mark(stalled: stall)
      expect(current["reason"]["code"]).to eq("pane_gone")
      expect(current).not_to have_key("stuck")
    end
  end

  describe "current.infra_retry" do
    let(:mark) { {"cause" => "pane_gone", "n" => 1, "max" => 2, "scheduled_at" => "2026-10-04T12:58:00Z", "due" => "2026-10-04T13:04:00Z"} }

    def retry_mark(extra = {}, stalled: {"pane_gone" => "2026-10-04T12:58:00Z"}, recovered: {})
      edit_run(store, "wr_1") do |run|
        run["sweep"] = {"step" => "plan", "attempt" => 2, "stalled" => stalled, "recovered" => recovered, "infra_retry" => mark.merge(extra)}
      end
    end

    before { snapshot["panes"].first["state"] = "idle" }

    it "is nil for a run with no mark" do
      create
      expect(current["infra_retry"]).to be_nil
    end

    it "shows a waiting or due restart as scheduled, and the stall's code stays stalled" do
      create
      retry_mark
      expect(current["infra_retry"]).to eq("cause" => "pane_gone", "n" => 1, "max" => 2, "due" => "2026-10-04T13:04:00Z", "state" => "scheduled", "reason" => nil)
      expect(current["stuck"]).to include("code" => "stalled", "cause" => "pane_gone")
      now[0] = Time.utc(2026, 10, 4, 13, 5, 0)
      expect(current["infra_retry"]["state"]).to eq("scheduled")
    end

    it "shows a claimed restart, fresh or stale, as restarting" do
      create
      retry_mark({"claimed_at" => "2026-10-04T12:59:00Z", "claimed_by" => {"pid" => 1, "started" => "x"}})
      expect(current["infra_retry"]["state"]).to eq("restarting")
      now[0] = Time.utc(2026, 10, 4, 13, 10, 0)
      expect(current["infra_retry"]["state"]).to eq("restarting")
    end

    it "shows a given-up restart as exhausted with its reason, still stalled" do
      create
      retry_mark({"given_up" => {"at" => "2026-10-04T13:00:00Z", "reason" => "retries_spent"}})
      expect(current["infra_retry"]).to include("state" => "exhausted", "reason" => "retries_spent")
      expect(current["stuck"]["code"]).to eq("stalled")
    end

    it "shows nothing for an ended mark, or a recovered stall whose mark was never ended" do
      create
      retry_mark({"ended" => {"at" => "2026-10-04T12:59:00Z", "reason" => "recovered"}})
      expect(current["infra_retry"]).to be_nil
      retry_mark({}, recovered: {"pane_gone" => "2026-10-04T12:59:00Z"})
      expect(current["infra_retry"]).to be_nil
    end

    it "still shows a scheduled restart while the run is paused" do
      create(paused: {"since" => "2026-10-04T12:59:00Z", "by" => "zach"})
      retry_mark
      expect(current["infra_retry"]).to include("state" => "scheduled")
      expect(current["reason"]["code"]).to eq("paused")
    end
  end

  it "leaves the focus action out when the run has no pane" do
    create(pane: nil, bound: false, state: "waiting", step_state: "passed", reason: {"code" => "turn_ended_incomplete", "since" => "2026-10-04T12:00:00Z", "details" => {}})
    snapshot["panes"] = []
    expect(current["reason"]["actions"]).to eq([action("workflow resume", "wr_1"), action("workflow cancel", "wr_1")])
  end

  it "asks every workspace's daemon at the same time, not one after another" do
    started = Queue.new
    gave_up = Queue.new
    allow(snapshot_client).to receive(:fetch) do |_workspace, **|
      started << 1
      # Returns once all three have started: serial reads would wait here for the cap.
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      sleep 0.01 while started.size < 3 && Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      gave_up << 1 if started.size < 3
      snapshot
    end
    3.times { |i| create(workspace: "ws#{i}", pane: "%#{i}") }

    result = status.runs

    expect(gave_up.size).to eq(0)
    expect(started.size).to eq(3)
    expect(result).to include("unreadable" => 0)
    expect(result["runs"].size).to eq(3)
  end

  context "with a short snapshot timeout and grace" do
    let(:snapshot_timeout) { 0.05 }
    let(:list_grace) { 0.05 }

    it "reads a daemon that does not answer by the shared deadline as no answer, with a warning" do
      allow(snapshot_client).to receive(:fetch) { |*, **| sleep 30 }
      create

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = status.runs
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(result["warnings"].join).to include("did not answer")
      expect(result["runs"].size).to eq(1)
      expect(snapshot_client).to have_received(:fetch).with("app", timeout: 0.05)
      expect(elapsed).to be < 0.5
    end
  end

  it "asks a workspace's daemon once for a whole list" do
    create
    create(pane: "%6", bound: false)
    status.runs
    expect(snapshot_client).to have_received(:fetch).with("app", timeout: 1.0).at_most(:once)
  end

  it "asks a daemon that did not answer once, and warns" do
    allow(snapshot_client).to receive(:fetch).and_raise(Workspace::Error.new("down", code: "daemon_unavailable"))
    create
    create(pane: "%6", bound: true)
    result = status.runs
    expect(snapshot_client).to have_received(:fetch).once
    expect(result["warnings"].size).to eq(1)
  end

  describe "a run being reviewed (spec/fixtures/workflow_runs/reviewing.json)" do
    let(:round_start) { "2026-10-04T12:59:00.000Z" }
    let(:snapshot) { {"panes" => [{"pane_id" => "%9", "kind" => "claude", "state" => "working"}]} }

    def load_fixture(round: {}, reason: nil, state: "running", &edit)
      fixture = JSON.parse(File.read(File.join(PROJECT_ROOT, "spec/fixtures/workflow_runs/reviewing.json")))
      fixture["state"] = state
      fixture["reason"] = reason
      fixture["steps"]["build"]["review"] = {"round" => 1, "delivery" => nil, "started_at" => round_start, "pending" => ["skeptic"], "redeliveries" => 0, "pane" => "%9"}.merge(round)
      edit&.call(fixture)
      FileUtils.mkdir_p(File.join(@dir, "runs"))
      File.write(File.join(@dir, "runs", "wr_simulated.json"), JSON.generate(fixture))
      panes.bind(workspace: "simulation", pane: "%sim", run_id: "wr_simulated")
    end

    def review_status = status.run("wr_simulated")["runs"].first

    before { allow(snapshot_client).to receive(:fetch).with("simulation", timeout: 1.0) { snapshot } }

    it "shows round K of M, the approvals, the pending reviewers and the review pane, with no reason" do
      load_fixture

      shown = review_status

      expect(shown["state"]).to eq("running")
      expect(shown["current"]).to include("step" => "build", "state" => "reviewing", "reason" => nil, "flags" => [])
      expect(shown["current"]["review"]).to eq({"round" => 1, "max_rounds" => 6, "extra_rounds" => 0, "need" => 1, "must" => [], "approvals" => 0, "pending" => ["skeptic"],
                                                "pane" => "%9", "window" => nil, "delivery" => nil, "started_at" => round_start, "stopped" => false,
                                                "held" => nil, "next_round" => nil, "rerun" => nil, "rounds_spent" => false, "reviews" => []})
      expect(shown["steps"].first).to include("id" => "build", "state" => "reviewing", "review_rounds" => 1)
      expect(shown["steps"].last).not_to have_key("review_rounds")
    end

    it "applies the 30 minute default to a stored review with no timeout, counted from the round's start" do
      without_timeout = ->(fixture) { fixture["definition"]["steps"].first["review"].delete("timeout") }
      load_fixture(round: {"started_at" => "2026-10-04T12:29:59.000Z"}, &without_timeout)
      expect(review_status["current"]["flags"]).to eq(["timed_out"])

      load_fixture(round: {"started_at" => "2026-10-04T12:30:00.000Z"}, &without_timeout)
      expect(review_status["current"]["flags"]).to eq([])
    end

    it "flags a round past review.timeout, counted from the round's start, and a round being delivered" do
      load_fixture(round: {"started_at" => "2026-10-04T12:20:00.000Z"})
      expect(review_status["current"]["flags"]).to eq(["timed_out"])

      load_fixture(round: {"delivery" => "delivering"})
      expect(review_status["current"]["flags"]).to eq(["delivering"])
    end

    it "leaves the time the run was paused on the step out of the round's clock, and no other reason's" do
      span = ->(code) { ->(fixture) { fixture["reasons"] << {"code" => code, "since" => "2026-10-04T12:25:00Z", "until" => "2026-10-04T12:45:00Z", "step" => "build"} } }
      load_fixture(round: {"started_at" => "2026-10-04T12:20:00.000Z"}, &span.call("paused"))
      expect(review_status["current"]["flags"]).to eq([])

      load_fixture(round: {"started_at" => "2026-10-04T12:20:00.000Z"}, &span.call("waiting_you"))
      expect(review_status["current"]["flags"]).to eq(["timed_out"])
    end

    it "reads the review pane, not the author's, and reports its permission prompt as waiting_you" do
      snapshot["panes"] = [{"pane_id" => "%9", "kind" => "claude", "state" => "waiting", "waiting_since" => "2026-10-04T12:59:30Z", "waiting_message" => "Run rm?"},
        {"pane_id" => "%sim", "kind" => "claude", "state" => "working"}]
      load_fixture

      shown = review_status

      expect(shown["state"]).to eq("waiting")
      expect(shown["current"]["reason"]).to eq({"code" => "waiting_you", "since" => "2026-10-04T12:59:30Z",
        "details" => {"kind" => "prompt", "step" => "build", "pane" => "%9", "message" => "Run rm?", "role" => "reviewer"},
        "actions" => [action("focus", "simulation", "--pane", "%9")]})
    end

    it "reports a permission request in the review pane as kind permission for the reviewer" do
      snapshot["panes"] = [{"pane_id" => "%9", "kind" => "claude", "state" => "waiting", "waiting_since" => "2026-10-04T12:59:30Z", "waiting_message" => "Run rm?",
                            "waiting_reason" => "waiting_permission", "waits" => [{"agent_id" => "a", "tool" => "Bash", "input" => "rm x", "permission" => true, "since" => "2026-10-04T12:59:30Z"}]},
        {"pane_id" => "%sim", "kind" => "claude", "state" => "working"}]
      load_fixture

      expect(review_status["current"]["reason"]["details"]).to include("kind" => "permission", "role" => "reviewer", "reason" => "waiting_permission", "tool" => "Bash", "summary" => "rm x", "pane" => "%9")
    end

    describe "a round whose delivery failed after its line may have been typed" do
      let(:typed) { {"delivery" => "failed", "kick_at" => "2026-10-04T12:59:01.000Z", "failure" => {"code" => "connection_failed", "message" => "gone", "at" => "2026-10-04T12:59:02Z", "typed" => true}} }

      it "reads its review pane, so a permission prompt there is waiting_you for the reviewer, and needs-me lists the run" do
        snapshot["panes"] = [{"pane_id" => "%9", "kind" => "claude", "state" => "waiting", "waiting_since" => "2026-10-04T12:59:30Z", "waiting_message" => "Run rm?"}]
        load_fixture(round: typed)

        shown = review_status

        expect(shown["current"]["reason"]).to include("code" => "waiting_you", "details" => include("kind" => "prompt", "role" => "reviewer", "pane" => "%9"))
        needs = Workspace::WorkflowNeedsMe.new(clock: -> { Time.utc(2026, 10, 4, 13) }).rows([shown])
        expect(needs.map { |each| each["run"] }).to eq(["wr_simulated"])
      end

      it "shows what a round refused as busy saw, and no key for a failure that carries nothing" do
        failure = {"code" => "pane_busy", "message" => "busy", "reason" => "working", "at" => "2026-10-04T12:59:02Z", "seen" => {"state" => "working", "changed_by" => "screen"}}
        load_fixture(round: {"delivery" => "failed", "pane" => "%9", "kick_at" => "2026-10-04T12:59:01.000Z", "failure" => failure})
        expect(review_status["current"]["review"]["refusal"]).to eq("error" => "pane_busy", "message" => "busy", "reason" => "working", "seen" => failure["seen"])

        load_fixture(round: typed)
        expect(review_status["current"]["review"]).not_to have_key("refusal")
      end

      it "reads no pane for a failed delivery that proves nothing was typed" do
        load_fixture(round: {"delivery" => "failed", "pane" => "%9", "kick_at" => "2026-10-04T12:59:01.000Z", "failure" => {"code" => "pane_busy", "at" => "2026-10-04T12:59:02Z"}})
        review_status
        expect(snapshot_client).not_to have_received(:fetch)
      end
    end

    it "does not take the author's prompt for the round's" do
      snapshot["panes"] = [{"pane_id" => "%sim", "kind" => "claude", "state" => "waiting", "waiting_message" => "x"}, {"pane_id" => "%9", "kind" => "claude", "state" => "working"}]
      load_fixture

      expect(review_status["current"]["reason"]).to be_nil
    end

    it "reports an open question asked from the review pane" do
      asks.push({"id" => "a1", "pane" => "%9", "asked_at" => "2026-10-04T12:59:40Z", "question" => "Which?"})
      load_fixture

      expect(review_status["current"]["reason"]).to include("code" => "waiting_you", "details" => include("kind" => "ask", "role" => "reviewer"))
    end

    it "reads no pane for a round with no pane recorded yet" do
      load_fixture(round: {"delivery" => "delivering", "pane" => nil})
      review_status
      expect(snapshot_client).not_to have_received(:fetch)
    end

    describe "a stopped round" do
      let(:rows) do
        [{"reviewer" => "skeptic", "verdict" => "approve", "revision" => "r", "counted" => true, "problem" => nil, "isolation" => "review_pane", "sha256" => "x"},
          {"reviewer" => "scribe", "verdict" => nil, "revision" => nil, "counted" => false, "problem" => "missing", "isolation" => "review_pane"}]
      end

      %w[review_incomplete review_tampered review_stale review_guard review_rejected review_no_change].each do |code|
        it "offers resume, resume --from and cancel after #{code}" do
          load_fixture(round: {"ended_at" => round_start, "recorded" => true, "reviews" => rows}, state: "waiting",
            reason: {"code" => code, "since" => round_start, "details" => {"step" => "build", "attempt" => 1, "round" => 1}})

          reason = review_status["current"]["reason"]

          expect(reason["actions"]).to eq([action("workflow resume", "wr_simulated"), action("workflow resume", "wr_simulated", "--from", "build"),
            action("workflow cancel", "wr_simulated")])
        end
      end

      it "shows the round it stopped, the next one a resume starts, the verdicts with their isolation and who is still out" do
        load_fixture(round: {"ended_at" => round_start, "recorded" => true, "reviews" => rows}, state: "waiting",
          reason: {"code" => "review_incomplete", "since" => round_start, "details" => {"step" => "build"}}) do |fixture|
          fixture["definition"]["steps"][0]["review"]["from"] = %w[skeptic scribe]
          fixture["definition"]["reviewers"]["scribe"] = {"title" => "scribe", "prompt" => "p", "include" => [], "parallel" => true}
        end

        review = review_status["current"]["review"]

        expect(review).to include("round" => 1, "stopped" => true, "next_round" => 2, "approvals" => 1, "pending" => ["scribe"], "pane" => "%9")
        expect(review["reviews"].map { |row| row.slice("reviewer", "verdict", "problem", "isolation") }).to eq([
          {"reviewer" => "skeptic", "verdict" => "approve", "problem" => nil, "isolation" => "review_pane"},
          {"reviewer" => "scribe", "verdict" => nil, "problem" => "missing", "isolation" => "review_pane"}
        ])
        expect(review["reviews"].map(&:keys).uniq).to eq([%w[reviewer verdict revision counted problem isolation]])
        expect(review).to include("rounds_spent" => false)
        expect(snapshot_client).not_to have_received(:fetch)
      end

      it "reports a stored reject verdict row as comment" do
        old = [rows.first.merge("verdict" => "reject"), rows.last]
        load_fixture(round: {"ended_at" => round_start, "recorded" => true, "reviews" => old}, state: "waiting",
          reason: {"code" => "review_incomplete", "since" => round_start, "details" => {"step" => "build"}})

        expect(review_status["current"]["review"]["reviews"].map { |row| row["verdict"] }).to eq(["comment", nil])
      end
    end

    it "shows a round an unchanged revision stopped as the round a resume delivers, not spent" do
      load_fixture(round: {"round" => 2, "delivery" => nil, "no_change" => true, "revision" => "r"}, state: "waiting",
        reason: {"code" => "review_no_change", "since" => round_start, "details" => {"step" => "build", "round" => 2, "revision" => "r", "rejected_round" => 1}})

      shown = review_status

      expect(shown["current"]["review"]).to include("round" => 2, "stopped" => false, "next_round" => 2, "rounds_spent" => false)
      expect(shown["current"]["reason"]["actions"].first).to eq(action("workflow resume", "wr_simulated"))
    end

    it "names the reviewers a rerun of the round runs again" do
      load_fixture(round: {"rerun" => ["skeptic"], "delivery" => "delivering"})

      expect(review_status["current"]["review"]).to include("rerun" => ["skeptic"])
    end

    it "names no rerun for a round that stopped, whatever its stored round still says" do
      load_fixture(round: {"rerun" => ["skeptic"], "ended_at" => round_start, "recorded" => true}, state: "waiting",
        reason: {"code" => "review_incomplete", "since" => round_start, "details" => {"step" => "build", "round" => 1}})

      expect(review_status["current"]["review"]).to include("rerun" => nil, "stopped" => true)
    end

    it "says plainly when the round a resume would start is past max_rounds, and offers the resume only with --extra-rounds" do
      load_fixture(round: {"round" => 6, "ended_at" => round_start, "recorded" => true}, state: "waiting",
        reason: {"code" => "review_incomplete", "since" => round_start, "details" => {"step" => "build", "round" => 6}}) do |fixture|
        fixture["steps"]["build"]["review_rounds"] = 6
      end

      shown = review_status
      expect(shown["current"]["review"]).to include("round" => 6, "max_rounds" => 6, "next_round" => 7, "rounds_spent" => true)
      expect(shown["current"]["reason"]["actions"]).to eq([action("workflow resume", "wr_simulated", needs: [{"name" => "extra_rounds", "flag" => "--extra-rounds", "min" => 1}]), action("workflow resume", "wr_simulated", "--from", "build"), action("workflow cancel", "wr_simulated")])
    end

    it "offers the resume only with --extra-rounds after the last round rejected the step, and at the round held past max_rounds" do
      load_fixture(state: "waiting", reason: {"code" => "review_rejected", "since" => round_start, "details" => {"step" => "build", "limit" => "rounds"}}) do |fixture|
        fixture["steps"]["build"].merge!("state" => "failed", "review_rounds" => 6)
        fixture["steps"]["build"].delete("review")
      end

      expect(review_status["current"]["reason"]["actions"]).to eq([action("workflow resume", "wr_simulated", needs: [{"name" => "extra_rounds", "flag" => "--extra-rounds", "min" => 1}]), action("workflow resume", "wr_simulated", "--from", "build"), action("workflow cancel", "wr_simulated")])

      load_fixture(round: {"round" => 7, "delivery" => nil, "held" => "review_rounds_spent"}, state: "waiting",
        reason: {"code" => "review_rounds_spent", "since" => round_start, "details" => {"step" => "build", "round" => 7, "rounds" => 6, "max_rounds" => 6}}) do |fixture|
        fixture["steps"]["build"]["review_rounds"] = 6
      end

      shown = review_status
      expect(shown["current"]["review"]).to include("held" => "review_rounds_spent", "next_round" => 7, "rounds_spent" => true)
      expect(shown["current"]["reason"]["actions"]).to eq([action("workflow resume", "wr_simulated", needs: [{"name" => "extra_rounds", "flag" => "--extra-rounds", "min" => 1}]), action("workflow resume", "wr_simulated", "--from", "build"), action("workflow cancel", "wr_simulated")])
    end

    it "counts a step's extra_rounds in max_rounds and no longer asks for them" do
      load_fixture(round: {"round" => 6, "ended_at" => round_start, "recorded" => true}, state: "waiting",
        reason: {"code" => "review_incomplete", "since" => round_start, "details" => {"step" => "build", "round" => 6}}) do |fixture|
        fixture["steps"]["build"].merge!("review_rounds" => 6, "extra_rounds" => 2)
      end

      shown = review_status
      expect(shown["current"]["review"]).to include("max_rounds" => 8, "extra_rounds" => 2, "next_round" => 7, "rounds_spent" => false)
      expect(shown["current"]["reason"]["actions"]).to include(action("workflow resume", "wr_simulated"))
    end

    it "sets no timed_out flag for a started_at that does not parse" do
      load_fixture(round: {"started_at" => "not a time"})

      expect(review_status["current"]["flags"]).to eq([])
    end

    it "gives no action to a review reason that is not a stop of a round" do
      load_fixture(round: {"ended_at" => round_start}, state: "waiting", reason: {"code" => "review_custom_socket", "since" => round_start, "details" => {"step" => "build"}})

      expect(review_status["current"]["reason"]["actions"]).to eq([action("workflow cancel", "wr_simulated")])
    end

    it "shows the round a held round will start" do
      load_fixture(round: {"round" => 2, "delivery" => nil, "held" => "budget_spent", "pending" => nil, "pane" => nil, "started_at" => nil}, state: "waiting",
        reason: {"code" => "budget_spent", "since" => round_start, "details" => {"step" => "build", "review_round" => 2}}) do |fixture|
        fixture["steps"]["build"]["review_rounds"] = 1
      end

      shown = review_status["current"]

      expect(shown["review"]).to include("round" => 2, "held" => "budget_spent", "next_round" => 2, "stopped" => false, "pending" => ["skeptic"], "pane" => nil)
      expect(shown["reason"]["actions"].map { |each| each["action"] }).to eq(["workflow resume", "workflow cancel"])
    end

    it "shows no review for a step that is not being reviewed, and reads an old run with none" do
      load_fixture { |fixture| fixture["steps"]["build"]["state"] = "passed" }
      expect(review_status["current"]).not_to have_key("review")

      FileUtils.cp(File.join(PROJECT_ROOT, "spec/fixtures/workflow_runs/legacy_minimal.json"), File.join(@dir, "runs", "wr_legacy.json"))
      old = status.run("wr_simulated")["runs"].first
      expect(old["current"]).not_to have_key("review")
    end
  end

  describe "a read with the open questions left out" do
    let(:ask) { {"id" => "a1b2c3", "question" => "Which?", "asked_at" => "2026-10-04T11:00:00Z", "status" => "open", "pane" => "%5"} }
    let(:stored) { {"code" => "review_rounds_spent", "since" => "2026-10-04T12:00:00Z"} }

    it "reads a stopped step as it would read with no question at all, and the default and the next read show the question" do
      create(reason: stored)
      asks << ask

      expect(status.run("wr_1", asks: false)["runs"].first["current"]["reason"]).to include("code" => "review_rounds_spent")
      expect(current["reason"]["details"]).to include("kind" => "ask", "held" => stored)
      expect(status.run("wr_1", asks: false)["runs"].first["current"]["reason"]["code"]).to eq("review_rounds_spent")
      expect(current["reason"]["code"]).to eq("waiting_you")
    end

    it "keeps the stored stop as details.held under a question, a prompt and a gone pane" do
      create(reason: stored)
      asks << ask
      expect(current["reason"]["details"]["held"]).to eq(stored)

      asks.clear
      snapshot["panes"].first["state"] = "waiting"
      expect(current["reason"]["details"]["held"]).to eq(stored)

      snapshot["panes"].first["state"] = "working"
    end

    it "keeps the stored stop under a gone pane, and marks no pane_unread for it" do
      create(reason: stored, bound: false)

      expect(current["reason"]).to include("code" => "pane_gone")
      expect(current["reason"]["details"]["held"]).to eq(stored)
      expect(current).not_to have_key("pane_unread")
    end

    it "builds every kind PANE_KINDS lists from what it reads, and no kind it does not list" do
      create
      kinds = []
      asks << ask
      kinds << current["reason"]["details"]["kind"]
      snapshot["panes"].first["state"] = "waiting"
      kinds << current["reason"]["details"]["kind"]
      snapshot["panes"].first["waiting_reason"] = "waiting_permission"
      kinds << current["reason"]["details"]["kind"]
      asks.clear
      snapshot["panes"].first["state"] = "idle"
      edit_run(store, "wr_1") { |run| run["steps"]["plan"]["attempts"].last["delivery"] = "delivering" }
      kinds << current["reason"]["details"]["kind"]

      expect(kinds).to match_array(described_class::PANE_KINDS)

      stub_const("#{described_class}::PANE_KINDS", described_class::PANE_KINDS - %w[delivery])
      expect { current }.to raise_error(ArgumentError, "delivery is not in PANE_KINDS")
    end

    it "has no held key when there is no stored reason or the stop is hidden" do
      create
      asks << ask
      expect(current["reason"]["details"]).not_to have_key("held")

      edit_run(store, "wr_1") { |run| run["reason"] = {"code" => "turn_ended_background", "since" => "2026-10-04T12:00:00Z"} }
      expect(current["reason"]["details"]).not_to have_key("held")
    end

    it "marks pane_unread when the daemon does not answer or does not list the pane, and not when the pane was read" do
      create
      expect(current).not_to have_key("pane_unread")

      snapshot["panes"] = []
      expect(current["pane_unread"]).to eq(true)

      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::Error.new("down"))
      expect(current["pane_unread"]).to eq(true)
    end

    describe "the row with asks: false, against the row with no question at all" do
      def unasked(id = "wr_1")
        asks.clear
        status.run(id)["runs"].first
      end

      def blind(id = "wr_1")
        asks << ask
        status.run(id, asks: false)["runs"].first
      end

      def idle_pane = snapshot["panes"].first["state"] = "idle"

      def mark(stalled)
        edit_run(store, "wr_1") { |run| run["sweep"] = {"step" => "plan", "attempt" => 2, "stalled" => stalled, "recovered" => {}} }
      end

      def scenario(name)
        case name
        when "an open agent_gone stall"
          create
          idle_pane
          mark("agent_gone" => "2026-10-04T12:41:00Z")
        when "an open turn_failed stall"
          create
          snapshot["panes"].first.merge!("state" => "idle", "turn_failed" => true, "turn_failed_since" => "2026-10-04T12:41:00Z", "session_id" => "s1")
          mark("turn_failed" => "2026-10-04T12:41:00Z")
        when "an idle turn"
          create
          snapshot["panes"].first.merge!("state" => "idle", "main_turn_over_since" => "2026-10-04T12:45:00Z")
        when "a lost delivery"
          create
          edit_run(store, "wr_1") { |run| run["steps"]["plan"]["attempts"].last["delivery"] = "delivering" }
          idle_pane
          now[0] = Time.utc(2026, 10, 4, 12, 40, 1) + Workspace::WorkflowEngine::DELIVERY_WINDOW
        when "waiting_agent_input"
          create(state: "waiting", reason: {"code" => "waiting_agent_input", "since" => "2026-10-04T12:50:00Z", "details" => {"step" => "plan"}})
          idle_pane
        when "an incomplete turn inside the grace period"
          create(state: "waiting", reason: {"code" => "turn_ended_incomplete", "since" => "2026-10-04T12:59:55Z", "details" => {"step" => "plan"}})
          idle_pane
        when "an incomplete turn past the grace period"
          create(state: "waiting", reason: {"code" => "turn_ended_incomplete", "since" => "2026-10-04T12:50:00Z", "details" => {"step" => "plan"}})
          idle_pane
        when "a background hold"
          create(state: "waiting", reason: {"code" => "turn_ended_background", "since" => "2026-10-04T12:50:00Z", "details" => {}})
          idle_pane
        when "a step that is working"
          create
        end
      end

      ["an open agent_gone stall",
        "an open turn_failed stall",
        "an idle turn",
        "a lost delivery",
        "waiting_agent_input",
        "an incomplete turn inside the grace period",
        "an incomplete turn past the grace period",
        "a background hold",
        "a step that is working"].each do |name|
        it "gives the same current for #{name}" do
          scenario(name)

          expect(blind["current"]).to eq(unasked["current"])
        end
      end

      it "still shows a prompt in the pane" do
        create
        snapshot["panes"].first.merge!("state" => "waiting", "waiting_since" => "2026-10-04T12:50:00Z", "waiting_message" => "ok?")

        expect(blind["current"]["reason"]["details"]).to include("kind" => "prompt")
      end

      it "actually differs when the question is read, so the examples above can fail" do
        create(state: "waiting", reason: {"code" => "turn_ended_incomplete", "since" => "2026-10-04T12:50:00Z", "details" => {"step" => "plan"}})
        idle_pane
        asks << ask

        expect(status.run("wr_1")["runs"].first["current"]["reason"]["code"]).to eq("waiting_you")
        expect(blind["current"]["reason"]["code"]).to eq("turn_ended_incomplete")
      end
    end

    describe "a fan_out sibling" do
      def siblings
        run = store.create({
          "workflow" => "ci", "title" => "CI", "workspace" => "app", "project" => "app", "worktree" => "/src/app", "task" => "t1",
          "inputs" => {}, "state" => "running", "created_at" => "2026-10-04T12:00:00Z", "started_at" => "2026-10-04T12:00:00Z", "ended_at" => nil,
          "current" => "lint", "pane" => "%5", "loops" => {}, "artifacts_dir" => "/src/app/.workflow/wr",
          "definition" => {"steps" => [{"id" => "lint", "title" => "Lint", "group" => "checks", "execution_mode" => "subagents"},
            {"id" => "spec", "title" => "Spec", "group" => "checks", "execution_mode" => "subagents"}], "groups" => {"checks" => {"steps" => %w[lint spec]}}},
          "steps" => {"lint" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:30:00Z"}]},
                      "spec" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:30:00Z"}]}}
        })
        panes.bind_group(workspace: "app", pane: "%5", run_id: run["id"], group: "checks")
        edit_run(store, "wr_1") { |each| each["steps"]["spec"]["reason"] = stored }
      end

      def spec_entry(**opts) = status.run("wr_1", **opts)["runs"].first["steps"].find { |each| each["id"] == "spec" }

      it "reads a stored stop with no question, shows the question by default, and keeps the stop as held" do
        siblings
        asks << ask

        expect(spec_entry(asks: false)["reason"]).to include("code" => "review_rounds_spent")
        expect(spec_entry["reason"]).to include("code" => "waiting_you")
        expect(spec_entry["reason"]["details"]["held"]).to eq(stored)
      end

      it "reads a sibling's recorded stall as it would with no question" do
        siblings
        edit_run(store, "wr_1") do |run|
          run["steps"]["spec"].delete("reason")
          run["sweep"] = {"step" => "spec", "attempt" => 1, "stalled" => {"agent_gone" => "2026-10-04T12:41:00Z"}, "recovered" => {}}
        end
        snapshot["panes"].first["state"] = "idle"
        asks.clear
        expected = spec_entry
        asks << ask

        expect(expected).to include("reason" => nil)
        expect(spec_entry(asks: false)).to eq(expected)
        expect(spec_entry["reason"]).to include("code" => "waiting_you")
      end

      it "marks pane_unread on a sibling's entry when its pane is not listed, and on none when it is" do
        siblings
        expect(spec_entry).not_to have_key("pane_unread")

        snapshot["panes"] = []
        allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0) { snapshot }
        expect(spec_entry["pane_unread"]).to eq(true)
      end
    end

    describe "fan_out siblings in panes of their own" do
      before do
        store.create({
          "workflow" => "ci", "title" => "CI", "workspace" => "app", "project" => "app", "worktree" => "/src/app", "task" => "t1",
          "inputs" => {}, "state" => "running", "created_at" => "2026-10-04T12:00:00Z", "started_at" => "2026-10-04T12:00:00Z", "ended_at" => nil,
          "current" => "lint", "pane" => "%5", "loops" => {}, "artifacts_dir" => "/src/app/.workflow/wr",
          "definition" => {"steps" => [{"id" => "lint", "title" => "Lint", "group" => "checks"}, {"id" => "spec", "title" => "Spec", "group" => "checks"}]},
          "steps" => {"lint" => {"state" => "running", "pane" => "%5", "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:30:00Z"}]},
                      "spec" => {"state" => "running", "pane" => "%6", "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:30:00Z"}]}}
        })
        panes.bind(workspace: "app", pane: "%5", run_id: "wr_1", step: "lint")
        panes.bind(workspace: "app", pane: "%6", run_id: "wr_1", step: "spec")
        snapshot["panes"] << {"pane_id" => "%6", "kind" => "claude", "state" => "working"}
      end

      def codes
        steps = status.run("wr_1", asks: false)["runs"].first["steps"]
        steps.to_h { |each| [each["id"], each.dig("reason", "code")] }
      end

      it "reads each sibling's own pane as gone, not the pane of the one bound first" do
        panes.stale << "%6"
        expect(codes).to eq("lint" => nil, "spec" => "pane_gone")

        panes.stale.replace(["%5"])
        expect(codes).to eq("lint" => "pane_gone", "spec" => nil)
      end

      it "marks pane_unread on a working sibling with no pane bound for it" do
        panes.unbind("wr_1", step: "spec")
        steps = status.run("wr_1", asks: false)["runs"].first["steps"]

        expect(steps.map { |each| each["pane_unread"] }).to eq([nil, true])
      end
    end

    it "marks no pane_unread for a run parked before its first step, which has no pane to read, and marks a recorded pane that gave no row" do
      create(state: "waiting", step_state: "waiting", pane: nil, bound: false, reason: stored,
        parked: {"pane" => nil, "from" => "plan", "requested_at" => "2026-10-04T12:30:00Z", "expires_at" => "2026-10-04T13:30:00Z"})
      expect(current).not_to have_key("pane_unread")

      edit_run(store, "wr_1") { |run| run["parked"]["pane"] = "%9" }
      expect(current["pane_unread"]).to eq(true)
    end

    it "does not repeat a stored waiting_you as details.held under the same stop shown" do
      create(reason: {"code" => "waiting_you", "since" => "2026-10-04T12:00:00Z", "details" => {"kind" => "delivery", "step" => "plan"}})
      edit_run(store, "wr_1") { |run| run["steps"]["plan"]["attempts"].last["delivery"] = "delivering" }
      snapshot["panes"].first["state"] = "idle"

      expect(current["reason"]["details"]).to include("kind" => "delivery", "attempt" => 2)
      expect(current["reason"]["details"]).not_to have_key("held")
    end

    %w[dispatch review delivery gate].each do |kind|
      it "keeps a stored waiting_you of kind #{kind} as details.held under a prompt, which is another stop" do
        other = {"code" => "waiting_you", "since" => "2026-10-04T12:00:00Z", "details" => {"kind" => kind, "step" => "plan"}}
        create(reason: other)
        snapshot["panes"].first.merge!("state" => "waiting", "waiting_since" => "2026-10-04T12:50:00Z", "waiting_message" => "ok?")

        expect(current["reason"]["details"]).to include("kind" => "prompt", "held" => other)
      end
    end

    it "keeps one read's asks: false for that read when another thread reads with asks meanwhile" do
      create
      asks << ask
      meanwhile = nil
      allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0) do
        unless meanwhile
          meanwhile = :started
          meanwhile = Thread.new { status.run("wr_1")["runs"].first["current"]["reason"] }.value
        end
        snapshot
      end

      own = status.run("wr_1", asks: false)["runs"].first["current"]["reason"]

      expect(meanwhile).to include("code" => "waiting_you")
      expect(own).to be_nil
    end

    it "marks no pane_unread for a step at rest" do
      create(step_state: "passed")
      expect(current).not_to have_key("pane_unread")
    end
  end

  describe "a paused run" do
    let(:paused) { {"since" => "2026-10-04T12:55:00Z", "by" => "zach", "text" => "lunch"} }
    let(:unpause) { action("workflow unpause", "wr_1") }

    it "shows the pause as the reason, with unpause and cancel, and the flag" do
      create(paused: paused)

      row = status.run("wr_1")["runs"].first
      expect(row["state"]).to eq("waiting")
      expect(row["current"]["reason"]).to eq({"code" => "paused", "since" => "2026-10-04T12:55:00Z", "by" => "zach", "text" => "lunch",
                                              "actions" => [unpause, action("workflow cancel", "wr_1")]})
      expect(row["current"]["flags"]).to eq(["paused"])
    end

    it "leaves out the text when none was given" do
      create(paused: paused.except("text"))

      expect(current["reason"]).not_to have_key("text")
    end

    it "still shows a gate under the pause, as details.held and on the step" do
      gate = {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "gate", "step" => "plan", "artifacts" => []}}
      create(state: "waiting", step_state: "passed", reason: gate, bound: false, paused: paused)

      row = status.run("wr_1")["runs"].first
      expect(row["current"]["reason"]).to include("code" => "paused", "details" => {"held" => gate})
      expect(row["current"]["reason"]["actions"].first).to eq(unpause)
      expect(row["steps"].last).to include("state" => "passed")
    end

    it "is listed by the needs-me reader with unpause" do
      create(paused: paused)

      rows = Workspace::WorkflowNeedsMe.new(clock: -> { now.first }).rows(status.runs["runs"])
      expect(rows.map { |row| [row["code"], row["next_action"]] }).to eq([["paused", unpause]])
    end

    it "offers unpause and cancel even when a retry was blocked on its pane" do
      create(state: "waiting", paused: paused, backoff: {"blocked" => true})

      expect(current["reason"]["actions"]).to eq([unpause, action("workflow cancel", "wr_1")])
    end

    it "does not flag a timed-out step while paused" do
      create(timeout: 60, paused: paused)

      expect(current["flags"]).to eq(["paused"])
    end
  end
  describe "a fan_out group draining after one sibling failed" do
    let(:failed_reason) { {"code" => "failed_check", "since" => "2026-10-04T12:50:00Z", "details" => {"step" => "spec", "code" => "test"}} }

    # Two siblings of the group `checks` after `build`: lint passed, spec failed with a deferred move still waiting out
    # its backoff, so the join has not decided the group.
    def grouped(spec_state: "failed", lint_state: "passed", **rest)
      move = {"to" => "lint", "until" => "2026-10-04T13:30:00Z"}
      steps = {
        "build" => {"state" => "passed", "attempts" => [{"n" => 1}]},
        "lint" => {"state" => lint_state, "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:30:00Z"}]},
        "spec" => {"state" => spec_state, "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:31:00Z"}], "pending_move" => move}
      }
      run = store.create({
        "workflow" => "ci", "title" => "CI", "workspace" => "app", "project" => "app", "worktree" => "/src/app", "task" => "t1",
        "inputs" => {}, "state" => "waiting", "created_at" => "2026-10-04T12:00:00Z", "started_at" => "2026-10-04T12:00:00Z", "ended_at" => nil,
        "current" => "spec", "pane" => "%5", "loops" => {}, "artifacts_dir" => "/src/app/.workflow/wr",
        "definition" => {"steps" => [{"id" => "build", "title" => "Build"}, {"id" => "lint", "title" => "Lint", "group" => "checks"},
          {"id" => "spec", "title" => "Spec", "group" => "checks"}], "groups" => {"checks" => {"steps" => %w[lint spec]}}},
        "steps" => steps
      }.merge(rest))
      panes.bind(workspace: "app", pane: "%5", run_id: run["id"])
      run
    end

    def row = status.run("wr_1")["runs"].first

    def step(id) = row["steps"].find { |each| each["id"] == id }

    it "shows one passed and one failed sibling and a draining group" do
      grouped

      expect(step("lint")).to include("state" => "passed", "group" => "checks", "group_state" => "draining", "looping" => false)
      expect(step("spec")).to include("state" => "failed", "group" => "checks", "group_state" => "draining", "looping" => true)
      expect(row["groups"]).to eq("checks" => {"state" => "draining", "steps" => %w[lint spec]})
      expect(step("build")).not_to have_key("group")
    end

    it "keeps current for the cursor and gives each sibling under way its own reason, actions and flags" do
      grouped
      edit_run(store, "wr_1") do |run|
        run["steps"]["lint"]["state"] = "running"
        run["steps"]["spec"]["reason"] = failed_reason
      end

      expect(row["current"]).to include("step" => "spec", "attempt" => 1)
      expect(step("spec")["reason"]).to include("code" => "failed_check")
      expect(step("spec")["reason"]["actions"].map { |each| each["action"] }).to include("workflow cancel")
      expect(step("lint")).to include("attempt" => 1, "reason" => nil, "flags" => [])
      expect(step("lint")["group_state"]).to eq("draining")
    end

    it "reads the group as failed once nothing is owed, and as running while a sibling works with none failed" do
      grouped
      edit_run(store, "wr_1") { |run| run["steps"]["spec"].delete("pending_move") }
      expect(step("spec")["group_state"]).to eq("failed")

      edit_run(store, "wr_1") do |run|
        run["steps"]["spec"]["state"] = "passed"
        run["steps"]["lint"]["state"] = "running"
      end
      expect(step("lint")["group_state"]).to eq("running")
    end

    it "reads a skipped sibling as ended: passed beside a passed one, running beside one at work, failed beside a failed one" do
      grouped(spec_state: "passed", lint_state: "skipped")
      edit_run(store, "wr_1") do |run|
        run["steps"]["spec"].delete("pending_move")
        run["steps"]["lint"] = {"state" => "skipped", "attempts" => [], "skip" => {"reason" => "input mode is quick", "input" => "mode", "value" => "quick", "since" => "t"}}
      end
      expect(row["groups"]).to eq("checks" => {"state" => "passed", "steps" => %w[lint spec]})
      expect(step("lint")).to include("state" => "skipped", "group_state" => "passed", "skip_reason" => "input mode is quick")
      expect(step("spec")).not_to have_key("skip_reason")

      edit_run(store, "wr_1") { |run| run["steps"]["spec"]["state"] = "running" }
      expect(step("lint")["group_state"]).to eq("running")

      edit_run(store, "wr_1") { |run| run["steps"]["spec"]["state"] = "failed" }
      expect(step("lint")["group_state"]).to eq("failed")
    end

    it "reads a held sibling's own gate and slots, not the cursor's" do
      grouped(spec_state: "passed", lint_state: "passed")
      edit_run(store, "wr_1") do |run|
        run["steps"]["spec"].delete("pending_move")
        run["steps"]["lint"]["gate"] = {"state" => "waiting"}
        run["steps"]["lint"]["reason"] = {"code" => "waiting_you", "since" => "t", "details" => {"kind" => "gate", "step" => "lint"}}
      end

      expect(step("lint")["reason"]).to include("code" => "waiting_you")
      expect(step("lint")["reason"]["actions"].first).to include("action" => "workflow approve", "args" => ["wr_1", "--step", "lint", "--attempt", "1"])
      expect(step("lint")["group_state"]).to eq("waiting")
      expect(row["current"]["reason"]).to be_nil
    end

    it "lists the failed sibling that is not the cursor as its own needs-me row" do
      grouped
      edit_run(store, "wr_1") do |run|
        run["current"] = "lint"
        run["steps"]["lint"]["state"] = "failed"
        run["steps"]["lint"]["reason"] = failed_reason.merge("details" => {"step" => "lint", "code" => "lint"})
        run["steps"]["spec"]["reason"] = failed_reason
        run["steps"]["spec"].delete("pending_move")
      end

      rows = Workspace::WorkflowNeedsMe.new(clock: -> { now.first }).rows(status.runs["runs"])

      expect(rows.map { |each| [each["step"], each["code"]] }).to contain_exactly(%w[lint failed_check], %w[spec failed_check])
    end

    it "keeps a run with no group as it was: no group keys on any step, no groups key" do
      create

      expect(row.keys).not_to include("groups")
      expect(row["steps"].flat_map(&:keys)).not_to include("group", "group_state", "looping")
    end
  end

  describe "a fan_out sibling that runs as a sub-agent of the run's pane" do
    def subagents_run
      run = store.create({
        "workflow" => "ci", "title" => "CI", "workspace" => "app", "project" => "app", "worktree" => "/src/app", "task" => "t1",
        "inputs" => {}, "state" => "running", "created_at" => "2026-10-04T12:00:00Z", "started_at" => "2026-10-04T12:00:00Z", "ended_at" => nil,
        "current" => "lint", "pane" => "%5", "loops" => {}, "artifacts_dir" => "/src/app/.workflow/wr",
        "definition" => {"steps" => [{"id" => "lint", "title" => "Lint", "group" => "checks", "execution_mode" => "subagents"},
          {"id" => "spec", "title" => "Spec", "group" => "checks", "execution_mode" => "subagents"}], "groups" => {"checks" => {"steps" => %w[lint spec]}}},
        "steps" => {"lint" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:30:00Z"}]},
                    "spec" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:30:00Z"}]}}
      })
      panes.bind_group(workspace: "app", pane: "%5", run_id: run["id"], group: "checks")
      run
    end

    it "reads the run's pane for the cursor's sibling and shows it working, not a gone pane" do
      subagents_run

      row = status.run("wr_1")["runs"].first

      expect(row["pane"]).to eq("%5")
      expect(row["current"]).to include("step" => "lint", "state" => "running", "reason" => nil)
    end

    it "reads a gone run pane as the sibling's pane_gone reason" do
      subagents_run
      panes.stale << "%5"

      expect(status.run("wr_1")["runs"].first["current"]["reason"]).to include("code" => "pane_gone")
    end

    it "offers no --restart-step, which a sibling without a pane of its own would be refused" do
      run = subagents_run.to_h
      run["steps"]["lint"]["attempts"] = [{"n" => 1, "started_at" => "2026-10-04T12:30:00Z", "stalls" => [{"cause" => "pane_gone", "since" => "2026-10-04T12:40:00Z"}]}]

      expect(described_class.restartable?(run)).to be(false)
      run["definition"]["steps"].each { |each| each["execution_mode"] = "process_separation" }
      expect(described_class.restartable?(run)).to be(true)
    end
  end
end
