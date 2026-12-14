module Workspace
  module Commands
    # `workspace self-update`: brings the running system in line with the
    # installed binary by restarting every agent daemon, re-installing the
    # library sources, re-installing the workflow sources, installing every installed bundle again from its source
    # and summarising the archived runs that have no summary line, in that order.
    #
    # Each step calls an existing collaborator (never `bin/workspace`) and
    # runs even when an earlier step failed. A step's verdict comes from the
    # data its collaborator returns, never from an exit code. The collaborators
    # print their own detail to the shared output; this class prints a header
    # line before each call and a verdict line after it.
    class SelfUpdate
      OK_MARK = "✓"
      FAIL_MARK = "✗"
      GREEN = "\e[32m"
      RED = "\e[31m"
      COLOR_RESET = "\e[0m"

      # @param daemon [#restart_all] answers `Array<[name, Result]>`, as {Commands::Daemon#restart_all}
      # @param library [#install_sources] answers a report Hash, as {Commands::Library#install_sources}
      # @param workflow [#install, #backfill_summaries] `install` answers an action row Hash, as {Commands::Workflow#install};
      #   `backfill_summaries` answers a Hash with `exit_code`, `unreadable` and `failed`, as {Commands::Workflow#backfill_summaries}
      # @param bundle [#refresh] answers a row Hash per bundle, as {Commands::Bundle#refresh}
      # @param output [IO] where headers, verdicts and the collaborators' lines go
      # @param error_output [IO] where a step's raised error message goes
      # @param env [Hash] the environment; a non-empty NO_COLOR turns color off
      def initialize(daemon:, library:, workflow:, bundle:, output: $stdout, error_output: $stderr, env: ENV)
        @daemon = daemon
        @library = library
        @workflow = workflow
        @bundle = bundle
        @output = output
        @error_output = error_output
        @env = env
      end

      # Runs the five steps in order and prints each one's header and verdict.
      #
      # @param yes [Boolean] accept the new and changed commands of the bundles
      # @return [Hash] `"status"` (`"ok"` when every step passed, `"failed"` when
      #   none did, else `"partial"`) and `"steps"`, one row per step with
      #   `"id"`, `"title"`, `"command"`, `"outcome"` (`"ok"` or `"failed"`) and,
      #   when failed, a `"reason"`. The `bundles` row also has `"bundles"`, the rows of {Commands::Bundle#refresh},
      #   unless the bundle record can't be read
      def call(yes: false)
        steps = [
          step("daemons", "Agent daemons", "workspace daemon restart --all") { daemon_verdict(@daemon.restart_all) },
          step("library", "Library sources", "workspace library install") { library_verdict(@library.install_sources) },
          step("workflows", "Workflow sources", "workspace workflow install") { workflow_verdict(@workflow.install) },
          bundles_step(yes),
          step("summaries", "Run summaries", "workspace workflow learn backfill") { summaries_verdict(@workflow.backfill_summaries) }
        ]
        failed = steps.count { |row| row["outcome"] == "failed" }
        status = if failed.zero?
          "ok"
        elsif failed == steps.size
          "failed"
        else
          "partial"
        end
        {"status" => status, "steps" => steps}
      end

      private

      # Prints the header, runs the block for its failure reason (nil when ok),
      # prints the verdict and answers the step's row.
      def step(id, title, command)
        @output.puts paint(nil, "==> #{title}: #{command}")
        reason = begin
          yield
        rescue Workspace::Error => e
          @error_output.puts "#{title}: #{e.message}"
          e.message
        end
        row = {"id" => id, "title" => title, "command" => command, "outcome" => reason ? "failed" : "ok"}
        if reason
          row["reason"] = reason
          @output.puts paint(RED, "#{FAIL_MARK} #{title} failed: #{reason}")
        else
          @output.puts paint(GREEN, "#{OK_MARK} #{title} ok")
        end
        row
      end

      def bundles_step(yes)
        rows = nil
        row = step("bundles", "Bundles", "workspace bundle install SOURCE") { bundles_verdict(rows = @bundle.refresh(yes: yes)) }
        rows ? row.merge("bundles" => rows) : row
      end

      def daemon_verdict(results)
        bad = results.reject { |_name, result| result.ok? }
        return nil if bad.empty?

        "restart failed for #{bad.map(&:first).join(", ")}"
      end

      def library_verdict(report)
        refused = (report["sources"] || []).select { |row| row["outcome"] == "refused" }
        return "#{refused.size} source(s) refused" unless refused.empty?

        report["failed"] ? "install reported a failure" : nil
      end

      def workflow_verdict(row)
        (row["outcome"] == "failed") ? "install failed" : nil
      end

      # One line, safe to print: a message can hold text from the bundle.
      def bundles_verdict(rows)
        failed = rows.select { |row| row["outcome"] == "failed" }
        return nil if failed.empty?
        failed.map { |row| TerminalText.escape("#{row["id"]}: #{row["message"].split.join(" ")}") }.join(" ")
      end

      def summaries_verdict(result)
        return nil if result[:exit_code].zero?

        unsummarised = result[:unreadable] + result[:failed]
        "#{unsummarised} archived #{(unsummarised == 1) ? "run" : "runs"} could not be summarised (see the lines above, or `workspace workflow learn backfill`)"
      end

      # Wraps text in a color on a terminal, unless a non-empty NO_COLOR turns color off.
      def paint(code, text)
        return text unless code && @output.tty? && @env["NO_COLOR"].to_s.empty?
        "#{code}#{text}#{COLOR_RESET}"
      end
    end
  end
end
