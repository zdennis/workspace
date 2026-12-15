require "tmpdir"

RSpec.describe Workspace::Commands::Start, "queue step" do
  let(:tmpdir) { Dir.mktmpdir }
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:name) { "myproject.worktree-proj-123" }
  let(:worktree_path) { File.join(tmpdir, ".worktrees", "proj-123") }
  let(:calls) { [] }
  let(:lineage) { double("lineage", write_marker: nil, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "myproject", path: tmpdir, is_worktree: false)) }
  let(:git) { double("git", local_branch_names: [], branch_names: []) }
  let(:project_config) do
    double("project_config", existing_name: nil, check_agent_kind!: nil).tap do |pc|
      allow(pc).to receive(:settle_worktree_name) { |project, dir, _path| "#{project}.worktree-#{dir}" }
      allow(pc).to receive(:create_worktree).and_return(name)
    end
  end
  let(:launch_command) { double("launch_command", call: {exit_code: 0}) }

  # Records every transaction and the `add`/`set_enabled` calls made inside it.
  let(:queue_double) do
    double("queue").tap do |q|
      allow(q).to receive(:add) do |**opts|
        calls << [:add, opts]
        add_result.call(opts)
      end
      allow(q).to receive(:limits) { @limits_gone ? nil : stored_limits }
      allow(q).to receive(:set_enabled) do |value|
        calls << [:set_enabled, value]
        @limits_gone = true if enable_drops_limits
        true
      end
    end
  end
  let(:stored_limits) { nil }
  let(:enable_drops_limits) { true }
  let(:add_result) { ->(opts) { [:added, {"id" => "item-#{opts[:spec]["workflow"]}"}, 1] } }
  let(:existing_items) { [] }
  let(:store) do
    double("store").tap do |s|
      allow(s).to receive(:snapshot) { {"items" => existing_items} }
      allow(s).to receive(:transaction) do |&block|
        calls << [:transaction]
        block.call(queue_double)
      end
    end
  end
  let(:ensurer_result) { Workspace::Commands::EnsureAgent::Result.new(:started) }
  let(:ensurer) do
    double("ensurer").tap do |e|
      allow(e).to receive(:call) do |**opts|
        calls << [:ensure, opts]
        ensurer_result
      end
    end
  end
  let(:adapter) do
    double("adapter", agent_ensurer: ensurer).tap do |a|
      allow(a).to receive(:store_for) do |workspace|
        calls << [:store_for, workspace]
        store
      end
    end
  end
  let(:queue_adapter) { adapter }

  subject(:command) do
    described_class.new(lineage: lineage, git: git, project_config: project_config,
      project_settings: CLITestHelpers::FakeProjectSettings.new, launch_command: launch_command,
      queue_adapter: queue_adapter, output: output, error_output: error_output, input: StringIO.new)
  end

  before do
    allow(git).to receive(:root).and_return(tmpdir)
    allow(git).to receive(:parse_start_input).with("PROJ-123").and_return({type: :jira_key, value: "PROJ-123"})
    allow(git).to receive(:sanitize_for_filesystem).with("PROJ-123").and_return("proj-123")
    allow(git).to receive(:worktree_exists?).and_return(false)
    allow(git).to receive(:find_worktree_by_branch).and_return(nil)
    allow(git).to receive(:branch_exists?).with("PROJ-123", repo: anything).and_return(true)
    allow(git).to receive(:create_worktree)
  end

  after { FileUtils.remove_entry(tmpdir) }

  def start(**options)
    JSON.parse(capture_json { command.call("PROJ-123", no_launch: true, json: true, **options) })
  end

  def capture_json
    yield
    output.string
  end

  def added_calls
    calls.select { |c| c.first == :add }.map(&:last)
  end

  it "adds one workflow spec per id with the shared inputs and no ref" do
    start(queue: %w[rpiv bugfix], queue_inputs: {"task" => "x"})

    expect(added_calls.map { |o| o[:spec] }).to eq([
      {"workflow" => "rpiv", "inputs" => {"task" => "x"}},
      {"workflow" => "bugfix", "inputs" => {"task" => "x"}}
    ])
    expect(added_calls.map { |o| o[:spec].key?("ref") }).to eq([false, false])
    expect(added_calls.map { |o| o[:kind] }).to eq(%w[workflow workflow])
  end

  it "uses empty inputs when none are given" do
    start(queue: %w[rpiv])

    expect(added_calls.first[:spec]).to eq({"workflow" => "rpiv", "inputs" => {}})
  end

  it "keys each add on the new worktree path and the workflow id, in one transaction on the new workspace's store" do
    start(queue: %w[rpiv bugfix])

    expect(added_calls.map { |o| o[:dedupe_key] }).to eq(["start-queue:#{worktree_path}:rpiv", "start-queue:#{worktree_path}:bugfix"])
    expect(calls.count { |c| c.first == :transaction }).to eq(1)
    expect(calls.first).to eq([:store_for, name])
  end

  it "reports added and unchanged outcomes in the json queue key" do
    allow(queue_double).to receive(:add) do |**opts|
      (opts[:spec]["workflow"] == "rpiv") ? [:added, {"id" => "a1"}, 1] : [:unchanged, {"id" => "b2"}, 2]
    end

    queue = start(queue: %w[rpiv bugfix])["queue"]

    expect(queue["items"]).to eq([
      {"workflow" => "rpiv", "outcome" => "added", "id" => "a1", "position" => 1},
      {"workflow" => "bugfix", "outcome" => "unchanged", "id" => "b2", "position" => 2}
    ])
    expect(queue["enabled"]).to be_nil
  end

  it "adds, then enables in a separate transaction, then ensures the daemon" do
    queue = start(queue: %w[rpiv], enable_queue: true)["queue"]

    expect(calls.map(&:first)).to eq(%i[store_for transaction add store_for transaction set_enabled ensure])
    expect(calls.last).to eq([:ensure, {name: name, replace_stale: true}])
    expect(queue["enabled"]).to be(true)
  end

  it "only enables with --enable-queue and no --queue" do
    queue = start(enable_queue: true)["queue"]

    expect(added_calls).to be_empty
    expect(calls).to include([:set_enabled, true], [:ensure, {name: name, replace_stale: true}])
    expect(queue).to include("items" => [], "enabled" => true)
  end

  it "writes nothing with --dry-run and reports what would happen" do
    queue = start(queue: %w[rpiv bugfix], enable_queue: true, dry_run: true)["queue"]

    expect(calls.map(&:first)).to eq([:store_for])
    expect(queue["dry_run"]).to be(true)
    expect(queue["items"].map { |i| i["outcome"] }).to eq(%w[added added])
    expect(queue["enabled"]).to be(true)
  end

  context "with --dry-run and one spec already queued" do
    let(:existing_items) { [{"id" => "old1", "dedupe_key" => "start-queue:#{worktree_path}:rpiv"}] }

    it "reports unchanged with that item's id and added for the rest" do
      queue = start(queue: %w[rpiv bugfix], dry_run: true)["queue"]

      expect(queue["items"]).to eq([
        {"workflow" => "rpiv", "outcome" => "unchanged", "id" => "old1"},
        {"workflow" => "bugfix", "outcome" => "added"}
      ])
      expect(calls.map(&:first)).to eq([:store_for])
    end

    it "says Would leave queued for the queued one and Would queue for the rest" do
      command.call("PROJ-123", no_launch: true, queue: %w[rpiv bugfix], dry_run: true)

      expect(output.string).to include("Would leave queued workflow rpiv")
      expect(output.string).to include("Would queue workflow bugfix")
    end
  end

  context "with --dry-run and an unreadable store" do
    before { allow(store).to receive(:snapshot).and_raise(Workspace::Error, "unreadable") }

    it "fails every item with the error and opens no transaction" do
      queue = start(queue: %w[rpiv bugfix], dry_run: true)["queue"]

      expect(queue["items"].map { |i| i["outcome"] }).to eq(%w[failed failed])
      expect(queue["items"].map { |i| i["error"] }).to eq(%w[unreadable unreadable])
      expect(calls.map(&:first)).not_to include(:transaction)
    end
  end

  it "leaves enabled nil and calls no ensurer with --dry-run and --queue only" do
    queue = start(queue: %w[rpiv], dry_run: true)["queue"]

    expect(queue["enabled"]).to be_nil
    expect(calls.map(&:first)).not_to include(:ensure, :set_enabled)
  end

  it "makes no queue key and touches nothing when neither flag is given" do
    json = start

    expect(json).not_to have_key("queue")
    expect(calls).to be_empty
  end

  it "does nothing when built without a queue adapter" do
    adapterless = described_class.new(lineage: lineage, git: git, project_config: project_config,
      project_settings: CLITestHelpers::FakeProjectSettings.new, launch_command: launch_command, output: output, error_output: error_output, input: StringIO.new)

    adapterless.call("PROJ-123", no_launch: true, json: true, queue: %w[rpiv])

    expect(JSON.parse(output.string)).not_to have_key("queue")
  end

  context "when an add fails" do
    let(:add_result) do
      lambda do |opts|
        raise Workspace::Error.new("full", code: "queue_full") if opts[:spec]["workflow"] == "rpiv"
        [:added, {"id" => "ok1"}, 1]
      end
    end

    it "marks that item failed, still adds the rest, warns and keeps starting (json)" do
      json = start(queue: %w[rpiv bugfix])

      expect(json["ok"]).to be(true)
      expect(json["queue"]["items"].map { |i| i["outcome"] }).to eq(%w[failed added])
      expect(json["queue"]["items"].first).to include("error" => "full", "code" => "queue_full")
      expect(json["warnings"]).to include(/Could not queue workflow rpiv .*full/)
    end

    it "prints a Warning line on stderr without json" do
      command.call("PROJ-123", no_launch: true, queue: %w[rpiv])

      expect(error_output.string).to match(/Warning: Could not queue workflow rpiv .*full/)
    end
  end

  context "when the store cannot be read" do
    before { allow(store).to receive(:transaction).and_raise(Workspace::Error, "unreadable") }

    it "fails every item and warns" do
      json = start(queue: %w[rpiv bugfix])

      expect(json["queue"]["items"].map { |i| i["outcome"] }).to eq(%w[failed failed])
      expect(json["warnings"].size).to eq(2)
    end

    it "marks the queue not enabled with --enable-queue" do
      json = start(enable_queue: true)

      expect(json["queue"]["enabled"]).to be(false)
      expect(json["warnings"]).to include(/Could not enable the queue.*unreadable/)
    end
  end

  context "when the queue had limits that turning it on removes" do
    let(:stored_limits) { {"max_runs" => 3, "max_tokens" => 90_000, "set_at" => "t", "runs" => []} }

    it "warns in json with the old limits and the command, and still enables" do
      json = start(enable_queue: true)

      expect(json["queue"]["enabled"]).to be(true)
      expect(json["warnings"].size).to eq(1)
      expect(json["warnings"].first).to include("at most 3 runs", "at most 90000 tokens", "removed them")
      expect(json["warnings"].first).to include("`workspace work-queue enable --max-runs N --max-tokens N --name #{name}`")
      expect(json["queue"]["warnings"]).to eq(json["warnings"])
    end

    it "prints a Warning line without json" do
      command.call("PROJ-123", no_launch: true, enable_queue: true)

      expect(error_output.string).to match(/Warning: The queue of .* had limits/)
    end

    it "reads nothing with --dry-run" do
      json = start(enable_queue: true, dry_run: true)

      expect(json["warnings"]).to be_nil
    end

    it "adds the daemon warning to the limits warning" do
      allow(ensurer).to receive(:call).and_return(Workspace::Commands::EnsureAgent::Result.new(:failed, "no socket"))

      json = start(enable_queue: true)

      expect(json["queue"]["warnings"].size).to eq(2)
      expect(json["warnings"].size).to eq(2)
    end
  end

  context "when the queue is already on and keeps its limits" do
    let(:stored_limits) { {"max_runs" => 3, "max_tokens" => nil, "set_at" => "t", "runs" => []} }
    let(:enable_drops_limits) { false }

    it "does not warn" do
      json = start(enable_queue: true)

      expect(json["warnings"]).to be_nil
    end
  end

  it "says when it restarted a stale daemon" do
    allow(ensurer).to receive(:call).and_return(Workspace::Commands::EnsureAgent::Result.new(:replaced, "0.229.0 -> 0.255.0", "0.229.0", "0.255.0"))

    command.call("PROJ-123", no_launch: true, enable_queue: true)

    expect(output.string).to include("Restarted the agent daemon for #{name} (0.229.0 -> 0.255.0)\n")
  end

  it "says when it left a busy stale daemon" do
    allow(ensurer).to receive(:call).and_return(Workspace::Commands::EnsureAgent::Result.new(:running, "left running: busy (typing)", "0.229.0", nil, "it is busy (typing)"))

    command.call("PROJ-123", no_launch: true, enable_queue: true)

    expect(output.string).to include("Left the agent daemon for #{name} on 0.229.0: it is busy (typing)\n")
  end

  context "when the daemon cannot start" do
    let(:ensurer_result) { Workspace::Commands::EnsureAgent::Result.new(:failed, "no socket") }

    it "stays enabled and carries a warning" do
      queue = start(enable_queue: true)

      expect(queue["queue"]["enabled"]).to be(true)
      expect(queue["queue"]["warnings"].first).to include("no socket")
      expect(queue["warnings"].first).to include("Could not start the agent daemon")
    end

    it "names the pipeline config when the ensurer reports invalid_config" do
      allow(ensurer).to receive(:call).and_return(Workspace::Commands::EnsureAgent::Result.new(:invalid_config))

      json = start(enable_queue: true)

      expect(json["queue"]["warnings"].first).to include("pipeline config can't be used")
      expect(json["warnings"].first).to include("pipeline config can't be used")
    end

    it "turns an ensurer that raises SystemCallError into the failed-ensurer warning" do
      allow(ensurer).to receive(:call).and_raise(Errno::ENOENT, "gone")

      json = start(enable_queue: true)

      expect(json["queue"]["enabled"]).to be(true)
      expect(json["warnings"].first).to include("Could not start the agent daemon", "gone")
    end

    it "treats an ensurer that raises as a warning too" do
      allow(ensurer).to receive(:call).and_raise(Workspace::Error, "boom")

      queue = start(enable_queue: true)

      expect(queue["queue"]["enabled"]).to be(true)
      expect(queue["warnings"].first).to include("boom")
    end
  end

  it "prints human lines without json" do
    command.call("PROJ-123", no_launch: true, queue: %w[rpiv], enable_queue: true)

    expect(output.string).to include("Queued workflow rpiv on #{name}", "Enabled the queue of #{name}")
  end
end
