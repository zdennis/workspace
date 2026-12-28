module Workspace
  # The content hashes of the files a step's `protect:` names, and the check that later steps left them alone.
  #
  # {#entry} hashes, when a step passes, its protected `produces` files (under the run's artifacts directory) and the
  # files its pass committed that match its `committed:` globs (in the checkout). {#changed} hashes the same files
  # again and lists those whose content differs or that are gone. Committed paths are hashed from the working tree,
  # not from the committed blob, so an uncommitted edit counts as a change. Only content is hashed
  # ({WorkflowProduced.digest}: a regular file, never through a link as the last part of the path), never commit ids
  # or mtimes, so a rebase that leaves a file's content alone changes nothing.
  class WorkflowProtected
    # The guard code a step fails with when it changed a file another step protects.
    CODES = %w[protected_changed].freeze

    # The kinds of protected file, by the key they are stored under in `run["protected"][step]`: the kind's name and
    # the {WorkflowRun} reader of its root. `files` are `produces` files of the owner step (under the run's artifacts
    # directory); `committed` are files its pass committed (in the checkout).
    KINDS = {"files" => ["artifact", :artifacts_dir], "committed" => ["committed", :worktree]}.freeze

    # The outcomes that end a pass of a step; the attempt after the last of them starts the next pass.
    PASS_ENDS = %w[passed overridden].freeze

    # The `committed:` word that stands for the globs of `commands.test_files`.
    TESTS = "tests".freeze

    # @param guard [Workspace::WorkflowGuard] reads HEAD and lists committed files
    # @param commands_config [Workspace::CommandsConfig] reads `commands.test_files`
    # @param max_hash_bytes [Integer] the largest file hashed; a bigger one is left unprotected
    def initialize(guard:, commands_config:, max_hash_bytes: WorkflowAttemptRecord::MAX_HASH_BYTES)
      @guard = guard
      @commands_config = commands_config
      @max_hash_bytes = max_hash_bytes
    end

    # Stores +found+ (an {#entry}) as `run["protected"][step]`, its "unprotected" rows left out and +attempt+ added as
    # "attempt", and answers the data of the `protected_recorded` event: each stored path's sha256 and kind, and
    # "unprotected" when there were any.
    #
    # @param run [Hash{String=>Object}] the run being changed; its `"protected"` is set in place
    # @param step [String] the owner step
    # @param found [Hash{String=>Object}] what {#entry} answered
    # @param attempt [Integer] the owner's attempt the hashes were taken at
    # @return [Hash{String=>Object}] "step", "attempt", "files" and maybe "unprotected"
    def self.record(run, step, found, attempt:)
      unprotected = found["unprotected"]
      stored = found.except("unprotected")
      run["protected"] = {} unless run["protected"].is_a?(Hash)
      run["protected"][step] = stored.merge("attempt" => attempt)
      files = stored.flat_map { |key, hashes| hashes.map { |path, sha| {"path" => path, "sha256" => sha, "kind" => KINDS.fetch(key).first} } }
      {"step" => step, "attempt" => attempt, "files" => files}.merge(unprotected ? {"unprotected" => unprotected} : {})
    end

    # Hashes a step's protected files ({#entry}) and stores them with {.record}: what both a passing step and an approved
    # gate do. Answers the data of the `protected_recorded` event, or nil when the step has no `protect:`.
    #
    # @param run [Hash{String=>Object}] the run being changed
    # @param step_def [Hash{String=>Object}, nil] the owner step's parsed definition
    # @param attempts [Array<Hash{String=>Object}>] the owner's attempts, the last one the pass
    # @return [Hash{String=>Object}, nil] what {.record} answers
    def record_step(run, step_def, attempts)
      return nil unless step_def&.dig("protect")
      self.class.record(run, step_def["id"], entry(run, step_def, attempts), attempt: attempts.last["n"])
    end

    # The hashes to store for a step that passes, from its parsed `protect` (`{"files" => [...], "committed" => [...]}`).
    #
    # The committed range runs from the `head.before` of the first attempt of this pass to the passing attempt's
    # `head.after` (HEAD now when that is nil). A pass starts with the attempt after the step's last attempt whose
    # outcome ended a pass (`passed` or `overridden`), so the retries and review rejections of one pass all count,
    # and a loop back that passes the step again counts only what the new pass committed. When that first attempt's
    # `head.before` is nil (an unborn branch, or git could not answer), the first later attempt's that is set is used
    # and the entry says `range_partial`; when none is set, nothing committed is protected (`range_unread`).
    #
    # The committed paths of the step's earlier entry in `run["protected"]` stay protected too, hashed again now, so a
    # pass that commits only some of them (a gate rejection or loop back that tweaks one test) does not drop the rest;
    # one that is gone from the checkout drops out. The `files` hashes are taken afresh.
    #
    # @param run [WorkflowRun, Hash{String=>Object}]
    # @param step_def [Hash{String=>Object}] the step's parsed definition
    # @param attempts [Array<WorkflowRun::Attempt, Hash{String=>Object}>] the step's attempts, the passing one last
    # @return [Hash{String=>Object}] "files" and "committed", each `{path => sha256}` sorted by path, and
    #   "unprotected" only when some named file or range could not be protected: a list of `{"kind", "path"?,
    #   "reason"}`, reason `too_large`, `unreadable` (missing, a link or not a regular file), `name_not_utf8`,
    #   `range_unread`, `range_partial`, `no_test_files` (`tests` named, `commands.test_files` unset) or
    #   `test_files_unread`; the caller warns of these and does not store them
    def entry(run, step_def, attempts)
      run = WorkflowRun.from_h(run)
      protect = step_def["protect"].is_a?(Hash) ? step_def["protect"] : {}
      unprotected = []
      files = hashes(Array(protect["files"]).sort, run.artifacts_dir, "artifact", unprotected)
      globs = committed_globs(run, Array(protect["committed"]), unprotected)
      paths = globs.empty? ? [] : committed(run, attempts, unprotected)
      matched = paths.select { |path| globs.any? { |glob| File.fnmatch(glob.b, path, File::FNM_PATHNAME | File::FNM_EXTGLOB) } }
      named = (utf8(matched, unprotected) | earlier_committed(run, step_def)).sort
      result = {"files" => files, "committed" => hashes(named, run.worktree, "committed", unprotected)}
      result["unprotected"] = unprotected unless unprotected.empty?
      result
    end

    # The protected files whose content no longer matches the hash stored for them in `run["protected"]`
    # (`{owner_step => entry}`), a file that is gone, a link or past the size cap included.
    #
    # An owner step that is running again (it has an attempt after the one its entry's "attempt" names and has not
    # passed since) is not checked against its old hashes: it may rewrite its own files, and its next pass replaces the
    # entry. An entry with no "attempt" (a run file from before it was stored) is always checked.
    #
    # @param run [WorkflowRun, Hash{String=>Object}]
    # @param except_step [String, nil] the step whose own entry is not checked (the step being judged)
    # @param limit [Integer, nil] at most this many are returned; nil returns all
    # @return [Array<Hash{String=>String}>] `{"path", "step", "kind"}` sorted by path, step and kind; empty when nothing is stored
    def changed(run, except_step:, limit: WorkflowGuard::MAX_PATHS)
      run = WorkflowRun.from_h(run)
      stored = run.to_h["protected"]
      return [] unless stored.is_a?(Hash)
      found = stored.flat_map do |step, entry|
        next [] if step == except_step || !entry.is_a?(Hash) || reopened?(run, step, entry)
        KINDS.flat_map do |key, (kind, root_reader)|
          next [] unless entry[key].is_a?(Hash)
          root = run.public_send(root_reader)
          entry[key].filter_map { |path, sha| {"path" => path, "step" => step, "kind" => kind} unless live(root, path) == sha }
        end
      end
      found = found.sort_by { |each| [each["path"].b, each["step"], each["kind"]] }
      limit ? found.first(limit) : found
    end

    # Takes every protected file that {#changed} finds as it is now, for `resume --accept-guard` on a `protected_changed`
    # stop: each one's stored hash is replaced by its hash now, and the entry of a file that is gone (or past the size
    # cap, or no longer a regular file) is dropped. All of them, not only the capped few a stop names.
    #
    # @param run [Hash{String=>Object}] the stored run; its `"protected"` is changed in place
    # @param except_step [String, nil] the step whose own entry is left alone, as in {#changed}
    # @return [Array<Hash{String=>String, nil}>] per file `{"path", "step", "kind", "old_sha256", "new_sha256"}` (new nil
    #   when dropped), sorted as {#changed} sorts
    def accept(run, except_step:)
      rows = changed(run, except_step: except_step, limit: nil)
      read = WorkflowRun.from_h(run)
      rows.map do |row|
        key, (_, root_reader) = KINDS.find { |_, (kind, _)| kind == row["kind"] }
        root = read.public_send(root_reader)
        files = run["protected"][row["step"]][key]
        old = files[row["path"]]
        current = live(root, row["path"])
        current ? files[row["path"]] = current : files.delete(row["path"])
        row.merge("old_sha256" => old, "new_sha256" => current)
      end
    end

    private

    def reopened?(run, step, entry)
      passed_at = entry["attempt"]
      return false unless passed_at.is_a?(Integer)
      Array(run.step(step)&.attempts).any? { |attempt| attempt.n.is_a?(Integer) && attempt.n > passed_at }
    end

    def committed_globs(run, entries, unprotected)
      entries.flat_map do |entry|
        next [entry] unless entry == TESTS
        globs = test_files(run, unprotected)
        unprotected << {"kind" => "committed", "reason" => "no_test_files"} if globs && globs.empty?
        globs || []
      end.uniq
    end

    def test_files(run, unprotected)
      @commands_config.test_files(run.workspace)
    rescue Workspace::Error
      unprotected << {"kind" => "committed", "reason" => "test_files_unread"}
      nil
    end

    # The binary paths the pass committed, deletions left out; [] when the range can't be read.
    def committed(run, attempts, unprotected)
      pass = pass_attempts(attempts)
      return [] if pass.empty?
      befores = pass.map { |attempt| attempt.dig("head", "before") }
      from = befores.compact.first
      to = pass.last.dig("head", "after") || @guard.head(run.worktree)
      unprotected << {"kind" => "committed", "reason" => "range_partial"} if from && befores.first.nil?
      return [] if from && from == to
      paths = (from && to) ? @guard.committed_paths(run.worktree, from: from, to: to) : nil
      unprotected << {"kind" => "committed", "reason" => "range_unread"} unless paths
      paths || []
    end

    # The committed paths the step's earlier entry protects that are still in the checkout.
    def earlier_committed(run, step_def)
      earlier = run.to_h.dig("protected", step_def["id"])
      return [] unless earlier.is_a?(Hash) && earlier["committed"].is_a?(Hash) && !run.worktree.to_s.empty?
      earlier["committed"].keys.select do |path|
        full = File.join(run.worktree, path)
        File.exist?(full) || File.symlink?(full)
      end
    end

    def pass_attempts(attempts)
      list = attempts.map(&:to_h)
      ended = list[0...-1].rindex { |attempt| PASS_ENDS.include?(attempt["outcome"]) }
      list[(ended ? ended + 1 : 0)..]
    end

    # Paths as UTF-8 strings, the run file's encoding; a name that is not valid UTF-8 is left unprotected.
    def utf8(paths, unprotected)
      paths.filter_map do |path|
        name = path.dup.force_encoding(Encoding::UTF_8)
        next name if name.valid_encoding?
        unprotected << {"kind" => "committed", "path" => name.scrub, "reason" => "name_not_utf8"}
        nil
      end
    end

    def hashes(paths, root, kind, unprotected)
      paths.each_with_object({}) do |path, out|
        content = digest(root, path)
        if content.nil?
          unprotected << {"kind" => kind, "path" => path, "reason" => "unreadable"}
        elsif content.too_large
          unprotected << {"kind" => kind, "path" => path, "reason" => "too_large"}
        else
          out[path] = content.sha256
        end
      end
    end

    def live(root, path) = digest(root, path)&.sha256

    # Nil for a root that is not set: a relative path is never read from the current directory.
    def digest(root, path)
      return nil if root.to_s.empty?
      WorkflowProduced.digest(File.join(root, path), max_bytes: @max_hash_bytes)
    end
  end
end
