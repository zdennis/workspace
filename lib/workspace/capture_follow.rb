# frozen_string_literal: true

require "json"
require_relative "capture_text"
require_relative "errors"

module Workspace
  # The polling loop behind `capture --follow --json`: reads one pane by id every
  # interval, diffs the capped screen against the one the client holds, and writes
  # one flushed JSON line per change, then a `follow_ended` line when the pane or
  # session goes away or the process is interrupted. It reads tmux only through
  # `capture_pane_by_id`, `sessions` and `pane_details`, and installs no signal traps.
  class CaptureFollow
    # @return [Float] seconds between polls when none is given
    DEFAULT_INTERVAL = 1.0
    # @return [Float] the shortest interval; a shorter one is raised to it
    MIN_INTERVAL = 0.25

    # @param tmux [Workspace::Tmux] reads the pane and lists sessions and panes
    # @param output [IO] where the JSON lines go
    # @param sleeper [#call] waits the interval between polls
    def initialize(tmux:, output: $stdout, sleeper: ->(seconds) { sleep(seconds) })
      @tmux = tmux
      @output = output
      @sleeper = sleeper
    end

    # Follows one pane until it or its session goes away, or the process is interrupted.
    #
    # @param session_name [String] the tmux session the pane belongs to
    # @param pane [Hash] the pane facts every line carries; +:id+ is the tmux pane id read
    # @param lines [Integer] the line window, as in the one-shot `capture --json`
    # @param interval [Numeric] seconds between polls (raised to {MIN_INTERVAL})
    # @param since [String, nil] a cursor from an earlier capture of this pane
    # @param max_polls [Integer, nil] stops after this many polls (specs only)
    # @return [void]
    # @raise [Workspace::CaptureText::BadCursor] when +since+ cannot be read
    # @raise [Workspace::UsageError] when +since+ names another pane
    def call(session_name:, pane:, lines:, interval: DEFAULT_INTERVAL, since: nil, max_polls: nil)
      state = nil
      since_hash = since_digest(since, pane[:id])
      interval = [interval, MIN_INTERVAL].max
      state = {pane: pane, lines: lines, prev: nil, full: false, seq: 0, cursor: nil, since: since, since_hash: since_hash}
      polls = 0
      loop do
        ending = poll(session_name, state)
        return finish(state, ending) if ending
        polls += 1
        break if max_polls && polls >= max_polls
        @sleeper.call(interval)
      end
    rescue SignalException # Interrupt (INT) included
      finish(state || {pane: pane, cursor: since}, "interrupted")
    rescue Errno::EPIPE
      nil
    end

    private

    def since_digest(since, pane_id)
      return nil unless since
      decoded = CaptureText.decode(since)
      unless decoded[:pane] == pane_id
        raise UsageError, "--since names pane #{decoded[:pane]}, but this capture reads #{pane_id}"
      end
      decoded[:hash]
    end

    def poll(session_name, state)
      raw = @tmux.capture_pane_by_id(state[:pane][:id], lines: state[:lines])
      return gone_reason(session_name, state[:pane][:id]) if raw.nil?
      screen, truncated = CaptureText.cap(CaptureText.lines(raw), max_lines: state[:lines])
      if state[:prev].nil?
        first(state, screen, truncated)
      else
        change(state, screen, truncated)
      end
      nil
    end

    def gone_reason(session_name, pane_id)
      # A failed list-sessions raises in strict mode; that is a failed read, not a gone session.
      begin
        return "session_gone" unless @tmux.sessions(strict: true).include?(session_name)
      rescue Workspace::Error
        return nil
      end
      listed = @tmux.pane_details(session_name, window: nil)
      # A live session always has a pane, so an empty listing is a failed read, not a gone pane.
      return nil if listed.empty?
      "pane_gone" unless listed.any? { |d| d[:id] == pane_id }
    end

    def first(state, screen, truncated)
      if state[:since_hash] && CaptureText.digest(screen) == state[:since_hash]
        state[:cursor] = state[:since]
        remember(state, screen, truncated)
      else
        emit_reset(state, screen, truncated)
      end
    end

    def change(state, screen, truncated)
      result = CaptureText.diff(state[:prev], screen, full: state[:full])
      return unless result
      # An append is sent only when the client's rule (previous screen plus the append,
      # cut to --lines) gives exactly this screen. The byte cap can drop head lines the
      # client would keep, so then the client view would differ from the hashed screen.
      if result[:append] && (state[:prev] + result[:append]).last(state[:lines]) == screen
        emit(state, screen, truncated, text: result[:append], reset: false, truncated_flag: false)
      else
        emit_reset(state, screen, truncated)
      end
    end

    def emit_reset(state, screen, truncated)
      emit(state, screen, truncated, text: screen, reset: true, truncated_flag: truncated)
    end

    def emit(state, screen, truncated, text:, reset:, truncated_flag:)
      state[:seq] += 1
      cursor = CaptureText.cursor(state[:pane][:id], screen)
      write(type: "lines", pane: state[:pane], seq: state[:seq], text: text, reset: reset, truncated: truncated_flag, cursor: cursor)
      state[:cursor] = cursor
      remember(state, screen, truncated)
    end

    def remember(state, screen, truncated)
      state[:prev] = screen
      state[:full] = screen.size >= state[:lines] || truncated
    end

    def finish(state, reason)
      write(type: "follow_ended", pane: state[:pane], reason: reason, cursor: state[:cursor])
    rescue Errno::EPIPE
      nil
    end

    def write(record)
      @output.puts(JSON.generate(record))
      @output.flush
    end
  end
end
