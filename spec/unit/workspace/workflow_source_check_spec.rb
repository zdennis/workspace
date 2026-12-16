require "spec_helper"
require "tmpdir"
require "fileutils"

RSpec.describe Workspace::WorkflowSourceCheck do
  around do |example|
    Dir.mktmpdir("wf-check") do |dir|
      @dir = File.realpath(dir)
      example.run
    end
  end

  let(:layer) { "bundle:acme" }
  let(:located) { {} }
  let(:hidden) { {} }
  let(:step) { {"path" => nil, "layer" => nil, "searched" => [], "shadows" => []} }
  let(:catalog) do
    dir = @dir
    double("catalog", parent_lookup: ->(_id, below: nil) {}, import_lookup: ->(name, layer:) { {"path" => nil, "searched" => [], "shadows" => []} },
      locate: nil).tap do |double|
      allow(double).to receive(:confine_dir) { |name| (name == "bundle:acme") ? dir : nil }
      allow(double).to receive(:import_step) { step }
      allow(double).to receive(:locate) { |id| located[id] }
      allow(double).to receive(:parent) { |id, below:| hidden[id] }
    end
  end
  let(:check) { described_class.new(catalog: catalog, layer: layer) }

  def write(path, text)
    full = File.join(@dir, path)
    FileUtils.mkdir_p(File.dirname(full))
    File.write(full, text)
  end

  def codes = check.problems(@dir).map { |p| [p["file"], p["code"]] }

  def tree_codes(**opts) = check.problems(@dir, tree_refusals: true, **opts).map { |p| [p["file"], p["code"]] }

  it "lists the ids of the yml files, sorted" do
    write("b.yml", "")
    write("a.yml", "")
    write("steps/x.yml", "")
    expect(check.names(@dir)).to eq(%w[a b])
  end

  it "finds no problem in a sound directory under a bundle layer" do
    write("ship.yml", "title: T\nsteps:\n  a:\n    prompt: P\n")
    expect(check.problems(@dir)).to eq([])
  end

  it "refuses a file name that is not a workflow id" do
    write("Bad Name.yml", "title: T\n")
    expect(codes).to eq([["Bad Name.yml", "invalid_workflow"]])
  end

  it "refuses text that is not valid UTF-8" do
    File.binwrite(File.join(@dir, "ship.yml"), "title: \xFF\n")
    expect(codes).to eq([["ship.yml", "invalid_workflow"]])
  end

  it "refuses a prompt_file: anywhere in a definition" do
    write("ship.yml", "title: T\nsteps:\n  a:\n    prompt_file: p.md\n")
    expect(codes).to eq([["ship.yml", "workflow_source_prompt_file"]])
  end

  it "reports a definition the parser refuses, every problem of it" do
    write("ship.yml", "title: T\nsteps: nope\n")
    expect(check.problems(@dir)).to all(include("file" => "ship.yml"))
    expect(check.problems(@dir)).not_to be_empty
  end

  it "checks the steps/ library: a link, a prompt_file: and a bad shape" do
    write("elsewhere.yml", "steps:\n  a:\n    prompt: P\n")
    write("steps/pf.yml", "steps:\n  a:\n    prompt_file: p.md\n")
    write("steps/shape.yml", "steps: nope\n")
    File.symlink(File.join(@dir, "elsewhere.yml"), File.join(@dir, "steps", "link.yml"))
    expect(codes).to include(["steps/pf.yml", "workflow_source_prompt_file"], ["steps/link.yml", "invalid_workflow"], ["steps/shape.yml", "invalid_workflow"])
  end

  it "refuses a steps/ that is a link" do
    FileUtils.mkdir_p(File.join(@dir, "real"))
    File.symlink(File.join(@dir, "real"), File.join(@dir, "steps"))
    expect(codes).to eq([["steps", "invalid_workflow"]])
  end

  describe "auxiliary files and the tree-wide refusals" do
    it "stays silent about carried non-yml files, whatever the tree_refusals keyword" do
      write("README.md", "read me")
      write("support/helper.rb", "x = 1")
      write("support/nested.yml", "title: T\n")
      expect(codes).to eq([])
      expect(tree_codes).to eq([])
    end

    it "refuses a symlink outside steps/ only when the tree refusals are asked" do
      write("real.yml", "title: T\nsteps:\n  a:\n    prompt: P\n")
      File.symlink(File.join(@dir, "real.yml"), File.join(@dir, "linked.yml"))
      expect(codes).to eq([])
      expect(tree_codes).to eq([["linked.yml", "invalid_workflow"]])
      expect(check.problems(@dir, tree_refusals: true).first["message"])
        .to eq("is a link; a source's files must be real files")
    end

    it "refuses a nested manifest.json whatever the source kind, and a root one only for a local source" do
      write("support/manifest.json", "{}")
      expect(tree_codes).to eq([["support/manifest.json", "invalid_workflow"]])
      expect(tree_codes(local: true)).to eq([["support/manifest.json", "invalid_workflow"]])
    end

    it "refuses a root manifest.json only when the directory is a local source" do
      write("manifest.json", "{}")
      expect(tree_codes).to eq([])
      expect(tree_codes(local: true)).to eq([["manifest.json", "invalid_workflow"]])
      expect(check.problems(@dir, tree_refusals: true, local: true).first["message"])
        .to eq("is a manifest.json; workspace writes its own, so a source may not carry one")
    end

    it "skips dot-prefixed names at every level, as the fetch of the same tree would" do
      write("real.yml", "title: T\nsteps:\n  a:\n    prompt: P\n")
      FileUtils.mkdir_p(File.join(@dir, ".github"))
      File.symlink(File.join(@dir, "real.yml"), File.join(@dir, ".github", "gone"))
      write(".hidden/manifest.json", "{}")
      expect(tree_codes(local: true)).to eq([])
    end

    it "reports nothing for a bare problems call on a tree with a nested manifest.json or a symlink" do
      write("support/manifest.json", "{}")
      write("real.yml", "title: T\nsteps:\n  a:\n    prompt: P\n")
      File.symlink(File.join(@dir, "real.yml"), File.join(@dir, "linked.yml"))
      expect(codes).to eq([])
    end

    it "leaves the steps/ direct children to the library walk and covers what is deeper" do
      write("elsewhere.yml", "steps:\n  a:\n    prompt: P\n")
      FileUtils.mkdir_p(File.join(@dir, "steps", "sub"))
      File.symlink(File.join(@dir, "elsewhere.yml"), File.join(@dir, "steps", "link.yml"))
      File.symlink(File.join(@dir, "elsewhere.yml"), File.join(@dir, "steps", "sub", "deep.yml"))
      expect(codes).to eq([["steps/link.yml", "invalid_workflow"]])
      expect(tree_codes).to eq([["steps/link.yml", "invalid_workflow"], ["steps/sub/deep.yml", "invalid_workflow"]])
    end
  end

  describe "#shadowing" do
    before { write("ship.yml", "title: T\nsteps:\n  a:\n    prompt: P\n") }

    it "says nothing when no other layer has the id" do
      expect(check.shadowing(@dir, %w[ship])).to eq([])
    end

    it "names the layer found first when it is not this one" do
      located["ship"] = ["global", "/g/ship.yml"]
      expect(check.shadowing(@dir, %w[ship]).first["message"]).to eq("A global definition of ship (/g/ship.yml) is found first, so bundle:acme ship is not the one a run reads.")
    end

    it "names the lower definition this layer hides, using the layer's own name" do
      located["ship"] = [layer, File.join(@dir, "ship.yml")]
      hidden["ship"] = {"source" => "builtin", "path" => "/b/ship.yml"}
      expect(check.shadowing(@dir, %w[ship])).to eq([{"code" => "shadowed", "message" => "bundle:acme ship shadows the builtin definition of the same id (/b/ship.yml)."}])
    end

    it "names a step library that the person's imports now find before another layer's" do
      write("steps/verify.yml", "steps: {}\n")
      step.merge!("layer" => layer, "shadows" => ["/b/steps/verify.yml"])
      message = "The step library verify of bundle:acme is now found before /b/steps/verify.yml, so your own workflows that import verify get it."
      expect(check.shadowing(@dir, [])).to eq([{"code" => "shadowed", "message" => message}])

      step["shadows"] = []
      expect(check.shadowing(@dir, [])).to eq([])
      step.merge!("layer" => "global", "shadows" => ["/b/steps/verify.yml"])
      expect(check.shadowing(@dir, [])).to eq([])
    end

    it "says nothing for a definition that extends its own id" do
      write("ship.yml", "extends: ship\n")
      located["ship"] = [layer, File.join(@dir, "ship.yml")]
      hidden["ship"] = {"source" => "builtin", "path" => "/b/ship.yml"}
      expect(check.shadowing(@dir, %w[ship])).to eq([])
    end
  end
end
