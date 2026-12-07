require "json"
require "optparse"
require "yaml"

module Workspace
  class CLI
    # The `project` verb: parses its arguments with the same usage text the CLI prints and hands
    # the parsed values to {Commands::ProjectDefaults}. It writes and exits only through the
    # {Invocation} it is given.
    class Project
      # The flags each `project` verb takes; any other given flag is refused.
      SUBCOMMANDS = {
        "defaults" => %i[name json],
        "defaults install" => %i[name force dry_run json],
        "defaults export" => %i[name force stdout json]
      }.freeze

      # @param project_defaults_command [Workspace::Commands::ProjectDefaults, nil] the verbs; nil refuses `project`
      # @param common [CLI::Common] the output, exit and help helpers
      # @param working_dir [String] the directory the CLI runs from
      def initialize(project_defaults_command:, common:, working_dir:)
        @command = project_defaults_command
        @common = common
        @working_dir = working_dir
      end

      # Runs one `project` command line.
      #
      # @param verb [String] the verb {CLI::ROUTES} sent here (`project`)
      # @param args [Array<String>] the arguments after the verb (changed in place)
      # @param invocation [Invocation] the run's streams, exit handler and flags
      # @return [void]
      # @raise [Workspace::UsageError, Workspace::Error] for the CLI's rescue funnel to report
      def call(verb, args, invocation)
        return if @common.verb_help_shown?(invocation, HelpPages::PROJECT, args)

        options = {given: []}
        parser = parser(options)
        parser.parse!(args)
        return invocation.output.puts(parser.help) if options[:help]

        group = args.shift
        return invocation.output.puts(parser.help) unless group
        raise UsageError, "Unknown project subcommand: #{group}. Run 'workspace project --help'." unless group == "defaults"

        subcommand = %w[install export].include?(args.first) ? "defaults #{args.shift}" : "defaults"
        options[:given].uniq.each do |key|
          raise UsageError, "--#{key.to_s.tr("_", "-")} does not apply to 'project #{subcommand}'. Run 'workspace project #{subcommand} --help'." unless SUBCOMMANDS[subcommand].include?(key)
        end
        raise UsageError, "Unexpected argument: #{args.first}. Run 'workspace project #{subcommand} --help'." unless args.empty?
        raise Error, "project is not available: no project defaults command was wired" unless @command

        json = options[:json] || false
        case subcommand
        when "defaults" then show(options, invocation, json)
        when "defaults install" then install(options, invocation, json)
        when "defaults export" then export(options, invocation, json)
        end
      end

      private

      def show(options, invocation, json)
        row = @command.show(options[:name], working_dir: @working_dir)
        if json
          invocation.output.puts JSON.generate(JsonEnvelope.document("defaults", row))
        else
          invocation.output.puts "Defaults file: #{TerminalText.escape(row["path"])}"
          invocation.output.puts "Repository: #{TerminalText.escape(row["key"])}"
          invocation.output.puts "Project settings: #{row["settings"]}"
          YAML.dump(row["values"]).each_line { |line| invocation.output.puts TerminalText.escape(line.chomp, keep_tabs: true) }
        end
      end

      def install(options, invocation, json)
        @common.run_row_action(invocation, "project defaults install", json: json) do
          row = @command.install(options[:name], working_dir: @working_dir, force: options[:force] || false, dry_run: options[:dry_run] || false)
          row = row.merge("outcome" => install_outcome(row))
          unless json
            verb = {"dry_run" => "Would install", "replaced" => "Replaced settings with", "installed" => "Installed"}.fetch(row["outcome"])
            invocation.output.puts "#{verb} #{TerminalText.escape(row["path"])} into #{TerminalText.escape(row["settings_path"])}"
            invocation.output.puts "Backed up the old settings to #{TerminalText.escape(row["backup"])}" if row["backup"]
          end
          row
        end
      end

      def install_outcome(row)
        return "dry_run" if row["dry_run"]
        row["replaced"] ? "replaced" : "installed"
      end

      def export(options, invocation, json)
        @common.run_action(invocation, "project defaults export", json: json) do
          row = @command.export(options[:name], working_dir: @working_dir, force: options[:force] || false, stdout: options[:stdout] || false)
          warnings = row["warning_entries"] || []
          row = row.except("warning_entries").merge("outcome" => row["written"] ? "written" : "printed")
          invocation.output.puts "Wrote #{TerminalText.escape(row["path"])}" if row["written"] && !json
          {exit_code: 0, results: [row], warnings: warnings}
        end
      end

      def parser(options)
        OptionParser.new do |opts|
          opts.banner = HelpPages.overview_usage(HelpPages::PROJECT)
          opts.separator ""
          opts.separator "A project's defaults are one file per repository that seeds the settings a new project starts with."
          opts.separator ""
          opts.separator "Subcommands:"
          HelpPages.overview_verbs(HelpPages::PROJECT).each { |line| opts.separator line }
          opts.separator "Run `workspace project defaults VERB --help` for a verb's options."
          opts.separator ""
          opts.on("--name NAME", HelpPages::PROJECT_NAME_OPT.last) { |v| take(options, :name, v) }
          opts.on("--force", "Replace what is already there (install, export)") { take(options, :force, true) }
          opts.on("--dry-run", "Write nothing (install)") { take(options, :dry_run, true) }
          opts.on("--stdout", "Print the YAML, write no file (export)") { take(options, :stdout, true) }
          opts.on("--json", "Print one JSON document") { take(options, :json, true) }
          opts.on("-h", "--help", "Show this help") { options[:help] = true }
          opts.separator ""
          opts.separator "Examples:"
          HelpPages.overview_examples(HelpPages::PROJECT).each { |line| opts.separator line }
        end
      end

      def take(options, key, value)
        options[key] = value
        options[:given] << key
      end
    end
  end
end
