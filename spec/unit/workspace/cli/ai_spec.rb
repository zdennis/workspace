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
  let(:family) do
    described_class.new(ai_command: ai_command, project_detector: project_detector, common: common, names: names,
      working_dir: "/tmp")
  end
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:exit_handler) { FakeExitHandler }
  let(:invocation) do
    Workspace::CLI::Invocation.new(output: output, error_output: error_output, exit_handler: exit_handler,
      help_asked: false, quiet: false, env: {})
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
