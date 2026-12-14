require "spec_helper"
require "rbconfig"

RSpec.describe OrphanSpawn do
  let(:lib) { File.join(PROJECT_ROOT, "lib") }

  it "runs the command adopted by init or a subreaper, so rspec and whatever ran it are not its ancestors" do
    result = described_class.capture(["/bin/sh", "-c", "ps -o ppid= -p $PPID; echo err >&2; exit 3"], timeout: 20)

    expect(result.timed_out).to be(false), result.stderr
    expect(result.stdout.strip).to match(/\A\d+\z/)
    expect(result.stdout.strip).not_to eq(Process.pid.to_s)
    expect(result.stderr).to eq("err\n")
    expect(result.exitstatus).to eq(3)
  end

  it "finds no agent ancestor without argv0, and the fake agent with argv0 claude" do
    script = 'require "workspace"; holder = Workspace::LockHolder.new(env: {}).current; print(holder ? Process.ppid == holder[:pid] : "none")'
    argv = [RbConfig.ruby, "-I", lib, "-e", script]

    plain = described_class.capture(argv, env: {"TMUX_PANE" => nil}, timeout: 30)
    agent = described_class.capture(argv, env: {"TMUX_PANE" => nil}, argv0: "claude", timeout: 30)

    expect([plain.exitstatus, plain.stdout]).to eq([0, "none"]), plain.stderr
    expect([agent.exitstatus, agent.stdout]).to eq([0, "true"]), agent.stderr
  end

  it "drops TMUX_PANE and CLAUDE variables unless the caller passes them" do
    argv = ["/bin/sh", "-c", 'echo "${TMUX_PANE-absent}/${CLAUDECODE-absent}"']
    saved = ENV.to_h.slice("TMUX_PANE", "CLAUDECODE")
    ENV["TMUX_PANE"] = "%9"
    ENV["CLAUDECODE"] = "1"

    plain = described_class.capture(argv, timeout: 20)
    passed = described_class.capture(argv, env: {"TMUX_PANE" => "%3"}, timeout: 20)

    expect(plain.stdout).to eq("absent/absent\n")
    expect(passed.stdout).to eq("%3/absent\n")
  ensure
    %w[TMUX_PANE CLAUDECODE].each { |key| saved.key?(key) ? ENV[key] = saved[key] : ENV.delete(key) }
  end

  it "kills a command that outlives its timeout and says it timed out" do
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = described_class.capture(["/bin/sh", "-c", "echo $$; sleep 30"], timeout: 1)

    expect(result.timed_out).to be(true)
    expect(result.exitstatus).to be_nil
    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 10
    pid = Integer(result.stdout.strip)
    gone = 50.times.any? do
      Process.kill(0, pid)
      sleep 0.05
      false
    rescue Errno::ESRCH
      true
    end
    expect(gone).to be(true)
  end
end
