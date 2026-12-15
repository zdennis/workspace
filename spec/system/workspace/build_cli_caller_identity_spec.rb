require "spec_helper"
require "stringio"

RSpec.describe "Workspace.build_cli caller identity", :real_caller do
  let(:streams) { {output: StringIO.new, error_output: StringIO.new, input: StringIO.new} }

  def build(**extra)
    Workspace.build_cli(env: {}, exit_handler: FakeExitHandler, **streams, **extra)
  end

  it "gives the caller it was given to every command that acts" do
    fake = double("caller", current: Workspace::CallerIdentity::PERSON)
    received = {}
    [Workspace::Commands::Workflow, Workspace::WorkflowRecover, Workspace::Commands::Kill, Workspace::Commands::Prune,
      Workspace::Commands::CleanupLeftovers, Workspace::Commands::WorkQueue, Workspace::Commands::Ask].each do |klass|
      allow(klass).to receive(:new) do |**kwargs|
        received[klass] = kwargs[:caller_identity]
        double("command")
      end
    end

    build(caller_identity: fake)

    expect(received.keys.size).to eq(7)
    expect(received.values).to all(equal(fake))
  end

  it "builds a real CallerIdentity, resolved on first use, when none is given" do
    seen = nil
    allow(Workspace::Commands::Kill).to receive(:new) do |**kwargs|
      seen = kwargs[:caller_identity]
      double("command")
    end
    expect(Workspace::CallerIdentity).not_to receive(:new)

    build

    expect(seen).to be_a(Workspace::Deferred)
  end
end

RSpec.describe "Workspace.build_cli under the spec suite's caller isolation" do
  it "gets a fixed person, never the agent that runs rspec, when the spec gives no caller" do
    seen = nil
    allow(Workspace::Commands::Kill).to receive(:new) do |**kwargs|
      seen = kwargs[:caller_identity]
      double("command")
    end

    Workspace.build_cli(env: {}, exit_handler: FakeExitHandler, output: StringIO.new, error_output: StringIO.new, input: StringIO.new)

    expect(seen.current).to equal(Workspace::CallerIdentity::PERSON)
  end
end
