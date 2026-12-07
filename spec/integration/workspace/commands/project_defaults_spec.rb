require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::Commands::ProjectDefaults do
  let(:tmpdir) { Dir.mktmpdir }
  let(:defaults_dir) { File.join(tmpdir, "defaults") }
  let(:settings_dir) { File.join(tmpdir, "cfg") }
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:git) { FakeGit.new(remote_url: "git@github.com:Acme/App.git") }
  let(:dir_config) { instance_double(Workspace::ProjectDefaultsConfig, dir: defaults_dir) }
  let(:settings) { Workspace::ProjectSettings.new(config: instance_double(Workspace::Config, workspace_config_dir: settings_dir)) }
  let(:repo_remote) { Workspace::RepoRemote.new(ssh_hosts: instance_double(Workspace::SshHostResolver, hostname: nil)) }
  let(:domain) { Workspace::ProjectDefaults.new(config: dir_config, git: git, repo_remote: repo_remote, project_settings: settings) }
  let(:checkout) { instance_double(Workspace::WorkspaceCheckout) }
  let(:backup) { Workspace::FileBackup.new(output: output, clock: double("clock", now: Time.utc(2026, 1, 2, 3, 4, 5))) }
  let(:defaults_path) { File.join(defaults_dir, "acme", "app", "project.yml") }
  subject(:command) do
    described_class.new(project_defaults: domain, project_settings: settings, workspace_checkout: checkout,
      file_backup: backup, output: output, error_output: error_output)
  end

  before do
    allow(checkout).to receive(:resolve).and_return({"workspace" => "app.worktree-feature", "path" => "/co", "branch" => nil})
  end

  after { FileUtils.rm_rf(tmpdir) }

  def write_defaults(text)
    FileUtils.mkdir_p(File.dirname(defaults_path))
    File.write(defaults_path, text)
  end

  def error_of
    yield
    raise "expected an error"
  rescue Workspace::Error => e
    e
  end

  it "resolves the target with detached heads allowed" do
    write_defaults("commands:\n  test: rake\n")
    command.show("app.worktree-feature", working_dir: "/w")
    expect(checkout).to have_received(:resolve).with("app.worktree-feature", working_dir: "/w", allow_detached: true)
  end

  describe "#show" do
    before { write_defaults("commands:\n  test: rake\n") }

    it "returns the path, key, values and an absent settings state" do
      expect(command.show(nil, working_dir: "/w")).to eq("path" => defaults_path, "key" => "acme/app",
        "values" => {"commands" => {"test" => "rake"}}, "settings" => "absent")
    end

    it "says matches and differs against the project's settings" do
      settings.save("app", {"commands" => {"test" => "rake"}})
      expect(command.show(nil, working_dir: "/w")["settings"]).to eq("matches")
      settings.save("app", {"commands" => {"test" => "rspec"}})
      expect(command.show(nil, working_dir: "/w")["settings"]).to eq("differs")
    end

    it "raises project_defaults_not_found without a file" do
      FileUtils.rm(defaults_path)
      expect(error_of { command.show(nil, working_dir: "/w") }.code).to eq("project_defaults_not_found")
    end

    it "raises project_defaults_invalid for a bad key" do
      write_defaults("nope: 1\n")
      expect(error_of { command.show(nil, working_dir: "/w") }.code).to eq("project_defaults_invalid")
    end

    it "raises project_defaults_dir_unset when the key is unset" do
      allow(dir_config).to receive(:dir).and_return(nil)
      expect(error_of { command.show(nil, working_dir: "/w") }.code).to eq("project_defaults_dir_unset")
    end
  end

  describe "#install" do
    before { write_defaults("commands:\n  test: rake\n") }

    it "writes the defaults as the project's settings when it has none" do
      result = command.install(nil, working_dir: "/w")
      expect(settings.load("app")).to eq("commands" => {"test" => "rake"})
      expect(result).to include("replaced" => false, "backup" => nil, "dry_run" => false)
    end

    it "treats the empty hooks and layouts stub as no settings, without force" do
      settings.ensure_exists("app")
      result = command.install(nil, working_dir: "/w")
      expect(settings.load("app")).to eq("commands" => {"test" => "rake"}, "hooks" => {}, "layouts" => {})
      expect(result).to include("replaced" => true)
      expect(result["backup"]).to include("app.yml.workspace-backup")
    end

    it "refuses with project_settings_exist unless forced, writing nothing" do
      settings.save("app", {"commands" => {"test" => "old"}})
      expect(error_of { command.install(nil, working_dir: "/w") }.code).to eq("project_settings_exist")
      expect(settings.load("app")).to eq("commands" => {"test" => "old"})
    end

    it "with force backs up, replaces settable keys and keeps hooks, layouts and worktree_hooks" do
      settings.save("app", {"commands" => {"test" => "old", "lint" => "x"}, "hooks" => {"post_launch" => "h"},
        "layouts" => {"a" => 1}, "worktree_hooks" => {"b" => 2}})
      result = command.install(nil, working_dir: "/w", force: true)
      expect(settings.load("app")).to eq("commands" => {"test" => "rake"}, "hooks" => {"post_launch" => "h"},
        "layouts" => {"a" => 1}, "worktree_hooks" => {"b" => 2})
      expect(output.string).to eq("")
      expect(result["backup"]).to end_with("app.yml.workspace-backup-20260102030405")
      expect(File.read(result["backup"])).to include("lint")
      expect(result["replaced"]).to be(true)
    end

    it "with dry_run writes and backs up nothing" do
      settings.save("app", {"commands" => {"test" => "old"}})
      result = command.install(nil, working_dir: "/w", force: true, dry_run: true)
      expect(settings.load("app")).to eq("commands" => {"test" => "old"})
      expect(Dir.glob(File.join(settings_dir, "projects", "*"))).to eq([File.join(settings_dir, "projects", "app.yml")])
      expect(result).to include("dry_run" => true, "replaced" => true)
    end

    it "dry_run on a project with no settings creates no file" do
      command.install(nil, working_dir: "/w", dry_run: true)
      expect(settings.existing_name("app")).to be_nil
    end
  end

  describe "#export" do
    before { settings.save("app", {"commands" => {"test" => "rake"}, "hooks" => {"post_launch" => "h"}}) }

    it "writes only the project-scope keys, making the directories" do
      result = command.export(nil, working_dir: "/w")
      expect(YAML.safe_load_file(defaults_path)).to eq("commands" => {"test" => "rake"})
      expect(result).to include("written" => true, "path" => defaults_path, "warning_entries" => [])
    end

    it "raises project_defaults_exist unless forced, leaving the file" do
      write_defaults("commands:\n  test: keep\n")
      expect(error_of { command.export(nil, working_dir: "/w") }.code).to eq("project_defaults_exist")
      expect(File.read(defaults_path)).to include("keep")
      command.export(nil, working_dir: "/w", force: true)
      expect(File.read(defaults_path)).to include("rake")
    end

    it "with stdout prints the YAML and writes nothing" do
      result = command.export(nil, working_dir: "/w", stdout: true)
      expect(YAML.safe_load(output.string)).to eq("commands" => {"test" => "rake"})
      expect(File.exist?(defaults_path)).to be(false)
      expect(result["written"]).to be(false)
    end

    it "warns when notes.dir is present" do
      settings.save("app", {"notes" => {"dir" => "/n"}})
      command.export(nil, working_dir: "/w", stdout: true)
      expect(error_of_warning).to include("notes.dir")
    end

    it "returns the notes.dir warning as a code and message" do
      settings.save("app", {"notes" => {"dir" => "/n"}})
      result = command.export(nil, working_dir: "/w", stdout: true)
      expect(result["warning_entries"]).to eq([{"code" => "notes_dir_checkout_path", "message" => "notes.dir is one checkout's own path; review it before sharing the file."}])
    end

    it "does not warn when the export is refused because the file exists" do
      settings.save("app", {"notes" => {"dir" => "/n"}})
      write_defaults("commands:\n  test: keep\n")
      expect(error_of { command.export(nil, working_dir: "/w") }.code).to eq("project_defaults_exist")
      expect(error_of_warning).to eq("")
    end

    it "raises when the project has no settings" do
      FileUtils.rm(settings.project_config_path("app"))
      expect(error_of { command.export(nil, working_dir: "/w") }.code).to eq("project_settings_not_found")
    end

    def error_of_warning = error_output.string
  end

  describe "round trip" do
    it "export then install into a fresh project matches, including a global-scope key" do
      settings.save("app", {"commands" => {"test" => "rake"}, "workflows" => {"by_ref" => {"github_pr" => "pr-feedback"}},
        "hooks" => {"post_launch" => "h"}})
      command.export(nil, working_dir: "/w")
      expect(YAML.safe_load_file(defaults_path)).to include("workflows" => {"by_ref" => {"github_pr" => "pr-feedback"}})

      allow(checkout).to receive(:resolve).and_return({"workspace" => "other", "path" => "/co", "branch" => nil})
      command.install(nil, working_dir: "/w")
      expect(settings.load("other")).to eq("commands" => {"test" => "rake"}, "workflows" => {"by_ref" => {"github_pr" => "pr-feedback"}})
      expect(command.show(nil, working_dir: "/w")["settings"]).to eq("matches")
    end
  end
end
