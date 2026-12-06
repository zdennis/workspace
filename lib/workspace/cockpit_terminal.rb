require "io/console"

module Workspace
  # The cockpit's terminal adapter over io/console: raw mode, the alternate
  # screen, key decoding, the terminal size and whole-frame drawing. It holds
  # no cockpit state.
  class CockpitTerminal
    DEFAULT_SIZE = [40, 100].freeze
    ESCAPE_WAIT = 0.15

    CSI_KEYS = {
      "A" => :up,
      "B" => :down,
      "C" => :right,
      "D" => :left
    }.freeze

    # @param input [#raw!, #cooked!, #winsize, #read_nonblock] the terminal input, normally $stdin
    # @param output [#write, #flush] the terminal output, normally $stdout
    # @param selector [#call] takes what `IO.select` takes; specs pass a fake
    def initialize(input: $stdin, output: $stdout, selector: IO.method(:select))
      @input = input
      @output = output
      @selector = selector
    end

    # Enters raw mode, the alternate screen and hides the cursor, yields self,
    # and puts all three back on every exit path, exceptions included.
    #
    # @yieldparam term [CockpitTerminal]
    # @return [Object] the block's value
    def open
      saved = saved_mode
      @input.raw!
      begin
        write("\e[?1049h\e[?25l")
        yield self
      ensure
        begin
          write("\e[?25h\e[?1049l")
        ensure
          restore_mode(saved)
        end
      end
    end

    # Reads one key.
    #
    # @param timeout [Numeric, nil] seconds to wait; nil waits for ever
    # @return [Symbol, String, nil] `:up`, `:down`, `:left`, `:right`, `:enter`,
    #   `:escape`, `:backspace`, `:interrupt`, `:unknown` (an escape sequence
    #   that is not a known key, consumed whole), a typed character, or nil
    #   on timeout
    def read_key(timeout: nil)
      return nil unless readable?(timeout)
      byte = read_byte
      return nil if byte == :again
      return :interrupt if byte == :eof
      decode(byte)
    end

    # @return [Array(Integer, Integer)] rows and columns; 40x100 when the size can't be read
    def size
      rows, cols = @input.winsize
      return DEFAULT_SIZE.dup unless rows.to_i > 0 && cols.to_i > 0
      [rows, cols]
    rescue
      DEFAULT_SIZE.dup
    end

    # Draws a whole frame in one write from the top-left corner.
    #
    # @param frame [String] lines joined by newlines
    # @return [void]
    def draw(frame)
      body = frame.split("\n", -1).map { |line| "#{line}\e[K" }.join("\r\n")
      write("\e[H#{body}\e[J")
    end

    # Reads a line on one screen row, staying in raw mode. Typed characters
    # are echoed after the prompt; Backspace deletes, Enter ends, Esc and
    # Ctrl-C cancel.
    #
    # @param prompt [String]
    # @param row [Integer, nil] 1-based row of the prompt line; the last row when nil
    # @return [String, nil] the typed line, or nil when cancelled
    def read_line(prompt, row: nil)
      row ||= size.first
      text = +""
      write("\e[?25h")
      loop do
        write("\e[#{row};1H\e[2K#{prompt}#{text}")
        key = read_key
        case key
        when :enter
          drain_pending
          return text
        when :escape, :interrupt then return nil
        when :backspace then text = text[0...-1]
        when String then text << key unless key.match?(/[[:cntrl:]]/)
        end
      end
    ensure
      write("\e[?25l")
    end

    private

    def write(text)
      @output.write(text)
      @output.flush
    end

    def readable?(timeout)
      !@selector.call([@input], nil, nil, timeout).nil?
    end

    def saved_mode
      @input.console_mode if @input.respond_to?(:console_mode)
    rescue
      nil
    end

    def restore_mode(saved)
      if saved
        @input.console_mode = saved
      else
        @input.cooked!
      end
    end

    # One byte: a String, :again when the input said to wait, :eof at end of input.
    def read_byte
      @input.read_nonblock(1)
    rescue IO::WaitReadable
      :again
    rescue EOFError
      :eof
    end

    # The next byte within +wait+ seconds, waiting again after a spurious
    # wakeup; nil when none comes, :eof at end of input.
    def next_byte(wait)
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
      loop do
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil unless readable?([remaining, 0].max)
        byte = read_byte
        return byte unless byte == :again
      end
    end

    def drain_pending
      loop do
        break unless readable?(0)
        break unless read_byte.is_a?(String)
      end
    end

    def decode(char)
      case char
      when "\e" then decode_escape
      when "\r", "\n" then :enter
      when "\x03" then :interrupt
      when "\x7f", "\b" then :backspace
      else decode_text(char)
      end
    end

    def decode_escape
      introducer = next_byte(ESCAPE_WAIT)
      return :escape unless introducer.is_a?(String)
      return :unknown unless introducer == "[" || introducer == "O"
      CSI_KEYS.fetch(read_sequence.to_s, :unknown)
    end

    def read_sequence
      loop do
        char = next_byte(ESCAPE_WAIT)
        return nil unless char.is_a?(String)
        return char if char.ord.between?(0x40, 0x7e)
      end
    end

    def decode_text(char)
      lead = char.ord
      extra = if lead >= 0xf0 then 3
      elsif lead >= 0xe0 then 2
      elsif lead >= 0xc0 then 1
      else 0
      end
      bytes = char.b
      extra.times do
        more = next_byte(ESCAPE_WAIT)
        break unless more.is_a?(String)
        bytes << more.b
      end
      bytes.force_encoding(Encoding::UTF_8).scrub
    end
  end
end
