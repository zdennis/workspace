require "spec_helper"
require "stringio"

RSpec.describe Workspace::Doctor, "workflow alerts" do
  let(:unset) { %w[alerts.notify alerts.workflow] }
  let(:alert_config) { instance_double(Workspace::AlertConfig) }
  let(:detected) { nil }
  let(:output) { StringIO.new }
  let(:hook_installer) { double("hook_installer", statusline_installed?: true, local_statusline_command: nil, settings_path_for: "/x", install: false, installed?: true) }
  let(:launch_mode) { Workspace::LaunchMode.new(project_settings: CLITestHelpers::FakeProjectSettings.new, platform: "arm64-darwin", env: {}, which: ->(_exe) { true }) }
  let(:notify_command) { %q{workspace config set --scope global alerts.notify -- "osascript -e 'display notification (system attribute \"WORKSPACE_ALERT_TEXT\") with title \"workspace\"'"} }
  let(:workflow_command) { "workspace config set --scope global alerts.workflow gate,failed,stalled" }

  before { allow(alert_config).to receive(:unset_keys) { unset } }

  def build(alert_config: self.alert_config)
    described_class.new(alert_config: alert_config, config: Workspace::Config.new, state: CLITestHelpers::FakeState.new, hook_installer: hook_installer,
      project_detector: double("project_detector", detect: detected), output: output, project_settings: CLITestHelpers::FakeProjectSettings.new,
      command_probe: ->(_name, _flag) {}, app_probe: ->(_id) { false }, which: ->(_exe) { true }, launch_mode: launch_mode)
  end

  def run_text(doctor)
    doctor.run
  rescue Workspace::Error
    output.string
  end

  def rows(doctor = build) = doctor.report[:rows].select { |row| row[:id] == "workflow-alerts" }

  it "warns with both commands when neither key is set, in the text and in the document" do
    doctor = build
    row = rows(doctor).first

    expect(row).to include(status: "warn", message: "no alerts.notify command is set, so a workflow run that stops tells nobody", hints: [notify_command, workflow_command])
    expect(row[:fix_command]).to eq("#{notify_command} && #{workflow_command}")
    check = described_class.document(doctor.report)["checks"].find { |c| c["id"] == "workflow-alerts" }
    expect(check).to include("status" => "warn", "ok" => true, "fix" => "#{notify_command}\n#{workflow_command}", "fix_command" => "#{notify_command} && #{workflow_command}")
  end

  it "prints one command per line" do
    run_text(build)

    expect(output.string).to include("     ↳ #{notify_command}\n     ↳ #{workflow_command}")
  end

  it "never counts as an issue" do
    expect(rows.map { |row| row[:status] }).not_to include("fail")
  end

  context "when only alerts.notify is set" do
    let(:unset) { %w[alerts.workflow] }

    it "warns with the workflow command alone" do
      expect(rows).to contain_exactly(include(status: "warn", message: a_string_including("alerts.workflow is not set"), hints: [workflow_command], fix_command: workflow_command))
    end
  end

  context "when only alerts.workflow is set" do
    let(:unset) { %w[alerts.notify] }

    it "warns with the notify command alone" do
      expect(rows).to contain_exactly(include(status: "warn", message: a_string_including("no alerts.notify command"), hints: [notify_command], fix_command: notify_command))
    end
  end

  context "when both are set" do
    let(:unset) { [] }

    it "is ok, with no fix" do
      expect(rows).to contain_exactly(include(status: "ok", fix: nil, fix_command: nil, hints: []))
    end
  end

  context "when the config cannot be read" do
    before { allow(alert_config).to receive(:unset_keys).and_raise(Workspace::ConfigParseError.new("/x/app.yml", "bad\nyaml")) }

    it "warns that it cannot be read" do
      expect(rows).to contain_exactly(include(status: "warn", message: a_string_including("could not read the config", "/x/app.yml"), fix_command: nil))
      expect(rows.first[:message]).not_to include("\n")
    end
  end

  it "reads for the detected workspace, and the global layer outside a project" do
    build.report
    expect(alert_config).to have_received(:unset_keys).with("")

    allow(alert_config).to receive(:unset_keys).with("app").and_return([])
    inside = described_class.new(alert_config: alert_config, config: Workspace::Config.new, state: CLITestHelpers::FakeState.new, hook_installer: hook_installer,
      project_detector: double("project_detector", detect: "app"), output: output, project_settings: CLITestHelpers::FakeProjectSettings.new,
      command_probe: ->(_name, _flag) {}, app_probe: ->(_id) { false }, which: ->(_exe) { true }, launch_mode: launch_mode)
    expect(rows(inside)).to contain_exactly(include(status: "ok"))
  end

  it "adds no row without the collaborator" do
    expect(rows(build(alert_config: nil))).to eq([])
  end

  it "prints no stored command text" do
    Dir.mktmpdir("doctor-alerts") do |dir|
      settings = Workspace::ProjectSettings.new(config: Struct.new(:workspace_config_dir).new(dir))
      settings.save_global("alerts" => {"notify" => "curl https://hooks.example/SECRET-TOKEN"})
      real = Workspace::AlertConfig.new(config_resolver: Workspace::ConfigResolver.new(project_settings: settings))
      doctor = build(alert_config: real)

      expect(rows(doctor)).to contain_exactly(include(status: "warn", hints: [workflow_command]))
      run_text(doctor)
      texts = [output.string, JSON.generate(described_class.document(doctor.report))]
      expect(texts.join).not_to include("SECRET-TOKEN")
    end
  end

  it "uses the two commands the workflow docs print" do
    docs = File.read(File.join(PROJECT_ROOT, "docs", "README.workflow.md"))

    expect(docs).to include(notify_command)
    expect(docs).to include(workflow_command)
  end
end
