require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe Workspace::GoneWorkspaces do
  let(:base) { File.realpath(Dir.mktmpdir("ws-gone", "/tmp")) }
  let(:name) { "app.worktree-feat" }
  let(:repo) { File.dirname(mkdir("src/app/.git")) }
  let(:config) do
    instance_double(Workspace::Config, state_dir: File.join(base, "state"), inbox_dir: File.join(base, "state/.inbox"), tmuxinator_dir: mkdir("tmuxinator"),
      workflow_runs_dir: File.join(base, "state/.workflows/runs")).tap do |double|
      allow(double).to receive(:ask_state_path) { |name| File.join(base, "state", name, "asks.json") }
      allow(double).to receive(:work_queue_path) { |name| File.join(base, "state", name, "work-queue.json") }
      allow(double).to receive(:config_path_for) { |name| File.join(base, "tmuxinator", "workspace.#{name}.yml") }
    end
  end
  let(:project_config) do
    instance_double(Workspace::ProjectConfig).tap do |double|
      allow(double).to receive(:worktree_session_name) { |project, suffix| "#{project}.wt-#{suffix}".tr(".", "-") }
    end
  end
  let(:tmux) { instance_double(Workspace::Tmux, session_workspaces: []) }
  let(:state) { instance_double(Workspace::State, recorded_names: []) }
  let(:run_store) { instance_double(Workspace::WorkflowRunStore, unreadable: [], going: []) }
  let(:rename_journal) { instance_double(Workspace::RenameJournal, names: []) }
  let(:lock_holder) { instance_double(Workspace::LockHolder, holder_alive?: false) }
  let(:worktree_names) { instance_double(Workspace::WorktreeNames, lookup: found) }
  let(:factory) { double("worktree names factory", call: worktree_names) }
  let(:asks) { {} }
  let(:inbox) { {} }
  let(:queues) { {} }
  let(:judge) do
    described_class.new(config: config, project_config: project_config, worktree_names: factory, tmux: tmux, state: state,
      run_store: run_store, rename_journal: rename_journal, lock_holder: lock_holder,
      inbox_for: store(Workspace::InboxStore, inbox), ask_store_for: store(Workspace::AskStore, asks),
      queue_store_for: store(Workspace::WorkQueueStore, queues, empty: {"items" => []}))
  end

  after do
    FileUtils.chmod_R(0o700, base)
    FileUtils.remove_entry(base)
  end

  def mkdir(path) = File.join(base, path).tap { |dir| FileUtils.mkdir_p(dir) }

  def touch(path)
    FileUtils.mkdir_p(File.dirname(path))
    FileUtils.touch(path)
  end

  def found(present: [], missing: [], unread: nil)
    Workspace::WorktreeNames::Lookup.new(present: present, missing: missing, unread: unread)
  end

  # A factory of stores that answer from +data+, where an exception is raised instead.
  def store(type, data, empty: [])
    lambda do |name|
      value = data.fetch(name, empty)
      instance_double(type).tap do |double|
        value.is_a?(Exception) ? allow(double).to(receive(:peek).and_raise(value)) : allow(double).to(receive(:peek).and_return(value))
      end
    end
  end

  def ask(workspace = name, worktree: nil, status: "open")
    touch(config.ask_state_path(workspace))
    (asks[workspace] ||= []) << {"id" => "a", "status" => status, "worktree" => worktree}
  end

  def note(workspace = name, state: "open")
    touch(File.join(config.inbox_dir, "workspace", "#{workspace}.json"))
    (inbox[workspace] ||= []) << {"id" => "i", "state" => state}
  end

  def queue(workspace = name, state: "queued", **fields)
    touch(config.work_queue_path(workspace))
    (queues[workspace] ||= {"items" => []})["items"] << {"id" => "q", "state" => state}.merge(fields.transform_keys(&:to_s))
  end

  def stub_stat_error(path, error)
    allow(File).to receive(:stat).and_call_original
    allow(File).to receive(:stat).with(path).and_raise(error)
  end

  def verdict = judge.call.fetch(0)

  describe "which workspaces are judged" do
    it "judges every one with an open question, inbox item or queue item, by name, with its counts" do
      ask("c")
      ask("c", status: "answered")
      note("b")
      note("b", state: "snoozed")
      note("b", state: "done")
      %w[queued starting active held].each { |item| queue("a", state: item) }

      expect(judge.call.map(&:to_h)).to match([
        a_hash_including(name: "a", status: "gone", inbox: 0, asks: 0, queue: 4),
        a_hash_including(name: "b", status: "gone", inbox: 2, asks: 0, queue: 0),
        a_hash_including(name: "c", status: "gone", inbox: 0, asks: 1, queue: 0)
      ])
    end

    it "makes no shared read when nothing is open" do
      ask(status: "withdrawn")
      note(state: "done")
      touch(config.work_queue_path(name))

      expect(judge.call).to eq([])
      [[state, :recorded_names], [tmux, :session_workspaces], [run_store, :going], [rename_journal, :names], [factory, :call]]
        .each { |collaborator, read| expect(collaborator).not_to have_received(read) }
    end

    it "judges a name filed in two cases once, under one verdict" do
      ask("App.worktree-Feat")
      note("app.worktree-feat")

      expect(judge.call.size).to eq(1)
    end

    it "leaves out other directories, project queues and project inboxes" do
      mkdir("state/backups/tmuxinator")
      touch(File.join(base, "state/projects/app/work-queue.json"))
      touch(File.join(config.inbox_dir, "project", "app-1.json"))
      touch(File.join(config.inbox_dir, "global.json"))

      expect(judge.call).to eq([])
    end

    it "judges only the given names, in any case" do
      ask("one")
      ask("two")

      expect(judge.call(names: ["TWO", "three"]).map(&:name)).to eq(["two"])
      expect(judge.call(names: [])).to eq([])
    end

    it "reads everything again on each call" do
      ask
      expect(verdict.status).to eq("gone")

      allow(worktree_names).to receive(:lookup).and_return(found(present: [repo]))
      expect(verdict.status).to eq("kept")
      expect(factory).to have_received(:call).twice
    end
  end

  describe "a store of its own that can't be read" do
    it "leaves only that workspace unjudged, with the counts that could be read" do
      touch(config.ask_state_path(name))
      asks[name] = Workspace::Error.new("corrupt questions")
      note
      queue("other")

      expect(judge.call).to match([
        have_attributes(name: name, status: "unjudged", reason: "store_unreadable", message: "corrupt questions", inbox: 1, asks: 0),
        have_attributes(name: "other", status: "gone")
      ])
    end

    it "is enough to be judged, whichever store it is" do
      touch(config.ask_state_path("a"))
      touch(config.work_queue_path("b"))
      touch(File.join(config.inbox_dir, "workspace", "c.json"))
      asks["a"] = Workspace::Error.new("bad")
      queues["b"] = Errno::EACCES.new("b")
      inbox["c"] = ArgumentError.new("bad")

      expect(judge.call.map(&:reason)).to eq(["store_unreadable"] * 3)
    end
  end

  describe "a shared read that fails" do
    before do
      ask("one")
      note("two")
    end

    def expect_all_unjudged(reason, message)
      expect(judge.call).to contain_exactly(
        have_attributes(name: "one", status: "unjudged", reason: reason, message: include(message), asks: 1),
        have_attributes(name: "two", status: "unjudged", reason: reason, message: include(message), inbox: 1)
      )
    end

    it "leaves every workspace unjudged when the config directory is missing" do
      FileUtils.rmdir(config.tmuxinator_dir)
      expect_all_unjudged("configs_unreadable", "No such file or directory")
    end

    it "leaves every workspace unjudged when the config directory can't be read" do
      File.chmod(0o000, config.tmuxinator_dir)
      expect_all_unjudged("configs_unreadable", "Permission denied")
    end

    it "leaves every workspace unjudged when the state can't be read" do
      allow(state).to receive(:recorded_names).and_raise(Workspace::Error, "bad state")
      expect_all_unjudged("state_unreadable", "bad state")
    end

    it "leaves every workspace unjudged when tmux fails or isn't installed" do
      allow(tmux).to receive(:session_workspaces).and_raise(Workspace::Error, "tmux timed out")
      expect_all_unjudged("tmux_unreadable", "tmux timed out")

      allow(tmux).to receive(:session_workspaces).and_raise(Errno::ENOENT, "tmux")
      expect_all_unjudged("tmux_unreadable", "tmux")
    end

    [0o000, 0o444].each do |mode|
      it "leaves every workspace unjudged when the runs directory has mode #{mode.to_s(8)}" do
        FileUtils.mkdir_p(config.workflow_runs_dir)
        File.chmod(mode, config.workflow_runs_dir)
        expect_all_unjudged("runs_unreadable", "Permission denied")
      end
    end

    it "leaves every workspace unjudged when a run file can't be read" do
      FileUtils.mkdir_p(config.workflow_runs_dir)
      allow(run_store).to receive(:unreadable).and_return(["/runs/wr_1.json"])
      expect_all_unjudged("runs_unreadable", "/runs/wr_1.json")
    end

    it "leaves every workspace unjudged when a rename journal can't be read" do
      allow(rename_journal).to receive(:names).and_raise(Workspace::Error, "bad journal")
      expect_all_unjudged("renames_unreadable", "bad journal")
    end

    it "leaves every workspace unjudged when the worktree names can't be built" do
      allow(factory).to receive(:call).and_raise(Errno::EACCES, "projects")
      expect_all_unjudged("worktrees_unreadable", "projects")
    end
  end

  describe "a workspace that is known" do
    before { ask }

    it "is kept for its config, in any case" do
      touch(config.config_path_for("App.worktree-FEAT"))
      expect(verdict).to have_attributes(status: "kept", reason: "configured")
    end

    it "is kept for a config the disk finds under another spelling of the name" do
      ask
      allow(File).to receive(:exist?).and_call_original
      allow(File).to receive(:exist?).with(config.config_path_for(name)).and_return(true)
      expect(verdict).to have_attributes(status: "kept", reason: "configured")
    end

    it "is kept for its config when its name looks like a template's" do
      asks.clear
      note("project-mail-template")
      touch(config.config_path_for("project-mail-template"))

      expect(judge.call(names: ["project-mail-template"])).to match([have_attributes(status: "kept", reason: "configured")])
    end

    it "is kept for a state entry" do
      allow(state).to receive(:recorded_names).and_return([name.upcase])
      expect(verdict).to have_attributes(status: "kept", reason: "state_recorded")
    end

    it "is kept for a going run" do
      FileUtils.mkdir_p(config.workflow_runs_dir)
      allow(run_store).to receive(:going).and_return([instance_double(Workspace::WorkflowRun, workspace: name)])
      expect(verdict).to have_attributes(status: "kept", reason: "run_going")
    end

    {
      "that records it" => ["renamed-by-hand", "App.worktree-feat"],
      "of its own name, as tmux stores it" => ["app_worktree-feat", nil],
      "named as its config would name it" => ["app-wt-feat", nil]
    }.each do |what, session|
      it "is kept for a live session #{what}" do
        allow(tmux).to receive(:session_workspaces).and_return([["other", nil], session])
        expect(verdict).to have_attributes(status: "kept", reason: "session_live", message: include(session.first))
      end
    end

    it "isn't kept for what belongs to others" do
      FileUtils.mkdir_p(config.workflow_runs_dir)
      touch(config.config_path_for("app"))
      allow(state).to receive(:recorded_names).and_return(["app"])
      allow(tmux).to receive(:session_workspaces).and_return([["app", "app"], ["app-wt-feat-2", nil]])
      allow(run_store).to receive(:going).and_return([instance_double(Workspace::WorkflowRun, workspace: "app")])

      expect(verdict.status).to eq("gone")
    end
  end

  describe "a workspace something is happening to" do
    it "is unjudged while a rename journal names it" do
      ask
      allow(rename_journal).to receive(:names).and_return(["other", name.upcase])
      expect(verdict).to have_attributes(status: "unjudged", reason: "rename_in_progress")
    end

    it "is gone even while its daemon answers, as a daemon can outlive its workspace" do
      ask
      allow(config).to receive(:agent_running?).with(name).and_return(true)
      expect(verdict).to have_attributes(status: "gone", reason: "no_trace")
    end

    it "is unjudged while the process starting a queue item is alive" do
      queue(state: "starting", claimed_by: {"pid" => 42, "started" => "then"})
      allow(lock_holder).to receive(:holder_alive?).with(pid: 42, started: "then").and_return(true)
      expect(verdict).to have_attributes(status: "unjudged", reason: "item_starting")
    end

    it "is judged when the process that was starting an item is gone or unknown" do
      queue("a", state: "starting", claimed_by: {"pid" => 42, "started" => "then"})
      queue("b", state: "starting", claimed_by: nil)
      expect(judge.call.map(&:status)).to eq(%w[gone gone])
    end

    it "is unjudged when the processes can't be read, and the others are judged" do
      queue("a", state: "starting", claimed_by: {"pid" => 42})
      queue("b")
      allow(lock_holder).to receive(:holder_alive?).and_raise(Workspace::Error, "ps failed")
      expect(judge.call).to match([have_attributes(status: "unjudged", reason: "check_failed", message: "ps failed"), have_attributes(status: "gone")])
    end
  end

  describe "the directories its questions name" do
    it "keeps it when one exists, even from a closed question" do
      note
      ask(worktree: File.join(base, "elsewhere/gone"))
      ask(worktree: mkdir("elsewhere/feat"), status: "answered")

      expect(verdict).to have_attributes(status: "kept", reason: "directory_exists", message: include("elsewhere/feat"))
    end

    it "keeps it when the root in .worktrees of a deleted subdirectory exists" do
      ask(worktree: File.join(mkdir("src/app/.worktrees/feat"), "demo/deep"))
      expect(verdict).to have_attributes(status: "kept", reason: "directory_exists")
    end

    it "keeps it when a deleted subdirectory was in a linked worktree elsewhere" do
      File.write(File.join(mkdir("elsewhere/feat"), ".git"), "gitdir: x")
      ask(worktree: File.join(base, "elsewhere/feat/demo/deep"))
      expect(verdict).to have_attributes(status: "kept", reason: "directory_exists", message: include("elsewhere/feat exists"))
    end

    it "doesn't keep it for the main checkout" do
      ask(worktree: File.join(repo, ".worktrees/feat/demo"))
      expect(verdict).to have_attributes(status: "gone", path_unknown: false, paths: [File.join(repo, ".worktrees/feat/demo")])
    end

    it "doesn't keep it for a main checkout that is itself a linked worktree or a submodule" do
      FileUtils.rmdir(File.join(repo, ".git"))
      File.write(File.join(repo, ".git"), "gitdir: x")
      ask(worktree: File.join(repo, ".worktrees/feat/demo"))
      expect(verdict).to have_attributes(status: "gone")
    end

    it "is unjudged when one can't be read" do
      dir = mkdir("elsewhere/feat")
      ask(worktree: dir)
      stub_stat_error(dir, Errno::EACCES)
      expect(verdict).to have_attributes(status: "unjudged", reason: "check_failed", message: include("Permission denied"))
    end

    it "is unjudged when one is a link to nowhere" do
      link = File.join(base, "feat")
      File.symlink(File.join(base, "unmounted"), link)
      ask(worktree: link)
      expect(verdict).to have_attributes(status: "unjudged", reason: "check_failed", message: include(link))
    end

    ["relative/dir", "", 7, "/nul\0byte"].each do |odd|
      it "is unjudged when one is #{odd.inspect}, and the others are judged" do
        ask("a", worktree: odd)
        ask("b")
        expect(judge.call).to match([have_attributes(status: "unjudged", reason: "check_failed"), have_attributes(status: "gone")])
      end
    end
  end

  describe "the directories the projects have" do
    it "keeps it when one could carry its name" do
      note
      allow(worktree_names).to receive(:lookup).with(name).and_return(found(present: [repo], unread: "something else"))
      expect(verdict).to have_attributes(status: "kept", reason: "directory_exists", paths: [repo])
    end

    it "is unjudged when a failed read could hide one, even with a question's directory deleted" do
      ask(worktree: File.join(repo, ".worktrees/feat"))
      allow(worktree_names).to receive(:lookup).and_return(found(unread: "git says no"))
      expect(verdict).to have_attributes(status: "unjudged", reason: "worktrees_unreadable", message: "git says no")
    end

    it "is unjudged when the lookup itself fails, and the others are judged" do
      note("a")
      note("b")
      allow(worktree_names).to receive(:lookup).with("a").and_raise(Errno::EIO, "disk")
      expect(judge.call.map(&:status)).to eq(%w[unjudged gone])
    end
  end

  %w[state state/.inbox/workspace].each do |dir|
    it "raises rather than find nothing open when #{dir} can't be listed" do
      ask
      note
      FileUtils.chmod(0o000, File.join(base, dir))

      expect { judge.call }.to raise_error(Workspace::Error, /the open records can't be listed: Permission denied/)
    end
  end

  describe "the surroundings of a missing directory" do
    def expect_unjudged
      expect(verdict).to have_attributes(status: "unjudged", reason: "surroundings_missing")
    end

    it "leaves it unjudged when the repository of one in .worktrees is missing" do
      ask(worktree: File.join(base, "src/lost/.worktrees/feat"))
      expect_unjudged
    end

    it "leaves it unjudged when the parent of one elsewhere is missing" do
      ask(worktree: File.join(base, "lost/feat"))
      expect_unjudged
    end

    it "leaves it unjudged when the parent is empty, as a mount point with nothing mounted is" do
      mkdir("mnt")
      ask(worktree: File.join(base, "mnt/feat"))
      expect_unjudged
    end

    it "leaves it unjudged when the repository of one in .worktrees is an empty directory" do
      mkdir("mnt/app")
      ask(worktree: File.join(base, "mnt/app/.worktrees/feat"))
      expect_unjudged
    end

    it "leaves it unjudged when one git lists is on a volume that isn't mounted, with no question" do
      note
      allow(worktree_names).to receive(:lookup).and_return(found(missing: ["/Volumes/ws-gone-spec/trees/feat"]))
      expect_unjudged
    end

    it "leaves it unjudged when the directory was a volume of its own" do
      ask(worktree: "/Volumes/ws-gone-spec")
      expect_unjudged
    end

    it "leaves it unjudged when .worktrees is a link to nowhere" do
      File.symlink(File.join(base, "unmounted"), File.join(repo, ".worktrees"))
      ask(worktree: File.join(repo, ".worktrees/feat"))
      expect(verdict).to have_attributes(status: "unjudged", reason: "check_failed", message: include(".worktrees links to"))
    end

    it "checks every path, not only the first" do
      ask(worktree: File.join(repo, ".worktrees/feat"))
      ask(worktree: File.join(base, "lost/feat"))
      expect_unjudged
    end

    it "covers a path inside another of its paths by the outer one" do
      mkdir("elsewhere/other")
      ask(worktree: File.join(base, "elsewhere/feat/demo/deep"))
      ask(worktree: File.join(base, "elsewhere/feat"))
      expect(verdict.status).to eq("gone")
    end
  end

  describe "a gone workspace" do
    it "says its path is unknown when nothing named one" do
      queue
      expect(verdict).to have_attributes(status: "gone", reason: "no_trace", path_unknown: true, paths: [])
    end

    it "gives the paths its questions and the projects named" do
      mkdir("elsewhere/other")
      question = File.join(repo, ".worktrees/feat")
      listed = File.join(base, "elsewhere/feat")
      ask(worktree: question)
      allow(worktree_names).to receive(:lookup).and_return(found(missing: [listed, question]))

      expect(verdict).to have_attributes(status: "gone", path_unknown: false, paths: [question, listed])
    end
  end

  it "judges the others when a file name isn't valid UTF-8" do
    ask("b")
    allow(Workspace::InboxStore).to receive(:scope_files).and_return([{label: "workspace:a\xff", path: "x"}])
    inbox["a\xff"] = [{"state" => "open"}]
    touch(config.config_path_for("other"))

    expect(judge.call).to match([have_attributes(status: "unjudged", reason: "check_failed"), have_attributes(name: "b", status: "gone")])
  end

  it "answers frozen values" do
    ask
    result = judge.call

    expect([result, result.first, result.first.paths]).to all(be_frozen)
  end
end
