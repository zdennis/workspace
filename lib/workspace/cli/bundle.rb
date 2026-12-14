require "json"
require "optparse"

module Workspace
  class CLI
    # The `bundle` family: parses its arguments and hands the parsed values to {Commands::Bundle}, which
    # prints the text. It writes and exits only through the {Invocation} it is given.
    class Bundle
      # The flags each `bundle` verb takes; any other given flag is refused.
      SUBCOMMANDS = {
        "install" => %i[yes dry_run json],
        "list" => %i[json],
        "remove" => %i[dry_run json]
      }.freeze

      # @param bundle_command [Workspace::Commands::Bundle, nil] the verbs; nil refuses `bundle`
      # @param common [CLI::Common] the output, exit and help helpers
      # @param working_dir [String] the directory the CLI runs from
      def initialize(bundle_command:, common:, working_dir:)
        @command = bundle_command
        @common = common
        @working_dir = working_dir
      end

      # Runs one `bundle` command line.
      #
      # @param verb [String] the verb {CLI::ROUTES} sent here (`bundle`)
      # @param args [Array<String>] the arguments after the verb (changed in place)
      # @param invocation [Invocation] the run's streams, exit handler and flags
      # @return [void]
      # @raise [Workspace::UsageError, Workspace::Error] for the CLI's rescue funnel to report
      def call(verb, args, invocation)
        return if @common.verb_help_shown?(invocation, HelpPages::BUNDLE, args)

        @common.refuse_bad_bytes!(args)
        options = {given: []}
        parser = parser(options)
        parser.parse!(args)
        return invocation.output.puts(parser.help) if options[:help]

        subcommand = args.shift || "list"
        flags = SUBCOMMANDS[subcommand]
        raise UsageError, "Unknown bundle subcommand: #{subcommand}. Run 'workspace bundle --help'." unless flags
        options[:given].uniq.each do |key|
          raise UsageError, "--#{key.to_s.tr("_", "-")} does not apply to 'bundle #{subcommand}'. Run 'workspace bundle #{subcommand} --help'." unless flags.include?(key)
        end
        raise Error, "bundle is not available: no bundle command was wired" unless @command

        case subcommand
        when "install" then install(args, options, invocation)
        when "list" then list(args, options, invocation)
        when "remove" then remove(args, options, invocation)
        end
      end

      private

      def install(args, options, invocation)
        source = args.shift
        raise UsageError, "bundle install needs a SOURCE: a directory or a GitHub address. Run 'workspace bundle install --help'." if source.to_s.strip.empty?
        refuse_extra(args, "install")

        json = options[:json] || false
        @common.run_action(invocation, "bundle install", json: json) do
          row = @command.install(source, working_dir: @working_dir, yes: options[:yes] || false, dry_run: options[:dry_run] || false, json: json)
          result = @common.action_row(nil, row["outcome"], **row.except("outcome", "warnings").transform_keys(&:to_sym))
          {exit_code: 0, results: [result], warnings: row["warnings"], status: row["dry_run"] ? "dry_run" : nil}
        end
      end

      def list(args, options, invocation)
        refuse_extra(args, "list")
        rows = @command.list(json: options[:json] || false)
        invocation.output.puts JSON.generate(JsonEnvelope.document("bundles", rows)) if options[:json]
      end

      def remove(args, options, invocation)
        id = args.shift
        raise UsageError, "bundle remove needs the ID of an installed bundle. Run 'workspace bundle list' to see them." if id.to_s.strip.empty?
        refuse_extra(args, "remove")

        json = options[:json] || false
        @common.run_action(invocation, "bundle remove", json: json) do
          row = @command.remove(id, dry_run: options[:dry_run] || false, json: json)
          {exit_code: 0, results: [@common.action_row(nil, "removed", **row.except("warnings").transform_keys(&:to_sym))], warnings: row["warnings"], status: row["dry_run"] ? "dry_run" : nil}
        end
      end

      def refuse_extra(args, subcommand)
        raise UsageError, "Unexpected argument: #{args.first}. Run 'workspace bundle #{subcommand} --help'." unless args.empty?
      end

      def parser(options)
        OptionParser.new do |opts|
          opts.banner = HelpPages.overview_usage(HelpPages::BUNDLE)
          opts.separator ""
          opts.separator "A bundle is one directory of workflows, library entries and project settings, installed, listed and removed as a whole."
          opts.separator "With no verb it lists the installed bundles."
          opts.separator ""
          opts.separator "Subcommands:"
          HelpPages.overview_verbs(HelpPages::BUNDLE).each { |line| opts.separator line }
          opts.separator "Run `workspace bundle VERB --help` for a verb's options."
          opts.separator ""
          opts.on("--yes", "#{HelpPages::BUNDLE_YES_OPT.last} (install)") { take(options, :yes, true) }
          opts.on("--dry-run", "Say what would happen; change nothing (install, remove)") { take(options, :dry_run, true) }
          opts.on("--json", "Print one JSON document") { take(options, :json, true) }
          opts.on("-h", "--help", "Show this help") { options[:help] = true }
          opts.separator ""
          opts.separator "Examples:"
          HelpPages.overview_examples(HelpPages::BUNDLE, per_verb: 3).each { |line| opts.separator line }
        end
      end

      def take(options, key, value)
        options[key] = value
        options[:given] << key
      end
    end
  end
end
