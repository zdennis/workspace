require "json"
require "securerandom"
require "time"

module Workspace
  # Records questions an unattended agent hits, along with the default it
  # took, durable on disk and guarded by `flock` so concurrent CLI
  # invocations (multiple panes or agents in the same workspace) never
  # clobber each other's writes.
  #
  # Modeled on {Workspace::LockStore}'s tmp-file-then-rename write pattern,
  # but much simpler: there is no queue or liveness to reap, just a flat list
  # of records a human resolves later with `workspace ask answer`.
  class AskStore
    # @param path [String] path to this workspace's `asks.json`
    # @param error_output [IO] where a read that skips an unreadable file warns
    def initialize(path:, error_output: $stderr)
      @path = path
      @error_output = error_output
      access_error = ->(e) { Workspace::Error.new("Could not access question store at #{@path} (#{e.class}: errno #{e.errno})") }
      @writer = LockedJsonFile.new(path, parse: ->(text) { parse_list(text, false) }, access_error: access_error)
      @reader = LockedJsonFile.new(path, parse: ->(text) { parse_list(text, true) }, access_error: access_error)
    end

    # Appends a new open question. Never blocks on anything but the file
    # lock, so the calling agent can record it and move on with its default.
    #
    # @param question [String]
    # @param default [String] the default the agent took
    # @param context [String, nil] free-text pointer to the code in question (e.g. "file:line")
    # @param pane [String, nil] tmux pane id, when run inside tmux
    # @param worktree [String, nil] absolute path to the working directory that asked
    # @param tmux_server [String, nil] process id of the tmux server the pane lives in, so
    #   a later `answer --deliver` can tell the pane from one that reused its id after a restart
    # @return [Hash] the new record
    def add(question:, default:, context: nil, pane: nil, worktree: nil, tmux_server: nil)
      @writer.exclusive do |data|
        record = {
          "id" => unused_id(data),
          "question" => question,
          "default" => default,
          "context" => context,
          "pane" => pane,
          "worktree" => worktree,
          "asked_at" => now_iso,
          "status" => "open",
          "answer" => nil,
          "answered_at" => nil
        }
        record["tmux_server"] = tmux_server if tmux_server
        data << record
        record
      end
    end

    # Never creates the store: nothing recorded yet reads as empty. An
    # unreadable file also reads as empty, with a warning, since nothing is
    # written back.
    #
    # @param open_only [Boolean] only open questions (not answered or withdrawn)
    # @return [Array<Hash>] records, oldest first
    # @raise [ArgumentError, EncodingError] when the file's bytes are not UTF-8
    def list(open_only: false)
      return [] unless File.exist?(@path)
      records = @reader.shared { |data| records_in(data) }
      records = records.select { |r| r["status"] == "open" } if open_only
      records
    end

    # Reads every record with no lock and writes nothing, for a caller that
    # must tell "nothing recorded" from "can't say". A missing file is empty.
    #
    # @return [Array<Hash>] records, oldest first
    # @raise [Workspace::Error] when the file is corrupt, not a JSON list or can't be reached
    def peek
      @writer.peek { |data| records_in(data) }
    end

    # Marks a question answered.
    #
    # @param id [String]
    # @param answer [String]
    # @param answered_by [Hash, nil] `{"actor", "via"}` of who answered; left off when nil, as on older records
    # @return [Hash, nil] the updated record, or nil when no open question has this id
    def answer(id, answer, answered_by: nil)
      @writer.exclusive do |data|
        record = records_in(data).find { |r| r["id"] == id && r["status"] == "open" }
        next nil unless record
        record["answer"] = answer
        record["status"] = "answered"
        record["answered_at"] = now_iso
        record["answered_by"] = answered_by if answered_by
        record
      end
    end

    # Closes an open question its asker no longer needs answered. The
    # answer stays nil.
    #
    # @param id [String]
    # @return [Hash, nil] the updated record, or nil when no open question has this id
    def withdraw(id)
      @writer.exclusive do |data|
        record = records_in(data).find { |r| r["id"] == id && r["status"] == "open" }
        next nil unless record
        record["status"] = "withdrawn"
        record["withdrawn_at"] = now_iso
        record
      end
    end

    # Closes every open question in one locked write, as {#withdraw} does for
    # one. Answered and withdrawn records stay as they are. Never creates the
    # store, and writes nothing when no question is open.
    #
    # @return [Array<Hash>] the records changed, oldest first
    # @raise [Workspace::Error] when the file can't be read; it is left unchanged
    def withdraw_all
      return [] unless File.exist?(@path)
      @writer.exclusive(write: :if_changed) do |data|
        records_in(data).select { |r| r["status"] == "open" }.each do |record|
          record["status"] = "withdrawn"
          record["withdrawn_at"] = now_iso
        end
      end
    end

    private

    # @param readonly [Boolean] a read warns and reads as empty. A write raises
    #   rather than replace a file it couldn't read, since that would drop
    #   every question in it.
    def parse_list(text, readonly)
      return [] if text.nil? || text.strip.empty?
      parsed = JSON.parse(text)
      return parsed if parsed.is_a?(Array)
      unreadable("it is not a JSON list", readonly)
    rescue JSON::ParserError
      unreadable("it is not valid JSON", readonly)
    rescue ArgumentError, EncodingError
      raise if readonly # `workflow status` warns on this that a question may be hidden
      unreadable("it is not UTF-8 text", readonly)
    end

    def unreadable(reason, readonly)
      unless readonly
        raise Workspace::Error, "Question store #{@path} can't be read (#{reason}); " \
          "nothing was recorded and the file was left unchanged. Fix or move it aside and retry."
      end
      @error_output.puts "workspace: ignoring question store #{@path} (#{reason})"
      []
    end

    # Entries that aren't JSON objects are kept on disk but never matched or listed.
    def records_in(data)
      data.grep(Hash)
    end

    def unused_id(data)
      taken = records_in(data).map { |r| r["id"] }
      loop do
        id = SecureRandom.hex(3)
        return id unless taken.include?(id)
      end
    end

    def now_iso
      Time.now.utc.iso8601
    end
  end
end
