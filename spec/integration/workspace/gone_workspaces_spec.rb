require "spec_helper"
require "tmpdir"
require "fileutils"

# The judge over real stores, configs and worktree names; only git and tmux are doubles.
RSpec.describe Workspace::GoneWorkspaces, "over real files" do
  let(:base) { File.realpath(Dir.mktmpdir("ws-gone", "/tmp")) }
  let(:repo) { File.dirname(mkdir("src/app/.git")) }
  let(:worktrees) { {} }
  let(:config) { Workspace::Config.new }
  let(:git) do
    instance_double(Workspace::Git).tap do |double|
      allow(double).to receive(:sanitize_for_filesystem) { |name| name }
      allow(double).to receive(:checkout_layout) { |path| layout(path) }
      allow(double).to receive(:list_worktrees) { |repo:, strict:| [repo, *worktrees[repo]] }
    end
  end
  let(:inbox_for) { ->(name) { Workspace::InboxStore.new(path: config.inbox_path("workspace", name)) } }
  let(:ask_store_for) { ->(name) { Workspace::AskStore.new(path: config.ask_state_path(name)) } }
  let(:queue_store_for) do
    lambda do |name|
      Workspace::WorkQueueStore.new(path: config.work_queue_path(name), workspace: name,
        history: Workspace::WorkQueueHistory.new(path: config.work_queue_history_path(name)))
    end
  end
  let(:judge) do
    described_class.new(config: config, project_config: project_config, tmux: instance_double(Workspace::Tmux, session_workspaces: []),
      worktree_names: -> { Workspace::WorktreeNames.new(catalog: Workspace::ProjectCatalog.new(project_config: project_config, git: git), git: git) },
      state: Workspace::State.new(config: config, event_log: Workspace::EventLog.new(config: config)),
      run_store: Workspace::WorkflowRunStore.new(dir: config.workflow_runs_dir, archive_dir: config.workflow_archive_dir),
      rename_journal: Workspace::RenameJournal.new(config: config), lock_holder: instance_double(Workspace::LockHolder),
      inbox_for: inbox_for, ask_store_for: ask_store_for, queue_store_for: queue_store_for)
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

  before { configure("app", repo) }

  def mkdir(path) = File.join(base, path).tap { |dir| FileUtils.mkdir_p(dir) }

  def project_config = Workspace::ProjectConfig.new(config: config, git: git, output: StringIO.new)

  def layout(path)
    return nil if path.include?("plain")
    {toplevel: path, common_dir: File.join(path, ".git"), linked: false, broken: false}
  end

  def configure(name, root)
    FileUtils.mkdir_p(config.tmuxinator_dir)
    File.write(config.config_path_for(name), "root: #{root}\n")
  end

  def tree
    Dir.glob("#{base}/**/*", File::FNM_DOTMATCH).sort.to_h { |path| [path, [File.lstat(path).mtime, (File.read(path) if File.file?(path))]] }
  end

  {
    "an inbox item" => ->(spec, name) { spec.inbox_for.call(name).add({"type" => "todo", "title" => "x"}) },
    "a queue item" => ->(spec, name) { spec.queue_store_for.call(name).add(kind: "workflow", spec: {}) }
  }.each do |what, open|
    context "with only #{what} open" do
      it "keeps `<repo>-<dir>` while its directory exists and finds it gone after" do
        dir = mkdir("src/app/.worktrees/feat")
        open.call(self, "app-feat")
        expect(judge.call).to match([have_attributes(name: "app-feat", status: "kept", reason: "directory_exists")])

        FileUtils.rmdir(dir)
        expect(judge.call).to match([have_attributes(name: "app-feat", status: "gone")])
      end

      it "keeps an adopted worktree of a bare name while its directory exists and finds it gone after" do
        mkdir("elsewhere/other")
        dir = mkdir("elsewhere/feat")
        worktrees[repo] = [dir]
        open.call(self, "feat")
        expect(judge.call).to match([have_attributes(name: "feat", status: "kept", reason: "directory_exists")])

        FileUtils.rmdir(dir)
        expect(judge.call).to match([have_attributes(name: "feat", status: "gone", path_unknown: false, paths: [dir])])
      end
    end
  end

  it "still judges a plain name while an unrelated config is stale" do
    configure("stale", File.join(base, "src/stale"))
    inbox_for.call("feat").add({"type" => "todo", "title" => "x"})

    expect(judge.call).to match([have_attributes(name: "feat", status: "gone", path_unknown: true)])
  end

  it "doesn't judge a plain name while a git project's worktrees can't be listed" do
    allow(git).to receive(:list_worktrees).and_raise(Workspace::Error, "git says no")
    inbox_for.call("feat").add({"type" => "todo", "title" => "x"})

    expect(judge.call).to match([have_attributes(status: "unjudged", reason: "worktrees_unreadable", message: include("git says no"))])
  end

  it "doesn't judge a worktree git lists on a volume that isn't mounted" do
    worktrees[repo] = ["/Volumes/ws-gone-spec/feat"]
    inbox_for.call("feat").add({"type" => "todo", "title" => "x"})

    expect(judge.call).to match([have_attributes(status: "unjudged", reason: "surroundings_missing")])
  end

  it "judges the others when one store is corrupt" do
    ask_store_for.call("bad").add(question: "q", default: "d")
    File.write(config.ask_state_path("bad"), "{oops")
    ask_store_for.call("good").add(question: "q", default: "d", worktree: File.join(repo, ".worktrees/good"))

    expect(judge.call).to match([
      have_attributes(name: "bad", status: "unjudged", reason: "store_unreadable"),
      have_attributes(name: "good", status: "gone", asks: 1)
    ])
  end

  it "adds and changes no file" do
    inbox_for.call("a").add({"type" => "todo", "title" => "x"})
    ask_store_for.call("b").add(question: "q", default: "d", worktree: File.join(repo, ".worktrees/b"))
    queue_store_for.call("c").add(kind: "workflow", spec: {})
    FileUtils.rm(Dir.glob("#{config.state_dir}/**/*.lock", File::FNM_DOTMATCH))
    before = tree

    expect(judge.call.map(&:status)).to eq(%w[gone gone gone])
    expect(tree).to eq(before)
  end
end
