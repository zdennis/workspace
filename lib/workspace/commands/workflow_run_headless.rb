require "shellwords"

module Workspace
  module Commands
    # `workflow run --headless`: runs a workflow in an existing workspace whether or not its
    # session is up. A live Claude pane is reused; a live session with no Claude pane yet is
    # waited on; a missing session is launched headless through the block the caller gives,
    # then waited on. The run itself is {Workflow#run} with the pane found. A session this
    # starts is kept when a later step fails.
    class WorkflowRunHeadless
      # @param workflow_command [Workspace::Commands::Workflow] starts the run
      # @param panes [Workspace::WorkflowPanes] finds a live Claude pane
      # @param readiness [Workspace::AgentReadiness] waits for the session's agent
      # @param tmux [Workspace::Tmux] says whether the session exists
      # @param agent_commands [Workspace::AgentCommands] the workspace's agent detector
      # @param output [IO] where a dry run's sentence goes
      # @param clock [#call] monotonic seconds, for `waited_seconds`
      def initialize(workflow_command:, panes:, readiness:, tmux:, agent_commands:, output: $stdout,
        clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
        @workflow_command = workflow_command
        @panes = panes
        @readiness = readiness
        @tmux = tmux
        @agent_commands = agent_commands
        @output = output
        @clock = clock
      end

      # @param launch [#call] given the workspace name, launches it headless and answers
      #   `CLI::Launcher#launch`'s hash (its `:result` is the `Commands::Launch` hash)
      # @param prompt_timeout [Numeric, nil] seconds to wait for the agent; nil for
      #   {Workspace::AgentReadiness::DEFAULT_TIMEOUT}
      # @param dry_run [Boolean] launch, wait for and start nothing
      # @param run_args [Hash] the keywords of {Workflow#run}, but +pane+
      # @return [Hash{String=>Object}] {Workflow#run}'s row with `launched`, `pane_id`,
      #   `waited_seconds` and `run_id`, or under +dry_run+ `would_launch` and `would_wait`
      # @raise [Workspace::Error] code `launch_failed` when the session did not start,
      #   `agent_not_ready` when the agent was not ready in time or the startup prompt was not
      #   typed, `no_agent_pane` when the ready agent is not Claude Code; an error the launch
      #   raises keeps its own code
      def call(launch:, prompt_timeout: nil, dry_run: false, **run_args)
        workspace = run_args.fetch(:workspace)
        session = @tmux.session_name_for(workspace)
        return dry_run_row(workspace, session, run_args) if dry_run

        launched = false
        pane_id = live_pane(workspace) if @tmux.session_exists?(session)
        waited = 0
        unless pane_id
          unless @tmux.session_exists?(session)
            check_launch!(workspace, session, launch.call(workspace), run_args)
            launched = true
          end
          started = @clock.call
          pane_id = wait_for_agent(workspace, session, prompt_timeout, run_args)
          waited = (@clock.call - started).round
        end
        row = @workflow_command.run(**run_args, pane: pane_id)
        run = row["run"]
        row.merge("launched" => launched, "pane_id" => pane_id, "waited_seconds" => waited,
          "run_id" => run.is_a?(Hash) ? run["id"] : nil)
      end

      private

      def live_pane(workspace)
        @panes.default_pane(workspace)
      rescue Workspace::Error => e
        raise unless e.code == "no_agent_pane"
        nil
      end

      def check_launch!(workspace, session, launched, run_args)
        result = (launched && launched[:result]) || {}
        failure = (result[:start_failures] || {})[workspace]
        if failure || !@tmux.session_exists?(session)
          reason = failure&.to_s || "the session did not appear"
          raise Workspace::Error.new("Could not launch #{workspace} headless: #{reason}. Nothing was run.",
            code: "launch_failed", details: {"workspace" => workspace, "reason" => reason})
        end
        prompt_failure = (result[:prompt_failures] || {})[workspace]
        return unless prompt_failure

        raise Workspace::Error.new("The startup prompt was not typed into #{workspace}'s agent in time: #{prompt_failure}. " \
          "The session is kept.", code: "agent_not_ready",
          details: {"workspace" => workspace, "pane_id" => nil, "reason" => prompt_failure.to_s, "next" => [next_line(run_args)]})
      end

      def wait_for_agent(workspace, session, prompt_timeout, run_args)
        seconds = prompt_timeout || AgentReadiness::DEFAULT_TIMEOUT
        ready = @readiness.wait(session, deadline: @readiness.deadline_in(seconds), detector: @agent_commands.detector(workspace))
        unless ready.ready?
          raise Workspace::Error.new("The coding agent in #{workspace} was not ready: #{ready.reason} (waited up to #{seconds}s). " \
            "The session is kept.", code: "agent_not_ready",
            details: {"workspace" => workspace, "pane_id" => ready.pane_id, "reason" => ready.reason.to_s, "next" => [next_line(run_args)]})
        end
        return ready.pane_id if ready.label == AgentProvider.find("claude").label

        raise Workspace::Error.new("The agent in #{workspace} (pane #{ready.pane_id}) is #{ready.label}, not Claude Code; " \
          "a workflow runs in a Claude Code pane.", code: "no_agent_pane", details: {"workspace" => workspace, "pane_id" => ready.pane_id})
      end

      def dry_run_row(workspace, session, run_args)
        pane = nil
        live = @tmux.session_exists?(session)
        if live
          begin
            pane = @panes.default_pane(workspace, start_daemon: false)
          rescue Workspace::Error => e
            raise unless %w[no_agent_pane no_daemon].include?(e.code)
          end
        end
        row = @workflow_command.run(**run_args, pane: pane, dry_run: true, find_pane: false)
        sentence = if !live
          "Would launch #{workspace} headless first, then wait for its agent."
        elsif pane
          "Would reuse pane #{pane}."
        else
          "Would wait for the agent in #{workspace}'s session."
        end
        @output.puts sentence
        row.merge("message" => [row["message"], sentence].compact.join(" "), "would_launch" => !live, "would_wait" => pane.nil?)
      end

      # The same `workflow run` line without --headless.
      def next_line(run_args)
        line = ["workspace workflow run"]
        if run_args[:file]
          line.push("--file", Shellwords.escape(run_args[:file]))
        else
          line.push(Shellwords.escape(run_args[:id].to_s))
        end
        line.push("--name", Shellwords.escape(run_args.fetch(:workspace)))
        (run_args[:inputs] || {}).each { |name, value| line.push("--input", "#{name}=#{Shellwords.escape(value)}") unless value.to_s.empty? }
        line.push("--note", Shellwords.escape(run_args[:note])) if run_args[:note]
        line.join(" ")
      end
    end
  end
end
