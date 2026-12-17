require "spec_helper"
require "stringio"
require "tmpdir"
require "fileutils"
require "json"

RSpec.describe "Workspace.build_cli work queue wiring" do
  it "wires WorkQueueStarters over the real command objects and answers work-queue and wq" do
    Dir.mktmpdir("workspace-wq-build") do |home|
      out = StringIO.new
      expect(Workspace::WorkQueueStarters).to receive(:new).with(
        workflow: an_instance_of(Workspace::Commands::Workflow), workflow_start: an_instance_of(Workspace::Commands::WorkflowStart),
        go: an_instance_of(Workspace::Commands::Go), workflow_project: an_instance_of(Workspace::WorkflowProject),
        catalog: an_instance_of(Workspace::WorkflowCatalog)
      ).and_return(instance_double(Workspace::WorkQueueStarters, to_h: {}))
      worktrees = instance_double(Workspace::WorkQueueWorktree)
      expect(Workspace::WorkQueueWorktree).to receive(:new).with(
        git: an_instance_of(Workspace::Git), start_ref: an_instance_of(Workspace::StartRef), workflow_start: an_instance_of(Workspace::Commands::WorkflowStart),
        go: an_instance_of(Workspace::Commands::Go), protected_branch: an_instance_of(Workspace::ProtectedBranch), launch_mode: an_instance_of(Workspace::LaunchMode)
      ).once.and_return(worktrees)
      look = instance_double(Workspace::WorkQueueLook)
      branch_check = instance_double(Workspace::WorkQueueBranchCheck)
      expect(Workspace::WorkQueueBranchCheck).to receive(:new).with(git: an_instance_of(Workspace::Git), guard: an_instance_of(Workspace::WorkflowGuard)).once.and_return(branch_check)
      expect(Workspace::WorkQueueLook).to receive(:new).with(
        run_store: an_instance_of(Workspace::WorkflowRunStore), status: an_instance_of(Workspace::WorkflowStatus),
        needs_me: an_instance_of(Workspace::WorkflowNeedsMe),
        engine: an_instance_of(Workspace::WorkflowEngine), branch_check: branch_check, daemon_running: an_instance_of(Method), default_stall: instance_of(Proc),
        downtime: an_instance_of(Workspace::WorkflowDowntime)
      ).once.and_return(look)
      merged_check = instance_double(Workspace::WorkQueueMergedCheck)
      expect(Workspace::WorkQueueMergedCheck).to receive(:new).with(git: an_instance_of(Workspace::Git)).once.and_return(merged_check)
      expect(Workspace::WorkQueueAdvance).to receive(:new).with(hash_including(look: look, worktrees: worktrees, merged_check: merged_check)).and_return(instance_double(Workspace::WorkQueueAdvance))
      member_rule = instance_double(Workspace::WorkQueueMemberRule)
      expect(Workspace::WorkQueueMemberRule).to receive(:new).with(git: an_instance_of(Workspace::Git), protected_branch: an_instance_of(Workspace::ProtectedBranch)).once.and_return(member_rule)
      expect(Workspace::WorkQueueProjectAdvance).to receive(:new).with(
        store_factory: instance_of(Proc), run_store: an_instance_of(Workspace::WorkflowRunStore), starters: {}, worktrees: worktrees,
        lock_holder: an_instance_of(Workspace::LockHolder), status: an_instance_of(Workspace::WorkflowStatus),
        look: look,
        catalog: an_instance_of(Workspace::ProjectCatalog), member_rule: member_rule, lock_namespace: an_instance_of(Workspace::LockNamespace),
        workflow_catalog: an_instance_of(Workspace::WorkflowCatalog), agent_running: an_instance_of(Method),
        here: instance_of(Proc), branch_of: an_instance_of(Method), merged_check: merged_check
      ).and_return(instance_double(Workspace::WorkQueueProjectAdvance, call: []))

      cli = Workspace.build_cli(output: out, error_output: StringIO.new, input: StringIO.new, env: {"HOME" => home}, exit_handler: FakeExitHandler)
      cli.run(["work-queue", "--help"])
      cli.run(["wq", "move", "--help"])

      expect(out.string).to include("Usage: workspace work-queue add workflow")
      expect(out.string).to include("Usage: workspace work-queue move ITEM")
    end
  end

  it "gives the work-queue command the source of its task lists and the pass's member rule" do
    Dir.mktmpdir("workspace-wq-lists") do |home|
      source = instance_double(Workspace::WorkQueueTaskListSource)
      expect(Workspace::WorkQueueTaskListSource).to receive(:new).with(
        catalog: an_instance_of(Workspace::WorkflowCatalog), workflow_project: an_instance_of(Workspace::WorkflowProject),
        run_store: an_instance_of(Workspace::WorkflowRunStore), evidence: an_instance_of(Workspace::WorkflowEvidence)
      ).once.and_return(source)
      rule = instance_double(Workspace::WorkQueueMemberRule)
      expect(Workspace::WorkQueueMemberRule).to receive(:new).once.and_return(rule)
      given = nil
      expect(Workspace::Commands::WorkQueue).to receive(:new) { |**kwargs|
        given = kwargs
        instance_double(Workspace::Commands::WorkQueue)
      }

      Workspace.build_cli(output: StringIO.new, error_output: StringIO.new, input: StringIO.new, env: {"HOME" => home}, exit_handler: FakeExitHandler)

      expect(given).to include(task_lists: source, member_rule: rule)
      expect(given[:workflow_catalog]).to be_a(Workspace::WorkflowCatalog)
      expect(given[:workflow_project]).to be_a(Workspace::WorkflowProject)
    end
  end

  it "gives the cockpit its own Commands::WorkQueue over captured output, the class the work-queue verb runs" do
    Dir.mktmpdir("workspace-wq-cockpit") do |home|
      given = nil
      cockpit = instance_double(Workspace::Commands::Cockpit, call: nil)
      allow(Workspace::Commands::Cockpit).to receive(:new) do |**kwargs|
        given = kwargs
        cockpit
      end
      cli = Workspace.build_cli(output: StringIO.new, error_output: StringIO.new, input: StringIO.new, env: {"HOME" => home}, exit_handler: FakeExitHandler)

      cli.run(["cockpit", "--once"])

      expect(given[:work_queue]).to be_a(Workspace::Commands::WorkQueue)
      expect(given[:work_queue_output]).to be_a(StringIO)
      expect(given[:work_queue_error_output]).to be_a(StringIO)
    end
  end

  it "reads the cockpit's work over a WorkflowStatus the CLI's own work reader does not share" do
    Dir.mktmpdir("workspace-wq-cockpit-status") do |home|
      statuses = []
      allow(Workspace::WorkReader).to receive(:new) do |**kwargs|
        statuses << kwargs[:status]
        instance_double(Workspace::WorkReader)
      end
      allow(Workspace::Commands::Cockpit).to receive(:new).and_return(instance_double(Workspace::Commands::Cockpit, call: nil))
      cli = Workspace.build_cli(output: StringIO.new, error_output: StringIO.new, input: StringIO.new, env: {"HOME" => home}, exit_handler: FakeExitHandler)

      cli.run(["cockpit", "--once"])

      expect(statuses.size).to eq(3)
      expect(statuses.map(&:object_id).uniq.size).to eq(3)
    end
  end

  it "answers a real work-queue list --json against a workspace in a throwaway home" do
    Dir.mktmpdir("workspace-wq-real") do |home|
      saved = ENV.to_h
      begin
        ENV.replace("HOME" => home, "PATH" => ENV["PATH"])
        FileUtils.mkdir_p(File.join(home, ".config", "tmuxinator"))
        FileUtils.mkdir_p(File.join(home, "app"))
        File.write(File.join(home, ".config", "tmuxinator", "workspace.app.yml"), "name: workspace.app\nroot: #{File.join(home, "app")}\nwindows:\n  - main: echo\n")
        out = StringIO.new
        cli = Workspace.build_cli(output: out, error_output: StringIO.new, input: StringIO.new, env: {"HOME" => home}, exit_handler: FakeExitHandler)

        cli.run(["work-queue", "list", "--name", "app", "--json"])

        doc = JSON.parse(out.string)
        expect(doc).to include("ok" => true)
        expect(doc["queues"].first).to include("workspace" => "app", "state" => "off", "items" => [])
      ensure
        ENV.replace(saved)
      end
    end
  end
end
