require "spec_helper"
require "tmpdir"
require "fileutils"

# The command over the real judge, stores, event log, locks and digest; only git and tmux are fakes.
RSpec.describe Workspace::Commands::CleanupLeftovers, "over real stores, event log and digest" do
  let(:base) { File.realpath(Dir.mktmpdir("ws-left", "/tmp")) }
  let(:repo) { File.join(base, "src/app") }
  let(:gone) { "app.worktree-gone" }
  let(:live) { "app.worktree-live" }
  let(:live_dir) { File.join(repo, ".worktrees/live") }
  let(:config) { Workspace::Config.new }
  let(:event_log) { Workspace::EventLog.new(config: config) }
  let(:state) { Workspace::State.new(config: config, event_log: event_log) }
  let(:run_store) { Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir) }
  let(:tmux) { FakeTmux.new }
  let(:git) do
    instance_double(Workspace::Git, checkout_layout: {toplevel: repo, common_dir: File.join(repo, ".git"), linked: false, broken: false}).tap do |double|
      allow(double).to receive(:sanitize_for_filesystem) { |name| name }
      allow(double).to receive(:list_worktrees) { [repo] }
    end
  end
  let(:inbox_for) { ->(name) { Workspace::InboxStore.new(path: config.inbox_path("workspace", name), scope: "workspace:#{name}") } }
  let(:ask_store_for) { ->(name) { Workspace::AskStore.new(path: config.ask_state_path(name)) } }
  let(:queue_store_for) do
    lambda do |name|
      Workspace::WorkQueueStore.new(path: config.work_queue_path(name), workspace: name, event_log: event_log,
        history: Workspace::WorkQueueHistory.new(path: config.work_queue_history_path(name)))
    end
  end
  let(:command) do
    judge = Workspace::GoneWorkspaces.new(config: config, project_config: project_config, tmux: tmux, state: state, run_store: run_store,
      worktree_names: -> { Workspace::WorktreeNames.new(catalog: catalog, git: git) },
      rename_journal: Workspace::RenameJournal.new(config: config), lock_holder: instance_double(Workspace::LockHolder),
      inbox_for: inbox_for, ask_store_for: ask_store_for, queue_store_for: queue_store_for)
    leftovers = Workspace::WorkspaceLeftovers.new(inbox_for: inbox_for, ask_store_for: ask_store_for, queue_store_for: queue_store_for, event_log: event_log)
    locks = Workspace::NameMigration.new(config: config, project_config: project_config, tmux: tmux, state: state, event_log: event_log,
      project_catalog_factory: -> { catalog })
    described_class.new(judge: judge, leftovers: leftovers, locks: locks, output: StringIO.new, input: StringIO.new)
  end

  around do |example|
    saved = ENV.to_h.slice("HOME", "XDG_STATE_HOME")
    ENV["HOME"] = base
    ENV.delete("XDG_STATE_HOME")
    example.run
  ensure
    ENV.delete("XDG_STATE_HOME")
    ENV.update(saved)
    FileUtils.remove_entry(base)
  end

  before do
    FileUtils.mkdir_p([live_dir, config.tmuxinator_dir])
    configure("app", repo)
    configure(live, live_dir)
    [gone, live].each { |name| leave_open(name) }
  end

  def project_config = Workspace::ProjectConfig.new(config: config, git: git, output: StringIO.new)

  def catalog = Workspace::ProjectCatalog.new(project_config: project_config, git: git)

  def configure(name, root)
    File.write(config.config_path_for(name), "root: #{root}\n")
  end

  # Two questions, an open and a snoozed inbox item, a held and a queued queue item, and a paused queue.
  def leave_open(name)
    2.times { |n| ask_store_for.call(name).add(question: "q#{n}?", default: "d") }
    scope = {"kind" => "workspace", "key" => name, "name" => name}
    inbox = inbox_for.call(name)
    inbox.add({"type" => "todo", "title" => "open", "scope" => scope})
    later = inbox.add({"type" => "todo", "title" => "later", "scope" => scope})
    inbox.transition(later["id"], to: "snoozed", snooze_until: (Time.now + 86_400).utc.iso8601)
    queue_store_for.call(name).transaction do |queue|
      2.times { queue.add(kind: "workflow", spec: {"workflow" => "rpiv"}) }
      claimed = queue.claim_next(claimed_by: {"pid" => 1, "started" => "then"})
      queue.record_run(claimed["id"], claim: claimed["claim"], run_id: "wr_1")
      queue.hold(claimed["id"], reason: "run_failed")
      queue.pause("item_failed")
    end
  end

  def files_of(name)
    paths = Dir.glob(["#{config.state_dir}/#{name}/**/*", "#{config.inbox_dir}/workspace/#{name}.*"], File::FNM_DOTMATCH)
    paths.select { |path| File.file?(path) }.sort.to_h { |path| [path, [File.mtime(path), File.binread(path)]] }
  end

  def events = File.readlines(config.event_log_file).map { |line| JSON.parse(line) }

  def digest(store: File.join(config.digest_dir, "situations.json"))
    reads = Workspace::DigestReads.new(config: config, run_store: run_store,
      inbox_store_factory: ->(path:, scope:) { Workspace::InboxStore.new(path: path, scope: scope) },
      ask_store_factory: ->(path) { Workspace::AskStore.new(path: path) }, queue_store_factory: queue_store_for)
    output = StringIO.new
    Workspace::Commands::DigestCommand.new(store: Workspace::DigestStore.new(path: store), fold: Workspace::DigestFold.new, reads: reads, local_reads: reads,
      stream_factory: -> { Workspace::EventStream.new(lifecycle_path: config.event_log_file, hook_dir: config.hook_events_dir) }, output: output).call(json: true)
    JSON.parse(output.string)["situations"].select { |situation| situation["state"] == "open" }
      .group_by { |situation| situation["workspace"] }.transform_values { |list| list.map { |situation| situation["class"] }.tally }
  end

  it "closes every record of the gone workspace and none of the one that exists" do
    before = files_of(live)

    result = command.call(force: true)

    expect(result).to have_attributes(kept: 1, declined: false,
      rows: [have_attributes(name: gone, outcome: "closed", asks: 2, inbox: 2, queue: 2)])
    expect(ask_store_for.call(gone).peek.map { |ask| ask["status"] }).to eq(%w[withdrawn withdrawn])
    expect(inbox_for.call(gone).peek).to match([include("title" => "open"), include("title" => "later")])
      .and all(include("state" => "done", "done_reason" => "workspace_gone", "resolved_by" => {"kind" => "workspace_gone"}, "snooze_until" => nil))
    expect(queue_store_for.call(gone).peek).to include("items" => [], "paused" => nil)
    expect(queue_store_for.call(gone).history.entries.map { |entry| entry.values_at("outcome", "reason") }).to eq([%w[cancelled workspace_gone]] * 2)
    expect(files_of(live)).to eq(before)
    expect(before.keys.map { |path| File.basename(path) }).to include("asks.json", "work-queue.json", "#{live}.json")
  end

  it "records one event for each record it closes, and none for the workspace that exists" do
    asks = ask_store_for.call(gone).peek.map { |ask| ask["id"] }
    inbox = inbox_for.call(gone).peek.map { |item| item["id"] }
    queue = queue_store_for.call(gone).peek["items"].map { |item| item["id"] }
    earlier = events.size

    command.call(force: true)

    written = events.drop(earlier)
    ids = written.group_by { |event| event["type"] }.transform_values { |list| list.filter_map { |event| event.dig("data", "id") } }
    expect(ids).to match("ask_withdrawn" => match_array(asks), "inbox_changed" => match_array(inbox),
      "work_queue_item_finished" => match_array(queue), "work_queue_resumed" => [])
    expect(written.map { |event| event["project"] }.uniq).to eq([gone])
    expect(written.select { |event| event["type"] == "work_queue_item_finished" }.map { |event| event["data"] })
      .to all(include("outcome" => "cancelled", "reason" => "workspace_gone"))
  end

  it "takes the closed records out of the digest, by its events and by a full read alike" do
    counts = {"default" => 2, "fyi" => 1, "progress" => 1, "stuck" => 2}
    expect(digest).to eq(gone => counts, live => counts)

    command.call(force: true)

    expect(digest).to eq(live => counts)
    expect(digest(store: File.join(base, "fresh.json"))).to eq(live => counts)
  end

  it "closes the other workspace too once its directory and config are gone" do
    FileUtils.rm_r(live_dir)
    File.delete(config.config_path_for(live))

    expect(command.call(force: true)).to have_attributes(kept: 0,
      rows: [gone, live].map { |name| have_attributes(name: name, outcome: "closed", asks: 2, inbox: 2, queue: 2) })
    expect(digest).to be_empty
  end
end
