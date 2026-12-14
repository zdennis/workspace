require "tmpdir"
require "fileutils"

# Runs a command with no ancestor but init, for system specs that must not see the coding agent
# that runs rspec as the command's caller. A middle process forks the command's process and exits at
# once; that process waits until its parent is no longer that middle process (an init, launchd or a
# subreaper has adopted it) and only then execs, so the
# command is never a descendant of rspec. Output goes to temp files and the exit status to a file
# this side polls, since nothing here can wait on an adopted process.
#
# With +argv0: "claude"+ the command runs under `/bin/sh` whose argv[0] is "claude", which
# ProcessTree::Snapshot#matches_name? reads as a Claude Code ancestor: a fake agent caller.
module OrphanSpawn
  Result = Struct.new(:stdout, :stderr, :exitstatus, :timed_out, keyword_init: true) do
    def success? = exitstatus == 0
  end

  ADOPT_WAIT = 5
  # Runs "$@" and writes its status; the trailing `exit` keeps sh from exec'ing the command in its
  # place, so the sh (and its argv[0]) stays the command's parent.
  WRAPPER = 'status=0; "$@" || status=$?; echo "$status" > "$OS_STATUS.tmp"; mv "$OS_STATUS.tmp" "$OS_STATUS"; exit "$status"'

  # @param argv [Array<String>] the command
  # @param env [Hash] laid over this process's environment
  # @param chdir [String] the command's working directory
  # @param argv0 [String, nil] the argv[0] of a `/bin/sh` parent the command runs under
  # @param timeout [Numeric] seconds before the command's process group is killed
  # @return [Result] stdout, stderr, exit status (nil when killed) and whether it timed out
  def self.capture(argv, env: {}, chdir: Dir.pwd, argv0: nil, timeout: 30)
    Dir.mktmpdir("orphan-spawn") do |dir|
      paths = %w[out err status pid cancel].to_h { |name| [name, File.join(dir, name)] }
      middle = Process.fork do
        middle_pid = Process.pid
        Process.fork { adopted_exec(argv, env, chdir, argv0, paths, middle_pid) }
        exit!(0)
      end
      Process.wait(middle)
      finish(paths, timeout)
    end
  end

  def self.adopted_exec(argv, env, chdir, argv0, paths, middle_pid)
    $stdout.reopen(paths["out"], "w")
    $stderr.reopen(paths["err"], "w")
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ADOPT_WAIT
    sleep 0.01 until Process.ppid != middle_pid || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    raise "not adopted (ppid #{Process.ppid} is still the middle process)" if Process.ppid == middle_pid
    Process.setsid
    File.write(paths["pid"], Process.pid.to_s)
    exit!(0) if File.exist?(paths["cancel"])
    exec(clean_env.merge(env).merge("OS_STATUS" => paths["status"]), ["/bin/sh", argv0 || "sh"], "-c", WRAPPER, "sh", *argv,
      chdir: chdir, in: File::NULL)
  rescue Exception => e # rubocop:disable Lint/RescueException
    warn "OrphanSpawn: #{e.class}: #{e.message}"
    begin
      File.write(paths["status"], "127")
    rescue SystemCallError
      nil
    end
    exit!(127)
  end

  # Unsets the agent's own variables, which the real coding agent running rspec sets, so the command
  # does not take its pane for the caller; a key the caller's +env:+ names is kept.
  def self.clean_env
    ENV.keys.grep(/\A(TMUX_PANE|CLAUDE)/).to_h { |key| [key, nil] }
  end

  def self.finish(paths, timeout)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    sleep 0.02 until File.exist?(paths["status"]) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    timed_out = !File.exist?(paths["status"])
    if timed_out
      File.write(paths["cancel"], "")
      kill_group(paths["pid"])
    end
    Result.new(stdout: read(paths["out"]), stderr: read(paths["err"]),
      exitstatus: (Integer(File.read(paths["status"])) unless timed_out), timed_out: timed_out)
  end

  def self.read(path) = File.exist?(path) ? File.read(path) : ""

  def self.kill_group(pid_path)
    return unless File.exist?(pid_path)
    Process.kill("KILL", -Integer(File.read(pid_path)))
  rescue Errno::ESRCH
    nil
  end
end
