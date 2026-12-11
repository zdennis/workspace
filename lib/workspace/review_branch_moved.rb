module Workspace
  # Whether a review round's branch head moved since the attempt stored its remote reading: the comparison the
  # engine runs before a round's findings are posted, over the stored reading
  # (`attempt["remote"]`, what `WorkflowDispatch#record_remote` wrote at delivery) and a fresh
  # {WorkflowGuard#remote_head} answer (both `{"remote" =>, "ref" =>, "sha" =>}` or `{"unread" => reason}`).
  #
  # A stored reading that is absent (an attempt older than `record_remote`) or `{"unread" => ...}` checks nothing —
  # no claim without a baseline, the stance `round_guard` takes with a pre-snapshot round. A fresh `unread` is a
  # problem, never a move: the round stands decided on its verdicts, unflagged, and the stored reading keeps the
  # reason for `workflow status`. A different `remote` or `ref` between the readings is a move (the branch now
  # tracks elsewhere); a different `sha` is a move, including a remote that gained a head where the stored reading
  # had none (`sha` nil → a sha). Anything it cannot read as a reading (not a Hash, empty, missing keys) checks
  # nothing too; it never raises.
  #
  # Pure and stdlib-only, in the style of {ReviewVerdictProof} and {ReviewOutputGate}: frozen constants, one
  # decision method, never raises, the answer a plain hash. It decides the flag only — the tallied outcome stands
  # whatever it answers, and the flag feeds neither `on_fail` nor the rejection's retry count nor the round count.
  class ReviewBranchMoved
    # The problem a fresh `unread` answers, the reason in the parentheses (`unreachable`, `no_remote`, ...).
    PROBLEM = "the remote could not be read (%s)".freeze

    # The keys a readable reading carries, compared one for one.
    KEYS = %w[remote ref sha].freeze

    # @param stored [Hash, nil] the attempt's stored reading, or nil for an attempt older than `record_remote`
    # @param fresh [Hash, nil] a fresh {WorkflowGuard#remote_head} answer
    # @return [Hash{Symbol=>Object}] :moved, :before and :after (the stored and fresh `sha`s, nil when unread),
    #   :remote and :ref (the fresh reading's when readable, else the stored's), and :problem (nil, or {PROBLEM}
    #   with the fresh read's reason). A baseline that is absent or `{"unread" => ...}` checks nothing: `moved`
    #   false, :problem nil.
    def self.call(stored:, fresh:)
      baseline = readable(stored)
      if baseline && unread_reason(fresh)
        return {moved: false, before: baseline["sha"], after: nil, remote: baseline["remote"], ref: baseline["ref"],
                problem: format(PROBLEM, unread_reason(fresh))}
      end
      head = readable(fresh)
      if baseline && head
        moved = KEYS.any? { |key| baseline[key] != head[key] }
        return {moved: moved, before: baseline["sha"], after: head["sha"], remote: head["remote"], ref: head["ref"],
                problem: nil}
      end
      source = head || baseline
      {moved: false, before: baseline && baseline["sha"], after: head && head["sha"], remote: source && source["remote"],
       ref: source && source["ref"], problem: nil}
    end

    # The reading when it can be compared, else nil: a non-empty Hash with no `unread` and every one of {KEYS}.
    def self.readable(reading)
      return nil unless reading.is_a?(Hash) && !reading.empty? && !unread_reason(reading)
      return nil unless KEYS.all? { |key| reading.key?(key) }
      reading
    end

    # The `unread` reason when the reading is an unread one with a reason String, else nil.
    def self.unread_reason(reading)
      reading["unread"] if reading.is_a?(Hash) && reading["unread"].is_a?(String)
    end
  end
end
