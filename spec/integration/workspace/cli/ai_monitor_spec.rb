require "spec_helper"
require "stringio"
require "tmpdir"

# `ai monitor --dry-run` through CLI::Ai, the real AiMonitor, Library and AgentCommands over a
# throwaway HOME; the binder and exec are doubles, so nothing is bound and no process starts.
RSpec.describe Workspace::CLI::Ai do
  around do |example|
    Dir.mktmpdir("ai-monitor") do |home|
      old = ENV["HOME"]
      ENV["HOME"] = home
      @home = home
      example.run
    ensure
      ENV["HOME"] = old
    end
  end

  let(:config) { Workspace::Config.new }
  let(:lineage) { instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "other")) }
  let(:project_config) { instance_double(Workspace::ProjectConfig, exists?: false) }
  let(:library) { Workspace::Library.new(config: config, lineage: lineage, project_config: project_config) }
  let(:agent_commands) do
    Workspace::AgentCommands.new(config_resolver: Workspace::ConfigResolver.new(project_settings: Workspace::ProjectSettings.new(config: config)))
  end
  let(:binder) { double("binder", bind: {}, owning_run: nil) }
  let(:execed) { [] }
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:monitor) do
    Workspace::Commands::AiMonitor.new(agent_commands: agent_commands, library: library, binder: binder,
      output: output, error_output: error_output, exec: ->(*argv) { execed << argv })
  end
  let(:common) { Workspace::CLI::Common.new }
  let(:names) do
    Workspace::CLI::Names.new(project_config: double("project_config", available_projects: []),
      project_detector: double("detector", detect: nil), lineage: double("lineage"), working_dir: @home)
  end
  let(:family) do
    described_class.new(ai_command: nil, ai_monitor: monitor, project_detector: double("detector", detect: nil),
      common: common, names: names, working_dir: @home)
  end

  def invocation(env)
    Workspace::CLI::Invocation.new(output: output, error_output: error_output, exit_handler: FakeExitHandler,
      help_asked: false, quiet: false, env: env)
  end

  it "prints the agent command with the prose prompt and binds and starts nothing" do
    family.call("ai", %w[monitor --name myapp --dry-run --main-pane %3], invocation("TMUX_PANE" => "%9"))

    printed = output.string
    expect(printed).to match(%r{\Aclaude Read\\ .*ai-monitor\.md.*main\\ agent\\ pane\\ is\\ \\%3.*recurring\\ schedule}m)
    expect(printed).not_to include("/loop")
    expect(binder).not_to have_received(:bind)
    expect(execed).to be_empty
  end

  it "refuses with monitor_no_pane when the invocation has no TMUX_PANE" do
    expect { family.call("ai", %w[monitor --name myapp --dry-run], invocation({})) }
      .to raise_error(Workspace::Error) { |e| expect(e.code).to eq("monitor_no_pane") }
  end

  it "prints the monitor help page naming its errors and the order rule" do
    family.call("ai", %w[monitor --help], invocation({}).with(help_asked: true))

    text = output.string
    expect(text).to include("monitor_no_pane", "pane_bound_to_run", "MONITOR_COMMAND")
    expect(text).not_to include("monitor_no_scheduler")
    expect(text).not_to include("/loop")
    expect(text).not_to include("--force")
  end
end
