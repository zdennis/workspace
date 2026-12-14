require "spec_helper"
require "stringio"

RSpec.describe Workspace::Doctor, "workflow needs" do
  let(:unmet) do
    [{"kind" => "program", "name" => "gh", "problem" => "is not on PATH", "fix" => "Install gh and put it on PATH."},
      {"kind" => "remote", "name" => "origin", "problem" => "is not a remote of this repository", "fix" => "Add it."}]
  end
  let(:not_checked) { [] }
  let(:answer) { Workspace::WorkflowDefaultNeeds::Answer.new(id: "deliver", unmet: unmet, not_checked: not_checked) }
  let(:default_needs) { instance_double(Workspace::WorkflowDefaultNeeds) }
  let(:output) { StringIO.new }
  let(:hook_installer) { double("hook_installer", statusline_installed?: true, local_statusline_command: nil, settings_path_for: "/x", install: false, installed?: true) }
  let(:launch_mode) { Workspace::LaunchMode.new(project_settings: CLITestHelpers::FakeProjectSettings.new, platform: "arm64-darwin", env: {}, which: ->(_exe) { true }) }

  before { allow(default_needs).to receive(:call) { answer } }

  def build(default_needs: self.default_needs)
    described_class.new(default_needs: default_needs, config: Workspace::Config.new, state: CLITestHelpers::FakeState.new, hook_installer: hook_installer,
      project_detector: double("project_detector", detect: nil), output: output, project_settings: CLITestHelpers::FakeProjectSettings.new,
      command_probe: ->(_name, _flag) {}, app_probe: ->(_id) { false }, which: ->(_exe) { true }, launch_mode: launch_mode, working_dir: "/w")
  end

  def rows(doctor = build) = doctor.report[:rows].select { |row| row[:id] == "workflow-needs" }

  it "warns with one hint per unmet need, in the rows, the text and the document" do
    doctor = build
    row = rows(doctor).first

    expect(row).to include(status: "warn", message: "the default workflow deliver would be refused here: 2 needs are not met",
      fix: "Install gh and put it on PATH.\nAdd it.")
    expect(row[:hints]).to eq(["program gh: is not on PATH\n  Install gh and put it on PATH.", "remote origin: is not a remote of this repository\n  Add it."])
    begin
      doctor.run
    rescue Workspace::Error
      nil
    end
    expect(output.string).to include("     ↳ program gh: is not on PATH\n       ")
    check = described_class.document(doctor.report)["checks"].find { |c| c["id"] == "workflow-needs" }
    expect(check).to include("status" => "warn", "ok" => true)
  end

  it "leaves the exit code at 0 for a warning" do
    expect(rows.map { |row| row[:status] }).to eq(["warn"])
    expect(described_class.document(build.report)["summary"]["issues"]).to eq(build.report[:issues])
    expect(build.report[:rows].select { |row| row[:status] == "fail" }.map { |row| row[:id] }).not_to include("workflow-needs")
  end

  it "passes the directory doctor runs in" do
    build.report

    expect(default_needs).to have_received(:call).with("/w")
  end

  context "when everything is met" do
    let(:unmet) { [] }

    it "is ok" do
      expect(rows).to contain_exactly(include(status: "ok", hints: []))
    end
  end

  context "when a kind could not be checked" do
    let(:unmet) { [] }
    let(:not_checked) { %w[file remote] }

    it "says so" do
      expect(rows.first[:message]).to eq("workflow needs: nothing the default workflow deliver needs was found missing; not checked outside a git checkout: file, remote")
    end
  end

  context "when no default declares needs" do
    let(:answer) { nil }

    it "adds no row" do
      expect(rows).to eq([])
    end
  end

  context "when the default can't be read" do
    before { allow(default_needs).to receive(:call).and_raise(Workspace::Error.new("Unknown workflow 'x'\nsee list", code: "unknown_workflow")) }

    it "is one warning with the error's first line" do
      expect(rows).to contain_exactly(include(status: "warn", message: "workflow needs: could not check the default workflow: Unknown workflow 'x'",
        fix: "correct workflows.default or the workflow it names, then run 'workspace doctor' again"))
    end
  end

  it "adds no row without the collaborator" do
    expect(rows(build(default_needs: nil))).to eq([])
  end
end
