require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::Commands::EnsureAgent do
  let(:tmpdir) { Dir.mktmpdir }
  let(:lock_path) { File.join(tmpdir, "workspace-myapp.lock") }
  let(:log_path) { File.join(tmpdir, "workspace-myapp.log") }
  let(:error_output) { StringIO.new }
  let(:pipeline_config) { double("pipeline_config", stages_for: nil, literal_sentinel_warnings: []) }
  # Answers like a socket: false until a spawned daemon has "bound" it.
  let(:daemon_up) { [false] }
  let(:config) do
    instance_double(Workspace::Config, agent_lock_path: lock_path, agent_log_path: log_path).tap do |c|
      allow(c).to receive(:agent_running?) { daemon_up[0] }
    end
  end
  let(:spawns) { Queue.new }
  let(:spawner) do
    ->(name, wc_socket, path) {
      spawns << [name, wc_socket, path]
      daemon_up[0] = true
    }
  end
  let(:now) { [0.0] }
  let(:sleeper) { ->(seconds) { now[0] += seconds } }

  def build(**overrides)
    described_class.new(config: config, pipeline_config: pipeline_config, spawner: spawner, sleeper: sleeper,
      clock: -> { now[0] }, error_output: error_output, **overrides)
  end

  after { FileUtils.remove_entry(tmpdir) }

  it "starts a daemon when none answers and reports it started" do
    result = build.call(name: "myapp")

    expect(result.status).to eq(:started)
    expect(result).to be_ok
    expect(spawns.size).to eq(1)
    expect(spawns.pop).to eq(["myapp", nil, log_path])
  end

  it "rotates a large log before it spawns" do
    File.write(log_path, "x" * 20)
    seen = []
    spawn_check = ->(name, wc_socket, path) {
      seen << [File.exist?(log_path), File.read("#{log_path}.1")]
      spawner.call(name, wc_socket, path)
    }

    build(spawner: spawn_check, agentd_log: Workspace::AgentdLog.new(max_bytes: 10)).call(name: "myapp")

    expect(seen).to eq([[false, "x" * 20]])
  end

  it "leaves a log under the limit in place" do
    File.write(log_path, "x")

    build(agentd_log: Workspace::AgentdLog.new(max_bytes: 10)).call(name: "myapp")

    expect(File.read(log_path)).to eq("x")
    expect(File.exist?("#{log_path}.1")).to be(false)
  end

  it "passes --wc-socket through to the spawner" do
    build.call(name: "myapp", wc_socket: "/tmp/wc.sock")

    expect(spawns.pop).to eq(["myapp", "/tmp/wc.sock", log_path])
  end

  it "does nothing when a daemon already answers" do
    daemon_up[0] = true

    result = build.call(name: "myapp")

    expect(result.status).to eq(:running)
    expect(spawns).to be_empty
  end

  it "treats a leftover socket file with nothing answering as not running" do
    File.write(File.join(tmpdir, "workspace-myapp.sock"), "")

    expect(build.call(name: "myapp").status).to eq(:started)
    expect(spawns.size).to eq(1)
  end

  it "reports failure when checking for the daemon raises" do
    allow(config).to receive(:agent_running?).and_raise(Workspace::Error, "socket dir is too deep")

    result = build.call(name: "myapp")

    expect(result.status).to eq(:failed)
    expect(result.detail).to eq("socket dir is too deep")
  end

  it "is a no-op when called again after starting" do
    ensurer = build
    ensurer.call(name: "myapp")
    second = ensurer.call(name: "myapp")

    expect(second.status).to eq(:running)
    expect(spawns.size).to eq(1)
  end

  it "starts one daemon when callers race" do
    slow_spawner = lambda do |name, wc_socket, path|
      sleep 0.05
      spawner.call(name, wc_socket, path)
    end
    ensurers = Array.new(4) { build(spawner: slow_spawner, sleeper: ->(_) { sleep 0.01 }, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }) }

    results = ensurers.map { |e| Thread.new { e.call(name: "myapp") } }.map(&:value)

    expect(spawns.size).to eq(1)
    expect(results.map(&:status).sort).to eq(%i[running running running started])
  end

  it "reports failure when the daemon never answers" do
    never = ->(*) { spawns << :spawned }

    result = build(spawner: never, timeout: 2).call(name: "myapp")

    expect(result.status).to eq(:failed)
    expect(result.detail).to eq("it did not answer within 2s; see #{log_path}")
    expect(result).not_to be_ok
  end

  it "reports failure when the spawn raises" do
    broken = ->(*) { raise Errno::ENOENT, "workspace" }

    result = build(spawner: broken).call(name: "myapp")

    expect(result.status).to eq(:failed)
    expect(result.detail).to include("No such file or directory")
  end

  it "releases its lock after a failure so a later call can try again" do
    broken = ->(*) { raise Errno::ENOENT, "workspace" }
    build(spawner: broken).call(name: "myapp")

    expect(build.call(name: "myapp").status).to eq(:started)
  end

  it "reports failure when the lock file can't be opened" do
    allow(config).to receive(:agent_lock_path).and_return(File.join(tmpdir, "missing", "x.lock"))

    expect(build.call(name: "myapp").status).to eq(:failed)
    expect(spawns).to be_empty
  end

  it "warns and spawns nothing when the pipeline config is invalid" do
    allow(pipeline_config).to receive(:stages_for).and_raise(Workspace::Error, "must be greater than 0")

    result = build.call(name: "myapp")

    expect(result.status).to eq(:invalid_config)
    expect(spawns).to be_empty
    expect(error_output.string).to include("myapp's pipeline config is invalid (must be greater than 0)")
    expect(error_output.string).to include(log_path)
  end

  it "warns about a bare completion sentinel but still starts" do
    allow(pipeline_config).to receive(:literal_sentinel_warnings).with("myapp").and_return(["names the bare WORKSPACE_DONE: marker"])

    expect(build.call(name: "myapp").status).to eq(:started)
    expect(error_output.string).to include("Warning: names the bare WORKSPACE_DONE: marker")
  end

  describe "renaming a mixed-case workspace" do
    let(:migrations) { [] }
    let(:migration_result) { Workspace::NameMigration::Result.new(name: "myapp", from: "MyApp", renamed: [], warnings: ["MyApp: state not renamed (taken)"]) }
    let(:name_migration) do
      double("name_migration").tap do |migration|
        allow(migration).to receive(:lock_path) { |name| config.agent_lock_path(name.downcase) }
        allow(migration).to receive(:call) do |name|
          lock_free = File.open(lock_path, File::RDWR) { |file| file.flock(File::LOCK_EX | File::LOCK_NB) }
          migrations << [name, lock_free]
          migration_result
        end
      end
    end

    it "renames under the startup lock, then starts the daemon under the lowercase name" do
      result = build(name_migration: name_migration).call(name: "MyApp")

      expect(result.status).to eq(:started)
      expect(migrations).to eq([["MyApp", false]])
      expect(spawns.pop).to eq(["myapp", nil, log_path])
    end

    it "renames nothing while a daemon answers" do
      daemon_up[0] = true

      build(name_migration: name_migration).call(name: "MyApp")

      expect(migrations).to be_empty
    end

    it "keys the startup lock on the lowercase name, so every spelling shares it" do
      build(name_migration: name_migration).call(name: "MyApp")

      expect(config).to have_received(:agent_lock_path).with("myapp")
      expect(config).not_to have_received(:agent_lock_path).with("MyApp")
    end
  end

  describe "replacing a stale daemon" do
    let(:events) { [] }
    let(:lock_free_at_stop) { [] }
    let(:install_root) do
      File.join(tmpdir, "install").tap do |root|
        FileUtils.mkdir_p(File.join(root, "lib", "workspace"))
        File.write(File.join(root, "lib", "workspace", "version.rb"), "module Workspace\n  VERSION = \"0.255.0\"\nend\n")
      end
    end
    let(:installed_version) { Workspace::InstalledVersion.new(root: install_root) }
    let(:version_reply) { {version: "0.229.0", busy: false, busy_reasons: []} }
    let(:new_daemon_reply) { {version: "0.255.0", busy: false, busy_reasons: []} }
    let(:version_client) do
      double("version_client").tap do |client|
        allow(client).to receive(:version_info) { (events.any? { |event| event.first == :spawn }) ? new_daemon_reply : version_reply }
      end
    end
    let(:holder_args) { "ruby /opt/workspace/bin/workspace agentd --name myapp --wc-socket /tmp/wc.sock" }
    let(:process_tree) do
      double("process_tree").tap do |tree|
        allow(tree).to receive(:snapshot) { double("snapshot", find: {pid: 4242, args: holder_args}) }
      end
    end
    let(:signaller) do
      lambda do |signal, pid|
        raise Errno::ESRCH if signal == 0 && !daemon_up[0]
        next if signal == 0

        events << [:signal, signal, pid]
        lock_free_at_stop << File.open(lock_path, File::RDWR) { |file| file.flock(File::LOCK_EX | File::LOCK_NB) }
        daemon_up[0] = false
      end
    end
    let(:stopper) do
      Workspace::AgentDaemonStopper.new(config: config, process_tree: process_tree, pid_finder: ->(_path) { [4242] },
        signaller: signaller, sleeper: sleeper, clock: -> { now[0] })
    end
    let(:recording_spawner) do
      lambda do |name, wc_socket, path|
        events << [:spawn, name, wc_socket, path]
        spawner.call(name, wc_socket, path)
      end
    end

    before do
      daemon_up[0] = true
      allow(config).to receive(:agent_socket_path).with("myapp").and_return(File.join(tmpdir, "workspace-myapp.sock"))
    end

    def ensurer(**overrides)
      build(spawner: recording_spawner, installed_version: installed_version, version_client: version_client, stopper: stopper, **overrides)
    end

    it "leaves a daemon on the installed version alone" do
      allow(version_client).to receive(:version_info).and_return({version: "0.255.0", busy: false, busy_reasons: []})

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:running)
      expect(result.notice("myapp")).to be_nil
      expect(events).to be_empty
    end

    it "stops a stale, idle daemon and starts one on its --wc-socket under the same lock" do
      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(events).to eq([[:signal, "TERM", 4242], [:spawn, "myapp", "/tmp/wc.sock", log_path]])
      expect(lock_free_at_stop).to eq([false])
      expect(result.status).to eq(:replaced)
      expect(result).to be_ok
      expect(result.detail).to eq("0.229.0 -> 0.255.0")
      expect(result.notice("myapp")).to eq("Restarted the agent daemon for myapp (0.229.0 -> 0.255.0)")
      expect(version_client).to have_received(:version_info).with("myapp", timeout: described_class::VERSION_TIMEOUT).twice
    end

    it "starts the new daemon on the --wc-socket it was given instead of the old one's" do
      ensurer.call(name: "myapp", wc_socket: "/tmp/other.sock", replace_stale: true)

      expect(events.last).to eq([:spawn, "myapp", "/tmp/other.sock", log_path])
    end

    it "reports the version the new daemon says it runs, not the installed one" do
      allow(version_client).to receive(:version_info) { (events.any? { |event| event.first == :spawn }) ? {version: "0.256.1", busy: false, busy_reasons: []} : version_reply }

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.new_version).to eq("0.256.1")
      expect(result.detail).to eq("0.229.0 -> 0.256.1")
      expect(result.notice("myapp")).to eq("Restarted the agent daemon for myapp (0.229.0 -> 0.256.1)")
    end

    it "falls back to the installed version when the new daemon does not answer its version" do
      allow(version_client).to receive(:version_info) do
        raise Workspace::AgentSnapshotClient::Unavailable.new("no answer", reason: :timeout) if events.any? { |event| event.first == :spawn }

        version_reply
      end

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:replaced)
      expect(result.detail).to eq("0.229.0 -> 0.255.0")
    end

    it "leaves a daemon whose version reply was malformed running" do
      allow(version_client).to receive(:version_info).and_return({version: nil, busy: false, busy_reasons: [], error: "malformed_reply"})

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:running)
      expect(events).to be_empty
    end

    it "starts a daemon without asking a version when none answers" do
      daemon_up[0] = false

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:started)
      expect(version_client).not_to have_received(:version_info)
      expect(events).to eq([[:spawn, "myapp", nil, log_path]])
    end

    it "leaves a daemon that answers its version request with an error other than unknown_type" do
      allow(version_client).to receive(:version_info).and_return({version: nil, busy: false, busy_reasons: [], error: "wrong_workspace"})

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:running)
      expect(result.notice("myapp")).to be_nil
      expect(events).to be_empty
    end

    it "leaves a stale daemon when the stopper refuses to stop it" do
      allow(stopper).to receive(:terminate).and_return(Struct.new(:status, :message).new(:refused, "pid 4242 changed owner"))

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:running)
      expect(result.notice("myapp")).to eq("Left the agent daemon for myapp on 0.229.0: pid 4242 changed owner")
      expect(events).to be_empty
    end

    it "leaves a stale daemon that says it is busy" do
      allow(version_client).to receive(:version_info).and_return({version: "0.229.0", busy: true, busy_reasons: ["restarting_agent"]})

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:running)
      expect(result.detail).to eq("left running: busy (restarting_agent)")
      expect(result.notice("myapp")).to eq("Left the agent daemon for myapp on 0.229.0: it is busy (restarting_agent)")
      expect(events).to be_empty
    end

    it "replaces a daemon too old to answer version, as stale and not busy" do
      allow(version_client).to receive(:version_info).and_return({version: nil, busy: false, busy_reasons: [], error: "unknown_type"})

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:replaced)
      expect(result.notice("myapp")).to eq("Restarted the agent daemon for myapp (an unknown version -> 0.255.0)")
      expect(events.map(&:first)).to eq(%i[signal spawn])
    end

    it "never asks the version without replace_stale" do
      result = ensurer.call(name: "myapp")

      expect(result.status).to eq(:running)
      expect(version_client).not_to have_received(:version_info)
      expect(events).to be_empty
    end

    it "never asks the version when replacement is not wired" do
      result = build(spawner: recording_spawner).call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:running)
      expect(events).to be_empty
    end

    it "leaves the daemon when the install's version can't be read" do
      FileUtils.rm(File.join(install_root, "lib", "workspace", "version.rb"))

      expect(ensurer.call(name: "myapp", replace_stale: true).status).to eq(:running)
      expect(events).to be_empty
    end

    it "leaves the daemon when its version reply does not come" do
      allow(version_client).to receive(:version_info).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("no answer", reason: :timeout))

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:running)
      expect(events).to be_empty
    end

    it "leaves the daemon when the socket's holder is not its agentd" do
      allow(process_tree).to receive(:snapshot).and_return(double("snapshot", find: {pid: 4242, args: "vim notes.md"}))

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:running)
      expect(result.notice("myapp")).to start_with("Left the agent daemon for myapp on 0.229.0: pid 4242 could not be confirmed")
      expect(events).to be_empty
    end

    it "leaves the daemon when no one process holds its socket" do
      stopper = Workspace::AgentDaemonStopper.new(config: config, process_tree: process_tree, pid_finder: ->(_path) { [4242, 4343] },
        signaller: signaller, sleeper: sleeper, clock: -> { now[0] })

      result = ensurer(stopper: stopper).call(name: "myapp", replace_stale: true)

      expect(result.notice("myapp")).to eq("Left the agent daemon for myapp on 0.229.0: can't tell which process holds its socket")
      expect(events).to be_empty
    end

    it "leaves the daemon when its --wc-socket can't be read back" do
      allow(process_tree).to receive(:snapshot).and_return(double("snapshot", find: {pid: 4242, args: "ruby workspace agentd --name myapp --wc-socket relative.sock"}))

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:running)
      expect(result.left_reason).to include("--wc-socket can't be read back")
      expect(events).to be_empty
    end

    it "fails without spawning when the stale daemon does not stop in time" do
      stubborn = ->(signal, pid) { events << [:signal, signal, pid] unless signal == 0 }
      stopper = Workspace::AgentDaemonStopper.new(config: config, process_tree: process_tree, pid_finder: ->(_path) { [4242] },
        signaller: stubborn, sleeper: sleeper, clock: -> { now[0] }, stop_timeout: 1)

      result = ensurer(stopper: stopper).call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:failed)
      expect(result.detail).to include("still running 1s after SIGTERM")
      expect(events.map(&:first)).to eq([:signal])
    end

    it "leaves a stale daemon running when its pipeline config is now invalid" do
      allow(pipeline_config).to receive(:stages_for).and_raise(Workspace::Error, "stage x is broken")

      result = ensurer.call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:running)
      expect(result.left_reason).to eq("its pipeline config is invalid (stage x is broken)")
      expect(events).to be_empty
      expect(spawns).to be_empty
    end

    it "fails and says the old daemon is gone when the new one does not answer in time" do
      silent = lambda do |name, wc_socket, path|
        events << [:spawn, name, wc_socket, path]
      end

      result = ensurer(spawner: silent).call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:failed)
      expect(result.detail).to start_with("stopped the old daemon (0.229.0) but the new one did not start: ")
      expect(events.map(&:first)).to eq(%i[signal spawn])
    end

    it "fails and says the old daemon is gone when the spawner raises" do
      broken = ->(_name, _wc_socket, _path) { raise Errno::ENOENT, "ruby" }

      result = ensurer(spawner: broken).call(name: "myapp", replace_stale: true)

      expect(result.status).to eq(:failed)
      expect(result.detail).to start_with("stopped the old daemon (0.229.0) but the new one did not start: ")
      expect(result.detail).to include("ruby")
    end
  end

  describe "default spawner" do
    it "starts the CLI's agentd detached, appending its output to the log file" do
      ensurer = described_class.new(config: config, pipeline_config: pipeline_config, sleeper: sleeper, clock: -> { now[0] }, error_output: error_output)
      allow(Process).to receive(:spawn).and_return(4242)
      allow(Process).to receive(:detach) { daemon_up[0] = true }

      ensurer.call(name: "myapp", wc_socket: "/tmp/wc.sock")

      expect(Process).to have_received(:spawn).with($PROGRAM_NAME, "agentd", "--name", "myapp", "--wc-socket", "/tmp/wc.sock",
        chdir: Dir.home, out: [log_path, "a"], err: [log_path, "a"], in: File::NULL)
      expect(Process).to have_received(:detach).with(4242)
    end

    it "leaves out --wc-socket when no socket is given" do
      ensurer = described_class.new(config: config, pipeline_config: pipeline_config, sleeper: sleeper, clock: -> { now[0] }, error_output: error_output)
      allow(Process).to receive(:spawn).and_return(4242)
      allow(Process).to receive(:detach) { daemon_up[0] = true }

      ensurer.call(name: "myapp")

      expect(Process).to have_received(:spawn).with($PROGRAM_NAME, "agentd", "--name", "myapp",
        chdir: Dir.home, out: [log_path, "a"], err: [log_path, "a"], in: File::NULL)
    end
  end
end
