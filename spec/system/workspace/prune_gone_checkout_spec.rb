require "spec_helper"
require "stringio"
require "tmpdir"

# The ways out `prune` offers for a workspace whose directory is gone, run as printed through the real CLI in a
# throwaway HOME. git is asked for the branch of the missing directory, so this is in the system tier.
RSpec.describe "the work queue of a workspace whose directory is gone" do
  around do |example|
    Dir.mktmpdir("wspg", "/tmp") do |dir|
      home = File.realpath(dir)
      saved = %w[HOME XDG_CONFIG_HOME XDG_STATE_HOME].to_h { |key| [key, ENV[key]] }
      ENV["HOME"] = home
      ENV["XDG_CONFIG_HOME"] = File.join(home, ".config")
      ENV["XDG_STATE_HOME"] = File.join(home, "state")
      example.run
    ensure
      saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end
  end

  let(:name) { "app.worktree-fix" }
  let(:config) { Workspace::Config.new }
  let(:queue) { Workspace::WorkQueueStore.new(path: config.work_queue_path(name), history: Workspace::WorkQueueHistory.new(path: config.work_queue_history_path(name)), workspace: name) }
  let(:runs) { Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir, id_generator: -> { "wr_2612140900gone" }) }
  let(:item) { queue.add(kind: "workflow", spec: {"workflow" => "rpiv"})[1]["id"] }

  before do
    FileUtils.mkdir_p(config.tmuxinator_dir)
    File.write(config.config_path_for(name), "name: #{name}\nroot: #{File.join(ENV["HOME"], "gone")}\n")
  end

  def run_cli(*args)
    out = StringIO.new
    err = StringIO.new
    cli = Workspace.build_cli(output: out, error_output: err, input: StringIO.new, tmux: FakeTmux.new, exit_handler: FakeExitHandler, env: {})
    status = begin
      cli.run(args)
      0
    rescue FakeSystemExit => e
      e.status
    end
    [status, JSON.parse(out.string)]
  end

  def claim(id) = queue.transaction { |q| q.claim_next(claimed_by: {"pid" => 1, "started" => "long ago"}, where: ->(each) { each["id"] == id })["claim"] }

  def start_run
    token = claim(item)
    run_id = runs.create("workflow" => "rpiv", "state" => "running", "workspace" => name, "worktree" => File.join(ENV["HOME"], "gone"), "current" => "build", "definition" => {"steps" => [{"id" => "build", "title" => "Build"}]},
      "steps" => {"build" => {"state" => "running", "attempts" => [{"n" => 1}]}})["id"]
    queue.transaction { |q| q.record_run(item, claim: token, run_id: run_id) }
    run_id
  end

  def prune = run_cli("prune", "--json", "--name", name).last["results"].first

  it "lets the offered cancel end a run that is going, after which prune goes ahead" do
    run_id = start_run
    row = prune
    expect(row).to include("outcome" => "skipped_queued", "reason" => "directory_gone")
    action = row["next_actions"].first
    expect(row["message"]).to include("workspace #{[action["action"], *action["args"]].join(" ")}\n")

    status, document = run_cli(*action["action"].split, *action["args"], "--json")

    expect([status, document["status"]]).to eq([0, "ok"])
    expect(runs.run(run_id).state).to eq("cancelled")
    expect(prune["outcome"]).to eq("removed")
  end

  it "refuses cancel --and-continue, which needs a branch for its pass, before it cancels anything" do
    run_id = start_run

    expect(run_cli("work-queue", "cancel", "--name", name, "--and-continue", "--json").first).to eq(1)
    expect(runs.run(run_id).state).to eq("running")
    expect(queue.find(item)["state"]).to eq("active")
  end

  it "offers no pass for an item whose start died, as none can run there, and says what ends it" do
    claim(item)

    row = prune

    expect(row).to include("outcome" => "skipped_queued", "next_actions" => [])
    expect(row["message"]).to include("only --force takes it out of the queue, as no pass can run in this checkout", "\nRerun with --force --name #{name}:")
    expect(row["message"]).not_to include("advance", "To clear the way")
  end
end
