require "spec_helper"

RSpec.describe Workspace::CLI::Ai do
  include CLITestHelpers

  let(:ai_command) { double("ai_command", list: {exit_code: 0, results: []}, restart: {exit_code: 0, row: {"outcome" => "started"}}) }
  let(:project_detector) { double("project_detector", detect: nil) }
  let(:common) { Workspace::CLI::Common.new }
  let(:names) do
    Workspace::CLI::Names.new(project_config: double("project_config", available_projects: []),
      project_detector: project_detector, lineage: double("lineage"), working_dir: "/tmp")
  end
  let(:ai_monitor) { double("ai_monitor", call: nil) }
  let(:family) do
    described_class.new(ai_command: ai_command, ai_monitor: ai_monitor, project_detector: project_detector, common: common, names: names,
      working_dir: "/tmp")
  end
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:env) { {"TMUX_PANE" => "%7"} }
  let(:exit_handler) { FakeExitHandler }
  let(:invocation) do
    Workspace::CLI::Invocation.new(output: output, error_output: error_output, exit_handler: exit_handler,
      help_asked: false, quiet: false, env: env)
  end

  def run(*args)
    family.call("ai", args.flatten, invocation)
  end

  describe "verbs" do
    it "routes list, status and restart" do
      run("list", "--name", "myapp")
      run("status", "--name", "myapp")
      run("restart", "--name", "myapp")
      expect(ai_command).to have_received(:list).twice
      expect(ai_command).to have_received(:restart).once
    end

    it "prints the family help for no verb and an unknown one" do
      run("help")
      expect(output.string).to include("Usage: workspace ai <verb>")
      expect { run([]) }.to raise_error(Workspace::UsageError, /Usage: workspace ai <verb>/)
      expect { run("nope") }.to raise_error(Workspace::UsageError, /Usage: workspace ai <verb>/)
    end
  end

  describe "monitor" do
    it "passes the name, the pane from the env, the options and the working directory" do
      run("monitor", "--name", "myapp", "--main-pane", "%3", "--dry-run")
      expect(ai_monitor).to have_received(:call)
        .with(workspace: "myapp", pane: "%7", main_pane: "%3", dry_run: true, cwd: "/tmp")
    end

    it "refuses --force, which belonged to the removed scheduler gate" do
      expect { run("monitor", "--force") }.to raise_error(OptionParser::InvalidOption)
    end

    it "defaults the options and detects the workspace" do
      allow(project_detector).to receive(:detect).and_return("detected")
      run("monitor")
      expect(ai_monitor).to have_received(:call)
        .with(workspace: "detected", pane: "%7", main_pane: nil, dry_run: false, cwd: "/tmp")
    end

    it "passes a missing pane through for the command to refuse" do
      env.clear
      run("monitor", "--name", "myapp")
      expect(ai_monitor).to have_received(:call).with(hash_including(pane: nil))
    end

    it "refuses --json, a --main-pane that is not a pane id and a stray argument" do
      expect { run("monitor", "--name", "a", "--json") }.to raise_error(OptionParser::InvalidOption)
      expect { run("monitor", "--name", "a", "--main-pane", " ") }.to raise_error(Workspace::UsageError, /--main-pane/)
      expect { run("monitor", "--name", "a", "--main-pane", "foo") }.to raise_error(Workspace::UsageError, /pane id/)
      expect { run("monitor", "a", "extra") }.to raise_error(Workspace::UsageError, /Unexpected argument/)
    end

    it "refuses without a workspace and without the command" do
      expect { run("monitor") }.to raise_error(Workspace::UsageError, /Missing workspace name/)
      bare = described_class.new(ai_command: ai_command, project_detector: project_detector, common: common, names: names, working_dir: "/tmp")
      expect { bare.call("ai", %w[monitor --name a], invocation) }.to raise_error(Workspace::Error, /not available/)
    end
  end

  describe "list" do
    it "passes the name and pane through" do
      run("list", "--name", "myapp", "--pane", "%19")
      expect(ai_command).to have_received(:list).with(name: "myapp", pane: "%19", json: false)
    end

    it "takes a positional workspace name" do
      run("list", "myapp")
      expect(ai_command).to have_received(:list).with(name: "myapp", pane: nil, json: false)
    end

    it "accepts --workspace as the scope" do
      run("list", "--workspace", "myapp", "--json")
      expect(ai_command).to have_received(:list).with(name: "myapp", pane: nil, json: true)
    end

    it "refuses an unexpected argument" do
      expect { run("list", "myapp", "extra") }.to raise_error(Workspace::UsageError, /Unexpected argument: extra/)
    end

    it "refuses an empty --pane" do
      expect { run("list", "--pane", " ") }.to raise_error(Workspace::UsageError, /--pane can't be empty/)
    end
  end

  describe "restart" do
    it "passes the flags through" do
      run("restart", "--name", "myapp", "--pane", "%19", "--force", "--resume", "abc", "--wait", "--timeout", "45s")
      expect(ai_command).to have_received(:restart).with(name: "myapp", pane: "%19", force: true, resume: "abc",
        wait: true, timeout: 45, json: false)
    end

    it "refuses an out-of-range timeout" do
      expect { run("restart", "--timeout", "601s") }.to raise_error(Workspace::UsageError, /at most 600s/)
    end

    it "refuses an empty --resume" do
      expect { run("restart", "--resume", " ") }.to raise_error(Workspace::UsageError, /--resume can't be empty/)
    end
  end
end
