require "spec_helper"
require "tmpdir"
require "stringio"

RSpec.describe Workspace::WorkflowPanes do
  around do |example|
    Dir.mktmpdir("wf-panes") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:config) { instance_double(Workspace::Config, agent_socket_path: "/run/app.sock", agent_running?: true) }
  let(:bindings) { Workspace::PaneBindings.new(path: File.join(@dir, "bindings.json")) }
  let(:tmux) { instance_double(Workspace::Tmux) }
  let(:locator) { instance_double(Workspace::PaneLocator) }
  let(:binder) { Workspace::Commands::Binding.new(bindings: bindings, locator: locator, tmux: tmux, output: StringIO.new) }
  let(:snapshot_client) { instance_double(Workspace::AgentSnapshotClient) }
  let(:ensured) { [] }
  let(:ensure_result) { Workspace::Commands::EnsureAgent::Result.new(:running) }
  let(:agent_ensurer) do
    lambda do |name:|
      ensured << name
      ensure_result
    end
  end
  let(:replies) { [] }
  let(:sockets) { [] }
  let(:connector) do
    lambda do |path|
      raise Errno::ENOENT if replies.empty?
      FakeDaemonSocket.new(replies.shift).tap { |socket| sockets << [path, socket] }
    end
  end
  subject(:panes) do
    described_class.new(config: config, bindings: bindings, tmux: tmux, locator: locator, binder: binder,
      snapshot_client: snapshot_client, agent_ensurer: agent_ensurer, connector: connector, clock: -> { now[0] },
      error_output: warnings, poll_interval_for: ->(workspace) { poll_intervals[workspace] },
      sleeper: lambda { |seconds|
        sleeps << seconds
        now[0] += seconds
        on_sleep.call
      })
  end
  let(:poll_intervals) { {} }
  let(:warnings) { StringIO.new }
  let(:now) { [Time.utc(2026, 10, 4, 12, 0, 30)] }
  let(:sleeps) { [] }
  let(:on_sleep) { -> {} }

  before do
    allow(locator).to receive(:locate).with("app", "%5").and_return(id: "%5", session: "app", window: 0, index: 1)
    allow(tmux).to receive(:session_name_for_pane).with("%5").and_return("app")
    allow(tmux).to receive(:pane_slot).with("%5").and_return("app:0.1")
  end

  def bind(**overrides)
    panes.bind(workspace: "app", pane: "%5", run_id: "wr_1", step: "plan", attempt: 2,
      instructions: "/src/app/.workflow/wr_1/steps/plan.2.prompt.md", artifacts: "/src/app/.workflow/wr_1", **overrides)
  end

  describe "#default_pane" do
    it "is the workspace's first Claude Code pane, as its daemon sees it, starting the daemon if needed" do
      allow(snapshot_client).to receive(:fetch).with("app").and_return("panes" => [
        {"pane_id" => "%4", "kind" => "shell"}, {"pane_id" => "%5", "kind" => "claude"}, {"pane_id" => "%7", "kind" => "claude"}
      ])

      expect(panes.default_pane("app")).to eq("%5")
      expect(ensured).to eq(["app"])
    end

    it "skips a pane whose row carries a review mark, and one bound as the reviewer" do
      allow(snapshot_client).to receive(:fetch).with("app").and_return("panes" => [
        {"pane_id" => "%4", "kind" => "claude", "window" => 1, "review" => "r:plan:1"},
        {"pane_id" => "%5", "kind" => "claude", "window" => 0},
        {"pane_id" => "%7", "kind" => "claude", "window" => 0}
      ])
      allow(bindings).to receive(:binding_for).and_return(nil)
      allow(bindings).to receive(:binding_for).with("%5").and_return({"kind" => "run", "id" => "r", "role" => "reviewer"})

      expect(panes.default_pane("app")).to eq("%7")
    end

    it "raises no_agent_pane when the only Claude Code pane is a review pane" do
      allow(snapshot_client).to receive(:fetch).with("app").and_return("panes" => [
        {"pane_id" => "%4", "kind" => "claude", "window" => 1, "review" => "r:plan:1"}
      ])
      allow(snapshot_client).to receive(:fetch).with("app", rescan: true, timeout: described_class::RESCAN_TIMEOUT).and_return("panes" => [
        {"pane_id" => "%4", "kind" => "claude", "window" => 1, "review" => "r:plan:1"}
      ])
      allow(bindings).to receive(:binding_for).and_return(nil)

      expect { panes.default_pane("app") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("no_agent_pane") }
    end

    it "finds a pane the daemon had not named yet by asking it to rescan before it refuses" do
      allow(snapshot_client).to receive(:fetch).with("app").and_return("panes" => [{"pane_id" => "%4"}])
      allow(snapshot_client).to receive(:fetch).with("app", rescan: true, timeout: described_class::RESCAN_TIMEOUT).and_return("panes" => [{"pane_id" => "%4", "kind" => "claude"}])

      expect(panes.default_pane("app")).to eq("%4")
    end

    [Workspace::AgentSnapshotClient::Unavailable.new("slow", reason: :timeout), Workspace::Error.new("closed")].each do |failure|
      it "raises no_agent_pane, not no_daemon, when the rescan fails with #{failure.class}" do
        allow(snapshot_client).to receive(:fetch).with("app").and_return("panes" => [{"pane_id" => "%4", "kind" => "shell"}])
        allow(snapshot_client).to receive(:fetch).with("app", rescan: true, timeout: described_class::RESCAN_TIMEOUT).and_raise(failure)

        expect { panes.default_pane("app") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("no_agent_pane") }
      end
    end

    it "does not rescan when the first read has a Claude Code pane" do
      allow(snapshot_client).to receive(:fetch).with("app").and_return("panes" => [{"pane_id" => "%5", "kind" => "claude"}])

      expect(panes.default_pane("app")).to eq("%5")
      expect(snapshot_client).not_to have_received(:fetch).with("app", rescan: true, timeout: described_class::RESCAN_TIMEOUT)
    end

    it "raises no_agent_pane when no pane runs Claude Code" do
      allow(snapshot_client).to receive(:fetch).and_return("panes" => [{"pane_id" => "%4", "kind" => "shell"}])

      expect { panes.default_pane("app") }.to raise_error(Workspace::Error, /No pane of 'app' is running Claude Code/) { |error|
        expect(error.code).to eq("no_agent_pane")
      }
    end

    it "raises no_daemon when the daemon can't be started, or doesn't answer" do
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("No agent daemon for 'app'.", reason: :no_daemon))
      expect { panes.default_pane("app") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("no_daemon") }

      ensure_result.status = :failed
      ensure_result.detail = "it did not answer within 5s"
      expect { panes.default_pane("app") }.to raise_error(Workspace::Error, /Could not start the agent daemon for 'app': it did not answer within 5s/) { |error|
        expect(error.code).to eq("no_daemon")
      }
    end

    it "starts nothing for a dry run: nil when no daemon is running" do
      allow(config).to receive(:agent_running?).with("app").and_return(false)

      expect(panes.default_pane("app", start_daemon: false)).to be_nil
      expect(ensured).to eq([])
    end
  end

  describe "#locate" do
    it "resolves a pane the caller named to its id, within the workspace's own session" do
      allow(locator).to receive(:locate).with("app", "0.1").and_return(id: "%5", session: "app")

      expect(panes.locate("app", "0.1")).to eq("%5")
    end
  end

  describe "binding" do
    it "binds the pane to the run's step, where the SessionStart hook and `binding show` find it" do
      entry = bind

      expect(entry).to include("kind" => "run", "id" => "wr_1", "step" => "plan", "attempt" => 2, "workspace" => "app",
        "session" => "app", "pane_slot" => "app:0.1", "pane_id" => "%5",
        "instructions" => "/src/app/.workflow/wr_1/steps/plan.2.prompt.md", "artifacts" => "/src/app/.workflow/wr_1")
      expect(bindings.binding_for("%5")).to eq(entry)
      expect(panes.run_on("%5")).to eq("wr_1")
      expect(panes.pane_of("wr_1")).to eq("%5")
      expect(panes.alive?("wr_1")).to be true
    end

    it "leaves out a path too long for a binding field, and still binds" do
      entry = bind(instructions: "/#{"deep/" * 50}plan.2.prompt.md")

      expect(entry).not_to have_key("instructions")
      expect(entry).to include("id" => "wr_1", "artifacts" => "/src/app/.workflow/wr_1")
    end

    it "does not count a binding made for another pane: one whose slot or session changed" do
      bind
      allow(tmux).to receive(:pane_slot).with("%5").and_return("app:0.2")

      expect(panes.run_on("%5")).to be_nil
      expect(panes.alive?("wr_1")).to be false
    end

    it "keeps what identifies the pane after the binding is gone, and tells that pane from a reused id" do
      bind
      identity = panes.identity("wr_1")
      panes.unbind("wr_1")

      expect(identity).to eq("session" => "app", "pane_slot" => "app:0.1")
      expect(panes.same_pane?("%5", identity)).to be true
      allow(tmux).to receive(:session_name_for_pane).with("%5").and_return("other")
      expect(panes.same_pane?("%5", identity)).to be false
      allow(tmux).to receive(:session_name_for_pane).with("%5").and_return("app")
      allow(tmux).to receive(:pane_slot).with("%5").and_return("app:1.0")
      expect(panes.same_pane?("%5", identity)).to be false
    end

    it "reads a tmux that can't be run as not the same pane, never an error" do
      bind
      identity = panes.identity("wr_1")
      allow(tmux).to receive(:session_name_for_pane).and_raise(Errno::ENOENT)

      expect(panes.same_pane?("%5", identity)).to be false
      expect(panes.identity("wr_1")).to eq(identity)
    end

    it "has no identity for an unbound run, and proves no pane without one" do
      expect(panes.identity("wr_9")).to be_nil
      expect(panes.same_pane?("%5", nil)).to be false
    end

    it "answers liveness and identity of one step's own pane, for a run with a pane per fan_out sibling" do
      allow(locator).to receive(:locate).with("app", "%6").and_return(id: "%6", session: "app", window: 0, index: 2)
      allow(tmux).to receive(:session_name_for_pane).with("%6").and_return("app")
      allow(tmux).to receive(:pane_slot).with("%6").and_return("app:0.2")
      bind(step: "lint")
      bind(pane: "%6", step: "test")
      allow(tmux).to receive(:session_name_for_pane).with("%6").and_return(nil)
      allow(tmux).to receive(:pane_slot).with("%6").and_return(nil)

      expect(panes.alive?("wr_1", step: "lint")).to be true
      expect(panes.alive?("wr_1", step: "test")).to be false
      expect(panes.identity("wr_1", step: "test")).to eq("session" => "app", "pane_slot" => "app:0.2")
      expect(panes.identity("wr_1", step: "lint")).to eq("session" => "app", "pane_slot" => "app:0.1")
      expect(panes.identity("wr_1", step: "docs")).to be_nil
    end

    it "binds the run pane to a fan_out group whole, and reads the group back off it" do
      entry = panes.bind_group(workspace: "app", pane: "%5", run_id: "wr_1", group: "checks", artifacts: "/src/app/.workflow/wr_1")

      expect(entry).to include("kind" => "run", "id" => "wr_1", "group" => "checks", "workspace" => "app")
      expect(entry).not_to have_key("step")
      expect(panes.group_on("%5")).to eq("checks")
      expect(panes.step_on("%5")).to be_nil
      expect(panes.run_on("%5")).to eq("wr_1")
    end

    it "reads no group off a pane bound to one step, and drops a group binding's too-long artifacts path" do
      bind
      expect(panes.group_on("%5")).to be_nil
      expect(panes.step_on("%5")).to eq("plan")

      allow(locator).to receive(:locate).with("app", "%6").and_return(id: "%6", session: "app", window: 0, index: 2)
      allow(tmux).to receive(:session_name_for_pane).with("%6").and_return("app")
      allow(tmux).to receive(:pane_slot).with("%6").and_return("app:0.2")
      entry = panes.bind_group(workspace: "app", pane: "%6", run_id: "wr_2", group: "checks", artifacts: "/#{"deep/" * 50}wr_2")

      expect(entry).to include("group" => "checks")
      expect(entry).not_to have_key("artifacts")
      expect(panes.group_on("%6")).to eq("checks")
    end
  end

  describe "#spawn_author" do
    let(:spawner) { instance_double(Workspace::PaneDispatch) }
    let(:spawning) do
      described_class.new(config: config, bindings: bindings, tmux: tmux, locator: locator, binder: binder,
        snapshot_client: snapshot_client, agent_ensurer: agent_ensurer, spawner: spawner)
    end

    def spawned(ready:, waiting: nil)
      Workspace::PaneDispatch::Spawned.new(pane: "%9", ready: Workspace::AgentReadiness::Result.new(ready: ready, reason: ready ? nil : "timeout"),
        label: "Claude Code", closed: false, waiting: waiting)
    end

    it "splits a Claude Code pane and answers its id once the agent is ready" do
      allow(spawner).to receive(:spawn).with("app", "claude").and_return(spawned(ready: true))

      expect(spawning.spawn_author("app")).to eq(pane: "%9")
    end

    it "answers why there is no pane to type into: an agent not ready, one at a screen, a split that failed, or no spawner" do
      allow(spawner).to receive(:spawn).and_return(spawned(ready: false), spawned(ready: false, waiting: "trust"))
      expect(spawning.spawn_author("app")).to include(error: "agent_not_ready", pane: "%9")
      expect(spawning.spawn_author("app")).to include(error: "agent_waiting_trust", pane: "%9")

      allow(spawner).to receive(:spawn).and_raise(Workspace::Error.new("tmux said no"))
      expect(spawning.spawn_author("app")).to eq(error: "spawn_failed", message: "tmux said no")
      allow(spawner).to receive(:spawn).and_raise(Workspace::Error.new("never ready", details: {"pane_id" => "%9"}))
      expect(spawning.spawn_author("app")).to include(error: "agent_not_ready", pane: "%9")

      expect(panes.spawn_author("app")).to include(error: "spawn_failed")
    end

    it "does not count a pane that is gone, or one bound to something other than a run" do
      bind
      allow(tmux).to receive(:session_name_for_pane).with("%5").and_return(nil)
      allow(tmux).to receive(:pane_slot).with("%5").and_return(nil)
      expect(panes.alive?("wr_1")).to be false

      bindings.bind("%5", "kind" => "play", "id" => "playbook", "session" => "app")
      allow(tmux).to receive(:session_name_for_pane).with("%5").and_return("app")
      expect(panes.run_on("%5")).to be_nil
      expect(panes.run_on("%9")).to be_nil
      expect(panes.alive?("wr_9")).to be false
    end

    it "follows a binding `restore` moved to the pane's new id" do
      bind
      bindings.move([{from: "%5", to: "%12", session: "app", from_slot: "app:0.1", to_slot: "app:0.1"}])

      expect(panes.pane_of("wr_1")).to eq("%12")
    end

    it "unbinds the run's pane, and does nothing for a run with none" do
      bind

      panes.unbind("wr_1")
      panes.unbind("wr_1")

      expect(bindings.binding_for("%5")).to be_nil
    end

    it "unbinds a run whose binding waits under its slot for `restore`, so no pane is bound to it later" do
      bind
      allow(tmux).to receive(:pane_slot).with("%6").and_return("app:0.2")
      bindings.bind("%6", "kind" => "play", "id" => "p", "session" => "app", "pane_slot" => "app:0.2")
      bindings.move([{from: "%6", to: "%5", session: "app", from_slot: "app:0.2", to_slot: "app:0.2"}])
      expect(JSON.parse(File.read(File.join(@dir, "bindings.json"))).keys).to include("slot:app:0.1")

      panes.unbind("wr_1")

      expect(JSON.parse(File.read(File.join(@dir, "bindings.json"))).keys).to eq(["%5"])
    end
  end

  describe "a review pane's binding" do
    let(:deep) { "/src/app/#{"deep/" * 31}.workflow/wr_1/reviews/plan.2.1.prompt.md" }

    def bind_reviewer(**overrides)
      allow(tmux).to receive(:pane_slot).with("%9").and_return("app:3.0")
      panes.bind(workspace: "app", pane: "%9", run_id: "wr_1", step: "plan", attempt: 2, role: "reviewer", round: 1,
        instructions: "/src/app/.workflow/wr_1/reviews/plan.2.1.prompt.md", artifacts: "/src/app/.workflow/wr_1", **overrides)
    end

    before do
      allow(locator).to receive(:locate).with("app", "%9").and_return(id: "%9", session: "app")
      allow(tmux).to receive(:session_name_for_pane).with("%9").and_return("app")
      allow(tmux).to receive(:server_pid_for_pane).with("%9").and_return("4242")
    end

    it "stores direct: true for a direct round's reviewer, and nothing for any other binding" do
      bind_reviewer(direct: true)
      expect(bindings.binding_for("%9")).to include("direct" => true)

      bind_reviewer
      expect(bindings.binding_for("%9")).not_to have_key("direct")

      allow(tmux).to receive(:pane_slot).with("%9").and_return("app:3.0")
      panes.bind(workspace: "app", pane: "%9", run_id: "wr_1", step: "plan", attempt: 2, instructions: "/i.md", artifacts: "/a", direct: true)
      expect(bindings.binding_for("%9")).not_to have_key("direct")
    end

    it "stores role and round, and is found by review_pane_of but never by pane_of or run_on, in either binding order" do
      [[:author, :reviewer], [:reviewer, :author]].each do |order|
        order.each { |role| (role == :author) ? bind : bind_reviewer }

        expect(bindings.binding_for("%9")).to include("role" => "reviewer", "round" => 1)
        expect(panes.pane_of("wr_1")).to eq("%5")
        expect(panes.review_pane_of("wr_1")).to eq("%9")
        expect(panes.run_on("%9")).to be_nil
        expect(panes.run_on("%5")).to eq("wr_1")
        expect(panes.bound_on("%9")).to eq(run_id: "wr_1", role: "reviewer")
        expect(panes.bound_on("%5")).to eq(run_id: "wr_1", role: "author")
        FileUtils.rm_f(File.join(@dir, "bindings.json"))
      end
    end

    it "never returns a reviewer-only run's pane from pane_of" do
      bind_reviewer

      expect(panes.pane_of("wr_1")).to be_nil
      expect(panes.review_pane_of("wr_1")).to eq("%9")
    end

    it "stays bound when the window index changed, but not in another session" do
      bind_reviewer
      allow(tmux).to receive(:pane_slot).with("%9").and_return("app:1.0")

      expect(panes.bound_on("%9")).to eq(run_id: "wr_1", role: "reviewer")

      allow(tmux).to receive(:session_name_for_pane).with("%9").and_return("other")
      expect(panes.bound_on("%9")).to be_nil
    end

    it "is no review pane once tmux restarted: a pane id the new server reused reads as another pane" do
      bind_reviewer
      bindings.bind("%9", bindings.binding_for("%9").merge("server_pid" => "4242"))
      allow(tmux).to receive(:server_pid_for_pane).with("%9").and_return("9999")

      expect(panes.bound_on("%9")).to be_nil
      expect(panes.review_pane_of("wr_1")).to eq("%9")
      expect(panes.alive?("wr_1")).to be false
    end

    it "records the tmux server a review pane was bound in" do
      expect(bind_reviewer["server_pid"]).to eq("4242")
    end

    it "unbinds one role and leaves the other" do
      bind
      bind_reviewer

      panes.unbind("wr_1", role: "reviewer")
      expect(bindings.binding_for("%9")).to be_nil
      expect(bindings.binding_for("%5")).not_to be_nil

      bind_reviewer
      panes.unbind("wr_1")
      expect(bindings.binding_for("%9")).to be_nil
      expect(bindings.binding_for("%5")).to be_nil
    end

    it "names a prompt path too long for a field relative to the checkout" do
      entry = bind_reviewer(instructions: deep, relative_to: "/src/app")

      expect(entry["instructions"]).to eq(deep.delete_prefix("/src/app/"))
      expect(entry["instructions"].length).to be <= Workspace::PaneBindings::MAX_FIELD_LENGTH
    end

    it "leaves out a path still too long relative to the checkout, says so, and still binds" do
      entry = bind_reviewer(instructions: "/src/app/#{"deep/" * 60}p.md", relative_to: "/src/app")

      expect(entry).not_to have_key("instructions")
      expect(entry).to include("role" => "reviewer", "round" => 1)
      expect(warnings.string).to match(/Warning: the instructions path of run wr_1 is longer than 200 characters/)
    end

    it "binds without a path that is nil, and without a checkout to make it relative to" do
      entry = bind_reviewer(instructions: nil, relative_to: nil)

      expect(entry).not_to have_key("instructions")
      expect(warnings.string).to be_empty
    end
  end

  describe "#idle?" do
    before { allow(config).to receive(:agent_running?).with("app").and_return(true) }

    it "is true only when the daemon says the pane's agent is idle" do
      allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0).and_return("panes" => [
        {"pane_id" => "%5", "kind" => "claude", "state" => "idle"}, {"pane_id" => "%6", "kind" => "claude", "state" => "working"},
        {"pane_id" => "%7", "kind" => "claude", "state" => "waiting"}
      ])

      expect(%w[%5 %6 %7 %8].map { |pane| panes.idle?("app", pane) }).to eq([true, false, false, false])
    end

    it "counts a pane whose turn ended (done) once it has been quiet for ten seconds, by when the daemon's own advance has the run" do
      # Measured from the turn's end, not from how long the screen has been quiet.
      shown = {"pane_id" => "%5", "kind" => "claude", "state" => "done", "state_since" => "2026-10-04T12:00:21Z", "idle_seconds" => 600}
      allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0).and_return("panes" => [shown])
      expect(panes.idle?("app", "%5")).to be false

      shown["state_since"] = "2026-10-04T12:00:20Z"
      expect(panes.idle?("app", "%5")).to be true
    end

    it "does not count a pane showing a failed turn, whether idle or done for long" do
      allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0).and_return("panes" => [
        {"pane_id" => "%5", "state" => "idle", "turn_failed" => true},
        {"pane_id" => "%6", "state" => "done", "turn_failed" => true, "state_since" => "2026-10-04T11:00:00Z"}
      ])

      expect(%w[%5 %6].map { |pane| panes.idle?("app", pane) }).to eq([false, false])
    end

    it "does not count a pane that is working or waiting, however long ago that began, nor a done pane with no time" do
      allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0).and_return("panes" => [
        {"pane_id" => "%5", "state" => "working", "state_since" => "2026-10-04T11:00:00Z", "idle_seconds" => 600},
        {"pane_id" => "%6", "state" => "waiting", "state_since" => "2026-10-04T11:00:00Z", "idle_seconds" => 600},
        {"pane_id" => "%7", "state" => "done", "state_since" => nil, "idle_seconds" => 600},
        {"pane_id" => "%8", "state" => "done", "state_since" => "yesterday", "idle_seconds" => 600}
      ])

      expect(%w[%5 %6 %7 %8].map { |pane| panes.idle?("app", pane) }).to eq([false, false, false, false])
    end

    it "is false when the daemon is not running or does not answer, and starts none" do
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no answer", reason: :timeout))
      expect(panes.idle?("app", "%5")).to be false

      allow(config).to receive(:agent_running?).with("app").and_return(false)
      allow(snapshot_client).to receive(:fetch).and_return("panes" => [{"pane_id" => "%5", "state" => "idle"}])
      expect(panes.idle?("app", "%5")).to be false
      # Only the first call, made while the daemon was running, asked it.
      expect(snapshot_client).to have_received(:fetch).once
      expect(panes.daemon_running?("app")).to be false
      expect(ensured).to eq([])
    end
  end

  describe "#kick" do
    let(:shown) { {"pane_id" => "%5", "kind" => "claude", "state" => "done"} }

    before { allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0) { {"panes" => [shown]} } }

    it "does not type a continuing step's line into a pane whose agent is in the middle of a turn, or at a prompt" do
      allow(tmux).to receive(:deliver)

      %w[working waiting].each do |state|
        shown["state"] = state
        expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false))
          .to include(ok: false, code: "pane_busy", message: "the agent in pane %5 is in the middle of a turn; resume the run when it is done")
      end
      expect(tmux).not_to have_received(:deliver)
    end

    context "when the caller just opened the pane (a new review window)" do
      let(:shown) do
        {"pane_id" => "%5", "kind" => "claude", "state" => "working", "state_changed_by" => "screen", "hook_mode" => "hooks",
         "user_prompt_at" => nil, "main_turn_over_since" => nil, "open_tools" => [], "subagents" => []}
      end

      def kick_opened = panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false, opened: true)

      before { allow(tmux).to receive(:deliver).and_return(Workspace::Tmux::Delivery.new(status: :submitted, message: "ok")) }

      it "types into a pane working by its screen alone, with no prompt submitted since its session started" do
        expect(kick_opened).to eq(ok: true)
        expect(tmux).to have_received(:deliver).with("app", "%5", "x")
      end

      it "refuses a pane whose submitted prompt has no Stop after it, a running tool or sub-agent, or a wait" do
        [{"user_prompt_at" => "2026-10-04T12:00:28.000Z"}, {"open_tools" => ["Bash"]},
          {"subagents" => [{"agent_id" => "a1", "description" => "d", "since" => "2026-10-04T12:00:28Z"}]},
          {"state" => "waiting"}].each do |change|
          shown.merge!(change)
          expect(kick_opened).to include(ok: false, code: "pane_busy")
          shown.merge!("user_prompt_at" => nil, "open_tools" => [], "subagents" => [], "state" => "working")
        end
        expect(tmux).not_to have_received(:deliver)
      end

      it "types into a pane whose prompt's turn the hooks saw end" do
        shown.merge!("user_prompt_at" => "2026-10-04T12:00:20.000Z", "main_turn_over_since" => "2026-10-04T12:00:25.000Z")
        expect(kick_opened).to eq(ok: true)
      end

      it "refuses a working row that can't say: no hooks, or from a daemon before user_prompt_at" do
        shown["hook_mode"] = "scrape"
        expect(kick_opened).to include(ok: false, code: "pane_busy")
        shown["hook_mode"] = "hooks"
        shown.delete("user_prompt_at")
        expect(kick_opened).to include(ok: false, code: "pane_busy")
        expect(tmux).not_to have_received(:deliver)
      end

      context "when the daemon has not named the agent yet (its row is from the SessionStart hook, before a scan)" do
        let(:unnamed) { {"pane_id" => "%5", "kind" => "unknown", "state" => "working", "hook_mode" => "none", "last_event_at" => "2026-10-04T12:00:29Z"} }
        let(:named) { shown.dup }
        let(:on_sleep) { -> { shown.replace(named) if sleeps.size == named_after } }
        let(:named_after) { nil }

        before do
          named
          shown.replace(unnamed)
        end

        it "refuses pane_busy when the row still names no agent after ROW_WAIT" do
          result = kick_opened

          expect(result).to include(ok: false, code: "pane_busy")
          expect(result[:seen]).to include("kind" => "unknown", "state" => "working")
          expect(sleeps).to eq([1.0] * 30)
          expect(tmux).not_to have_received(:deliver)
        end

        it "waits two scans when agentd.poll_interval makes that longer than ROW_WAIT" do
          poll_intervals["app"] = 25

          expect(kick_opened).to include(ok: false, code: "pane_busy")
          expect(sleeps).to eq([1.0] * 50)
        end

        it "refuses pane_busy when the daemon never shows a row for the pane" do
          allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0).and_return("panes" => [])

          result = kick_opened

          expect(result).to include(ok: false, code: "pane_busy")
          expect(result[:seen]).to include("kind" => "unknown", "state" => "unknown")
          expect(sleeps).to eq([1.0] * 30)
          expect(tmux).not_to have_received(:deliver)
        end

        it "types at once into a Claude Code without hooks whose screen is past its start-up" do
          shown.replace(unnamed.merge("kind" => "claude", "state" => "idle"))

          expect(kick_opened).to eq(ok: true)
          expect(sleeps).to eq([])
        end

        context "when a scan names the agent after two reads" do
          let(:named_after) { 2 }

          it "reads the row again until it names the hooked agent, then types" do
            expect(kick_opened).to eq(ok: true)
            expect(sleeps).to eq([1.0, 1.0])
            expect(tmux).to have_received(:deliver).with("app", "%5", "x")
          end
        end

        context "when a scan names the agent after one read with a turn in flight" do
          let(:named_after) { 1 }

          before { named["user_prompt_at"] = "2026-10-04T12:00:29.500Z" }

          it "refuses pane_busy" do
            expect(kick_opened).to include(ok: false, code: "pane_busy")
            expect(sleeps).to eq([1.0])
          end
        end
      end

      it "reads the row once in a pane it did not open" do
        shown["kind"] = "unknown"
        panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)
        expect(sleeps).to eq([])
      end

      it "still refuses the same screen-only working row in a pane it did not open" do
        expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)).to include(ok: false, code: "pane_busy")
        expect(tmux).not_to have_received(:deliver)
      end
    end

    it "returns what a mid-turn refusal saw" do
      shown.merge!("state" => "working", "state_since" => "2026-10-04T12:00:00Z", "state_changed_by" => "screen",
        "last_event_at" => "2026-10-04T12:00:10Z")

      result = panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)

      expect(result[:seen]).to eq("state" => "working", "state_since" => "2026-10-04T12:00:00Z", "changed_by" => "screen",
        "kind" => "claude", "last_event_at" => "2026-10-04T12:00:10Z", "seen_at" => "2026-10-04T12:00:30Z")
      expect(result).not_to have_key(:reason)
    end

    it "returns the failed turn and its kind when the refusal is for a failed turn" do
      shown.merge!("kind" => "shell", "state" => "idle", "state_changed_by" => "hook", "turn_failed" => true,
        "turn_failed_since" => "2026-10-04T12:00:05Z", "turn_failed_kind" => "rate_limit")

      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)[:seen])
        .to include("changed_by" => "turn_failed", "turn_failed" => true, "turn_failed_since" => "2026-10-04T12:00:05Z",
          "turn_failed_kind" => "rate_limit", "kind" => "shell")
    end

    it "types the line and returns no seen when the snapshot cannot be fetched" do
      allow(tmux).to receive(:deliver).and_return(Workspace::Tmux::Delivery.new(status: :submitted, message: "ok"))
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no answer", reason: :timeout))

      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)).to eq(ok: true)
    end

    it "makes no fetch beyond the two it always made for a delivered line, and none for a delivered fresh step" do
      allow(tmux).to receive(:deliver).and_return(Workspace::Tmux::Delivery.new(status: :submitted, message: "ok"))

      panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)
      expect(snapshot_client).to have_received(:fetch).twice

      replies << JSON.generate("ok" => true) + "\n"
      panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)
      expect(snapshot_client).to have_received(:fetch).twice
    end

    it "answers pane_busy for a shell pane showing a failed turn, and types for an agent pane showing one" do
      allow(tmux).to receive(:deliver).and_return(Workspace::Tmux::Delivery.new(status: :submitted, message: "ok"))
      shown.merge!("kind" => "shell", "state" => "idle", "turn_failed" => true)
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)).to include(ok: false, code: "pane_busy")
      expect(tmux).not_to have_received(:deliver)

      shown["kind"] = "claude"
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)).to eq(ok: true)
    end

    it "types it when the agent is idle or done, when the daemon does not know the pane, and when the daemon does not answer" do
      allow(tmux).to receive(:deliver).and_return(Workspace::Tmux::Delivery.new(status: :submitted, message: "ok"))

      %w[idle done].each do |state|
        shown["state"] = state
        expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)).to eq(ok: true)
      end
      shown["pane_id"] = "%9"
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)).to eq(ok: true)
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no answer", reason: :timeout))
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)).to eq(ok: true)
    end
    it "types the line into the pane for a step that continues the conversation" do
      allow(tmux).to receive(:deliver).with("app", "%5", "Read plan.md and follow it.")
        .and_return(Workspace::Tmux::Delivery.new(status: :submitted, message: "ok"))

      expect(panes.kick(workspace: "app", pane: "%5", text: "Read plan.md and follow it.", fresh: false)).to eq(ok: true)
      expect(sockets).to eq([])
    end

    it "starts the daemon for a step that continues the conversation too, and types nothing when it can't be started" do
      allow(tmux).to receive(:deliver).and_return(Workspace::Tmux::Delivery.new(status: :submitted, message: "ok"))

      panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)
      expect(ensured).to eq(["app"])

      ensure_result.status = :failed
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)).to include(ok: false, code: "no_daemon")
      expect(tmux).to have_received(:deliver).once
    end

    it "counts text that may have reached the pane as delivered, since typing it again would send it twice" do
      allow(tmux).to receive(:deliver).and_return(Workspace::Tmux::Delivery.new(status: :unsubmitted, message: "Enter left the screen unchanged"))

      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)).to eq(ok: true)
    end

    it "reports text that never reached the pane, and a pane that is gone" do
      allow(tmux).to receive(:deliver).and_return(Workspace::Tmux::Delivery.new(status: :failed, message: "tmux could not paste into %5"))
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false))
        .to eq(ok: false, code: "not_delivered", message: "tmux could not paste into %5")

      allow(tmux).to receive(:session_name_for_pane).with("%5").and_return(nil)
      allow(tmux).to receive(:session_name_for_pane).with("%5", project: "app", strict: true).and_return(nil)
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false))
        .to eq(ok: false, code: "pane_gone", message: "pane %5 of 'app' is gone")
    end

    it "says no_such_pane, not pane_gone, when the plain lookup misses a pane the strict lookup lists" do
      allow(tmux).to receive(:session_name_for_pane).with("%5").and_return(nil)
      allow(tmux).to receive(:session_name_for_pane).with("%5", project: "app", strict: true).and_return("app")

      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false))
        .to eq(ok: false, code: "no_such_pane", message: "pane %5 of 'app' could not be read, but tmux still lists it")
    end

    it "has the daemon clear the conversation and type the line for a fresh step, and waits for the outcome" do
      replies << JSON.generate("ok" => true, "status" => "restarted", "pane_id" => "%5") + "\n"

      expect(panes.kick(workspace: "app", pane: "%5", text: "Read plan.md and follow it.", fresh: true)).to eq(ok: true)
      expect(ensured).to eq(["app"])
      expect(sockets.map(&:first)).to eq(["/run/app.sock"])
      expect(sockets.first.last.sent).to eq([{"type" => "restart_agent", "workspace" => "app", "pane" => "%5",
                                              "prompt" => "Read plan.md and follow it.", "force" => false, "wait" => true}])
    end

    describe "the typing mark (typing:) of a fresh step" do
      let(:asked) { [] }

      def typing(answer)
        lambda do
          asked << sockets.map { |_path, socket| socket.sent.size }
          answer
        end
      end

      it "asks once, with the socket open and nothing written to it yet" do
        replies << JSON.generate("ok" => true) + "\n"

        expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true, typing: typing(true))).to eq(ok: true)
        expect(asked).to eq([[0]])
        expect(sockets.first.last.sent.size).to eq(1)
      end

      it "is not asked when there is no daemon to send to" do
        expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true, typing: typing(true))).to include(ok: false, code: "no_daemon")
        expect(asked).to eq([])
      end

      it "writes nothing to the socket and answers not_typed when it says no or raises" do
        replies << JSON.generate("ok" => true) + "\n"
        expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true, typing: typing(false))).to include(ok: false, code: "not_typed")

        replies << JSON.generate("ok" => true) + "\n"
        expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true, typing: -> { raise "boom" })).to include(ok: false, code: "not_typed")
        expect(sockets.map { |_path, socket| socket.sent }).to eq([[], []])
      end
    end

    describe "a pane whose turn is marked as hung" do
      let(:message) do
        "the agent in pane %5 looks hung: its screen shows a running turn, but it has sent no events for 45m; " \
          "the step's line was not typed. Try Escape in pane %5; if its agent doesn't answer, stop it. Only then resume the run"
      end

      before do
        allow(tmux).to receive(:deliver)
        shown.merge!("state" => "working", "turn_stuck" => true, "turn_stuck_since" => "2026-10-04T11:45:30.000Z", "last_event_at" => "2026-10-04T11:15:30Z")
      end

      it "says so for a continuing step's line, with what it saw, typing nothing" do
        result = panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)

        expect(result).to include(ok: false, code: "pane_busy", reason: "turn_stuck", message: message)
        expect(result[:seen]).to include("state" => "working", "turn_stuck" => true, "turn_stuck_since" => "2026-10-04T11:45:30.000Z",
          "last_event_at" => "2026-10-04T11:15:30Z", "refusal_reason" => "turn_stuck")
        expect(tmux).not_to have_received(:deliver)
      end

      it "keeps the daemon's own words and reason for a fresh step, and what the pane showed after" do
        replies << JSON.generate("ok" => false, "error" => "pane_busy", "message" => "the agent in pane %5 looks hung", "reason" => "turn_stuck") + "\n"

        result = panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)

        expect(result).to include(code: "pane_busy", reason: "turn_stuck", message: "the agent in pane %5 looks hung")
        expect(result[:seen]).to include("turn_stuck" => true, "turn_stuck_since" => "2026-10-04T11:45:30.000Z", "read_after" => true)
      end

      it "reads as before while the pane waits on a person, where Escape would answer the question" do
        shown["state"] = "waiting"

        result = panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)

        expect(result).to include(code: "pane_busy", message: "the agent in pane %5 is in the middle of a turn; resume the run when it is done")
        expect(result).not_to have_key(:reason)
      end
    end

    it "passes on when the daemon confirmed the new conversation" do
      replies << JSON.generate("ok" => true, "status" => "restarted", "cleared_at" => "2026-11-14T12:00:03.000Z") + "\n"

      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)).to eq(ok: true, cleared_at: "2026-11-14T12:00:03.000Z")
    end

    it "keeps the reason the daemon gives for a busy pane" do
      replies << JSON.generate("ok" => false, "error" => "pane_busy", "message" => "pane %5 kept changing", "reason" => "background_activity") + "\n"

      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true))
        .to include(ok: false, code: "pane_busy", message: "pane %5 kept changing", reason: "background_activity")
    end

    it "reads the snapshot once after a fresh step's pane_busy reply and marks it read_after" do
      shown.merge!("state" => "working", "state_changed_by" => "hook")
      replies << JSON.generate("ok" => false, "error" => "pane_busy", "message" => "m", "reason" => "background_activity") + "\n"

      result = panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)

      expect(result[:seen]).to include("state" => "working", "changed_by" => "hook", "refusal_reason" => "background_activity",
        "read_after" => true, "seen_at" => "2026-10-04T12:00:30Z")
      expect(snapshot_client).to have_received(:fetch).once
    end

    it "leaves seen out when that fetch fails" do
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no", reason: :timeout))
      replies << JSON.generate("ok" => false, "error" => "pane_busy", "message" => "m", "reason" => "background_activity") + "\n"

      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true))
        .to eq(ok: false, code: "pane_busy", message: "m", reason: "background_activity")
    end

    it "does not fetch for a fresh step's other refusals or its success" do
      replies << JSON.generate("ok" => false, "error" => "context_unknown", "message" => "m") + "\n"
      panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)
      replies << JSON.generate("ok" => true) + "\n"
      panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)

      expect(snapshot_client).not_to have_received(:fetch)
    end

    it "sends the run id, so the daemon stops typing once the run is gone" do
      replies << JSON.generate("ok" => true) + "\n"

      panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true, run_id: "wr_1")

      expect(sockets.first.last.sent.first).to include("run_id" => "wr_1")
    end

    it "keeps what the daemon says kept a moving screen from being accepted" do
      replies << JSON.generate("ok" => false, "error" => "pane_busy", "message" => "kept changing", "reason" => "background_activity",
        "details" => {"proof_missing" => "transcript_activity:cost-v2"}) + "\n"

      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)).to include(ok: false, code: "pane_busy", message: "kept changing",
        reason: "background_activity", proof_missing: "transcript_activity:cost-v2")
    end

    it "keeps the daemon's warning, on a success and on a failure" do
      replies << JSON.generate("ok" => true, "warning" => "may be lost") + "\n"
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)).to eq(ok: true, warning: "may be lost")

      replies.clear
      replies << JSON.generate("ok" => false, "error" => "not_delivered", "message" => "m", "reason" => "prompt_unconfirmed", "warning" => "may be lost") + "\n"
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true))
        .to eq(ok: false, code: "not_delivered", message: "m", reason: "prompt_unconfirmed", warning: "may be lost")
    end

    it "passes on the daemon's refusal, with its code and how to fix it" do
      replies << JSON.generate("ok" => false, "error" => "context_unknown", "message" => "can't read context usage for pane 0.1", "fix" => "Run workspace doctor.") + "\n"

      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true))
        .to eq(ok: false, code: "context_unknown", message: "can't read context usage for pane 0.1 Run workspace doctor.")
    end

    it "reports a daemon that can't be started, doesn't answer, hangs up, or replies with something unreadable" do
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)).to include(ok: false, code: "no_daemon")

      replies << nil
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)).to include(ok: false, code: "connection_failed")

      replies << "not json\n"
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)).to include(ok: false, code: "unreadable_reply")

      # A daemon that takes the request and never answers: the wait ends, with the run's lock still held by the caller.
      replies << :silent
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true))
        .to eq(ok: false, code: "connection_failed", message: "The agent daemon for 'app' did not answer within 150s.")

      ensure_result.status = :failed
      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: true)).to include(ok: false, code: "no_daemon")
    end
  end

  describe "#type_if_idle" do
    def type_line = panes.type_if_idle(workspace: "app", pane: "%5", text: "Stop any background work.")

    def reply(fields) = replies << (JSON.generate(fields) + "\n")

    it "sends one prompt_send that types now or not at all, and answers ok when the daemon delivered it" do
      reply("ok" => true, "delivered" => true, "submitted" => true)

      expect(type_line).to eq(ok: true)
      expect(sockets.first.last.sent).to eq([{"type" => "prompt_send", "workspace" => "app", "pane_id" => "%5",
                                              "text" => "Stop any background work.", "when_idle" => false}])
      expect(ensured).to be_empty
    end

    {
      "pane_busy" => "not_ready",
      "pane_waiting" => "question_open",
      "not_submitted" => nil,
      "not_delivered" => "cancelled",
      "pane_not_ready" => "unknown"
    }.each do |code, reason|
      it "answers the daemon's #{code} with its code, message and reason" do
        reply({"ok" => false, "error" => code, "message" => "refused", "reason" => reason}.compact)

        expect(type_line).to eq({ok: false, code: code, message: "refused", reason: reason}.compact)
      end
    end

    it "answers not_delivered for an ok reply that does not say delivered, such as a queued one" do
      reply("ok" => true, "queued" => true, "id" => "q1", "position" => 1)

      expect(type_line).to include(ok: false, code: "not_delivered")
    end

    it "answers no_daemon when there is no socket to open, and starts no daemon" do
      expect(type_line).to include(ok: false, code: "no_daemon")
      expect(ensured).to be_empty
    end

    it "answers connection_failed for a dropped connection, a silent daemon and an unreadable reply" do
      replies << nil
      expect(type_line).to include(ok: false, code: "connection_failed")

      replies << :silent
      expect(type_line).to include(ok: false, code: "connection_failed")

      replies << "not json\n"
      expect(type_line).to include(ok: false, code: "unreadable_reply")
    end
  end

  def box(*above, input: "")
    rule = "─" * 40
    [*above, rule, "❯ #{input}", rule, "  [Model] status", ""].join("\n")
  end

  describe ".settled?" do
    let(:at) { Time.utc(2026, 11, 10, 12, 0, 0) }

    it "is true only for a turn that is over and idle for IDLE_FLOOR seconds" do
      expect(described_class.settled?({"state" => "idle", "idle_seconds" => 5}, at)).to be(true)
      expect(described_class.settled?({"state" => "idle", "idle_seconds" => 4}, at)).to be(false)
      expect(described_class.settled?({"state" => "working", "idle_seconds" => 60}, at)).to be(false)
      expect(described_class.settled?(nil, at)).to be(false)
    end

    it "is false while a background sub-agent is running in the pane" do
      shown = {"state" => "working", "idle_seconds" => 60, "subagents" => [{"agent_id" => "a1", "description" => "d", "since" => "2026-11-10T11:58:00Z"}]}

      expect(described_class.settled?(shown, at)).to be(false)
    end
  end

  describe "#main_turn_over?" do
    let(:stopped_at) { "2026-10-04T12:00:10.000Z" }
    let(:transcript) { File.join(@dir, "t.jsonl") }
    let(:row) do
      {"pane_id" => "%5", "kind" => "claude", "state" => "done", "activity_state" => "working", "open_tools" => [], "turn_failed" => false,
       "main_turn_over_since" => stopped_at, "transcript_path" => transcript, "last_event_at" => "2026-10-04T12:00:10Z"}
    end
    let(:no_stop) { {"state" => "idle", "activity_state" => "idle", "main_turn_over_since" => nil, "transcript_path" => nil, "last_event_at" => nil} }
    let(:screen) { [box] }

    def record(type, at, **extra) = {"type" => type, "timestamp" => at, **extra}

    def write_transcript(*records)
      File.write(transcript, records.map { |entry| JSON.generate(entry) + "\n" }.join)
    end

    def over? = panes.main_turn_over?("app", "%5")

    before do
      write_transcript(record("assistant", "2026-10-04T12:00:09.000Z"), record("system", "2026-10-04T12:00:11.000Z"))
      allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0) { {"panes" => [row]} }
      allow(tmux).to receive(:capture_screen_scrollback).with("%5") { screen.first }
    end

    it "is false when tmux can't be run" do
      allow(tmux).to receive(:capture_screen_scrollback).and_raise(Errno::ENOENT)
      expect(over?).to be(false)
    end

    context "after a Stop" do
      it "is true with housekeeping alone after the Stop and a quiet box" do
        expect(over?).to be(true)
      end

      it "goes by the screen and the hooks, not by a done mark" do
        row["state"] = "working"
        expect(over?).to be(true)
      end

      it "is false for a woken turn with no hook yet: queue-operation in the transcript, a clear screen" do
        write_transcript(record("queue-operation", "2026-10-04T12:00:12.000Z"))
        expect(over?).to be(false)
      end

      it "does not fall back to the rule for no Stop when the transcript shows activity" do
        write_transcript(record("queue-operation", "2026-10-04T12:00:12.000Z"))
        row.merge!("state" => "idle", "activity_state" => "idle", "last_event_at" => "2026-10-04T11:59:00Z")
        expect(over?).to be(false)
      end

      it "is false for a woken turn with no hook yet: a spinner row, a clean transcript" do
        screen[0] = box("✽ Frosting… (3s · ↓ 12 tokens)", "")
        expect(over?).to be(false)
      end

      it "is false with a draft, and true with a suggestion" do
        screen[0] = box(input: "half a thought")
        expect(over?).to be(false)

        screen[0] = box(input: "\e[2msend the reply\e[0m")
        expect(over?).to be(true)
      end

      it "is false with a nil transcript path, and an unreadable transcript" do
        row["transcript_path"] = nil
        expect(over?).to be(false)

        row["transcript_path"] = File.join(@dir, "gone.jsonl")
        expect(over?).to be(false)
      end

      it "is false for a stored time that can't be read" do
        row["main_turn_over_since"] = "yesterday"
        expect(over?).to be(false)
      end

      it "ignores a sub-agent's records after the Stop" do
        write_transcript(record("assistant", "2026-10-04T12:00:12.000Z", isSidechain: true))
        expect(over?).to be(true)
      end
    end

    context "with no Stop to go by" do
      before { row.merge!(no_stop) }

      it "is true with no hook event at all: a pane with no hooks, a daemon restarted since the Stop" do
        expect(over?).to be(true)
      end

      it "goes by the age of the last hook event, since activity_state can be a scan stale" do
        row["last_event_at"] = "2026-10-04T12:00:25Z"
        expect(over?).to be(false)

        row["last_event_at"] = "2026-10-04T11:59:59Z"
        expect(over?).to be(true)
      end

      it "is held by a background sub-agent's hook events only while they arrive" do
        row["last_event_at"] = "2026-10-04T12:00:29Z"
        expect(over?).to be(false)

        now[0] += 31
        expect(over?).to be(true)
      end

      it "is false while the screen reads working" do
        row["activity_state"] = "working"
        expect(over?).to be(false)
      end

      it "is false with a draft" do
        screen[0] = box(input: "half a thought")
        expect(over?).to be(false)
      end

      it "with a tool left open by Esc, goes by the screen" do
        row["open_tools"] = ["Bash"]
        expect(over?).to be(true)

        screen[0] = box("  ⎿  Running… (54s · timeout 5m)", "")
        expect(over?).to be(false)
      end

      it "is false with a question tool's menu open" do
        row["open_tools"] = ["AskUserQuestion"]
        expect(over?).to be(false)
      end
    end

    %w[after_stop no_stop].each do |name|
      context "in the #{name} case" do
        before { row.merge!(no_stop) if name == "no_stop" }

        it "is false for a failed turn, a permission prompt and another kind" do
          row["turn_failed"] = true
          expect(over?).to be(false)
          row["turn_failed"] = false

          row["state"] = "waiting"
          expect(over?).to be(false)
          row["state"] = "idle"

          row["activity_state"] = "waiting"
          expect(over?).to be(false)
          row["activity_state"] = "idle"

          row["kind"] = "codex"
          expect(over?).to be(false)
        end

        it "is false for a failed capture" do
          screen[0] = nil
          expect(over?).to be(false)
        end
      end
    end

    it "is false with no row, no daemon and a daemon that doesn't answer" do
      allow(snapshot_client).to receive(:fetch).and_return("panes" => [])
      expect(over?).to be(false)

      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no", reason: :timeout))
      expect(over?).to be(false)

      allow(config).to receive(:agent_running?).and_return(false)
      expect(over?).to be(false)
    end

    it "is false for a row from a daemon before this code" do
      row.reject! { |key, _| %w[activity_state open_tools main_turn_over_since transcript_path].include?(key) }
      expect(over?).to be(false)
    end
  end

  describe "the screen check before a continuing step's line" do
    let(:shown) { {"pane_id" => "%5", "kind" => "claude", "state" => "done", "activity_state" => "working", "open_tools" => []} }
    let(:snapshot) { {"features" => ["parked_resume"], "panes" => [shown]} }
    let(:screen) { [box] }
    let(:typed) { Workspace::Tmux::Delivery.new(status: :submitted, message: "ok") }

    def kick = panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false)

    before do
      allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0) { snapshot }
      allow(tmux).to receive(:capture_screen_scrollback).with("%5") { screen.first }
      allow(tmux).to receive(:deliver).and_return(typed)
    end

    it "types into an empty box and into a suggestion, with no wait" do
      expect(kick).to eq(ok: true)

      screen[0] = box(input: "\e[2msend the reply\e[0m")
      expect(kick).to eq(ok: true)
      expect(tmux).to have_received(:deliver).twice
      expect(sleeps).to eq([])
    end

    describe "the typing mark (typing:)" do
      let(:order) { [] }
      let(:answer) { true }
      let(:typing) do
        lambda do
          order << :typing
          answer
        end
      end

      def kick_marked = panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false, typing: typing)

      before do
        allow(tmux).to receive(:deliver) do
          order << :deliver
          typed
        end
      end

      it "asks once, just before the first key" do
        expect(kick_marked).to eq(ok: true)
        expect(order).to eq([:typing, :deliver])
      end

      it "is not asked when the pane refuses: a spinner, a busy row, or a pane that is gone" do
        screen[0] = box("✽ Frosting… (3s)", "")
        expect(kick_marked).to include(ok: false, code: "pane_busy")

        screen[0] = box
        shown["activity_state"] = nil
        shown["state"] = "working"
        expect(kick_marked).to include(ok: false, code: "pane_busy")

        allow(tmux).to receive(:session_name_for_pane).with("%5").and_return(nil)
        allow(tmux).to receive(:session_name_for_pane).with("%5", project: "app", strict: true).and_return(nil)
        expect(kick_marked).to include(ok: false, code: "pane_gone")
        expect(order).to eq([])
      end

      context "when it says no" do
        let(:answer) { false }

        it "types nothing and answers not_typed" do
          expect(kick_marked).to include(ok: false, code: "not_typed")
          expect(order).to eq([:typing])
        end
      end

      context "when it raises" do
        let(:typing) { -> { raise Workspace::Error.new("run ended", code: "run_not_active") } }

        it "types nothing and answers not_typed" do
          expect(kick_marked).to include(ok: false, code: "not_typed")
          expect(tmux).not_to have_received(:deliver)
        end
      end
    end

    it "types into an idle box whose top rule scrolled into history on a short pane" do
      rule = "─" * 40
      raw = [rule, "❯ ", rule, "  [Model] status", ""].join("\n")
      allow(tmux).to receive(:capture_screen_scrollback).with("%5").and_return(Workspace::Tmux::StyledCapture.new(raw, 1).freeze)

      expect(kick).to eq(ok: true)
      expect(tmux).to have_received(:deliver).once
    end

    it "refuses a pane whose only input box sits entirely in history rows, typing nothing" do
      rule = "─" * 40
      raw = [rule, "❯ ", rule, "  some output", "  more output", ""].join("\n")
      allow(tmux).to receive(:capture_screen_scrollback).with("%5").and_return(Workspace::Tmux::StyledCapture.new(raw, 3).freeze)

      expect(kick).to include(ok: false, code: "pane_busy")
      expect(tmux).not_to have_received(:deliver)
    end

    it "refuses a spinner row with its reason, after waiting SCREEN_SETTLE, typing nothing" do
      screen[0] = box("✽ Frosting… (3s)", "")

      expect(kick).to include(ok: false, code: "pane_busy", reason: "turn_started", message: a_string_including("pane %5"))
      expect(sleeps).to eq([0.5] * 10)
      expect(tmux).not_to have_received(:deliver)
    end

    it "returns what a screen refusal saw, with its reason" do
      shown.merge!("state_since" => "2026-10-04T12:00:00Z", "state_changed_by" => "screen")
      screen[0] = box("✽ Frosting… (3s)", "")

      expect(kick[:seen]).to include("state" => "done", "changed_by" => "screen", "refusal_reason" => "turn_started",
        "kind" => "claude", "seen_at" => "2026-10-04T12:00:35Z")
    end

    it "says the pane is hung when the screen refuses a pane marked so, whose last turn reads as done" do
      shown.merge!("turn_stuck" => true, "turn_stuck_since" => "2026-10-04T12:00:00.000Z", "last_event_at" => "2026-10-04T11:30:30Z")
      screen[0] = box("✽ Frosting… (3s)", "")

      result = kick

      expect(result).to include(ok: false, code: "pane_busy", reason: "turn_stuck", message: a_string_including("pane %5 looks hung", "no events for 30m"))
      expect(result[:seen]).to include("state" => "done", "turn_stuck" => true, "refusal_reason" => "turn_stuck")
      expect(tmux).not_to have_received(:deliver)
    end

    it "keeps the screen's reason for a marked pane the daemon reads as waiting on a person" do
      shown.merge!("turn_stuck" => true, "activity_state" => "waiting")
      screen[0] = box("✽ Frosting… (3s)", "")

      result = kick

      expect(result).to include(ok: false, code: "pane_busy")
      expect(result[:reason].to_s).not_to eq("turn_stuck")
    end

    it "refuses a draft with its reason, typing nothing" do
      screen[0] = box(input: "half a thought")

      expect(kick).to include(ok: false, code: "pane_busy", reason: "input_not_empty")
      expect(tmux).not_to have_received(:deliver)
    end

    it "still refuses a draft in a pane the caller just opened, working by its screen alone" do
      shown.merge!("state" => "working", "hook_mode" => "hooks", "user_prompt_at" => nil, "main_turn_over_since" => nil, "subagents" => [])
      screen[0] = box(input: "half a thought")

      expect(panes.kick(workspace: "app", pane: "%5", text: "x", fresh: false, opened: true))
        .to include(ok: false, code: "pane_busy", reason: "input_not_empty")
      expect(tmux).not_to have_received(:deliver)
    end

    context "when the refusal clears within SCREEN_SETTLE" do
      let(:on_sleep) { -> { screen[0] = box if sleeps.size == 3 } }

      it "types" do
        screen[0] = box("✽ Frosting… (3s)", "")

        expect(kick).to eq(ok: true)
        expect(sleeps).to eq([0.5] * 3)
        expect(tmux).to have_received(:deliver).once
      end
    end

    context "when the daemon's row changes between looks" do
      let(:on_sleep) { -> { shown["open_tools"] = [] if sleeps.size == 2 } }

      it "fetches the snapshot again on each retry" do
        shown["open_tools"] = ["AskUserQuestion"]

        expect(kick).to eq(ok: true)
        expect(snapshot_client).to have_received(:fetch).exactly(4).times
      end
    end

    context "when the daemon stops answering after a refusal" do
      let(:on_sleep) { -> { allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no", reason: :timeout)) } }

      it "keeps the refusal" do
        screen[0] = box("✽ Frosting… (3s)", "")

        expect(kick).to include(ok: false, code: "pane_busy", reason: "turn_started")
        expect(tmux).not_to have_received(:deliver)
      end
    end

    it "types as today for another kind and for no row, without reading the screen" do
      shown["kind"] = "codex"
      expect(kick).to eq(ok: true)

      snapshot["panes"] = []
      expect(kick).to eq(ok: true)
      expect(tmux).not_to have_received(:capture_screen_scrollback)
    end

    it "types as today against a daemon from before this code" do
      snapshot.delete("features")
      shown.delete("activity_state")
      shown.delete("open_tools")

      expect(kick).to eq(ok: true)
      expect(tmux).not_to have_received(:capture_screen_scrollback)
    end
  end

  describe "#parkable?" do
    let(:snapshot) { {"features" => ["parked_resume"], "panes" => [{"pane_id" => "%5", "kind" => "claude"}]} }

    before do
      allow(snapshot_client).to receive(:fetch).with("app") { snapshot }
      allow(tmux).to receive(:session_name_for).with("app").and_return("app-session")
      allow(tmux).to receive(:pane_details).with("app-session").and_return([{id: "%5"}, {id: "%6"}])
    end

    it "is true for a Claude Code row, having started the daemon" do
      expect(panes.parkable?("app", "%5")).to be(true)
      expect(ensured).to eq(["app"])
    end

    it "is false for a shell or Codex row" do
      %w[shell codex].each do |kind|
        snapshot["panes"].first["kind"] = kind
        expect(panes.parkable?("app", "%5")).to be(false)
      end
    end

    it "is true for a missing row in window 0, false for a pane in another window" do
      snapshot["panes"] = []

      expect(panes.parkable?("app", "%6")).to be(true)
      expect(panes.parkable?("app", "%9")).to be(false)
    end

    it "is false for a snapshot with no features" do
      snapshot.delete("features")
      expect(panes.parkable?("app", "%5")).to be(false)
    end

    it "is false when the daemon can't start or doesn't answer" do
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no", reason: :no_daemon))
      expect(panes.parkable?("app", "%5")).to be(false)

      ensure_result.status = :failed
      expect(panes.parkable?("app", "%5")).to be(false)
    end
  end

  describe "#pane_row" do
    it "is the pane's entry in the daemon's snapshot, and nil for another pane or a daemon that doesn't answer" do
      allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0) { {"panes" => [{"pane_id" => "%5", "state" => "idle"}]} }

      expect(panes.pane_row("app", "%5")).to eq("pane_id" => "%5", "state" => "idle")
      expect(panes.pane_row("app", "%9")).to be_nil

      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no", reason: :no_daemon))
      expect(panes.pane_row("app", "%5")).to be_nil
    end
  end

  describe "#respawn_daemon" do
    it "asks for the daemon to be running and says whether it is" do
      expect(panes.respawn_daemon("app")).to eq(ok: true, detail: nil)
      expect(ensured).to eq(["app"])
    end

    it "carries the reason a daemon could not be started" do
      result = Workspace::Commands::EnsureAgent::Result.new(:failed, "no tmux session")
      allow(snapshot_client).to receive(:fetch)
      ensure_result.status = result.status
      ensure_result.detail = result.detail

      expect(panes.respawn_daemon("app")).to eq(ok: false, detail: "no tmux session")
    end
  end

  describe ".agent_gone_row?" do
    it "is true for a shell idle 30 seconds and false for no row" do
      expect(described_class.agent_gone_row?({"kind" => "shell", "idle_seconds" => 30})).to be(true)
      expect(described_class.agent_gone_row?(nil)).to be(false)
    end
  end

  describe "#agent_gone?" do
    let(:row) { {"pane_id" => "%5", "kind" => "shell", "idle_seconds" => 30} }

    before { allow(snapshot_client).to receive(:fetch).with("app", timeout: 1.0) { {"panes" => [row]} } }

    it "is true for a shell row idle 30 seconds, false before that" do
      expect(panes.agent_gone?("app", "%5")).to be(true)

      row["idle_seconds"] = 29
      expect(panes.agent_gone?("app", "%5")).to be(false)
    end

    it "is false for an agent row and for no row" do
      row["kind"] = "claude"
      expect(panes.agent_gone?("app", "%5")).to be(false)
      expect(panes.agent_gone?("app", "%9")).to be(false)
    end

    it "is false for a daemon that doesn't answer" do
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no", reason: :no_daemon))
      expect(panes.agent_gone?("app", "%5")).to be(false)
    end
  end

  describe "#pane_pid" do
    it "answers the process tmux started in the pane, as the workspace's session lists it" do
      allow(tmux).to receive(:session_name_for).with("app").and_return("app")
      allow(tmux).to receive(:pane_details).with("app", window: nil).and_return([{id: "%5", window: 0, index: 1, pid: 41}, {id: "%7", window: 1, index: 0, pid: 0}])

      expect(panes.pane_pid("app", "%5")).to eq(41)
      expect(panes.pane_pid("app", "%6")).to be_nil
      expect(panes.pane_pid("app", "%7")).to be_nil
    end

    it "answers nil when tmux can't be read" do
      allow(tmux).to receive(:session_name_for).with("app").and_return("app")
      allow(tmux).to receive(:pane_details).and_raise(Errno::ENOENT)

      expect(panes.pane_pid("app", "%5")).to be_nil
    end
  end

  describe "#session_live?" do
    it "asks tmux for the session name it stored" do
      allow(tmux).to receive(:session_name_for).with("foo.js").and_return("foo_js")
      allow(tmux).to receive(:session_exists?).with("foo_js").and_return(true)

      expect(panes.session_live?("foo.js")).to be(true)
    end
  end

  describe "#pane_gone?" do
    it "says whether tmux still knows the pane" do
      allow(tmux).to receive(:session_name_for_pane).with("%5", project: nil, strict: true).and_return("app")
      expect(panes.pane_gone?("%5")).to be(false)

      allow(tmux).to receive(:session_name_for_pane).with("%5", project: nil, strict: true).and_return(nil)
      expect(panes.pane_gone?("%5")).to be(true)
    end

    it "asks the run's workspace's own tmux socket" do
      allow(tmux).to receive(:session_name_for_pane).with("%5", project: "app", strict: true).and_return(nil)

      expect(panes.pane_gone?("%5", workspace: "app")).to be(true)
    end

    it "is false when tmux can't be run" do
      allow(tmux).to receive(:session_name_for_pane).and_raise(Errno::ENOENT)
      expect(panes.pane_gone?("%5")).to be(false)
    end

    it "is false when tmux does not answer in time: a wedged server is not a gone pane" do
      allow(tmux).to receive(:session_name_for_pane).with("%5", project: nil, strict: true)
        .and_raise(Workspace::Error, "tmux display-message did not respond within 5s")

      expect(panes.pane_gone?("%5")).to be(false)
    end
  end

  describe "#require_daemon" do
    it "starts the daemon when none runs, and refuses with no_daemon when it can't be" do
      panes.require_daemon("app")
      expect(ensured).to eq(["app"])

      ensure_result.status = :failed
      expect { panes.require_daemon("app") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("no_daemon") }
    end
  end

  describe ".review_mark" do
    it "reads back the run, step and round it writes, and nothing else" do
      expect(described_class.parse_review_mark(described_class.review_mark("wr_1", "plan", 3))).to eq(["wr_1", "plan", 3])
      expect(described_class.parse_review_mark("wr_1:plan")).to be_nil
      expect(described_class.parse_review_mark("wr_1:plan:x")).to be_nil
      expect(described_class.parse_review_mark(nil)).to be_nil
    end
  end

  describe "#close_review" do
    let(:tmux) { FakeTmux.new(session_name: "app") }

    before do
      tmux.review_window_list = [
        {window: "@1", name: "review-plan", review: "wr_1:plan:1", pane: "%11", pid: 1},
        {window: "@2", name: "renamed by hand", review: "wr_1:build:2", pane: "%12", pid: 2},
        {window: "@3", name: "review-plan", review: "wr_2:plan:1", pane: "%13", pid: 3}
      ]
    end

    it "closes the run's windows of one step by their mark, whatever pane or name they have" do
      expect(panes.close_review("app", "wr_1", step: "plan")).to eq(["@1"])
      expect(tmux.killed_windows).to eq(["@1"])
    end

    it "closes every window of the run with no step, and none of another run's" do
      expect(panes.close_review("app", "wr_1")).to eq(["@1", "@2"])
      expect(tmux.review_window_list.map { |window| window[:window] }).to eq(["@3"])
    end

    it "closes nothing when no window is marked for the run" do
      expect(panes.close_review("app", "wr_9")).to eq([])
      expect(tmux.killed_windows).to be_empty
    end

    it "with a round, leaves the window of a later round, so a late close of round K does not close round K+1's" do
      tmux.review_window_list << {window: "@4", name: "review-plan", review: "wr_1:plan:2", pane: "%14", pid: 4}

      expect(panes.close_review("app", "wr_1", step: "plan", round: 1)).to eq(["@1"])
      expect(panes.close_review("app", "wr_1", step: "plan", round: 2)).to eq(["@4"])
    end

    it "removes the reviewer binding of each pane it closed, and only those" do
      bindings.bind("%11", "kind" => "run", "id" => "wr_1", "role" => "reviewer", "round" => 1)
      bindings.bind("%12", "kind" => "run", "id" => "wr_1", "role" => "reviewer", "round" => 2)

      panes.close_review("app", "wr_1", step: "plan")

      expect(bindings.binding_for("%11")).to be_nil
      expect(bindings.binding_for("%12")).to include("round" => 2)
    end

    context "for a workspace on its own tmux socket" do
      let(:tmux) { FakeTmux.new(session_name: "app", sockets: {"app" => "custom"}) }

      it "closes nothing on the default server, where a session of the same name may be another's" do
        expect(panes.close_review("app", "wr_1")).to eq([])
        expect(tmux.killed_windows).to be_empty
      end
    end
  end

  describe "#close_review with tmux read through a time limit" do
    let(:tmux) { instance_double(Workspace::Tmux, custom_socket_option: nil, session_name_for: "app") }

    it "lists and closes with a time limit, and closes nothing when tmux does not answer in time" do
      limit = described_class::TMUX_READ_TIMEOUT
      allow(tmux).to receive(:review_windows).with("app", timeout: limit).and_return([{window: "@1", review: "wr_1:plan:1", pane: "%11"}])
      allow(tmux).to receive(:kill_window).with("@1", timeout: limit).and_return(true)

      expect(panes.close_review("app", "wr_1", step: "plan")).to eq(["@1"])

      allow(tmux).to receive(:review_windows).and_raise(Timeout::Error)
      expect(panes.close_review("app", "wr_1")).to eq([])
    end
  end

  describe "#review_pane_state" do
    let(:tmux) { FakeTmux.new(session_name: "app", details: [{id: "%5", window: 0, index: 1}]) }

    it "is live while the pane is on the server the round recorded" do
      tmux.server_pid = "100"

      expect(panes.review_pane_state("app", "%9", "100")).to eq(:live)
    end

    it "can't tell with no server recorded, since a restarted server may have reused the pane id" do
      tmux.server_pid = "100"

      expect(panes.review_pane_state("app", "%9", nil)).to be_nil
    end

    it "is server_restarted when a pane of that id is on another server, which reused the id" do
      tmux.server_pid = "200"

      expect(panes.review_pane_state("app", "%9", "100")).to eq(:server_restarted)
    end

    it "is server_restarted for a pane tmux lacks when the session's server is another one" do
      tmux.server_pid = nil
      tmux.session_server_pid = "200"

      expect(panes.review_pane_state("app", "%9", "100")).to eq(:server_restarted)
    end

    it "is gone only when the session's server is the recorded one and lists its panes without this one" do
      tmux.server_pid = nil
      tmux.session_server_pid = "100"

      expect(panes.review_pane_state("app", "%9", "100")).to eq(:gone)
      tmux.details = [{id: "%9", window: 2, index: 0}]
      expect(panes.review_pane_state("app", "%9", "100")).to be_nil
    end

    it "can't tell when tmux can't be reached or read, so the sweep leaves the round alone" do
      tmux.server_pid = nil
      tmux.session_server_pid = nil
      expect(panes.review_pane_state("app", "%9", "100")).to be_nil

      tmux.session_server_pid = "100"
      tmux.details = []
      expect(panes.review_pane_state("app", "%9", "100")).to be_nil

      allow(tmux).to receive(:server_pid_for_pane).and_raise(Errno::ENOENT)
      expect(panes.review_pane_state("app", "%9", "100")).to be_nil
    end

    it "lists the session's panes with a time limit, and can't tell when tmux does not answer in time" do
      tmux.server_pid = nil
      tmux.session_server_pid = "100"
      allow(tmux).to receive(:pane_details).with("app", window: nil, timeout: described_class::TMUX_READ_TIMEOUT).and_raise(Timeout::Error)

      expect(panes.review_pane_state("app", "%9", "100")).to be_nil
    end
  end

  describe "#unbind" do
    it "removes only the named pane's binding to the run with a pane" do
      bindings.bind("%6", "kind" => "run", "id" => "wr_1", "role" => "reviewer", "round" => 1)
      bindings.bind("%7", "kind" => "run", "id" => "wr_1", "role" => "reviewer", "round" => 2)

      panes.unbind("wr_1", role: "reviewer", pane: "%6")

      expect(bindings.binding_for("%6")).to be_nil
      expect(bindings.binding_for("%7")).to include("round" => 2)
    end
  end
end
