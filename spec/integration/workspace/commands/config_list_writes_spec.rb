require "spec_helper"
require "tmpdir"

# Config#apply backs a file up only after the change block runs, so a list write that
# changes nothing or is refused leaves neither a write nor a backup. The global no-op add
# is covered in spec/system/workspace/commands/config_spec.rb.
RSpec.describe Workspace::Commands::Config do
  let(:output) { StringIO.new }
  let(:dir) { Dir.mktmpdir("ws-config-list") }
  let(:project_settings) { Workspace::ProjectSettings.new(config: Struct.new(:workspace_config_dir).new(dir)) }
  let(:command) do
    described_class.new(project_settings: project_settings, lineage: LineageSupport.lineage,
      file_backup: Workspace::FileBackup.new(output: output),
      config_resolver: Workspace::ConfigResolver.new(project_settings: project_settings),
      output: output, error_output: StringIO.new)
  end
  let(:project_path) { project_settings.project_config_path("app") }
  let(:global_path) { project_settings.global_config_path }

  after { FileUtils.rm_rf(dir) }

  def backups(path) = Dir.glob("#{path}.workspace-backup-*")

  it "writes nothing and takes no backup when add at project scope finds every entry there" do
    project_settings.save("app", {"commands" => {"test_files" => ["spec/**/*_spec.rb"]}})
    before = File.read(project_path)

    result = command.add("commands.test_files", ["spec/**/*_spec.rb"], project: "app", scope: "project", cwd: Dir.pwd)

    expect(result.changed).to be(false)
    expect(File.read(project_path)).to eq(before)
    expect(backups(project_path)).to be_empty
    expect(output.string).to include("already in commands.test_files for 'app'; nothing changed.")
  end

  it "takes a backup when add at project scope changes the file" do
    project_settings.save("app", {"commands" => {"test_files" => ["spec/**/*_spec.rb"]}})

    command.add("commands.test_files", ["test/**/*_test.rb"], project: "app", scope: "project", cwd: Dir.pwd)

    expect(project_settings.load("app").dig("commands", "test_files")).to eq(["spec/**/*_spec.rb", "test/**/*_test.rb"])
    expect(backups(project_path).size).to eq(1)
  end

  it "takes no backup when remove refuses a missing entry in the global layer" do
    project_settings.save_global({"workflows" => {"sources" => ["~/a"]}})

    expect { command.remove("workflows.sources", ["~/zzz"], project: "app", scope: "global", cwd: Dir.pwd) }
      .to raise_error(Workspace::Error) { |e| expect(e.code).to eq("config_entry_not_found") }

    expect(backups(global_path)).to be_empty
  end

  it "takes no backup when remove refuses a missing entry in the project layer" do
    project_settings.save("app", {"start" => {"copy_files" => [".env"]}})

    expect { command.remove("start.copy_files", ["missing.yml"], project: "app", scope: "project", cwd: Dir.pwd) }
      .to raise_error(Workspace::Error) { |e| expect(e.details).to eq({"key" => "start.copy_files", "missing" => ["missing.yml"]}) }

    expect(backups(project_path)).to be_empty
    expect(project_settings.load("app").dig("start", "copy_files")).to eq([".env"])
  end
end
