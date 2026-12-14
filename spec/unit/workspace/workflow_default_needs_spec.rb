require "spec_helper"

RSpec.describe Workspace::WorkflowDefaultNeeds do
  let(:catalog) { instance_double(Workspace::WorkflowCatalog) }
  let(:defaults) { instance_double(Workspace::WorkflowDefaults, default: "deliver") }
  let(:project) { instance_double(Workspace::WorkflowProject, workspace: "app", for_directory: Struct.new(:project).new("app")) }
  let(:git) { instance_double(Workspace::Git, checkout_layout: {toplevel: "/w/app-feat"}) }
  let(:needs) { instance_double(Workspace::WorkflowNeeds) }
  let(:definition) { instance_double(Workspace::WorkflowDefinition, to_h: {"needs" => {"programs" => ["gh"]}}) }
  let(:result) { Workspace::WorkflowNeeds::Result.new(unmet: [{"kind" => "program", "name" => "gh"}], not_checked: []) }
  subject(:default_needs) { described_class.new(catalog: catalog, defaults: defaults, project: project, git: git, needs: needs) }

  before do
    allow(catalog).to receive(:find).with("deliver", project: "app").and_return(definition)
    allow(needs).to receive(:call).and_return(result)
  end

  it "judges the needs in the checkout's top level" do
    answer = default_needs.call("/w/app-feat/lib")

    expect(answer).to have_attributes(id: "deliver", unmet: result.unmet, not_checked: [])
    expect(needs).to have_received(:call).with({"programs" => ["gh"]}, cwd: "/w/app-feat", place: have_attributes(directory: "/w/app-feat"))
  end

  it "reads the default for the directory's workspace and project" do
    default_needs.call("/w/app-feat")

    expect(defaults).to have_received(:default).with(workspace: "app", project: "app")
  end

  it "judges with no cwd and no place outside a git checkout" do
    allow(git).to receive(:checkout_layout).and_return(nil)

    default_needs.call("/tmp/x")

    expect(needs).to have_received(:call).with(anything, cwd: nil, place: nil)
  end

  it "is nil when no default is set" do
    allow(defaults).to receive(:default).and_return(nil)

    expect(default_needs.call("/w")).to be_nil
  end

  it "is nil when the default declares no needs" do
    allow(definition).to receive(:to_h).and_return({})

    expect(default_needs.call("/w")).to be_nil
    expect(needs).not_to have_received(:call)
  end

  it "lets a catalog error through" do
    allow(catalog).to receive(:find).and_raise(Workspace::Error.new("no such workflow", code: "unknown_workflow"))

    expect { default_needs.call("/w") }.to raise_error(Workspace::Error)
  end
end
