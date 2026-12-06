module Workspace
  # What the digest prints: the counts, the `--since` and `--class` filters, the JSON document and the strip
  # line, all over one {DigestStore} state. It does no I/O.
  #
  # Counts cover open situations only: a handled situation is gone and a deferred one is set aside by the
  # person, so neither is waiting on anyone. Counts ignore `--class` and `--since`, so a filtered reader
  # still sees the whole picture. Situations the fold leaves out (a review request whose run has ended) are
  # never in the state, so they are in no count.
  class DigestDocument
    # Version of the JSON document.
    SCHEMA_VERSION = 1

    # The classes, in the order counts and the strip list them.
    CLASSES = %w[stuck need default fyi progress done].freeze

    # What the strip calls each class.
    STRIP_LABELS = {
      "stuck" => "stuck", "need" => "need you", "default" => "to review",
      "fyi" => "fyi", "progress" => "running", "done" => "done"
    }.freeze

    # The strip line when nothing is open.
    ALL_CLEAR = "all clear".freeze

    # Prefix of a cursor; the rest is the store's revision.
    CURSOR_PREFIX = "d1.".freeze

    CURSOR_PATTERN = /\Ad1\.(\d+)\z/
    private_constant :CURSOR_PATTERN

    # @param state [Hash] a {DigestStore} state
    def initialize(state)
      @state = state
    end

    # @return [String] the cursor for the state's revision, `d1.<revision>`
    def cursor
      "#{CURSOR_PREFIX}#{revision}"
    end

    # @return [Hash{String=>Integer}] open situations per class, every class present
    def counts
      tally = CLASSES.to_h { |name| [name, 0] }
      situations.each { |s| tally[s["class"]] += 1 if s["state"] == "open" && tally.key?(s["class"]) }
      tally
    end

    # The strip line: each non-zero count with its label in class order, joined by ` · `, or `all clear`.
    #
    # @return [String] for example `1 stuck · 2 to review · 172 fyi`
    def strip
      parts = counts.select { |_name, n| n > 0 }.map { |name, n| "#{n} #{STRIP_LABELS.fetch(name)}" }
      parts.empty? ? ALL_CLEAR : parts.join(" · ")
    end

    # @param only [String, Array<String>, nil] a class, or classes, to keep in `situations`; counts are not filtered
    # @param since [String, nil] a `d1.<revision>` cursor; keeps what changed after it, handled ones too.
    #   Without it, the situations that are not handled.
    # @return [Hash] `schema_version`, `ok`, `cursor`, `situations` (oldest change first) and `counts`
    # @raise [UsageError] `invalid_cursor` when +since+ is not a `d1.<revision>` cursor
    def to_h(only: nil, since: nil)
      floor = since && parse_cursor(since)
      kept = situations.select { |s| floor ? s["rev"].to_i > floor : s["state"] != "handled" }
      kept = kept.select { |s| Array(only).include?(s["class"]) } if only
      {schema_version: SCHEMA_VERSION, ok: true, cursor: cursor,
       situations: kept.sort_by { |s| [s["rev"].to_i, s["key"].to_s] }, counts: counts}
    end

    # The revision a `d1.<revision>` cursor names.
    #
    # @param text [String] the cursor
    # @return [Integer]
    # @raise [UsageError] `invalid_cursor` when +text+ is not a digest cursor
    def self.parse_cursor(text)
      match = CURSOR_PATTERN.match(text.to_s)
      return match[1].to_i if match
      raise UsageError.new("That cursor can't be read; pass a `d1.<revision>` cursor (for example #{CURSOR_PREFIX}12) " \
        "that a digest line printed, or leave out --since.", code: "invalid_cursor")
    end

    private

    def situations
      @state.fetch("situations", {}).values
    end

    def revision
      @state["revision"].to_i
    end

    def parse_cursor(text)
      self.class.parse_cursor(text)
    end
  end
end
