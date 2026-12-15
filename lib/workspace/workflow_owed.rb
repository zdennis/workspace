require "time"

module Workspace
  # The follow-ups a change owes, stored in the run file's `owed` array so they survive a crash between the
  # change's write and the act. The pure rules over the entry shape: no clock, no I/O. An entry is a Hash with
  # `kind` (`line`, `alert` or `inbox`), `key`, `since` and `claimed_at` (ISO 8601, nil until a settler claims it)
  # plus the kind's payload. A run with nothing owed has no `owed` key at all.
  module WorkflowOwed
    # How long an entry may stay owed before it is cleared unsent.
    OWED_MAX_AGE = 86_400

    # @param run_hash [Hash, #to_h] a stored run
    # @return [Array<Hash>] its entries; an older file with no `owed` has none
    def self.entries(run_hash)
      owed = run_hash.to_h["owed"]
      owed.is_a?(Array) ? owed.select { |entry| entry.is_a?(Hash) } : []
    end

    # @param run_hash [Hash, #to_h] a stored run
    # @param entry [Hash] the entry to owe; one with the same kind and key is replaced
    # @return [Hash] a new run Hash with the entry added
    def self.add(run_hash, entry)
      kept = entries(run_hash).reject { |each| each["kind"] == entry["kind"] && each["key"] == entry["key"] }
      run_hash.to_h.merge("owed" => kept + [entry])
    end

    # @param run_hash [Hash, #to_h] a stored run
    # @param keys [Array<String, Hash>] entry keys to drop (every kind), or Hashes with `kind`, `key` and `since`
    #   that must all match, so a newer entry under the same key stays
    # @return [Hash] a new run Hash without those entries, and without `owed` when none is left
    def self.remove(run_hash, keys)
      kept = entries(run_hash).reject { |entry| Array(keys).any? { |gone| matches?(entry, gone) } }
      hash = run_hash.to_h.except("owed")
      kept.empty? ? hash : hash.merge("owed" => kept)
    end

    # @param entries [Array<Hash>]
    # @param now [Time]
    # @return [Array<Hash>] the entries older than the delivery window that no one holds: unclaimed, or claimed
    #   longer ago than the window
    def self.due(entries, now)
      entries.select do |entry|
        older_than?(entry["since"], now, WorkflowTransitions::DELIVERY_WINDOW) &&
          (entry["claimed_at"].nil? || older_than?(entry["claimed_at"], now, WorkflowTransitions::DELIVERY_WINDOW))
      end
    end

    # @param entries [Array<Hash>]
    # @param now [Time]
    # @return [Array<Hash>] the entries older than {OWED_MAX_AGE}
    def self.expired(entries, now)
      entries.select { |entry| older_than?(entry["since"], now, OWED_MAX_AGE) }
    end

    # @param run_hash [Hash, #to_h] a stored run
    # @param now [Time]
    # @return [Boolean] whether it holds an entry younger than {OWED_MAX_AGE}, which keeps prune off it
    def self.fresh?(run_hash, now)
      entries(run_hash).any? { |entry| !older_than?(entry["since"], now, OWED_MAX_AGE) }
    end

    # @param delivery [Hash] a step line ({WorkflowDispatch}): "step" and "attempt", or a composed line's "attempts"
    # @return [String] the key of its `line` entry, "<step>.<attempt>"
    def self.line_key(delivery)
      step = delivery["step"]
      attempt = delivery["attempt"] || (delivery["attempts"].is_a?(Hash) ? delivery["attempts"][step] : nil)
      "#{step}.#{attempt}"
    end

    # @param run_hash [Hash, #to_h] a stored run
    # @param delivery [Hash] a step line
    # @return [Hash, nil] the `line` entry owed for it
    def self.line_entry(run_hash, delivery)
      key = line_key(delivery)
      entries(run_hash).find { |entry| entry["kind"] == "line" && entry["key"] == key }
    end

    def self.matches?(entry, gone)
      return entry["key"] == gone if gone.is_a?(String)
      %w[kind key since].all? { |field| !gone.key?(field) || entry[field] == gone[field] }
    end

    # An unreadable time counts as old, so a damaged entry is settled or expired, never kept forever.
    def self.older_than?(stamp, now, seconds)
      now - Time.iso8601(stamp) > seconds
    rescue ArgumentError, TypeError
      true
    end

    private_class_method :matches?, :older_than?
  end
end
