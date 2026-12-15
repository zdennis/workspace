require "fileutils"

module Workspace
  module Commands
    # Makes sure a workspace has an agent daemon (`agentd`) answering on its
    # socket, starting one detached when it doesn't. Safe to call from any
    # number of places at once, which is why `launch` and `agentd --ensure`
    # share it: a per-workspace file lock covers the check, the spawn and the
    # wait for the new daemon's socket, so a second caller finds the daemon
    # the first one started instead of starting another.
    #
    # A socket file left behind by a dead daemon doesn't answer, so it counts
    # as "not running"; the new daemon removes it when it binds.
    #
    # With `replace_stale: true` (only `launch`, `start` and `agentd --ensure`
    # ask for it) a daemon that answers but runs another version than the
    # install on disk is stopped and a new one started, all under the same
    # lock, unless it says it is busy. A daemon too old to answer `version`
    # counts as stale and not busy.
    class EnsureAgent
      # How long to wait for a freshly spawned daemon to answer on its socket.
      DEFAULT_TIMEOUT = 5

      # How long to wait for a running daemon's version reply.
      VERSION_TIMEOUT = 2

      # @return [Symbol] :running (already up), :started (spawned and
      #   answering), :replaced (a stale daemon stopped and a new one
      #   answering), :invalid_config (pipeline config unusable, nothing
      #   spawned), or :failed (spawn error or no answer in time)
      # @return [String, nil] detail for :failed, suitable after "Could not
      #   start the agent daemon for <name>: "; for :replaced "OLD -> NEW";
      #   for a stale daemon left running "left running: REASON"
      # @return [String, nil] old_version: the stale daemon's version (nil when it didn't say)
      # @return [String, nil] new_version: the installed version a replacement runs
      # @return [String, nil] left_reason: why a stale daemon was left running
      Result = Struct.new(:status, :detail, :old_version, :new_version, :left_reason) do
        # @param version [String, nil]
        # @return [String] the version, or words for a daemon that did not say
        def self.unknown_version_text(version)
          version || "an unknown version"
        end

        # @return [Boolean] whether a daemon is answering after the call
        def ok?
          status == :running || status == :started || status == :replaced
        end

        # @return [String]
        def old_version_text
          self.class.unknown_version_text(old_version)
        end

        # The one line a caller prints about a stale daemon for workspace
        # +name+, nil when none was found.
        #
        # @param name [String] the workspace name
        # @return [String, nil]
        def notice(name)
          old = old_version_text
          if status == :replaced
            "Restarted the agent daemon for #{name} (#{old} -> #{new_version})"
          elsif left_reason
            "Left the agent daemon for #{name} on #{old}: #{left_reason}"
          end
        end
      end

      # What {#call} learned about a stale daemon it stopped.
      Replacement = Struct.new(:old_version, :new_version, :wc_socket)
      private_constant :Replacement

      # @param config [Workspace::Config]
      # @param pipeline_config [Workspace::PipelineConfig]
      # @param spawner [#call] `(name, wc_socket, log_path)`; starts a detached
      #   `agentd` and returns immediately. Raises SystemCallError on failure.
      # @param sleeper [#call] sleeps for the given seconds
      # @param clock [#call] monotonic seconds
      # @param timeout [Numeric] seconds to wait for the daemon's socket
      # @param error_output [IO]
      # @param name_migration [Workspace::NameMigration, nil] renames a mixed-case
      #   workspace to lowercase before its daemon starts; nil renames nothing
      # @param agentd_log [Workspace::AgentdLog] rotates a large daemon log just
      #   before the daemon is spawned
      # @param installed_version [Workspace::InstalledVersion, nil] the version on disk; nil
      #   (or a nil +version_client+ or +stopper+) turns stale replacement off
      # @param version_client [Workspace::AgentSnapshotClient, nil] asks a running daemon its version and busy state
      # @param stopper [Workspace::AgentDaemonStopper, nil] finds, checks and stops a stale daemon
      def initialize(config:, pipeline_config:, spawner: method(:spawn_agentd), sleeper: ->(seconds) { sleep(seconds) },
        clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, timeout: DEFAULT_TIMEOUT, error_output: $stderr,
        name_migration: nil, agentd_log: AgentdLog.new, installed_version: nil, version_client: nil, stopper: nil)
        @agentd_log = agentd_log
        @installed_version = installed_version
        @version_client = version_client
        @stopper = stopper
        @config = config
        @name_migration = name_migration
        @pipeline_config = pipeline_config
        @spawner = spawner
        @sleeper = sleeper
        @clock = clock
        @timeout = timeout
        @error_output = error_output
      end

      # @param name [String] the workspace name
      # @param wc_socket [String, nil] work-coordinator socket for the daemon
      # @param replace_stale [Boolean] stop and start again a running daemon whose
      #   version differs from the installed one, unless it is busy
      # @return [Result]
      def call(name:, wc_socket: nil, replace_stale: false)
        replace = replace_stale && @installed_version && @version_client && @stopper
        return Result.new(:running) if !replace && @config.agent_running?(name)

        with_lock(name) do
          replacement = nil
          # Another caller may have started it while we waited for the lock.
          if @config.agent_running?(name)
            next Result.new(:running) unless replace

            replacement = stop_stale(name, wc_socket)
            next replacement if replacement.is_a?(Result)

            wc_socket = replacement.wc_socket
          end

          started = begin
            start(name, wc_socket)
          rescue SystemCallError, Workspace::Error => e
            raise unless replacement

            Result.new(:failed, e.message)
          end
          next started unless replacement
          next stopped_without_successor(replacement, started) unless started.status == :started

          old = unknown_if_nil(replacement.old_version)
          new_version = running_version(name) || replacement.new_version
          Result.new(:replaced, "#{old} -> #{new_version}", replacement.old_version, new_version)
        end
      rescue SystemCallError, Workspace::Error => e
        Result.new(:failed, e.message)
      end

      private

      # Spawns the daemon and waits for its socket.
      def start(name, wc_socket)
        name = @name_migration.call(name).name if @name_migration
        log_path = @config.agent_log_path(name)
        return Result.new(:invalid_config) unless pipeline_usable?(name, log_path)

        @agentd_log.rotate_if_large(log_path)
        @spawner.call(name, wc_socket, log_path)
        wait_for_socket(name, log_path)
      end

      # A stale daemon was stopped and no new one answers: say so, since the
      # workspace now has none.
      def stopped_without_successor(replacement, result)
        old = unknown_if_nil(replacement.old_version)
        why = result.detail || "its pipeline config is invalid"
        Result.new(:failed, "stopped the old daemon (#{old}) but the new one did not start: #{why}", replacement.old_version)
      end

      def unknown_if_nil(version)
        Result.unknown_version_text(version)
      end

      # Stops the running daemon when it is stale and idle.
      #
      # @return [Result] a :running result when the daemon stays, a :failed one when it would not stop
      # @return [Replacement] when it was stopped
      def stop_stale(name, wc_socket)
        info = begin
          @version_client.version_info(name, timeout: VERSION_TIMEOUT)
        rescue Workspace::Error
          return Result.new(:running)
        end
        # Only a daemon too old to know `version` answers unknown_type; any other error reply says nothing about its version.
        return Result.new(:running) if info[:error] && info[:error] != AgentProtocol::UNKNOWN_TYPE

        old = info[:version]
        return Result.new(:running) unless @installed_version.stale?(old)
        if info[:busy]
          reasons = info[:busy_reasons].empty? ? "busy" : "busy (#{info[:busy_reasons].join(", ")})"
          return left(old, "it is #{reasons}", "left running: #{reasons}")
        end

        problem = pipeline_problem(name)
        return left(old, "its pipeline config is invalid (#{problem})") if problem

        pid = @stopper.find_pid(name)
        return left(old, "can't tell which process holds its socket") unless pid

        holder = @stopper.holder(name, pid)
        return left(old, "pid #{pid} could not be confirmed as its daemon (#{holder.refusal}: #{holder.detail})") if holder.refusal

        wc_socket ||= @stopper.wc_socket_of(holder.words, name)
        if wc_socket == :unknown
          return left(old, "its --wc-socket can't be read back from its command line; " \
            "restart it with: workspace daemon restart #{name} --wc-socket PATH")
        end

        stopped = @stopper.terminate(name, pid)
        return left(old, stopped.message) if stopped.status == :refused
        return Result.new(:failed, stopped.message, old) unless stopped.status == :stopped

        Replacement.new(old, @installed_version.call, wc_socket)
      end

      # The version the new daemon says it runs, nil when it does not answer or does not say.
      def running_version(name)
        @version_client.version_info(name, timeout: VERSION_TIMEOUT)[:version]
      rescue Workspace::Error
        nil
      end

      def left(old_version, reason, detail = "left running: #{reason}")
        Result.new(:running, detail, old_version, nil, reason)
      end

      # The pipeline config error that would keep a new daemon from starting, or nil.
      def pipeline_problem(name)
        @pipeline_config.stages_for(name)
        nil
      rescue Workspace::Error => e
        e.message
      end

      def pipeline_usable?(name, log_path)
        @pipeline_config.stages_for(name)
        @pipeline_config.literal_sentinel_warnings(name).each { |warning| @error_output.puts "Warning: #{warning}" }
        true
      rescue Workspace::Error => e
        @error_output.puts "Warning: #{name}'s pipeline config is invalid (#{e.message}); " \
          "not starting its session monitor. See #{log_path} once fixed."
        false
      end

      def wait_for_socket(name, log_path)
        deadline = @clock.call + @timeout
        loop do
          return Result.new(:started) if @config.agent_running?(name)
          break if @clock.call >= deadline

          @sleeper.call(0.1)
        end
        Result.new(:failed, "it did not answer within #{@timeout}s; see #{log_path}")
      end

      # Keyed on the lowercase name, so every spelling of a name shares the lock
      # (a long name's lock file name carries a hash of the name).
      def with_lock(name)
        File.open(@name_migration&.lock_path(name) || @config.agent_lock_path(WorkspaceName.normalize(name)), File::RDWR | File::CREAT, 0o600) do |file|
          file.flock(File::LOCK_EX)
          yield
        end
      end

      # Appends to the log so a restart keeps what the previous daemon wrote.
      def spawn_agentd(name, wc_socket, log_path)
        args = ["agentd", "--name", name]
        args += ["--wc-socket", wc_socket] if wc_socket
        # From the home directory: the caller's may be a worktree that is removed later, and a daemon keeps its cwd.
        pid = Process.spawn($PROGRAM_NAME, *args, chdir: Dir.home, out: [log_path, "a"], err: [log_path, "a"], in: File::NULL)
        Process.detach(pid)
      end
    end
  end
end
