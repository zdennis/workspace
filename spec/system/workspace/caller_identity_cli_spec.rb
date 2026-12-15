require "spec_helper"
require "tmpdir"
require "fileutils"
require "rbconfig"

# Runs bin/workspace through OrphanSpawn, so the coding agent that runs rspec is never an ancestor:
# argv0 "claude" is a fake agent parent, no argv0 a plain shell.
RSpec.describe "workspace workflow resume and cancel by caller", :real_caller do
  let(:run_id) { "wr_2611010900caller" }

  around do |example|
    Dir.mktmpdir("t11-caller") do |dir|
      saved = ENV.to_h
      begin
        @home = File.realpath(dir)
        ENV.replace("HOME" => @home, "PATH" => saved.fetch("PATH"))
        example.run
      ensure
        ENV.replace(saved)
      end
    end
  end

  def config = Workspace::Config.new

  # A single step stopped for a person: a resume with no pane runs the step's checks and ends the run, with no tmux.
  def seed_stopped_run
    store = Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir, id_generator: -> { run_id })
    store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan", "worktree" => @home, "artifacts_dir" => @home, "inputs" => {},
      "definition" => {"max_attempts" => 3, "steps" => [{"id" => "plan", "produces" => []}]},
      "reason" => {"code" => "needs_person", "message" => "stopped for a person"},
      "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-01-01T00:00:00Z"}]}})
  end

  def workspace(*args, argv0: nil)
    env = {"HOME" => @home, "TMUX_PANE" => "%99", "BUNDLE_GEMFILE" => File.join(PROJECT_ROOT, "Gemfile")}
    OrphanSpawn.capture([RbConfig.ruby, File.join(PROJECT_ROOT, "bin", "workspace"), *args], env: env, chdir: @home, argv0: argv0, timeout: 60)
  end

  def stored_run
    path = [config.workflow_runs_dir, config.workflow_archive_dir].map { |dir| File.join(dir, "#{run_id}.json") }.find { |each| File.exist?(each) }
    JSON.parse(File.read(path))
  end

  def events(type)
    path = [config.workflow_runs_dir, config.workflow_archive_dir].map { |dir| File.join(dir, "#{run_id}.events.jsonl") }.find { |each| File.exist?(each) }
    return [] unless path

    File.readlines(path).map { |line| JSON.parse(line) }.select { |each| each["type"] == type }
  end

  it "records an agent with the pane when a coding agent is the parent process" do
    seed_stopped_run

    result = workspace("workflow", "resume", run_id, argv0: "claude")

    expect(result.exitstatus).to eq(0), result.stderr
    expect(events("run_resumed").last).to include("actor" => "agent", "via" => include("kind" => "claude", "pane" => "%99"))
  end

  it "records a person with no via when the caller is a plain shell" do
    seed_stopped_run

    result = workspace("workflow", "resume", run_id)

    expect(result.exitstatus).to eq(0), result.stderr
    expect(events("run_resumed").last).to include("actor" => "person", "via" => nil)
  end

  it "refuses an agent's cancel without --reason, and stores the reason when it gives one" do
    seed_stopped_run

    refused = workspace("workflow", "cancel", run_id, argv0: "claude")

    expect(refused.exitstatus).to eq(1)
    expect(refused.stderr).to include("workflow cancel from an agent needs --reason TEXT")
    expect(stored_run["state"]).to eq("running")
    expect(events("run_cancelled")).to be_empty

    cancelled = workspace("workflow", "cancel", run_id, "--reason", "the plan changed", argv0: "claude")

    expect(cancelled.exitstatus).to eq(0), cancelled.stderr
    expect(stored_run).to include("state" => "cancelled", "cancel_reason" => "the plan changed")
    expect(events("run_cancelled").last).to include("actor" => "agent", "reason" => "the plan changed")
  end
end
