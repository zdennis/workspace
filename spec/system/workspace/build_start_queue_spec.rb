require "spec_helper"
require "stringio"
require "tmpdir"

RSpec.describe "Workspace.build_cli start queue wiring" do
  it "gives start a queue adapter whose store factory builds a WorkQueueStore over config.work_queue_path" do
    Dir.mktmpdir("workspace-start-queue") do |home|
      start_args = nil
      allow(Workspace::Commands::Start).to receive(:new) { |**kw| (start_args = kw) && instance_double(Workspace::Commands::Start) }

      Workspace.build_cli(output: StringIO.new, error_output: StringIO.new, input: StringIO.new, env: {"HOME" => home}, exit_handler: FakeExitHandler)

      adapter = start_args[:queue_adapter]
      expect(adapter).to be_a(Workspace::StartQueueAdapter)
      expect(adapter.agent_ensurer).to be_a(Workspace::Commands::EnsureAgent)
      store = adapter.store_for("app")
      expect(store).to be_a(Workspace::WorkQueueStore)
      expect(store.path).to eq(Workspace::Config.new.work_queue_path("app"))
    end
  end
end
