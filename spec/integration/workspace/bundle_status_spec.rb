require "spec_helper"
require "tmpdir"
require "yaml"

# The status over a real bundle store, library and settings directory in a temporary directory.
RSpec.describe Workspace::BundleStatus do
  around do |example|
    Dir.mktmpdir("bundle-status") do |dir|
      @root = File.realpath(dir)
      example.run
    end
  end

  let(:config_dir) { File.join(@root, "config") }
  let(:config) do
    instance_double(Workspace::Config, workspace_config_dir: config_dir, workspace_projects_dir: File.join(config_dir, "projects"))
  end
  let(:store) { Workspace::BundleStore.new(state_dir: File.join(@root, "state")) }
  let(:library_store) { Workspace::LibraryStore.new(dir: File.join(@root, "library"), scope: "global") }
  let(:settings) { Workspace::ProjectSettings.new(config: config) }
  let(:status) { described_class.new(store: store, library_store: library_store, project_settings: settings) }

  def digest(path) = Workspace::LibraryStore.digest(path)

  def put(path, text)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def snapshot_path(file) = File.join(store.snapshot_dir("team"), file)

  def settings_path = File.join(config_dir, "projects", "shop.yml")

  # Installs "team" on disk and in the record, as a finished install leaves it.
  def install(state: "installed")
    put(snapshot_path("bundle.yml"), "id: team\n")
    put(snapshot_path("workflows/ship.yml"), "title: Ship\n")
    library_store.write("play", "review", "# Review\n")
    put(settings_path, YAML.dump("commands" => {"test" => "bin/test"}))
    store.save({
      "id" => "team", "version" => "1.0", "source" => "acme/bundles/team", "ref" => "main", "commit" => "a" * 40,
      "state" => state, "digest" => digest(store.snapshot_dir("team")),
      "workflows" => {"ship" => {"digests" => [digest(snapshot_path("workflows/ship.yml"))]}},
      "library" => {"play/review" => {"digests" => [digest(library_store.path_for("play", "review"))], "ownership" => "owned"}},
      "projects" => {"shop" => {"checkout" => nil, "created_file" => false,
                                "settings" => {"commands.test" => {"values" => ["bin/test"], "ownership" => "owned"}}}},
      "commands" => {}, "checkout" => nil, "installed_at" => "2026-12-14T18:00:00Z"
    })
  end

  def row = status.call.fetch(0)

  it "answers nothing when no bundle is installed" do
    expect(status.call).to eq([])
  end

  it "reports a whole bundle as installed and clean" do
    install
    expect(row).to have_attributes(id: "team", version: "1.0", source: "acme/bundles/team", ref: "main", commit: "a" * 40,
      state: "installed", missing: [], changed: [], unreadable: [], projects: ["shop"])
    expect(row).to be_clean
  end

  it "names a deleted library entry as missing and the bundle as incomplete" do
    install
    library_store.delete("play", "review")
    expect(row).to have_attributes(state: "incomplete", missing: ["library play/review"], changed: [])
  end

  it "names an edited library entry as changed" do
    install
    library_store.write("play", "review", "# Mine\n")
    expect(row).to have_attributes(state: "installed", missing: [], changed: ["library play/review"])
  end

  it "names a removed setting as missing and an edited one as changed" do
    install
    put(settings_path, YAML.dump("commands" => {"lint" => "x"}))
    expect(row.missing).to eq(["setting shop commands.test"])
    put(settings_path, YAML.dump("commands" => {"test" => "mine"}))
    expect(row).to have_attributes(missing: [], changed: ["setting shop commands.test"])
  end

  it "does not report a project whose settings file is gone" do
    install
    FileUtils.rm_f(settings_path)
    expect(row).to be_clean
    expect(row.projects).to eq(["shop"])
  end

  it "names an edited workflow, and a missing one" do
    install
    File.write(snapshot_path("workflows/ship.yml"), "title: Other\n")
    expect(row.changed).to eq(["workflow ship"])
    File.delete(snapshot_path("workflows/ship.yml"))
    expect(row).to have_attributes(missing: ["workflow ship"], changed: [])
  end

  it "names a changed snapshot whose workflows are unchanged" do
    install
    put(snapshot_path("workflows/steps/lint.yml"), "steps: {}\n")
    expect(row.changed).to eq(["workflows"])
  end

  it "names a missing snapshot" do
    install
    FileUtils.rm_rf(store.snapshot_dir("team"))
    expect(row).to have_attributes(state: "incomplete", missing: ["snapshot"])
  end

  it "reports an unfinished install as interrupted, and takes any listed digest or value" do
    install(state: "installing")
    record = store.find("team")
    record["library"]["play/review"]["digests"] = ["newer", *record["library"]["play/review"]["digests"]]
    record["projects"]["shop"]["settings"]["commands.test"]["values"] = ["bin/new", "bin/test"]
    store.save(record)
    expect(row).to have_attributes(state: "interrupted", missing: [], changed: [])
  end

  it "reports an unfinished removal as removing, with what is gone" do
    install(state: "removing")
    expect(row.state).to eq("removing")
    library_store.delete("play", "review")
    expect(row).to have_attributes(state: "removing", missing: ["library play/review"])
  end

  it "reports a settings file it can't read without raising, and goes on" do
    install
    File.write(settings_path, ": : :\n- [")
    library_store.delete("play", "review")
    expect(row).to have_attributes(unreadable: ["settings shop"], missing: ["library play/review"])
  end

  it "reports every bundle, sorted by id" do
    install
    store.save(store.find("team").merge("id" => "alpha"))
    expect(status.call.map(&:id)).to eq(%w[alpha team])
  end
end
