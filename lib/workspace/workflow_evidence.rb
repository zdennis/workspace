require "fileutils"

module Workspace
  # Copies what an attempt left in the checkout (its prompt, its check log, each declared `produces`
  # file and the verdicts each of its review rounds read) into the state directory, `<dir>/<run id>/<name>`, with the SHA-256 of the bytes copied. The
  # checkout is the agent's to edit and `git worktree remove` deletes it; the copy outlives both. It runs
  # under the run's lock, so a file past {MAX_BYTES}, or past {BUDGET} for one attempt, is not copied, and a
  # problem is a note on the entry, never an error.
  #
  # The files are the agent's: each must lie under the run's artifacts directory once links in its parent
  # directories are resolved, is opened without following a link, taken only when a regular file, and hashed
  # and copied from that one handle, so the hash covers the bytes copied. An agent under the same account
  # can still change a file before it is copied; the copy makes that visible, it does not prevent it.
  class WorkflowEvidence
    # A file above this many bytes is recorded with its size and no copy.
    MAX_BYTES = WorkflowAttemptRecord::MAX_HASH_BYTES

    # The most bytes copied for one attempt, over all its files.
    BUDGET = 64 * 1024 * 1024

    # A temp file this old, or one whose process is gone, is a failed copy's leftover.
    STALE_TEMP = 3600

    UNSAFE = /[^A-Za-z0-9._-]/

    # The files a reflection writes; pruning keeps them.
    KEPT = %w[reflection.md reflection.prompt.md].freeze

    # A copy's stored name must be a plain file name.
    NAME = /\A[A-Za-z0-9][A-Za-z0-9._-]*\z/

    # A stand-in for the destination file that remembers why a write failed, since the digest
    # reading the source reports any system error as "no such file".
    class Sink
      attr_reader :error

      def initialize(io)
        @io = io
      end

      def <<(chunk)
        @io.write(chunk)
      rescue => e
        @error = e
        raise
      end
    end
    private_constant :Sink

    # @param dir [String] the evidence directory ({Config#workflow_evidence_dir})
    # @param clock [#call] returns the current Time
    # @param opener [#call] opens a copy's temporary file like `File.open` (path, flags, mode, block)
    # @param max_bytes [Integer] the largest file copied
    # @param budget [Integer] the most bytes copied for one attempt
    def initialize(dir:, clock: -> { Time.now }, opener: File.method(:open), max_bytes: MAX_BYTES, budget: BUDGET)
      @dir = dir
      @max_bytes = max_bytes
      @budget = budget
      @clock = clock
      @opener = opener
    end

    # Copies the attempt's prompt file as it was written, before it is delivered. The attempt's `prompt_sha256`
    # hashes the composed text, which may differ from the file's bytes, so the copy's `sha256` and
    # `prompt_sha256` are not always equal.
    #
    # @param run [WorkflowRun, Hash{String=>Object}] a stored run
    # @param step_id [String]
    # @param attempt [Hash{String=>Object}] with `n` and `prompt_file`
    # @return [Array<Hash{String=>Object}>] one entry; never raises
    def prompt(run:, step_id:, attempt:)
      run = WorkflowRun.from_h(run)
      batch(run, attempt, [["prompt", "#{base(step_id, attempt)}.prompt.md", attempt["prompt_file"].to_s]], 0)
    end

    # Copies the check log (when the attempt had a check) and each `produces` file as the attempt ends.
    #
    # @param run [WorkflowRun, Hash{String=>Object}] a stored run; its `artifacts_dir` holds the files
    # @param step [Hash{String=>Object}] the step's definition
    # @param attempt [Hash{String=>Object}] the attempt that is ending; its prompt entry counts against the budget
    # @return [Array<Hash{String=>Object}>] `{name, kind, source, sha256, bytes}` per file, with `problem`
    #   (`missing`, `outside_artifacts`, `copy_failed`) or `too_large` (and `budget` when the attempt's total did it)
    #   when nothing was copied; never raises
    def copy(run:, step:, attempt:)
      run = WorkflowRun.from_h(run)
      steps = File.join(run.artifacts_dir.to_s, "steps")
      base = base(step["id"], attempt)
      wanted = []
      if attempt["check"].is_a?(Hash)
        # The runs a `retry: check` route ended keep their own logs, `check_runs` in order, then the last run's.
        (1..(Array(attempt["check_runs"]).size + 1)).each do |each|
          copy = (each > 1) ? "#{base}.check.#{each}.log" : "#{base}.check.log"
          wanted << ["check_log", copy, File.join(steps, WorkflowCheck.log_name(step["id"], attempt["n"], each))]
        end
      end
      Array(step["produces"]).each_with_index do |file, index|
        wanted << ["output", "#{base}.out.#{index}.#{safe(file)}", File.join(run.artifacts_dir.to_s, file)]
      end
      used = Array(attempt["evidence"]).grep(Hash).sum { |each| (each["kind"] == "prompt") ? each["bytes"].to_i : 0 }
      batch(run, attempt, wanted, used)
    end

    # Copies the verdict files an ended review round read, as the round is recorded: one entry of kind `review` per
    # verdict row whose file was read (it has a `sha256`), named `<step>.<n>.r<round>.review.<reviewer>.md`. Each
    # round has a byte budget of its own, so a large round never takes from the attempt's files or from another round.
    #
    # @param run [WorkflowRun, Hash{String=>Object}] a stored run; its `artifacts_dir` holds the round directories
    # @param step_id [String] the reviewed step
    # @param attempt [Hash{String=>Object}] the reviewed attempt, with `n`
    # @param round [Integer] the round
    # @param reviews [Array<Hash{String=>Object}>] the round's verdict rows ("reviewer", "path" under the run's
    #   directory, "sha256")
    # @param rerun [Integer, nil] the round's reruns of missing reviewers before this part ended; a positive one names
    #   the copies `<step>.<n>.r<round>.rerunN.review.<reviewer>.md`, so a rerun never overwrites an earlier part's copy
    # @return [Array<Hash{String=>Object}>] entries as {#copy} gives them; a copy whose bytes hash differently from
    #   the row's `sha256` (the file was rewritten after the round read it) is kept, with `problem`
    #   `changed_since_read` and the hash the round read as `read_sha256`; never raises
    def review(run:, step_id:, attempt:, round:, reviews:, rerun: nil)
      run = WorkflowRun.from_h(run)
      artifacts = run.artifacts_dir.to_s
      read = []
      wanted = Array(reviews).grep(Hash).filter_map do |row|
        path = row["path"]
        next unless row["sha256"] && path.is_a?(String) && !path.empty? && !path.start_with?("/")
        read << row["sha256"]
        tag = (rerun.is_a?(Integer) && rerun.positive?) ? ".rerun#{rerun}" : ""
        ["review", "#{base(step_id, attempt)}.r#{round.to_i}#{tag}.review.#{safe(row["reviewer"])}.md", File.join(artifacts, path)]
      end
      batch(run, attempt, wanted, 0).each_with_index.map do |entry, index|
        next entry unless entry["sha256"] && entry["sha256"] != read[index]
        # The file was rewritten after the round read it: the copy holds bytes no tally counted.
        entry.merge("problem" => "changed_since_read", "read_sha256" => read[index])
      end
    end

    # The copy's path when the name is a plain file name and the run's evidence directory is a real directory,
    # else nil and why: `invalid_name`, or `no_evidence_directory` (absent, a link, or a run id that is not one).
    # The stored name comes from the run file, so it is never trusted as a path.
    #
    # @param run_id [String]
    # @param name [String] an evidence entry's `name`
    # @return [Array(String, nil), Array(nil, String)]
    def copy_path(run_id, name)
      id = run_id.to_s
      dir = RunLiveness::ID_PATTERN.match?(id) ? File.join(@dir, id) : nil
      return [nil, "no_evidence_directory"] unless dir && File.lstat(dir).directory?
      return [nil, "invalid_name"] unless name.is_a?(String) && NAME.match?(name)
      [File.join(dir, name), nil]
    rescue SystemCallError
      [nil, "no_evidence_directory"]
    end

    # Reads one evidence copy and checks it against the entry's `sha256`. The bytes are read and hashed through
    # one handle, so the bytes returned are the bytes checked. A link or a file that is not a regular file reads
    # as `missing`.
    #
    # @param run_id [String]
    # @param entry [Hash{String=>Object}] an evidence entry (`name`, `sha256`, `problem`, `too_large`)
    # @param max_bytes [Integer] the most bytes read
    # @return [Array(String, nil), Array(nil, String)] the bytes (binary) and nil, or nil and the problem:
    #   `not_copied`, `missing`, `too_large`, `changed`, or a reason of {#copy_path}
    def read(run_id, entry, max_bytes:)
      return [nil, "not_copied"] if !entry.is_a?(Hash) || entry["problem"] || entry["too_large"] || !entry["sha256"].is_a?(String)
      path, problem = copy_path(run_id, entry["name"])
      return [nil, problem] unless path
      bytes = String.new(encoding: Encoding::BINARY)
      content = WorkflowProduced.digest(path, max_bytes: max_bytes, sink: bytes)
      return [nil, "missing"] unless content
      return [nil, "too_large"] if content.too_large
      return [nil, "changed"] unless content.sha256 == entry["sha256"]
      [bytes, nil]
    end

    # Removes a finished run's evidence directory.
    #
    # @param id [String] a run id
    # @return [Boolean] whether nothing is left there; false for an id that is not a run id
    def remove(id)
      return false unless id.is_a?(String) && RunLiveness::ID_PATTERN.match?(id)
      directory = File.join(@dir, id)
      FileUtils.rm_rf(directory)
      !File.exist?(directory) && !File.symlink?(directory)
    rescue SystemCallError
      false
    end

    # Whether the run's evidence directory (a real directory, never a link) holds anything besides the
    # reflection's two files, which are matched by exact name: a step named `reflection` has copies that
    # start the same way.
    #
    # @param id [String] a run id
    # @return [Boolean] false for an id that is not a run id
    def prunable?(id)
      directory = real_directory(id)
      !directory.nil? && Dir.children(directory).any? { |name| !KEPT.include?(name) }
    rescue SystemCallError
      false
    end

    # Removes everything in the run's evidence directory but the reflection's two files, and the directory
    # too once it is empty. {#remove} still deletes it all.
    #
    # @param id [String] a run id
    # @return [void]
    def prune(id)
      directory = real_directory(id)
      return unless directory
      Dir.children(directory).each do |name|
        FileUtils.rm_rf(File.join(directory, name)) unless KEPT.include?(name)
      end
      Dir.rmdir(directory) if Dir.empty?(directory)
    rescue SystemCallError
      nil
    end

    private

    # The run's evidence directory when its id is a run id and the path is a real directory, else nil.
    def real_directory(id)
      return unless id.is_a?(String) && RunLiveness::ID_PATTERN.match?(id)
      directory = File.join(@dir, id)
      directory if File.lstat(directory).directory?
    rescue SystemCallError
      nil
    end

    def base(step_id, attempt)
      "#{safe(step_id)}.#{attempt["n"].to_i}"
    end

    def safe(text)
      text.to_s.gsub(UNSAFE, "_")
    end

    def batch(run, attempt, wanted, used)
      id = run.id.to_s
      return [] unless RunLiveness::ID_PATTERN.match?(id)
      directory = File.join(@dir, id)
      sweep(directory)
      wanted.map do |kind, name, source|
        record = entry(run, directory, kind, name, source, used)
        used += record["bytes"].to_i if record["sha256"]
        record
      end
    rescue
      []
    end

    def entry(run, directory, kind, name, source, used)
      record = {"name" => name, "kind" => kind, "source" => source, "sha256" => nil, "bytes" => nil}
      path, problem = placement(run.artifacts_dir.to_s, source)
      return record.merge("problem" => problem) if problem
      FileUtils.mkdir_p(directory, mode: 0o700)
      store(record, directory, name, path, run.artifacts_dir.to_s, [@max_bytes, @budget - used].min)
    rescue
      record.merge("problem" => "copy_failed")
    end

    # The file's path with its directory's links resolved, or a problem when that directory is not the
    # artifacts directory or inside it.
    #
    # @return [Array(String, String)] the path to open and nil, or nil and the problem
    def placement(artifacts, source)
      root = File.realpath(artifacts)
      parent = File.realpath(File.dirname(source))
      return [nil, "outside_artifacts"] unless inside?(root, parent)
      [File.join(parent, File.basename(source)), nil]
    rescue SystemCallError
      [nil, "missing"]
    end

    def inside?(root, path)
      path == root || path.start_with?(root.end_with?("/") ? root : "#{root}/")
    end

    # Whether the opened handle is the file at the resolved path now, and that path still lies in the
    # artifacts directory: a directory swapped for a link after the first check shows up here.
    def same_file?(root, path, io)
      fresh = File.realpath(path)
      return false unless inside?(root, fresh)
      stat = File.stat(fresh)
      handle = io.stat
      stat.dev == handle.dev && stat.ino == handle.ino
    rescue SystemCallError
      false
    end

    def store(record, directory, name, source, artifacts, limit)
      target = File.join(directory, name)
      temp = File.join(directory, ".tmp.#{Process.pid}.#{name}")
      content = failure = nil
      swapped = false
      root = File.realpath(artifacts)
      check = lambda do |io|
        next true if same_file?(root, source, io)
        swapped = true
        false
      end
      begin
        @opener.call(temp, File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) do |io|
          sink = Sink.new(io)
          content = WorkflowProduced.digest(source, max_bytes: limit, sink: sink, check: check)
          failure = sink.error
        end
        if failure
          record["problem"] = "copy_failed"
        elsif swapped
          record["problem"] = "outside_artifacts"
        elsif content.nil?
          record["problem"] = "missing"
        elsif content.too_large
          record["bytes"] = content.bytes
          record["too_large"] = true
          record["budget"] = true if content.bytes <= @max_bytes
        else
          File.rename(temp, target)
          record["sha256"] = content.sha256
          record["bytes"] = content.bytes
        end
      ensure
        FileUtils.rm_f(temp)
      end
      record
    end

    # Temp files of copies that died: a process that is gone, or an hour old. A live process may own the rest.
    def sweep(directory)
      Dir.glob(File.join(directory, ".tmp.*")).each do |path|
        pid = File.basename(path)[/\A\.tmp\.(\d+)\./, 1]&.to_i
        stale = (@clock.call - File.lstat(path).mtime) > STALE_TEMP
        FileUtils.rm_f(path) if stale || (pid && !alive?(pid))
      end
    rescue SystemCallError
      nil
    end

    def alive?(pid)
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH
      false
    rescue SystemCallError
      true
    end
  end
end
