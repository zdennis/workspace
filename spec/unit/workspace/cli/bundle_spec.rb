require "spec_helper"
require "stringio"
require "json"

RSpec.describe Workspace::CLI::Bundle do
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:warning) { {"code" => "bundle_setting_kept", "message" => "commands.test stays"} }
  let(:row) do
    {"id" => "team", "version" => "1.0", "source" => "/src/team", "ref" => nil, "commit" => nil, "outcome" => "installed", "dry_run" => false,
     "workflows" => [], "steps" => [], "library" => [], "projects" => [], "skipped_projects" => [], "commands" => [], "warnings" => [warning], "backups" => []}
  end
  let(:command) { instance_double(Workspace::Commands::Bundle, install: row, list: [], remove: removed) }

  let(:removed) { {"id" => "team", "version" => "1.0", "dry_run" => false, "workflows" => [], "steps" => [], "library" => [], "projects" => [], "backups" => []} }

  def run(*args, bundle_command: command)
    invocation = Workspace::CLI::Invocation.new(output: Workspace::OutputGate.new(out), error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: false, env: {})
    described_class.new(bundle_command: bundle_command, common: Workspace::CLI::Common.new, working_dir: "/src/app").call("bundle", args, invocation)
  end

  it "installs from the working directory, accepting and forcing nothing on its own" do
    run("install", "./team")

    expect(command).to have_received(:install).with("./team", working_dir: "/src/app", yes: false, dry_run: false, json: false)
    expect(out.string).to eq("")
  end

  it "takes the flags before or after the source" do
    run("--yes", "install", "--dry-run", "acme/bundles/team", "--json")

    expect(command).to have_received(:install).with("acme/bundles/team", working_dir: "/src/app", yes: true, dry_run: true, json: true)
  end

  it "prints the row as an action document, the warnings beside it" do
    run("install", "./team", "--json")

    document = JSON.parse(out.string)
    expect(document).to include("ok" => true, "action" => "bundle install", "status" => "ok", "warnings" => [warning], "summary" => {"installed" => 1})
    expect(document["results"]).to eq([row.except("warnings").merge("workspace" => nil, "reason" => nil, "message" => nil)])
  end

  it "gives a dry run its own status, and keeps what an install would do in the row" do
    allow(command).to receive(:install).and_return(row.merge("dry_run" => true, "outcome" => "updated"))

    run("install", "./team", "--dry-run", "--json")

    expect(JSON.parse(out.string)).to include("status" => "dry_run", "results" => [include("outcome" => "updated", "dry_run" => true)])
  end

  it "refuses a missing or empty source, a second one and an unknown verb" do
    expect { run("install") }.to raise_error(Workspace::UsageError, /needs a SOURCE/)
    expect { run("install", "") }.to raise_error(Workspace::UsageError, /needs a SOURCE/)
    expect { run("install", "./a", "./b") }.to raise_error(Workspace::UsageError, /Unexpected argument: \.\/b/)
    expect { run("./team") }.to raise_error(Workspace::UsageError, /Unknown bundle subcommand: \.\/team/)
    expect(command).not_to have_received(:install)
  end

  it "refuses a source that is not valid text" do
    expect { run("install", "./caf\xE9") }.to raise_error(Workspace::UsageError, /not valid UTF-8/)
  end

  it "lists the bundles, also with no verb" do
    run
    run("list")

    expect(command).to have_received(:list).with(json: false).twice
    expect(out.string).to eq("")
  end

  it "prints the listed rows as one document" do
    allow(command).to receive(:list).and_return([{"id" => "team"}])

    run("--json")

    expect(JSON.parse(out.string)).to eq("schema_version" => 1, "ok" => true, "bundles" => [{"id" => "team"}], "warnings" => [])
    expect(command).to have_received(:list).with(json: true)
  end

  it "removes a bundle by its id, and prints the row as an action document" do
    run("remove", "team")
    expect(command).to have_received(:remove).with("team", dry_run: false, json: false)
    expect(out.string).to eq("")

    run("remove", "team", "--json")
    expect(JSON.parse(out.string)).to include("action" => "bundle remove", "status" => "ok", "results" => [include("outcome" => "removed", "id" => "team")], "summary" => {"removed" => 1})
  end

  it "gives a removal's dry run its own status" do
    allow(command).to receive(:remove).and_return(removed.merge("dry_run" => true))

    run("remove", "--dry-run", "team", "--json")

    expect(command).to have_received(:remove).with("team", dry_run: true, json: true)
    expect(JSON.parse(out.string)).to include("status" => "dry_run", "results" => [include("outcome" => "removed", "dry_run" => true)])
  end

  it "refuses a missing id, an extra argument and a flag of another verb" do
    expect { run("remove") }.to raise_error(Workspace::UsageError, /needs the ID/)
    expect { run("remove", "a", "b") }.to raise_error(Workspace::UsageError, /Unexpected argument: b/)
    expect { run("list", "team") }.to raise_error(Workspace::UsageError, /Unexpected argument: team/)
    expect { run("remove", "team", "--yes") }.to raise_error(Workspace::UsageError, /--yes does not apply to 'bundle remove'/)
    expect { run("--dry-run") }.to raise_error(Workspace::UsageError, /--dry-run does not apply to 'bundle list'/)
    expect(command).not_to have_received(:remove)
    expect(command).not_to have_received(:list)
  end

  it "prints its overview and the verb's page on request" do
    run("--help")
    expect(out.string).to include("Usage: workspace bundle install SOURCE", "Subcommands:")

    run("install", "--help")
    expect(out.string).to include("Skills, agents and plays are text you trust")
    expect(command).not_to have_received(:install)
  end

  it "says so when no command was wired" do
    expect { run("install", "./team", bundle_command: nil) }.to raise_error(Workspace::Error, /not available/)
  end
end
