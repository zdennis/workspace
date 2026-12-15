require "tmpdir"

RSpec.describe Workspace::Commands::Start, "with --queue and --enable-queue" do
  let(:tmpdir) { Dir.mktmpdir }
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:input) { StringIO.new }
  let(:git) { double("git", local_branch_names: [], branch_names: []) }
  let(:project_config) do
    double("project_config", existing_name: nil).tap { |pc| allow(pc).to receive(:settle_worktree_name) { |project, dir, _path| "#{project}.worktree-#{dir}" } }
  end
  let(:project_settings) { CLITestHelpers::FakeProjectSettings.new }
  let(:launch_command) { double("launch_command") }
  let(:lineage) { double("lineage", write_marker: nil, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "myproject", path: tmpdir, is_worktree: false)) }
  let(:name) { "myproject.worktree-proj-123" }
  let(:queue_dir) { Dir.mktmpdir }
  let(:stores) { {} }
  let(:ensurer) { double("ensurer", call: Workspace::Commands::EnsureAgent::Result.new(:started)) }
  let(:adapter) do
    Workspace::StartQueueAdapter.new(agent_ensurer: ensurer, store_factory: lambda { |workspace|
      stores[workspace] ||= Workspace::WorkQueueStore.new(
        path: File.join(queue_dir, "#{workspace}.json"),
        history: Workspace::WorkQueueHistory.new(path: File.join(queue_dir, "#{workspace}-history.jsonl"))
      )
    })
  end
  let(:caller_identity) { FixedCaller.person }
  subject(:command) do
    described_class.new(lineage: lineage, git: git, project_config: project_config, project_settings: project_settings,
      launch_command: launch_command, queue_adapter: adapter, caller_identity: caller_identity, output: output, error_output: error_output, input: input)
  end

  before do
    allow(git).to receive(:root).and_return(tmpdir)
    allow(git).to receive(:parse_start_input).with("PROJ-123").and_return({type: :jira_key, value: "PROJ-123"})
    allow(git).to receive(:sanitize_for_filesystem).with("PROJ-123").and_return("proj-123")
    allow(git).to receive(:worktree_exists?).and_return(false)
    allow(git).to receive(:find_worktree_by_branch).and_return(nil)
    allow(git).to receive(:branch_exists?).with("PROJ-123", repo: anything).and_return(true)
    allow(git).to receive(:create_worktree)
    allow(project_config).to receive(:create_worktree).and_return(name)
    allow(project_config).to receive(:check_agent_kind!)
    allow(launch_command).to receive(:call).and_return({exit_code: 0})
  end

  after do
    FileUtils.remove_entry(tmpdir)
    FileUtils.remove_entry(queue_dir)
  end

  def reset_output
    output.truncate(0)
    output.rewind
  end

  it "queues on the new workspace's own store file, not the cwd's, and enables it" do
    command.call("PROJ-123", queue: %w[rpiv], queue_inputs: {"task" => "t"}, enable_queue: true, json: true)

    expect(Dir.children(queue_dir)).to include("#{name}.json")
    snapshot = stores.fetch(name).snapshot
    expect(snapshot["enabled"]).to be(true)
    expect(snapshot["items"].map { |i| i["spec"] }).to eq([{"workflow" => "rpiv", "inputs" => {"task" => "t"}}])
    expect(ensurer).to have_received(:call).with(name: name, replace_stale: true)
  end

  it "records the person who ran start as the queued item's adder" do
    command.call("PROJ-123", queue: %w[rpiv], json: true)

    item = stores.fetch(name).snapshot["items"].first
    expect(item["added_by"]).to eq("person")
    expect(item["added_via"]).to be_nil
  end

  context "when an agent runs start" do
    let(:caller_identity) { FixedCaller.agent(kind: "claude", pane: "%7", session: "s1") }

    it "records the agent and its pane on the queued item" do
      command.call("PROJ-123", queue: %w[rpiv], json: true)

      item = stores.fetch(name).snapshot["items"].first
      expect(item["added_by"]).to eq("agent")
      expect(item["added_via"]).to eq({"kind" => "claude", "pane" => "%7", "session" => "s1"})
    end
  end

  it "warns that --enable-queue removed a queue's limits and then runs without them" do
    adapter.store_for(name).transaction { |q| q.set_limits(max_runs: 2, max_tokens: nil) }

    command.call("PROJ-123", no_launch: true, enable_queue: true, json: true)

    doc = JSON.parse(output.string)
    expect(stores.fetch(name).snapshot["limits"]).to be_nil
    expect(doc["queue"]["enabled"]).to be(true)
    expect(doc["warnings"].first).to include("at most 2 runs", "`workspace work-queue enable --max-runs N --name #{name}`")
  end

  it "does not warn for a queue without limits" do
    command.call("PROJ-123", no_launch: true, enable_queue: true, json: true)

    expect(JSON.parse(output.string)["warnings"]).to be_nil
  end

  it "reports the queue key in --json under --no-launch and launches nothing" do
    command.call("PROJ-123", no_launch: true, queue: %w[rpiv], json: true)

    doc = JSON.parse(output.string)
    expect(doc["queue"]["items"].map { |i| i["outcome"] }).to eq(%w[added])
    expect(launch_command).not_to have_received(:call)
  end

  it "dedupes on a second start of the same worktree" do
    command.call("PROJ-123", queue: %w[rpiv], json: true)
    reset_output
    command.call("PROJ-123", queue: %w[rpiv], json: true)

    expect(JSON.parse(output.string)["queue"]["items"].map { |i| i["outcome"] }).to eq(%w[unchanged])
    expect(stores.fetch(name).snapshot["items"].size).to eq(1)
  end

  it "warns under --no-launch when the daemon cannot start and keeps the queue enabled" do
    allow(ensurer).to receive(:call).and_return(Workspace::Commands::EnsureAgent::Result.new(:failed, "no socket"))

    command.call("PROJ-123", no_launch: true, enable_queue: true)

    expect(error_output.string).to match(/Warning: Could not start the agent daemon of '#{name}'/)
    expect(stores.fetch(name).snapshot["enabled"]).to be(true)
  end

  it "writes no queue file with --dry-run" do
    command.call("PROJ-123", queue: %w[rpiv], enable_queue: true, dry_run: true, json: true)

    expect(Dir.children(queue_dir)).to be_empty
    doc = JSON.parse(output.string)["queue"]
    expect(doc).to include("dry_run" => true, "enabled" => true)
    expect(doc["items"].map { |i| i["outcome"] }).to eq(%w[added])
  end

  it "shows unchanged for a --dry-run over an already-queued workspace, without changing the store" do
    command.call("PROJ-123", queue: %w[rpiv], json: true)
    queued_id = stores.fetch(name).snapshot["items"].first["id"]
    before_snapshot = stores.fetch(name).snapshot
    reset_output

    command.call("PROJ-123", queue: %w[rpiv bugfix], dry_run: true, json: true)

    items = JSON.parse(output.string)["queue"]["items"]
    expect(items.map { |i| i["outcome"] }).to eq(%w[unchanged added])
    expect(items.first["id"]).to eq(queued_id)
    expect(stores.fetch(name).snapshot).to eq(before_snapshot)
  end
end
