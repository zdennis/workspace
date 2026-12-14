# frozen_string_literal: true

module Workspace
  # The locked rounds in which a work-queue pass chooses its next item by what the queued ones need, shared by
  # {WorkQueueAdvance} and {WorkQueueProjectAdvance}. The rule itself is {WorkQueueNeeds#pick}.
  #
  # One round is enough unless an item waits only to learn whether commits are on the default branch. Those are then
  # looked for with the queue's lock free, and a second round, the last, chooses with the answer. Anything may have
  # changed in between, so the pass judges the queue again in it.
  class WorkQueueRounds
    # What {.new} uses without a check, so a need that asks for a merge says why it goes on waiting.
    NO_CHECK = ->(_commits, **) { WorkQueueMergedCheck::Result.new([], "This pass can't look for commits on the default branch.") }
    private_constant :NO_CHECK

    # One round, given to the block of {WorkQueueRounds#call} with the open transaction.
    class Round
      # @return [Array<String>] the commits the last {#pick} wants looked for before anything starts
      attr_reader :commits

      # @param checked [WorkQueueMergedCheck::Result, nil] what the check found; nil in the first round
      def initialize(checked = nil)
        @checked = checked
        @commits = []
      end

      # @return [Boolean] whether this is the first round, the only one that reconciles the current item
      def first?
        @checked.nil?
      end

      # Chooses among the candidates, after stamping `met_at` on each need the check has proven. Call it once the queue
      # has no current item and refuses nothing. The history is read only for a need no pending item answers.
      #
      # @param queue [WorkQueueStore::Transaction]
      # @param candidates [Array<Hash>] the queued items that may start, in queue order
      # @return [WorkQueueNeeds::Pick] neither `item` nor `waiting` when another round follows
      def pick(queue, candidates)
        needs = WorkQueueNeeds.new(items: queue.items, finished: -> { queue.finished })
        on_base = first? ? [] : @checked.merged
        queue.meet(needs.proven(queue.items, on_base))
        needs.pick(candidates, on_base: on_base, final: !first?).tap { |pick| @commits = pick.commits }
      end

      # What the row of an item that waits says beyond the keys of every row.
      #
      # @param pick [WorkQueueNeeds::Pick] one with a `waiting` item
      # @return [Hash] `"reason"` (`need_waiting` or `need_failed`), `"blocked_by"` ({WorkQueueNeeds::Verdict#blockers})
      #   and `"problem"`, why the check could not look on origin, or nil
      def waiting_fields(pick)
        {"reason" => pick.verdict.state, "blocked_by" => pick.verdict.blockers, "problem" => @checked&.problem}
      end
    end

    # @param check [WorkQueueMergedCheck, nil] finds the commits on the default branch; with nil none is found
    def initialize(check:)
      @check = check || NO_CHECK
    end

    # @param store [WorkQueueStore] the queue; the time of its last fetch is kept in a file beside its own
    # @param path [String] a checkout of the repository the commits are looked for in
    # @yieldparam queue [WorkQueueStore::Transaction]
    # @yieldparam round [Round]
    # @return [Object] what the block gave in the last round
    # @raise [Workspace::Error] when the queue can't be read
    def call(store, path:)
      first = Round.new
      result = store.transaction { |queue| yield queue, first }
      return result if first.commits.empty?
      last = Round.new(@check.call(first.commits, path: path, stamp: "#{store.path}.fetched"))
      store.transaction { |queue| yield queue, last }
    end
  end
end
