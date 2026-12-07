require "spec_helper"
require "stringio"
require "json"

RSpec.describe Workspace::CLI::Project do
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:show_row) { {"path" => "/d/acme/widget/project.yml", "key" => "acme/widget", "values" => {"commands" => {"test" => "rake"}}, "settings" => "absent"} }
  let(:install_row) { {"path" => "/d/acme/widget/project.yml", "settings_path" => "/s/app.yml", "values" => {}, "replaced" => false, "backup" => nil, "dry_run" => false} }
  let(:export_row) { {"path" => "/d/acme/widget/project.yml", "values" => {}, "written" => true} }
  let(:command) { instance_double(Workspace::Commands::ProjectDefaults, show: show_row, install: install_row, export: export_row) }

  def invocation
    Workspace::CLI::Invocation.new(output: Workspace::OutputGate.new(out), error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: false, env: {})
  end

  def run(*args, project_command: command)
    described_class.new(project_defaults_command: project_command, common: Workspace::CLI::Common.new, working_dir: "/src/app").call("project", args, invocation)
  end

  it "shows the defaults for the workspace of the working directory, flags in any order" do
    run("defaults", "--json")
    run("--name", "api", "defaults")

    expect(command).to have_received(:show).with(nil, working_dir: "/src/app")
    expect(command).to have_received(:show).with("api", working_dir: "/src/app")
  end

  it "prints the show row as a document under --json" do
    run("defaults", "--json")

    expect(JSON.parse(out.string)).to include("ok" => true, "defaults" => show_row)
  end

  it "prints the show row as lines, the YAML on lines of its own" do
    run("defaults")

    expect(out.string).to eq("Defaults file: /d/acme/widget/project.yml\nRepository: acme/widget\nProject settings: absent\n---\ncommands:\n  test: rake\n")
  end

  it "installs with --force and --dry-run and reports a dry run" do
    allow(command).to receive(:install).and_return(install_row.merge("dry_run" => true))

    run("defaults", "install", "--force", "--dry-run", "--name", "app", "--json")

    expect(command).to have_received(:install).with("app", working_dir: "/src/app", force: true, dry_run: true)
    expect(JSON.parse(out.string)).to include("action" => "project defaults install", "status" => "dry_run")
  end

  it "reports an install as installed or replaced" do
    run("defaults", "install")
    allow(command).to receive(:install).and_return(install_row.merge("replaced" => true, "backup" => "/s/app.yml.bak"))
    run("defaults", "install", "--force")

    expect(out.string).to include("Installed /d/acme/widget/project.yml into /s/app.yml", "Replaced settings with", "Backed up the old settings to /s/app.yml.bak")
  end

  it "exports to stdout or a file" do
    run("defaults", "export", "--stdout", "--force", "--json")

    expect(command).to have_received(:export).with(nil, working_dir: "/src/app", force: true, stdout: true)
    expect(JSON.parse(out.string)["results"].first).to include("outcome" => "written")
  end

  it "says what an export wrote, and calls a stdout export printed" do
    run("defaults", "export")
    allow(command).to receive(:export).and_return(export_row.merge("written" => false))
    run("defaults", "export", "--stdout", "--json")

    expect(out.string).to start_with("Wrote /d/acme/widget/project.yml\n")
    expect(JSON.parse(out.string.lines.last)["results"].first).to include("outcome" => "printed")
  end

  it "puts the export warning in the envelope warnings, not in the row" do
    warning = {"code" => "notes_dir_checkout_path", "message" => "notes.dir is one checkout's own path; review it before sharing the file."}
    allow(command).to receive(:export).and_return(export_row.merge("warning_entries" => [warning]))
    run("defaults", "export", "--json")

    document = JSON.parse(out.string)
    expect(document["warnings"]).to eq([warning])
    expect(document["results"].first.keys).not_to include("warnings", "warning_entries")
  end

  it "refuses a flag the verb does not take" do
    expect { run("defaults", "install", "--stdout") }.to raise_error(Workspace::UsageError, /--stdout does not apply to 'project defaults install'/)
    expect { run("defaults", "--dry-run") }.to raise_error(Workspace::UsageError, /--dry-run does not apply to 'project defaults'/)
    expect { run("defaults", "export", "--dry-run") }.to raise_error(Workspace::UsageError, /--dry-run does not apply/)
  end

  it "refuses an unknown subcommand and a stray argument" do
    expect { run("nope") }.to raise_error(Workspace::UsageError, /Unknown project subcommand: nope/)
    expect { run("defaults", "install", "extra") }.to raise_error(Workspace::UsageError, /Unexpected argument: extra/)
  end

  it "prints its usage with no subcommand" do
    run

    expect(out.string).to include("workspace project defaults install")
  end

  it "says so when no command was wired" do
    expect { run("defaults", project_command: nil) }.to raise_error(Workspace::Error, /not available/)
  end

  it "lets the command's coded error through" do
    allow(command).to receive(:show).and_raise(Workspace::Error.new("unset", code: "project_defaults_dir_unset"))

    expect { run("defaults", "--json") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("project_defaults_dir_unset") }
  end
end
