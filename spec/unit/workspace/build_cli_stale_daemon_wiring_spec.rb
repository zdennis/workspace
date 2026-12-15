require "spec_helper"
require "stringio"

RSpec.describe "Workspace.build_cli wiring of the stale-daemon collaborators" do
  before { allow(Workspace::Git).to receive(:new).and_return(FakeGit.new) }

  def built_keywords(klass)
    given = nil
    allow(klass).to receive(:new) do |**kwargs|
      given = kwargs
      instance_double(klass)
    end
    Workspace.build_cli(output: StringIO.new, error_output: StringIO.new, input: StringIO.new, env: {})
    given
  end

  it "gives EnsureAgent the installed version, a version client and a stopper, so replace_stale can act" do
    given = built_keywords(Workspace::Commands::EnsureAgent)

    expect(given[:installed_version]).to be_a(Workspace::InstalledVersion)
    expect(given[:version_client]).to be_a(Workspace::AgentSnapshotClient)
    expect(given[:stopper]).to be_a(Workspace::AgentDaemonStopper)
  end

  it "gives Daemon the installed version, so list can say a daemon is stale" do
    given = built_keywords(Workspace::Commands::Daemon)

    expect(given[:installed_version]).to be_a(Workspace::InstalledVersion)
  end
end
