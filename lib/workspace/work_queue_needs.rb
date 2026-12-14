# frozen_string_literal: true

module Workspace
  # The one rule for whether a work queue item may start by what it needs: other items that must have succeeded
  # (`until` is `completed`) or whose commit must also be on the default branch (`merged`). It works on the Hashes it
  # is given, with no IO, no git and no clock: the caller says which commits are known to be on the default branch.
  #
  # A need is met once it has `met_at`. Otherwise the pending item it names decides, and after that the newest finished
  # entry. A need with `list` and `task` is found by those, so it follows a retry of the task; any other by its `item` id.
  class WorkQueueNeeds
    READY = "ready"
    WAITING = "need_waiting"
    FAILED = "need_failed"

    COMPLETED = "completed"
    MERGED = "merged"

    # The longest title {.text} prints.
    TITLE_LENGTH = 60

    # One need of an item as it stands now.
    #
    # - `need`: the stored Hash, the same object the item holds
    # - `id`: the id of the item found, such as the retry of a task; the stored id when nothing is found
    # - `found`: the pending item or the finished entry, or nil
    # - `state`: the pending item's state, the finished entry's outcome, `not_merged`, `no_commit` or `removed`;
    #   always `succeeded` for a met need
    # - `verdict`: `ready` (met), `need_waiting` or `need_failed`
    # - `commit`: the commit a `not_merged` need waits for, or that a met `merged` need was judged by; nil otherwise
    Need = Data.define(:need, :id, :found, :state, :verdict, :commit) do
      # @return [String] `completed` or `merged`
      def until
        need["until"]
      end

      # @return [Boolean]
      def met?
        verdict == READY
      end

      # @return [Hash{String=>String, nil}] `item`, `title` (nil when nothing is found), `until` and `state`, and
      #   `commit` when the need waits for that commit
      def blocker
        blocker = {"item" => id, "title" => found && WorkQueueNeeds.title(found), "until" => self.until, "state" => state}
        (state == "not_merged") ? blocker.merge("commit" => commit) : blocker
      end
    end

    # What an item's needs come to: `state` (`ready`, `need_waiting` or `need_failed`) and `blockers`, one Hash for each
    # unmet need in stored order (see {Need#blocker}), empty when ready.
    Verdict = Data.define(:state, :blockers) do
      # @return [Boolean]
      def ready?
        state == READY
      end
    end

    # What a pass does next; at most one of the three is there, and none when there were no candidates.
    #
    # - `item`: the item to start, or nil
    # - `commits`: the commits to look for on the default branch before picking again; empty when there is no need to
    # - `waiting`: the first item that waits, when nothing can start, or nil; `verdict` is its {Verdict}
    Pick = Data.define(:item, :commits, :waiting, :verdict)

    # Whether a queue's snapshot calls for a timed pass: the queue is on and not paused, and a queued item has a need
    # without `met_at`. A merged need is met by a commit reaching the default branch, which changes no queue file, so
    # the desks look again on a timer. A `completed` need gets `met_at` only when its claimed item is put back, so it
    # counts for as long as its item is queued. Reads the Hashes only: no history and no git.
    #
    # @param snapshot [Hash] a {WorkQueueStore#snapshot}
    # @return [Boolean]
    def self.timed?(snapshot)
      return false unless snapshot["enabled"] == true && !snapshot["paused"]
      snapshot["items"].any? { |item| WorkQueueItem.startable?(item) && (item["needs"] || []).any? { |need| !need["met_at"] } }
    end

    # @param item [Hash] a pending item or a finished entry
    # @return [String] its task's title, else what it runs, unescaped
    def self.title(item)
      item.dig("source", "title") || WorkQueueItem.summary(item)
    end

    # Refuses an item whose needs lead back to it through queued items. Only an unmet need of a queued item counts, and
    # a cycle the item is no part of is left alone.
    #
    # @param items [Array<Hash>] the pending items, with or without the new one
    # @param item [Hash] the item to add, `queued`, with its `id`, `needs` and `source`
    # @return [void]
    # @raise [Workspace::Error] `queue_needs_cycle`, with `details` of `items`: the ids along the cycle, the first one
    #   last again
    def self.check_cycle!(items, item)
      start = items.find { |each| each == item } || item
      pending = new(items: items.include?(item) ? items : [*items, item], finished: -> { [] })
      seen = {}.compare_by_identity
      paths = [[start]]
      until paths.empty?
        path = paths.shift
        pending.followed(path.last).each do |needed|
          refuse_cycle([*path, needed]) if needed.equal?(start)
          next if seen[needed]
          seen[needed] = true
          paths << [*path, needed]
        end
      end
    end

    # @param blocker [Hash] an entry of {Verdict#blockers}
    # @return [String] what the item needs, how that stands and, when it has failed, what helps; safe for a terminal
    #   and without a full stop
    def self.text(blocker)
      name = named(blocker["item"], blocker["title"])
      merged = blocker["until"] == MERGED
      needs = merged ? "needs #{name} on the default branch" : "needs #{name} to succeed"
      case blocker["state"]
      when "queued", "starting", "active", "held" then "#{needs}; it is #{blocker["state"]}"
      when "on_hold" then "#{needs}; it is on hold"
      when "not_merged" then "#{needs}; commit #{TerminalText.escape(blocker["commit"].to_s[0, 8])} is not there yet"
      when "no_commit"
        "#{needs}, but no commit was recorded for it, so that can't be checked; remove this item and add it again " \
          "with a need that does not ask for the merge"
      when "removed" then "#{needs}, but it is no longer in the queue or its history; #{REMEDY}"
      else "#{needs}, but it ended as #{TerminalText.escape(blocker["state"].to_s.tr("_", " "))}; #{REMEDY}"
      end
    end

    # A task of a list is followed to its retry. An item added by hand gets a new id, so queueing it again is no help.
    REMEDY = "add its task list again with --retry-failed if it came from one, or remove this item and add it again without the need"
    private_constant :REMEDY

    # @api private
    def self.named(id, title)
      title = title.to_s.scrub
      return TerminalText.escape(id) if title.strip.empty?
      title = "#{title[0, TITLE_LENGTH - 3]}..." if title.length > TITLE_LENGTH
      "#{TerminalText.escape(id)} (#{TerminalText.escape(title)})"
    end

    # @api private
    def self.refuse_cycle(path)
      names = path.map { |each| named(each["id"], title(each)) }
      raise Workspace::Error.new("These items would wait for each other and never start: #{names.join(" -> ")}.",
        code: "queue_needs_cycle", details: {items: path.map { |each| each["id"] }})
    end
    private_class_method :named, :refuse_cycle

    # @param items [Array<Hash>] every pending item of the queue, in queue order
    # @param finished [#call] gives the finished entries, oldest first; called at most once, and never for items without
    #   needs. {#verdict}, {#pick} and {#proven} call it only for an unmet need that no pending item answers
    def initialize(items:, finished:)
      @items = items
      @finished = finished
    end

    # Every need of an item, met ones too. A claimed item's needs were met when it was claimed, so those of an item
    # that is not queued read as met whatever has become of them since. That is not proof for a finished entry: an item
    # ended before it ever started, as `cleanup --leftovers` does, reads the same.
    #
    # @param item [Hash] a pending item or a finished entry
    # @param on_base [Array<String>] commits known to be on the default branch
    # @return [Array<Need>] in stored order; empty for an item without needs
    def resolve(item, on_base: [])
      (item["needs"] || []).map { |need| open?(item, need) ? judge(need, on_base) : met_before(need) }
    end

    # @param item [Hash] as for {#resolve}
    # @param on_base [Array<String>] commits known to be on the default branch
    # @return [Verdict] `need_failed` when any need failed, else `need_waiting` when any is unmet, else `ready`
    def verdict(item, on_base: [])
      unmet = open_needs(item).map { |need| judge(need, on_base) }.reject(&:met?)
      state = if unmet.empty? then READY
      elsif unmet.any? { |need| need.verdict == FAILED } then FAILED
      else WAITING
      end
      Verdict.new(state: state, blockers: unmet.map(&:blocker))
    end

    # The first candidate that is ready is the one to start. But when one before it waits only to learn whether commits
    # are on the default branch, those commits come first, unless this is the final round.
    #
    # @param candidates [Array<Hash>] the queued items that may start, in queue order
    # @param on_base [Array<String>] commits known to be on the default branch
    # @param final [Boolean] take a commit not in `on_base` as not merged, and never ask for a check
    # @return [Pick]
    def pick(candidates, final:, on_base: [])
      commits = []
      waiting = nil
      ready = candidates.find do |item|
        answer = verdict(item, on_base: on_base)
        next true if answer.ready?
        waiting ||= [item, answer]
        commits |= undecided(answer) unless final
        false
      end
      return Pick.new(item: nil, commits: commits, waiting: nil, verdict: nil) if commits.any?
      return Pick.new(item: ready, commits: [], waiting: nil, verdict: nil) if ready
      Pick.new(item: nil, commits: [], waiting: waiting&.first, verdict: waiting&.last)
    end

    # The needs a pass has now proven, to stamp `met_at` on.
    #
    # @param items [Array<Hash>]
    # @param on_base [Array<String>] commits known to be on the default branch
    # @return [Array<Hash>] the stored `merged` needs of the queued ones that `on_base` meets and that have no `met_at`;
    #   the same objects the items hold
    def proven(items, on_base)
      return [] if on_base.empty?
      merged = items.flat_map { |item| open_needs(item) }.select { |need| need["until"] == MERGED }
      merged.select { |need| judge(need, on_base).met? }
    end

    # @param need [Hash] a stored need
    # @return [Hash, nil] what the need stands for now, met or not: the pending item, else the newest finished entry; nil
    #   when nothing matches
    def find(need)
      pending(need) || finished(need)
    end

    # @api private
    # @return [Array<Hash>] the pending items a queued item waits for
    def followed(item)
      open_needs(item).filter_map { |need| pending(need) }
    end

    private

    def open_needs(item)
      (item["needs"] || []).select { |need| open?(item, need) }
    end

    # Whether the need still has to be judged: it has no `met_at` and its item was not claimed yet.
    def open?(item, need)
      item["state"] == "queued" && !need["met_at"]
    end

    def judge(need, on_base)
      item = pending(need)
      return found(need, item, item["on_hold"] ? "on_hold" : item["state"], WAITING) if item
      entry = finished(need)
      return Need.new(need: need, id: need["item"], found: nil, state: "removed", verdict: FAILED, commit: nil) unless entry
      return found(need, entry, entry["outcome"], FAILED) unless entry["outcome"] == "succeeded"
      return found(need, entry, "succeeded", READY) unless need["until"] == MERGED
      commit = entry["commit"]
      return found(need, entry, "no_commit", FAILED) unless commit
      return found(need, entry, "succeeded", READY, commit) if on_base.include?(commit)
      found(need, entry, "not_merged", WAITING, commit)
    end

    def found(need, item, state, verdict, commit = nil)
      Need.new(need: need, id: item["id"], found: item, state: state, verdict: verdict, commit: commit)
    end

    # The entry that met the need is the newest one that succeeded, whatever was queued or ended after it.
    def met_before(need)
      entry = entries.reverse_each.find { |each| each["outcome"] == "succeeded" && matches?(need, each) }
      Need.new(need: need, id: entry ? entry["id"] : need["item"], found: entry, state: "succeeded", verdict: READY,
        commit: (entry["commit"] if entry && need["until"] == MERGED))
    end

    # The commits of an item that waits for nothing else.
    def undecided(verdict)
      return [] unless verdict.blockers.all? { |blocker| blocker["state"] == "not_merged" }
      verdict.blockers.map { |blocker| blocker["commit"] }
    end

    def pending(need)
      @items.find { |item| matches?(need, item) }
    end

    def finished(need)
      entries.reverse_each.find { |entry| matches?(need, entry) }
    end

    def entries
      @entries ||= @finished.call
    end

    def matches?(need, item)
      return item["id"] == need["item"] unless need["list"] && need["task"]
      item.dig("source", "list") == need["list"] && item.dig("source", "task") == need["task"]
    end
  end
end
