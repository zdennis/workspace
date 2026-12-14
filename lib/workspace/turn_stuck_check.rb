require "digest"

module Workspace
  # Says whether a Claude Code pane's turn has hung: its screen shows a moving
  # spinner, yet for a long time no hook event came and nothing is open that
  # would explain the silence. {PaneScanner#refresh} asks it last, once per scan,
  # inside the monitor's lock.
  #
  # It keeps two facts on the pane. +:turn_stuck+ (`{at:}`) says the turn is hung.
  # +:unstuck_at+ is the last time this monitor had proof that it is not; with
  # neither, as after a daemon restart, nothing can be said.
  #
  # It adds up silent seconds and compares no clocks: sleep, a paused daemon or a
  # skipped scan adds one capped gap, so a healthy turn isn't marked when the
  # machine wakes. A scan that can't be read one way or the other pauses the count,
  # so one odd frame doesn't start it again.
  class TurnStuckCheck
    # Seconds without a hook event before a pane's silence is looked at.
    QUIET_AFTER = 60

    # Least seconds between two readings with no running turn for them to count as two.
    CLEAR_GAP = 5

    # The most one scan adds to the count, unless two poll intervals are longer.
    LONGEST_GAP = 60

    # What a failed capture leaves as the pane's digest.
    EMPTY_DIGEST = Digest::SHA256.hexdigest("")

    # Holds the Mac awake for the length of a turn and says nothing about it.
    IGNORED_CHILD = "caffeinate"
    private_constant :EMPTY_DIGEST, :IGNORED_CHILD

    # @param limit [#call] answers the silent seconds after which a turn counts as
    #   hung, or nil when detection is off; asked again at each reading, so a
    #   change applies without a daemon restart
    # @param idle_after [Numeric] seconds of unchanged output before idle
    # @param poll_interval [Numeric] seconds between scans
    # @param detector [#call] finds the agent's own process by the names the
    #   workspace is configured with (see {AgentDetector})
    # @param idle_prompt_check [Workspace::IdlePromptCheck] reads a running turn off the screen
    def initialize(limit:, idle_after:, poll_interval:, detector:, idle_prompt_check: IdlePromptCheck.new)
      @limit = limit
      @idle_after = idle_after
      @longest_gap = [LONGEST_GAP, poll_interval * 2].max
      @detector = detector
      @idle_prompt_check = idle_prompt_check
      @claude = AgentProvider.find("claude")
    end

    # @param pane [Hash] the pane's record, already brought up to date by this
    #   scan; changed in place
    # @param tree [Workspace::ProcessTree::Snapshot]
    # @param now [Time] the scan's time
    # @param capture [#call] answers the pane's styled screen, or nil; called
    #   only for a moving, quiet Claude Code pane with detection on
    # @return [void]
    def call(pane, tree, now, capture)
      gap = note_scan(pane, now)
      return PaneEvents.note_unstuck(pane, now) if pane[:agent_pid].nil? || still?(pane, gap)
      return forget(pane) if pane[:kind] != "claude" || recent_event?(pane, now)

      moving = moving?(pane, now)
      if moving || pane[:turn_stuck]
        limit = @limit.call
        return forget(pane) unless limit
      end
      reading = moving ? @idle_prompt_check.turn_reading(pane[:kind], capture.call) : nil
      return PaneEvents.note_unstuck(pane, now) if cleared?(pane, reading, now)
      return forget(pane) if pane[:hook_kind] != pane[:kind] || pane[:turn_failed]
      return if reading != :running || busy?(pane, tree)

      count(pane, gap, limit, now)
    end

    private

    # @return [Numeric] seconds since the pane's last scan, capped
    def note_scan(pane, now)
      pane[:first_scan_at] ||= now
      gap = pane[:stuck_checked_at] ? (now - pane[:stuck_checked_at]).clamp(0, @longest_gap) : 0
      pane[:stuck_checked_at] = now
      gap
    end

    # The same screen for +idle_after+ seconds. One gap counts for half of them at
    # most, since the first scan after the machine wakes can see the frame drawn
    # before it slept.
    def still?(pane, gap)
      same = pane[:digest] == pane[:still_digest] && pane[:digest] != EMPTY_DIGEST
      pane[:still_digest] = pane[:digest]
      pane[:still_seconds] = same ? pane[:still_seconds].to_f + [gap, @idle_after / 2.0].min : 0
      same && pane[:still_seconds] >= @idle_after
    end

    # A pane no event has come from is quiet since the first scan.
    def recent_event?(pane, now)
      now - (pane[:last_event_at] || pane[:first_scan_at]) < QUIET_AFTER
    end

    # The activity state, not the reported one: a pane whose Stop came before the
    # hang reads `done` while its spinner moves.
    def moving?(pane, now)
      PaneStates.state_of(pane, now - pane[:last_activity_at], @idle_after) == "working"
    end

    # Two readings with no running turn and none with one between them. The second
    # must be of a changed screen: one odd frame that stands for two scans is still
    # one reading, and a screen that stays the same is {#still?}'s to judge.
    def cleared?(pane, reading, now)
      pane.delete(:first_clear) if reading == :running
      return false unless reading == :clear

      first = (pane[:first_clear] ||= {at: now, digest: pane[:digest]})
      now - first[:at] >= CLEAR_GAP && pane[:digest] != first[:digest]
    end

    def busy?(pane, tree)
      !pane[:waits].empty? || !pane[:open_tools].to_h.empty? || !pane[:background_subagents].to_a.empty? ||
        pane[:agents].any? { |agent| agent[:state] == "running" } || child_of_turn?(pane, tree)
    end

    # With no agent found there is no telling what runs under it, so it counts as busy.
    def child_of_turn?(pane, tree)
      agent = agent_at_or_below(pane[:agent_pid], tree)
      agent.nil? || started_child?(agent, pane[:turn_began_at], tree)
    end

    # An older child that is itself the agent has a wrapper for its parent, so its
    # own children count too. `ps` gives a start to the whole second, so the turn's
    # is cut to one as well.
    def started_child?(pid, began, tree)
      tree.children(pid).any? do |child|
        next false if ignored?(child)

        started = ProcessTree.started_at(child)
        began.nil? || started.nil? || started.to_i >= began.to_i ||
          (agent_at_or_below(child[:pid], tree) == child[:pid] && started_child?(child[:pid], began, tree))
      end
    end

    # The pane's +:agent_pid+ is its shell when tmux names the agent as the pane's
    # command. No command is given here, so the detector goes by the processes.
    def agent_at_or_below(pid, tree)
      @detector.call(command: "", pid: pid, tree: tree, providers: [@claude])&.fetch(:pid)
    end

    def ignored?(child)
      [child[:command], child[:args].to_s.split.first].any? { |program| File.basename(program.to_s) == IGNORED_CHILD }
    end

    def count(pane, gap, limit, now)
      pane[:silent_seconds] = pane[:silent_seconds].to_f + gap
      if pane[:silent_seconds] >= limit
        pane[:turn_stuck] ||= {at: now}
      else
        pane.delete(:turn_stuck)
      end
    end

    def forget(pane)
      pane.delete(:silent_seconds)
      pane.delete(:turn_stuck)
    end
  end
end
