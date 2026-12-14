require "spec_helper"
require "stringio"
require "json"

RSpec.describe Workspace::CLI::WorkQueue do
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:row) { {"outcome" => "added", "id" => "3fa9", "position" => 1, "kind" => "workflow"} }
  let(:command) do
    instance_double(Workspace::Commands::WorkQueue,
      add: [row], add_list: [row], rm: [row], move: [row], edit: [row], hold: [row], release: [row], enable: [row], disable: [row], resume: [row], skip: [row], cancel: [row], advance: [row],
      history_clear: [row], action_extra: {"queue" => "app", "revision" => 4},
      watch_list: {exit_code: 0}, watch_active: {exit_code: 0},
      list: {"queues" => [{"workspace" => "app"}], "warnings" => []}, status: {"queues" => [], "warnings" => []},
      show: {"workspace" => "app", "item" => {"id" => "3fa9"}, "next_actions" => [], "warnings" => []},
      active: {"workspace" => "app", "item" => nil, "next_actions" => [], "warnings" => []},
      graph: {"workspace" => "app", "graph" => {"nodes" => [], "edges" => []}, "warnings" => []},
      history_list: {"entries" => [], "next_actions" => [], "warnings" => []},
      history_show: {"workspace" => "app", "entry" => {"id" => "3fa9"}, "next_actions" => [], "warnings" => []})
  end

  def invocation
    @invocation ||= Workspace::CLI::Invocation.new(output: Workspace::OutputGate.new(out), error_output: err, exit_handler: FakeExitHandler, help_asked: false, quiet: false, env: {})
  end

  def run(*args, verb: "work-queue")
    described_class.new(work_queue_command: command, common: Workspace::CLI::Common.new).call(verb, args, invocation)
    nil
  rescue FakeSystemExit => e
    e.status
  end

  def usage_error(*args)
    expect { run(*args) }.to raise_error(Workspace::UsageError) { |e| return e.message }
  end

  describe "graph" do
    it "reads one workspace's queue, or a project's with --project" do
      run("graph")
      run("graph", "--project", "api")

      expect(command).to have_received(:graph).with(name: nil, project: nil)
      expect(command).to have_received(:graph).with(name: nil, project: "api")
    end

    it "gives one JSON document under graph" do
      run("graph", "--json")

      doc = JSON.parse(out.string)
      expect(doc["graph"]).to eq("nodes" => [], "edges" => [])
      expect(doc["workspace"]).to eq("app")
    end

    it "refuses an argument, a flag it does not take and both --name and --project" do
      expect(usage_error("graph", "ab12")).to include("Unexpected argument: ab12")
      expect(usage_error("graph", "--watch")).to include("--watch does not apply to 'work-queue graph'")
      expect(usage_error("graph", "--name", "a", "--project")).to include("Give only one of --name and --project")
    end
  end

  describe "add" do
    it "queues a workflow item from its id, --ref, --prompt and each --input" do
      run("add", "workflow", "rpiv", "--ref", "PROJ-1", "--prompt", "Do it", "--input", "a=1", "--input", "b=x=y")

      expect(command).to have_received(:add).with(kind: "workflow", spec: {"workflow" => "rpiv", "ref" => "PROJ-1", "prompt" => "Do it", "inputs" => {"a" => "1", "b" => "x=y"}},
        name: nil, position: :bottom, headless: false, on_fail: "stop", dedupe_key: nil, project: nil, target: nil, worktree: false, base: nil, needs: [])
    end

    describe "--needs" do
      it "passes each need with its level, completed by default, for both kinds and on a project queue" do
        run("add", "workflow", "rpiv", "--needs", "ab12", "--needs", "cd34:merged", "--needs", "ef56:completed")
        run("add", "go", "PROJ-1", "--needs", "ab12:merged", "--project", "api")

        expect(command).to have_received(:add).with(hash_including(kind: "workflow",
          needs: [{"item" => "ab12", "until" => "completed"}, {"item" => "cd34", "until" => "merged"}, {"item" => "ef56", "until" => "completed"}]))
        expect(command).to have_received(:add).with(hash_including(kind: "go", project: "api", needs: [{"item" => "ab12", "until" => "merged"}]))
      end

      it "refuses an empty id and any other word after the colon" do
        expect(usage_error("add", "workflow", "rpiv", "--needs", ":merged")).to include("with an item id first")
        expect(usage_error("add", "workflow", "rpiv", "--needs", "")).to include("with an item id first")
        expect(usage_error("add", "workflow", "rpiv", "--needs", "ab12:done")).to include("give completed or merged")
        expect(usage_error("add", "workflow", "rpiv", "--needs", "ab12:")).to include("give completed or merged")
        expect(command).not_to have_received(:add)
      end

      it "refuses it with --from and --from-run, and on another verb" do
        expect(usage_error("add", "--from", "t.json", "--needs", "ab12")).to include("--needs can't be used with --from: the list gives each task's needs")
        expect(usage_error("add", "--from-run", "wr_1", "--needs", "ab12")).to include("--needs can't be used with --from-run")
        expect(usage_error("list", "--needs", "ab12")).to include("--needs does not apply to 'work-queue list'")
      end
    end

    it "passes --worktree and --base for both kinds" do
      run("add", "workflow", "rpiv", "--worktree", "--base", "origin/next")
      run("add", "go", "PROJ-1", "--worktree")

      expect(command).to have_received(:add).with(hash_including(kind: "workflow", worktree: true, base: "origin/next"))
      expect(command).to have_received(:add).with(hash_including(kind: "go", worktree: true, base: nil))
    end

    [["workflow", "rpiv"], ["--from", "t.json"]].each do |words|
      it "refuses a --base without --worktree, and one that is blank or starts with -, for add #{words.first}" do
        expect(usage_error("add", *words, "--base", "main")).to include("--base needs --worktree")
        expect(usage_error("add", *words, "--worktree", "--base", "-x")).to eq("--base needs a branch, tag or commit, not \"-x\".")
        expect(usage_error("add", *words, "--worktree", "--base", " ")).to include("--base needs a branch, tag or commit")
        expect(command).not_to have_received(:add)
        expect(command).not_to have_received(:add_list)
      end
    end

    it "refuses --worktree and --base on another verb" do
      expect(usage_error("list", "--worktree")).to include("--worktree does not apply to 'work-queue list'")
      expect(usage_error("move", "3fa9", "--base", "main")).to include("--base does not apply to 'work-queue move'")
    end

    it "passes --project and --target to add" do
      run("add", "workflow", "rpiv", "--project", "api", "--target", "api.wt")

      expect(command).to have_received(:add).with(hash_including(project: "api", target: "api.wt", name: nil))
    end

    it "passes a bare --project to add" do
      run("add", "workflow", "rpiv", "--project")

      expect(command).to have_received(:add).with(hash_including(project: true, target: nil))
    end

    it "refuses --target without --project" do
      expect(usage_error("add", "workflow", "rpiv", "--target", "api.wt")).to include("--target needs --project")
    end

    it "refuses --name with --project" do
      expect(usage_error("add", "workflow", "rpiv", "--name", "other", "--project", "api")).to include("Give only one of --name and --project")
    end

    it "queues a go item with --text and --workflow" do
      run("add", "go", "Fix it", "--text", "--workflow", "bugfix")

      expect(command).to have_received(:add).with(hash_including(kind: "go", spec: {"argument" => "Fix it", "text" => true, "workflow" => "bugfix"}))
    end

    it "refuses a go item with neither ARG nor --text" do
      expect(usage_error("add", "go")).to include("needs an ARG")
      expect(usage_error("add", "go", "--text")).to include("needs an ARG")
    end

    {
      ["--top"] => :top,
      ["--after-current"] => :after_current,
      ["--before", "ab12"] => {before: "ab12"},
      ["--after", "ab12"] => {after: "ab12"}
    }.each do |flags, position|
      it "places the item for #{flags.join(" ")}" do
        run("add", "workflow", "rpiv", *flags)

        expect(command).to have_received(:add).with(hash_including(position: position))
      end
    end

    it "passes --headless, --on-fail, --dedupe-key and --name" do
      run("add", "workflow", "rpiv", "--headless", "--on-fail", "continue", "--dedupe-key", "k1", "--name", "other")

      expect(command).to have_received(:add).with(hash_including(headless: true, on_fail: "continue", dedupe_key: "k1", name: "other"))
    end

    it "prints a JSON action document with the queue and revision beside the results" do
      run("add", "workflow", "rpiv", "--json")

      doc = JSON.parse(out.string)
      expect(doc).to include("action" => "work-queue add", "status" => "ok", "queue" => "app", "revision" => 4)
      expect(doc["results"]).to eq([{"workspace" => "app"}.merge(row)])
    end

    it "refuses two positions" do
      expect(usage_error("add", "workflow", "rpiv", "--top", "--after", "x")).to include("Give only one of --top, --after-current, --before and --after")
    end

    it "refuses an unknown kind and a missing one" do
      expect(usage_error("add", "agent-run", "x")).to include("Unknown kind: agent-run")
      expect(usage_error("add")).to include("Missing kind")
    end

    it "refuses a workflow item with no id, and go flags on it" do
      expect(usage_error("add", "workflow")).to include("needs a workflow ID")
      expect(usage_error("add", "workflow", "rpiv", "--text")).to include("--text applies to 'add go'")
    end

    it "refuses workflow flags on a go item, --text with no text, a bad --on-fail and a bad --input" do
      expect(usage_error("add", "go", "X", "--ref", "1")).to include("--ref applies to 'add workflow'")
      expect(usage_error("add", "workflow", "rpiv", "--on-fail", "halt")).to include("Unknown --on-fail")
      expect(usage_error("add", "workflow", "rpiv", "--input", "novalue")).to include("KEY=VALUE")
    end
  end

  describe "add with a task list" do
    let(:defaults) { {from: nil, from_run: nil, name: nil, project: nil, target: nil, headless: false, on_fail: "stop", retry_failed: false, dry_run: false, worktree: false, base: nil} }

    def doc = JSON.parse(out.string)

    {
      ["--from", "tasks.json"] => {from: "tasks.json"},
      ["--from-run", "wr_1"] => {from_run: "wr_1"},
      ["--from", "tasks.json", "--retry-failed"] => {from: "tasks.json", retry_failed: true},
      ["--from-run", "wr_1", "--dry-run"] => {from_run: "wr_1", dry_run: true},
      ["--from", "t.json", "--name", "other", "--headless", "--on-fail", "continue"] => {from: "t.json", name: "other", headless: true, on_fail: "continue"},
      ["--from", "t.json", "--project", "api", "--target", "api.wt"] => {from: "t.json", project: "api", target: "api.wt"},
      ["--from", "t.json", "--worktree", "--base", "main"] => {from: "t.json", worktree: true, base: "main"},
      ["--from", "t.json", "--project"] => {from: "t.json", project: true}
    }.each do |flags, expected|
      it "passes #{flags.join(" ")} to add_list" do
        expect(run("add", *flags)).to be_nil

        expect(command).to have_received(:add_list).with(defaults.merge(expected))
        expect(command).not_to have_received(:add)
      end
    end

    it "refuses both list flags together" do
      expect(usage_error("add", "--from", "t.json", "--from-run", "wr_1")).to eq("Give only one of --from and --from-run.")
    end

    it "refuses a positional word" do
      expect(usage_error("add", "workflow", "rpiv", "--from", "t.json")).to include("Unexpected argument: workflow. --from takes no kind or ID")
      expect(usage_error("add", "go", "--from-run", "wr_1")).to include("Unexpected argument: go. --from-run takes no kind or ID")
    end

    {
      ["--top"] => "work-queue move", ["--after-current"] => "work-queue move", ["--before", "ab12"] => "work-queue move", ["--after", "ab12"] => "work-queue move",
      ["--dedupe-key", "k"] => "the list says", ["--ref", "1"] => "the list says", ["--prompt", "x"] => "the list says", ["--input", "a=1"] => "the list says",
      ["--text"] => "the list says", ["--workflow", "rpiv"] => "the list says"
    }.each do |flags, reason|
      it "refuses #{flags.first} by name" do
        expect(usage_error("add", "--from", "t.json", *flags)).to start_with("#{flags.first} can't be used with --from: ").and include(reason)
        expect(usage_error("add", "--from-run", "wr_1", *flags)).to start_with("#{flags.first} can't be used with --from-run: ")
        expect(command).not_to have_received(:add_list)
      end
    end

    it "refuses --dry-run and --retry-failed without a list" do
      expect(usage_error("add", "workflow", "rpiv", "--dry-run")).to eq("--dry-run needs a task list: give --from PATH or --from-run RUN.")
      expect(usage_error("add", "--retry-failed")).to eq("--retry-failed needs a task list: give --from PATH or --from-run RUN.")
      expect(command).not_to have_received(:add)
    end

    it "refuses an unknown --on-fail, --target without --project and --name with --project" do
      expect(usage_error("add", "--from", "t.json", "--on-fail", "halt")).to include("Unknown --on-fail: halt")
      expect(usage_error("add", "--from", "t.json", "--target", "api.wt")).to include("--target needs --project")
      expect(usage_error("add", "--from", "t.json", "--name", "a", "--project", "api")).to include("Give only one of --name and --project")
    end

    it "refuses the list flags on another verb" do
      expect(usage_error("list", "--from", "t.json")).to include("--from does not apply to 'work-queue list'")
      expect(usage_error("enable", "--dry-run")).to include("--dry-run does not apply to 'work-queue enable'")
    end

    it "names the list flags when add is given nothing" do
      expect(usage_error("add")).to include("Missing kind: one of workflow, go, or give a task list with --from PATH or --from-run RUN")
    end

    it "prints one result per task, with the warnings of the call on the document" do
      warning = {"code" => "run_not_completed", "message" => "Run wr_1 is not completed."}
      rows = [row.merge("warnings" => [warning]), row.merge("id" => "b71c", "position" => 2)]
      allow(command).to receive(:add_list).and_return(rows)

      expect(run("add", "--from-run", "wr_1", "--json")).to be_nil
      expect(doc).to include("action" => "work-queue add", "status" => "ok", "queue" => "app", "revision" => 4, "warnings" => [warning])
      expect(doc["results"]).to eq(rows.map { |each| {"workspace" => "app"}.merge(each) })
    end

    it "answers ok and exits 0 when tasks that failed before were left out" do
      allow(command).to receive(:add_list).and_return([row.merge("outcome" => "not_queued", "last_outcome" => "failed")])

      expect(run("add", "--from", "t.json", "--json")).to be_nil
      expect(doc["status"]).to eq("ok")
      expect(doc["results"].first).to include("outcome" => "not_queued", "last_outcome" => "failed")
    end

    it "gives a dry run the status dry_run and exits 0, with and without --json" do
      allow(command).to receive(:add_list).and_return([row.merge("outcome" => "would_add", "id" => nil, "position" => nil)])

      expect(run("add", "--from", "t.json", "--dry-run")).to be_nil
      expect(out.string).to eq("")
      expect(run("add", "--from", "t.json", "--dry-run", "--json")).to be_nil
      expect(doc).to include("status" => "dry_run", "queue" => "app")
      expect(doc["results"].first).to include("outcome" => "would_add")
    end

    describe "a refused list, through the whole CLI" do
      let(:problems) { ["T1: unknown workflow 'nope'", "T2: needs T9, which is not in the list"] }

      def whole_cli
        unused = %i[launch_command kill_command finish_command start_command stop_command focus_command tile_command layout_command resize_command
          init_command repair_command cleanup_command prune_command claude_command lookup_command update_pane_command run_command run_result_store
          run_and_report_command capture_command wait_until_content_command lock_command dev_command parent_command session_event_command
          config_command statusline_command ask_command].to_h { |key| [key, nil] }
        CLITestHelpers.build_cli(config: Workspace::Config.new, state: CLITestHelpers::FakeState.new, project_config: CLITestHelpers::FakeProjectConfig.new({}), git: FakeGit.new,
          window_manager: CLITestHelpers::FakeWindowManager.new, doctor: CLITestHelpers::FakeDoctor.new, project_settings: CLITestHelpers::FakeProjectSettings.new,
          hook_runner: CLITestHelpers::FakeHookRunner.new, project_detector: instance_double(Workspace::ProjectDetector, detect: "app"), lineage: CLITestHelpers::FakeLineage.new,
          logger: Workspace::Logger.new(output: err), output: Workspace::OutputGate.new(out), error_output: err, exit_handler: FakeExitHandler,
          input: StringIO.new, working_dir: "/src/app", launch_mode: CLITestHelpers.launch_mode(headless: false), env: {}, work_queue_command: command, **unused)
      end

      before do
        allow(command).to receive(:add_list).and_raise(Workspace::Error.new("The task list t.json has 2 problems:\n#{problems.join("\n")}", code: "invalid_task_list",
          details: {"source" => "t.json", "problems" => problems, "count" => 2}))
      end

      [[], ["--dry-run"]].each do |flags|
        it "is an error document with every problem and exit 1 for --json #{flags.join}".strip do
          expect { whole_cli.run(["work-queue", "add", "--from", "t.json", "--json", *flags]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
          expect(doc).to include("ok" => false, "code" => "invalid_task_list", "details" => {"source" => "t.json", "problems" => problems, "count" => 2})
        end

        it "prints every problem and exits 1 without --json #{flags.join}".strip do
          expect { whole_cli.run(["work-queue", "add", "--from", "t.json", *flags]) }.to raise_error(FakeSystemExit) { |e| expect(e.status).to eq(1) }
          expect(err.string).to include(*problems)
          expect(out.string).to eq("")
        end
      end
    end
  end

  describe "hold and release" do
    it "passes the item id with --name or --project to each verb" do
      run("hold", "3fa9")
      run("release", "3fa9", "--project", "api")

      expect(command).to have_received(:hold).with(id: "3fa9", name: nil, project: nil)
      expect(command).to have_received(:release).with(id: "3fa9", name: nil, project: "api")
    end

    it "gives a document with the queue and its revision under --json" do
      run("hold", "3fa9", "--json")

      doc = JSON.parse(out.string)
      expect(doc["queue"]).to eq("app")
      expect(doc["results"].first).to include("id" => "3fa9", "workspace" => "app")
    end

    it "needs one item id and takes no other flag" do
      expect(usage_error("hold")).to include("work-queue hold needs an item ID")
      expect(usage_error("release", "a", "b")).to include("Unexpected argument: b")
      expect(usage_error("hold", "3fa9", "--top")).to include("--top does not apply to 'work-queue hold'")
    end
  end

  describe "edit" do
    it "passes the prompt, inputs, on-fail and revision" do
      run("edit", "3fa9", "--prompt", "Hi there", "--input", "a=1", "--input", "b=x=y", "--on-fail", "continue", "--if-revision", "7", "--project", "api")

      expect(command).to have_received(:edit).with(id: "3fa9", name: nil, project: "api", prompt: "Hi there", inputs: {"a" => "1", "b" => "x=y"}, on_fail: "continue", if_revision: 7)
    end

    it "takes one change alone, and gives a document under --json" do
      run("edit", "3fa9", "--on-fail", "stop", "--json")

      expect(command).to have_received(:edit).with(hash_including(prompt: nil, inputs: {}, on_fail: "stop", if_revision: nil))
      expect(JSON.parse(out.string)["results"].first).to include("id" => "3fa9")
    end

    it "needs an id and at least one change, and refuses bad values and other flags" do
      expect(usage_error("edit")).to include("needs an item ID")
      expect(usage_error("edit", "3fa9")).to include("needs a change: give --prompt, --input or --on-fail")
      expect(usage_error("edit", "3fa9", "--input", "nokey")).to include("--input needs KEY=VALUE")
      expect(usage_error("edit", "3fa9", "--prompt", "")).to include("--prompt needs text")
      expect(usage_error("edit", "3fa9", "--prompt", "  \n ", "--on-fail", "continue")).to include("--prompt needs text")
      expect(usage_error("edit", "3fa9", "--on-fail", "maybe")).to include("Unknown --on-fail")
      expect(usage_error("edit", "3fa9", "--prompt", "x", "--if-revision", "x")).to include("whole number")
      expect(usage_error("edit", "3fa9", "--prompt", "x", "--top")).to include("--top does not apply to 'work-queue edit'")
    end
  end

  describe "move" do
    {
      ["--before", "b1"] => {before: "b1", after: nil, top: false, bottom: false},
      ["--after", "b1"] => {before: nil, after: "b1", top: false, bottom: false},
      ["--top"] => {before: nil, after: nil, top: true, bottom: false},
      ["--bottom"] => {before: nil, after: nil, top: false, bottom: true}
    }.each do |flags, expected|
      it "moves for #{flags.join(" ")}" do
        run("move", "3fa9", *flags)

        expect(command).to have_received(:move).with(id: "3fa9", name: nil, project: nil, if_revision: nil, **expected)
      end
    end

    it "passes --if-revision as a number" do
      run("move", "3fa9", "--top", "--if-revision", "7")

      expect(command).to have_received(:move).with(hash_including(if_revision: 7))
    end

    it "moves in a project's own queue with --project" do
      run("move", "3fa9", "--top", "--project", "api")

      expect(command).to have_received(:move).with(hash_including(id: "3fa9", name: nil, project: "api", top: true))
      expect(usage_error("move", "3fa9", "--top", "--name", "a", "--project", "api")).to include("Give only one of --name and --project")
    end

    it "refuses no position, two positions, no id and a bad revision" do
      expect(usage_error("move", "3fa9")).to include("Give exactly one of --before, --after, --top and --bottom")
      expect(usage_error("move", "3fa9", "--top", "--bottom")).to include("Give exactly one")
      expect(usage_error("move", "--top")).to include("needs an item ID")
      expect(usage_error("move", "3fa9", "--top", "--if-revision", "x")).to include("whole number")
    end
  end

  describe "the other actions" do
    it "cancels the current item, or one by id, with --and-continue" do
      run("cancel")
      run("cancel", "3fa9", "--and-continue")

      expect(command).to have_received(:cancel).with(id: nil, name: nil, project: nil, and_continue: false)
      expect(command).to have_received(:cancel).with(id: "3fa9", name: nil, project: nil, and_continue: true)
    end

    it "skips the held item or one by id" do
      run("skip")
      run("skip", "3fa9")

      expect(command).to have_received(:skip).with(id: nil, name: nil, project: nil)
      expect(command).to have_received(:skip).with(id: "3fa9", name: nil, project: nil)
    end

    it "skips and cancels in a project's own queue with --project" do
      run("skip", "3fa9", "--project", "api")
      run("cancel", "--project", "api", "--and-continue")

      expect(command).to have_received(:skip).with(id: "3fa9", name: nil, project: "api")
      expect(command).to have_received(:cancel).with(id: nil, name: nil, project: "api", and_continue: true)
    end

    it "removes every id given" do
      run("rm", "a1", "b2", "--name", "other")
      run("rm", "a1", "--project", "api")

      expect(command).to have_received(:rm).with(ids: %w[a1 b2], name: "other", project: nil)
      expect(command).to have_received(:rm).with(ids: %w[a1], name: nil, project: "api")
      expect(usage_error("rm", "a1", "--name", "a", "--project")).to include("Give only one of --name and --project")
      expect(usage_error("rm")).to include("needs at least one item ID")
    end

    %w[enable disable resume].each do |verb|
      it "calls #{verb} for the named workspace, or the project's own queue with --project" do
        run(verb, "--name", "other")
        run(verb, "--project", "api")
        run(verb, "--project")

        expect(command).to have_received(verb.to_sym).with(name: "other", project: nil)
        expect(command).to have_received(verb.to_sym).with(name: nil, project: "api")
        expect(command).to have_received(verb.to_sym).with(name: nil, project: true)
      end
    end

    it "advances the named workspace, or a project's own queue with --project" do
      run("advance", "--name", "other")
      run("advance", "--project", "api")
      run("advance", "--project")

      expect(command).to have_received(:advance).with(name: "other", project: nil)
      expect(command).to have_received(:advance).with(name: nil, project: "api")
      expect(command).to have_received(:advance).with(name: nil, project: true)
      expect(usage_error("advance", "--name", "a", "--project")).to include("Give only one of --name and --project")
    end

    it "answers to wq" do
      run("enable", verb: "wq")

      expect(command).to have_received(:enable).with(name: nil, project: nil)
    end

    it "passes enable only the limits given, as whole numbers" do
      run("enable", "--max-runs", "2", "--name", "other")
      run("enable", "--max-tokens", "900000", "--project", "api")
      run("enable", "--max-runs", "1", "--max-tokens", "999999999999")

      expect(command).to have_received(:enable).with(name: "other", project: nil, max_runs: 2)
      expect(command).to have_received(:enable).with(name: nil, project: "api", max_tokens: 900_000)
      expect(command).to have_received(:enable).with(name: nil, project: nil, max_runs: 1, max_tokens: 999_999_999_999)
    end

    %w[--max-runs --max-tokens].each do |flag|
      ["0", "-1", "1.5", "two", "", "07", "1000000000000", "5\n6"].each do |value|
        it "refuses #{flag} #{value.inspect}" do
          expect(usage_error("enable", flag, value)).to eq("#{flag} must be a whole number from 1 up, at most 12 digits, got #{value.inspect}.")
          expect(command).not_to have_received(:enable)
        end
      end

      it "refuses #{flag} on another verb" do
        %w[disable resume advance add status].each do |verb|
          expect(usage_error(verb, flag, "2")).to include("#{flag} does not apply to 'work-queue #{verb}'")
        end
      end
    end

    it "refuses a flag that does not belong to the verb" do
      expect(usage_error("enable", "--top")).to include("--top does not apply to 'work-queue enable'")
      expect(usage_error("history", "clear", "--all", "--project")).to include("does not apply")
      expect(usage_error("bogus")).to include("Unknown work-queue subcommand")
    end
  end

  describe "reads" do
    it "lists a project read-only for --project, with and without a name" do
      run("list", "--project")
      run("status", "--project", "api")

      expect(command).to have_received(:list).with(name: nil, project: true)
      expect(command).to have_received(:status).with(name: nil, project: "api")
      expect(usage_error("list", "--name", "a", "--project")).to include("Give only one of --name and --project")
    end

    it "shows and reads the active item" do
      run("show", "3fa9", "--name", "other")
      run("active")

      expect(command).to have_received(:show).with(id: "3fa9", name: "other", project: nil)
      expect(command).to have_received(:active).with(name: nil, project: nil)
      expect(usage_error("show")).to include("needs an item ID")
    end

    it "passes --project to show and active, and still refuses it with --name" do
      run("show", "3fa9", "--project", "api")
      run("active", "--project")

      expect(command).to have_received(:show).with(id: "3fa9", name: nil, project: "api")
      expect(command).to have_received(:active).with(name: nil, project: true)
      expect(usage_error("show", "3fa9", "--name", "a", "--project")).to include("Give only one of --name and --project")
      expect(usage_error("active", "--name", "a", "--project")).to include("Give only one of --name and --project")
    end

    it "wraps the command's Hash in a JSON document under --json" do
      run("show", "3fa9", "--json")

      expect(JSON.parse(out.string)).to eq("schema_version" => 1, "ok" => true, "item" => {"id" => "3fa9"}, "warnings" => [],
        "workspace" => "app", "next_actions" => [])
    end

    it "prints nothing itself without --json" do
      run("list")

      expect(out.string).to eq("")
    end
  end

  describe "--watch" do
    it "hands list and active to the watch methods with the default interval" do
      expect(run("list", "--watch", "--project")).to be_nil
      run("active", "--watch", "--name", "other")

      expect(command).to have_received(:watch_list).with(name: nil, project: true, interval: 2.0)
      expect(command).to have_received(:watch_active).with(name: "other", project: nil, interval: 2.0)
      expect(command).not_to have_received(:list)
      expect(command).not_to have_received(:active)
    end

    it "passes --interval through as a Float" do
      run("list", "--watch", "--interval", "0.5")
      run("active", "--interval", "3", "--watch")

      expect(command).to have_received(:watch_list).with(name: nil, project: nil, interval: 0.5)
      expect(command).to have_received(:watch_active).with(name: nil, project: nil, interval: 3.0)

      run("active", "--watch", "--project", "api")
      expect(command).to have_received(:watch_active).with(name: nil, project: "api", interval: 2.0)
    end

    it "exits with a non-zero exit code of the watch" do
      allow(command).to receive(:watch_list).and_return(exit_code: 4)

      expect(run("list", "--watch")).to eq(4)
    end

    it "refuses --watch with --json, --interval without --watch and an interval of 0 or less" do
      expect(usage_error("list", "--watch", "--json")).to include("cannot be combined with --json")
      expect(usage_error("active", "--interval", "1")).to include("--interval needs --watch")
      expect(usage_error("list", "--watch", "--interval", "0")).to include("above 0")
      expect(usage_error("list", "--watch", "--interval", "-1")).to include("above 0")
      expect(usage_error("list", "--watch", "--interval", "1e400")).to include("above 0")
    end

    it "refuses --watch and --interval on other verbs" do
      expect(usage_error("status", "--watch")).to include("--watch does not apply to 'work-queue status'")
      expect(usage_error("show", "3fa9", "--interval", "2")).to include("--interval does not apply to 'work-queue show'")
    end
  end

  describe "history" do
    it "lists with --since, --before, --state and --project, parsing dates" do
      run("history", "list", "--since", "2026-01-02", "--before", "2026-02-03T04:05:06Z", "--state", "failed", "--project")

      expect(command).to have_received(:history_list).with(name: nil, project: true, since: Time.parse("2026-01-02"),
        before: Time.utc(2026, 2, 3, 4, 5, 6), state: "failed")
    end

    it "shows one finished item, of a workspace or a project's own history" do
      run("history", "show", "3fa9")
      run("history", "show", "3fa9", "--project", "api")

      expect(command).to have_received(:history_show).with(id: "3fa9", name: nil, project: nil)
      expect(command).to have_received(:history_show).with(id: "3fa9", name: nil, project: "api")
    end

    it "clears with --before or --all, and --yes" do
      run("history", "clear", "--before", "2026-01-02", "--yes")
      run("history", "clear", "--all", "--json", "--yes")

      expect(command).to have_received(:history_clear).with(name: nil, before: Time.parse("2026-01-02"), all: false, yes: true, json: false)
      expect(command).to have_received(:history_clear).with(name: nil, before: nil, all: true, yes: true, json: true)
    end

    it "refuses clear with neither or both of --before and --all" do
      expect(usage_error("history", "clear")).to include("Give exactly one of --before DATE and --all")
      expect(usage_error("history", "clear", "--all", "--before", "2026-01-02")).to include("Give exactly one")
    end

    it "refuses a bad date, an unknown state, an unknown sub-verb and a missing one" do
      expect(usage_error("history", "list", "--since", "yesterday")).to include("--since needs a date")
      expect(usage_error("history", "list", "--state", "weird")).to include("Unknown state")
      expect(usage_error("history", "nope")).to include("Unknown history subcommand")
      expect(usage_error("history")).to include("Missing history subcommand")
      expect(usage_error("history", "show", "3fa9", "--all")).to include("--all does not apply to 'work-queue history show'")
    end
  end

  describe "advance and cancel --and-continue status" do
    def rows_of(*outcomes)
      outcomes.map { |o| {"outcome" => o, "id" => "aa", "position" => nil, "kind" => "workflow"} }
    end

    def doc
      JSON.parse(out.string)
    end

    it "is failed with exit 1 when the only row is a launch_failed" do
      allow(command).to receive(:advance).and_return(rows_of("launch_failed"))

      expect(run("advance", "--json")).to eq(1)
      expect(doc).to include("status" => "failed")
      expect(doc["results"].first).to include("outcome" => "launch_failed")
    end

    it "is partial with exit 3 when some rows failed and others did not" do
      allow(command).to receive(:advance).and_return(rows_of("succeeded", "launch_failed"))

      expect(run("advance", "--json")).to eq(3)
      expect(doc["status"]).to eq("partial")
    end

    it "is ok, with no failing exit, when an interrupted start was requeued and started again" do
      allow(command).to receive(:advance).and_return(rows_of("requeued", "started"))

      expect(run("advance", "--json")).to be_nil
      expect(doc["status"]).to eq("ok")
    end

    %w[claim_lost interrupted].each do |outcome|
      it "counts #{outcome} as a failure without --json too" do
        allow(command).to receive(:advance).and_return(rows_of(outcome))

        expect(run("advance")).to eq(1)
      end
    end

    %w[failed cancelled].each do |outcome|
      it "counts a #{outcome} run the queue paused for as a failure" do
        resume = [Workspace::NextAction.build("work-queue resume", "--name", "app")]
        allow(command).to receive(:advance).and_return([rows_of(outcome).first.merge("next_actions" => resume)])

        expect(run("advance", "--json")).to eq(1)
        expect(doc["status"]).to eq("failed")
      end

      it "does not count a #{outcome} run under on_fail continue, where the queue did not pause" do
        allow(command).to receive(:advance).and_return(rows_of(outcome, "started"))

        expect(run("advance", "--json")).to be_nil
        expect(doc["status"]).to eq("ok")
      end
    end

    it "does not count a held item or a started one" do
      allow(command).to receive(:advance).and_return(rows_of("held", "started", "unchanged"))

      expect(run("advance", "--json")).to be_nil
      expect(doc["status"]).to eq("ok")
    end

    it "does not count the cancel row itself, but a failed pass row after it" do
      allow(command).to receive(:cancel).and_return(rows_of("cancelled", "started"))
      expect(run("cancel", "--and-continue", "--json")).to be_nil

      allow(command).to receive(:cancel).and_return(rows_of("cancelled", "launch_failed"))
      out.truncate(0)
      out.rewind
      expect(run("cancel", "--and-continue", "--json")).to eq(3)
      expect(doc["status"]).to eq("partial")
    end

    it "leaves a plain cancel alone" do
      allow(command).to receive(:cancel).and_return(rows_of("cancelled"))

      expect(run("cancel", "--json")).to be_nil
    end

    it "gives the project queue and its revision as the extra of advance --project --json" do
      allow(command).to receive(:action_extra).and_return({"queue" => "api", "revision" => 7})

      run("advance", "--project", "api", "--json")

      expect(command).to have_received(:action_extra).with(name: nil, project: "api")
      expect(doc).to include("queue" => "api", "revision" => 7)
    end
  end

  describe "help" do
    it "mentions the wq alias, and that the agent daemon advances an enabled queue" do
      run
      run("advance", "--help")
      run("list", "--help")

      expect(out.string).to include("`wq` is another name")
      expect(out.string).to include("The agent daemon runs this same pass")
      expect(out.string).to include("whether the workspace's agent daemon is up")
    end

    it "keeps the overview paragraph out of the headings, so --help --json reads it as one description" do
      run

      description = out.string.lines.map(&:chomp).drop_while { |l| !l.empty? }.take_while { |l| l != "Subcommands:" }
      expect(description.reject(&:empty?).grep(/\A\S.*:\z/)).to eq([])
    end
    it "prints the family page for a bare work-queue" do
      run

      expect(out.string).to start_with("Usage: workspace work-queue add workflow")
    end

    it "says on the enable page what running it again does to the limits" do
      run("enable", "--help")

      expect(out.string).to include("--max-runs N").and include("--max-tokens N")
      expect(out.string).to include("Running enable again on a queue that is already on, without limit flags, keeps its limits and its count.")
      expect(out.string).to include("Turning an off queue on without limit flags means no limits: any it had are removed.")
    end

    it "prints a verb's page for --help" do
      run("move", "--help")

      expect(out.string).to eq(Workspace::HelpPages.render(Workspace::HelpPages::WORK_QUEUE.fetch("move")).join("\n") + "\n")
    end
  end
end
