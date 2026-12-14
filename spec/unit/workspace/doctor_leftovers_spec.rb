require "spec_helper"
require "stringio"

RSpec.describe Workspace::Doctor, "leftovers" do
  let(:judge) { double("gone_workspaces") }
  let(:output) { StringIO.new }
  let(:hook_installer) { double("hook_installer", statusline_installed?: true, local_statusline_command: nil, settings_path_for: "/x", install: false, installed?: true) }
  let(:launch_mode) { Workspace::LaunchMode.new(project_settings: CLITestHelpers::FakeProjectSettings.new, platform: "arm64-darwin", env: {}, which: ->(_exe) { true }) }
  let(:command) { "workspace cleanup --leftovers --dry-run" }

  def verdict(name, status, inbox: 0, asks: 0, queue: 0)
    Workspace::GoneWorkspaces::Verdict.new(name: name, status: status, reason: "r", message: "m", path_unknown: false, paths: [], inbox: inbox, asks: asks, queue: queue)
  end

  def build(gone_workspaces: judge)
    described_class.new(gone_workspaces: gone_workspaces, config: Workspace::Config.new, state: CLITestHelpers::FakeState.new, hook_installer: hook_installer,
      project_detector: double("project_detector", detect: nil), output: output, project_settings: CLITestHelpers::FakeProjectSettings.new,
      command_probe: ->(_name, _flag) {}, app_probe: ->(_id) { false }, which: ->(_exe) { true }, launch_mode: launch_mode)
  end

  def rows(doctor = build) = doctor.report[:rows].select { |row| row[:id] == "leftovers" }

  it "adds no row without a judge" do
    expect(rows(build(gone_workspaces: nil))).to be_empty
  end

  it "warns with the workspaces, the open records and the dry-run command" do
    allow(judge).to receive(:call).and_return([verdict("a", "gone", inbox: 1, asks: 2, queue: 1), verdict("b", "gone", asks: 1), verdict("c", "kept", asks: 9), verdict("d", "unjudged", asks: 4)])
    doctor = build

    expect(rows(doctor)).to contain_exactly(include(status: "warn", message: a_string_including("2 gone workspaces", "5 open records"), fix_command: command))
    check = described_class.document(doctor.report)["checks"].find { |c| c["id"] == "leftovers" }
    expect(check).to include("status" => "warn", "fix_command" => command)
  end

  it "uses the singular for one workspace and one record" do
    allow(judge).to receive(:call).and_return([verdict("a", "gone", asks: 1)])

    expect(rows.first[:message]).to include("1 gone workspace", "1 open record")
    expect(rows.first[:message]).not_to include("workspaces")
  end

  it "is ok when none is gone" do
    allow(judge).to receive(:call).and_return([verdict("c", "kept", asks: 1)])

    expect(rows).to contain_exactly(include(status: "ok", fix_command: nil))
  end

  it "says how many could not be judged when none is gone" do
    allow(judge).to receive(:call).and_return([verdict("d", "unjudged", asks: 1), verdict("e", "unjudged", queue: 1)])

    expect(rows).to contain_exactly(include(status: "ok", message: a_string_including("2 could not be judged")))
  end

  it "mentions unjudged workspaces next to gone ones" do
    allow(judge).to receive(:call).and_return([verdict("a", "gone", asks: 1), verdict("d", "unjudged", asks: 1)])

    expect(rows.first[:message]).to include("1 could not be judged")
  end

  [Workspace::Error.new("boom\nmore"), Errno::EACCES.new("x")].each do |error|
    it "warns, never fails, when the judge raises #{error.class}" do
      allow(judge).to receive(:call).and_raise(error)

      expect(rows).to contain_exactly(include(status: "warn", message: a_string_including("leftovers", "could not")))
      expect(rows.first[:message]).not_to include("\n")
    end
  end
end
