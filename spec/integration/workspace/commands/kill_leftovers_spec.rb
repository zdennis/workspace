require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::Commands::Kill, "clearing a killed workspace's inbox and questions" do
  let(:tmpdir) { Dir.mktmpdir("kill-leftovers") }
  let(:name) { "app.worktree-fix" }
  let(:config_path) { File.join(tmpdir, "workspace.#{name}.yml") }
  let(:inbox_for) { ->(ws) { Workspace::InboxStore.new(path: File.join(tmpdir, "inbox-#{ws}.json"), scope: "workspace:#{ws}", error_output: StringIO.new) } }
  let(:ask_store_for) { ->(ws) { Workspace::AskStore.new(path: File.join(tmpdir, "asks-#{ws}.json"), error_output: StringIO.new) } }
  let(:leftovers) { Workspace::WorkspaceLeftovers.new(inbox_for: inbox_for, ask_store_for: ask_store_for) }
  let(:project_config) { double("project_config", remove: nil, config_path_for: config_path) }
  let(:git) { double("git", worktree_exists?: true, unsaved_work: nil, remove_worktree: nil) }
  let(:out) { StringIO.new }

  subject(:command) do
    described_class.new(git: git, project_config: project_config, project_settings: double("settings", remove: nil),
      stop_command: double("stop", call: []), project_detector: double("detector"), leftovers: leftovers,
      output: out, input: StringIO.new)
  end

  before { File.write(config_path, YAML.dump("root" => "/path/to/worktree")) }

  after { FileUtils.remove_entry(tmpdir) }

  it "leaves the workspace's inbox and questions with nothing open, and the others' untouched" do
    scope = {"kind" => "workspace", "key" => name, "name" => name}
    inbox_for.call(name).add({"type" => "note", "title" => "look", "scope" => scope})
    inbox_for.call(name).add({"type" => "todo", "title" => "fix", "scope" => scope})
    ask_store_for.call(name).add(question: "which?", default: "a")
    inbox_for.call("other").add({"type" => "note", "title" => "keep", "scope" => {"kind" => "workspace", "key" => "other", "name" => "other"}})
    ask_store_for.call("other").add(question: "still open?", default: "b")

    command.call(name, confirm: false)

    expect(inbox_for.call(name).list.map { |r| r["state"] }).to all(eq("done"))
    expect(ask_store_for.call(name).list(open_only: true)).to be_empty
    expect(command.leftovers_result).to include(inbox: 2, asks: 1, warnings: [])
    expect(out.string).to include("Closed 2 inbox items and 1 question.")
    expect(inbox_for.call("other").list.map { |r| r["state"] }).to eq(["open"])
    expect(ask_store_for.call("other").list(open_only: true).size).to eq(1)
  end

  it "is reached by finish, which hands the kill workspace_killed" do
    finish_git = double("finish_git", worktree_exists?: true, changed_files_count: 0, worktree_branch: "fix",
      upstream_branch: "origin/fix", commits_ahead_of_upstream: 0, merged_into_base?: false, unsaved_work: nil, remove_worktree: nil)
    finish = Workspace::Commands::Finish.new(git: finish_git, project_config: project_config, kill_command: command,
      project_detector: double("detector"), output: out, error_output: StringIO.new, input: StringIO.new)
    item = inbox_for.call(name).add({"type" => "note", "title" => "look", "scope" => {"kind" => "workspace", "key" => name, "name" => name}})

    finish.call(name, force: true, working_dir: tmpdir)

    expect(inbox_for.call(name).list.find { |r| r["id"] == item["id"] }).to include("state" => "done", "done_reason" => "workspace_killed")
  end
end
