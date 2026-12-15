require "json"
require "time"
require "fileutils"
require "rbconfig"

module Workspace
  # A {HookFanout} subscriber that asks for a fresh daemon when the installed `workspace` is a
  # different version from the code this daemon runs. On a tick, at most once per {CHECK_EVERY}
  # seconds, when the workspace has a project config, the install is stale, the daemon is idle and
  # the attempt file and the in-memory last attempt allow it, it starts
  # `workspace agentd --ensure --name NAME` detached, from the stable install's `bin/workspace`.
  # That runs `EnsureAgent` with `replace_stale: true`, which under the workspace's startup lock
  # asks the daemon's version and busy state again, then stops it from outside and starts the new
  # one. Going through the lock means a `launch` that replaced this daemon first is not undone, and
  # work that began after the idle check here is not cut off (only the gap between EnsureAgent's
  # own busy check and its TERM remains). It never exits on its own and never raises.
  class AgentdSelfReplace
    # Seconds between staleness checks (the installed version is a file read).
    CHECK_EVERY = 60

    # Seconds before another attempt for the same installed version.
    RETRY_AFTER = 10 * 60

    # @param workspace [String] the workspace the daemon serves
    # @param installed_version [Workspace::InstalledVersion] the stable install's version on disk
    # @param running_version [String] the version this daemon was started with
    # @param busy_reasons [#call] answers the daemon's busy reasons, empty when idle
    # @param project_known [#call] given the workspace, whether it has a project config
    # @param source [#executable] the stable `bin/workspace` (a {SkillSource})
    # @param detacher [#call] starts the replacement detached ({DetachedSpawn})
    # @param ruby [String] the Ruby that runs `bin/workspace`; when it is gone from disk (a Ruby that
    #   `brew cleanup` removed) the program runs by itself, so its own shebang picks the interpreter
    # @param ruby_exists [#call] given a path, whether it exists; injected so specs touch no real Ruby
    # @param chdir [String] the replacement's working directory; the daemon's own may be a removed worktree
    # @param log_path [String] the daemon's log, which the replacement appends to
    # @param attempts_dir [String] where the per-workspace attempt file is kept
    # @param event_log [Workspace::EventLog, nil] gets `daemon_self_replace`
    # @param clock [#call] monotonic seconds, for the check throttle
    # @param now [#call] the current Time, stored in the attempt file
    # @param output [IO] the daemon's log
    def initialize(workspace:, installed_version:, running_version:, busy_reasons:, project_known:, source:, detacher:, log_path:,
      attempts_dir:, ruby: RbConfig.ruby, ruby_exists: ->(path) { File.exist?(path) }, chdir: Dir.home, event_log: nil, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
      now: -> { Time.now }, output: $stdout)
      @workspace = workspace
      @installed_version = installed_version
      @running_version = running_version
      @busy_reasons = busy_reasons
      @project_known = project_known
      @source = source
      @detacher = detacher
      @ruby = ruby
      @ruby_exists = ruby_exists
      @chdir = chdir
      @log_path = log_path
      @attempts_dir = attempts_dir
      @event_log = event_log
      @clock = clock
      @now = now
      @output = output
      @checked_at = nil
      @program_error_logged = false
      @last_attempt = nil
    end

    # The socket watcher's tick.
    #
    # @return [Boolean] whether a replacement was started
    def tick
      at = @clock.call
      return false if @checked_at && at - @checked_at < CHECK_EVERY

      @checked_at = at
      return false unless @project_known.call(@workspace)

      installed = @installed_version.call
      return false if installed.nil? || installed == @running_version
      return false unless @busy_reasons.call.empty?
      return false unless allowed?(installed)

      program = executable
      return false unless program

      # Recorded first, so a spawn that raises is held to the same retry interval as one that worked.
      @last_attempt = [installed, @now.call]
      begin
        record(installed)
      rescue => e
        log("daemon_self_replace #{@workspace} could not record the attempt: #{e.class}: #{e.message}")
      end
      argv = [program, "agentd", "--ensure", "--name", @workspace]
      argv.unshift(@ruby) if @ruby_exists.call(@ruby)
      @detacher.call(argv, log_path: @log_path, chdir: @chdir)
      log("daemon_self_replace #{@workspace} #{@running_version} -> #{installed}")
      @event_log&.record(type: "daemon_self_replace", project: @workspace,
        data: {"workspace" => @workspace, "old_version" => @running_version, "new_version" => installed, "pid" => Process.pid})
      true
    rescue => e
      log("daemon_self_replace #{@workspace} failed: #{e.class}: #{e.message}")
      false
    end

    private

    def executable
      @source.executable
    rescue Workspace::Error => e
      log("daemon_self_replace #{@workspace} skipped: #{e.message}") unless @program_error_logged
      @program_error_logged = true
      nil
    end

    def allowed?(installed)
      return false if recent_in_memory?(installed)

      last = JSON.parse(File.read(attempt_path))
      return true unless last.is_a?(Hash) && last["version"] == installed

      age_allows?(@now.call - Time.iso8601(last["at"].to_s))
    rescue SystemCallError, JSON::ParserError, ArgumentError
      true
    end

    # Holds even when `record` fails (a full disk), so a missing attempt file never means a spawn a minute.
    def recent_in_memory?(installed)
      return false unless @last_attempt && @last_attempt[0] == installed

      !age_allows?(@now.call - @last_attempt[1])
    end

    # A negative age (clock skew, a hand-edited file) allows the attempt.
    def age_allows?(age)
      age < 0 || age >= RETRY_AFTER
    end

    def record(installed)
      FileUtils.mkdir_p(@attempts_dir, mode: 0o700)
      AtomicFile.write(attempt_path, JSON.generate({"version" => installed, "at" => @now.call.utc.iso8601}))
    end

    def attempt_path
      File.join(@attempts_dir, "#{@workspace.gsub(/[^\w.-]/, "_")}.json")
    end

    def log(line)
      @output.puts("[#{@now.call.utc.iso8601}] #{line}")
    rescue IOError, SystemCallError
      nil
    end
  end
end
