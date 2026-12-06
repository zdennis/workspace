require "spec_helper"
require "stringio"

RSpec.describe Workspace::CockpitTerminal do
  # An input that serves scripted bytes and records raw and cooked calls.
  fake_input_class = Class.new do
    attr_reader :calls
    attr_accessor :winsize_result

    def initialize(bytes = "")
      @bytes = bytes.b.chars
      @calls = []
      @winsize_result = [24, 80]
    end

    def raw! = @calls << :raw

    def cooked! = @calls << :cooked

    def winsize
      raise @winsize_result if @winsize_result.is_a?(Class)
      @winsize_result
    end

    def again_next! = @bytes.unshift(:again)

    def again_after(count) = @bytes.insert(count, :again)

    def pending? = !@bytes.empty?

    def read_nonblock(_count)
      raise EOFError if @bytes.empty?
      byte = @bytes.shift
      raise IO::EAGAINWaitReadable if byte == :again
      byte
    end
  end

  moded_input_class = Class.new(fake_input_class) do
    attr_reader :mode

    def console_mode
      @calls << :save
      :saved_mode
    end

    def console_mode=(mode)
      @calls << [:restore, mode]
    end
  end

  let(:output) { StringIO.new }
  let(:selector) { ->(ios, *_rest) { ios.first.pending? ? ios : nil } }

  define_method(:terminal_for) do |bytes|
    input = fake_input_class.new(bytes)
    [described_class.new(input: input, output: output, selector: selector), input]
  end

  describe "#open" do
    it "enters raw mode and the alternate screen, and restores them after" do
      term, input = terminal_for("")
      term.open { |t| expect(t).to be(term) }

      expect(input.calls).to eq([:raw, :cooked])
      expect(output.string).to eq("\e[?1049h\e[?25l\e[?25h\e[?1049l")
    end

    it "restores after an exception" do
      term, input = terminal_for("")

      expect { term.open { raise "boom" } }.to raise_error("boom")
      expect(input.calls).to eq([:raw, :cooked])
      expect(output.string).to end_with("\e[?25h\e[?1049l")
    end

    it "restores the saved console mode when the input has one" do
      input = moded_input_class.new
      term = described_class.new(input: input, output: output, selector: selector)
      term.open {}
      expect(input.calls).to eq([:save, :raw, [:restore, :saved_mode]])
    end
  end

  describe "#read_key" do
    {
      "\e[A" => :up,
      "\e[B" => :down,
      "\e[C" => :right,
      "\e[D" => :left,
      "\eOA" => :up,
      "\r" => :enter,
      "\n" => :enter,
      "\e" => :escape,
      "\x03" => :interrupt,
      "\x7f" => :backspace,
      "q" => "q",
      "é" => "é"
    }.each do |bytes, key|
      it "decodes #{bytes.inspect} as #{key.inspect}" do
        term, = terminal_for(bytes)
        expect(term.read_key(timeout: 0.1)).to eq(key)
      end
    end

    it "waits again after a spurious wakeup instead of quitting" do
      term, input = terminal_for("x")
      input.again_next!
      expect(term.read_key(timeout: 0.1)).to be_nil
      expect(term.read_key(timeout: 0.1)).to eq("x")
    end

    it "does not end an escape sequence early on a spurious wakeup" do
      term, input = terminal_for("\e[A")
      input.again_after(1)
      expect(term.read_key(timeout: 0.1)).to eq(:up)
    end

    it "consumes an unknown escape sequence whole" do
      term, = terminal_for("\e[1;5Zq")
      expect(term.read_key(timeout: 0.1)).to eq(:unknown)
      expect(term.read_key(timeout: 0.1)).to eq("q")
    end

    it "returns nil on timeout" do
      term, = terminal_for("")
      expect(term.read_key(timeout: 0.1)).to be_nil
    end

    it "passes the timeout to the selector" do
      seen = nil
      input = fake_input_class.new
      term = described_class.new(input: input, output: output, selector: ->(_i, _w, _e, t) {
        seen = t
        nil
      })
      term.read_key(timeout: 0.25)
      expect(seen).to eq(0.25)
    end

    it "reads end of input as an interrupt" do
      input = fake_input_class.new
      term = described_class.new(input: input, output: output, selector: ->(ios, *) { ios })
      expect(term.read_key(timeout: 0.1)).to eq(:interrupt)
    end
  end

  describe "#size" do
    it "returns rows and columns" do
      term, = terminal_for("")
      expect(term.size).to eq([24, 80])
    end

    it "falls back to 40x100 when winsize reports zero" do
      term, input = terminal_for("")
      input.winsize_result = [0, 0]
      expect(term.size).to eq([40, 100])
    end

    it "falls back to 40x100 when winsize raises" do
      term, input = terminal_for("")
      input.winsize_result = Errno::ENOTTY
      expect(term.size).to eq([40, 100])
    end
  end

  describe "#draw" do
    it "writes the frame in one write with line clears" do
      term, = terminal_for("")
      writes = []
      allow(output).to receive(:write) { |text| writes << text }
      allow(output).to receive(:flush)

      term.draw("one\ntwo")

      expect(writes).to eq(["\e[Hone\e[K\r\ntwo\e[K\e[J"])
      expect(output).to have_received(:flush)
    end
  end

  describe "#read_line" do
    it "echoes typed characters on the prompt row and returns them on Enter" do
      term, = terminal_for("abc\x7fd\r")
      expect(term.read_line("Answer: ", row: 5)).to eq("abd")
      expect(output.string).to include("\e[5;1H\e[2KAnswer: abd")
    end

    it "takes a multibyte character" do
      term, = terminal_for("é\r")
      expect(term.read_line("> ", row: 2)).to eq("é")
    end

    it "returns nil on Ctrl-C" do
      term, = terminal_for("a\x03")
      expect(term.read_line("> ")).to be_nil
    end

    it "shows the cursor while reading and hides it after" do
      term, = terminal_for("\r")
      term.read_line("> ")
      expect(output.string).to start_with("\e[?25h")
      expect(output.string).to end_with("\e[?25l")
    end

    it "discards bytes pasted after Enter" do
      term, input = terminal_for("ab\rcd\nef")
      expect(term.read_line("> ")).to eq("ab")
      expect(input.pending?).to be(false)
    end

    it "returns nil on Esc" do
      term, = terminal_for("ab\e")
      expect(term.read_line("> ")).to be_nil
    end

    it "uses the last row by default" do
      term, = terminal_for("\r")
      term.read_line("> ")
      expect(output.string).to include("\e[24;1H")
    end
  end
end
