# frozen_string_literal: true

require "digest"
require "json"
require_relative "errors"

module Workspace
  # Pure text rules for `capture --json` and `capture --follow --json`: splitting a
  # pane capture into lines, capping it, the cursor that names a screen, and the
  # difference between two screens. It reads no files and runs nothing.
  module CaptureText
    # @return [Integer] most lines one document or message carries
    MAX_LINES = 2000
    # @return [Integer] most bytes of JSON-encoded text one document or message carries
    MAX_BYTES = 256 * 1024

    # Raised when a cursor cannot be read.
    class BadCursor < UsageError; end

    CURSOR_PREFIX = "c1."
    private_constant :CURSOR_PREFIX

    module_function

    # Splits a raw capture into lines: invalid UTF-8 is scrubbed, trailing empty lines dropped.
    #
    # @param raw [String, nil]
    # @return [Array<String>]
    def lines(raw)
      text = raw.to_s.dup.force_encoding(Encoding::UTF_8).scrub
      result = text.split("\n", -1)
      result.pop while !result.empty? && result.last.empty?
      result
    end

    # Keeps the tail of +lines+ within the line cap and the byte cap (JSON-encoded size),
    # dropping whole lines from the head. A single line that alone exceeds the byte cap is
    # cut, keeping its tail, at a character boundary.
    #
    # @param lines [Array<String>]
    # @param max_lines [Integer]
    # @return [Array(Array<String>, Boolean)] the kept lines and whether anything was dropped or cut
    def cap(lines, max_lines: MAX_LINES)
      kept = max_lines.positive? ? lines.last(max_lines) : []
      truncated = kept.size < lines.size
      total = 2
      start = kept.size
      kept.reverse_each do |line|
        add = line.to_json.bytesize + ((start == kept.size) ? 0 : 1)
        break if total + add > MAX_BYTES
        total += add
        start -= 1
      end
      if start == kept.size && !kept.empty?
        return [[cut_tail(kept.last)], true]
      end
      truncated ||= start > 0
      [kept[start..], truncated]
    end

    # @param pane_id [String]
    # @param lines [Array<String>] the lines the client was sent (after {cap})
    # @return [String] an opaque cursor
    def cursor(pane_id, lines)
      "#{CURSOR_PREFIX}#{[JSON.generate({p: pane_id, h: digest(lines)})].pack("m0").tr("+/", "-_").delete("=")}"
    end

    # @param lines [Array<String>]
    # @return [String] 16 hex characters of the SHA-256 of the lines
    def digest(lines)
      Digest::SHA256.hexdigest(JSON.generate(lines))[0, 16]
    end

    # @param cursor [String]
    # @return [Hash] +{pane:, hash:}+
    # @raise [BadCursor] on a bad prefix, bad base64, bad JSON, a pane that is not a tmux
    #   pane id (+%N+) or a hash that is not 16 hex characters
    def decode(cursor)
      text = cursor.to_s
      raise BadCursor, "Invalid cursor: expected a cursor from a capture document" unless text.start_with?(CURSOR_PREFIX)
      data = JSON.parse(unarmor(text.delete_prefix(CURSOR_PREFIX)))
      raise ArgumentError unless data.is_a?(Hash) && data["p"].is_a?(String) && data["h"].is_a?(String)
      raise ArgumentError unless data["p"].match?(/\A%\d+\z/) && data["h"].match?(/\A\h{16}\z/)
      {pane: data["p"], hash: data["h"]}
    rescue ArgumentError, EncodingError, JSON::ParserError
      raise BadCursor, "Invalid cursor: expected a cursor from a capture document"
    end

    # Compares two screens. Lines leave the top of a capture window only when it was
    # full, so an append that drops lines from the top is reported only when +full+ is true.
    #
    # @param old_lines [Array<String>]
    # @param new_lines [Array<String>]
    # @param full [Boolean] whether the old screen was a full window (it held the line
    #   cap, or {cap} truncated it)
    # @return [nil, Hash] nil when equal, +{append: lines}+ when the new screen only added
    #   lines below the old one (scrolling the top only when +full+), else +{reset: new_lines}+
    def diff(old_lines, new_lines, full:)
      return nil if new_lines == old_lines
      if new_lines.size >= old_lines.size
        floor = [old_lines.size, 3].min
        d = 0
        while old_lines.size - d >= floor
          break if d > 0 && !full
          k = old_lines.size - d
          if new_lines.size > k && (k == 0 || (new_lines[0] == old_lines[d] && new_lines[0, k] == old_lines[d..]))
            return {append: new_lines[k..]}
          end
          d += 1
        end
      end
      {reset: new_lines}
    end

    def unarmor(text)
      raise ArgumentError unless text.match?(/\A[A-Za-z0-9_-]*\z/)
      (text.tr("-_", "+/") + "=" * (-text.size % 4)).unpack1("m0")
    end
    private_class_method :unarmor

    def cut_tail(line)
      tail = line.byteslice([line.bytesize - MAX_BYTES, 0].max, MAX_BYTES)
      tail = tail.byteslice(1..) while tail.bytesize.positive? && !tail.valid_encoding?
      lo = 0
      hi = tail.length
      while lo < hi
        mid = (lo + hi + 1) / 2
        if tail[-mid..].to_json.bytesize + 2 <= MAX_BYTES
          lo = mid
        else
          hi = mid - 1
        end
      end
      lo.zero? ? "" : tail[-lo..]
    end
    private_class_method :cut_tail
  end
end
