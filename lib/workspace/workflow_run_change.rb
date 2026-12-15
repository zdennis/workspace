module Workspace
  # The one way a workflow run changes: under the run's lock, with the attempt record's reasons kept before and
  # after the change, a `line` entry owed ({WorkflowOwed}) in the same write for each step line the change registered, the history lines its block wrote ({#event}) queued and written with `from_state`, `to_state`, `actor` and `cause`
  # once the run is stored and before the lock is given up, `workflow_changed` written when what a reader sees moved (its failure skipping nothing after it), an `alert` entry owed in the same write for each
  # alert episode the change started and each follow-up its block owed ({Context#owe}), sent in that order and cleared once the lock is given up ({#settle_owed} sends one a crash left), and then the line of each step the change started typed, through +deliver+, one after another. It never runs a check, a review round or a window close: a
  # block that registers one reads it back from its {Context} and the caller runs it through
  # {WorkflowEvaluation#finish_follow_ups}.
  class WorkflowRunChange
    # Who a change can be made by: the run's agent, a person, the sweep and the agent daemon, or the engine itself.
    # The rule: a change carries the actor that began the action, including the checks and review-round decisions that
    # follow it once the lock is given up, so a step's `step_passed` reads the same with or without a `status:` check.
    # `engine` is kept only for changes no outside actor asks for: the settle after a line is typed, `record_remote`,
    # a review round's delivery and a round's rerun.
    ACTORS = %w[engine agent person sweep daemon].freeze

    # The default of `via:`: the caller said nothing, so the change stamps no `via` on its lines. Passing nil is a
    # statement (no channel) and stamps `via: null`.
    UNSET = Object.new.freeze

    # What one change hands out of its block: the step line to type after the lock, the check to run, the review round to
    # run, the ended round whose revision is computed again, the review window to close and the history lines queued.
    # A new one is made for every {WorkflowRunChange#call}, so no follow-up outlives the change that made it.
    class Context
      # @return [String] who made the change, one of {ACTORS}
      attr_reader :actor

      # @return [String] why the change was made, a short snake_case code; the default `cause` of the lines it queues
      attr_reader :cause

      # @return [Object] how the change was asked for (the channel the caller came through), or {UNSET} when not said
      attr_reader :via

      # @param actor [String] one of {ACTORS}
      # @param cause [String] why the change is made
      # @param via [Object] how the change was asked for; {UNSET} when not said
      def initialize(actor, cause, via = UNSET)
        @actor = actor
        @cause = cause
        @via = via
      end

      # @return [Hash{String=>Object}, nil] the last step line registered with {#deliver}
      def delivery = deliveries.last

      # @return [Array<Hash{String=>Object}>] every step line registered with {#deliver}, in order: one, or one per
      #   sibling of a fan_out group the change dispatched
      def deliveries = @deliveries || []

      # Registers the one line to type, in place of any registered before, as a change that starts one step has.
      #
      # @param delivery [Hash{String=>Object}] the line a dispatched attempt has to have typed
      # @return [Hash{String=>Object}]
      def deliver(delivery)
        @deliveries = [delivery]
        delivery
      end

      # Registers a line to type after those registered before, in place of one for the same step only: each sibling
      # of a fan_out group the change starts has its own line, typed in turn.
      #
      # @param delivery [Hash{String=>Object}] the line a dispatched attempt has to have typed
      # @return [Hash{String=>Object}]
      def add_delivery(delivery)
        @deliveries = deliveries.reject { |each| each["step"] == delivery["step"] } << delivery
        delivery
      end

      # Puts the registered lines back with their claims stamped, as {WorkflowRunChange#call} owes them; not for blocks.
      #
      # @param stamped [Array<Hash{String=>Object}>] one per line registered, in order
      # @return [void]
      def claimed(stamped)
        @deliveries = stamped
      end

      # With an argument, registers the check or proof to run once the lock is given up; without, the one registered.
      #
      # @param found [Hash{String=>Object}, nil]
      # @return [Hash{String=>Object}, nil]
      def check(found = nil)
        found ? @check = found : @check
      end

      # With an argument, registers the review round to run once the lock is given up; without, the one registered.
      #
      # @param found [Hash{String=>Object}, nil]
      # @return [Hash{String=>Object}, nil]
      def review(found = nil)
        found ? @review = found : @review
      end

      # With an argument, registers the ended review round whose revision is computed again once the lock is given
      # up ({WorkflowEvaluation#finish_follow_ups}); without, the one registered.
      #
      # @param found [Hash{String=>Object}, nil] "step", "attempt", "round" and "try" of the round's `recompute` mark
      # @return [Hash{String=>Object}, nil]
      def review_end(found = nil)
        found ? @review_end = found : @review_end
      end

      # With an argument, registers the review window of an ended round to close once the lock is given up; without,
      # the one registered.
      #
      # @param found [Hash{String=>Object}, nil] "step", "round" and "pane" (nil when the round never recorded one)
      # @return [Hash{String=>Object}, nil]
      def close_review(found = nil)
        found ? @close_review = found : @close_review
      end

      # Owes a follow-up {WorkflowRunChange#call} stores in the change's own write as an owed entry ({WorkflowOwed})
      # and sends once the lock is given up, after the change's alerts, given the run as stored: a notice to a person
      # that must not hold the run's lock. A crash before it is sent leaves the entry for {WorkflowRunChange#settle_owed}.
      # One owed again under the same kind and key replaces the one before.
      #
      # @param kind [String] one of {WorkflowOwed::SENT_KINDS} but `alert`, which the change owes itself: `inbox`
      # @param key [String] the entry's key, `review:<run>:<step>` for an `inbox` entry
      # @param payload [Hash{String=>Object}] plain JSON, everything the send needs besides the run
      # @return [void]
      # @raise [ArgumentError] for a kind no send knows, which would sit unsent until it expired
      def owe(kind, key, payload)
        raise ArgumentError, "a change can't owe #{kind.inspect}, expected one of #{OWED_KINDS.join(", ")}" unless OWED_KINDS.include?(kind)
        @owes = owes.reject { |each| each["kind"] == kind && each["key"] == key } << {"kind" => kind, "key" => key, "payload" => payload}
      end

      # The kinds a block may owe ({#owe}): those a settle sends but `alert`, which the change owes itself.
      OWED_KINDS = (WorkflowOwed::SENT_KINDS - %w[alert]).freeze

      # @return [Array<Hash{String=>Object}>] the follow-ups registered with {#owe}, in order: "kind", "key", "payload"
      def owes = @owes || []

      # Queues a line of the run's history, written once the run is stored, with the change's `from_state` and
      # `to_state`; dropped when the change raises.
      #
      # @param type [String]
      # @param data [Hash{String=>Object}]
      # @return [void]
      def event(type, data = {})
        (@events ||= []) << [type, data]
      end

      # @return [Array<Array(String, Hash)>] the lines queued with {#event}, in order
      def events = @events || []
    end

    # @param store [Workspace::WorkflowRunStore]
    # @param attempt_record [Workspace::WorkflowAttemptRecord] keeps each attempt's reasons
    # @param deliver [#call] types a registered line, given the run id and the delivery; its result is the change's
    # @param alerts [Workspace::WorkflowAlerts, nil] reads the marks before and after, and fires what moved
    # @param event_log [Workspace::EventLog, nil] gets `workflow_changed`
    # @param run_inbox [Workspace::WorkflowRunInbox, nil] resolves the run's review requests and alerts once a change
    #   ends it, after the owed follow-ups are sent and outside the run's lock
    # @param review_summary [Workspace::WorkflowReviewSummary, nil] posts an owed `inbox` entry ({WorkflowReviewSummary#post_owed});
    #   nil posts none, and the entry stays owed until it expires
    # @param clock [#call] returns the current Time, for the `since` of an owed entry
    def initialize(store:, attempt_record:, deliver:, alerts: nil, event_log: nil, run_inbox: nil, review_summary: nil, clock: -> { Time.now })
      @store = store
      @review_summary = review_summary
      @clock = clock
      @attempt_record = attempt_record
      @deliver = deliver
      @alerts = alerts
      @event_log = event_log
      @run_inbox = run_inbox
    end

    # Runs one change to a run under its lock and announces it, then types the line of each step the change started.
    #
    # @param run_id [String]
    # @param actor [String] who makes the change, one of {ACTORS}; written on every history line the change queues
    # @param cause [String] why the change is made, a short snake_case code (`approve`, `turn_ended`, `tick`, ...);
    #   written on every history line the change queues that has no `cause` of its own
    # @param via [Object] how the change was asked for (the channel the caller came through); written as `via` on every
    #   history line the change queues that has no `via` of its own, nil included; nothing is written when not passed
    # @param nonblocking [Boolean] return nil at once when another process is changing the run
    # @yieldparam run [WorkflowRun] the stored run, with its reason history kept
    # @yieldparam ctx [Context] this change's follow-ups
    # @yieldreturn [WorkflowRun, nil] the run to store; nil means no change: the run as given is stored
    # @return [WorkflowRun, Object, nil] the run afterwards, or what +deliver+ returned for the last line
    #   registered; nil when +nonblocking+ and the run is busy
    # @raise [ArgumentError] when +actor+ is not one of {ACTORS}, or +cause+ is not a non-empty String
    # @raise [Workspace::Error] code `unknown_run`, `run_not_active`, and what the block raises
    def call(run_id, actor:, cause:, via: UNSET, nonblocking: false)
      raise ArgumentError, "unknown actor #{actor.inspect}, expected one of #{ACTORS.join(", ")}" unless ACTORS.include?(actor)
      raise ArgumentError, "a run change needs a cause, got #{cause.inspect}" unless cause.is_a?(String) && !cause.empty?
      ctx = Context.new(actor, cause, via)
      before = nil
      alert_before = nil
      from_state = nil
      owing = []
      after_write = ->(stored) { flush(run_id, ctx, from_state, stored.state) }
      run = @store.change(run_id, nonblocking: nonblocking, after_write: after_write) do |read|
        before = WorkflowTransitions.fingerprint(read.to_h)
        alert_before = @alerts&.marks(read)
        from_state = read.state
        was_open = @attempt_record.open_attempt(read.to_h)
        given = @attempt_record.reasons(run: read)
        changed = queueing(run_id, ctx) { yield(given, ctx) } || given
        raise TypeError, "a run change's block returned #{changed.class}, not a WorkflowRun" unless changed.is_a?(WorkflowRun)
        kept = @attempt_record.reasons(run: changed, was_open: was_open)
        owed, alerted = owe_alerts(ctx.deliveries.empty? ? kept : owe_lines(kept, ctx), alert_before)
        owed, followed = owe_follow_ups(owed, ctx)
        owing = alerted + followed
        owed
      end
      return nil unless run
      announce(run) unless before == WorkflowTransitions.fingerprint(run.to_h)
      send_now(run_id, owing, run)
      @run_inbox&.resolve(run) if !RunLiveness::TERMINAL_STATES.include?(from_state) && RunLiveness::TERMINAL_STATES.include?(run.state)
      return run if ctx.deliveries.empty?
      ctx.deliveries.map { |delivery| @deliver.call(run_id, delivery) }.last
    end

    # Settles what a run still owes ({WorkflowOwed}) past the delivery window, as the tick and the sweep do: under the
    # run's lock ({WorkflowRunStore#change_owed}), in its active or archived file, entries older than
    # {WorkflowOwed::OWED_MAX_AGE} are cleared unsent, a `line` entry and an `inbox` entry of a run that has ended are
    # cleared unsent (nothing types a line now; the run's end resolved its review requests, and a late post would open one
    # again), and each due `alert` or `inbox` entry is claimed (`claimed_at`), so a second settler looking at once finds
    # it held. Once the lock is given up each claimed entry is sent ({WorkflowAlerts#send_episode},
    # {WorkflowReviewSummary#post_owed}) and then cleared by kind, key and `since`; one whose send failed stays for a
    # later settle. A crash between the send and the clear sends it again: these are at least once. A `line` entry of a
    # going run is left to {WorkflowRecovery#settle_line}. Takes no lock when nothing is to settle.
    #
    # @param run_id [String]
    # @param dry_run [Boolean] say what would be settled; change and send nothing
    # @param nonblocking [Boolean] settle nothing, and answer none, when another process holds the run's lock (the tick's)
    # @return [Array<Hash{String=>Object}>] one per entry settled: "kind", "key" and "outcome" (`sent`, `expired`
    #   or `dropped`)
    # @raise [Workspace::Error] code `unknown_run`, or the store's error when the run file can't be written
    def settle_owed(run_id, dry_run: false, nonblocking: false)
      now = @clock.call
      read = @store.run(run_id)
      ended = RunLiveness::TERMINAL_STATES.include?(read.state)
      found = WorkflowOwed.settling(read.owed, ended: ended, now: now)
      return found.map { |entry, outcome| settled_row(entry, outcome) } if dry_run
      return [] if found.empty?
      cleared = []
      claimed = []
      stamp = now.utc.iso8601(3)
      run = @store.change_owed(run_id, nonblocking: nonblocking) do |owed, stored|
        # Read again under the lock: a run that ended since the first read drops its line and inbox entries.
        found = WorkflowOwed.settling(owed, ended: RunLiveness::TERMINAL_STATES.include?(stored.state), now: now)
        next nil if found.empty?
        cleared = found.reject { |_, outcome| outcome == "sent" }
        claimed = found.filter_map { |entry, outcome| entry.merge("claimed_at" => stamp) if outcome == "sent" }
        gone = found.map(&:first)
        owed.reject { |entry| gone.include?(entry) } + claimed
      end
      return [] if run.nil?
      sent = send_now(run_id, claimed, run)
      cleared.map { |entry, outcome| settled_row(entry, outcome) } + sent.map { |entry| settled_row(entry, "sent") }
    end

    # Appends one line to the run's history. Inside the block of a {#call} for the same run on this thread, the line
    # is queued ({Context#event}) and written once the run is stored, still under the lock; anywhere else (another
    # run, an after-lock block, +deliver+) it is written at once. A change that raises writes none of its queued lines,
    # by design: a block that raises after a side effect (a pane bound, say) leaves no line for that side effect.
    #
    # @param run [Hash{String=>Object}, WorkflowRun] the run, for its id
    # @param type [String]
    # @param data [Hash{String=>Object}]
    # @return [void]
    def event(run, type, data = {})
      id = run.is_a?(WorkflowRun) ? run.id : run["id"]
      ctx = queues[id]
      ctx ? ctx.event(type, data) : @store.record_event(id, type, data)
    end

    private

    # Thread-local, not fiber-local (+Thread.current[]+), so a block that runs its work in a fiber still queues. It
    # assumes one WorkflowRunChange changes a given run on a thread at a time.
    def queues
      Thread.current.thread_variable_get(:workspace_run_change_queues) ||
        Thread.current.thread_variable_set(:workspace_run_change_queues, {})
    end

    def queueing(run_id, ctx)
      previous = queues[run_id]
      queues[run_id] = ctx
      yield
    ensure
      previous ? queues[run_id] = previous : queues.delete(run_id)
    end

    def flush(run_id, ctx, from_state, to_state)
      stamps = {"from_state" => from_state, "to_state" => to_state, "actor" => ctx.actor, "cause" => ctx.cause}
      stamps["via"] = ctx.via unless ctx.via.equal?(UNSET)
      ctx.events.each do |type, data|
        @store.record_event(run_id, type, data.merge(stamps) { |_, own, _| own })
      rescue
        nil
      end
    end

    # Owes one `line` entry per registered line in the change's own write, so a process that dies before the line is
    # typed leaves its record: key "<step>.<attempt>", claim 1, or the claim an entry already under that key holds
    # (a retype raises it). Each line is handed to +deliver+ with that claim stamped on it, in place of any it had.
    def owe_lines(run, ctx)
      hash = run.to_h
      stamped = ctx.deliveries.map do |delivery|
        line = delivery.to_h.except("claim")
        held = WorkflowOwed.line_entry(hash, line)
        claim = [held&.fetch("claim", nil), 1].grep(Integer).max
        entry = held || {"kind" => "line", "key" => WorkflowOwed.line_key(line), "since" => @clock.call.utc.iso8601(3), "claimed_at" => nil}
        hash = WorkflowOwed.add(hash, entry.merge("claim" => claim, "line" => line))
        line.merge("claim" => claim)
      end
      ctx.claimed(stamped)
      WorkflowRun.from_h(hash)
    end

    # Owes one `alert` entry per episode the change started ({WorkflowAlerts#episodes}) in the change's own write, so
    # a process that dies before it is sent leaves its record. An alerts error owes none and never fails the change.
    # @return [Array(WorkflowRun, Array<Hash>)] the run to store and the entries owed
    def owe_alerts(run, before)
      return [run, []] unless @alerts
      since = @clock.call.utc.iso8601(3)
      entries = @alerts.episodes(before, run).map do |episode|
        {"kind" => "alert", "key" => episode["key"], "since" => since, "claimed_at" => nil, "episode" => episode}
      end
      return [run, []] if entries.empty?
      [WorkflowRun.from_h(entries.reduce(run.to_h) { |hash, entry| WorkflowOwed.add(hash, entry) }), entries]
    rescue
      [run, []]
    end

    # Owes one entry per follow-up the block registered ({Context#owe}) in the change's own write.
    # @return [Array(WorkflowRun, Array<Hash>)] the run to store and the entries owed
    def owe_follow_ups(run, ctx)
      return [run, []] if ctx.owes.empty?
      since = @clock.call.utc.iso8601(3)
      entries = ctx.owes.map { |owe| owe.merge("since" => since, "claimed_at" => nil) }
      [WorkflowRun.from_h(entries.reduce(run.to_h) { |hash, entry| WorkflowOwed.add(hash, entry) }), entries]
    end

    # Sends owed entries in order, after the lock, then clears those sent in one write.
    # @return [Array<Hash>] the entries sent
    def send_now(run_id, entries, run)
      sent = entries.select { |entry| send_owed(entry, run) }
      clear_owed(run_id, sent)
      sent
    end

    # Sends one owed entry. @return [Boolean] whether it was sent and may be cleared
    def send_owed(entry, run)
      case entry["kind"]
      when "alert"
        return false unless @alerts
        @alerts.send_episode(entry["episode"].to_h, run)
      when "inbox"
        !!@review_summary&.post_owed(run.to_h, entry["payload"].to_h)
      else
        false
      end
    end

    # Clears +entries+ by kind, key and `since`, so an entry a later change owed under the same key stays. A run that
    # can't be found or written keeps them for a later settle.
    def clear_owed(run_id, entries)
      return if entries.empty?
      gone = entries.map { |entry| entry.slice("kind", "key", "since") }
      @store.change_owed(run_id) { |owed| WorkflowOwed.entries(WorkflowOwed.remove({"owed" => owed}, gone)) }
    rescue
      nil
    end

    def settled_row(entry, outcome) = {"kind" => entry["kind"], "key" => entry["key"], "outcome" => outcome}

    # `workflow_changed`, whose failure must not keep the change's alerts and follow-ups from going out.
    def announce(run)
      changed(run.to_h)
    rescue
      nil
    end

    def changed(run)
      @event_log&.record(type: "workflow_changed", project: run["workspace"],
        data: {"run_id" => run["id"], "workflow" => run["workflow"], "workspace" => run["workspace"],
               "state" => WorkflowTransitions.hold?(WorkflowRun.slot(run, run["current"], "reason")) ? "running" : run["state"],
               "step" => run["current"], "reason" => run["parked"] ? nil : WorkflowRun.slot_dig(run, run["current"], "reason", "code")})
    end
  end
end
