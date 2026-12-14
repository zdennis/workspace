require "json"
require "fileutils"

module Workspace
  # The append-only `runs-summary.jsonl`: one {WorkflowRunSummary} line per run, never rewritten. Appends hold a
  # lock of their own and skip an id already present; only a line ending in a newline counts, so a write cut
  # short is cut off and written again whole (one that lacks only its newline gets it). Each append reaches the disk
  # before {#add} returns, since a run may be deleted on the strength of its line. A failed write raises: the caller decides.
  class WorkflowRunSummaryLog
    FILE_MODE = 0o600
    ID_AT_START = /\A\{"id":"([^"\\]+)"/
    private_constant :FILE_MODE, :ID_AT_START

    # @return [String] the `.jsonl` file
    attr_reader :path

    # @param path [String] the `.jsonl` file; its lock is `<path>.lock`
    def initialize(path:)
      @path = path
      @lock = FileLock.new("#{path}.lock")
    end

    # @param lines [Array<Hash{String=>Object}>] summaries, each with an `id`
    # @return [Array<String>] the ids added, in order
    # @raise [ArgumentError] for an id {#ids} could not read back, which would be written again on every call
    # @raise [SystemCallError] when the file can't be written
    def add(lines)
      bad = lines.find { |line| !JSON.generate(line).match?(ID_AT_START) }
      raise ArgumentError, "a summary line must start with a plain id, got #{bad["id"].inspect}" if bad
      @lock.hold do
        mend_last_line
        present = ids.to_set
        fresh = []
        lines.each do |line|
          id = line["id"]
          next if present.include?(id)
          present << id
          fresh << line
        end
        append(fresh) unless fresh.empty?
        fresh.map { |line| line["id"] }
      end
    end

    # @return [Array<String>] the ids present, read from the start of each finished line without parsing it
    def ids
      each_line.filter_map { |line| line[ID_AT_START, 1] }
    end

    # @param wanted [Array<String>] ids
    # @return [Array<Hash{String=>Object}>] the parsed lines of those ids, in file order; a line that does not parse is skipped
    def entries(wanted)
      wanted = wanted.to_set
      each_line.filter_map do |line|
        next unless wanted.include?(line[ID_AT_START, 1])
        JSON.parse(line)
      rescue JSON::ParserError
        nil
      end
    end

    private

    def each_line
      return [] unless File.exist?(@path)
      File.binread(@path).force_encoding(Encoding::UTF_8).scrub.lines.select { |line| line.end_with?("\n") }
    end

    def mend_last_line
      return unless File.exist?(@path)
      size = File.size(@path)
      return if size.zero?
      File.open(@path, "r+") do |file|
        file.seek(-1, IO::SEEK_END)
        next if file.read(1) == "\n"
        text = File.binread(@path)
        start = text.rindex("\n") ? text.rindex("\n") + 1 : 0
        if whole?(text[start..])
          file.seek(0, IO::SEEK_END)
          file.write("\n")
        else
          file.truncate(start)
        end
        file.fsync
      end
    end

    def whole?(text)
      JSON.parse(text.force_encoding(Encoding::UTF_8)).is_a?(Hash)
    rescue JSON::ParserError, EncodingError
      false
    end

    def append(fresh)
      FileUtils.mkdir_p(File.dirname(@path))
      File.open(@path, File::WRONLY | File::APPEND | File::CREAT, FILE_MODE) do |file|
        file.write(fresh.map { |line| JSON.generate(line) + "\n" }.join)
        file.fsync
      end
    end
  end
end
