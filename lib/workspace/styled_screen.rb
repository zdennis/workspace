# frozen_string_literal: true

module Workspace
  # A pane's screen read from `tmux capture-pane -e -p`, which keeps the
  # styling: for each character it knows whether the text was drawn faint
  # (SGR 2), as a suggestion is, and whether it was drawn as a hint at all:
  # faint, or in an explicit foreground colour that is not the default (39).
  # Coding agents draw placeholders and suggestions in such a hint styling
  # and typed text in the default one, so {#hint?} tells one from the other
  # whatever colour an agent release picks for its hints; {#faint?} stays
  # the narrower SGR-2-only reading.
  #
  # A line is "proven" when every escape on it was understood. A link
  # (OSC 8) is dropped and has no effect on that. A shift character
  # (\016, \017), any other escape, or a cell drawn in reverse video
  # without faint (where a cursor may sit) leaves only its own line
  # unproven, so odd output elsewhere on screen does not hide a
  # suggestion; callers keep today's refusal for an unproven line.
  class StyledScreen
    COLOR_INTRODUCERS = %w[38 48 58].freeze
    OSC_8 = /\A\e\]8;[^\a\e]*(?:\a|\e\\)/
    OSC_ANY = /\A\e\][^\a\e]*(?:\a|\e\\)?/
    CSI = /\A\e\[([0-?]*)([ -\/]*)([@-~])/
    SHIFT_CHARACTERS = "\u000e\u000f"

    # Parses raw `capture-pane -e -p` output.
    #
    # @param capture [String, #raw, nil] the captured screen; an object that
    #   answers +raw+ and +history_rows+ (a capture with scrollback) is read
    #   with its first +history_rows+ rows counted as history
    # @return [StyledScreen, nil] nil when +capture+ is nil
    def self.parse(capture)
      return nil if capture.nil?
      return new(capture) unless capture.respond_to?(:history_rows)

      new(capture.raw, history_rows: capture.history_rows)
    end

    # @return [String] the plain screen: the same text `capture-pane -p`
    #   gives, with trailing spaces cut from every line
    attr_reader :text

    # @return [Integer] how many leading rows of {#text} are scrollback
    #   history rather than the visible screen
    attr_reader :history_rows

    # @param raw [String] captured screen with escape sequences
    # @param history_rows [Integer] how many leading rows are history
    def initialize(raw, history_rows: 0)
      @history_rows = [history_rows.to_i, 0].max
      @faint = []
      @hint = []
      @proven = []
      @text = +""
      state = {faint: false, reverse: false, fg: :default}
      raw.scrub.split("\n", -1).each_with_index do |line, index|
        cells, proven = read_line(line, state)
        @faint << cells.map { |cell| cell[0] }
        @hint << cells.map { |cell| cell[1] }
        @proven << proven
        @text << cells.map { |cell| cell[2] }.join.rstrip
        @text << "\n" if index < raw.count("\n")
      end
    end

    # Whether the character at a position was drawn faint.
    #
    # @param line [Integer] zero-based line of the screen
    # @param column [Integer] zero-based character position on that line
    # @return [Boolean] false for a position that is not on the screen
    def faint?(line, column)
      cells = @faint[line]
      return false if cells.nil? || column.negative?

      cells[column] == true
    end

    # Whether the character at a position was drawn as a hint: faint, or in
    # an explicit foreground colour that is not the default. Typed text is
    # drawn in the default colour, so this is what tells a placeholder or a
    # suggestion from a draft, whatever colour an agent release picks.
    #
    # @param line [Integer] zero-based line of the screen
    # @param column [Integer] zero-based character position on that line
    # @return [Boolean] false for a position that is not on the screen
    def hint?(line, column)
      cells = @hint[line]
      return false if cells.nil? || column.negative?

      cells[column] == true
    end

    # Whether every escape on a line was understood, so its styling can be
    # trusted.
    #
    # @param line [Integer] zero-based line of the screen
    # @return [Boolean] false for a line that is not on the screen
    def proven?(line)
      @proven[line] == true
    end

    # @return [Integer] the number of lines
    def size
      @faint.size
    end

    # The last match of a pattern in the plain screen, kept only when the
    # row holding the match's last character is on the visible screen. The
    # last match is the newest input box, so one found in history is not
    # replaced by an earlier match.
    #
    # @param pattern [Regexp] what the input box looks like
    # @return [MatchData, nil]
    def input_box(pattern)
      match = nil
      offset = 0
      while (found = pattern.match(@text, offset))
        match = found
        offset = (found.end(0) > found.begin(0)) ? found.end(0) : found.end(0) + 1
        break if offset > @text.length
      end
      return nil if match.nil? || match.end(0).zero?

      row = @text[0, match.end(0) - 1].count("\n")
      (row >= @history_rows) ? match : nil
    end

    # @return [Array<String>] the rows of {#text} below the history rows;
    #   the one row-splitting rule readers of the screen share
    def visible_lines
      @text.split("\n", -1).drop(@history_rows)
    end

    private

    def read_line(line, state)
      cells = []
      proven = true
      rest = line
      until rest.empty?
        if rest.start_with?("\e")
          if (match = rest.match(OSC_8))
            rest = match.post_match
          elsif (match = rest.match(CSI))
            if match[3] == "m" && match[1].match?(/\A[0-9;:]*\z/) && match[2].empty?
              proven = false unless apply_sgr(match[1], state)
            else
              proven = false
            end
            rest = match.post_match
          elsif (match = rest.match(OSC_ANY))
            proven = false
            rest = match.post_match
          else
            proven = false
            rest = rest[2..].to_s
          end
        else
          char = rest[0]
          rest = rest[1..]
          if SHIFT_CHARACTERS.include?(char)
            proven = false
          else
            proven = false if state[:reverse] && !state[:faint]
            cells << [state[:faint], hint_cell?(state), char]
          end
        end
      end
      [cells, proven]
    end

    def hint_cell?(state)
      state[:faint] || state[:fg] != :default
    end

    def apply_sgr(params, state)
      groups = params.split(";", -1)
      groups = [""] if groups.empty?
      index = 0
      while index < groups.size
        parts = groups[index].split(":", -1)
        first = parts.first.to_s
        if COLOR_INTRODUCERS.include?(first)
          extra = color_arguments(groups, index, parts)
          return false if extra.nil?

          state[:fg] = :explicit if first == "38" && (extra > 0 || parts.size > 1)
          index += extra
        elsif parts.size > 1
          return false unless first == "4"
        else
          apply_parameter(first, state)
        end
        index += 1
      end
      true
    end

    # @return [Integer, nil] how many groups the colour takes after its own,
    #   nil when it is malformed
    def color_arguments(groups, index, parts)
      return 0 if parts.size > 1

      case groups[index + 1]
      when "5" then (groups.size > index + 2) ? 2 : nil
      when "2" then (groups.size > index + 4) ? 4 : nil
      end
    end

    def apply_parameter(part, state)
      return reset(state) if part.empty?
      return unless part.match?(/\A[0-9]+\z/)

      case Integer(part, 10)
      when 0 then reset(state)
      when 2 then state[:faint] = true
      when 22 then state[:faint] = false
      when 7 then state[:reverse] = true
      when 27 then state[:reverse] = false
      when 30..37, 90..97 then state[:fg] = :named
      when 39 then state[:fg] = :default
      end
    end

    def reset(state)
      state[:faint] = false
      state[:reverse] = false
      state[:fg] = :default
    end
  end
end
