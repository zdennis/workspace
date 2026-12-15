require "json"
require "time"

module Workspace
  module Commands
    # `workspace digest`: the situations the event streams add up to, by cause. Each run folds the lines written
    # since the stored events cursor into the {DigestStore} under its lock, then answers from the saved state.
    #
    # - One-shot: waits for the lock, folds, prints the document (JSON) or the strip line and one line per open
    #   situation.
    # - Strip: never waits and never asks a daemon. It folds with local reads when the lock is free and prints
    #   the last saved file's strip line when it is not.
    # - Saved: prints the last saved file's JSON document as it is, with its `saved_at`, never folding, waiting
    #   or asking a daemon; the cockpit draws its first frame from it.
    # - Follow (JSON): prints `follow_started`, then a line per change as batches fold, until stopped. The lock
    #   is held for one batch at a time, never across a sleep.
    #
    # The first run, with no stored cursor, reads the retained logs from the start and then reconciles with a
    # full read once. A batch that held a `gap` line reconciles once too.
    class DigestCommand
      # Seconds between batches while following.
      POLL_INTERVAL = 0.25

      # Seconds after which a one-shot or follow batch runs a full re-read again, whatever the events said.
      RECONCILE_INTERVAL = 10 * 60

      # Line type printed for each kind of change while following.
      CHANGE_TYPES = {opened: "situation_opened", updated: "situation_updated", resolved: "situation_resolved"}.freeze

      # @param store [Workspace::DigestStore] the situations, revision and events cursor
      # @param stream_factory [#call] builds a new {Workspace::EventStream} (all workspaces, lifecycle log included)
      # @param fold [Workspace::DigestFold] the reducer
      # @param reads [Workspace::DigestReads] re-reads, with the agent daemon's pane facts
      # @param local_reads [Workspace::DigestReads] the same without a daemon, for `--strip`
      # @param output [IO] where the answer is printed
      # @param clock [#now] time source
      # @param sleeper [#call] waits the given seconds between batches
      def initialize(store:, stream_factory:, fold:, reads:, local_reads:, output: $stdout, clock: Time,
        sleeper: ->(seconds) { sleep(seconds) })
        @store = store
        @stream_factory = stream_factory
        @fold = fold
        @reads = reads
        @local_reads = local_reads
        @output = output
        @clock = clock
        @sleeper = sleeper
      end

      # @param strip [Boolean] print only the strip line, without waiting for the lock or asking a daemon
      # @param saved [Boolean] print the last saved state's JSON document (+json+ is implied), with `saved_at` (nil
      #   when no fold has saved one yet), without folding, waiting for the lock or asking a daemon
      # @param follow [Boolean] keep folding and print each change as a JSON line until stopped (needs +json+)
      # @param json [Boolean] JSON instead of readable lines
      # @param only [String, Array<String>, nil] keep these classes in the listed situations
      # @param since [String, nil] a `d1.<revision>` cursor; list what changed after it (with +follow+, print it as catch-up)
      # @param max_polls [Integer, nil] stop following after this many batches (for tests)
      # @return [void]
      # @raise [Workspace::UsageError] `invalid_cursor` when +since+ is not a digest cursor
      def call(strip: false, saved: false, follow: false, json: false, only: nil, since: nil, max_polls: nil)
        DigestDocument.parse_cursor(since) if since && !strip
        if strip
          print_strip
        elsif saved
          print_saved(only, since)
        elsif follow
          follow_changes(max_polls, only, since)
        else
          print_once(json, only, since)
        end
      end

      private

      def print_strip
        outcome = @store.try_transaction(now: @clock.now) do |state|
          next [state, []] if state["events_cursor"].nil?
          [state, fold_pass(state, @local_reads, strip: true)]
        end
        state = outcome ? outcome.first : @store.read
        @output.puts DigestDocument.new(state).strip
      end

      def print_saved(only, since)
        state = @store.read
        @output.puts JSON.generate(DigestDocument.new(state).to_h(only: only, since: since).merge(saved_at: state["saved_at"]))
      end

      def print_once(json, only, since)
        state, _changes = @store.transaction(now: @clock.now) { |saved| [saved, fold_pass(saved, @reads)] }
        document = DigestDocument.new(state)
        shown = document.to_h(only: only, since: since)
        if json
          @output.puts JSON.generate(shown)
        else
          @output.puts document.strip
          shown[:situations].each { |situation| @output.puts format(situation) if situation["state"] == "open" }
        end
      end

      def follow_changes(max_polls, only, since)
        state, = batch
        document = DigestDocument.new(state)
        catch_up = since ? document.to_h(only: only, since: since)[:situations] : []
        emit([{"type" => "follow_started", "at" => @clock.now.utc.iso8601(3), "cursor" => document.cursor, "counts" => document.counts}])
        emit(catch_up.map { |situation| {"type" => catch_up_type(situation), "situation" => situation, "cursor" => document.cursor} })
        polls = 0
        loop do
          polls += 1
          state, changes = batch
          cursor = DigestDocument.new(state).cursor
          changes = changes.select { |change| only_class?(only, change[:situation]) }
          emit(changes.map { |change| {"type" => CHANGE_TYPES.fetch(change[:kind]), "situation" => change[:situation], "cursor" => cursor} })
          break if max_polls && polls >= max_polls
          @sleeper.call(POLL_INTERVAL)
        end
      rescue Errno::EPIPE, Interrupt
        nil
      rescue SystemCallError, IOError => e
        raise Workspace::Error, "could not read the event files (#{e.message})"
      end

      # A catch-up line can't tell opened from updated, so a handled situation is `situation_resolved` and
      # every other one is `situation_updated`.
      def catch_up_type(situation)
        CHANGE_TYPES.fetch((situation["state"] == "handled") ? :resolved : :updated)
      end

      def only_class?(only, situation)
        only.nil? || Array(only).include?(situation["class"])
      end

      # One batch under the lock.
      def batch
        @store.transaction(now: @clock.now) { |state| [state, fold_pass(state, @reads)] }
      end

      # Reads what the stream holds past the stored cursor and folds it into +state+. The cursor moves on only
      # when something was read, and a missing cursor or a gap asks for one full reconcile. A gap found on open
      # that leaves nothing to read keeps the cursor where it was, so the stored cursor is remembered as reconciled
      # and the same gap does not reconcile again.
      def fold_pass(state, reads, strip: false)
        reads.begin_batch
        stream = @stream_factory.call
        cursor = state["events_cursor"]
        gaps = open_stream(stream, cursor) { cursor = nil }
        lines = read_all(stream)
        now = @clock.now
        changes = @fold.fold_batch(state, lines, now: now) { |line| reads.for_line(line) }
        reconcile = cursor.nil? || lines.any? { |line| line["type"] == "gap" } || (gaps.any? && state["gap_reconciled"] != cursor)
        reconcile ||= reconcile_due?(state, now) unless strip
        if reconcile
          changes.concat(@fold.reconcile(state, reads.full, now: now))
          state["last_reconciled_at"] = now.utc.iso8601(3) unless strip
        end
        written = (cursor.nil? || gaps.any? || lines.any?) ? stream.cursor_string : cursor
        state["events_cursor"] = written
        state["gap_reconciled"] = gaps.any? ? written : nil
        changes
      end

      # Whether the last full re-read is missing (an older file) or older than {RECONCILE_INTERVAL}.
      def reconcile_due?(state, now)
        last = begin
          Time.iso8601(state["last_reconciled_at"].to_s)
        rescue ArgumentError
          nil
        end
        last.nil? || last > now || now - last > RECONCILE_INTERVAL
      end

      # A stored cursor that can't be read is dropped (the block says so) and the stream starts over.
      def open_stream(stream, cursor)
        stream.open(cursor: cursor, at: :start)
      rescue EventStream::InvalidCursor
        yield
        stream.open(cursor: nil, at: :start)
      end

      def read_all(stream)
        lines = stream.read(discover: true)
        lines.concat(stream.read(discover: false)) while stream.more?
        lines
      end

      def emit(lines)
        return if lines.empty?
        lines.each { |line| @output.puts JSON.generate(line) }
        @output.flush
      end

      # `class  workspace  reason  (key)`, with control characters blanked.
      def format(situation)
        text = [situation["class"], situation["workspace"] || "-", situation["reason"], "(#{situation["key"]})"].join("  ")
        text.gsub(/[[:cntrl:]]+/, " ")
      end
    end
  end
end
