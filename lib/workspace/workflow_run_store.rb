require "digest"
require "json"
require "fileutils"
require "securerandom"
require "time"

module Workspace
  # The files of workflow runs, in workspace's state directory (not the
  # worktree, which `git worktree remove` deletes): `<id>.json` holds a run's
  # current state and `<id>.events.jsonl` its history, one line per
  # transition. A run that is still going lives in the runs directory, which
  # is what keeps its locks alive (see {RunLiveness}); a finished run is moved
  # to the archive, so listing the runs still going reads only those.
  #
  # Every change to a run happens in {#change}, under an exclusive lock on the
  # run's own lock file, and the state file is replaced whole, so a reader
  # needs no lock and never sees a torn write.
  class WorkflowRunStore
    # Run states after which nothing more happens to a run.
    TERMINAL_STATES = RunLiveness::TERMINAL_STATES

    # @param dir [String] the directory of runs still going ({Config#workflow_runs_dir})
    # @param archive_dir [String] the directory of finished runs
    # @param clock [#call] returns the current Time
    # @param id_generator [#call] returns a candidate run id
    # @param after_archive [#call, nil] given the stored run once it is moved to the archive and its lock is released; a store without it deletes nothing
    # @param globber [#call] lists the paths matching a glob pattern, as +Dir.glob+ does
    # @param event_errors_path [String, nil] the log a failed {#record_event} writes a line to; nil keeps no log
    def initialize(dir:, archive_dir:, clock: -> { Time.now }, id_generator: nil, after_archive: nil, globber: Dir.method(:glob), event_errors_path: nil)
      @event_errors_path = event_errors_path
      @globber = globber
      @after_archive = after_archive
      @dir = dir
      @archive_dir = archive_dir
      @clock = clock
      @id_generator = id_generator || -> { "wr_#{@clock.call.utc.strftime("%y%m%d%H%M%S")}#{SecureRandom.alphanumeric(4).downcase}" }
    end

    # Writes a new run's file. The run gets its "id" here.
    #
    # The store-wide create lock (`.create.lock` beside the runs directory) is held
    # from +check+ to the write, so two creations can't both pass a check on
    # the runs going. Nothing under it takes a run's own lock ({#change}), and
    # {#change} never takes this one, so the two can't deadlock.
    #
    # @param run [Hash{String=>Object}] the run, without an id
    # @param check [#call, nil] (positional, so a run hash is never read as keywords) called under the lock before anything is written; it raises to refuse
    # @yieldparam run [Hash{String=>Object}] the run with its id, to fill in what depends on the id
    # @return [Hash{String=>Object}] the run as stored
    # @raise [Workspace::Error] if the store can't be written
    def create(run, check = nil)
      FileUtils.mkdir_p(@dir, mode: 0o700)
      FileLock.new(File.join(File.dirname(@dir), ".create.lock")).hold do
        check&.call
        run = {"id" => unused_id}.merge(run)
        yield run if block_given?
        write(run)
        run
      end
    rescue SystemCallError, JSON::GeneratorError, EncodingError => e
      raise store_error(e)
    end

    # What names this store among others on the same machine (another `HOME` or `XDG_STATE_HOME`, a scheduler's
    # environment): the first 16 hex digits of the SHA-256 of its runs directory's real path (links resolved, so a
    # state directory reached through a symlink stamps as the one it points at; a part not made yet is kept as
    # written below the deepest part that is there). A review window is stamped with it, so a sweep over another
    # store never takes that window for an orphan.
    #
    # @return [String]
    def stamp
      Digest::SHA256.hexdigest(real_path(File.expand_path(@dir)))[0, 16]
    end

    # Every stamp a review window of this store may carry: {#stamp}, and the one stamped before it resolved links
    # (the SHA-256 of the runs directory's absolute path as written), so a window opened before is still this store's.
    #
    # @return [Array<String>]
    def stamps
      [stamp, Digest::SHA256.hexdigest(File.expand_path(@dir))[0, 16]].uniq
    end

    # @param id [String] a run id
    # @return [WorkflowRun] the run, going or finished
    # @raise [Workspace::Error] code `unknown_run` when no run has that id
    def run(id)
      WorkflowRun.from_h(read(path_for(@dir, id)) || read(path_for(@archive_dir, id)) || raise_unknown(id))
    end

    # @return [Array<WorkflowRun>] every run that has not finished, oldest first
    def going
      runs_in(@dir).reject { |run| TERMINAL_STATES.include?(run.state) }.sort_by { |run| run.to_h["created_at"].to_s }
    end

    # Every run in the runs directory, finished or not: a run whose terminal state is
    # written but that is not yet archived is here, and in neither {#going} nor {#finished}.
    #
    # @return [Array<WorkflowRun>] oldest first
    def unarchived
      runs_in(@dir).sort_by { |run| run.to_h["created_at"].to_s }
    end

    # The finished runs whose state file changed at or after +time+, read without parsing the
    # rest of the archive. A run's state file is written when it ends and the move to the
    # archive keeps its mtime, so every run that ended at or after +time+ is among them.
    #
    # @param time [Time]
    # @return [Array<WorkflowRun>] in no set order
    def finished_since(time)
      @globber.call(File.join(@archive_dir, "*.json")).select { |path| modified_since?(path, time) }
        .filter_map { |path| read(path) }.map { |run| WorkflowRun.from_h(run) }
    end

    # @return [Array<WorkflowRun>] finished runs, newest first
    def finished
      runs_in(@archive_dir).sort_by { |run| run.to_h["ended_at"].to_s }.reverse
    end

    # Run files among the runs still going that can't be read as a run: not
    # JSON, not readable, naming another id than the file's, or without the
    # steps every verb goes by. The lock store counts such a run as alive
    # (see {RunLiveness}), so what it held stays held.
    #
    # @param archived [Boolean] also check the finished runs' files
    # @return [Array<String>] their paths, sorted
    def unreadable(archived: false)
      # A run that finished between the listing and the read is gone, not unreadable.
      dirs = archived ? [@dir, @archive_dir] : [@dir]
      dirs.flat_map { |dir| @globber.call(File.join(dir, "*.json")) }.reject { |path| read(path) }.select { |path| File.exist?(path) }.sort
    end

    # @param path [String] a checkout path
    # @return [WorkflowRun, nil] the run going whose worktree is that checkout (compared by realpath); nil when none, or when a path cannot be resolved
    def on_checkout(path)
      target = File.realpath(path)
      going.find do |run|
        worktree = run.to_h["worktree"]
        worktree.is_a?(String) && File.realpath(worktree) == target
      rescue SystemCallError
        false
      end
    rescue SystemCallError
      nil
    end

    # @param id [String] a run id
    # @return [Boolean] whether the run exists and has not finished; false for a run that can't be read
    def going?(id)
      !TERMINAL_STATES.include?(run(id).state)
    rescue Workspace::Error
      false
    end

    # A run parked by `workflow run` has no binding yet, so its park names the pane it waits for.
    #
    # @param pane [String] a pane id
    # @param except [String, nil] the run asking, which a park of its own can't hold
    # @param now [Time] the time a park's expiry is compared with
    # @return [WorkflowRun, nil] the first run going, oldest first, whose resume is parked and waiting for +pane+
    def parked_on(pane, except:, now:)
      going.find do |run|
        run.id != except && WorkflowTransitions.parked(run.to_h, now) == :waiting && (run.parked["pane"] || run.pane) == pane
      end
    end

    # A run whose `on_fail` retry waits, or that a token budget or timeout holds before an attempt: the wait unbinds the pane,
    # but the retry types into it. The wait holds the pane only while it is still the pane the wait began in.
    #
    # @param pane [String] a pane id
    # @param except [String, nil] the run asking
    # @param same_pane [#call] given the pane and the identity the wait recorded, true while that pane is still the one
    # @return [WorkflowRun, nil] the first run going, oldest first, whose unblocked wait holds +pane+
    def backoff_on(pane, except:, same_pane:)
      going.find do |run|
        waiting = run.backoff_for(run.current) || run.budget_hold_for(run.current) || run.timeout_hold_for(run.current)
        run.id != except && run.state == "waiting" && waiting.is_a?(Hash) && !waiting["blocked"] &&
          (waiting["pane"] || run.pane) == pane && same_pane.call(pane, waiting["identity"])
      end
    end

    # Changes one run: yields it under the run's lock, then stores the run the
    # block returns. A block that returns nil changes nothing: the run as read
    # is stored again. A run the block finished is moved to the archive.
    #
    # @param id [String] a run id
    # @param nonblocking [Boolean] return nil at once when another process is changing the run
    # @param after_write [#call, nil] given the run as stored, called once it is written and before a finished run
    #   is archived (so the lines it writes move with the run), while the lock is still held; skipped when the block
    #   or the write raises. It must not raise.
    # @yieldparam run [WorkflowRun] the stored run
    # @yieldreturn [WorkflowRun, nil] the run to store; nil stores the run as read
    # @return [WorkflowRun, nil] the run stored; nil when `nonblocking` and the run is busy
    # @raise [Workspace::Error] code `unknown_run`, or `run_not_active` for a finished run
    def change(id, nonblocking: false, after_write: nil)
      raise_unknown(id) unless valid_id?(id)
      lock_path = File.join(@dir, "#{id}.lock")
      archived = nil
      begin
        FileLock.new(lock_path).hold(nonblocking: nonblocking) do
          hash = read(path_for(@dir, id))
          unless hash
            ended = read(path_for(@archive_dir, id))
            # An unreadable run file keeps its lock file; anything else leaves none behind.
            FileUtils.rm_f(lock_path) unless File.exist?(path_for(@dir, id))
            raise ended ? not_active(ended) : raise_unknown(id)
          end
          if TERMINAL_STATES.include?(hash["state"])
            # A finished run still here: the move to the archive failed, so it is tried again.
            begin
              archive(hash, lock_path)
              archived = WorkflowRun.from_h(hash)
            rescue SystemCallError
              nil
            end
            raise not_active(hash)
          end
          read_value = WorkflowRun.from_h(hash)
          stored = yield(read_value) || read_value
          write(stored.to_h)
          after_write&.call(stored)
          if TERMINAL_STATES.include?(stored.state)
            archive(stored.to_h, lock_path)
            archived = stored
          end
          stored
        end
      ensure
        notify_archived(archived)
      end
    rescue SystemCallError, JSON::GeneratorError, EncodingError => e
      raise store_error(e)
    end

    # Changes only a run's `owed` entries, under the run's own lock, in whichever file holds the run: the runs
    # directory while it goes, the archive once it has ended. No other key is touched, and no history line,
    # archive move or keeper call follows, so settling a follow-up changes nothing a reader of the run sees.
    #
    # @param id [String] a run id
    # @param nonblocking [Boolean] return nil at once, yielding nothing, when another process holds the run's lock
    # @yieldparam owed [Array<Hash>] the entries stored now (empty for a file with none)
    # @yieldparam run [WorkflowRun] the run as stored now, read under the lock
    # @yieldreturn [Array<Hash>, nil] the entries to store; empty removes the `owed` key; nil changes nothing
    # @return [WorkflowRun, nil] the run as stored; nil when `nonblocking` and the run is busy
    # @raise [Workspace::Error] code `unknown_run`, or the store error when the file can't be written
    def change_owed(id, nonblocking: false)
      raise_unknown(id) unless valid_id?(id)
      lock_path = File.join(@dir, "#{id}.lock")
      FileLock.new(lock_path).hold(nonblocking: nonblocking) do
        path = path_for(@dir, id)
        hash = read(path)
        unless hash
          path = path_for(@archive_dir, id)
          hash = read(path)
          # The lock file made for an archived run is not left behind.
          FileUtils.rm_f(lock_path) unless File.exist?(path_for(@dir, id))
          raise_unknown(id) unless hash
        end
        current = WorkflowRun.from_h(hash)
        owed = yield(current.owed, current)
        next current if owed.nil?
        stored = hash.except("owed")
        stored["owed"] = owed unless owed.empty?
        AtomicFile.write(path, JSON.pretty_generate(stored), encoding: Encoding::UTF_8)
        FileUtils.rm_f(lock_path) unless File.exist?(path_for(@dir, id))
        WorkflowRun.from_h(stored)
      end
    rescue SystemCallError, JSON::GeneratorError, EncodingError => e
      raise store_error(e)
    end

    # Appends one line to a run's history. Never raises: the history is a
    # record, and a run must not stop because it can't be written. A line that
    # can't be written is logged to the event errors log (see {#event_errors}).
    #
    # @param id [String] a run id
    # @param type [String] what happened, e.g. "step_dispatched"
    # @param data [Hash{String=>Object}] details of it
    # @return [void]
    def record_event(id, type, data = {})
      line = JSON.generate({"ts" => @clock.call.utc.iso8601(3), "type" => type}.merge(data)) + "\n"
      File.open(events_path(id), File::WRONLY | File::APPEND | File::CREAT, 0o600) { |file| file.syswrite(line) }
    rescue SystemCallError, JSON::GeneratorError, EncodingError => e
      log_event_error(id, type, e)
    end

    # A run's lost history lines, from the event errors log.
    #
    # @param id [String] a run id
    # @return [Array<Hash{String=>Object}>] the entries (`ts`, `run_id`, `type`, `errno`, `message`), oldest first; empty when there is no log; a line that is not JSON is skipped
    def event_errors(id)
      return [] unless @event_errors_path && File.file?(@event_errors_path)
      File.foreach(@event_errors_path).filter_map do |line|
        entry = JSON.parse(line)
        entry if entry.is_a?(Hash) && entry["run_id"] == id
      rescue JSON::ParserError, EncodingError
        nil
      end
    rescue SystemCallError
      []
    end

    # Whether the run's state file is in the archive. A change that finishes a run writes
    # the terminal state, then its history lines, then moves the files, so a reader that
    # follows a history counts it complete only from here on, never from the state alone.
    #
    # @param id [String] a run id
    # @return [Boolean]
    def archived?(id)
      path = path_for(@archive_dir, id)
      !path.nil? && File.exist?(path)
    end

    # The archived run ids, newest first by the state file's time, then by id. Only file times are read:
    # no file is opened. A file that vanishes meanwhile, or is not a regular file, is skipped. So is an id that
    # also has a file in the runs directory: that run is still going, or is not fully archived yet.
    #
    # @return [Array<String>]
    def archived_ids_by_age
      rows = @globber.call(File.join(@archive_dir, "*.json")).filter_map do |path|
        id = File.basename(path, ".json")
        stat = File.lstat(path)
        [stat.mtime, id] if valid_id?(id) && stat.file? && !File.exist?(path_for(@dir, id))
      rescue SystemCallError
        nil
      end
      rows.sort.reverse.map(&:last)
    end

    # Makes the empty file that says an archived run's evidence was pruned, only while the run's archive file
    # is there. A marker already there keeps its first time.
    #
    # @param id [String] a run id
    # @return [Boolean] whether the marker is there
    def mark_evidence_pruned(id)
      return false unless archived?(id)
      begin
        File.open(pruned_marker(id), File::WRONLY | File::CREAT | File::EXCL | File::NOFOLLOW, 0o600) {}
      rescue Errno::EEXIST
        nil
      end
      File.lstat(pruned_marker(id)).file?
    rescue SystemCallError
      false
    end

    # @param id [String] a run id
    # @return [String, nil] when the evidence was pruned (the marker's file time, ISO 8601), or nil
    def evidence_pruned_at(id)
      return nil unless valid_id?(id)
      stat = File.lstat(pruned_marker(id))
      stat.file? ? stat.mtime.utc.iso8601 : nil
    rescue SystemCallError
      nil
    end

    # Removes an archived run: its events file, its marker, then its state file last, so a crash leaves a run
    # the next pass still finds. A run whose file still holds an owed entry younger than
    # {WorkflowOwed::OWED_MAX_AGE} is kept, since a settler still has something to do for it.
    #
    # @param id [String] a run id
    # @return [void]
    # @raise [Workspace::Error] when a file can't be removed
    def delete_archived(id)
      return unless valid_id?(id)
      archived = read(path_for(@archive_dir, id))
      return if archived && WorkflowOwed.fresh?(archived, @clock.call)
      [File.join(@archive_dir, "#{id}.events.jsonl"), pruned_marker(id), File.join(@archive_dir, "#{id}.json")].each do |path|
        File.delete(path)
      rescue Errno::ENOENT
        nil
      end
    rescue SystemCallError => e
      raise store_error(e)
    end

    # @param id [String] a run id
    # @return [String] the run's history file, wherever the run is now
    def events_path(id)
      dir = File.exist?(File.join(@archive_dir, "#{id}.json")) ? @archive_dir : @dir
      File.join(dir, "#{id}.events.jsonl")
    end

    EVENTS_LIMIT = 1000

    # Reads a run's history, oldest first, for a reader that follows it.
    #
    # @param id [String] a run id, going or finished
    # @param since [Integer] only lines after this line number (0 reads from the start)
    # @param limit [Integer] the most events to answer
    # @return [Hash{String=>Object}] `events` (each `{"n" => line number from 1, "ts", "type", ...}`),
    #   `truncated` (more events follow the last one), `next_since` (the line number to pass as `since`
    #   to continue: the last event's when truncated, else the last line read) and `warnings`
    #   (a complete line that is not a JSON object is skipped and named here; a last line with no
    #   newline yet is being written, so it is left for the next call) and `last_n` (the number of the
    #   last complete line the read reached: the history's line count unless `truncated`; `nil` when
    #   there is no history file, 0 when it is empty)
    # @raise [Workspace::Error] code `unknown_run` when no run has that id
    def events(id, since: 0, limit: EVENTS_LIMIT)
      run(id)
      result = {"events" => [], "truncated" => false, "next_since" => since, "warnings" => [], "last_n" => nil}
      File.open(events_path(id), "r") do |file|
        result["last_n"] = 0
        file.each_line.with_index(1) do |line, n|
          break unless line.end_with?("\n")
          result["last_n"] = n
          next if n <= since
          event = parse_event(line)
          if event.nil?
            result["warnings"] << "Line #{n} of the history is not a JSON object; skipped."
          elsif result["events"].size >= limit
            result["truncated"] = true
            break
          else
            result["events"] << {"n" => n}.merge(event.except("n"))
          end
          result["next_since"] = n
        end
      end
      result
    rescue Errno::ENOENT
      result
    rescue SystemCallError => e
      raise store_error(e)
    end

    # Counts a run's history lines of one type that the block accepts, reading the whole history
    # without the run's lock (the history is append-only); a line that is not JSON is skipped.
    #
    # @param id [String] a run id, going or finished
    # @param type [String] the event type
    # @yieldparam event [Hash{String=>Object}] one line of that type
    # @return [Integer] 0 when the run has no history
    # @raise [Workspace::Error] when the history can't be read
    def count_events(id, type)
      marker = JSON.generate("type" => type)[1..-2]
      File.foreach(events_path(id)).count do |line|
        next false unless line.end_with?("\n") && line.include?(marker)
        event = parse_event(line)
        !event.nil? && event["type"] == type && (!block_given? || yield(event))
      end
    rescue Errno::ENOENT
      0
    rescue SystemCallError => e
      raise store_error(e)
    end

    private

    # Writes one line to the event errors log for an event that was not written.
    # Never raises: the log is a last resort. The message is cut to 500
    # characters so one append stays whole beside concurrent writers.
    def log_event_error(id, type, error)
      return unless @event_errors_path
      errno = error.is_a?(SystemCallError) ? error.class.name.sub("Errno::", "") : error.class.name
      line = JSON.generate({"ts" => @clock.call.utc.iso8601(3), "run_id" => id, "type" => type, "errno" => errno, "message" => error.message[0, 500]}) + "\n"
      FileUtils.mkdir_p(File.dirname(@event_errors_path))
      File.open(@event_errors_path, File::WRONLY | File::APPEND | File::CREAT, 0o600) { |file| file.syswrite(line) }
      nil
    rescue SystemCallError, JSON::GeneratorError, EncodingError
      nil
    end

    # +path+ with its links resolved up to the deepest part that is there; the rest kept as written.
    def real_path(path)
      File.realpath(path)
    rescue SystemCallError
      parent = File.dirname(path)
      (parent == path) ? path : File.join(real_path(parent), File.basename(path))
    end

    def parse_event(line)
      event = JSON.parse(line)
      event.is_a?(Hash) ? event : nil
    rescue JSON::ParserError, EncodingError
      nil
    end

    def pruned_marker(id)
      File.join(@archive_dir, "#{id}.evidence-pruned")
    end

    def valid_id?(id)
      id.is_a?(String) && RunLiveness::ID_PATTERN.match?(id)
    end

    def raise_unknown(id)
      path = path_for(@dir, id)
      if path && File.exist?(path)
        raise Workspace::Error.new("The file of workflow run #{id} can't be read as a run (#{path}). What it held stays held: " \
          "free a lock with `workspace lock clear NAME`, or delete the file.", code: "unknown_run", details: {"run_id" => id, "path" => path})
      end
      raise Workspace::Error.new("No workflow run #{id.to_s[0, 60].inspect}.", code: "unknown_run", details: {"run_id" => id.to_s[0, 60]})
    end

    def not_active(run)
      Workspace::Error.new("Workflow run #{run["id"]} is #{run["state"]}; nothing more can happen to it.",
        code: "run_not_active", details: {"run_id" => run["id"], "state" => run["state"]})
    end

    def path_for(dir, id)
      valid_id?(id) ? File.join(dir, "#{id}.json") : nil
    end

    # The file's name is the run's id: a file that names another is not read
    # as a run. Nor is one without a current step among its steps, since no
    # verb could show or change it; it is reported as unreadable instead.
    def read(path)
      return nil unless path && valid_id?(File.basename(path, ".json"))
      # Read as UTF-8, which is what is written, whatever the locale of the process reading it.
      text = File.read(path, encoding: Encoding::UTF_8)
      # The parser lets bytes that are not UTF-8 through, and such a run could never be written back.
      return nil unless text.valid_encoding?
      run = JSON.parse(text)
      (run.is_a?(Hash) && run["id"] == File.basename(path, ".json") && whole?(run)) ? run : nil
    rescue SystemCallError, JSON::ParserError, EncodingError
      nil
    end

    # Every step of the definition has its state here, and the current step is one of them.
    def whole?(run)
      steps = run["steps"]
      defined = run["definition"].is_a?(Hash) && run["definition"]["steps"]
      return false unless steps.is_a?(Hash) && defined.is_a?(Array) && defined.all?(Hash)
      defined.any? { |step| step["id"] == run["current"] } && defined.all? do |step|
        state = steps[step["id"]]
        state.is_a?(Hash) && state["attempts"].is_a?(Array) && state["attempts"].all?(Hash)
      end
    end

    def modified_since?(path, time)
      File.mtime(path) >= time
    rescue SystemCallError
      false
    end

    def runs_in(dir)
      @globber.call(File.join(dir, "*.json")).filter_map { |path| read(path) }.map { |run| WorkflowRun.from_h(run) }
    end

    def write(run)
      path = File.join(@dir, "#{run["id"]}.json")
      AtomicFile.write(path, JSON.pretty_generate(run), encoding: Encoding::UTF_8)
    end

    # The state file moves last: until it does, the run still reads as going
    # from the runs directory, already finished. An events file already in the
    # archive (an earlier archive that was cut short) is appended to, never
    # renamed over; a crash between the append and the delete leaves the lines
    # in both files, duplicated rather than lost. A writer that does not hold the
    # run lock and appends between the copy and the delete loses that line; the
    # window is accepted, as it needs the rare cut-short archive first. A last archived line with no
    # newline is ended first, so it is skipped alone instead of eating the next.
    def archive(run, lock_path)
      FileUtils.mkdir_p(@archive_dir, mode: 0o700)
      events = File.join(@dir, "#{run["id"]}.events.jsonl")
      archived_events = File.join(@archive_dir, File.basename(events))
      if File.exist?(events) && File.exist?(archived_events)
        File.open(archived_events, "a+b") do |out|
          out.write("\n") if out.size.positive? && out.pread(1, out.size - 1) != "\n"
          File.open(events, "rb") { |src| IO.copy_stream(src, out) }
        end
        File.delete(events)
      elsif File.exist?(events)
        File.rename(events, archived_events)
      end
      File.rename(File.join(@dir, "#{run["id"]}.json"), File.join(@archive_dir, "#{run["id"]}.json"))
      FileUtils.rm_f(lock_path)
    end

    # Runs after the run's lock is released. The run has finished whatever happens here, so a problem is dropped.
    def notify_archived(run)
      @after_archive&.call(run) if run
    rescue
      nil
    end

    def unused_id
      loop do
        id = @id_generator.call
        return id unless File.exist?(File.join(@dir, "#{id}.json")) || File.exist?(File.join(@archive_dir, "#{id}.json"))
      end
    end

    def store_error(error)
      unless error.is_a?(SystemCallError)
        return Workspace::Error.new("Could not write the workflow run: it holds text that is not valid UTF-8 (#{error.class}).")
      end
      Workspace::Error.new("Could not access the workflow run store at #{@dir} (#{error.class}: errno #{error.errno})")
    end
  end
end
