require "spec_helper"
require "tmpdir"
require "stringio"

RSpec.describe Workspace::AgentdSelfReplace do
  let(:tmpdir) { Dir.mktmpdir }
  let(:installed) { {version: "2.0.0"} }
  let(:busy) { [] }
  let(:known) { true }
  let(:spawned) { [] }
  let(:monotonic) { [1000.0] }
  let(:wall) { [Time.utc(2026, 12, 15, 12, 0, 0)] }
  let(:output) { StringIO.new }
  let(:events) { [] }
  let(:event_log) do
    seen = events
    Class.new { define_method(:record) { |**kw| seen << kw } }.new
  end
  let(:source) { Struct.new(:executable).new("/opt/homebrew/opt/workspace/libexec/bin/workspace") }
  let(:detacher) do
    seen = spawned
    ->(argv, log_path:, chdir: nil) { seen << [argv, log_path, chdir] }
  end

  after { FileUtils.remove_entry(tmpdir) }

  def build(**overrides)
    state = installed
    busy_now = -> { busy }
    described_class.new(workspace: "myapp", installed_version: -> { state[:version] }, running_version: "1.0.0",
      busy_reasons: busy_now, project_known: ->(_name) { known }, source: source, detacher: detacher, ruby: "/usr/bin/ruby", ruby_exists: ->(_path) { true }, chdir: "/home/me",
      log_path: File.join(tmpdir, "workspace-myapp.log"), attempts_dir: File.join(tmpdir, "agentd-self-replace"),
      event_log: event_log, clock: -> { monotonic[0] }, now: -> { wall[0] }, output: output, **overrides)
  end

  def advance(seconds)
    monotonic[0] += seconds
    wall[0] += seconds
  end

  let(:restart_argv) { ["/usr/bin/ruby", "/opt/homebrew/opt/workspace/libexec/bin/workspace", "agentd", "--ensure", "--name", "myapp"] }

  it "does nothing while the installed version is the running one" do
    installed[:version] = "1.0.0"

    expect(build.tick).to be(false)
    expect(spawned).to be_empty
  end

  it "does nothing when the installed version can't be read" do
    installed[:version] = nil

    expect(build.tick).to be(false)
    expect(spawned).to be_empty
  end

  it "starts one detached restart from the stable program when stale and idle" do
    expect(build.tick).to be(true)

    expect(spawned).to eq([[restart_argv, File.join(tmpdir, "workspace-myapp.log"), "/home/me"]])
    expect(output.string).to include("daemon_self_replace myapp 1.0.0 -> 2.0.0")
    expect(events).to eq([{type: "daemon_self_replace", project: "myapp",
                           data: {"workspace" => "myapp", "old_version" => "1.0.0", "new_version" => "2.0.0", "pid" => Process.pid}}])
  end

  it "runs the stable program by itself when the Ruby that started the daemon is gone" do
    build(ruby_exists: ->(path) { path != "/usr/bin/ruby" }).tick

    expect(spawned.first.first).to eq(restart_argv.drop(1))
  end

  it "holds a spawn that raises to the retry interval, in memory and in the attempt file" do
    failing = [true]
    seen = spawned
    broken = ->(argv, log_path:, chdir:) { failing[0] ? raise(Errno::ENOENT, "ruby") : seen << [argv, log_path, chdir] }
    replacer = build(detacher: broken)

    expect(replacer.tick).to be(false)
    expect(output.string).to include("daemon_self_replace myapp failed: Errno::ENOENT")
    expect(JSON.parse(File.read(File.join(tmpdir, "agentd-self-replace", "myapp.json")))["version"]).to eq("2.0.0")

    advance(Workspace::AgentdSelfReplace::CHECK_EVERY + 1)
    expect(replacer.tick).to be(false)
    expect(build(detacher: broken).tick).to be(false)
    expect(spawned).to be_empty

    failing[0] = false
    advance(Workspace::AgentdSelfReplace::RETRY_AFTER)
    expect(replacer.tick).to be(true)
  end

  it "records the attempt with the installed version" do
    build.tick

    stored = JSON.parse(File.read(File.join(tmpdir, "agentd-self-replace", "myapp.json")))
    expect(stored).to eq("version" => "2.0.0", "at" => "2026-12-15T12:00:00Z")
  end

  it "waits while the daemon is busy, then replaces it on a later idle tick" do
    replacer = build
    busy.replace(["typing"])

    expect(replacer.tick).to be(false)
    expect(spawned).to be_empty

    busy.clear
    advance(60)

    expect(replacer.tick).to be(true)
    expect(spawned.size).to eq(1)
  end

  it "checks at most once a minute" do
    replacer = build
    busy.replace(["answering"])
    replacer.tick
    busy.clear
    advance(59)

    expect(replacer.tick).to be(false)
    expect(spawned).to be_empty
  end

  it "does nothing without a project config" do
    expect(build(project_known: ->(_name) { false }).tick).to be(false)
    expect(spawned).to be_empty
  end

  it "does not try again for the same installed version within 10 minutes, even after the restart" do
    build.tick
    advance(9 * 60)

    expect(build.tick).to be(false)
    expect(spawned.size).to eq(1)
  end

  it "tries again for the same installed version after 10 minutes" do
    build.tick
    advance(10 * 60)

    expect(build.tick).to be(true)
    expect(spawned.size).to eq(2)
  end

  it "tries at once for a newer installed version" do
    build.tick
    installed[:version] = "2.0.1"
    advance(60)

    expect(build.tick).to be(true)
    expect(spawned.last[0]).to eq(restart_argv)
  end

  it "does not spawn again within 10 minutes when recording the attempt keeps failing" do
    blocker = File.join(tmpdir, "blocker")
    File.write(blocker, "")
    replacer = build(attempts_dir: File.join(blocker, "attempts"))

    expect(replacer.tick).to be(true)
    expect(spawned.size).to eq(1)
    expect(output.string).to include("daemon_self_replace myapp could not record the attempt")
    expect(output.string).to include("daemon_self_replace myapp 1.0.0 -> 2.0.0")
    expect(events.size).to eq(1)

    advance(9 * 60)
    expect(replacer.tick).to be(false)
    expect(spawned.size).to eq(1)

    advance(60)
    replacer.tick
    expect(spawned.size).to eq(2)
  end

  it "treats an attempt file dated in the future as no block" do
    FileUtils.mkdir_p(File.join(tmpdir, "agentd-self-replace"))
    File.write(File.join(tmpdir, "agentd-self-replace", "myapp.json"),
      JSON.generate({"version" => "2.0.0", "at" => "2026-12-16T12:00:00Z"}))

    expect(build.tick).to be(true)
    expect(spawned.size).to eq(1)
  end

  it "treats an in-memory attempt dated in the future as no block" do
    replacer = build
    replacer.tick
    wall[0] -= 3600
    advance(60)

    expect(replacer.tick).to be(true)
    expect(spawned.size).to eq(2)
  end

  it "logs once and never raises when the stable program can't be named" do
    error = Workspace::Error.new("/x is a linked git worktree", code: "sweep_source_worktree")
    raising = Class.new { define_method(:executable) { raise error } }.new
    replacer = build(source: raising)

    expect(replacer.tick).to be(false)
    advance(60)
    expect(replacer.tick).to be(false)

    expect(spawned).to be_empty
    expect(output.string.scan("linked git worktree").size).to eq(1)
  end

  it "never raises when the version read does" do
    expect(build(installed_version: -> { raise IOError, "gone" }).tick).to be(false)
  end

  it "ignores an unreadable attempt file" do
    FileUtils.mkdir_p(File.join(tmpdir, "agentd-self-replace"))
    File.write(File.join(tmpdir, "agentd-self-replace", "myapp.json"), "{not json")

    expect(build.tick).to be(true)
  end
end
