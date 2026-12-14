require "spec_helper"
require "stringio"

RSpec.describe Workspace::Doctor, "bundles" do
  let(:found) { [] }
  let(:bundle_status) { instance_double(Workspace::BundleStatus) }
  let(:output) { StringIO.new }
  let(:hook_installer) { double("hook_installer", statusline_installed?: true, local_statusline_command: nil, settings_path_for: "/x", install: false, installed?: true) }
  let(:launch_mode) { Workspace::LaunchMode.new(project_settings: CLITestHelpers::FakeProjectSettings.new, platform: "arm64-darwin", env: {}, which: ->(_exe) { true }) }

  before { allow(bundle_status).to receive(:call) { found } }

  def build(bundle_status: self.bundle_status)
    described_class.new(bundle_status: bundle_status, config: Workspace::Config.new, state: CLITestHelpers::FakeState.new, hook_installer: hook_installer,
      project_detector: double("project_detector", detect: nil), output: output, project_settings: CLITestHelpers::FakeProjectSettings.new,
      command_probe: ->(_name, _flag) { "9" }, app_probe: ->(_id) { true }, which: ->(_exe) { true }, launch_mode: launch_mode, working_dir: "/w")
  end

  def bundle(id = "team", **changes)
    Workspace::BundleStatus::Row.new(id: id, version: "1.0", source: "acme/bundles/#{id}", ref: nil, commit: nil, state: "installed",
      missing: [], changed: [], unreadable: [], projects: [], **changes)
  end

  def rows(doctor = build) = doctor.report[:rows].select { |row| row[:id] == "bundles" }

  it "adds no row without the collaborator or without bundles" do
    expect(rows(build(bundle_status: nil))).to eq([])
    expect(rows).to eq([])
  end

  it "names every whole bundle with its version in one row" do
    found.push(bundle("ops", version: "2.1"), bundle)

    expect(rows).to contain_exactly(include(status: "ok", message: "bundles: ops 2.1, team 1.0", hints: [], fix: nil))
  end

  it "gives what the person changed as a hint, not as a warning" do
    found << bundle(changed: ["library play/review", "setting shop commands.test"])

    expect(rows).to contain_exactly(include(status: "ok", fix: nil,
      hints: ["team: changed since the install, which is fine if you did it: library play/review, setting shop commands.test"]))
  end

  it "warns about a missing part with the install as the fix, beside the row of the whole bundles" do
    found.push(bundle("ops"), bundle(state: "incomplete", missing: ["library play/review", "workflow ship"]))

    expect(rows).to contain_exactly(include(status: "ok", message: "bundles: ops 1.0"),
      include(status: "warn", message: "bundle team 1.0 is not complete; missing: library play/review, workflow ship",
        fix: "run 'workspace bundle install acme/bundles/team'", fix_command: "workspace bundle install acme/bundles/team"))
  end

  it "says which project to run the install in, and how to keep a setting out on purpose" do
    found << bundle(state: "incomplete", projects: %w[blog shop], missing: ["setting shop commands.test"])

    expect(rows.first[:fix_command]).to be_nil
    expect(rows.first[:hints]).to eq([
      "fix: run 'workspace bundle install acme/bundles/team' inside the project shop, since the bundle has settings",
      "if you took commands.test out on purpose, give it a value of your own and this warning goes away: workspace config set --scope project --name shop commands.test VALUE"
    ])
  end

  it "names every project that misses a setting, and any of them when only another part is missing" do
    found.push(bundle(state: "incomplete", projects: %w[blog shop], missing: ["setting blog commands.lint", "setting shop commands.test"]),
      bundle("ops", state: "incomplete", projects: %w[blog shop], missing: ["snapshot"]))

    expect(rows.map { |row| row[:fix] }).to eq([
      "run 'workspace bundle install acme/bundles/team' inside each of the projects blog, shop, since the bundle has settings",
      "run 'workspace bundle install acme/bundles/ops' inside one of the projects blog, shop, since the bundle has settings"
    ])
  end

  it "warns about an interrupted install, which one install finishes in every project" do
    found << bundle(state: "interrupted", projects: %w[blog shop], missing: ["setting shop commands.test"])

    expect(rows).to contain_exactly(include(status: "warn", message: "bundle team 1.0 was not installed to the end; missing: setting shop commands.test", fix_command: nil,
      hints: ["fix: run 'workspace bundle install acme/bundles/team' inside one of the projects blog, shop, since the bundle has settings"]))
  end

  it "warns about an unfinished removal with the removal as the fix, not an install" do
    found << bundle(state: "removing", projects: %w[shop], missing: ["setting shop commands.test", "snapshot"])

    expect(rows).to contain_exactly(include(status: "warn", message: "bundle team 1.0 was not removed to the end", fix: "run 'workspace bundle remove team'",
      fix_command: "workspace bundle remove team", hints: ["fix: run 'workspace bundle remove team'"]))
  end

  it "warns about a part that can't be read, with no command when nothing is missing" do
    found << bundle(unreadable: ["settings shop"])

    expect(rows).to contain_exactly(include(status: "warn", message: "bundle team 1.0 could not be checked in full; can't be read: settings shop",
      fix: "correct the files that can't be read, then run 'workspace doctor' again", fix_command: nil))
  end

  it "quotes and escapes what comes from the bundle" do
    found << bundle(version: "1\e[2J", source: "/src/my team", state: "incomplete", missing: ["snapshot"])

    expect(rows.first).to include(message: "bundle team 1\\e[2J is not complete; missing: snapshot", fix_command: "workspace bundle install /src/my\\ team")
  end

  it "turns a record that can't be read into one warning" do
    allow(bundle_status).to receive(:call).and_raise(Workspace::Error.new("Can't use bundles.json: it is not JSON.\nmore", code: "bundle_record_unreadable"))

    expect(rows).to contain_exactly(include(status: "warn", message: "bundles: could not check them: Can't use bundles.json: it is not JSON.",
      fix: "correct what the message names, then run 'workspace doctor' again"))
  end

  it "counts no warning as an issue, and gives the row in the document" do
    without = build(bundle_status: nil).report[:issues]
    found << bundle(state: "incomplete", missing: ["snapshot"])
    report = build.report

    expect(report[:issues]).to eq(without)
    expect(described_class.document(report)["checks"]).to include(include("id" => "bundles", "ok" => true, "status" => "warn", "fix_command" => "workspace bundle install acme/bundles/team"))
  end
end
