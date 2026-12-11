module Workspace
  # Decides what of a review round's output the machinery keeps and what the verdict resolves to: the gate every
  # counted verdict passes through at tally time ({WorkflowReviewTally}). "Actionable" is a structural rule, symmetric
  # with the {WorkflowReviewTally::NOT_BLOCKING} heading: blocking findings live under their own {BLOCKING} heading
  # (a Markdown heading runs to the next heading of its level or above, a plain line to the next heading of any
  # level), parsed the way {.section} reads it back. Within the section the entries are the numbered/bulleted list
  # items; an entry is kept only when one of its lines carries an explicit ask or suggestion marker ({MARKERS}, or a
  # +```suggestion+ fence). Entries without one are dropped, and free text outside the section is never a blocking
  # finding. A `comment` verdict with no kept finding resolves to `approve` — a review with nothing actionable is an
  # approval, not a no-op comment.
  #
  # Pure and stdlib-only, in the style of {ReviewVerdictProof} and {WorkflowReviewRevision}: frozen constants, one
  # decision method, never raises, the answer a plain hash. The verdict's case and the `reject` alias are the
  # tally's ({WorkflowReviewTally.judge}), not this class's.
  class ReviewOutputGate
    # The heading a reviewer lists its blocking findings under, when the verdict is not an approval
    # ({WorkflowPrompt::SCOPE_TEXT} asks for it).
    BLOCKING = "Blocking"

    # The markers that keep a blocking entry: one of its lines carries an explicit ask, suggestion or fix.
    MARKERS = %w[Ask: Suggestion: Fix: Change: Please].freeze

    # A line that opens a fenced suggestion block, which keeps the entry it is in. The fence word ends the line: a
    # line like ` ```suggestions ` opens some other fence, not one.
    SUGGESTION_FENCE = /\A[ \t]*```suggestion[ \t]*\z/

    # @param verdict [String, nil] the counted verdict word, as the tally resolved it
    # @param text [String, nil] the verdict file's text, the bytes the tally counted
    # @return [Hash{Symbol=>Object}] :verdict (the resolved word), :findings (the kept blocking findings, one string
    #   per entry, empty when the verdict resolves to `approve`) and :problem (nil, or a stable word when the output
    #   cannot be judged: `no_text`, `bad_encoding` or `bad_verdict`). On a problem the given verdict comes back
    #   unchanged and :findings is nil, so a caller reading :verdict alone sees no approval the gate never judged;
    #   the tally counts a problem row as nothing.
    def self.call(verdict:, text:)
      unless text.is_a?(String) && text.valid_encoding?
        return {verdict: verdict, findings: nil, problem: text.is_a?(String) ? "bad_encoding" : "no_text"}
      end
      case verdict
      when "approve" then {verdict: "approve", findings: [], problem: nil}
      when "comment" then decided(entries(section(text)))
      else {verdict: verdict, findings: nil, problem: "bad_verdict"}
      end
    end

    # The answer for the findings a `comment` verdict kept.
    def self.decided(findings)
      return {verdict: "approve", findings: [], problem: nil} if findings.empty?
      {verdict: "comment", findings: findings, problem: nil}
    end

    # The lines under a verdict's {BLOCKING} heading, read the way {WorkflowReviewTally.not_blocking} reads its
    # heading; empty when there is none.
    def self.section(text)
      lines = text.each_line.map(&:chomp)
      start = lines.index { |line| blocking_level(line) }
      return [] unless start
      level = blocking_level(lines[start])
      lines[(start + 1)..].take_while { |line| !(found = line.match(/\A[ \t]{0,3}(\#{1,6})[ \t]/)) || found[1].size > level }
    end

    # The kept blocking findings as strings, one per entry: a numbered or bulleted list item and its continuation
    # lines, kept only when a line of the entry carries a marker ({MARKERS}, or a +```suggestion+ fence). Free text
    # inside the section but outside a list item is not an entry.
    def self.entries(lines)
      kept = []
      lines.each do |line|
        if line.match?(/\A\s{0,3}(?:[-*+]|\d{1,9}[.)])[ \t]+/)
          kept << [line]
        elsif !kept.empty? && !line.strip.empty?
          kept.last << line
        end
      end
      bodies = kept.map { |entry| entry.join("\n").strip }.reject(&:empty?)
      bodies.select { |body| actionable?(body) }
    end

    # Whether any line of the entry carries an explicit ask or suggestion marker.
    def self.actionable?(entry)
      entry.each_line.any? do |line|
        MARKERS.any? { |marker| line.include?(marker) } || line.match?(SUGGESTION_FENCE)
      end
    end

    # The heading's level (a plain line counts as 6, so any heading ends it), or nil for a line that is not the heading.
    def self.blocking_level(line)
      heading = line.match(/\A[ \t]{0,3}(\#{1,6})[ \t]+(?:\*\*|__)?#{BLOCKING}\b/io)
      return heading[1].size if heading
      line.match?(/\A[ \t]*(?:\*\*|__)?#{BLOCKING}(?:\*\*|__)?:?(?:\*\*|__)?[ \t]*\z/io) ? 6 : nil
    end
  end
end
