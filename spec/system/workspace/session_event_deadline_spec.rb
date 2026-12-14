require "spec_helper"
require "open3"
require "rbconfig"
require "tmpdir"
require "json"

# A real `session-event` process, in a throwaway HOME, blocked on a lock file this process holds.
# The runner is `bin/workspace`'s own call with a deadline whose sleep runs 20 times as fast, so the
# 20 second limit passes in 1 second (4 times as fast, in 5, where the hook also waits for real); the
# real `exit!` ends the process.
RSpec.describe "workspace session-event deadline" do
  let(:entry_script) do
    <<~RUBY
      require "workspace/cli/session_event_entry"
      require "workspace/cli/hook_deadline"
      deadline = Workspace::CLI::HookDeadline.new(sleeper: ->(seconds) { sleep(seconds / Float(ENV.fetch("SPEED"))) })
      exit Workspace::CLI::SessionEventEntry.run(ARGV, stdin: $stdin, stdout: $stdout, stderr: $stderr, env: ENV, deadline: deadline)
    RUBY
  end

  around do |example|
    Dir.mktmpdir("wsd", "/tmp") do |dir|
      @home = File.realpath(dir)
      @work = File.join(@home, "work")
      @bin = File.join(@home, "bin")
      FileUtils.mkdir_p([@work, @bin])
      write_fake_tmux
      example.run
    end
  end

  def state_dir = File.join(@home, "state", "workspace")

  def write_fake_tmux
    path = File.join(@bin, "tmux")
    File.write(path, <<~'SH')
      #!/bin/sh
      for a in "$@"; do last="$a"; done
      case "$last" in
        '#{session_name}') echo proj ;;
        '#{pid}') echo 4242 ;;
        '#{pane_pid}') echo "$FAKE_PANE_PID" ;;
      esac
      exit 0
    SH
    File.chmod(0o755, path)
  end

  def env(speed: 20, pane_pid: nil)
    {"PATH" => "#{@bin}:#{ENV.fetch("PATH")}", "HOME" => @home, "TMUX_PANE" => "%1", "SPEED" => speed.to_s, "FAKE_PANE_PID" => pane_pid.to_s,
     "XDG_STATE_HOME" => File.join(@home, "state"), "XDG_CONFIG_HOME" => File.join(@home, ".config")}
  end

  # The edit lock's directory for @work, as the hook resolves it.
  def lock_namespace_dir
    saved = %w[HOME XDG_STATE_HOME XDG_CONFIG_HOME].to_h { |key| [key, ENV[key]] }
    ENV.update(env.slice(*saved.keys))
    lineage = Workspace::WorkspaceLineage.new(rev_parse: ->(*) {})
    Workspace::LockNamespace.new(config: Workspace::Config.new, lineage: lineage).resolve(cwd: @work)[:dir]
  ensure
    saved.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
  end

  # Holds the lock file while the hook runs; lets it go after 20 seconds so a hook with no deadline
  # fails the example instead of hanging it.
  def session_event_while_locked(path, payload, **env_options)
    FileUtils.mkdir_p(File.dirname(path))
    File.open(path, File::RDWR | File::CREAT, 0o600) do |file|
      file.flock(File::LOCK_EX)
      release = Thread.new do
        sleep 20
        file.flock(File::LOCK_UN)
      end
      Open3.capture3(env(**env_options), RbConfig.ruby, "-I", File.join(PROJECT_ROOT, "lib"), "-e", entry_script, "--", "session-event",
        stdin_data: JSON.generate({"session_id" => "s1", "cwd" => @work}.merge(payload)), unsetenv_others: true, chdir: @work)
    ensure
      release&.kill
      release&.join
    end
  end

  it "ends a PreToolUse blocked on the edit lock's store with exit 0, letting the call through" do
    dir = lock_namespace_dir
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, "locks.json"), JSON.generate("edit" => {"holder" => {"kind" => "agent", "pid" => Process.pid}, "queue" => []}))

    out, err, status = session_event_while_locked(File.join(dir, "locks.lock"),
      {"hook_event_name" => "PreToolUse", "tool_name" => "Edit", "tool_input" => {"file_path" => File.join(@work, "a.rb")}})

    expect([out, err, status.exitstatus])
      .to eq(["", "workspace session-event: gave up after 20 seconds; the agent goes on without this hook\n", 0])
  end

  it "still exits 2 with the deny when the audit log's lock is held after the edit lock's deny is decided" do
    agent = File.join(@bin, "claude")
    File.symlink("/bin/sleep", agent)
    agent_pid = Process.spawn(agent, "60")
    dir = lock_namespace_dir
    started = Workspace::LockHolder.new.start_time(Process.pid)
    identity = {kind: "agent", pid: Process.pid, started: started, pane: "%9", worktree: @work}
    store = Workspace::LockStore.new(dir: dir, liveness: Workspace::LockHolder.new)
    expect(store.acquire("edit", identity: identity, waiter_pid: Process.pid, waiter_started: started, task: "PROJ-1")[:status]).to eq(:acquired)
    File.write(File.join(dir, "locks.jsonl"), "#{"x" * Workspace::LockAuditLog::DEFAULT_ROTATE_BYTES}\n")

    out, err, status = session_event_while_locked(File.join(dir, "locks.jsonl.lock"),
      {"hook_event_name" => "PreToolUse", "tool_name" => "Edit", "tool_input" => {"file_path" => File.join(@work, "a.rb")}},
      speed: 4, pane_pid: agent_pid)

    expect([out, err, status.exitstatus])
      .to eq(["", "Workspace edit lock held by %9 (PROJ-1). Run: workspace lock acquire edit --wait\n", 2])
  ensure
    if agent_pid
      Process.kill("KILL", agent_pid)
      Process.wait(agent_pid)
    end
  end

  it "ends a SessionEnd blocked on the pane bindings' lock with exit 0 at its shorter limit" do
    bindings = File.join(state_dir, "bindings.json")
    FileUtils.mkdir_p(state_dir)
    File.write(bindings, JSON.generate("%1" => {"kind" => "reflection", "id" => "wr_1", "session" => "proj", "server_pid" => "4242", "workspace" => "proj", "pane_id" => "%1"}))

    out, err, status = session_event_while_locked("#{bindings}.lock", {"hook_event_name" => "SessionEnd", "reason" => "other"})

    expect([out, err, status.exitstatus])
      .to eq(["", "workspace session-event: gave up after 8 seconds; the agent goes on without this hook\n", 0])
  end
end
