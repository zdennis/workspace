require "pathname"

module Workspace
  # Judges which workspaces that still have something open for a person (questions, inbox
  # items, queue items) are gone.
  #
  # A +gone+ verdict leads to closing those records, which no command undoes. So a read that
  # fails is never taken for "absent": it makes the workspace +unjudged+, and so does anything
  # unexpected in one workspace's data, without stopping the judgement of the others.
  #
  # Read only, and every read is made afresh on each {#call}.
  class GoneWorkspaces
    # @!attribute name [String] the workspace, spelled as its records are filed
    # @!attribute status [String] +gone+, +kept+ or +unjudged+
    # @!attribute reason [String] a short code for what decided it
    # @!attribute message [String] the same as a sentence part, for a person
    # @!attribute path_unknown [Boolean] true for a gone workspace nothing named a directory of
    # @!attribute paths [Array<String>] the directories its questions and the known projects name
    # @!attribute inbox [Integer] open and snoozed inbox items; 0 when the store can't be read
    # @!attribute asks [Integer] open questions; 0 when the store can't be read
    # @!attribute queue [Integer] queue items in any state; 0 when the store can't be read
    Verdict = Data.define(:name, :status, :reason, :message, :path_unknown, :paths, :inbox, :asks, :queue)

    # What one workspace has on record. +worktrees+ comes from every question, closed ones too.
    Records = Data.define(:name, :inbox, :asks, :queue, :worktrees, :problem) do
      def none?
        problem.nil? && [inbox, asks, queue].all?(&:empty?)
      end
    end

    # The reads that decide for every workspace, or the +problem+ (code and message) of the one that failed.
    Shared = Data.define(:config_files, :recorded, :sessions, :running, :renaming, :worktree_names, :problem) do
      def initialize(config_files: nil, recorded: nil, sessions: nil, running: nil, renaming: nil, worktree_names: nil, problem: nil)
        super
      end
    end

    private_constant :Records, :Shared

    # @param config [Workspace::Config] where the records, configs and runs live
    # @param project_config [Workspace::ProjectConfig] names a worktree's tmux session
    # @param worktree_names [#call] returns a new {WorktreeNames}, over a catalog that has read nothing yet
    # @param tmux [Workspace::Tmux]
    # @param state [Workspace::State]
    # @param run_store [Workspace::WorkflowRunStore]
    # @param rename_journal [Workspace::RenameJournal]
    # @param lock_holder [Workspace::LockHolder] tells whether the process that claimed a queue item is alive
    # @param inbox_for [#call] given a workspace name, returns its {InboxStore}
    # @param ask_store_for [#call] given a workspace name, returns its {AskStore}
    # @param queue_store_for [#call] given a workspace name, returns its {WorkQueueStore}
    def initialize(config:, project_config:, worktree_names:, tmux:, state:, run_store:, rename_journal:, lock_holder:,
      inbox_for:, ask_store_for:, queue_store_for:)
      @config = config
      @project_config = project_config
      @worktree_names = worktree_names
      @tmux = tmux
      @state = state
      @run_store = run_store
      @rename_journal = rename_journal
      @lock_holder = lock_holder
      @inbox_for = inbox_for
      @ask_store_for = ask_store_for
      @queue_store_for = queue_store_for
    end

    # @param names [Array<String>, nil] judge only these workspaces, in any case; nil judges every one
    # @return [Array<Verdict>] frozen, by name; a workspace with nothing open has none
    # @raise [Workspace::Error] when the directories that hold the records can't be listed
    def call(names: nil)
      records = candidates(names).map { |name| read_records(name) }.reject(&:none?)
      return [].freeze if records.empty?

      shared = read_shared
      records.map { |record| judge(record, shared) }.freeze
    end

    private

    def candidates(names)
      [@config.state_dir, File.join(@config.inbox_dir, "workspace")].each { |dir| ensure_listable(dir) }
      filed = [@config.ask_state_path("*"), @config.work_queue_path("*")].flat_map { |pattern| Dir.glob(pattern) }
        .map { |path| File.basename(File.dirname(path)) }
      noted = InboxStore.scope_files(@config.inbox_dir).map { |scope| scope[:label] }
        .select { |label| label.start_with?("workspace:") }.map { |label| label.delete_prefix("workspace:") }
      found = (filed + noted).uniq { |name| key(name) }
      wanted = names&.map { |name| key(name) }
      found.select { |name| wanted.nil? || wanted.include?(key(name)) }.sort
    end

    # A glob reads a directory it may not open as empty, which would pass for "nothing open".
    def ensure_listable(dir)
      entries(dir)
    rescue Errno::ENOENT
      nil
    rescue SystemCallError => error
      raise Workspace::Error, "the open records can't be listed: #{detail(error)}"
    end

    # Scrubbed, as a file name that isn't valid UTF-8 can't be compared ignoring case.
    def key(name)
      WorkspaceName.normalize(name.scrub)
    end

    def read_records(name)
      problems = []
      inbox = peek(@inbox_for, name, problems) || []
      asks = peek(@ask_store_for, name, problems) || []
      queue = peek(@queue_store_for, name, problems)&.fetch("items") || []
      Records.new(name: name, inbox: inbox.select { |item| %w[open snoozed].include?(item["state"]) },
        asks: asks.select { |ask| ask["status"] == "open" }, queue: queue,
        worktrees: asks.filter_map { |ask| ask["worktree"] }.uniq, problem: problems.first)
    end

    def peek(store_for, name, problems)
      store_for.call(name).peek
    rescue => error
      problems << detail(error)
      nil
    end

    def read_shared
      code = "configs_unreadable"
      config_files = entries(@config.tmuxinator_dir)
      code = "state_unreadable"
      recorded = @state.recorded_names
      code = "tmux_unreadable"
      sessions = @tmux.session_workspaces
      code = "runs_unreadable"
      running = running_workspaces
      code = "renames_unreadable"
      renaming = @rename_journal.names
      code = "worktrees_unreadable"
      Shared.new(config_files: config_files, recorded: recorded, sessions: sessions, running: running, renaming: renaming,
        worktree_names: @worktree_names.call)
    rescue => error
      Shared.new(problem: [code, detail(error)])
    end

    # The run store lists with a glob, which reads a directory it may not open as empty.
    def running_workspaces
      begin
        entries(@config.workflow_runs_dir)
      rescue Errno::ENOENT
        return []
      end
      unreadable = @run_store.unreadable
      raise Workspace::Error, "workflow run files can't be read: #{unreadable.join(", ")}" if unreadable.any?
      @run_store.going.map(&:workspace)
    end

    # Through `/.`, which also fails for a directory whose files can be listed but not reached.
    def entries(dir)
      Dir.children(File.join(dir, "."))
    end

    # The tests in order; the first that applies decides.
    def judge(records, shared)
      return unjudged(records, "store_unreadable", records.problem) if records.problem
      return unjudged(records, *shared.problem) if shared.problem

      known = known_by(records.name, shared)
      return kept(records, *known) if known

      busy = busy_with(records, shared)
      return unjudged(records, *busy) if busy

      standing = records.worktrees.filter_map { |path| standing_directory(path) }.first
      return kept(records, "directory_exists", "#{standing} exists") if standing

      lookup = shared.worktree_names.lookup(records.name)
      return kept(records, "directory_exists", "#{lookup.present.first} exists", paths: lookup.present) if lookup.present.any?
      return unjudged(records, "worktrees_unreadable", lookup.unread) if lookup.unread

      paths = records.worktrees | lookup.missing
      stranded = outermost(paths).find { |path| !surroundings?(path) }
      return unjudged(records, "surroundings_missing", "what held #{stranded} is missing or empty", paths: paths) if stranded

      verdict(records, "gone", "no_trace", "nothing of it is left but these records", paths: paths, path_unknown: paths.empty?)
    rescue => error
      unjudged(records, "check_failed", detail(error))
    end

    def known_by(name, shared)
      path = @config.config_path_for(name)
      # The disk is asked too, as it may take two Unicode spellings of a name for one file.
      if File.exist?(path) || shared.config_files.any? { |file| WorkspaceName.same?(file, File.basename(path)) }
        ["configured", "it has a tmuxinator config"]
      elsif shared.recorded.any? { |other| WorkspaceName.same?(other, name) }
        ["state_recorded", "the state file or event log records it"]
      elsif shared.running.any? { |other| WorkspaceName.same?(other, name) }
        ["run_going", "a workflow run is going in it"]
      elsif (session = live_session(name, shared.sessions))
        ["session_live", "its tmux session #{session} is running"]
      end
    end

    def live_session(name, sessions)
      project, suffix = WorkspaceName.split(name)
      wanted = [name, (@project_config.worktree_session_name(project, suffix) if suffix)].compact.map { |session| session_key(session) }
      sessions.find { |session, workspace| WorkspaceName.same?(workspace, name) || wanted.include?(session_key(session)) }&.first
    end

    # tmux stores `.` and `:` as `_`.
    def session_key(session)
      session.downcase.tr(".:_", "-")
    end

    def busy_with(records, shared)
      if shared.renaming.any? { |other| WorkspaceName.same?(other, records.name) }
        ["rename_in_progress", "a rename that involves it isn't finished"]
      elsif records.queue.any? { |item| item["state"] == "starting" && claimant_alive?(item["claimed_by"]) }
        ["item_starting", "a process is starting one of its queue items"]
      end
    end

    def claimant_alive?(claimed_by)
      claimed_by = {} unless claimed_by.is_a?(Hash)
      @lock_holder.holder_alive?(pid: claimed_by["pid"], started: claimed_by["started"])
    end

    # What still stands of the worktree a question was asked in, whose path may be a subdirectory since
    # deleted. A main checkout above the path says nothing, as it outlives its worktrees.
    def standing_directory(path)
      return path if directory?(path)
      root = worktree_root(path)
      return (root if directory?(root)) if root
      Pathname(path).dirname.ascend.map(&:to_s).find { |above| type_at(File.join(above, ".git")) == "file" }
    end

    def worktree_root(path)
      path[%r{\A.+/\.worktrees/[^/]+}]
    end

    def outermost(paths)
      paths.reject { |path| paths.any? { |other| path.start_with?("#{other}/") } }
    end

    # Whether the place that held a missing directory is there, so that the directory itself was
    # deleted and isn't just on a volume that isn't mounted. An empty one may be a bare mount point.
    def surroundings?(path)
      if (root = worktree_root(path))
        worktrees = File.dirname(root)
        type_at(worktrees) # may be missing, but raises when it links to nowhere
        occupied?(File.dirname(worktrees))
      else
        parent = File.dirname(path)
        !parent.casecmp?("/Volumes") && occupied?(parent)
      end
    end

    def occupied?(path)
      directory?(path) && !Dir.empty?(path)
    end

    def directory?(path)
      type_at(path) == "directory"
    end

    # @return [String, nil] nil only when nothing is there
    # @raise [Workspace::Error, SystemCallError] when that can't be told, a link to nowhere included
    def type_at(path)
      raise Workspace::Error, "#{path.inspect} is not an absolute path" unless path.is_a?(String) && File.absolute_path?(path)
      File.stat(path).ftype
    rescue Errno::ENOENT, Errno::ENOTDIR
      raise Workspace::Error, "#{path} links to a place that isn't there" if File.symlink?(path)
      nil
    end

    def kept(records, reason, message, paths: [])
      verdict(records, "kept", reason, message, paths: records.worktrees | paths)
    end

    def unjudged(records, reason, message, paths: records.worktrees)
      verdict(records, "unjudged", reason, message, paths: paths)
    end

    def verdict(records, status, reason, message, paths:, path_unknown: false)
      Verdict.new(name: records.name, status: status, reason: reason, message: message, path_unknown: path_unknown,
        paths: paths.grep(String).freeze, inbox: records.inbox.size, asks: records.asks.size, queue: records.queue.size)
    end

    # An error's message without the ` @ function` Ruby puts in a system error's.
    def detail(error)
      error.message.scrub.sub(/ @ \w+/, "")
    end
  end
end
