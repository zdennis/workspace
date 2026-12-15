require "shellwords"

module Workspace
  module Commands
    # `ai monitor`: run inside a tmux pane, binds the pane to the built-in `ai-monitor` pack
    # and replaces the process with the workspace's default coding agent, started on that pack.
    # The binding makes the SessionStart hook hand the pack back after a restart or `/clear`.
    # Any agent kind can start a monitor: the start prompt tells the agent to set up the
    # five-minute schedule itself, so whether a scheduler exists is the harness's to say.
    class AiMonitor
      # The scheduling half of the start prompt, composed into the `prompt` argument next to
      # the `--main-pane` line. It names no harness: the agent discovers at runtime whether
      # its harness can schedule recurring work.
      SCHEDULING_PROMPT = "Follow the pack. Set up a recurring schedule of five minutes or less " \
        "that re-reads and follows the pack. If your harness has no scheduler, follow the pack once " \
        "and record that with `workspace inbox add`."

      # @param agent_commands [Workspace::AgentCommands] the default kind and its configured command
      # @param library [Workspace::Library] finds the pack and builds its prompt and binding
      # @param binder [Workspace::Commands::Binding] binds the pane (`#bind`) and names a run that owns it (`#owning_run`)
      # @param output [IO] receives the dry-run argv
      # @param error_output [IO] receives warnings
      # @param exec [#call] replaces the process with the argv; defaults to `Kernel.exec`
      def initialize(agent_commands:, library:, binder:, output: $stdout, error_output: $stderr, exec: Kernel.method(:exec))
        @agent_commands = agent_commands
        @library = library
        @binder = binder
        @output = output
        @error_output = error_output
        @exec = exec
      end

      # @param workspace [String]
      # @param pane [String, nil] the pane to bind (`$TMUX_PANE`)
      # @param main_pane [String, nil] a main pane to pin in the start prompt
      # @param dry_run [Boolean] print the argv instead of running it
      # @param cwd [String] where the pack is looked up from
      # @return [Array<String>, nil] the argv on a dry run; nothing returns after a real exec
      # @raise [Workspace::Error] code `monitor_no_pane` without a pane, `pane_bound_to_run`
      #   when a going workflow run owns the pane
      def call(workspace:, pane:, main_pane: nil, dry_run: false, cwd: Dir.pwd)
        if pane.to_s.empty?
          raise Workspace::Error.new("`ai monitor` runs inside a tmux pane, and $TMUX_PANE is not set. Run it from a pane of the workspace's tmux session, or add a monitor pane to a template (see docs/README.template.md).",
            code: "monitor_no_pane", details: {"workspace" => workspace})
        end
        if (run = @binder.owning_run(pane: pane))
          raise Workspace::Error.new("Pane #{pane} is bound to workflow run #{run}; `ai monitor` would replace that binding. Run it in another pane of this workspace.",
            code: "pane_bound_to_run", details: {"workspace" => workspace, "pane" => pane, "run" => run})
        end
        kind = @agent_commands.kind(workspace)

        play, _body = @library.pack("ai-monitor", cwd: cwd)
        extra = main_pane.to_s.empty? ? nil : "The main agent pane is #{main_pane}; use it as %MAIN."
        prompt = @library.play_prompt([play], [extra, SCHEDULING_PROMPT].compact.join("\n\n"))
        argv = command_words(@agent_commands.command_for(workspace, kind)) + [prompt]

        if dry_run
          @output.puts Shellwords.join(argv)
          return argv
        end
        bind(workspace, pane, play)
        @exec.call(*argv)
      end

      private

      # A configured `claude --continue || claude` resumes the last conversation in this directory,
      # which is the main agent's; the monitor takes the last alternative, the fresh start. A `||` quoted
      # inside an argument is split too: only the documented `cmd --continue || cmd` shape is handled.
      def fresh_start(command)
        command.split("||").last.to_s.strip
      end

      # The argv for the configured command. A leading `FOO=1` setting is a shell's job, so `env`
      # runs it when the command starts with one.
      def command_words(command)
        words = Shellwords.split(fresh_start(command))
        words.first&.match?(/\A\w+=/) ? ["env"] + words : words
      end

      def bind(workspace, pane, play)
        @binder.bind(workspace: workspace, pane: pane, **@library.play_binding([play]).transform_keys(&:to_sym))
      rescue Workspace::Error, SystemCallError => e
        Warn.puts(@error_output, "Could not bind pane #{pane} to the ai-monitor pack (#{e.message}); " \
          "the monitor starts, but a restart or /clear will not hand the pack back.")
      end
    end
  end
end
