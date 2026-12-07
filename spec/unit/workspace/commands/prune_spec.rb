require "tmpdir"

RSpec.describe Workspace::Commands::Prune do
  let(:fake_pull_requests_class) do
    Struct.new(:usable_answer, :table) do
      def usable? = usable_answer.call

      def status_for(branch, root) = table.fetch([branch, root])
    end
  end

  let(:tmpdir) { Dir.mktmpdir }
  let(:config) { Workspace::Config.new(workspace_dir: tmpdir) }
  let(:state_file) { File.join(tmpdir, "state.json") }
  let(:event_log_file) { File.join(tmpdir, "events.jsonl") }
  let(:state) do
    allow(config).to receive(:state_file).and_return(state_file)
    allow(config).to receive(:event_log_file).and_return(event_log_file)
    event_log = Workspace::EventLog.new(config: config)
    CountingState.new(config: config, event_log: event_log)
  end
  let(:output) { StringIO.new }
  let(:input) { StringIO.new }
  let(:git) { instance_double(Workspace::Git) }
  let(:project_config) { instance_double(Workspace::ProjectConfig) }
  let(:project_settings) { instance_double(Workspace::ProjectSettings) }
  let(:stop_command) { instance_double(Workspace::Commands::Stop) }
  let(:gh_usable) { true }
  let(:pr_table) { {} }
  let(:locks) { nil }
  let(:leftovers) { nil }

  subject(:command) do
    described_class.new(
      state: state,
      project_config: project_config,
      project_settings: project_settings,
      git: git,
      stop_command: stop_command,
      event_log: state.event_log,
      pull_requests: fake_pull_requests_class.new(-> { gh_usable }, pr_table),
      locks: locks,
      leftovers: leftovers,
      output: output,
      input: input
    )
  end

  after { FileUtils.remove_entry(tmpdir) }

  # Helpers to create a fake worktree directory
  def make_worktree_dir(path)
    FileUtils.mkdir_p(path)
    File.write(File.join(path, ".git"), "gitdir: /some/repo/.git/worktrees/#{File.basename(path)}\n")
  end

  describe "#call" do
    context "when there are no available projects and state is empty" do
      before do
        allow(project_config).to receive(:available_projects).and_return([])
      end

      it "prints no candidates message and returns empty array" do
        result = command.call
        expect(result).to eq([])
        expect(output.string).to include("No projects eligible for pruning found.")
      end
    end

    context "when project root is nil (no config root)" do
      before do
        allow(project_config).to receive(:available_projects).and_return(["myproject"])
        allow(project_config).to receive(:project_root_for).with("myproject").and_return(nil)
      end

      it "skips the project and returns empty array" do
        result = command.call
        expect(result).to eq([])
        expect(output.string).to include("No projects eligible for pruning found.")
      end
    end

    context "when project root is configured but the directory no longer exists" do
      let(:project_root) { File.join(tmpdir, "gone-dir") }

      before do
        allow(project_config).to receive(:available_projects).and_return(["gone-dir"])
        allow(project_config).to receive(:project_root_for).with("gone-dir").and_return(project_root)
        # directory is NOT created — it's gone

        input.string = "y\n"
        input.rewind
      end

      it "marks the project eligible and includes it in the candidates" do
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
        allow(project_config).to receive(:remove).with("gone-dir")
        allow(project_settings).to receive(:remove).with("gone-dir")

        result = command.call
        expect(result).to include("gone-dir")
        expect(output.string).to include("eligible (directory gone)")
        expect(output.string).to include("(directory gone)")
        expect(output.string).to include("Pruned 1 project(s).")
      end

      context "with the startup locks" do
        let(:locks) { RecordingStartupLocks.new }

        it "deletes the config inside the workspace's startup lock, so template apply never writes it back" do
          held_at_remove = nil
          allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
          allow(project_config).to receive(:remove).with("gone-dir") { held_at_remove = locks.held }
          allow(project_settings).to receive(:remove).with("gone-dir")

          command.call

          expect(held_at_remove).to eq("gone-dir")
        end
      end

      it "does not call remove_worktree since the directory is already gone" do
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
        allow(project_config).to receive(:remove).with("gone-dir")
        allow(project_settings).to receive(:remove).with("gone-dir")
        expect(git).not_to receive(:remove_worktree)

        command.call
      end
    end

    context "when project root exists but is not a linked worktree" do
      let(:project_root) { File.join(tmpdir, "mainrepo") }

      before do
        FileUtils.mkdir_p(project_root)
        # .git is a directory (main worktree), not a file
        FileUtils.mkdir_p(File.join(project_root, ".git"))

        allow(project_config).to receive(:available_projects).and_return(["mainrepo"])
        allow(project_config).to receive(:project_root_for).with("mainrepo").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(false)
      end

      it "skips the project and returns empty array" do
        result = command.call
        expect(result).to eq([])
        expect(output.string).to include("No projects eligible for pruning found.")
      end
    end

    context "when project is a linked worktree with no associated PR" do
      let(:project_root) { File.join(tmpdir, "wt-no-pr") }

      before do
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-no-pr"])
        allow(project_config).to receive(:project_root_for).with("wt-no-pr").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/no-pr")
        pr_table[["feature/no-pr", project_root]] = nil
      end

      it "skips the project" do
        result = command.call
        expect(result).to eq([])
        expect(output.string).to include("No projects eligible for pruning found.")
      end
    end

    context "when project is a linked worktree with an OPEN PR" do
      let(:project_root) { File.join(tmpdir, "wt-open") }

      before do
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-open"])
        allow(project_config).to receive(:project_root_for).with("wt-open").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/open")
        pr_table[["feature/open", project_root]] = {number: 42, url: "https://github.com/org/repo/pull/42", state: "OPEN"}
      end

      it "skips the project" do
        result = command.call
        expect(result).to eq([])
        expect(output.string).to include("No projects eligible for pruning found.")
      end
    end

    context "when project is a linked worktree with a CLOSED PR" do
      let(:project_root) { File.join(tmpdir, "wt-closed") }

      before do
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-closed"])
        allow(project_config).to receive(:project_root_for).with("wt-closed").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/closed")
        pr_table[["feature/closed", project_root]] = {number: 10, url: "https://github.com/org/repo/pull/10", state: "CLOSED"}
      end

      it "includes the project as a candidate" do
        input.string = "y\n"
        input.rewind
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
        allow(project_config).to receive(:remove).with("wt-closed")
        allow(project_settings).to receive(:remove).with("wt-closed")

        result = command.call
        expect(result).to include("wt-closed")
        expect(output.string).to include("wt-closed")
        expect(output.string).to include("CLOSED")
      end
    end

    context "when project is a linked worktree with a MERGED PR" do
      let(:project_root) { File.join(tmpdir, "wt-merged") }

      before do
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-merged"])
        allow(project_config).to receive(:project_root_for).with("wt-merged").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/merged")
        pr_table[["feature/merged", project_root]] = {number: 20, url: "https://github.com/org/repo/pull/20", state: "MERGED"}
      end

      it "includes the project as a candidate" do
        input.string = "y\n"
        input.rewind
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
        allow(project_config).to receive(:remove).with("wt-merged")
        allow(project_settings).to receive(:remove).with("wt-merged")

        result = command.call
        expect(result).to include("wt-merged")
        expect(output.string).to include("wt-merged")
        expect(output.string).to include("MERGED")
      end
    end

    context "with --dry-run" do
      let(:project_root) { File.join(tmpdir, "wt-dry") }

      before do
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-dry"])
        allow(project_config).to receive(:project_root_for).with("wt-dry").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/dry")
        pr_table[["feature/dry", project_root]] = {number: 5, url: "https://github.com/org/repo/pull/5", state: "MERGED"}
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(true)
        allow(git).to receive(:unsaved_work).with(project_root).and_return(nil)
      end

      it "reports a candidate with unsaved work as skipped and leaves it out of the result" do
        allow(git).to receive(:unsaved_work).with(project_root).and_return({changed_files: 2, unpushed_commits: 0, branch: "feature/dry"})
        expect(git).not_to receive(:remove_worktree)

        result = command.call(dry_run: true)

        expect(result).to eq([])
        expect(output.string).to include("Skipped wt-dry: 2 changed file(s)")
      end

      it "does not check for unsaved work with --force" do
        expect(git).not_to receive(:unsaved_work)

        expect(command.call(dry_run: true, force: true)).to eq(["wt-dry"])
      end

      it "prints the table and dry-run notice without removing anything" do
        result = command.call(dry_run: true)

        expect(result).to eq(["wt-dry"])
        expect(output.string).to include("wt-dry")
        expect(output.string).to include("(dry run — no changes made)")
        expect(output.string).not_to include("Pruned")
      end

      it "does not call remove methods" do
        expect(git).not_to receive(:remove_worktree)
        expect(project_config).not_to receive(:remove)
        expect(project_settings).not_to receive(:remove)

        command.call(dry_run: true)
      end
    end

    context "without flags, when user confirms with 'y'" do
      let(:project_root) { File.join(tmpdir, "wt-confirm") }

      before do
        state["wt-confirm"] = {"iterm_window_id" => 1}
        state.save

        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-confirm"])
        allow(project_config).to receive(:project_root_for).with("wt-confirm").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/confirm")
        pr_table[["feature/confirm", project_root]] = {number: 7, url: "https://github.com/org/repo/pull/7", state: "CLOSED"}

        input.string = "y\n"
        input.rewind
      end

      it "kills the live session, removes worktree, config, settings, and state entry" do
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(true)
        expect(stop_command).to receive(:call).with(["wt-confirm"], session_names: {}, socket_arguments: {})
        expect(git).to receive(:remove_worktree).with(project_root, force: false)
        expect(project_config).to receive(:remove).with("wt-confirm")
        expect(project_settings).to receive(:remove).with("wt-confirm")

        result = command.call
        expect(result).to eq(["wt-confirm"])
        expect(output.string).to include("Pruned 1 project(s).")

        state.load
        expect(state["wt-confirm"]).to be_nil
      end

      it "records worktree_finished with outcome pruned and a single state_removed" do
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(true)
        allow(git).to receive(:remove_worktree)
        allow(project_config).to receive(:remove)
        allow(project_settings).to receive(:remove)
        expect(stop_command).to receive(:call).with(["wt-confirm"], session_names: {}, socket_arguments: {}) { state.delete("wt-confirm") }

        command.call

        events = state.event_log.events.select { |e| e["project"] == "wt-confirm" }
        finished = events.select { |e| e["type"] == "worktree_finished" }
        expect(finished.map { |e| e["data"] }).to eq([{"workspace" => "wt-confirm", "outcome" => "pruned"}])
        expect(events.count { |e| e["type"] == "state_removed" }).to eq(1)
      end
    end

    context "when project has a closed PR but no active session in state" do
      let(:project_root) { File.join(tmpdir, "wt-nosession") }

      before do
        # project is in available_projects but NOT in state (never launched)
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-nosession"])
        allow(project_config).to receive(:project_root_for).with("wt-nosession").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/nosession")
        pr_table[["feature/nosession", project_root]] = {number: 99, url: "https://github.com/org/repo/pull/99", state: "MERGED"}

        input.string = "y\n"
        input.rewind
      end

      it "does not call stop_command when project has no active session" do
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
        allow(project_config).to receive(:remove).with("wt-nosession")
        allow(project_settings).to receive(:remove).with("wt-nosession")
        expect(stop_command).not_to receive(:call)

        result = command.call
        expect(result).to eq(["wt-nosession"])
      end

      it "records worktree_finished but no state_removed for a project that was never in state" do
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
        allow(project_config).to receive(:remove)
        allow(project_settings).to receive(:remove)

        command.call

        types = state.event_log.events.select { |e| e["project"] == "wt-nosession" }.map { |e| e["type"] }
        expect(types).to eq(["worktree_finished"])
      end
    end

    context "without flags, when user enters 'n'" do
      let(:project_root) { File.join(tmpdir, "wt-cancel") }

      before do
        state["wt-cancel"] = {"iterm_window_id" => 2}
        state.save

        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-cancel"])
        allow(project_config).to receive(:project_root_for).with("wt-cancel").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/cancel")
        pr_table[["feature/cancel", project_root]] = {number: 8, url: "https://github.com/org/repo/pull/8", state: "CLOSED"}

        input.string = "n\n"
        input.rewind
      end

      context "when input is off" do
        let(:input) { Workspace::PromptInput.new(StringIO.new, no_input: true) }

        it "refuses with confirmation_required and offers --force" do
          expect { command.call }.to raise_error(Workspace::Error) { |e|
            expect(e.code).to eq("confirmation_required")
            expect(e.retry).to eq({"flags" => ["--force"], "destructive" => true})
          }
        end
      end

      it "prints Cancelled and leaves state unchanged" do
        result = command.call
        expect(result).to eq([])
        expect(output.string).to include("Cancelled.")

        state.load
        expect(state["wt-cancel"]).not_to be_nil
      end
    end

    context "with --force" do
      let(:project_root) { File.join(tmpdir, "wt-force") }

      before do
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-force"])
        allow(project_config).to receive(:project_root_for).with("wt-force").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/force")
        pr_table[["feature/force", project_root]] = {number: 9, url: "https://github.com/org/repo/pull/9", state: "MERGED"}
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
        allow(project_config).to receive(:remove).with("wt-force")
        allow(project_settings).to receive(:remove).with("wt-force")
      end

      it "removes without prompting" do
        result = command.call(force: true)

        expect(result).to eq(["wt-force"])
        expect(output.string).to include("Pruned 1 project(s).")
        expect(output.string).not_to include("[y/N]")
      end
    end

    context "when gh is unavailable" do
      let(:project_root) { File.join(tmpdir, "wt-nogh") }
      let(:gh_usable) { false }

      before do
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-nogh"])
        allow(project_config).to receive(:project_root_for).with("wt-nogh").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/nogh")
      end

      it "emits a warning and skips all projects" do
        result = command.call
        expect(result).to eq([])
        expect(output.string).to include("Warning:")
        expect(output.string).to include("`gh` is not authenticated")
        expect(output.string).to include("No projects eligible for pruning found.")
      end
    end

    context "with a state-only entry (no tmuxinator config) that has a closed PR" do
      let(:project_root) { File.join(tmpdir, "wt-state-only") }

      before do
        state["wt-state-only"] = {"iterm_window_id" => 3}
        state.save

        make_worktree_dir(project_root)
        # available_projects returns nothing — project only in state
        allow(project_config).to receive(:available_projects).and_return([])
        allow(project_config).to receive(:project_root_for).with("wt-state-only").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/state-only")
        pr_table[["feature/state-only", project_root]] = {number: 11, url: "https://github.com/org/repo/pull/11", state: "CLOSED"}

        input.string = "y\n"
        input.rewind
      end

      it "includes the project as a candidate, kills the session, and removes it" do
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
        allow(project_config).to receive(:remove).with("wt-state-only")
        allow(project_settings).to receive(:remove).with("wt-state-only")
        expect(stop_command).to receive(:call).with(["wt-state-only"], session_names: {}, socket_arguments: {})

        result = command.call
        expect(result).to include("wt-state-only")
        expect(output.string).to include("Pruned 1 project(s).")
      end
    end

    context "with a config-only project (not in state) that has a closed PR" do
      let(:project_root) { File.join(tmpdir, "wt-config-only") }

      before do
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-config-only"])
        allow(project_config).to receive(:project_root_for).with("wt-config-only").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/config-only")
        pr_table[["feature/config-only", project_root]] = {number: 12, url: "https://github.com/org/repo/pull/12", state: "CLOSED"}

        input.string = "y\n"
        input.rewind
      end

      it "includes the project and removes it" do
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
        allow(project_config).to receive(:remove).with("wt-config-only")
        allow(project_settings).to receive(:remove).with("wt-config-only")

        result = command.call
        expect(result).to include("wt-config-only")
      end
    end

    context "when the worktree path is already gone during remove_candidate" do
      let(:project_root) { File.join(tmpdir, "wt-gone") }

      before do
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-gone"])
        allow(project_config).to receive(:project_root_for).with("wt-gone").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/gone")
        pr_table[["feature/gone", project_root]] = {number: 13, url: "https://github.com/org/repo/pull/13", state: "MERGED"}
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
        allow(project_config).to receive(:remove).with("wt-gone")
        allow(project_settings).to receive(:remove).with("wt-gone")

        input.string = "y\n"
        input.rewind
      end

      it "does not call remove_worktree when worktree path is already gone" do
        expect(git).not_to receive(:remove_worktree)

        result = command.call
        expect(result).to eq(["wt-gone"])
      end
    end

    context "when a candidate has unsaved work" do
      let(:project_root) { File.join(tmpdir, "wt-unsaved") }

      before do
        make_worktree_dir(project_root)
        allow(project_config).to receive(:available_projects).and_return(["wt-unsaved"])
        allow(project_config).to receive(:project_root_for).with("wt-unsaved").and_return(project_root)
        allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
        allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/unsaved")
        pr_table[["feature/unsaved", project_root]] = {number: 14, url: "https://github.com/org/repo/pull/14", state: "MERGED"}
        allow(git).to receive(:worktree_exists?).with(project_root).and_return(true)

        input.string = "y\n"
        input.rewind
      end

      it "skips it, reports why, keeps pruning others, and raises so the CLI exits nonzero" do
        unsaved = {changed_files: 1, unpushed_commits: 3, branch: "feature/unsaved"}
        allow(git).to receive(:remove_worktree).with(project_root, force: false)
          .and_raise(Workspace::UnsavedWorkError.new("unsaved", unsaved: unsaved))
        expect(project_config).not_to receive(:remove).with("wt-unsaved")
        expect(stop_command).not_to receive(:call)

        expect { command.call }.to raise_error(Workspace::Error, /1 project\(s\) were skipped: wt-unsaved/)
        expect(output.string).to include("Skipped wt-unsaved")
        expect(output.string).to include("1 changed file(s) and 3 unpushed commit(s) on feature/unsaved")
        expect(output.string).to include("Pruned 0 project(s).")
        expect(state.event_log.events.map { |e| e["type"] }).not_to include("worktree_finished")
      end

      it "skips a candidate whose removal git refuses, with git's reason, still saves state, and raises" do
        allow(git).to receive(:remove_worktree).with(project_root, force: false)
          .and_raise(Workspace::Error, "Error removing worktree: cannot remove a locked working tree")

        expect { command.call }.to raise_error(Workspace::Error, /1 project\(s\) were skipped/)
        expect(state.save_count).to eq(1)
        expect(output.string).to include("Skipped wt-unsaved: Error removing worktree: cannot remove a locked working tree")
        expect(output.string).to include("Skipped 1: wt-unsaved.")
      end

      it "removes it anyway with --force" do
        allow(git).to receive(:remove_worktree)
        allow(project_config).to receive(:remove).with("wt-unsaved")
        allow(project_settings).to receive(:remove).with("wt-unsaved")

        result = command.call(force: true)
        expect(result).to eq(["wt-unsaved"])
      end
    end
  end

  describe "#call_structured" do
    let(:clean_root) { File.join(tmpdir, "wt-clean") }
    let(:dirty_root) { File.join(tmpdir, "wt-dirty") }
    let(:gone_root) { File.join(tmpdir, "wt-gone") }

    before do
      make_worktree_dir(clean_root)
      make_worktree_dir(dirty_root)
      allow(project_config).to receive(:available_projects).and_return(%w[wt-clean wt-dirty wt-gone])
      allow(project_config).to receive(:project_root_for).with("wt-clean").and_return(clean_root)
      allow(project_config).to receive(:project_root_for).with("wt-dirty").and_return(dirty_root)
      allow(project_config).to receive(:project_root_for).with("wt-gone").and_return(gone_root)
      allow(git).to receive(:linked_worktree?).and_return(true)
      allow(git).to receive(:worktree_branch).with(clean_root).and_return("clean")
      allow(git).to receive(:worktree_branch).with(dirty_root).and_return("dirty")
      pr_table[["clean", clean_root]] = {number: 1, url: "u1", state: "MERGED"}
      pr_table[["dirty", dirty_root]] = {number: 2, url: "u2", state: "CLOSED"}
      allow(git).to receive(:worktree_exists?).and_return(true)
      allow(git).to receive(:worktree_exists?).with(gone_root).and_return(false)
      allow(git).to receive(:remove_worktree)
      allow(git).to receive(:unsaved_work).and_return(nil)
      allow(project_config).to receive(:remove)
      allow(project_settings).to receive(:remove)
    end

    def row(rows, name) = rows.find { |r| r["name"] == name }

    it "removes every candidate without reading input and reports a row each" do
      rows = command.call_structured

      expect(rows.map { |r| [r["name"], r["outcome"]] }).to eq([%w[wt-clean removed], %w[wt-dirty removed], %w[wt-gone removed]])
      expect(row(rows, "wt-clean")).to include("branch" => "clean", "reason" => "merged", "error" => nil, "pr_number" => 1, "pr_url" => "u1")
      expect(row(rows, "wt-dirty")["reason"]).to eq("closed")
      expect(row(rows, "wt-gone")).to include("branch" => nil, "reason" => "directory_gone")
    end

    it "still checks for unsaved work (force: false) and reports skipped_unsaved" do
      unsaved = {changed_files: 2, unpushed_commits: 0, branch: "dirty"}
      allow(git).to receive(:remove_worktree).with(dirty_root, force: false).and_raise(Workspace::UnsavedWorkError.new("unsaved", unsaved: unsaved))

      rows = command.call_structured

      expect(row(rows, "wt-dirty")).to include("outcome" => "skipped_unsaved", "error" => "unsaved_work")
      expect(row(rows, "wt-dirty")["message"]).to include("2 changed file(s)")
      expect(row(rows, "wt-clean")["outcome"]).to eq("removed")
      expect(project_config).not_to have_received(:remove).with("wt-dirty")
    end

    it "reports unsaved_unknown when git cannot check" do
      allow(git).to receive(:remove_worktree).with(dirty_root, force: false).and_raise(Workspace::UnsavedWorkError.new("unsaved", unsaved: :unknown))

      expect(row(command.call_structured, "wt-dirty")).to include("outcome" => "skipped_unsaved", "error" => "unsaved_unknown")
    end

    it "reports a git refusal as failed with prune_remove_failed" do
      allow(git).to receive(:remove_worktree).with(dirty_root, force: false).and_raise(Workspace::Error, "locked")

      expect(row(command.call_structured, "wt-dirty")).to include("outcome" => "failed", "error" => "prune_remove_failed")
    end

    it "removes unsaved work only with force" do
      command.call_structured(force: true)

      expect(git).to have_received(:remove_worktree).with(dirty_root, force: true)
    end

    it "removes only the named candidates, ignoring case, and marks the rest not_selected" do
      rows = command.call_structured(names: ["WT-Clean"])

      expect(row(rows, "wt-clean")["outcome"]).to eq("removed")
      expect(row(rows, "wt-dirty")["outcome"]).to eq("not_selected")
      expect(row(rows, "wt-gone")["outcome"]).to eq("not_selected")
      expect(git).not_to have_received(:remove_worktree).with(dirty_root, anything)
    end

    it "gives a failed not_prunable row for a name that is no candidate" do
      rows = command.call_structured(names: ["nope"])

      expect(row(rows, "nope")).to include("outcome" => "failed", "error" => "not_prunable")
      expect(rows.count { |r| r["outcome"] == "not_selected" }).to eq(3)
    end

    it "keeps the typed spelling of an unknown name and reports it once" do
      rows = command.call_structured(names: ["Nope", "nope"])

      expect(rows.select { |r| r["error"] == "not_prunable" }.map { |r| r["name"] }).to eq(["Nope"])
    end

    it "saves state after removing" do
      command.call_structured
      expect(state.save_count).to eq(1)
    end

    it "does not save state on a dry run" do
      command.call_structured(dry_run: true)
      expect(state.save_count).to eq(0)
    end

    it "stops a live session and drops the state entry of a removed candidate" do
      state["wt-clean"] = {"unique_id" => "x"}
      expect(stop_command).to receive(:call).with(["wt-clean"], session_names: {}, socket_arguments: {})

      command.call_structured(names: ["wt-clean"])

      expect(state["wt-clean"]).to be_nil
    end

    it "hands stop the session name and socket read before the config was removed" do
      tmux = double("tmux", socket_arguments: ["-L", "mysock"])
      allow(tmux).to receive(:session_name_for).with("wt-clean").and_return("proj-wt-clean")
      pruner = described_class.new(state: state, project_config: project_config, project_settings: project_settings,
        git: git, stop_command: stop_command, event_log: state.event_log, tmux: tmux,
        pull_requests: fake_pull_requests_class.new(-> { true }, pr_table),
        output: output, input: input)
      state["wt-clean"] = {"unique_id" => "x"}
      expect(stop_command).to receive(:call).with(["wt-clean"], session_names: {"wt-clean" => "proj-wt-clean"}, socket_arguments: {"wt-clean" => ["-L", "mysock"]})

      pruner.call_structured(names: ["wt-clean"])
    end

    it "dry run reports skipped_unsaved with the same error codes removal would" do
      allow(git).to receive(:unsaved_work).with(dirty_root).and_return({changed_files: 1, unpushed_commits: 0, branch: "dirty"})
      allow(git).to receive(:unsaved_work).with(clean_root).and_return(:unknown)
      allow(git).to receive(:unsaved_work).with(gone_root).and_return(nil)

      rows = command.call_structured(dry_run: true)

      expect(row(rows, "wt-dirty")).to include("outcome" => "skipped_unsaved", "error" => "unsaved_work")
      expect(row(rows, "wt-clean")).to include("outcome" => "skipped_unsaved", "error" => "unsaved_unknown")
      expect(row(rows, "wt-gone")["outcome"]).to eq("would_remove")
      expect(git).not_to have_received(:remove_worktree)
    end

    it "dry run with force skips the unsaved-work check" do
      expect(git).not_to receive(:unsaved_work)

      expect(command.call_structured(dry_run: true, force: true).map { |r| r["outcome"] }).to all(eq("would_remove"))
    end

    it "dry run reports would_remove and changes nothing" do
      rows = command.call_structured(dry_run: true, names: ["wt-clean"])

      expect(row(rows, "wt-clean")["outcome"]).to eq("would_remove")
      expect(row(rows, "wt-dirty")["outcome"]).to eq("not_selected")
      expect(git).not_to have_received(:remove_worktree)
      expect(project_config).not_to have_received(:remove)
    end

    it "returns no rows when nothing is eligible" do
      allow(project_config).to receive(:available_projects).and_return([])

      expect(command.call_structured).to eq([])
    end
  end

  describe "#call with names" do
    it "raises not_prunable for a name that is no candidate" do
      allow(project_config).to receive(:available_projects).and_return([])

      expect { command.call(names: ["x"]) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("not_prunable") }
    end
  end

  describe "stopping the agent daemon" do
    let(:project_root) { File.join(tmpdir, "wt-daemon") }
    let(:error_output) { StringIO.new }
    let(:calls) { [] }
    let(:result) { Workspace::AgentDaemonStopper::Result.new(:stopped, 4242, "stopped").freeze }
    let(:daemon_stopper) do
      calls = self.calls
      result = self.result
      ->(name:) {
        calls << [:daemon, name]
        result
      }
    end
    let(:daemon_command) do
      described_class.new(state: state, project_config: project_config, project_settings: project_settings, git: git,
        stop_command: stop_command, daemon_stopper: daemon_stopper, event_log: state.event_log,
        pull_requests: fake_pull_requests_class.new(-> { true }, pr_table), output: output, error_output: error_output, input: input)
    end

    before do
      make_worktree_dir(project_root)
      allow(project_config).to receive(:available_projects).and_return(["wt-daemon"])
      allow(project_config).to receive(:project_root_for).with("wt-daemon").and_return(project_root)
      allow(git).to receive(:linked_worktree?).with(project_root).and_return(true)
      allow(git).to receive(:worktree_branch).with(project_root).and_return("feature/daemon")
      allow(git).to receive(:worktree_exists?).with(project_root).and_return(false)
      allow(project_config).to receive(:remove)
      allow(project_settings).to receive(:remove)
      allow(stop_command).to receive(:call) { calls << [:stop] }
      pr_table[["feature/daemon", project_root]] = {number: 13, url: "u", state: "MERGED"}
    end

    it "leaves the daemon to Stop, and does not stop it again, when the workspace is in state" do
      state["wt-daemon"] = {"unique_id" => "x"}

      daemon_command.call_structured(names: ["wt-daemon"])

      expect(calls).to eq([[:stop]])
    end

    it "stops the daemon when the workspace is not in state" do
      daemon_command.call_structured(names: ["wt-daemon"])

      expect(calls).to eq([[:daemon, "wt-daemon"]])
    end

    it "says so when the daemon it stopped for a workspace not in state was running" do
      daemon_command.call_structured(names: ["wt-daemon"])

      expect(output.string).to include("Stopped agent daemon for wt-daemon (pid 4242)")
    end

    it "prints nothing when no daemon was running" do
      allow(self).to receive(:result).and_return(Workspace::AgentDaemonStopper::Result.new(:not_running, nil, "none").freeze)

      daemon_command.call_structured(names: ["wt-daemon"])

      expect(output.string).not_to include("agent daemon")
      expect(error_output.string).to eq("")
    end

    it "warns on the error stream for a refusal and still removes the workspace" do
      allow(self).to receive(:result).and_return(Workspace::AgentDaemonStopper::Result.new(:refused, 7, "it is not agentd").freeze)

      rows = daemon_command.call_structured(names: ["wt-daemon"])

      expect(rows.map { |r| r["outcome"] }).to eq(["removed"])
      expect(error_output.string).to include("Warning: it is not agentd")
      expect(error_output.string).to include("workspace daemon status wt-daemon")
      expect(error_output.string.scan("Warning:").size).to eq(1)
    end

    it "skips the daemon when no stopper is given" do
      expect { command.call_structured(names: ["wt-daemon"]) }.not_to raise_error
      expect(calls).to eq([])
    end
  end

  describe "clearing the inbox items and questions of a pruned workspace" do
    let(:clean_root) { File.join(tmpdir, "wt-clean") }
    let(:dirty_root) { File.join(tmpdir, "wt-dirty") }
    let(:calls) { [] }
    let(:result) { {inbox: 2, asks: 1, warnings: []} }
    let(:fake_leftovers_class) do
      Struct.new(:calls, :answer) do
        def clear(name, reason:)
          calls << [name, reason]
          answer.call
        end
      end
    end
    let(:leftovers) { fake_leftovers_class.new(calls, -> { result }) }

    before do
      make_worktree_dir(clean_root)
      make_worktree_dir(dirty_root)
      allow(project_config).to receive(:available_projects).and_return(%w[wt-clean wt-dirty])
      allow(project_config).to receive(:project_root_for).with("wt-clean").and_return(clean_root)
      allow(project_config).to receive(:project_root_for).with("wt-dirty").and_return(dirty_root)
      allow(git).to receive(:linked_worktree?).and_return(true)
      allow(git).to receive(:worktree_branch).with(clean_root).and_return("clean")
      allow(git).to receive(:worktree_branch).with(dirty_root).and_return("dirty")
      pr_table[["clean", clean_root]] = {number: 1, url: "u1", state: "MERGED"}
      pr_table[["dirty", dirty_root]] = {number: 2, url: "u2", state: "CLOSED"}
      allow(git).to receive(:worktree_exists?).and_return(true)
      allow(git).to receive(:remove_worktree)
      allow(project_config).to receive(:remove)
      allow(project_settings).to receive(:remove)
    end

    it "clears a removed candidate with workspace_pruned and reports the counts" do
      command.call(force: true, names: ["wt-clean"])

      expect(calls).to eq([["wt-clean", "workspace_pruned"]])
      expect(output.string).to include("Closed 2 inbox items and 1 question.")
    end

    it "prints warnings and no count line when nothing was closed" do
      allow(self).to receive(:result).and_return({inbox: 0, asks: 0, warnings: ["Could not resolve the inbox items of wt-clean: boom"]})

      command.call(force: true, names: ["wt-clean"])

      expect(output.string).to include("Warning: Could not resolve the inbox items of wt-clean: boom")
      expect(output.string).not_to include("Closed ")
    end

    it "does not clear a candidate skipped for unsaved work or one whose removal failed" do
      unsaved = {changed_files: 1, unpushed_commits: 0, branch: "clean"}
      allow(git).to receive(:remove_worktree).with(clean_root, force: false).and_raise(Workspace::UnsavedWorkError.new("unsaved", unsaved: unsaved))
      allow(git).to receive(:remove_worktree).with(dirty_root, force: false).and_raise(Workspace::Error, "locked")

      rows = command.call_structured

      expect(rows.map { |r| r["outcome"] }).to eq(%w[skipped_unsaved failed])
      expect(calls).to eq([])
      expect(output.string).not_to include("Closed ")
    end

    it "clears each removed candidate in call_structured and leaves the rows unchanged" do
      rows = command.call_structured

      expect(calls).to eq([["wt-clean", "workspace_pruned"], ["wt-dirty", "workspace_pruned"]])
      expect(rows.map { |r| r["outcome"] }).to eq(%w[removed removed])
      expect(rows.first.keys).to eq(%w[name branch reason outcome error message pr_number pr_url])
    end

    it "never clears anything on a dry run" do
      command.call(dry_run: true, force: true)
      command.call_structured(dry_run: true, force: true)

      expect(calls).to eq([])
    end

    context "without leftovers" do
      let(:leftovers) { nil }

      it "removes as before" do
        expect(command.call(force: true, names: ["wt-clean"])).to eq(["wt-clean"])
        expect(output.string).not_to include("Closed ")
      end
    end
  end
end
