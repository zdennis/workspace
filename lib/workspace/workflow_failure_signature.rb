# frozen_string_literal: true

require "digest"
require "json"

module Workspace
  # Tells whether two failed attempts of a workflow step failed the same way: a digest of what the failure says and of
  # its whole log, with what changes from run to run (times, durations, ids, seeds, attempt and check-run numbers in the run's own file
  # names) masked. Counts and line numbers stay, so "2 failures" and "1 failure" differ.
  #
  # A log over {MAX_BYTES} gives no signature: comparing a part of it would call two logs alike that differ in the rest.
  # Every pattern is linear in the log's size, since the log is read under the run's lock.
  class WorkflowFailureSignature
    # The most bytes of log that are compared.
    MAX_BYTES = 4 * 1024 * 1024

    # What stands in for masked text: private-use characters, so a mask is neither a letter nor a digit and a log of
    # nothing but masks and punctuation reads as blank.
    FILE, ID, TIME, DURATION, SEED = ("\u{E000}".."\u{E004}").to_a
    private_constant :FILE, :ID, :TIME, :DURATION, :SEED

    ANSI = /\e\[[0-?]*[ -\/]*[@-~]|\e\][^\a\e\n]*(?:\a|\e\\)|\e[ -\/]*[0-~]/
    private_constant :ANSI

    # The ends of an id: no letter or digit beside it (an underscore may be, as in `tmp_<uuid>`).
    BEFORE_ID = /(?<![0-9A-Za-z])/
    AFTER_ID = /(?![0-9A-Za-z])/
    COMMIT = /#{BEFORE_ID}\h{7,64}#{AFTER_ID}/
    private_constant :BEFORE_ID, :AFTER_ID, :COMMIT

    FRACTION = /(?:\.\d++|,\d{3}(?![\d,]))?/
    SPAN = /\d++(?:,\d{3}){0,3}(?:\.\d++)?[ ]?
      (?:milliseconds?|microseconds?|nanoseconds?|seconds?|minutes?|hours?|days?|msecs?|secs?|mins?|hrs?|ms|[uµμ]s|ns|s|m|h)(?![[:alpha:]_])/x
    private_constant :FRACTION, :SPAN

    # A number that only looks like a hex id: the fraction of `1.2345678e-05` or `1.2345678E7`, or digits with one letter (`1048576B`).
    NUMBER = /\d++(?:e[+-]?\d{1,3}(?![0-9a-z])|[a-f](?![0-9a-z]))/i
    private_constant :NUMBER

    # Applied in this order. The repeat in the duration mask is bounded, or a long row of durations would be read again
    # from each of its places.
    MASKS = [
      [/(?<=[\w-])\.\d++\.require-([\w-]++)\.[0-9A-Za-z]++\.log(?!\w)/, ".#{FILE}.require-\\1.log"],
      [/(?<=[\w-])\.\d++\.check\.\d++\.log(?!\w)/, ".#{FILE}.check.log"],
      [/(?<=[\w-])\.\d++\.(check\.log|prompt\.md)(?!\w)/, ".#{FILE}.\\1"],
      [/#{BEFORE_ID}(?:wr_\d[0-9a-z]*+|\h{8}-\h{4}-\h{4}-\h{4}-\h{12}|0x\h++|(?!#{NUMBER})(?=[A-Fa-f]*+\d)(?=\d*+[A-Fa-f])\h{7,64})#{AFTER_ID}/, ID],
      [/(?<!\d)\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2}#{FRACTION}(?:Z| ?[+-]\d{2}:?\d{2})?)?)?(?!\d)/, TIME],
      [/(?<![\w:])\d{2}:\d{2}:\d{2}#{FRACTION}(?!\w|:\d)/, TIME],
      [/(?<![\w,])(?<!\d\.)#{SPAN}(?: ?#{SPAN}){0,6}(?!\w)/, DURATION],
      [/(?<![A-Za-z])(seed["']?[ \t]{0,3}[:=]?[ \t]{0,3})\d++(?!:| ?[[:alpha:]])/i, "\\1#{SEED}"]
    ].freeze
    private_constant :MASKS

    # @param failure [Hash{String=>Object}] the failure as `WorkflowProgress#fail_step` is given it: "code" (its own,
    #   never the run's `failed_check`) and, when it has them, "require", "program", "exit_code", "detail", "log",
    #   "base", "before", "after", "paths" and "error"
    # @param summary [String, nil] the agent's one line about the attempt; counts only when the log is blank
    # @return [Hash{String=>Object}, nil] "digest" (SHA-256 hex), "log" (its path, when the failure has one) and
    #   "blank" (true, only when the log gave nothing to compare: it is empty, holds only masked text, or is missing,
    #   unreadable, a link or not a regular file); nil when the log is too large to compare
    def of(failure, summary:)
      raw = read(failure["log"])
      return nil if raw.bytesize > MAX_BYTES
      log = normalize(raw)
      blank = !log.match?(/[[:alnum:]]/)
      parts = {
        "code" => normalize(failure["code"]), "require" => normalize(failure["require"]), "program" => normalize(failure["program"]),
        "exit_code" => normalize(failure["exit_code"]), "detail" => normalize(detail(failure))
      }
      parts.merge!(blank ? without_log(failure, summary) : {"log" => Digest::SHA256.hexdigest(log)})
      {"digest" => Digest::SHA256.hexdigest(JSON.generate(parts)), "log" => failure["log"], "blank" => blank || nil}.compact
    end

    private

    def without_log(failure, summary)
      {"summary" => normalize(summary), "paths" => Array(failure["paths"]).map { |path| normalize(path) }, "error" => normalize(failure["error"])}
    end

    # One byte over the cap is read, which is how a log too large is told. A log that can't be read is an empty one.
    def read(path)
      return "" unless path.is_a?(String)
      WorkflowLogTail.open_regular(path) { |file| file.read(MAX_BYTES + 1) } || ""
    end

    # The failure's detail with its own log's path and its commits replaced by value: the path holds a random token, and
    # a shortened commit of only digits or only letters is not an id the masks can see.
    def detail(failure)
      return nil if failure["detail"].nil?
      text = utf8(failure["detail"])
      log = utf8(failure["log"])
      text = text.gsub(log) { FILE } unless log.empty?
      commits = failure.values_at("base", "before", "after").compact.map { |sha| utf8(sha) }
      return text if commits.empty?
      text.gsub(COMMIT) { |word| (commits.any? { |sha| sha.start_with?(word) }) ? ID : word }
    end

    def normalize(value)
      return nil if value.nil?
      text = last_drawn(utf8(value).gsub(ANSI, ""))
      MASKS.each { |pattern, mask| text = text.gsub(pattern, mask) }
      text.split("\n").map(&:rstrip).reject(&:empty?).join("\n")
    end

    # What a terminal would show of lines a program redrew with carriage returns: the last piece, then what it was too
    # short to cover of the pieces before it, so a failure printed ahead of a short redraw still counts. (An erase code
    # is not followed: the text it would clear stays, which can only tell two logs apart.) `split` drops the empty pieces
    # at a line's end, so a CRLF line keeps its text.
    def last_drawn(text)
      return text unless text.include?("\r")
      text.split("\n").map { |line| line.include?("\r") ? overdrawn(line.split("\r")) : line }.join("\n")
    end

    # Goes from the last piece back, so each piece is read once however many there are.
    def overdrawn(pieces)
      shown = +""
      width = 0
      pieces.reverse_each do |piece|
        next if piece.length <= width
        shown << piece[width..]
        width = piece.length
      end
      shown
    end

    def utf8(value)
      String.new(value.to_s, encoding: Encoding::UTF_8).scrub
    end
  end
end
