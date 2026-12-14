module Workspace
  # The one reading of "the input box is empty and nothing is running" for a
  # pane: {TypingSafety} must pass on the pane's styled screen, so the prompt
  # is on screen and the input is empty (a suggestion counts as empty), and no
  # busy row may show near the box.
  #
  # A busy row is a spinner row, `esc to interrupt` or `Retrying in`, looked
  # for only in {ROWS_ABOVE} rows above the input box's opening rule. Below that
  # rule only the two wordings count: a custom status line cut short with an
  # ellipsis has a spinner row's shape. A pane displaying this wording, or a
  # transcript quoting it, higher up doesn't read busy. Claude Code draws a task
  # list between the spinner and the box, so the rows above reach past a long one.
  #
  # A pane whose turn has ended with background work left reads
  # `✻ Waiting for 1 background agent to finish` or `· 1 shell still running`,
  # with no ellipsis, and a sub-agent row has text after its ellipsis; neither
  # is busy. Anything else shaped like a spinner, a task row ending in an
  # ellipsis included, reads busy, which keeps the refusal.
  #
  # A finished turn ends with a {DONE_ROW} such as `✻ Brewed for 57s · done
  # 12:51 PM`. Rows above the last one belong to that turn's transcript, so
  # a reply that quotes `esc to interrupt` or ends a line in an ellipsis does
  # not read busy; a new turn's spinner is drawn below it and still does.
  class IdlePromptCheck
    # One glyph, a verb of any spelling, the ellipsis, then nothing or a timer.
    # No `:`, so a `⎿  Tip: ...…` row is not one.
    SPINNER_ROW = /\A\s*\S\s+[^():]{1,60}…\s*(\(.*)?\z/

    # Words that only a running turn shows.
    BUSY_WORDS = /esc to interrupt|Retrying in/

    # A spinner row known by one of Claude Code's own glyphs at the left edge, so
    # its text may be of any length and hold a colon or a bracket, which
    # {SPINNER_ROW} must leave out. Only {#turn_reading} goes by it.
    GLYPH_SPINNER_ROW = /\A[·✢✳✶✻✽*]\s+\S.*…\s*(\(.*)?\z/

    # The agent's own status rows while it waits to retry an API call, which goes
    # on by itself: the status row at the left edge, a `⎿` row that must touch the
    # live spinner, and a row below the input box. Only an API error may stand
    # before the words and a time must follow, since a spinner is named for its
    # task and a `⎿` row may hold a task or a `Next:` line that quotes them.
    RETRY_WAIT = /Retrying in \d+ ?(?:s|m|seconds?|minutes?)\b/
    RETRY_STATUS = /(?:API [Ee]rror(?: \([^)]*\)|: [^·]*)? ?· )?#{RETRY_WAIT}/
    GLYPH_RETRY_ROW = /\A[·✢✳✶✻✽*]\s+#{RETRY_STATUS}/
    NESTED_RETRY_ROW = /\A\s*⎿\s+#{RETRY_STATUS}/
    FOOTER_RETRY_ROW = /\A\s*#{RETRY_WAIT}/

    # A row nested under another. A tool's `⎿  Running…` stays on an interrupted
    # screen, so {#turn_reading} takes no such row for the spinner.
    NESTED_ROW = /\A\s*⎿/

    # The rule that closes the input box. Typed rows are indented, so a rule in a
    # draft is not taken for it.
    CLOSING_RULE = /\A─{3,}/

    # The line Claude Code draws when a turn ends: a glyph, a verb, `for` and the
    # elapsed time, then `· done`, which may be followed by the clock time and
    # `· 1 shell still running`.
    DONE_ROW = /\A\S\s+\S+ for (\d+[dhms]\s*)+· done\b/

    # Rows above the input box's opening rule that are searched: the spinner,
    # the `⎿  Tip:` lines under it and a task list.
    ROWS_ABOVE = 16

    # @param safety [Workspace::TypingSafety] the typed-text test
    # @param providers [Array<Workspace::AgentProvider>] the known agents
    def initialize(safety: TypingSafety.new, providers: AgentProvider.all)
      @safety = safety
      @providers = providers
    end

    # @param facts [Hash, nil] {Workspace::SessionMonitor#typing_facts}
    # @param styled_capture [String, #raw, nil] {Workspace::Tmux#capture_screen_styled},
    #   or a {Workspace::Tmux::StyledCapture} with scrollback rows
    # @return [Hash, nil] nil when the box is empty and nothing is running, else
    #   `:reason` and `:message`: {TypingSafety}'s, or `turn_started` for a busy row
    def refusal(facts, styled_capture)
      screen = StyledScreen.parse(styled_capture)
      refused = @safety.check(facts, screen)
      return refused.slice(:reason, :message) if refused
      return nil unless busy_row?(screen, facts[:kind])

      {reason: "turn_started", message: "a spinner or another sign of a running turn shows above the input box"}
    end

    # What the screen says about the pane's turn, whatever the input box holds.
    #
    # A wrong `:clear` would erase a hang and a wrong `:running` only lets a long
    # count go on, so `Retrying in` counts as a retry only on a row shaped and
    # placed as the agent's own status. Anywhere else above the box (a reply, a
    # prompt, tool output) it reads `:running`, as it does for {#refusal}.
    #
    # @param kind [String, nil] the agent's kind, such as "claude"
    # @param styled_capture [String, #raw, nil] as for {#refusal}
    # @return [Symbol, nil] `:clear` when no sign of a running turn shows, or the
    #   agent's own status row says it is waiting to retry an API call; `:running`
    #   for a spinner, `esc to interrupt` or any other `Retrying in`, text in the
    #   input box left out; nil when nothing can be said: no capture, or no input
    #   box on screen
    def turn_reading(kind, styled_capture)
      screen = StyledScreen.parse(styled_capture)
      pattern = @providers.find { |provider| provider.key == kind }&.ready_pattern
      return nil unless screen && pattern

      above, below = rows_around_box(screen, pattern)
      return nil unless above
      closing_rule = below.index { |row| row.match?(CLOSING_RULE) }
      footer = closing_rule ? below[(closing_rule + 1)..] : []
      return :clear if retrying?(above, footer)

      # With no closing rule on screen the draft can't be told from what is below it.
      busy = above.any? { |row| running_row?(row) } || (closing_rule ? footer : below).any? { |row| row.match?(BUSY_WORDS) }
      busy ? :running : :clear
    end

    private

    def busy_row?(screen, kind)
      above, below = rows_around_box(screen, @providers.find { |provider| provider.key == kind }.ready_pattern)
      above.nil? || busy_rows?(above, below)
    end

    def running_row?(row)
      row.match?(BUSY_WORDS) || row.match?(GLYPH_SPINNER_ROW) || (row.match?(SPINNER_ROW) && !row.match?(NESTED_ROW))
    end

    def retrying?(above, footer)
      return true if footer.any? { |row| row.match?(FOOTER_RETRY_ROW) }

      live = above.rindex { |row| row.match?(GLYPH_SPINNER_ROW) || row.match?(GLYPH_RETRY_ROW) }
      return false unless live

      above[live].match?(GLYPH_RETRY_ROW) || above[live + 1].to_s.match?(NESTED_RETRY_ROW) || retry_row_over?(above, live)
    end

    # A tool's output also starts with `⎿`, right under the tool's own row, so a
    # row over the spinner counts only with a blank one above it.
    def retry_row_over?(above, live)
      live >= 2 && above[live - 1].match?(NESTED_RETRY_ROW) && above[live - 2].strip.empty?
    end

    def busy_rows?(above, below)
      above.any? { |row| row.match?(SPINNER_ROW) || row.match?(BUSY_WORDS) } || below.any? { |row| row.match?(BUSY_WORDS) }
    end

    # The rows searched above the input box, those up to the last finished turn
    # left out, and the rows below its opening rule; nil when no box is on screen.
    def rows_around_box(screen, pattern)
      box = screen.input_box(pattern)
      return nil if box.nil?

      text = screen.text
      opening_rule = text[0...box.begin(0)].count("\n")
      lines = text.tr("\u00a0", " ").split("\n", -1)
      above = lines[[opening_rule - ROWS_ABOVE, 0].max...opening_rule]
      done = above.rindex { |row| row.match?(DONE_ROW) }
      above = above[(done + 1)..] if done
      [above, lines[(opening_rule + 1)..]]
    end
  end
end
