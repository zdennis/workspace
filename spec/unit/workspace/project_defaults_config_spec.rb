require "spec_helper"

RSpec.describe Workspace::ProjectDefaultsConfig do
  let(:global) { {} }
  let(:project_settings) { instance_double(Workspace::ProjectSettings, load_global: global) }
  let(:error_output) { StringIO.new }
  subject(:config) do
    described_class.new(config_resolver: Workspace::ConfigResolver.new(project_settings: project_settings), home: "/home/me", error_output: error_output)
  end

  it "is nil when the key is unset" do
    expect(config.dir).to be_nil
    expect(error_output.string).to be_empty
  end

  it "expands ~/ against the injected home" do
    global["project"] = {"defaults_dir" => "~/pd"}
    expect(config.dir).to eq("/home/me/pd")
  end

  it "returns an absolute path as given" do
    global["project"] = {"defaults_dir" => "/srv/pd/"}
    expect(config.dir).to eq("/srv/pd")
  end

  it "warns and reads as unset for a value `config set` would refuse" do
    global["project"] = {"defaults_dir" => "relative/pd"}
    expect(config.dir).to be_nil
    expect(error_output.string).to match(/Warning: project.defaults_dir: .*absolute.*Ignoring it/)
  end
end
