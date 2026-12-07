require "spec_helper"
require "stringio"
require "json"

RSpec.describe Workspace::CLI::PlanSpine do
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:detector) { RecordingProjectDetector.new("/src/app" => "app") }
  let(:plan_command) { instance_double(Workspace::Commands::Plan, status: nil) }
  let(:plan_dispatch_command) { instance_double(Workspace::Commands::PlanDispatch) }
  let(:spine_command) { instance_double(Workspace::Commands::Spine, show: nil) }
  let(:spine_start_command) { instance_double(Workspace::Commands::SpineStart) }
  let(:goal_command) { instance_double(Workspace::Commands::Goal, list: nil) }
  let(:status_scope) { instance_double(Workspace::StatusScope, resolve: Workspace::StatusScope::Scope.new(kind: :workspace, workspace: "app")) }
  let(:launched) { {projects: ["app"], result: :launched, plays: {}, packs: {}, skipped_packs: {}, prompts: {}} }
  let(:launcher) { instance_double(Workspace::CLI::Launcher, launch: launched, rows: [{"outcome" => "launched", "reason" => nil, "message" => nil, "pane" => "%3"}]) }

  def family
    names = Workspace::CLI::Names.new(project_config: CLITestHelpers::FakeProjectConfig.new, project_detector: detector,
      lineage: CLITestHelpers::FakeLineage.new, working_dir: "/src/app")
    described_class.new(plan_command: plan_command, plan_dispatch_command: plan_dispatch_command, plan_task_command: instance_double(Workspace::Commands::PlanTask),
      spine_command: spine_command, spine_init_command: nil, spine_start_command: spine_start_command, goal_command: goal_command,
      status_scope: status_scope, project_detector: detector, launcher: launcher, common: Workspace::CLI::Common.new, names: names, working_dir: "/src/app")
  end

  def invocation
    @invocation ||= Workspace::CLI::Invocation.new(output: Workspace::OutputGate.new(out), error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: false, env: {})
  end

  def run(verb, *args)
    family.call(verb, args, invocation)
    nil
  rescue FakeSystemExit => e
    e.status
  end

  describe "#call" do
    it "reads plan status for the workspace the status scope resolves from the working directory" do
      run("plan", "status", "--json")

      expect(status_scope).to have_received(:resolve).with(name: nil, project: nil, all: nil, working_dir: "/src/app")
      expect(plan_command).to have_received(:status).with(names: ["app"], json: true, summary: nil)
    end

    it "passes --summary through to plan status" do
      run("plan", "status", "--summary", "--json")

      expect(plan_command).to have_received(:status).with(names: ["app"], json: true, summary: true)
    end

    it "passes --summary through for --file" do
      run("plan", "status", "--file", "p.md", "--summary", "--json")

      expect(plan_command).to have_received(:status).with(file: "p.md", json: true, summary: true)
    end

    it "launches a workspace with no session for plan start through the launcher, with the invocation it was given" do
      allow(plan_dispatch_command).to receive(:start) { |name:, launch:| launch.call(name).merge("outcome" => "started").transform_keys(&:to_s) }

      expect(run("plan", "start", "--json")).to be_nil

      expect(launcher).to have_received(:launch).with(invocation, ["app"], plays: [Workspace::Commands::PlanDispatch::PLAY],
        prompt: Workspace::Commands::PlanDispatch::CONTINUE_PROMPT, with_packs: true, headless: nil)
      expect(JSON.parse(out.string)).to include("action" => "plan start", "results" => [hash_including("workspace" => "app", "outcome" => "started", "pane" => "%3")])
    end

    [["--headless", true], ["--no-headless", false]].each do |flag, value|
      it "hands plan start #{flag} to the launcher as headless: #{value}" do
        allow(plan_dispatch_command).to receive(:start) { |name:, launch:| launch.call(name).merge("outcome" => "started").transform_keys(&:to_s) }

        run("plan", "start", flag, "--json")

        expect(launcher).to have_received(:launch).with(invocation, ["app"], plays: [Workspace::Commands::PlanDispatch::PLAY],
          prompt: Workspace::Commands::PlanDispatch::CONTINUE_PROMPT, with_packs: true, headless: value)
      end
    end

    it "says why a plan verb failed on the invocation's error output and exits 1 through its exit handler" do
      allow(plan_dispatch_command).to receive(:start).and_return("outcome" => "failed", "message" => "no agent pane")

      expect(run("plan", "start")).to eq(1)

      expect(err.string).to eq("Error: could not start the plan for app: no agent pane\n")
    end

    it "gives spine start a launcher over the invocation, and exits 1 with the message when the stage did not start" do
      allow(spine_start_command).to receive(:start) do |name:, play:, launch:, **|
        expect(launch.call(name, play, "brief")).to eq(ok: true, reason: nil, message: nil, pane: "%3")
        {"ok" => false, "path" => "verify", "message" => "not submitted"}
      end

      expect(run("spine", "start", "verify", "--play", "research")).to eq(1)

      expect(launcher).to have_received(:launch).with(invocation, ["app"], plays: ["research"], prompt: "brief", with_packs: true, headless: nil)
      expect(err.string).to eq("Error: could not start stage verify of app: not submitted\n")
    end

    [["--headless", true], ["--no-headless", false]].each do |flag, value|
      it "hands spine start #{flag} to the launcher as headless: #{value}" do
        allow(spine_start_command).to receive(:start) { |name:, play:, launch:, **| launch.call(name, play, "brief").merge("ok" => true, "path" => "verify").transform_keys(&:to_s) }

        run("spine", "start", "verify", flag)

        expect(launcher).to have_received(:launch).with(invocation, ["app"], plays: [], prompt: "brief", with_packs: true, headless: value)
      end
    end

    it "still finds the start verb when --headless comes before it" do
      allow(spine_start_command).to receive(:start) { |name:, play:, launch:, **| launch.call(name, play, "brief") && {"ok" => true, "path" => "verify"} }

      run("spine", "--headless", "start", "verify")

      expect(launcher).to have_received(:launch).with(invocation, ["app"], plays: [], prompt: "brief", with_packs: true, headless: true)
    end

    ["--headless", "--no-headless"].each do |flag|
      it "refuses spine start --fan-out #{flag}" do
        expect { run("spine", "start", "verify", "--fan-out", flag) }.to raise_error(Workspace::UsageError, /do not apply to --fan-out/)
      end
    end

    it "refuses --headless on spine show and --no-headless on spine verify" do
      expect { run("spine", "show", "--headless") }.to raise_error(Workspace::UsageError, /are for 'spine start'/)
      expect { run("spine", "verify", "verify", "--pass", "--note", "x", "--no-headless") }.to raise_error(Workspace::UsageError, /spine verify takes/)
    end

    it "refuses --no-headless on spine set, goal set and check" do
      expect { run("spine", "set", "verify", "--status", "done", "--no-headless") }.to raise_error(Workspace::UsageError, /are for 'spine start'/)
      expect { run("spine", "goal", "set", "ship it", "--no-headless") }.to raise_error(Workspace::UsageError, /spine goal set takes/)
      expect { run("spine", "check", "verify", "--item", "1", "--done", "--no-headless") }.to raise_error(Workspace::UsageError, /spine check takes/)
    end

    it "answers journey as spine and hands goal list to the goal command" do
      run("journey", "show")
      run("goal", "list", "--all")

      expect(spine_command).to have_received(:show).with(name: "app", json: false, stage: nil, body: false, evaluate: false)
      expect(goal_command).to have_received(:list).with(all: true, active: false, json: false)
    end

    it "passes active: true to goal list and refuses --active on show" do
      run("goal", "list", "--active")

      expect(goal_command).to have_received(:list).with(all: false, active: true, json: false)
      expect { run("goal", "show", "x", "--active") }.to raise_error(Workspace::UsageError, /--active applies to 'goal list' only/)
    end

    it "prints a verb's help through the invocation's output" do
      run("goal", "--help")

      expect(out.string).to include("workspace goal show")
    end
  end
end
