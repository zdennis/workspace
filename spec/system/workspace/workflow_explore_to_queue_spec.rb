require "spec_helper"
require "tmpdir"
require "open3"
require "json"
require "rbconfig"

# Runs the checks of explore-to-queue as the engine would, over the real CLI in a throwaway HOME: the simulator fakes
# every check, so only this spec shows that the program in the YAML works.
RSpec.describe "the checks of the explore-to-queue preset" do
  let(:config) { Workspace::Config.new }
  let(:dir) { File.realpath(Dir.mktmpdir) }
  let(:catalog) { Workspace::WorkflowCatalog.new(config: config) }
  let(:artifacts) { File.join(dir, "artifacts") }
  let(:bin) { File.join(dir, "bin") }
  let(:home) { File.join(dir, "home") }
  let(:checkout) { File.join(home, "app") }

  before do
    allow(config).to receive(:workflows_dir).and_return(File.join(dir, "none"))
    FileUtils.mkdir_p([artifacts, bin, checkout, File.join(home, ".config", "tmuxinator")])
    add_workspace("app", checkout)
    add_workspace("other", File.join(home, "other"))
    File.symlink(RbConfig.ruby, File.join(bin, "ruby"))
    File.write(File.join(bin, "workspace"), "#!/bin/sh\nexec '#{RbConfig.ruby}' '#{File.join(PROJECT_ROOT, "bin", "workspace")}' \"$@\"\n")
    File.chmod(0o755, File.join(bin, "workspace"))
  end

  after { FileUtils.remove_entry(dir) }

  def add_workspace(name, root)
    FileUtils.mkdir_p(root)
    File.write(File.join(home, ".config", "tmuxinator", "workspace.#{name}.yml"), "name: #{name}\nroot: #{root}\nwindows: []\n")
  end

  def task(id, **rest) = {"id" => id, "title" => "Title of #{id}", "text" => "Do #{id}"}.merge(rest.transform_keys(&:to_s))

  def write_list(*tasks)
    File.write(File.join(artifacts, "tasks.json"), JSON.generate("schema_version" => 1, "id" => "wr_1", "workflow" => "rpiv-auto-approve-v2", "tasks" => tasks))
  end

  # Queues a task of the list without the CLI, whose add would start an agent daemon. With an outcome, the task has
  # also ended and is in the history instead.
  def know_task(workspace, id, outcome: nil)
    state = File.join(home, ".local", "state", "workspace", workspace)
    FileUtils.mkdir_p(state)
    history = Workspace::WorkQueueHistory.new(path: File.join(state, "work-queue-history.jsonl"))
    item = {kind: "workflow", spec: {"workflow" => "rpiv-auto-approve-v2", "prompt" => "Do #{id}"}, dedupe_key: "task-list:wr_1/#{id}"}
    return history.append(item.transform_keys(&:to_s).merge("id" => "aaaa0001", "outcome" => outcome)) if outcome
    Workspace::WorkQueueStore.new(path: File.join(state, "work-queue.json"), history: history).transaction { |queue| queue.add(**item) }
  end

  # @return [Array(Hash, Integer)] the document the step's exec proof printed, and its exit status
  def run_check(step_id, queue: "")
    step = catalog.find("explore-to-queue").to_h["steps"].find { |each| each["id"] == step_id }
    template = step["require"].filter_map { |entry| entry["exec"] }.first
    argv = Workspace::WorkflowArgv.render(template, lists: {},
      scalars: {"artifacts" => artifacts, "inputs.queue" => queue, "workspace" => "app", "run" => "wr_1"})
    env = {"PATH" => "#{bin}:#{ENV.fetch("PATH")}", "HOME" => home, "TMPDIR" => home,
           "TMUX" => nil, "TMUX_PANE" => nil, "XDG_CONFIG_HOME" => nil, "XDG_STATE_HOME" => nil}
    out, err, status = Open3.capture3(env, *argv, chdir: checkout)
    # The CLI says the same in words there; a Ruby error of the check itself would name its -e program.
    expect(err).not_to include("-e:")
    [JSON.parse(out), status.exitstatus]
  end

  describe "tasks" do
    it "passes a list every task of which would be added to the named queue, and queues nothing" do
      write_list(task("T2", needs: ["T1"]), task("T1"))

      document, code = run_check("tasks", queue: "other")

      expect(code).to eq(0)
      expect(document).to include("status" => "dry_run", "queue" => "other")
      expect(document["results"].map { |row| [row.dig("source", "task"), row["outcome"]] }).to eq([%w[T1 would_add], %w[T2 would_add]])
      expect(Dir.glob(File.join(home, "**", "work-queue.json"), File::FNM_DOTMATCH)).to eq([])
    end

    it "checks the list against the run's own workspace when no queue was named" do
      write_list(task("T1"))

      document, code = run_check("tasks")

      expect([code, document["queue"]]).to eq([0, "app"])
    end

    it "fails a list with a cycle and says which tasks" do
      write_list(task("T1", needs: ["T2"]), task("T2", needs: ["T1"]))

      document, code = run_check("tasks", queue: "other")

      expect([code, document["code"]]).to eq([1, "invalid_task_list"])
      expect(document["details"]["problems"]).to eq(["needs form a cycle: T1 -> T2 -> T1"])
    end

    it "fails a list that names an unknown workflow and says which" do
      write_list(task("T1", workflow: "nope"))

      document, code = run_check("tasks", queue: "other")

      expect([code, document["code"]]).to eq([1, "invalid_task_list"])
      expect(document["details"]["problems"]).to contain_exactly(a_string_starting_with('T1: No workflow named "nope"'))
    end

    it "fails when tasks.json was never written, and says which file" do
      document, code = run_check("tasks", queue: "other")

      expect(code).to eq(1)
      expect(document["error"]).to include(File.join(artifacts, "tasks.json"))
    end

    it "fails when the queue's workspace is unknown, and names it" do
      write_list(task("T1"))

      document, code = run_check("tasks", queue: "gone")

      expect([code, document["code"], document["error"]]).to eq([1, "unknown_workspace", "Unknown workspace 'gone'"])
    end

    {"is still queued" => [nil, "unchanged"], "succeeded" => %w[succeeded unchanged], "failed" => %w[failed not_queued]}.each do |state, (ended, outcome)|
      it "fails a list whose id was used before when one of its tasks #{state}, though the rest would be added" do
        write_list(task("T1"), task("T2"))
        know_task("other", "T1", outcome: ended)

        document, code = run_check("tasks", queue: "other")

        expect(document["ok"]).to be(true)
        expect(document["results"].map { |row| row["outcome"] }).to eq([outcome, "would_add"])
        expect(code).to eq(1)
      end
    end
  end
end
