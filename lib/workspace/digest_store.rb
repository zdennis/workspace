require "json"
require "time"

module Workspace
  # The digest's one file, `situations.json`: the situations folded from the
  # event streams, the revision `digest --since` filters on and the events
  # cursor the next fold resumes from. Writes are guarded by `flock`, so
  # `--follow`, the strip and one-shot runs never clobber each other.
  #
  # The file is derived data: one that is missing or can't be parsed reads as
  # empty, and the next fold rebuilds it from the stores.
  class DigestStore
    # How long a handled situation is kept before a transaction prunes it.
    HANDLED_TTL = 24 * 60 * 60

    # @param path [String] path to `situations.json`
    def initialize(path:)
      @path = path
      access_error = ->(e) { Workspace::Error.new("Could not access digest store at #{@path} (#{e.class}: errno #{e.errno})") }
      @file = LockedJsonFile.new(path, parse: ->(text) { parse_state(text) },
        access_error: access_error, fingerprint: JSON.method(:generate))
    end

    # Runs the block under an exclusive lock, waiting for it. The block
    # changes the state in place. Handled situations older than 24 hours are
    # pruned first. The revision goes up by one when the situations changed,
    # and the file is written only when something changed.
    #
    # @param now [Time] the time pruning counts from
    # @yieldparam state [Hash] `"revision"`, `"events_cursor"`, `"gap_reconciled"` (the stored cursor a gap was last reconciled for), `"last_reconciled_at"` (when a full re-read last ran; nil in older files), `"saved_at"` and `"situations"` (key to situation hash)
    # @return [Object] the block's result
    def transaction(now: Time.now, &block)
      @file.exclusive(write: :if_changed) { |state| run(state, now, &block) }
    end

    # Like {#transaction}, but gives up at once when another process holds the lock.
    #
    # @param now [Time] the time pruning counts from
    # @return [Object, nil] the block's result, or nil when the lock was taken (the block did not run)
    def try_transaction(now: Time.now, &block)
      result = @file.exclusive(write: :if_changed, wait: 0) { |state| run(state, now, &block) }
      result.equal?(LockedJsonFile::UNAVAILABLE) ? nil : result
    end

    # Reads the last saved file without taking the lock, so it never waits
    # on a fold in progress.
    #
    # @return [Hash] the state; empty when the file is missing or unreadable
    def read
      text = File.exist?(@path) ? File.read(@path, encoding: Encoding::UTF_8) : nil
      parse_state(text)
    rescue SystemCallError
      empty_state
    end

    # @return [Boolean] whether the file exists, holds something, and {#read} had to fall back to an empty
    #   state for it (not JSON, not a situations document, or unreadable); false for a missing or blank file
    def damaged?
      return false unless File.exist?(@path)
      text = File.read(@path, encoding: Encoding::UTF_8)
      return false if text.strip.empty?
      parsed = JSON.parse(text)
      !(parsed.is_a?(Hash) && parsed["situations"].is_a?(Hash))
    rescue JSON::ParserError, SystemCallError
      true
    end

    private

    def run(state, now)
      situations_before = JSON.generate(state["situations"])
      before = JSON.generate(state)
      prune(state["situations"], now)
      result = yield state
      state["revision"] += 1 if JSON.generate(state["situations"]) != situations_before
      state["saved_at"] = now.utc.iso8601 if JSON.generate(state) != before
      result
    end

    def prune(situations, now)
      situations.delete_if do |_key, situation|
        next false unless situation["state"] == "handled"
        seen = parse_time(situation["last_seen"])
        seen && now - seen > HANDLED_TTL
      end
    end

    def parse_state(text)
      return empty_state if text.nil? || text.strip.empty?
      parsed = JSON.parse(text)
      return empty_state unless parsed.is_a?(Hash) && parsed["situations"].is_a?(Hash)
      state = empty_state
      state["revision"] = parsed["revision"] if parsed["revision"].is_a?(Integer)
      state["events_cursor"] = parsed["events_cursor"] if parsed["events_cursor"].is_a?(String)
      state["saved_at"] = parsed["saved_at"] if parsed["saved_at"].is_a?(String)
      state["gap_reconciled"] = parsed["gap_reconciled"] if parsed["gap_reconciled"].is_a?(String)
      state["last_reconciled_at"] = parsed["last_reconciled_at"] if parsed["last_reconciled_at"].is_a?(String)
      state["situations"] = parsed["situations"].select { |_key, situation| valid_situation?(situation) }
      state
    rescue JSON::ParserError
      empty_state
    end

    def valid_situation?(situation)
      situation.is_a?(Hash) && situation["refs"].is_a?(Hash) && situation["key"].is_a?(String) &&
        !situation["state"].nil? && !situation["class"].nil?
    end

    def parse_time(text)
      Time.iso8601(text.to_s)
    rescue ArgumentError
      nil
    end

    def empty_state
      {"version" => 1, "revision" => 0, "events_cursor" => nil, "gap_reconciled" => nil, "last_reconciled_at" => nil, "saved_at" => nil, "situations" => {}}
    end
  end
end
