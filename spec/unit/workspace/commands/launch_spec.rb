require "tmpdir"

RSpec.describe Workspace::Commands::Launch do
  let(:tmpdir) { Dir.mktmpdir }
  let(:config) { Workspace::Config.new(workspace_dir: tmpdir) }
  let(:state_file) { File.join(tmpdir, "state.json") }
  let(:event_log_file) { File.join(tmpdir, "events.jsonl") }
  let(:state) do
    allow(config).to receive(:state_file).and_return(state_file)
    allow(config).to receive(:event_log_file).and_return(event_log_file)
    event_log = Workspace::EventLog.new(config: config)
    Workspace::State.new(config: config, event_log: event_log)
  end
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }

  before do
    allow(Process).to receive(:spawn).and_return(999)
    allow(Process).to receive(:detach)
  end

  let(:iterm) { double("iterm") }
  let(:window_manager) { double("window_manager") }
  let(:tmux) { double("tmux") }
  let(:project_config) { double("project_config") }
  let(:window_layout) { double("window_layout") }
  let(:pipeline_config) { double("pipeline_config", stages_for: nil, literal_sentinel_warnings: []) }

  let(:agent_ensurer) do
    Class.new do
      attr_reader :calls, :replace_stale
      attr_accessor :result

      def initialize
        @calls = []
        @replace_stale = []
        @result = Workspace::Commands::EnsureAgent::Result.new(:started)
      end

      def call(name:, wc_socket: nil, replace_stale: false)
        @calls << name
        @replace_stale << replace_stale
        @result
      end
    end.new
  end

  subject(:command) do
    described_class.new(
      state: state,
      iterm: iterm,
      window_manager: window_manager,
      tmux: tmux,
      project_config: project_config,
      window_layout: window_layout,
      config: config,
      pipeline_config: pipeline_config,
      agent_ensurer: agent_ensurer,
      sleeper: ->(_seconds) {},
      output: output,
      error_output: error_output
    )
  end

  describe "#call" do
    it "raises Workspace::Error when a config is missing" do
      allow(project_config).to receive(:exists?).with("missing-project").and_return(false)
      allow(project_config).to receive(:config_path_for).with("missing-project").and_return("/path/to/missing-project.yml")

      expect { command.call(["missing-project"]) }.to raise_error(
        Workspace::Error, /No tmuxinator config found for.*expected.*missing-project\.yml/m
      )
    end

    context "when existing sessions are found" do
      before do
        allow(project_config).to receive(:exists?).and_return(true)
        allow(tmux).to receive(:start_server)
        allow(tmux).to receive(:command_for).with("proj1", reattach: false).and_return("tmuxinator start proj1 --attach")
        allow(tmux).to receive(:session_name_for).with("proj1").and_return("proj1")
        allow(tmux).to receive(:sessions).and_return(["proj1"])
        allow(tmux).to receive(:rename_window)

        # State has existing session
        state["proj1"] = {"unique_id" => "uid-1"}
        state.save

        allow(iterm).to receive(:session_map).and_return({"uid-1" => "100"})
        allow(iterm).to receive(:find_existing_sessions).and_return({"proj1" => "uid-1"})
        allow(window_manager).to receive(:focus_by_id).and_return(true)
        allow(iterm).to receive(:find_launcher_window_id).and_return(nil)
        allow(window_manager).to receive(:iterm_windows).and_return({200 => "workspace-proj1"})
        allow(window_layout).to receive(:arrange)
      end

      it "focuses the existing window instead of typing into the pane" do
        command.call(["proj1"])

        expect(window_manager).to have_received(:focus_by_id).with("100")
        expect(output.string).to include("Focusing proj1 (window already open)")
        expect(output.string).not_to include("Creating")
      end

      it "reports the focused project additively and exits 0" do
        result = command.call(["proj1"])

        expect(result).to include(exit_code: 0, prompt_failures: {}, reused: [], focused: ["proj1"])
      end

      it "types the attach command with --reattach instead of focusing" do
        attach = "tmux -CC attach -t proj1 || tmux has-session -t proj1 2>/dev/null || tmuxinator start proj1 --attach"
        allow(tmux).to receive(:command_for).with("proj1", reattach: true).and_return(attach)
        allow(iterm).to receive(:relaunch_in_session).and_return("ok")

        command.call(["proj1"], reattach: true)

        expect(iterm).to have_received(:relaunch_in_session).with("uid-1", attach)
        expect(window_manager).not_to have_received(:focus_by_id)
        expect(output.string).to include("Reusing existing pane for proj1")
      end

      it "drops a saved window id whose window can't be found, keeping the rest of the entry" do
        state["proj1"] = {"unique_id" => "uid-1", "iterm_window_id" => 7}
        state.save
        allow(window_manager).to receive(:iterm_windows).and_return({})

        command.call(["proj1"])

        expect(error_output.string).to include("Could not find windows for: proj1")
        state.load
        expect(state["proj1"]).to eq("unique_id" => "uid-1")
      end

      it "suppresses progress output when quiet: true" do
        command.call(["proj1"], quiet: true)

        expect(output.string).to eq("")
      end

      it "ensures a session monitor daemon for the project, replacing a stale one" do
        command.call(["proj1"])

        expect(agent_ensurer.calls).to eq(["proj1"])
        expect(agent_ensurer.replace_stale).to eq([true])
      end

      it "says when it restarted a stale daemon" do
        agent_ensurer.result = Workspace::Commands::EnsureAgent::Result.new(:replaced, "0.229.0 -> 0.255.0", "0.229.0", "0.255.0")

        command.call(["proj1"])

        expect(output.string).to include("Restarted the agent daemon for proj1 (0.229.0 -> 0.255.0)\n")
        expect(error_output.string).not_to include("Could not start session monitor")
      end

      it "says when it left a stale daemon that is busy" do
        agent_ensurer.result = Workspace::Commands::EnsureAgent::Result.new(:running, "left running: busy (typing)", "0.229.0", nil, "it is busy (typing)")

        command.call(["proj1"])

        expect(output.string).to include("Left the agent daemon for proj1 on 0.229.0: it is busy (typing)\n")
      end

      it "builds a real EnsureAgent when none is given, and calls it for the project" do
        allow(config).to receive(:agent_running?).with("proj1").and_return(true)
        default_command = described_class.new(
          state: state, iterm: iterm, window_manager: window_manager, tmux: tmux,
          project_config: project_config, window_layout: window_layout, config: config,
          pipeline_config: pipeline_config, sleeper: ->(_seconds) {}, output: output, error_output: error_output
        )

        default_command.call(["proj1"])

        expect(config).to have_received(:agent_running?).with("proj1")
        expect(Process).not_to have_received(:spawn)
        expect(error_output.string).not_to include("Could not start session monitor")
      end

      it "warns and continues when the daemon can't be started" do
        agent_ensurer.result = Workspace::Commands::EnsureAgent::Result.new(:failed, "No such file or directory - workspace")

        command.call(["proj1"])

        expect(error_output.string).to include("Warning: Could not start session monitor for proj1: No such file or directory - workspace")
        expect(output.string).to include("Done!")
      end

      it "adds no warning of its own when the ensurer already reported an invalid pipeline config" do
        agent_ensurer.result = Workspace::Commands::EnsureAgent::Result.new(:invalid_config)

        command.call(["proj1"])

        expect(error_output.string).not_to include("Could not start session monitor")
      end
    end

    context "when no existing sessions are found" do
      before do
        allow(project_config).to receive(:exists?).and_return(true)
        allow(tmux).to receive(:start_server)
        allow(tmux).to receive(:command_for).with("proj1", reattach: false).and_return("tmuxinator start proj1 --attach")
        allow(tmux).to receive(:session_name_for).with("proj1").and_return("proj1")
        # No session running yet when the pane is created; it appears once
        # tmuxinator starts it, which is what wait_for_tmux_sessions polls for.
        allow(tmux).to receive(:sessions).and_return([], ["proj1"])
        allow(tmux).to receive(:rename_window)
        allow(tmux).to receive(:reattach_or_start) { |session, start| "tmux -CC attach -t #{session} || tmux has-session -t #{session} 2>/dev/null || #{start}" }

        allow(iterm).to receive(:session_map).and_return({"new-uid" => "300"})
        allow(iterm).to receive(:find_existing_sessions).and_return({})
        allow(iterm).to receive(:find_launcher_window_id).and_return(nil)
        allow(iterm).to receive(:create_launcher_panes).and_return({"proj1" => "new-uid"})
        allow(window_manager).to receive(:iterm_windows).and_return({300 => "workspace-proj1"})
        allow(window_layout).to receive(:arrange)
      end

      it "creates new panes" do
        command.call(["proj1"])

        expect(iterm).to have_received(:create_launcher_panes).with(["proj1"], {"proj1" => "tmuxinator start proj1 --attach"}, launcher_wid: nil)
        expect(output.string).to include("Creating 1 new launcher pane(s)")
      end

      it "saves state with the new UID" do
        command.call(["proj1"])

        state.load
        expect(state["proj1"]["unique_id"]).to eq("new-uid")
      end

      it "attaches instead of restarting tmuxinator when the session is already running" do
        allow(tmux).to receive(:sessions).and_return(["proj1"])

        result = command.call(["proj1"])

        expect(iterm).to have_received(:create_launcher_panes).with(["proj1"], {"proj1" => "tmux -CC attach -t proj1 || tmux has-session -t proj1 2>/dev/null || tmuxinator start proj1 --attach"}, launcher_wid: nil)
        expect(output.string).to include("Session proj1 is already running for proj1; reusing it.")
        expect(result[:reused]).to eq(["proj1"])
      end

      it "retries a pane the batch did not return and registers it" do
        allow(iterm).to receive(:create_launcher_panes).and_return({}, {"proj1" => "new-uid"})

        command.call(["proj1"])

        expect(iterm).to have_received(:create_launcher_panes).twice
        state.load
        expect(state["proj1"]["unique_id"]).to eq("new-uid")
        expect(error_output.string).not_to include("launcher_pane_missing")
      end

      it "retries a pane whose session iTerm does not list" do
        allow(iterm).to receive(:create_launcher_panes).and_return({"proj1" => "ghost"}, {"proj1" => "new-uid"})

        command.call(["proj1"])

        state.load
        expect(state["proj1"]["unique_id"]).to eq("new-uid")
      end

      it "keeps the panes when iTerm cannot list its sessions" do
        allow(iterm).to receive(:session_map).and_invoke(-> { {} }, -> { raise Workspace::Error, "no iTerm" })

        command.call(["proj1"])

        state.load
        expect(state["proj1"]["unique_id"]).to eq("new-uid")
      end

      it "warns with launcher_pane_missing when the retry fails too" do
        allow(iterm).to receive(:create_launcher_panes).and_return({})

        command.call(["proj1"])

        expect(iterm).to have_received(:create_launcher_panes).twice
        expect(error_output.string).to include("launcher_pane_missing: Failed to create panes for: proj1")
      end

      it "reports no reused sessions when the pane is freshly started" do
        result = command.call(["proj1"])
        expect(result[:reused]).to eq([])
      end

      it "replaces headless state with iTerm state when the project switches modes" do
        state["proj1"] = {"headless" => true}
        state.save
        allow(tmux).to receive(:sessions).and_return(["proj1"])

        command.call(["proj1"])

        state.load
        expect(state["proj1"]).to eq("unique_id" => "new-uid", "iterm_window_id" => 300)
      end
    end

    context "when an existing session disappears during relaunch" do
      before do
        allow(project_config).to receive(:exists?).and_return(true)
        allow(tmux).to receive(:start_server)
        allow(tmux).to receive(:command_for).and_return("tmuxinator start proj1 --attach")
        allow(tmux).to receive(:session_name_for).with("proj1").and_return("proj1")
        allow(tmux).to receive(:sessions).and_return([], ["proj1"])
        allow(tmux).to receive(:rename_window)

        state["proj1"] = {"unique_id" => "old-uid"}
        state.save

        allow(iterm).to receive(:session_map).and_return({"old-uid" => "100", "new-uid" => "400"})
        allow(iterm).to receive(:find_existing_sessions).and_return({"proj1" => "old-uid"})
        allow(window_manager).to receive(:focus_by_id).and_return(false)
        allow(iterm).to receive(:find_launcher_window_id).and_return(nil)
        allow(iterm).to receive(:create_launcher_panes).and_return({"proj1" => "new-uid"})
        allow(window_manager).to receive(:iterm_windows).and_return({400 => "workspace-proj1"})
        allow(window_layout).to receive(:arrange)
      end

      it "falls through to creating a new pane when the window cannot be focused" do
        command.call(["proj1"])

        expect(iterm).to have_received(:create_launcher_panes)
        expect(error_output.string).to include("disappeared")
      end

      it "replaces the stale state entry with the new pane's" do
        command.call(["proj1"])

        state.load
        expect(state["proj1"]).to eq("unique_id" => "new-uid", "iterm_window_id" => 400)
      end

      it "still types the attach command with --reattach and keeps its own fallback" do
        allow(tmux).to receive(:command_for).with("proj1", reattach: true).and_return("tmux -CC attach -t proj1")
        allow(iterm).to receive(:relaunch_in_session).and_return("not_found")

        command.call(["proj1"], reattach: true)

        expect(iterm).to have_received(:relaunch_in_session).with("old-uid", "tmux -CC attach -t proj1")
        expect(iterm).to have_received(:create_launcher_panes)
        expect(error_output.string).to include("Session for proj1 disappeared")
      end
    end

    context "with a mix of running and new projects" do
      before do
        allow(project_config).to receive(:exists?).and_return(true)
        allow(tmux).to receive(:start_server)
        allow(tmux).to receive(:command_for).with("proj2", reattach: false).and_return("tmuxinator start proj2 --attach")
        allow(tmux).to receive(:session_name_for).with("proj1").and_return("proj1")
        allow(tmux).to receive(:session_name_for).with("proj2").and_return("proj2")
        allow(tmux).to receive(:sessions).and_return([], %w[proj1 proj2])
        allow(tmux).to receive(:rename_window)

        state["proj1"] = {"unique_id" => "uid-1"}
        state.save

        allow(iterm).to receive(:session_map).and_return({"uid-1" => "100", "new-uid" => "300"})
        allow(iterm).to receive(:find_existing_sessions).and_return({"proj1" => "uid-1"})
        allow(window_manager).to receive(:focus_by_id).and_return(true)
        allow(iterm).to receive(:find_launcher_window_id).and_return(nil)
        allow(iterm).to receive(:create_launcher_panes).and_return({"proj2" => "new-uid"})
        allow(window_manager).to receive(:iterm_windows).and_return({100 => "workspace-proj1", 300 => "workspace-proj2"})
        allow(window_layout).to receive(:arrange)
      end

      it "focuses the running project and creates a pane for the other" do
        result = command.call(%w[proj1 proj2])

        expect(window_manager).to have_received(:focus_by_id).with("100")
        expect(iterm).to have_received(:create_launcher_panes).with(["proj2"], {"proj2" => "tmuxinator start proj2 --attach"}, launcher_wid: nil)
        expect(output.string).to include("Focusing proj1 (window already open)")
        expect(output.string).to include("Creating 1 new launcher pane(s)")
        expect(result).to include(focused: ["proj1"])
      end
    end
    context "with prompts" do
      let(:agent_readiness) { instance_double(Workspace::AgentReadiness, deadline_in: 60.0) }
      let(:ready) { Workspace::AgentReadiness::Result.new(ready: true, pane: "0.1", label: "Claude Code") }

      subject(:command) do
        described_class.new(
          state: state, iterm: iterm, window_manager: window_manager, tmux: tmux,
          project_config: project_config, window_layout: window_layout, config: config,
          pipeline_config: pipeline_config, agent_readiness: agent_readiness, prompt_timeout: 60, sleeper: ->(_seconds) {},
          output: output, error_output: error_output
        )
      end

      def delivery(status)
        Workspace::Tmux::Delivery.new(status: status, message: "tmux says #{status}")
      end

      before do
        allow(project_config).to receive(:exists?).and_return(true)
        allow(tmux).to receive(:start_server)
        allow(tmux).to receive(:command_for).and_return("tmuxinator start --attach")
        allow(tmux).to receive(:session_name_for) { |name| "tmux-#{name}" }
        allow(tmux).to receive(:sessions).and_return(["tmux-proj1", "tmux-proj2"])
        allow(tmux).to receive(:rename_window)
        allow(iterm).to receive(:session_map).and_return({"uid-1" => "10", "uid-2" => "20"})
        allow(iterm).to receive(:find_existing_sessions).and_return({"proj1" => "uid-1", "proj2" => "uid-2"})
        allow(window_manager).to receive(:focus_by_id).and_return(true)
        allow(window_manager).to receive(:iterm_windows).and_return({1 => "workspace-tmux-proj1", 2 => "workspace-tmux-proj2"})
        allow(window_layout).to receive(:arrange)
        allow(config).to receive(:agent_running?).and_return(true)
        allow(agent_readiness).to receive(:wait).and_return(ready)
        allow(tmux).to receive(:deliver).and_return(delivery(:submitted))
        allow(tmux).to receive(:shows_text?).and_return(false)
      end

      it "waits for each agent, sends its prompt to the agent's pane, and exits 0" do
        result = command.call(["proj1", "proj2"], prompts: {"proj1" => "fix it", "proj2" => "test it"})

        expect(agent_readiness).to have_received(:deadline_in).with(60).once
        expect(agent_readiness).to have_received(:wait).with("tmux-proj1", deadline: 60.0)
        expect(agent_readiness).to have_received(:wait).with("tmux-proj2", deadline: 60.0)
        expect(tmux).to have_received(:deliver).with("tmux-proj1", "0.1", "fix it")
        expect(tmux).to have_received(:deliver).with("tmux-proj2", "0.1", "test it")
        expect(result).to include(exit_code: 0, prompt_failures: {}, reused: [], focused: %w[proj1 proj2])
        expect(output.string).to include("Focusing proj1 (window already open)")
        expect(output.string).to include("Sending prompt to proj1 (Claude Code, pane 0.1)")
        expect(error_output.string).to be_empty
      end

      it "sends nothing and exits 1 when the agent is never ready" do
        allow(agent_readiness).to receive(:wait).with("tmux-proj1", deadline: 60.0)
          .and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "no coding agent is running in tmux session 'tmux-proj1' yet"))

        result = command.call(["proj1", "proj2"], prompts: {"proj1" => "fix it", "proj2" => "test it"})

        expect(tmux).not_to have_received(:deliver).with("tmux-proj1", anything, anything)
        expect(tmux).to have_received(:deliver).with("tmux-proj2", "0.1", "test it")
        expect(result[:exit_code]).to eq(1)
        expect(result[:prompt_failures].keys).to eq(["proj1"])
        expect(error_output.string).to include("Error: prompt not sent to proj1: no coding agent is running in tmux session 'tmux-proj1' yet (waited up to 60s)")
        expect(error_output.string).to include("Error: the prompt was not sent to: proj1")
      end

      it "does not say Done! when the prompt was not sent" do
        allow(agent_readiness).to receive(:wait).and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "no agent"))

        command.call(["proj1"], prompts: {"proj1" => "fix it"})

        expect(output.string).not_to include("Done!")
        expect(output.string).to include("Launched 1 project(s), but the prompt was not sent.")
      end

      it "tries again when the prompt never shows up in the pane, up to three times" do
        allow(tmux).to receive(:deliver).and_return(delivery(:not_landed), delivery(:submitted))

        result = command.call(["proj1"], prompts: {"proj1" => "fix it"})

        expect(tmux).to have_received(:deliver).twice
        expect(agent_readiness).to have_received(:wait).twice
        expect(result[:exit_code]).to eq(0)
        expect(error_output.string).to include("did not arrive (tmux says not_landed); trying again")
      end

      it "presses Enter instead of pasting again when the first paste shows up late" do
        allow(tmux).to receive(:deliver).and_return(delivery(:not_landed), delivery(:submitted))
        allow(tmux).to receive(:shows_text?).with("tmux-proj1", "0.1", "fix it").and_return(true)

        result = command.call(["proj1"], prompts: {"proj1" => "fix it"})

        expect(tmux).to have_received(:deliver).with("tmux-proj1", "0.1", "fix it").once
        expect(tmux).to have_received(:deliver).with("tmux-proj1", "0.1", "")
        expect(result[:exit_code]).to eq(0)
        expect(output.string).to include("The prompt to proj1 arrived late; submitting it")
      end

      it "gives up after three attempts that never show up" do
        allow(tmux).to receive(:deliver).and_return(delivery(:failed))

        result = command.call(["proj1"], prompts: {"proj1" => "fix it"})

        expect(tmux).to have_received(:deliver).exactly(3).times
        expect(result[:prompt_failures]).to eq("proj1" => "tmux says failed")
      end

      it "does not send again, and exits 1, when the prompt landed but may not have been submitted" do
        allow(tmux).to receive(:deliver).and_return(delivery(:unsubmitted))

        result = command.call(["proj1"], prompts: {"proj1" => "fix it"})

        expect(tmux).to have_received(:deliver).once
        expect(result[:exit_code]).to eq(1)
        expect(error_output.string).to include("Error: prompt not sent to proj1: tmux says unsubmitted")
      end

      it "does not wait for agents when there are no prompts" do
        expect(command.call(["proj1"])).to include(exit_code: 0, prompt_failures: {}, reused: [])
        expect(agent_readiness).not_to have_received(:wait)
      end

      context "with a prompt that is only automatic packs (optional:)" do
        let(:ticks) { [0] }
        subject(:command) do
          described_class.new(
            state: state, iterm: iterm, window_manager: window_manager, tmux: tmux,
            project_config: project_config, window_layout: window_layout, config: config,
            pipeline_config: pipeline_config, agent_readiness: agent_readiness, prompt_timeout: 60,
            sleeper: ->(seconds) { ticks[0] += seconds }, clock: -> { ticks[0] }, output: output, error_output: error_output
          )
        end
        let(:optional) { {"proj1" => ["notes"]} }

        before { allow(agent_readiness).to receive(:agent_running?).and_return(true) }

        it "sends it like any prompt when the agent is ready" do
          result = command.call(["proj1"], prompts: {"proj1" => "notes text"}, optional: optional, report_panes: true)

          expect(tmux).to have_received(:deliver).with("tmux-proj1", "0.1", "notes text")
          expect(result).to include(exit_code: 0, prompt_failures: {}, skipped_prompts: {})
        end

        it "skips it without waiting for readiness when no agent pane appears, and still exits 0" do
          allow(agent_readiness).to receive(:agent_running?).and_return(false)

          result = command.call(["proj1"], prompts: {"proj1" => "notes text"}, optional: optional, report_panes: true)

          expect(agent_readiness).not_to have_received(:wait)
          expect(tmux).not_to have_received(:deliver)
          expect(ticks[0]).to be <= 1 + described_class::OPTIONAL_AGENT_WAIT
          expect(result).to include(exit_code: 0, prompt_failures: {}, delivered_panes: {})
          expect(result[:skipped_prompts]).to eq("proj1" => "the notes pack was not sent to proj1: no coding agent is running in tmux session 'tmux-proj1'")
          expect(error_output.string).to include("Warning: the notes pack was not sent to proj1: no coding agent is running")
          expect(error_output.string).not_to include("Error:")
        end

        it "skips it, still exiting 0, when the agent never becomes ready" do
          allow(agent_readiness).to receive(:wait)
            .and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "Claude Code (pane 0.1) is still starting up"))

          result = command.call(["proj1"], prompts: {"proj1" => "notes text"}, optional: optional, report_panes: true)

          expect(result[:exit_code]).to eq(0)
          expect(result[:prompt_failures]).to eq({})
          expect(result[:skipped_prompts]["proj1"]).to include("the notes pack was not sent to proj1: Claude Code (pane 0.1) is still starting up")
        end

        it "still fails a project whose prompt is not optional" do
          allow(agent_readiness).to receive(:agent_running?).and_return(false)
          allow(agent_readiness).to receive(:wait)
            .and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "no coding agent yet"))

          result = command.call(["proj1", "proj2"], prompts: {"proj1" => "notes text", "proj2" => "fix it"}, optional: optional, report_panes: true)

          expect(result[:exit_code]).to eq(1)
          expect(result[:prompt_failures].keys).to eq(["proj2"])
          expect(result[:skipped_prompts].keys).to eq(["proj1"])
        end
      end

      context "with pane bindings" do
        let(:bindings_store) { Workspace::PaneBindings.new(path: File.join(tmpdir, "bindings.json")) }
        let(:locator) { instance_double(Workspace::PaneLocator) }
        let(:binder) { Workspace::Commands::Binding.new(bindings: bindings_store, locator: locator, tmux: tmux, output: output) }
        let(:play_fields) { {"kind" => "play", "id" => "play/kickoff", "instructions" => "/lib/play/kickoff.md"} }

        subject(:command) do
          described_class.new(
            state: state, iterm: iterm, window_manager: window_manager, tmux: tmux,
            project_config: project_config, window_layout: window_layout, config: config,
            pipeline_config: pipeline_config, agent_readiness: agent_readiness, prompt_timeout: 60,
            binder: binder, output: output, error_output: error_output
          )
        end

        before do
          allow(agent_readiness).to receive(:wait).with("tmux-proj1", deadline: 60.0)
            .and_return(Workspace::AgentReadiness::Result.new(ready: true, pane: "0.1", pane_id: "%5", label: "Claude Code"))
          allow(agent_readiness).to receive(:wait).with("tmux-proj2", deadline: 60.0)
            .and_return(Workspace::AgentReadiness::Result.new(ready: true, pane: "0.1", pane_id: "%8", label: "Claude Code"))
          allow(locator).to receive(:locate).with("proj1", "%5").and_return({id: "%5", window: 0, index: 1, session: "tmux-proj1"})
          allow(locator).to receive(:locate).with("proj2", "%8").and_return({id: "%8", window: 0, index: 1, session: "tmux-proj2"})
          allow(tmux).to receive(:pane_slot) { |id| (id == "%5") ? "tmux-proj1:0.1" : "tmux-proj2:0.1" }
        end

        it "binds the pane each prompt was delivered to and reports it" do
          result = command.call(["proj1", "proj2"], prompts: {"proj1" => "fix it", "proj2" => "test it"},
            bindings: {"proj1" => play_fields, "proj2" => play_fields})

          expect(result[:bound_panes]).to eq("proj1" => "%5", "proj2" => "%8")
          expect(bindings_store.binding_for("%5")).to include("kind" => "play", "id" => "play/kickoff",
            "instructions" => "/lib/play/kickoff.md", "workspace" => "proj1", "session" => "tmux-proj1", "pane_slot" => "tmux-proj1:0.1")
          expect(output.string).to include("Bound pane %5 to play play/kickoff.")
          expect(error_output.string).to be_empty
        end

        it "reports the pane each prompt went to, bound or not, only when asked to" do
          result = command.call(["proj1", "proj2"], prompts: {"proj1" => "fix it", "proj2" => "test it"}, report_panes: true)

          expect(result[:delivered_panes]).to eq("proj1" => "%5", "proj2" => "%8")
          expect(command.call(["proj1"], prompts: {"proj1" => "fix it"})).not_to have_key(:delivered_panes)
        end

        it "leaves out the pane of a prompt that was not sent" do
          allow(agent_readiness).to receive(:wait).with("tmux-proj1", deadline: 60.0)
            .and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "no coding agent yet"))

          result = command.call(["proj1", "proj2"], prompts: {"proj1" => "fix it", "proj2" => "test it"}, report_panes: true)

          expect(result[:delivered_panes]).to eq("proj2" => "%8")
        end

        it "binds no pane for a project whose prompt was not sent" do
          allow(agent_readiness).to receive(:wait).with("tmux-proj1", deadline: 60.0)
            .and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "no coding agent yet"))

          result = command.call(["proj1", "proj2"], prompts: {"proj1" => "fix it", "proj2" => "test it"},
            bindings: {"proj1" => play_fields, "proj2" => play_fields})

          expect(result[:bound_panes]).to eq("proj2" => "%8")
          expect(bindings_store.binding_for("%5")).to be_nil
        end

        it "binds the pane after a late paste is submitted" do
          allow(tmux).to receive(:deliver).and_return(delivery(:not_landed), delivery(:submitted))
          allow(tmux).to receive(:shows_text?).with("tmux-proj1", "0.1", "fix it").and_return(true)

          result = command.call(["proj1"], prompts: {"proj1" => "fix it"}, bindings: {"proj1" => play_fields})

          expect(result[:bound_panes]).to eq("proj1" => "%5")
        end

        context "with packs and no play" do
          let(:pack_fields) { {"kind" => "play", "id" => "play/notes", "packs" => %w[notes], "keep_existing" => true} }

          before do
            allow(tmux).to receive(:session_name_for_pane).with("%5").and_return("tmux-proj1")
          end

          it "binds the pane to the packs, without storing keep_existing" do
            result = command.call(["proj1"], prompts: {"proj1" => "## notes"}, bindings: {"proj1" => pack_fields})

            expect(result[:bound_panes]).to eq("proj1" => "%5")
            stored = bindings_store.binding_for("%5")
            expect(stored).to include("kind" => "play", "id" => "play/notes", "packs" => %w[notes])
            expect(stored).not_to have_key("keep_existing")
            expect(stored).not_to have_key("instructions")
          end

          it "leaves a pane that already has a live binding as it is" do
            binder.bind(workspace: "proj1", pane: "%5", kind: "run", id: "wr_1")

            result = command.call(["proj1"], prompts: {"proj1" => "## notes"}, bindings: {"proj1" => pack_fields}, report_panes: true)

            expect(result[:bound_panes]).to eq({})
            expect(result[:delivered_panes]).to eq("proj1" => "%5")
            expect(bindings_store.binding_for("%5")).to include("kind" => "run", "id" => "wr_1")
            expect(error_output.string).to be_empty
          end

          it "replaces a binding that is stale" do
            binder.bind(workspace: "proj1", pane: "%5", kind: "run", id: "wr_1")
            allow(tmux).to receive(:session_name_for_pane).with("%5").and_return("another-session")

            command.call(["proj1"], prompts: {"proj1" => "## notes"}, bindings: {"proj1" => pack_fields})

            expect(bindings_store.binding_for("%5")).to include("kind" => "play", "id" => "play/notes")
          end

          it "still replaces a live binding when the fields carry a play" do
            binder.bind(workspace: "proj1", pane: "%5", kind: "run", id: "wr_1")

            command.call(["proj1"], prompts: {"proj1" => "fix it"}, bindings: {"proj1" => play_fields.merge("packs" => %w[notes])})

            expect(bindings_store.binding_for("%5")).to include("id" => "play/kickoff", "packs" => %w[notes])
          end
        end

        it "binds only the projects it was given fields for" do
          result = command.call(["proj1", "proj2"], prompts: {"proj1" => "fix it", "proj2" => "test it"}, bindings: {"proj2" => play_fields})

          expect(result[:bound_panes]).to eq("proj2" => "%8")
          expect(locator).not_to have_received(:locate).with("proj1", anything)
        end

        it "binds the agent's pane by its id, not the window.pane it was pasted into" do
          command.call(["proj1"], prompts: {"proj1" => "fix it"}, bindings: {"proj1" => play_fields})

          expect(locator).to have_received(:locate).with("proj1", "%5")
          expect(locator).not_to have_received(:locate).with("proj1", "0.1")
        end

        it "warns, and still exits 0, when the pane can not be bound" do
          allow(locator).to receive(:locate).with("proj1", "%5")
            .and_raise(Workspace::Error.new("No pane %5 in tmux session tmux-proj1", code: "no_such_pane"))

          result = command.call(["proj1"], prompts: {"proj1" => "fix it"}, bindings: {"proj1" => play_fields})

          expect(result).to include(exit_code: 0, prompt_failures: {}, bound_panes: {})
          expect(error_output.string).to include("Warning: the play sent to proj1 was not bound to its pane: No pane %5 in tmux session tmux-proj1")
        end

        it "warns when the bindings file can not be written" do
          allow(bindings_store).to receive(:bind).and_raise(Errno::EACCES, "bindings.json")

          result = command.call(["proj1"], prompts: {"proj1" => "fix it"}, bindings: {"proj1" => play_fields})

          expect(result).to include(exit_code: 0, bound_panes: {})
          expect(error_output.string).to include("was not bound to its pane: Permission denied")
        end

        it "says nothing about binding when quiet" do
          command.call(["proj1"], prompts: {"proj1" => "fix it"}, bindings: {"proj1" => play_fields}, quiet: true)

          expect(output.string).not_to include("Bound pane")
          expect(bindings_store.binding_for("%5")).not_to be_nil
        end
      end

      it "leaves bindings alone when no binder was wired" do
        result = command.call(["proj1"], prompts: {"proj1" => "fix it"}, bindings: {"proj1" => {"kind" => "play", "id" => "play/x"}})

        expect(result).to include(exit_code: 0, bound_panes: {})
      end

      context "with configured agent names" do
        let(:plain_settings) { instance_double(Workspace::ProjectSettings, load_global: {}, load: {}) }
        let(:configured_settings) { instance_double(Workspace::ProjectSettings, load_global: {"agent" => {"commands" => {"claude" => "claude-dev"}}}, load: {}) }

        def launch_with(agent_commands)
          described_class.new(
            state: state, iterm: iterm, window_manager: window_manager, tmux: tmux,
            project_config: project_config, window_layout: window_layout, config: config,
            pipeline_config: pipeline_config, agent_readiness: agent_readiness, agent_commands: agent_commands,
            prompt_timeout: 60, sleeper: ->(_seconds) {}, output: output, error_output: error_output
          ).call(["proj1"], prompts: {"proj1" => "go"})
        end

        def commands_for(settings)
          Workspace::AgentCommands.new(config_resolver: Workspace::ConfigResolver.new(project_settings: settings))
        end

        it "passes the project's configured names to the readiness wait" do
          launch_with(commands_for(configured_settings))

          expect(agent_readiness).to have_received(:wait)
            .with("tmux-proj1", deadline: 60.0, detector: Workspace::AgentDetector.new(aliases: {"claude" => ["claude-dev"]}))
        end

        it "passes nothing extra when no names are configured or no AgentCommands is wired" do
          launch_with(commands_for(plain_settings))
          launch_with(nil)

          expect(agent_readiness).to have_received(:wait).with("tmux-proj1", deadline: 60.0).twice
        end
      end
    end
  end
end

RSpec.describe Workspace::Commands::Launch, "window position restore" do
  let(:tmpdir) { Dir.mktmpdir }
  let(:config) { Workspace::Config.new(workspace_dir: tmpdir) }
  let(:state) do
    allow(config).to receive(:state_file).and_return(File.join(tmpdir, "state.json"))
    allow(config).to receive(:event_log_file).and_return(File.join(tmpdir, "events.jsonl"))
    Workspace::State.new(config: config, event_log: Workspace::EventLog.new(config: config))
  end
  let(:error_output) { StringIO.new }
  let(:iterm) { double("iterm") }
  let(:window_manager) { double("window_manager", screens: screens, set_window_bounds: true) }
  let(:window_layout) { double("window_layout", arrange: nil) }
  let(:tmux) { double("tmux") }
  let(:project_config) { double("project_config", exists?: true) }
  let(:screens) { [{x: 0, y: 0, width: 1920, height: 1080}] }
  let(:positions) { Workspace::WindowPositions.new(dir: File.join(tmpdir, "positions")) }
  let(:enabled) { true }
  let(:saved) { {x: 100, y: 80, width: 800, height: 600} }
  let(:existing) { {} }

  subject(:command) do
    described_class.new(state: state, iterm: iterm, window_manager: window_manager, tmux: tmux, project_config: project_config,
      window_layout: window_layout, config: config,
      pipeline_config: double("pipeline_config", stages_for: nil, literal_sentinel_warnings: []),
      agent_ensurer: double("ensurer", call: Workspace::Commands::EnsureAgent::Result.new(:started)),
      window_positions: positions, restore_enabled: -> { enabled },
      sleeper: ->(_seconds) {}, output: StringIO.new, error_output: error_output)
  end

  before do
    allow(Process).to receive(:spawn).and_return(999)
    allow(Process).to receive(:detach)
    allow(tmux).to receive_messages(start_server: nil, rename_window: nil)
    allow(tmux).to receive(:command_for) { |name, **| "tmuxinator start #{name}" }
    allow(tmux).to receive(:session_name_for) { |name| name }
    allow(tmux).to receive(:sessions).and_return(%w[proj1 proj2])
    allow(tmux).to receive(:reattach_or_start) { |_session, start| start }
    allow(iterm).to receive(:session_map).and_return({"uid-1" => "1", "uid-2" => "2"})
    allow(iterm).to receive(:find_existing_sessions).and_return(existing)
    allow(iterm).to receive(:find_launcher_window_id).and_return(nil)
    allow(iterm).to receive(:create_launcher_panes).and_return({"proj1" => "uid-1", "proj2" => "uid-2"})
    allow(window_manager).to receive(:focus_by_id).and_return(true)
    allow(window_manager).to receive(:iterm_windows).and_return({301 => "workspace-proj1", 302 => "workspace-proj2"})
    positions.write("proj1", saved, screens.first)
  end

  def launch(projects = ["proj1"], **options)
    command.call(projects, **options)
  end

  it "moves a new window back to its saved bounds when its title bar is on a screen" do
    result = launch

    expect(window_manager).to have_received(:set_window_bounds).with("301", 100, 80, 800, 600)
    expect(window_layout).not_to have_received(:arrange)
    expect(result[:positions]).to eq("proj1" => "restored")
    expect(result[:warnings]).to eq([])
  end

  it "tiles the windows that have no saved position and restores the rest" do
    result = launch(%w[proj1 proj2])

    expect(window_manager).to have_received(:set_window_bounds).once
    expect(window_layout).to have_received(:arrange).with([{project: "proj2", window_id: "302"}], quiet: false)
    expect(result[:positions]).to eq("proj1" => "restored", "proj2" => "arranged")
  end

  it "tiles with a warning when the saved bounds are on no connected screen" do
    positions.write("proj1", {x: 5000, y: 80, width: 800, height: 600})

    result = launch

    expect(window_manager).not_to have_received(:set_window_bounds)
    expect(window_layout).to have_received(:arrange).with([{project: "proj1", window_id: "301"}], quiet: false)
    expect(result[:positions]).to eq("proj1" => "arranged")
    expect(error_output.string).to include("Warning: saved_window_offscreen: proj1")
    expect(result[:warnings].first).to start_with("saved_window_offscreen: proj1")
  end

  it "tiles with a warning when the screens cannot be read" do
    allow(window_manager).to receive(:screens).and_return([])

    launch

    expect(error_output.string).to include("saved_window_offscreen")
    expect(window_manager).not_to have_received(:set_window_bounds)
  end

  it "tiles with a warning and keeps the file when window.json is unreadable" do
    path = positions.path_for("proj1")
    File.write(path, "{nope")

    result = launch

    expect(error_output.string).to include("Warning: window_position_unreadable: proj1")
    expect(result[:positions]).to eq("proj1" => "arranged")
    expect(File.read(path)).to eq("{nope")
  end

  it "ignores saved positions with arrange: true" do
    result = launch(arrange: true)

    expect(window_manager).not_to have_received(:set_window_bounds)
    expect(window_layout).to have_received(:arrange)
    expect(result[:positions]).to eq("proj1" => "arranged")
  end

  context "when launch.restore_window_position is false" do
    let(:enabled) { false }

    it "tiles every window" do
      result = launch

      expect(window_manager).not_to have_received(:set_window_bounds)
      expect(result[:positions]).to eq("proj1" => "arranged")
    end
  end

  context "when the window is already open" do
    let(:existing) { {"proj1" => "uid-1"} }

    it "does not move it to the saved position, and leaves it where it is" do
      state["proj1"] = {"unique_id" => "uid-1"}
      state.save

      result = launch

      expect(window_manager).not_to have_received(:set_window_bounds)
      expect(window_layout).not_to have_received(:arrange)
      expect(result[:positions]).to eq("proj1" => "left_alone")
    end

    it "tiles it with arrange: true" do
      state["proj1"] = {"unique_id" => "uid-1"}
      state.save

      result = launch(arrange: true)

      expect(window_layout).to have_received(:arrange).with([{project: "proj1", window_id: "301"}], quiet: false)
      expect(result[:positions]).to eq("proj1" => "arranged")
    end
  end

  it "leaves an already-open window out of the tiling of a mixed launch" do
    state["proj1"] = {"unique_id" => "uid-1"}
    state.save
    allow(iterm).to receive(:find_existing_sessions).and_return({"proj1" => "uid-1"})

    result = launch(%w[proj1 proj2])

    expect(window_layout).to have_received(:arrange).with([{project: "proj2", window_id: "302"}], quiet: false)
    expect(result[:positions]).to eq("proj1" => "left_alone", "proj2" => "arranged")
  end

  it "tiles a window whose move failed" do
    allow(window_manager).to receive(:set_window_bounds).and_return(false)

    result = launch

    expect(window_layout).to have_received(:arrange)
    expect(result[:positions]).to eq("proj1" => "arranged")
  end
end

RSpec.describe Workspace::Commands::Launch, "agent pane refresh" do
  let(:tmpdir) { Dir.mktmpdir }
  let(:config) { Workspace::Config.new(workspace_dir: tmpdir) }
  let(:state) do
    allow(config).to receive(:state_file).and_return(File.join(tmpdir, "state.json"))
    allow(config).to receive(:event_log_file).and_return(File.join(tmpdir, "events.jsonl"))
    Workspace::State.new(config: config, event_log: Workspace::EventLog.new(config: config))
  end
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:iterm) { double("iterm") }
  let(:tmux) { double("tmux") }
  let(:path) { File.join(tmpdir, "workspace.proj1.yml") }
  let(:stale) { {path: path, running: "claude", wanted: "claude-dev", content: "new\n"} }
  let(:project_config) { double("project_config", exists?: true, stale_agent_pane: stale, agent_pane_text: "claude-dev") }
  let(:writer) { instance_double(Workspace::TmuxinatorConfigWriter, patch: "new\n") }
  let(:main_agent) { instance_double(Workspace::MainAgent, kind: "claude") }
  let(:file_backup) { instance_double(Workspace::FileBackup, backup: "#{path}.workspace-backup-1") }
  let(:running) { [] }
  let(:quiet) { false }

  subject(:command) do
    described_class.new(state: state, iterm: iterm, window_manager: double("wm", screens: [], iterm_windows: {}), tmux: tmux,
      project_config: project_config, window_layout: double("wl", arrange: nil), config: config,
      pipeline_config: double("pipeline_config", stages_for: nil, literal_sentinel_warnings: []),
      agent_ensurer: double("ensurer", call: Workspace::Commands::EnsureAgent::Result.new(:started)),
      main_agent: main_agent, file_backup: file_backup, writer: writer, event_log: event_log,
      sleeper: ->(_seconds) {}, output: output, error_output: error_output)
  end
  let(:event_log) { instance_double(Workspace::EventLog, record: true) }

  before do
    allow(Process).to receive(:spawn).and_return(999)
    allow(Process).to receive(:detach)
    allow(tmux).to receive_messages(start_server: nil, rename_window: nil)
    allow(tmux).to receive(:command_for) { |name, **| "tmuxinator start #{name}" }
    allow(tmux).to receive(:session_name_for) { |name| name }
    allow(tmux).to receive(:reattach_or_start) { |_session, start| start }
    allow(tmux).to receive(:sessions) { running + ["proj1"] }
    allow(iterm).to receive_messages(session_map: {}, find_existing_sessions: {}, find_launcher_window_id: nil)
    allow(iterm).to receive(:create_launcher_panes).and_return({"proj1" => "uid-1"})
  end

  def launch
    command.call(["proj1"], quiet: quiet)
  end

  it "rewrites the config before starting a session that is not running" do
    allow(tmux).to receive(:sessions).and_return([], [], ["proj1"])

    launch

    expect(file_backup).to have_received(:backup).with(path, quiet: true)
    expect(writer).to have_received(:patch).with("proj1", inputs: respond_to(:call))
    expect(output.string).to include("proj1: agent pane now runs claude-dev (backup: #{path}.workspace-backup-1)")
  end

  it "leaves the config alone when the session is running" do
    allow(tmux).to receive(:sessions).and_return(["proj1"])

    launch

    expect(writer).not_to have_received(:patch)
    expect(file_backup).not_to have_received(:backup)
  end

  it "warns and goes on when the config can't be written" do
    allow(tmux).to receive(:sessions).and_return([], [], ["proj1"])
    allow(writer).to receive(:patch).and_raise(Errno::EACCES)

    expect(launch[:exit_code]).to eq(0)
    expect(error_output.string).to include("Warning: proj1: agent pane not brought up to date")
    expect(event_log).not_to have_received(:record)
  end

  it "rewrites the config before a headless start" do
    allow(tmux).to receive(:sessions).and_return([], [], ["proj1"])
    allow(tmux).to receive(:custom_socket_option).and_return(nil)
    allow(tmux).to receive(:start_headless) { expect(writer).to have_received(:patch).with("proj1", inputs: respond_to(:call)) }

    command.call(["proj1"], headless: true)

    expect(tmux).to have_received(:start_headless).with("proj1")
  end

  context "with a real project config and a stale fallback half" do
    let(:agent_commands) do
      settings = Struct.new(:x) {
        def load_global = {"agent" => {"commands" => {"claude" => "claude-dev"}}}

        def load(_name) = {}
      }.new
      Workspace::AgentCommands.new(config_resolver: Workspace::ConfigResolver.new(project_settings: settings))
    end
    let(:project_config) { Workspace::ProjectConfig.new(config: config, git: double("git"), output: StringIO.new, agent_commands: agent_commands) }
    let(:main_agent) { instance_double(Workspace::MainAgent, kind: "claude") }
    let(:writer) { Workspace::TmuxinatorConfigWriter.new(config: config) }

    before do
      allow(config).to receive_messages(tmuxinator_dir: tmpdir, render_state_dir: File.join(tmpdir, "render"))
      File.write(path, "name: proj1\nwindows:\n  - w:\n      panes:\n        - claude-dev --continue || claude --continue\n")
    end

    it "rewrites the fallback half and records the refresh" do
      allow(tmux).to receive(:sessions).and_return([], [], ["proj1"])

      launch

      expect(File.read(path)).to include("- CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev --continue || CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev --continue")
      expect(event_log).to have_received(:record).with(hash_including(type: "agent_pane_refreshed",
        data: hash_including("running" => "claude", "wanted" => "claude-dev")))
    end
  end

  context "with a render record" do
    let(:project_config) { Workspace::ProjectConfig.new(config: config, git: double("git"), output: StringIO.new, agent_commands: agent_commands) }
    let(:agent_commands) do
      settings = Struct.new(:x) {
        def load_global = {"agent" => {"commands" => {"claude" => "claude-dev"}}}

        def load(_name) = {}
      }.new
      Workspace::AgentCommands.new(config_resolver: Workspace::ConfigResolver.new(project_settings: settings))
    end
    let(:writer) { Workspace::TmuxinatorConfigWriter.new(config: config) }

    before do
      allow(config).to receive_messages(tmuxinator_dir: tmpdir, render_state_dir: File.join(tmpdir, "render"))
      allow(config).to receive(:config_path_for) { |name| File.join(tmpdir, "workspace.#{name}.yml") }
      text = "name: proj1\nwindows:\n  - w:\n      panes:\n        - claude --continue || claude\n"
      File.write(path, text)
      writer.write("proj1", text, kind: :project, template: "default", template_sha: "t", inputs: {workspace_name: "proj1", agent_kind: "claude", agent_command: "claude --continue || claude"})
    end

    it "keeps the config current and records the new kind and pane text" do
      allow(tmux).to receive(:sessions).and_return([], [], ["proj1"])

      launch

      expect(writer.current?("proj1")).to be(true)
      expect(writer.record("proj1").inputs).to include(agent_kind: "claude", agent_command: "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev --continue || CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev")
    end

    it "rewrites the text the writer reads, not the text read before it" do
      allow(tmux).to receive(:sessions).and_return([], [], ["proj1"])
      changed = "name: proj1\nwindows:\n  - w:\n      panes:\n        - echo hi\n        - claude --continue || claude\n"
      allow(file_backup).to receive(:backup) { File.write(path, changed) && nil }

      launch

      expect(File.read(path)).to eq(changed.sub("claude --continue || claude", "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev --continue || CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev"))
      expect(writer.current?("proj1")).to be(false) # the file was edited before the patch, so it stays modified
    end

    it "writes the config alone when it has no render record" do
      allow(tmux).to receive(:sessions).and_return([], [], ["proj1"])
      File.delete(writer.record_path("proj1"))

      launch

      expect(File.read(path)).to include("CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev --continue || CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev")
      expect(File.exist?(writer.record_path("proj1"))).to be(false)
    end
  end

  context "when quiet" do
    let(:quiet) { true }

    it "rewrites without printing" do
      allow(tmux).to receive(:sessions).and_return([], [], ["proj1"])

      launch

      expect(writer).to have_received(:patch)
      expect(output.string).to eq("")
    end

    it "still writes the agent_pane_refreshed event" do
      allow(tmux).to receive(:sessions).and_return([], [], ["proj1"])

      launch

      expect(event_log).to have_received(:record).with(type: "agent_pane_refreshed", project: "proj1",
        data: {"workspace" => "proj1", "path" => path, "running" => "claude", "wanted" => "claude-dev", "backup" => "#{path}.workspace-backup-1"})
    end
  end
end
