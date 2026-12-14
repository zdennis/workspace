require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::LockEnforcer do
  let(:state_dir) { Dir.mktmpdir("ws-lock-enforcer") }
  let(:lock_dir) { File.join(state_dir, "locks") }
  let(:store_dir) { File.join(lock_dir, "app-ns") }
  let(:config) { instance_double(Workspace::Config, lock_dir: lock_dir) }
  let(:lock_namespace) { instance_double(Workspace::LockNamespace) }
  let(:holder_agent) { FakeLockIdentity.new(pid: 100, pane: "%1", worktree: "app") }
  let(:other_agent) { FakeLockIdentity.new(pid: 200, pane: "%2", worktree: "app.worktree-b") }

  after { FileUtils.remove_entry(state_dir) }

  before do
    allow(lock_namespace).to receive(:resolve).and_return(key: "ns", display: "app", dir: store_dir)
  end

  def enforcer(lock_holder: other_agent)
    described_class.new(config: config, lock_namespace: lock_namespace, lock_holder: lock_holder)
  end

  def store(liveness: other_agent)
    Workspace::LockStore.new(dir: store_dir, liveness: liveness)
  end

  def hold(identity, task: nil)
    id = identity.current
    store.acquire("edit", identity: id, waiter_pid: id[:pid], waiter_started: id[:started], task: task)
  end

  describe "#check" do
    it "allows a non-editing tool even while the edit lock is held" do
      hold(holder_agent)

      expect(enforcer.check(tool_name: "Read")).to be_nil
    end

    it "allows an edit when there is no lock directory at all" do
      expect(enforcer.check(tool_name: "Edit")).to be_nil
    end

    it "allows an edit, without resolving the namespace, when no edit lock is held anywhere" do
      FileUtils.mkdir_p(lock_dir)
      expect(lock_namespace).not_to receive(:resolve)

      expect(enforcer.check(tool_name: "Edit")).to be_nil
    end

    it "allows the holder's own edit" do
      hold(holder_agent)

      expect(enforcer(lock_holder: holder_agent).check(tool_name: "Edit")).to be_nil
    end

    %w[Edit Write MultiEdit NotebookEdit apply_patch].each do |tool|
      it "denies #{tool} by a non-holder with the lock's pane and task" do
        hold(holder_agent, task: "PROJ-12")

        message = enforcer(lock_holder: other_agent).check(tool_name: tool)

        expect(message).to eq("Workspace edit lock held by %1 (PROJ-12). Run: workspace lock acquire edit --wait")
      end
    end

    it "denies an edit when the lock directory cannot be listed" do
      hold(holder_agent)
      File.chmod(0o111, lock_dir)

      begin
        expect(enforcer.check(tool_name: "Edit")).to include("Workspace edit lock held by %1")
      ensure
        File.chmod(0o755, lock_dir)
      end
    end

    it "allows an edit when the caller's own locks.json is corrupt" do
      FileUtils.mkdir_p(store_dir)
      File.write(File.join(store_dir, "locks.json"), "{")

      expect(enforcer.check(tool_name: "Edit")).to be_nil
    end

    it "allows an edit when the calling agent cannot be identified" do
      hold(holder_agent)
      lock_holder = instance_double(Workspace::LockHolder, alive?: true)
      allow(lock_holder).to receive(:current).and_return(nil)

      expect(enforcer(lock_holder: lock_holder).check(tool_name: "Edit")).to be_nil
    end

    it "allows an edit when the recorded holder is stale" do
      hold(holder_agent)
      dead_holder = FakeLockIdentity.new(pid: 100, pane: "%1")
      dead_holder.kill(100)

      expect(enforcer(lock_holder: dead_holder).check(tool_name: "Edit")).to be_nil
    end

    it "includes a one-time displaced notice when the caller itself was taken over" do
      hold(other_agent, task: "PROJ-13")
      FileUtils.mkdir_p(store_dir)
      data = JSON.parse(File.read(File.join(store_dir, "locks.json")))
      data["edit"]["displaced"] = [{
        "pid" => 100, "started" => "start-100", "pane" => "%1", "task" => "PROJ-9",
        "idle_since" => 900, "at" => 1_212, "by" => {"pane" => "%2", "task" => "PROJ-13"}
      }]
      File.write(File.join(store_dir, "locks.json"), JSON.generate(data))

      message = enforcer(lock_holder: holder_agent).check(tool_name: "Edit")

      expect(message).to include("Your edit lock was taken over by %2 \"PROJ-13\" at ")
      expect(message).to include("after this agent had been idle for 312s.")
      expect(message).to include("Workspace edit lock held by %2 (PROJ-13). Run: workspace lock acquire edit --wait")
    end

    context "when a lock can't be had after the deny is decided" do
      let(:message) { "Workspace edit lock held by %1 (PROJ-12). Run: workspace lock acquire edit --wait" }
      let(:opened) { [] }

      before { hold(holder_agent, task: "PROJ-12") }
      after { opened.each(&:close) }

      def bounded(lock_holder)
        described_class.new(config: config, lock_namespace: lock_namespace, lock_holder: lock_holder, record_wait: 0.05)
      end

      def take(name)
        file = File.open(File.join(store_dir, name), File::RDWR | File::CREAT, 0o600)
        opened << file
        file.flock(File::LOCK_EX)
      end

      # The caller is identified between the decision's read of the store and the record.
      def holder_that_then(&block)
        lock_holder = instance_double(Workspace::LockHolder, alive?: true)
        allow(lock_holder).to receive(:current) {
          block.call
          other_agent.current
        }
        lock_holder
      end

      it "still denies when the store's lock is held" do
        expect(bounded(holder_that_then { take("locks.lock") }).check(tool_name: "Edit")).to eq(message)
      end

      it "still denies, and records the deny without rotating, when the audit log's lock is held" do
        log = File.join(store_dir, "locks.jsonl")
        File.write(log, "#{"x" * Workspace::LockAuditLog::DEFAULT_ROTATE_BYTES}\n")
        take("locks.jsonl.lock")

        expect(bounded(other_agent).check(tool_name: "Edit")).to eq(message)
        expect(JSON.parse(File.readlines(log).last)).to include("event" => "deny")
        expect(File.exist?("#{log}.1")).to be(false)
      end

      it "still denies when the store can't be read any more" do
        corrupt = -> { File.write(File.join(store_dir, "locks.json"), "{") }

        expect(bounded(holder_that_then(&corrupt)).check(tool_name: "Edit")).to eq(message)
      end
    end

    it "swallows errors and allows the edit" do
      hold(holder_agent)
      allow(JSON).to receive(:parse).and_raise(StandardError, "boom")

      expect(enforcer.check(tool_name: "Edit")).to be_nil
    end
  end

  describe "#release_all" do
    it "releases every lock the calling agent holds" do
      hold(holder_agent)

      released = enforcer(lock_holder: holder_agent).release_all

      expect(released).to eq(["edit"])
      expect(store.status("edit")["edit"]["holder"]).to be_nil
    end

    it "does nothing when there is no lock directory" do
      expect(lock_namespace).not_to receive(:resolve)

      expect(enforcer(lock_holder: holder_agent).release_all).to eq([])
    end

    it "does nothing when the calling agent cannot be identified" do
      FileUtils.mkdir_p(lock_dir)
      lock_holder = instance_double(Workspace::LockHolder)
      allow(lock_holder).to receive(:current).and_return(nil)

      expect(enforcer(lock_holder: lock_holder).release_all).to eq([])
    end

    it "swallows errors" do
      FileUtils.mkdir_p(lock_dir)
      allow(lock_namespace).to receive(:resolve).and_raise(Workspace::Error, "boom")

      expect(enforcer(lock_holder: holder_agent).release_all).to eq([])
    end
  end

  describe "a workflow run's locks when the session hook releases the agent's" do
    let(:run) { {run_id: "wr_1", step: "implement", worktree: "app", pane: "%1"} }

    def session_event(payload)
      Workspace::Commands::SessionEvent.new(
        config: config, tmux: instance_double(Workspace::Tmux), env: {}, input: StringIO.new(JSON.generate(payload)),
        error_output: StringIO.new, lock_enforcer: enforcer(lock_holder: holder_agent)
      ).call
    end

    before do
      store.acquire_run(%w[devenv test-db], run: run)
      hold(holder_agent)
      store.acquire_run(%w[devenv test-db], run: run.merge(run_id: "wr_2"))
    end

    [
      {"hook_event_name" => "SessionEnd", "reason" => "other"},
      {"hook_event_name" => "SessionStart", "source" => "clear"}
    ].each do |payload|
      it "keeps them through #{payload["hook_event_name"]} (#{payload.values.last}), in the run's own pane" do
        session_event(payload.merge("cwd" => "/project"))

        status = store.status
        expect(status["devenv"]["holder"]).to include("kind" => "run", "run_id" => "wr_1")
        expect(status["test-db"]["holder"]).to include("kind" => "run", "run_id" => "wr_1")
        expect(status["devenv"]["queue"].map { |w| w["run_id"] }).to eq(["wr_2"])
        expect(status["edit"]["holder"]).to be_nil
      end
    end

    it "releases nothing on a SessionStart that is not a clear" do
      session_event("hook_event_name" => "SessionStart", "source" => "resume", "cwd" => "/project")

      expect(store.status["edit"]["holder"]).to include("pid" => 100)
      expect(store.status["devenv"]["holder"]).to include("run_id" => "wr_1")
    end
  end
end
