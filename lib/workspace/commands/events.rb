require "json"
require "time"

module Workspace
  module Commands
    # `workspace events`: the lifecycle event log and every agent daemon's
    # hook event file, read as one stream (see {Workspace::EventStream}).
    #
    # It only reads files, so a slow reader never makes a daemon wait.
    class Events
      # `events --json`'s schema version.
      JSON_SCHEMA_VERSION = 1

      # Seconds between reads while following.
      POLL_INTERVAL = 0.25

      # Reads between looks for daemon files that appeared (about 2 seconds).
      DISCOVER_EVERY = 8

      # Line types printed whatever --types says, since they are about the stream itself.
      STREAM_TYPES = %w[gap follow_started].freeze

      # Bytes gathered before one write to the output. An unfiltered document
      # can run to gigabytes; macOS refuses a single write past 2 GiB.
      WRITE_BUFFER = 1_048_576

      # Fields left out of a readable line: the envelope and the stream's own.
      HIDDEN_FIELDS = %w[type at timestamp workspace project data source cursor boot_id seq].freeze

      # @param stream_factory [#call] builds a new {Workspace::EventStream}
      # @param output [IO] where lines are printed
      # @param clock [#now] time source, for follow_started
      # @param sleeper [#call] waits the given seconds between reads
      # @param write_buffer [Integer] bytes gathered before one write of a plain read
      def initialize(stream_factory:, output: $stdout, clock: Time, sleeper: ->(seconds) { sleep(seconds) }, write_buffer: WRITE_BUFFER)
        @stream_factory = stream_factory
        @write_buffer = write_buffer
        @output = output
        @clock = clock
        @sleeper = sleeper
      end

      # @param follow [Boolean] keep reading until stopped
      # @param json [Boolean] JSON instead of readable lines
      # @param types [Array<String>] only these types (empty for all)
      # @param since [String, nil] a cursor a line printed; resume after it
      # @param name [String, nil] only lines of this workspace (exact name; stream lines are always printed)
      # @param limit [Integer, nil] a plain read prints at most this many lines (gap lines not counted)
      #   and ends its document with the cursor of the last one and `more: true` when lines are left
      # @param max_polls [Integer, nil] stop following after this many reads (for tests)
      # @return [void]
      # @raise [Workspace::EventStream::InvalidCursor] when +since+ can't be read
      def call(follow: false, json: false, types: [], since: nil, name: nil, limit: nil, max_polls: nil)
        stream = @stream_factory.call
        gaps = stream.open(cursor: since, at: follow ? :end : :start)
        filter = Filter.new(types: types, name: name)
        follow ? follow_stream(stream, gaps, json, filter, max_polls) : print_once(stream, gaps, json, filter, limit)
      end

      # Which lines a read prints: the types asked for and the one workspace asked for.
      # Stream lines are about the stream itself, so both let them through.
      class Filter
        def initialize(types:, name:)
          @types = types
          @name = name
        end

        # @return [#call, nil] the per-line test for {Workspace::EventStream#read}'s +select:+; nil keeps every line
        def selector
          return nil if @types.empty? && @name.nil?
          method(:keep?)
        end

        def keep?(line)
          STREAM_TYPES.include?(line["type"]) || (type?(line) && workspace?(line))
        end

        private

        def type?(line)
          @types.empty? || @types.include?(line["type"])
        end

        def workspace?(line)
          @name.nil? || line["workspace"] == @name
        end
      end
      private_constant :Filter

      private

      # Writes each read's lines as it comes, so the whole read is never held
      # at once nor written in one call. The JSON document is built in pieces;
      # a failure after the first piece leaves it cut short on the output.
      #
      # With a limit, gap lines are all printed and not counted: stopping among
      # them would leave the rest unprinted for good. A page that stops at the
      # limit ends with its last line's cursor, so the lines read past it come
      # again on the next page; `more` is true only when such a line was read.
      def print_once(stream, gaps, json, filter, limit = nil)
        out = BufferedOutput.new(@output, @write_buffer)
        out << %({"schema_version":#{JSON_SCHEMA_VERSION},"ok":true,"events":[) if json
        first = true
        printed = 0
        page_cursor = nil
        last_cursor = nil
        each_line(stream, gaps, filter) do |line, counted|
          if counted && limit && printed >= limit
            page_cursor = last_cursor
            break
          end
          if json
            out << "," unless first
            out << JSON.generate(line)
          else
            out << format(line) << "\n"
          end
          first = false
          next unless counted
          printed += 1
          last_cursor = line["cursor"]
        end
        out << %(],"cursor":#{JSON.generate(page_cursor || stream.cursor_string)},"more":#{!page_cursor.nil?}}\n) if json
        out.flush
      rescue Errno::EPIPE
        nil
      rescue SystemCallError, IOError => e
        raise Workspace::Error, "could not read the event files (#{e.message})"
      end

      # Yields each line and whether it counts toward a limit (gap lines don't).
      def each_line(stream, gaps, filter)
        gaps.each { |line| yield line, false }
        loop do
          stream.read(discover: false, select: filter.selector) { |line| yield line, true }
          break unless stream.more?
        end
      end

      # Gathers small writes into ones of about +size+ bytes.
      class BufferedOutput
        def initialize(output, size)
          @output = output
          @size = size
          @buffer = +""
        end

        def <<(text)
          @buffer << text
          flush if @buffer.bytesize >= @size
          self
        end

        # @raise [Workspace::Error] when the output refuses the write (other than a closed pipe)
        def flush
          @output.write(@buffer) unless @buffer.empty?
          @buffer = +""
          @output.flush
        rescue Errno::EPIPE
          raise
        rescue SystemCallError, IOError => e
          raise Workspace::Error, "could not write the events (#{e.message})"
        end
      end
      private_constant :BufferedOutput

      def follow_stream(stream, gaps, json, filter, max_polls)
        started = {"type" => "follow_started", "at" => @clock.now.utc.iso8601(3), "source" => "stream", "cursor" => stream.cursor_string}
        emit([started, *gaps], json)
        polls = 0
        loop do
          polls += 1
          printed = false
          stream.read(discover: (polls % DISCOVER_EVERY).zero?, select: filter.selector) do |line|
            @output.puts(json ? JSON.generate(line) : format(line))
            printed = true
          end
          @output.flush if printed
          break if max_polls && polls >= max_polls
          @sleeper.call(POLL_INTERVAL) unless stream.more?
        end
      rescue Errno::EPIPE, Interrupt
        nil
      rescue SystemCallError, IOError => e
        raise Workspace::Error, "could not read the event files (#{e.message})"
      end

      def emit(lines, json)
        return if lines.empty?
        lines.each { |line| @output.puts(json ? JSON.generate(line) : format(line)) }
        @output.flush
      end

      # `at  workspace  type  key=value ...`, with control characters blanked.
      def format(line)
        fields = line["data"].is_a?(Hash) ? line["data"] : line.except(*HIDDEN_FIELDS)
        details = fields.filter_map { |key, value| "#{key}=#{format_value(value)}" unless value.nil? }
        [line["at"], line["workspace"] || "-", line["type"], *details].join("  ").gsub(/[[:cntrl:]]+/, " ")
      end

      def format_value(value)
        return JSON.generate(value) unless value.is_a?(String)
        (value.include?(" ") || value.include?("=")) ? value.inspect : value
      end
    end
  end
end
