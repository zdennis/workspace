require "stringio"
require "tmpdir"

RSpec.describe Workspace::HelpPages do
  pages = described_class::COMMANDS

  # A collaborator that fails the example on any call, to show a request for help did no work.
  untouchable = Class.new do
    def method_missing(name, *, **)
      raise "unexpected call to #{name}"
    end

    def respond_to_missing?(*) = true
  end

  # A throwaway HOME, so no real state is read or written. Yields what the block builds a CLI from.
  def in_throwaway_home
    Dir.mktmpdir("workspace-help-pages") do |home|
      saved = ENV.to_h
      ENV.replace("HOME" => home, "PATH" => File.dirname(RbConfig.ruby))
      begin
        out = StringIO.new
        err = StringIO.new
        raise "#{Dir.home} is outside the throwaway HOME" unless Dir.home == home

        yield out, err, home
      ensure
        ENV.replace(saved)
      end
    end
  end

  # The real CLI over real collaborators.
  def with_cli
    in_throwaway_home do |out, err, home|
      cli = Workspace.build_cli(output: out, error_output: err, input: StringIO.new, env: {})
      yield cli, out, err, home
    end
  end

  # A CLI whose every command object and library is `untouchable` (any call fails the example), except the
  # ones given in +overrides+.
  def with_untouchable_cli(untouchable, **overrides)
    in_throwaway_home do |out, err, home|
      parameters = Workspace::CLI.instance_method(:initialize).parameters
      names = parameters.select { |kind, name| kind == :keyreq || name.match?(/_command\z|\Alibrary\z/) }.map(&:last)
      # Config only computes paths under the throwaway HOME; help text names them.
      collaborators = names.to_h { |name| [name, untouchable.new] }.merge(config: Workspace::Config.new).merge(overrides)
      cli = CLITestHelpers.build_cli(lineage: LineageSupport.lineage, output: out, error_output: err, input: StringIO.new, env: {}, **collaborators)
      yield cli, out, err, home
    end
  end

  describe "the tables" do
    it "name the same verbs as the tables the commands dispatch on" do
      expect(pages["plan"].keys).to eq(
        (Workspace::CLI::PlanSpine::PLAN_FLAGS.keys - ["task"]) + Workspace::CLI::PlanSpine::PLAN_TASK_FLAGS.keys.map { |verb| "task #{verb}" }
      )
      expect(pages["daemon"].keys).to match_array(Workspace::CLI::Agent::DAEMON_SUBCOMMANDS)
      expect(pages["library"].keys).to match_array(Workspace::CLI::LIBRARY_SUBCOMMANDS)
      expect(pages["workflow"].keys).to match_array(Workspace::CLI::Workflow::SUBCOMMANDS - ["learn"] + ["learn reflect", "learn backfill"])
      expect(pages["step"].keys).to eq(Workspace::CLI::Workflow::STEP_SUBCOMMANDS)
    end

    it "name the verbs of the commands whose verbs are not in a constant" do
      expect(pages["spine"].keys).to match_array(["show", "set", "check", "verify", "goal set", "start", "init"])
      expect(pages["binding"].keys).to match_array(%w[set show clear])
      expect(pages["review"].keys).to match_array(%w[show list])
      expect(pages["pr"].keys).to match_array(%w[create feedback])
      expect(pages["ticket"].keys).to match_array(%w[show list])
      expect(pages["goal"].keys).to match_array(%w[show list])
      expect(pages["work-queue"].keys).to match_array(
        (Workspace::CLI::WorkQueue::SUBCOMMANDS.keys - ["history"]) + Workspace::CLI::WorkQueue::HISTORY_SUBCOMMANDS.keys.map { |verb| "history #{verb}" }
      )
      expect(pages["pipeline"].keys).to match_array(%w[start advance status reset])
      expect(pages["notes"].keys).to eq(["dir"])
      expect(pages["instructions"].keys).to eq(["compose"])
      expect(pages["ui"].keys).to eq(["open", "open task", "open notes", "open inbox", "status"])
      expect(pages["event-log"].keys).to eq(%w[show compact])
      expect(pages["projects"].keys).to eq(%w[list show members stop kill])
      expect(pages["projects group"].keys).to match_array(%w[create add list show])
      expect(pages["config"].keys).to eq(%w[show set get unset list add remove edit keys validate])
      expect(pages["ask"].keys).to match_array(%w[list answer deliver withdraw])
      expect(pages["inbox"].keys).to match_array(%w[add list show edit done dismiss reopen snooze ack])
      expect(pages["agent-run"].keys).to eq(["command", "inject", "restart", "send", "queue", "queue list", "queue cancel", "examples"])
      expect(pages["handoff"].keys).to eq(%w[check new])
      expect(pages["skills"].keys).to eq(%w[install uninstall])
      expect(pages["template"].keys).to eq(Workspace::CLI::Template::SUBCOMMANDS.keys)
    end

    it "name the verbs of lock and dev, the hidden dev __run apart" do
      expect(pages["lock"].keys).to eq(%w[acquire release status clear instructions])
      expect(pages["dev"].keys).to eq(%w[up down status wait leave __run])
      expect(pages["dev"].select { |_, page| page[:hidden] }.keys).to eq(["__run"])
    end

    it "state the default poll the lock wait uses" do
      poll = pages["lock"]["acquire"][:options].to_h.fetch("--poll DURATION")
      expect(poll).to include("default: #{Workspace::Commands::Lock::DEFAULT_POLL_SECONDS})")
    end

    it "state the agent-run restart limits the code uses" do
      restart = pages["agent-run"]["restart"]
      expect(restart[:about].join(" ")).to include("up to #{Workspace::AgentRestart::QUIET_TIMEOUT}s")
      timeout = restart[:options].to_h.fetch("--timeout DURATION")
      expect(timeout).to include("default #{Workspace::AgentRestart::CONFIRM_TIMEOUT}s")
      expect(timeout).to include("at most #{Workspace::Commands::Agent::MAX_RESTART_TIMEOUT}s")
    end

    it "give each plan verb the flags PLAN_FLAGS and PLAN_TASK_FLAGS allow" do
      flags = lambda do |page|
        page[:options].map { |label, _| label.split.first.delete_prefix("--").delete_prefix("[no-]").tr("-", "_").to_sym }
      end
      pages["plan"].each do |key, page|
        verb = key.delete_prefix("task ")
        allowed = (verb == key) ? Workspace::CLI::PlanSpine::PLAN_FLAGS.fetch(verb) : Workspace::CLI::PlanSpine::PLAN_TASK_FLAGS.fetch(verb) + %i[name json]
        expect(flags.call(page)).to match_array(allowed), "plan #{key}"
      end
    end

    it "list only agent kinds the agent providers know" do
      kinds = Workspace::AgentProvider.all.map(&:key).join(", ")
      spawn = pages.values.flat_map(&:values).flat_map { |page| page[:options] }.select { |label, _| label.start_with?("--spawn", "--agent-kind") }
      expect(spawn).not_to be_empty
      spawn.each { |_, text| expect(text).to include(kinds) }
    end

    it "list the default timeout the readiness wait uses" do
      timeout = pages["workflow"]["start"][:options].to_h.fetch("--prompt-timeout DURATION")
      expect(timeout).to include("(default #{Workspace::AgentReadiness::DEFAULT_TIMEOUT}s)")
    end

    it "give every page a usage, summary, about, options and examples" do
      pages.each do |command, table|
        table.each do |key, page|
          expect(page.keys - [:hidden]).to eq(%i[usage summary about options examples]), "#{command} #{key}"
          expect(page[:usage].first).to start_with("#{command} #{key.split.first}"), "#{command} #{key}"
        end
      end
    end

    # Run each verb with each flag its page lists. Parsing comes first, so an unaccepted flag is reported on
    # stderr as an option error; once parsing succeeds the untouchable collaborators stop the command.
    option_errors = /invalid option|missing argument|invalid argument|ambiguous option|needless argument/
    checked = {
      "plan" => nil, "daemon" => nil, "workflow" => nil, "library" => nil, "spine" => nil, "binding" => nil,
      "step" => nil, "review" => nil, "pr" => nil, "ticket" => nil, "goal" => nil, "notes" => nil,
      "instructions" => nil, "ui" => nil, "skills" => nil, "template" => nil, "work-queue" => nil, "event-log" => ["show"],
      "projects" => %w[show members stop kill]
    }
    checked.each do |command, only|
      it "list only flags the #{command} parser accepts" do
        pages.fetch(command).each do |key, page|
          next if only && !only.include?(key)
          page[:options].each do |label, _|
            word = label.split(", ").first
            flag = word.split.first.sub("[no-]", "")
            takes_value = word.include?(" ") && !word.include?("[")
            value = label.include?("TYPE:ID") ? "shell:1" : "1"
            argv = command.split + key.split + (takes_value ? [flag, value] : [flag])
            with_untouchable_cli(untouchable) do |cli, _out, err, _home|
              begin
                cli.run(argv)
              rescue SystemExit, StandardError
                nil
              end
              expect(err.string).not_to match(option_errors), argv.join(" ")
            end
          end
        end
      end
    end
  end

  describe ".render" do
    let(:page) { {usage: ["plan x [--yes]", "plan y"], summary: "s", about: ["About it."], options: [["--yes", "Confirm"]], examples: []} }

    it "prints usage, summary, about and options, and no Examples section while there are none" do
      expect(described_class.render(page)).to eq([
        "Usage: workspace plan x [--yes]", "       workspace plan y", "", "s.", "", "About it.", "", "Options:",
        "    --yes                        Confirm", "    -h, --help                   Show this help"
      ])
    end

    it "writes the examples last, with the one separator" do
      lines = described_class.render(page.merge(examples: [["workspace plan x", "the usual case"]]))
      expect(lines.last(2)).to eq(["Examples:", "  workspace plan x#{described_class::EXAMPLE_SEPARATOR}the usual case"])
    end
  end

  describe ".value_flags" do
    it "registers every word of a label that has a metavar, and skips optional values" do
      page = {options: [["-n, --name NAME", "x"], ["--project [NAME]", "y"], ["--yes", "z"], ["--note TEXT", "w"]]}
      expect(described_class.value_flags(page)).to eq(%w[-n --name --note])
    end
  end

  describe ".lookup" do
    let(:table) { {"task" => {}, "task add" => {}, "show" => {}} }

    it "takes the longest leading match" do
      expect(described_class.lookup(table, %w[task add --help]).first).to eq("task add")
      expect(described_class.lookup(table, %w[task bogus --help]).first).to eq("task")
      expect(described_class.lookup(table, %w[show some-workspace --help]).first).to eq("show")
    end

    it "finds nothing when an option leads or the verb is unknown" do
      expect(described_class.lookup(table, %w[--help])).to be_nil
      expect(described_class.lookup(table, %w[--name x show])).to be_nil
      expect(described_class.lookup(table, %w[bogus --help])).to be_nil
    end

    it "lets a word that leads exactly one two-word verb find that verb" do
      local = {"goal set" => {}, "task add" => {}, "task move" => {}, "show" => {}}
      expect(described_class.lookup(local, %w[goal --help]).first).to eq("goal set")
      expect(described_class.lookup(local, %w[task --help])).to be_nil
      expect(described_class.lookup(local, %w[bogus --help])).to be_nil
    end

    it "prints the goal set page for spine goal --help" do
      with_cli do |cli, out, *|
        begin
          cli.run(%w[spine goal --help])
        rescue SystemExit
          nil
        end
        expect(out.string).to eq(described_class.render(described_class::SPINE.fetch("goal set")).join("\n") + "\n")
      end
    end
  end

  describe "--help before any work" do
    # Every verb with a page, so a new verb joins the list by being added to a table, plus the same
    # verbs with arguments in front of the help request.
    verbs = Workspace::HelpPages::COMMANDS.flat_map { |command, table| table.keys.map { |key| command.split + key.split } }
    with_arguments = [
      %w[workflow cancel wr_1], %w[workflow approve wr_1 --bogus], %w[library remove play/x --yes],
      %w[plan delete --yes], %w[plan delete --bogus], %w[daemon restart --all], %w[daemon restart my-app],
      %w[projects group create Billing], %w[spine start verify]
    ]

    def run_with_untouchable_collaborators(argv, untouchable)
      with_untouchable_cli(untouchable) do |cli, out, _err, home|
        cli.run(argv)
        expect(out.string).not_to be_empty
        expect(Dir.children(home)).to eq([])
        return out.string
      end
    end

    (verbs.map { |v| v + ["--help"] } + with_arguments.flat_map { |v| [v + ["--help"], v + ["-h"]] }).each do |argv|
      it "prints a page for 'workspace #{argv.join(" ")}' and calls nothing" do
        text = run_with_untouchable_collaborators(argv, untouchable)
        expect(text).to start_with("Usage: workspace #{argv.first}")
      end
    end

    [
      %w[workflow --name x cancel --help], %w[library --name x remove play/x --help], %w[plan --name x delete --help],
      %w[daemon --name x restart --help], %w[spine --name x set verify --help], %w[binding --name x clear --help],
      %w[pr --name x create --help]
    ].each do |argv|
      it "does no work for 'workspace #{argv.join(" ")}', whichever page it prints" do
        run_with_untouchable_collaborators(argv, untouchable)
      end
    end

    it "prints the page of the verb asked about, not the whole command's" do
      with_cli do |cli, out, *|
        cli.run(%w[plan delete --help])
        expect(out.string).to include("Usage: workspace plan delete")
        expect(out.string).not_to include("workspace plan status")
        expect(out.string).to include("--yes")
        expect(out.string).not_to include("--spawn")
      end
    end

    it "keeps the overview for the bare command, built from the pages" do
      with_cli do |cli, out, *|
        cli.run(%w[plan --help])
        text = out.string
        Workspace::HelpPages::PLAN.each_value { |page| expect(text).to include(page[:usage].first) }
        expect(text).to include("Run `workspace plan VERB --help`")
      end
    end

    %w[library binding instructions].each do |command|
      it "shows on 'workspace #{command} --help' only examples a verb page of #{command} has" do
        with_cli do |cli, out, *|
          cli.run([command, "--help"])
          shown = out.string.split("Examples:\n").last.lines.map { |line| line.strip.split(Workspace::HelpPages::EXAMPLE_SEPARATOR).first }
          on_verb_pages = Workspace::HelpPages::COMMANDS.fetch(command).values.flat_map { |page| page[:examples].map(&:first) }
          expect(shown).not_to be_empty
          expect(shown - on_verb_pages).to eq([])
          expect(shown.length).to be_between(3, 10)
        end
      end
    end

    it "leads the binding overview with the minimal set form" do
      with_cli do |cli, out, *|
        cli.run(%w[binding --help])
        expect(out.string.split("Examples:\n").last.lines.first).to include("workspace binding set --kind play --id play/orchestrator")
      end
    end
  end

  describe "a literal --help" do
    it "is a value after a flag that takes one, and nothing after --" do
      expect(page_shown(untouchable, %w[workflow approve wr_1 --note --help])).to be(false)
      expect(page_shown(untouchable, %w[workflow approve wr_1 --note=x --help])).to be(true)
      expect(page_shown(untouchable, %w[workflow approve wr_1 -- --help])).to be(false)
      expect(page_shown(untouchable, %w[workflow approve wr_1 --json --help])).to be(true)
      expect(page_shown(untouchable, %w[workflow approve wr_1 -h])).to be(true)
    end

    it "does not swallow the word after a flag whose value is optional" do
      expect(page_shown(untouchable, %w[library remove play/x --project --help])).to be(true)
    end

    it "is the value of --name on a layout verb, so the verb's page is not shown" do
      expect(page_shown(untouchable, %w[layout save --name --help])).to be(false)
      expect(page_shown(untouchable, %w[layout save --name x --help])).to be(true)
      layout = instance_double(Workspace::Commands::Layout)
      expect(layout).to receive(:save).with("--help", "default")
      with_untouchable_cli(untouchable, layout_command: layout) do |cli, out, *|
        cli.run(%w[layout save --name --help])
        expect(out.string).not_to include("Usage: workspace layout save")
      end
    end

    it "stays the question text of an ask that records one, and the answer text after --" do
      ask = instance_double(Workspace::Commands::Ask)
      expect(ask).to receive(:call).with(hash_including(question: "--help", default: "-h")).and_return({exit_code: 0})
      with_untouchable_cli(untouchable, ask_command: ask) do |cli, out, *|
        cli.run(["ask", "--default", "-h", "--", "--help"])
        expect(out.string).not_to include("Usage: workspace ask")
      end
    end

    it "leaves --help after --default to the option parser, which prints usage and exits 0" do
      with_untouchable_cli(untouchable) do |cli, out, *|
        saved = $stdout
        $stdout = out
        begin
          expect { cli.run(["ask", "q", "--default", "x", "--help"]) }.to raise_error(SystemExit) { |e| expect(e.status).to eq(0) }
        ensure
          $stdout = saved
        end
        expect(out.string).to include("Usage: workspace ask")
      end
    end

    it "takes --help after -- as the title of inbox add" do
      inbox = instance_double(Workspace::Commands::Inbox)
      expect(inbox).to receive(:add).with(hash_including(title: "--help")).and_return({exit_code: 0, results: []})
      with_untouchable_cli(untouchable, inbox_command: inbox) do |cli, out, *|
        cli.run(["inbox", "add", "--", "--help"])
        expect(out.string).not_to include("Usage: workspace inbox add")
      end
    end

    it "shows the page of ask answer for its alias resolve" do
      with_cli do |cli, out, *|
        cli.run(%w[ask resolve --help])
        expect(out.string).to start_with("Usage: workspace ask answer")
      end
    end

    # Whether running +argv+ printed the verb's page (otherwise the command ran and failed on an untouchable
    # collaborator); --json prints the page as a document.
    def page_shown(untouchable, argv)
      with_untouchable_cli(untouchable) do |cli, out, *|
        begin
          cli.run(argv)
        rescue SystemExit, StandardError
          nil
        end
        return out.string.include?("workspace #{argv.first(2).join(" ")}")
      end
    end
  end

  describe "ui and event-log pages" do
    it "shows the view as optional and says a bare word must be a workspace with a config" do
      page = described_class::UI.fetch("open")
      expect(page[:usage].first).to start_with("ui open [task|review|plan] [WORKSPACE]")
      expect(page[:about].join(" ")).to include("a word that is neither a view nor a workspace with a config is a usage error")
    end

    it "says plan opens the workspace view that holds the plan, shared with task" do
      text = described_class::UI.fetch("open")[:about].join(" ")
      expect(text).to include("opens the same workspace view as task, which holds the plan")
      expect(text).to include("there is no plan page, and task and plan share one tab")
      expect(text).to include("the workspace's default view")
    end

    it "states the note path characters and segments in the overview" do
      text = described_class::UI.fetch("open")[:about].join(" ")
      expect(text).to include("A note path (--path REL) uses the characters A-Z a-z 0-9 . _ - in one to four segments.")
    end

    it "states the app's name limit and that open still exits 0 for a name it refuses" do
      text = described_class::UI.fetch("open")[:about].join(" ")
      expect(text).to include("at most 128 characters of A-Z a-z 0-9 . _ -, starting with a letter or digit, with no `..`")
      expect(text).to include("allows up to 255 characters")
      expect(text).to include("`open` still exits 0")
      expect(text).to include("link revision 1 or later")
      expect(text).to include("a null revision means unknown, not old")
    end

    it "keeps the hidden ui open pages out of the ui overview, and prints each on its own" do
      with_cli do |cli, out, *|
        cli.run(%w[ui --help])
        overview = out.string
        %w[task notes inbox].each do |view|
          page = described_class::UI.fetch("open #{view}")
          expect(page[:hidden]).to be(true)
          expect(overview).not_to include(page[:summary])
        end
        expect(overview.lines.grep(/\A(Usage: | {7})workspace ui open /).size).to eq(described_class::UI.fetch("open")[:usage].size)
        expect(overview).to include("Run `workspace ui open VIEW --help` for the task, notes and inbox views.")

        out.truncate(0)
        out.rewind
        cli.run(%w[ui open task --help])
        expect(out.string).to eq(described_class.render(described_class::UI.fetch("open task")).join("\n") + "\n")
      end
    end

    it "lists ui status in the ui overview and prints its own page" do
      with_cli do |cli, out, *|
        cli.run(%w[ui --help])
        expect(out.string).to include("workspace ui status [--json]")

        out.truncate(0)
        out.rewind
        cli.run(%w[ui status --help])
        expect(out.string).to eq(described_class.render(described_class::UI.fetch("status")).join("\n") + "\n")
      end
    end

    it "builds the bare event-log examples from the verb pages" do
      with_cli do |cli, out, *|
        cli.run(%w[event-log --help])
        examples = described_class::EVENT_LOG.values.flat_map { |page| page[:examples] }
        shown = out.string.lines.grep(/\A  workspace event-log/)
        expect(shown).not_to be_empty
        shown.each do |line|
          command, scenario = line.strip.split(described_class::EXAMPLE_SEPARATOR, 2)
          expect(examples).to include([command, scenario])
        end
      end
    end

    it "prints the event-log show page after a bad option, not the whole command's" do
      with_cli do |cli, _out, err, _home|
        expect { cli.run(%w[event-log show --bogus]) }.to raise_error(SystemExit)
        expect(err.string).to include("invalid option: --bogus")
        expect(err.string).to include(described_class.render(described_class::EVENT_LOG.fetch("show")).join("\n"))
      end
    end
  end
end
