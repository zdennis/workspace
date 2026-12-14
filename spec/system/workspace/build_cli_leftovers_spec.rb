require "spec_helper"
require "stringio"
require "tmpdir"

# build_cli resolves the working directory's project through git, so this runs in the system tier.
RSpec.describe "build_cli's workspace leftovers wiring" do
  around do |example|
    Dir.mktmpdir("wsb", "/tmp") do |dir|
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

  let(:given) { {} }

  before do
    stand_in = Workspace::WorkspaceLeftovers.new(inbox_for: ->(_) {}, ask_store_for: ->(_) {})
    allow(Workspace::WorkspaceLeftovers).to receive(:new) do |**kwargs|
      given[:leftovers] = kwargs
      stand_in
    end
    {kill: Workspace::Commands::Kill, prune: Workspace::Commands::Prune, cleanup: Workspace::Commands::CleanupLeftovers,
     doctor: Workspace::Doctor}.each do |key, klass|
      allow(klass).to receive(:new) do |**kwargs|
        given[key] = kwargs
        double(key.to_s).as_null_object
      end
    end
    judge = instance_double(Workspace::GoneWorkspaces)
    allow(Workspace::GoneWorkspaces).to receive(:new) do |**kwargs|
      given[:judge] = kwargs
      given[:judge_built] = judge
    end
    Workspace.build_cli(output: StringIO.new, error_output: StringIO.new, input: StringIO.new, tmux: FakeTmux.new)
  end

  it "gives Kill and Prune the one WorkspaceLeftovers" do
    expect(given[:kill][:leftovers]).to be_a(Workspace::WorkspaceLeftovers)
    expect(given[:prune][:leftovers]).to be(given[:kill][:leftovers])
  end

  it "builds it over the workspace's own inbox and ask stores" do
    expect(given[:leftovers][:inbox_for].call("p.worktree-x")).to be_a(Workspace::InboxStore)
    expect(given[:leftovers][:ask_store_for].call("p.worktree-x")).to be_a(Workspace::AskStore)
  end

  it "gives it, and the judge, the workspace's own work queue" do
    path = Workspace::Config.new.work_queue_path("p.worktree-x")
    expect(given[:leftovers][:queue_store_for].call("p.worktree-x")).to have_attributes(class: Workspace::WorkQueueStore, path: path)
    expect(given[:judge][:queue_store_for].call("p.worktree-x")).to have_attributes(class: Workspace::WorkQueueStore, path: path)
  end

  it "gives it each project's queue that has a file, read afresh, the run store and the queue's reconcile" do
    expect(given[:leftovers][:project_queues].call).to eq({})
    path = Workspace::Config.new.project_work_queue_path("app")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, "{}")

    expect(given[:leftovers][:project_queues].call).to match("app" => have_attributes(class: Workspace::WorkQueueStore, path: path))
    expect(given[:leftovers][:run_store]).to be_a(Workspace::WorkflowRunStore)
    expect(given[:leftovers][:reconcile].claimed_run({"claim" => "none"})).to be_nil
  end

  it "gives CleanupLeftovers the judge, the same WorkspaceLeftovers and the startup locks" do
    expect(given[:cleanup]).to include(judge: be(given[:judge_built]), leftovers: be(given[:kill][:leftovers]),
      locks: an_instance_of(Workspace::NameMigration))
  end

  it "gives Doctor the same judge" do
    expect(given[:doctor][:gone_workspaces]).to be(given[:judge_built])
  end

  it "has the judge read the projects afresh each time" do
    config = Workspace::Config.new
    FileUtils.mkdir_p(config.tmuxinator_dir)
    look = lambda do |root|
      FileUtils.mkdir_p(File.join(ENV["HOME"], root))
      File.write(config.config_path_for("app"), "root: #{File.join(ENV["HOME"], root)}\n")
      given[:judge][:worktree_names].call.lookup("app-feat").present
    end
    feat = File.join(ENV["HOME"], "moved/.worktrees/feat")
    FileUtils.mkdir_p(feat)

    expect(look.call("first")).to be_empty
    expect(look.call("moved")).to eq([feat])
  end
end
