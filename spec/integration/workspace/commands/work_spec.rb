require "spec_helper"
require "tmpdir"
require "stringio"

RSpec.describe Workspace::Commands::Work do
  let(:dir) { Dir.mktmpdir("work-spec") }
  let(:path) { File.join(dir, "situations.json") }
  let(:reader) { instance_double(Workspace::WorkReader, items_for: {}) }
  let(:output) { StringIO.new }

  after { FileUtils.remove_entry(dir) }

  def command
    described_class.new(reader: reader, run_store: instance_double(Workspace::WorkflowRunStore, going: []), status: instance_double(Workspace::WorkflowStatus),
      scope: instance_double(Workspace::StatusScope), task_store: instance_double(Workspace::TaskStore, latest_by_workspace: {}),
      queue_workspaces: -> { [] }, plan_workspaces: -> { [] }, digest_store: Workspace::DigestStore.new(path: path), output: output)
  end

  it "reads the digest cursor and counts from the saved file" do
    File.write(path, JSON.generate("revision" => 3, "situations" => {"k" => {"key" => "k", "class" => "need", "state" => "open", "refs" => {}, "rev" => 3}}))
    document = command.document
    expect(document["digest"]).to include("cursor" => "d1.3")
    expect(document["digest"]["counts"]["need"]).to eq(1)
    expect(document["complete"]).to be(true)
  end

  it "is all zero when the file is missing" do
    expect(command.document["digest"]).to include("cursor" => "d1.0")
  end

  it "warns when the file is not readable as a digest" do
    File.write(path, "{not json")
    expect(command.document["warnings"]).to eq([{"source" => "digest"}])
  end
end
