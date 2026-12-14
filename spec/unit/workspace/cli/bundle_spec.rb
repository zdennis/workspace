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
  let(:command) { instance_double(Workspace::Commands::Bundle, install: row) }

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

  it "prints its overview with no verb, and the verb's page on request" do
    run
    expect(out.string).to include("Usage: workspace bundle install SOURCE", "Subcommands:")

    run("install", "--help")
    expect(out.string).to include("Skills, agents and plays are text you trust")
    expect(command).not_to have_received(:install)
  end

  it "says so when no command was wired" do
    expect { run("install", "./team", bundle_command: nil) }.to raise_error(Workspace::Error, /not available/)
  end
end
