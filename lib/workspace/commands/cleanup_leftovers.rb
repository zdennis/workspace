module Workspace
  module Commands
    # Closes the questions, inbox items and queue items of workspaces that are gone.
    #
    # No command undoes that, so a workspace is judged again, under its startup lock, right before
    # its records are closed: the prompt may have waited while somebody brought it back.
    class CleanupLeftovers
      # What came of one workspace. The counts are the records closed, or on a dry run those that would be.
      #
      # @!attribute name [String]
      # @!attribute outcome [String] +would_close+, +closed+, +skipped+, +cancelled+ (the prompt was declined) or
      #   +failed+ (a store could not be closed)
      # @!attribute reason [String, nil] a short code, nil when there is nothing to explain
      # @!attribute message [String, nil] the same for a person
      # @!attribute path_unknown [Boolean] whether nothing says where the workspace was
      # @!attribute inbox [Integer]
      # @!attribute asks [Integer]
      # @!attribute queue [Integer]
      Row = Data.define(:name, :outcome, :reason, :message, :path_unknown, :inbox, :asks, :queue)

      # @!attribute rows [Array<Row>] the gone workspaces, then the ones that could not be judged
      # @!attribute kept [Integer] how many workspaces with open records have something else left
      # @!attribute declined [Boolean] whether the prompt was declined
      Result = Data.define(:rows, :kept, :declined)

      # @param judge [Workspace::GoneWorkspaces]
      # @param leftovers [Workspace::WorkspaceLeftovers] closes the records
      # @param locks [Workspace::NameMigration] holds a workspace's startup lock
      # @param output [IO] output stream for user-facing messages
      # @param input [IO] input stream for the prompt
      def initialize(judge:, leftovers:, locks:, caller_identity: CallerIdentity::Person.new, output: $stdout, input: $stdin)
        @caller_identity = caller_identity
        @judge = judge
        @leftovers = leftovers
        @locks = locks
        @output = output
        @input = input
      end

      # @param force [Boolean] close without asking
      # @param dry_run [Boolean] only report; no prompt and no change
      # @return [Result]
      # @raise [Workspace::Error] code `confirmation_required` when the prompt is needed and input is off
      def call(force: false, dry_run: false)
        verdicts = @judge.call.group_by(&:status)
        gone = verdicts.fetch("gone", [])
        unjudged = verdicts.fetch("unjudged", [])
        list(gone, unjudged, verdicts.fetch("kept", []))
        kept = verdicts.fetch("kept", []).size
        skipped = unjudged.map { |verdict| skip(verdict) }

        if gone.empty?
          @output.puts "No gone workspace has anything open."
          return Result.new(rows: skipped, kept: kept, declined: false)
        end

        if dry_run
          @output.puts "Dry run: nothing was changed."
          return Result.new(rows: gone.map { |verdict| row(verdict, "would_close", counts: verdict.to_h) } + skipped, kept: kept, declined: false)
        end

        unless force || confirmed?(gone)
          @output.puts "Cancelled."
          declined = gone.map { |verdict| row(verdict, "cancelled", reason: "declined", message: "Not confirmed; nothing was closed.") }
          return Result.new(rows: declined + skipped, kept: kept, declined: true)
        end

        rows = gone.map { |verdict| close(verdict).tap { |closed| report(closed) } }
        @output.puts "Closed #{counted(rows)}."
        Result.new(rows: rows + skipped, kept: kept, declined: false)
      end

      private

      def list(gone, unjudged, kept)
        section("Found #{workspaces(gone.size, "gone ")} with open records:", gone) do |verdict|
          counted([verdict]) + (verdict.path_unknown ? " (path unknown)" : "")
        end
        section("Skipped #{workspaces(unjudged.size)} that can't be judged:", unjudged) { |verdict| text(verdict.message) }
        section("Kept #{workspaces(kept.size)} of which something is left:", kept) { |verdict| text(verdict.message) }
      end

      def section(heading, verdicts)
        return if verdicts.empty?
        @output.puts "#{heading}\n\n"
        verdicts.each { |verdict| @output.puts "  #{text(verdict.name)}: #{yield verdict}" }
        @output.puts
      end

      def confirmed?(gone)
        total = gone.sum { |verdict| verdict.asks + verdict.inbox + verdict.queue }
        question = "Close #{(total == 1) ? "this record" : "these #{total} records"}? No command undoes this. [y/N] "
        Prompt.ask(@input, @output, question, retry_flags: ["--force"], destructive: true)&.strip&.match?(/\Ay(es)?\z/i)
      end

      def close(verdict)
        @locks.with_locks(verdict.name) do
          now = @judge.call(names: [verdict.name]).first
          next row(verdict, "closed", reason: "nothing_open", message: "Nothing of it was open any more.") unless now
          next skip(now) unless now.status == "gone"

          caller = @caller_identity.current
          cleared = @leftovers.clear(verdict.name, reason: "workspace_gone", queue: true, actor: caller.actor, via: caller.via)
          next row(now, "closed", counts: cleared) if cleared[:warnings].empty?
          row(now, "failed", reason: "store_failed", message: cleared[:warnings].join(" "), counts: cleared)
        end
      rescue NameMigration::LockUnavailable => e
        row(verdict, "skipped", reason: "lock_unavailable", message: e.message)
      rescue => e
        row(verdict, "skipped", reason: "check_failed", message: e.message)
      end

      def report(row)
        case row.outcome
        when "skipped" then @output.puts "Skipped #{text(row.name)}: #{text(row.message)}"
        when "failed" then @output.puts "Warning: #{text(row.message)}"
        end
      end

      def skip(verdict)
        row(verdict, "skipped", reason: verdict.reason, message: verdict.message)
      end

      def row(verdict, outcome, reason: nil, message: nil, counts: {})
        Row.new(name: verdict.name, outcome: outcome, reason: reason, message: message, path_unknown: verdict.path_unknown,
          inbox: counts.fetch(:inbox, 0), asks: counts.fetch(:asks, 0), queue: counts.fetch(:queue, 0))
      end

      # @param records [Array<#asks, #inbox, #queue>] rows or verdicts
      def counted(records)
        {asks: "question", inbox: "inbox item", queue: "queue item"}.filter_map do |store, word|
          count = records.sum(&store)
          "#{count} #{word}#{"s" if count != 1}" if count > 0
        end.join(", ").then { |counts| counts.empty? ? "nothing" : counts }
      end

      def workspaces(count, kind = "")
        "#{count} #{kind}workspace#{"s" if count != 1}"
      end

      def text(value)
        TerminalText.escape(value)
      end
    end
  end
end
