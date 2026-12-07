require "spec_helper"
require "tmpdir"
require "open3"
require "json"
require "rbconfig"

RSpec.describe "workspace project defaults (bin/workspace in a throwaway HOME)" do
  let(:tmpdir) { File.realpath(Dir.mktmpdir("ws-project-defaults")) }
  let(:home) { File.join(tmpdir, "home") }
  let(:repo) { File.join(tmpdir, "repo") }
  let(:defaults_dir) { File.join(tmpdir, "defaults") }
  let(:bin) { File.join(PROJECT_ROOT, "bin", "workspace") }
  let(:env) do
    {"HOME" => home, "XDG_STATE_HOME" => File.join(home, ".local", "state"), "XDG_CONFIG_HOME" => File.join(home, ".config"),
     "TMPDIR" => tmpdir, "TMUX" => nil, "WORKSPACE_DEBUG" => nil}
  end

  before do
    FileUtils.mkdir_p([home, repo, File.join(home, ".config", "tmuxinator"), File.join(defaults_dir, "acme", "widget")])
    File.write(File.join(repo, ".workspace-project"), "repo")
    File.write(File.join(home, ".config", "tmuxinator", "workspace.repo.yml"), "name: repo\nroot: #{repo}\nwindows:\n  - main:\n")
    File.write(File.join(defaults_dir, "acme", "widget", "project.yml"), "commands:\n  test: rake\n")
    system("git", "-C", repo, "init", "-q")
    system("git", "-C", repo, "remote", "add", "origin", "git@github.com:Acme/Widget.git")
  end

  after { FileUtils.remove_entry(tmpdir) if File.directory?(tmpdir) }

  def workspace(*args)
    out, err, status = Open3.capture3(env, RbConfig.ruby, bin, *args, chdir: repo)
    [out, err, status.exitstatus]
  end

  it "prints a coded error envelope while project.defaults_dir is unset" do
    out, _err, code = workspace("project", "defaults", "--json")

    expect(code).to eq(1)
    expect(JSON.parse(out)).to include("ok" => false, "code" => "project_defaults_dir_unset")
  end

  it "prints the row once the key is set" do
    workspace("config", "set", "project.defaults_dir", defaults_dir)
    out, _err, code = workspace("project", "defaults", "--json")

    expect(code).to eq(0)
    expect(JSON.parse(out)["defaults"]).to include("key" => "acme/widget", "settings" => "absent", "values" => {"commands" => {"test" => "rake"}})
  end
  it "installs and exports as action documents" do
    workspace("config", "set", "project.defaults_dir", defaults_dir)
    dry, _err, dry_code = workspace("project", "defaults", "install", "--dry-run", "--json")
    installed, _err, = workspace("project", "defaults", "install", "--json")
    again, _err, again_code = workspace("project", "defaults", "install", "--json")
    printed, _err, = workspace("project", "defaults", "export", "--stdout", "--json")

    expect(dry_code).to eq(0)
    expect(JSON.parse(dry)).to include("status" => "dry_run")
    expect(JSON.parse(installed)["results"].first).to include("outcome" => "installed")
    expect(again_code).to eq(1)
    expect(JSON.parse(again)).to include("code" => "project_settings_exist")
    expect(JSON.parse(printed)["results"].first).to include("outcome" => "printed", "values" => {"commands" => {"test" => "rake"}})
  end
end
