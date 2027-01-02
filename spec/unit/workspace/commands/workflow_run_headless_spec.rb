require "spec_helper"
require "stringio"

RSpec.describe Workspace::Commands::WorkflowRunHeadless do
  let(:workflow_command) { instance_double(Workspace::Commands::Workflow) }
  let(:panes) { instance_double(Workspace::WorkflowPanes) }
  let(:readiness) { instance_double(Workspace::AgentReadiness, deadline_in: 160.0) }
  let(:detector) { Workspace::AgentDetector.new }
  let(:agent_commands) { instance_double(Workspace::AgentCommands, detector: detector) }
  let(:sessions) { [] }
  let(:tmux) { FakeTmux.new(sessions: sessions) }
  let(:output) { StringIO.new }
  let(:times) { [100.0, 112.4] }
  let(:clock) { -> { times.shift || 0.0 } }
  let(:command) do
    described_class.new(workflow_command: workflow_command, panes: panes, readiness: readiness, tmux: tmux,
      agent_commands: agent_commands, output: output, clock: clock)
  end
  let(:run_args) { {id: "flow", workspace: "app", worktree: "/src/app", inputs: {"task" => "Fix it"}} }
  let(:started_row) { {"workspace" => "app", "outcome" => "started", "message" => "Started.", "run" => {"id" => "wr_1"}} }
  let(:launches) { [] }
  let(:launch) do
    lambda do |name|
      launches << name
      sessions << name
      {exit_code: 0, result: {exit_code: 0, prompt_failures: {}, start_failures: {}}}
    end
  end
  let(:no_agent_pane) { Workspace::Error.new("no Claude pane", code: "no_agent_pane") }
  let(:ready) { Workspace::AgentReadiness::Result.new(ready: true, pane: "0.0", pane_id: "%7", label: "Claude Code") }

  before do
    allow(workflow_command).to receive(:run).and_return(started_row)
    allow(readiness).to receive(:wait).and_return(ready)
  end

  def error_of
    yield
    raise "expected a Workspace::Error"
  rescue Workspace::Error => e
    e
  end

  context "when the session is live" do
    let(:sessions) { ["app"] }

    it "reuses its Claude pane without launching or waiting" do
      allow(panes).to receive(:default_pane).with("app").and_return("%3")

      row = command.call(launch: launch, **run_args)

      expect(launches).to be_empty
      expect(readiness).not_to have_received(:wait)
      expect(workflow_command).to have_received(:run).with(**run_args, pane: "%3")
      expect(row).to include("outcome" => "started", "launched" => false, "pane_id" => "%3", "waited_seconds" => 0, "run_id" => "wr_1")
    end

    it "waits for the agent when it has no Claude pane yet, and does not launch" do
      allow(panes).to receive(:default_pane).with("app").and_raise(no_agent_pane)

      row = command.call(launch: launch, prompt_timeout: 30, **run_args)

      expect(launches).to be_empty
      expect(readiness).to have_received(:deadline_in).with(30)
      expect(readiness).to have_received(:wait).with("app", deadline: 160.0, detector: detector)
      expect(workflow_command).to have_received(:run).with(**run_args, pane: "%7")
      expect(row).to include("launched" => false, "pane_id" => "%7", "waited_seconds" => 12)
    end

    it "lets any other pane error through" do
      allow(panes).to receive(:default_pane).with("app").and_raise(Workspace::Error.new("down", code: "no_daemon"))

      expect(error_of { command.call(launch: launch, **run_args) }.code).to eq("no_daemon")
      expect(workflow_command).not_to have_received(:run)
    end

    it "merges the fields into a parked run's row too" do
      allow(panes).to receive(:default_pane).with("app").and_return("%3")
      allow(workflow_command).to receive(:run).and_return("outcome" => "parked", "run" => {"id" => "wr_2"})

      expect(command.call(launch: launch, **run_args)).to include("outcome" => "parked", "launched" => false, "pane_id" => "%3", "run_id" => "wr_2")
    end
  end

  context "when the session is missing" do
    it "launches it, waits for the agent and starts the run" do
      row = command.call(launch: launch, **run_args)

      expect(launches).to eq(["app"])
      expect(readiness).to have_received(:deadline_in).with(Workspace::AgentReadiness::DEFAULT_TIMEOUT)
      expect(workflow_command).to have_received(:run).with(**run_args, pane: "%7")
      expect(row).to include("launched" => true, "pane_id" => "%7", "waited_seconds" => 12, "run_id" => "wr_1")
    end

    it "keeps the session and refuses agent_not_ready when the agent is not ready in time" do
      allow(readiness).to receive(:wait).and_return(
        Workspace::AgentReadiness::Result.new(ready: false, pane: "0.0", label: "Claude Code", reason: "still starting up")
      )

      error = error_of { command.call(launch: launch, prompt_timeout: 5, **run_args) }

      expect(error.code).to eq("agent_not_ready")
      expect(error.message).to include("still starting up", "5s")
      expect(error.details).to eq("workspace" => "app", "pane_id" => nil, "reason" => "still starting up",
        "next" => ["workspace workflow run flow --name app --input task=Fix\\ it"])
      expect(sessions).to eq(["app"])
      expect(workflow_command).not_to have_received(:run)
    end

    it "refuses launch_failed for a start_failures entry" do
      failing = lambda do |_name|
        {exit_code: 1, result: {exit_code: 1, prompt_failures: {}, start_failures: {"app" => "tmuxinator exited 1"}}}
      end

      error = error_of { command.call(launch: failing, **run_args) }

      expect(error.code).to eq("launch_failed")
      expect(error.details).to eq("workspace" => "app", "reason" => "tmuxinator exited 1")
      expect(readiness).not_to have_received(:wait)
      expect(workflow_command).not_to have_received(:run)
    end

    it "refuses launch_failed when the session never appears" do
      silent = ->(_name) { {exit_code: 0, result: {exit_code: 0, prompt_failures: {}, start_failures: {}}} }

      error = error_of { command.call(launch: silent, **run_args) }

      expect(error.code).to eq("launch_failed")
      expect(error.details).to eq("workspace" => "app", "reason" => "the session did not appear")
      expect(workflow_command).not_to have_received(:run)
    end

    it "refuses agent_not_ready without waiting when only the startup prompt was not typed" do
      untyped = lambda do |name|
        sessions << name
        {exit_code: 1, result: {exit_code: 1, prompt_failures: {"app" => "the agent was not ready"}, start_failures: {}}}
      end

      error = error_of { command.call(launch: untyped, **run_args) }

      expect(error.code).to eq("agent_not_ready")
      expect(error.details).to include("workspace" => "app", "pane_id" => nil, "reason" => "the agent was not ready")
      expect(error.details["next"]).to eq(["workspace workflow run flow --name app --input task=Fix\\ it"])
      expect(readiness).not_to have_received(:wait)
      expect(workflow_command).not_to have_received(:run)
    end

    it "lets an error the launch raises keep its own code" do
      raising = ->(_name) { raise Workspace::Error.new("unknown pack", code: "unknown_pack") }

      expect(error_of { command.call(launch: raising, **run_args) }.code).to eq("unknown_pack")
      expect(workflow_command).not_to have_received(:run)
    end

    it "refuses no_agent_pane when the ready agent is not Claude Code" do
      allow(readiness).to receive(:wait).and_return(
        Workspace::AgentReadiness::Result.new(ready: true, pane: "0.0", pane_id: "%9", label: "Codex")
      )

      error = error_of { command.call(launch: launch, **run_args) }

      expect(error.code).to eq("no_agent_pane")
      expect(error.details).to eq("workspace" => "app", "pane_id" => "%9")
      expect(workflow_command).not_to have_received(:run)
    end

    it "names a --file definition in the next line" do
      allow(readiness).to receive(:wait).and_return(Workspace::AgentReadiness::Result.new(ready: false, reason: "no agent"))

      error = error_of { command.call(launch: launch, file: "x/my flow.yml", workspace: "app", worktree: "/src/app", note: "be brief") }

      expect(error.details["next"]).to eq(["workspace workflow run --file x/my\\ flow.yml --name app --note be\\ brief"])
    end
  end

  describe "a dry run" do
    let(:dry_row) { {"workspace" => "app", "outcome" => "dry_run", "message" => "Would start flow in app at step plan.", "pane" => nil} }

    before do
      allow(workflow_command).to receive(:run).and_return(dry_row)
      allow(panes).to receive(:default_pane)
    end

    def expect_nothing_started
      expect(launches).to be_empty
      expect(readiness).not_to have_received(:wait)
    end

    it "would launch a missing session and never asks for its pane" do
      allow(panes).to receive(:default_pane).and_return("%3")

      row = command.call(launch: launch, dry_run: true, **run_args)

      expect_nothing_started
      expect(panes).not_to have_received(:default_pane)
      expect(workflow_command).to have_received(:run).with(**run_args, pane: nil, dry_run: true, find_pane: false)
      expect(row).to include("would_launch" => true, "would_wait" => true,
        "message" => "Would start flow in app at step plan. Would launch app headless first, then wait for its agent.")
      expect(output.string).to eq("Would launch app headless first, then wait for its agent.\n")
    end

    context "when the session is live" do
      let(:sessions) { ["app"] }

      it "would reuse its Claude pane" do
        allow(panes).to receive(:default_pane).with("app", start_daemon: false).and_return("%3")

        row = command.call(launch: launch, dry_run: true, **run_args)

        expect_nothing_started
        expect(workflow_command).to have_received(:run).with(**run_args, pane: "%3", dry_run: true, find_pane: false)
        expect(row).to include("would_launch" => false, "would_wait" => false)
        expect(output.string).to eq("Would reuse pane %3.\n")
      end

      %w[no_agent_pane no_daemon].each do |code|
        it "would wait for the agent when default_pane raises #{code}" do
          allow(panes).to receive(:default_pane).with("app", start_daemon: false).and_raise(Workspace::Error.new("none", code: code))

          row = command.call(launch: launch, dry_run: true, **run_args)

          expect_nothing_started
          expect(panes).to have_received(:default_pane).with("app", start_daemon: false)
          expect(workflow_command).to have_received(:run).with(**run_args, pane: nil, dry_run: true, find_pane: false)
          expect(row).to include("would_launch" => false, "would_wait" => true)
          expect(output.string).to eq("Would wait for the agent in app's session.\n")
        end
      end
    end
  end
end
