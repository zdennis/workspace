require "optparse"

module Workspace
  class CLI
    # The `ai` verbs: `list` and `status` (read-only rows over the daemon's
    # snapshot) and `restart` (the managed stop-then-resume restart, the
    # prompt-less counterpart of `agent-run restart`). Parses their arguments
    # with the same usage text the CLI always prints, wraps every action in
    # {Common#run_action} for the `--json` contract, and hands the parsed
    # values to {Commands::Ai}.
    class Ai
      # @param ai_command [Workspace::Commands::Ai, nil] the verbs; nil refuses them
      # @param ai_monitor [Workspace::Commands::AiMonitor, nil] `ai monitor`; nil refuses it
      # @param project_detector [Workspace::ProjectDetector] finds the workspace of the working directory
      # @param common [CLI::Common] the output, exit and help helpers
      # @param names [CLI::Names] settles and checks the workspace names given
      # @param working_dir [String] the directory the CLI runs from
      def initialize(ai_command:, project_detector:, common:, names:, working_dir:, ai_monitor: nil)
        @ai_command = ai_command
        @ai_monitor = ai_monitor
        @project_detector = project_detector
        @common = common
        @names = names
        @working_dir = working_dir
      end

      # Runs one `ai` command line.
      #
      # @param verb [String] the verb {CLI::ROUTES} sent here ("ai")
      # @param args [Array<String>] the arguments after the verb
      # @param invocation [Invocation] the run's streams, exit handler and flags
      # @return [void]
      # @raise [Workspace::UsageError, Workspace::Error] without `--json`, for the CLI's rescue funnel
      def call(verb, args, invocation)
        subcommand = args.shift
        case subcommand
        when "list", "status"
          list(args, invocation, subcommand) unless @common.verb_help_shown?(invocation, HelpPages::AI, [subcommand, *args])
        when "restart"
          restart(args, invocation) unless @common.verb_help_shown?(invocation, HelpPages::AI, [subcommand, *args])
        when "monitor"
          monitor(args, invocation) unless @common.verb_help_shown?(invocation, HelpPages::AI, [subcommand, *args])
        when "help", "--help", "-h" then invocation.output.puts help
        else
          raise UsageError, help
        end
      end

      private

      def help
        <<~HELP
          Usage: workspace ai <verb> [options]

          What each pane's coding agent is, and the managed way to restart one:
          `ai restart` stops the agent and types its resume line, so the
          conversation picks up where it left off; `agent-run restart` is the
          fresh-conversation variant (/clear plus a prompt).

          Verbs:
          #{HelpPages.overview_verbs(HelpPages::AI).join("\n")}

          Run `workspace ai VERB --help` for a verb's options.

          Examples:
            workspace ai list    # every pane of the current directory's workspace that runs an agent
            workspace ai list --pane %19    # one pane: its kind, state and the exact resume line
            workspace ai restart    # stop the first restartable pane's agent and relaunch it where it left off
            workspace ai restart --pane %19 --wait    # restart one pane and wait for the outcome
            workspace ai monitor    # in a second pane: start a monitor agent that keeps the main agent pane moving
        HELP
      end

      def list(args, invocation, verb)
        name = nil
        pane = nil
        json = false

        parser = OptionParser.new do |opts|
          opts.banner = "Usage: workspace ai #{verb} [--name NAME] [--pane PANE] [--json]"
          opts.on("--name NAME", "--workspace NAME", "Workspace name (default: detected from cwd)") { |v| name = v }
          opts.on("--pane PANE", "Only this pane: a pane id (%19) or window.pane (0.1)") { |v| pane = v }
          opts.on("--json", "Print the rows as an action document; the text goes to stderr") { json = true }
        end
        parser.parse!(args)
        name = @names.pick_workspace_name(invocation, name, args.shift)
        page = HelpPages.render(HelpPages::AI.fetch(verb)).join("\n")
        raise UsageError, "Unexpected argument: #{args.first}\n\n#{page}" if args.any?
        raise UsageError, "--pane can't be empty.\n\n#{page}" if pane && pane.strip.empty?

        name ||= @project_detector.detect(@working_dir)
        raise UsageError, "Missing workspace name (pass --name).\n\n#{page}" if name.nil?
        raise Error, "workspace ai is not available in this build" unless @ai_command

        @common.run_action(invocation, "ai #{verb}", json: json) do
          @ai_command.list(name: name, pane: pane, json: json)
        end
      end

      def monitor(args, invocation)
        name = nil
        main_pane = nil
        dry_run = false
        force = false

        parser = OptionParser.new do |opts|
          opts.banner = "Usage: workspace ai monitor [--name NAME] [--main-pane PANE] [--dry-run] [--force]"
          opts.on("--name NAME", "--workspace NAME", "Workspace name (default: detected from cwd)") { |v| name = v }
          opts.on("--main-pane PANE", "The main agent pane, named in the start prompt") { |v| main_pane = v }
          opts.on("--dry-run", "Print the agent command instead of binding and starting it") { dry_run = true }
          opts.on("--force", "Start even when the agent kind has no scheduler") { force = true }
        end
        parser.parse!(args)
        name = @names.pick_workspace_name(invocation, name, args.shift)
        page = HelpPages.render(HelpPages::AI.fetch("monitor")).join("\n")
        raise UsageError, "Unexpected argument: #{args.first}\n\n#{page}" if args.any?
        raise UsageError, "--main-pane takes a tmux pane id such as %12.\n\n#{page}" if main_pane && !main_pane.match?(/\A%\d+\z/)

        name ||= @project_detector.detect(@working_dir)
        raise UsageError, "Missing workspace name (pass --name).\n\n#{page}" if name.nil?
        raise Error, "workspace ai monitor is not available in this build" unless @ai_monitor

        @ai_monitor.call(workspace: name, pane: invocation.env["TMUX_PANE"], main_pane: main_pane,
          dry_run: dry_run, force: force, cwd: @working_dir)
      end

      def restart(args, invocation)
        name = nil
        pane = nil
        force = false
        resume = nil
        wait = false
        timeout = nil
        json = false

        parser = OptionParser.new do |opts|
          opts.banner = "Usage: workspace ai restart [--pane PANE] [--name NAME] [--force] [--resume ID] [--wait] [--timeout DURATION] [--json]"
          opts.on("--name NAME", "--workspace NAME", "Workspace name (default: detected from cwd)") { |v| name = v }
          opts.on("--pane PANE", "Pane to restart: a pane id (%12) or window.pane (0.1); default the first restartable pane") { |v| pane = v }
          opts.on("--force", "Discard an unsubmitted draft or stop a mid-turn agent") { force = true }
          opts.on("--resume ID", "Resume this session id instead of the snapshot's") { |v| resume = v }
          opts.on("--wait", "Wait for the restart to finish and report how it went") { wait = true }
          opts.on("--timeout DURATION", "Longest wait for the relaunched agent; default 60s, at most 600s") do |v|
            timeout = @common.parse_duration_option("--timeout", v, positive: true)
          end
          opts.on("--json", "Print the result as an action document; the text goes to stderr") { json = true }
        end
        parser.parse!(args)
        name = @names.pick_workspace_name(invocation, name, args.shift)
        page = HelpPages.render(HelpPages::AI.fetch("restart")).join("\n")
        raise UsageError, "Unexpected argument: #{args.first}\n\n#{page}" if args.any?
        raise UsageError, "--pane can't be empty.\n\n#{page}" if pane && pane.strip.empty?
        raise UsageError, "--resume can't be empty.\n\n#{page}" if resume && resume.strip.empty?

        name ||= @project_detector.detect(@working_dir)
        raise UsageError, "Missing workspace name (pass --name).\n\n#{page}" if name.nil?
        if timeout && timeout > Workspace::AiRestartWorker::MAX_TIMEOUT
          raise UsageError, "--timeout: at most #{Workspace::AiRestartWorker::MAX_TIMEOUT}s\n\n#{page}"
        end
        raise Error, "workspace ai restart is not available in this build" unless @ai_command

        @common.run_action(invocation, "ai restart", json: json) do
          outcome = @ai_command.restart(name: name, pane: pane, force: force, resume: resume, wait: wait,
            timeout: timeout, json: json)
          {exit_code: outcome[:exit_code], results: outcome[:row] ? [outcome[:row]] : []}
        end
      end
    end
  end
end
