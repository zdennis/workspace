require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::BundleManifest do
  def problems(text)
    described_class.parse(text)
    []
  rescue Workspace::Error => e
    expect(e.code).to eq("bundle_invalid")
    expect(e.details["problems"]).to all(include("file" => "bundle.yml", "code" => "bundle_invalid"))
    e.details["problems"].map { |each| [each["key"], each["message"]] }
  end

  it "reads every key" do
    manifest = described_class.parse(<<~YAML)
      id: team-tools
      version: "1.10"
      description: Our workflows
      needs: {programs: [gh], workspace: {bundle: 1}}
    YAML
    expect(manifest).to have_attributes(id: "team-tools", version: "1.10", description: "Our workflows",
      needs: {"programs" => ["gh"], "workspace" => {"bundle" => 1}})
  end

  it "needs only an id and a version" do
    expect(described_class.parse("id: a\nversion: 1.2.0\n")).to have_attributes(version: "1.2.0", needs: {}, description: nil)
  end

  it "reports every fault at once" do
    found = problems("id: Team Tools\nversion: 1.10\nneeds: {program: [gh]}\ndescription: [x]\nhooks: {}\n")
    expect(found.map(&:first)).to eq(%w[hooks id version needs description])
    expect(found.to_h["needs"]).to include("unknown key program")
  end

  it "requires an id and a version" do
    expect(problems("description: x\n")).to eq([["id", "is required"], ["version", "is required"]])
  end

  it "refuses an unquoted number or date as a version, and says to quote it" do
    %w[1.10 2 2026-12-14].each do |version|
      expect(problems("id: a\nversion: #{version}\n")).to match([["version", /write it in quotes/]])
    end
  end

  it "refuses a blank, long or multi-line version" do
    ["' '", "'#{"1" * 101}'", "\"1\\n2\"", "\"1\\e[2J\""].each do |version|
      expect(problems("id: a\nversion: #{version}\n")).to match([["version", /one line of text/]])
    end
  end

  it "refuses an id that can't be a directory name or is not text" do
    ["../up", "a--b", "a" * 41, "\"a\\n\""].each { |id| expect(problems("id: #{id}\nversion: '1'\n")).to match([["id", /lowercase letters/]]) }
    expect(problems("id: 12\nversion: '1'\n")).to match([["id", /must be text, got 12/]])
  end

  it "refuses a key written twice" do
    expect(problems("id: a\nid: b\nversion: '1'\n")).to eq([["id", "is written 2 times in one mapping"]])
  end

  it "refuses text that is not a mapping, empty, not YAML or not UTF-8" do
    expect(problems("- a\n")).to match([[nil, /must be a YAML mapping/]])
    expect(problems("")).to match([[nil, /must be a YAML mapping/]])
    expect(problems("id: [\n")).to match([[nil, /can't be read as YAML/]])
    expect(problems("id: \xFF\n")).to eq([[nil, "is not valid UTF-8 text"]])
  end

  describe ".load" do
    around { |example| Dir.mktmpdir("manifest") { |dir| (@dir = dir) && example.run } }

    it "reads bundle.yml of a directory" do
      File.write(File.join(@dir, "bundle.yml"), "id: a\nversion: '1'\n")
      expect(described_class.load(@dir).id).to eq("a")
    end

    it "refuses a directory with no bundle.yml, and one that is a link" do
      expect { described_class.load(@dir) }.to raise_error(Workspace::Error, /bundle.yml is not valid: it is missing/) { |e| expect(e.code).to eq("bundle_invalid") }
      File.write(File.join(@dir, "real.yml"), "id: a\nversion: '1'\n")
      File.symlink("real.yml", File.join(@dir, "bundle.yml"))
      expect { described_class.load(@dir) }.to raise_error(Workspace::Error, /not a real file/)
    end
  end
end
