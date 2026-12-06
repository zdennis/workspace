require "json"
require "stringio"

module Workspace
  module Commands
    # `workspace cockpit`: a full-pane view over `workspace digest`. It reads the digest document once, then
    # follows the digest's change lines on a thread and redraws as they come, while the key loop moves the
    # selection and quits. With `once:` it prints one frame and reads no keys.
    #
    # The follow thread runs {DigestCommand} in-process. It is stopped through the sleeper it waits on between
    # batches: the sleeper waits on a stop queue and raises `Interrupt` once quit is asked, which the follow
    # loop ends on, so quit works even when the digest prints nothing.
    class Cockpit
      DEFAULT_WIDTH = 100
      DEFAULT_HEIGHT = 40

      # Seconds a key read waits before the loop drains the follow queue and redraws.
      KEY_TIMEOUT = 0.25

      # Seconds quit waits for the follow thread to end before it stops waiting.
      JOIN_TIMEOUT = 5

      # Keys that quit outside an overlay.
      QUIT_KEYS = ["q", :interrupt].freeze

      # Keys that move the selection, and by how much.
      MOVES = {"j" => 1, :down => 1, "k" => -1, :up => -1}.freeze

      # Collects the JSON lines {DigestCommand} prints while following into a queue the key loop drains.
      class LineSink
        # @param queue [Queue] receives `[:line, Hash]` per parsed line
        def initialize(queue)
          @queue = queue
          @partial = +""
        end

        # @param texts [Array<String>]
        # @return [nil]
        def puts(*texts)
          texts.each { |text| write("#{text.to_s.chomp}\n") }
          nil
        end

        # @param text [String]
        # @return [Integer] bytes taken
        def write(text)
          @partial << text.to_s
          while (index = @partial.index("\n"))
            take(@partial.slice!(0..index))
          end
          text.to_s.bytesize
        end

        # @return [self]
        def flush
          self
        end

        private

        def take(line)
          return if line.strip.empty?
          parsed = JSON.parse(line)
          @queue << [:line, parsed] if parsed.is_a?(Hash)
        rescue JSON::ParserError
          nil
        end
      end

      # @param digest_factory [#call] `call(output:, sleeper:)` builds a {DigestCommand} that prints into
      #   +output+ and waits between follow batches through +sleeper+
      # @param view [Workspace::CockpitView] draws a frame
      # @param terminal_factory [#call] builds a {Workspace::CockpitTerminal}
      # @param output [IO] where `once:` prints its frame
      # @param clock [#now] the time ages are counted to
      def initialize(digest_factory:, view:, terminal_factory:, output: $stdout, clock: Time)
        @digest_factory = digest_factory
        @view = view
        @terminal_factory = terminal_factory
        @output = output
        @clock = clock
      end

      # @param once [Boolean] print one frame to the output and return, without a terminal
      # @param width [Integer, nil] frame columns; the terminal's (or 100 with +once+) when nil
      # @param height [Integer, nil] frame lines; the terminal's (or 40 with +once+) when nil
      # @param only [String, Array<String>, nil] digest classes to list
      # @param color [Boolean, nil] bold and inverse; off with +once+ and on in the terminal when nil
      # @param tty [Boolean] whether stdin and stdout are both terminals, as the CLI found
      # @return [void]
      # @raise [Workspace::UsageError] interactive without a terminal
      def call(once: false, width: nil, height: nil, only: nil, color: nil, tty: false)
        if once
          print_once(width, height, only, color)
        else
          raise UsageError, "cockpit needs a terminal on stdin and stdout; use --once to print one frame" unless tty
          @terminal_factory.call.open { |terminal| run(terminal, width, height, only, color.nil? || color) }
        end
      end

      private

      def print_once(width, height, only, color)
        model = CockpitModel.new(read_document(only))
        @output.puts @view.render(model, width: width || DEFAULT_WIDTH, height: height || DEFAULT_HEIGHT,
          color: color == true, now: @clock.now)
      end

      # The key loop. The status line, the overlay and the detail switch live for one call; the actions keys
      # name read and set them through {#act}.
      def run(terminal, width, height, only, color)
        @status = nil
        @overlay = nil
        @detail = true
        model = CockpitModel.new(read_document(only))
        feed = Queue.new
        stop = Queue.new
        thread = start_follow(model.cursor, only, feed, stop)
        drawn = nil
        loop do
          drain(feed, model, only)
          frame = render(model, terminal, width, height, color)
          terminal.draw(frame) unless frame == drawn
          drawn = frame
          break if key(terminal.read_key(timeout: KEY_TIMEOUT), model) == :quit
        end
      ensure
        stop_follow(thread, stop)
      end

      def render(model, terminal, width, height, color)
        rows, cols = terminal.size
        @view.render(model, width: width || cols, height: height || rows, color: color, overlay: @overlay,
          status: @status, now: @clock.now, detail: @detail)
      end

      # What one key does. An overlay takes the keys first: Esc closes it and Ctrl-C quits.
      #
      # @return [Symbol, nil] :quit to end the loop
      def key(key, model)
        return nil if key.nil?
        return overlay_key(key) if @overlay
        return :quit if QUIT_KEYS.include?(key)
        if MOVES.key?(key)
          model.move(MOVES.fetch(key))
        elsif key == :enter
          @detail = !@detail
        elsif CockpitModel::ACTION_KEYS.include?(key)
          act(key, model.selected)
        end
        nil
      end

      def overlay_key(key)
        return :quit if key == :interrupt
        @overlay = nil if key == :escape
        nil
      end

      # Runs the action a key names on the selected situation. No action is wired yet, so every key does
      # nothing.
      #
      # @param key [String] one of {CockpitModel::ACTION_KEYS}
      # @param situation [Hash, nil]
      # @return [void]
      def act(key, situation)
        nil
      end

      def start_follow(cursor, only, feed, stop)
        sleeper = ->(seconds) { raise Interrupt if stop.pop(timeout: seconds) }
        digest = @digest_factory.call(output: LineSink.new(feed), sleeper: sleeper)
        thread = Thread.new do
          digest.call(follow: true, json: true, only: only, since: cursor)
        rescue Interrupt
          nil
        rescue => e
          feed << [:error, "Live feed stopped: #{e.message}"]
        end
        thread.report_on_exception = false
        thread
      end

      # Asks the follow thread to stop and waits a bounded time for it, so a batch that hangs can't hold quit.
      def stop_follow(thread, stop)
        return unless thread
        stop << :stop
        return if thread.join(JOIN_TIMEOUT)
        thread.kill
        thread.join(1)
      end

      def drain(feed, model, only)
        until feed.empty?
          kind, value = feed.pop
          if kind == :error
            @status = value
          else
            model.apply_line(value)
          end
        end
        reload(model, only) if model.reload_needed?
      end

      def reload(model, only)
        model.apply_document(read_document(only))
      rescue Workspace::Error => e
        @status = "Could not read the digest again: #{e.message}"
      end

      def read_document(only)
        buffer = StringIO.new
        @digest_factory.call(output: buffer, sleeper: ->(_seconds) {}).call(json: true, only: only)
        JSON.parse(buffer.string)
      end
    end
  end
end
