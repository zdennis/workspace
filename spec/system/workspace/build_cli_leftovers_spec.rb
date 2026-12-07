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
    {kill: Workspace::Commands::Kill, prune: Workspace::Commands::Prune}.each do |key, klass|
      allow(klass).to receive(:new) do |**kwargs|
        given[key] = kwargs
        double(key.to_s).as_null_object
      end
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
end
