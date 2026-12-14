require "spec_helper"
require "fileutils"
require "json"
require "open3"
require "tmpdir"

# Runs a copy of the script in a throwaway repository over a stub suite; the real suite never starts.
RSpec.describe "script/side-by-side-specs" do
  stub_suite = <<~'RUBY'
    mode, shared = ARGV
    side = File.basename(Dir.pwd)
    mark = ->(name) { File.write(File.join(shared, name), Process.pid.to_s) }
    wait_for = lambda do |name, seconds|
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
      until (found = File.exist?(File.join(shared, name))) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.02
      end
      found
    end
    other = (side == "a") ? "b" : "a"
    pass = -> { puts "1 example, 0 failures" }
    failed = lambda do
      puts "1 example, 1 failure", "", "Failed examples:", "", "rspec ./spec/company_spec.rb:3 # fails"
      exit 1
    end
    mark.call("started-#{side}")

    case mode
    when "pass" then pass.call
    when "overlap" then wait_for.call("started-#{other}", 20) ? pass.call : failed.call
    when "company"
      mark.call("here-#{side}")
      # The run alone comes first and leaves its mark, so only the pair waits long for the other suite.
      company = wait_for.call("here-#{other}", File.exist?(File.join(shared, "alone-done")) ? 15 : 1)
      mark.call(company ? "met-#{side}" : "alone-done")
      wait_for.call("met-#{other}", 15) if company
      File.delete(File.join(shared, "here-#{side}"))
      company ? failed.call : pass.call
    when "silent" then puts "no summary here"
    when "env"
      File.write(File.join(shared, "env"), ENV.values_at("TEST_ENV_NUMBER", "GIT_DIR", "BUNDLE_GEMFILE", "RUBYOPT", "SPEC_OPTS").inspect)
      pass.call
    when "hang"
      mark.call("child-#{side}-#{spawn("sleep", "300")}")
      mark.call("hanging-#{side}")
      sleep 300
    when "orphan"
      mark.call("child-#{side}-#{spawn("sleep", "300")}")
      pass.call
    end
  RUBY

  let(:dir) { File.realpath(Dir.mktmpdir) }
  let(:repo) { File.join(dir, "repo") }
  let(:shared) { File.join(dir, "shared") }
  let(:results) { File.join(dir, "out") }
  let(:script) { File.join(repo, "script", "side-by-side-specs") }

  before do
    FileUtils.mkdir_p([File.join(repo, "script"), shared])
    FileUtils.cp(File.join(PROJECT_ROOT, "script", "side-by-side-specs"), script)
    File.write(File.join(repo, "stub.rb"), stub_suite)
    git("init", "-q", "-b", "main")
    git("add", "-A")
    git("-c", "user.name=T", "-c", "user.email=t@example.com", "commit", "-q", "-m", "stub")
  end

  after do
    child_pids.each do |pid|
      Process.kill("KILL", pid)
    rescue Errno::ESRCH
      nil
    end
    FileUtils.remove_entry(dir)
  end

  def git(*args)
    out, status = Open3.capture2e({"GIT_DIR" => nil, "GIT_WORK_TREE" => nil, "GIT_INDEX_FILE" => nil}, "git", "-C", repo, *args)
    raise out unless status.success?
    out
  end

  def child_pids = Dir.glob(File.join(shared, "child-*")).map { |path| path[/\d+\z/].to_i }

  def arguments(*options, mode:) = [RbConfig.ruby, script, "--out", results, *options, "--", RbConfig.ruby, "stub.rb", mode, shared]

  def run_script(*options, mode:, env: {})
    out, err, status = Open3.capture3(env, *arguments(*options, mode: mode))
    [out, err, status.exitstatus]
  end

  def records = File.readlines(File.join(results, "runs.jsonl")).map { |line| JSON.parse(line) }

  def repo_state = [git("worktree", "list", "--porcelain"), git("rev-parse", "HEAD"), git("status", "--porcelain"), git("branch", "--list")]

  def worktree_paths(err) = err.scan(%r{/\S+/sbs-\h+/[ab]\b}).uniq

  def alive?(pid)
    Process.kill(0, pid)
    true
  rescue Errno::ESRCH
    false
  end

  def wait_until(seconds = 20)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    until (result = yield)
      raise "gave up waiting" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.02
    end
    result
  end

  # TERM, then KILL for a script that has not ended after the given seconds.
  def terminate(pid, seconds = 30)
    Process.kill("TERM", pid)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    loop do
      _, status = Process.wait2(pid, Process::WNOHANG)
      return status if status
      break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      sleep 0.02
    end
    Process.kill("KILL", pid)
    Process.wait2(pid).last
  end

  # Puts a git before the real one on the PATH that runs the given sh `case` arms over its arguments first.
  def shimmed_git(arms)
    bin = File.join(dir, "bin")
    FileUtils.mkdir_p(bin)
    real = ENV["PATH"].split(":").map { |path| File.join(path, "git") }.find { |path| File.executable?(path) }
    File.write(File.join(bin, "git"), "#!/bin/sh\ncase \"$*\" in\n#{arms}\nesac\nexec #{real} \"$@\"\n")
    FileUtils.chmod(0o755, File.join(bin, "git"))
    {"PATH" => "#{bin}:#{ENV["PATH"]}"}
  end

  def expect_nothing_left(err, before)
    paths = worktree_paths(err)
    expect(paths.size).to eq(2)
    expect(paths.map { |path| File.dirname(path) }.uniq.select { |path| File.exist?(path) }).to eq([])
    expect(repo_state).to eq(before)
  end

  it "runs the two suites of a pair at the same time and leaves the repository as it was" do
    before = repo_state
    out, err, code = run_script("--alone", "0", "--pairs", "1", mode: "overlap")
    expect(code).to eq(0), out + err
    expect(out).to include("side by side: 1 pairs, 1 finished, 1 passed", "failed only side by side: none")
    expect(records.map { |r| r.values_at("kind", "number", "side", "exit_status", "timed_out") }).to eq([["pair", 1, "a", 0, false], ["pair", 1, "b", 0, false]])
    expect_nothing_left(err, before)
  end

  it "ends the suites, records nothing and cleans up after TERM" do
    before = repo_state
    err_file = File.join(dir, "err")
    pid = Process.spawn(*arguments("--alone", "0", "--pairs", "1", mode: "hang"), out: File::NULL, err: err_file)
    begin
      wait_until { %w[a b].all? { |side| File.exist?(File.join(shared, "hanging-#{side}")) } }
    ensure
      status = terminate(pid)
    end
    expect(status.exitstatus).to eq(1)
    stubs = %w[a b].map { |side| File.read(File.join(shared, "started-#{side}")).to_i }
    expect(child_pids.size).to eq(2)
    expect((stubs + child_pids).select { |id| alive?(id) }).to eq([])
    expect(File.exist?(File.join(results, "runs.jsonl"))).to be(false)
    expect_nothing_left(File.read(err_file), before)
  end

  it "reports a suite that fails only in company as failing only side by side" do
    out, err, code = run_script("--alone", "1", "--pairs", "1", "--json", mode: "company")
    expect(code).to eq(1), out + err
    section = JSON.parse(out)["sections"].first
    expect(section["alone"]).to include("finished" => 1, "passed" => 1)
    expect(section["pairs"]).to include("finished" => 1, "passed" => 0)
    expect(section["only_side_by_side"]).to eq(["./spec/company_spec.rb"])
  end

  it "does not take a suite without a summary for a pass" do
    out, _, code = run_script("--alone", "1", "--pairs", "0", mode: "silent")
    expect(code).to eq(1)
    expect(out).to include("alone: 1 runs, 0 finished, 0 passed", "did not finish: no summary, exit 0")
  end

  it "stops a suite that runs past its time limit, children and all, and records it as timed out" do
    before = repo_state
    out, err, code = run_script("--alone", "1", "--pairs", "0", "--timeout", "10s", mode: "hang")
    expect(code).to eq(1)
    expect(out).to include("did not finish: timed out")
    expect(records.first).to include("timed_out" => true)
    expect(child_pids.size).to eq(1)
    expect(child_pids.select { |pid| alive?(pid) }).to eq([])
    expect_nothing_left(err, before)
  end

  it "ends what a finished suite left running in its group" do
    out, err, code = run_script("--alone", "1", "--pairs", "0", mode: "orphan")
    expect(code).to eq(0), out + err
    expect(child_pids.size).to eq(1)
    expect(child_pids.select { |pid| alive?(pid) }).to eq([])
  end

  it "hides the caller's TEST_ENV_NUMBER, GIT_*, BUNDLE_GEMFILE, RUBYOPT and SPEC_OPTS from the suite" do
    env = {"TEST_ENV_NUMBER" => "2", "GIT_DIR" => "/nowhere", "SPEC_OPTS" => "--fail-fast",
           "BUNDLE_GEMFILE" => File.join(PROJECT_ROOT, "Gemfile"), "RUBYOPT" => "-W0"}
    out, err, code = run_script("--alone", "1", "--pairs", "0", mode: "env", env: env)
    expect(code).to eq(0), out + err
    expect(File.read(File.join(shared, "env"))).to eq("[nil, nil, nil, nil, nil]")
  end

  it "adds to the record on a second call, and starts nothing for --report" do
    run_script("--alone", "1", "--pairs", "1", mode: "pass")
    run_script("--alone", "0", "--pairs", "1", mode: "pass")
    expect(records.map { |r| r.values_at("kind", "number") }).to eq([["alone", 1], ["pair", 1], ["pair", 1], ["pair", 2], ["pair", 2]])
    FileUtils.rm_f(Dir.glob(File.join(shared, "*")))

    out, err, status = Open3.capture3(RbConfig.ruby, script, "--report", "--out", results)
    expect([err, status.exitstatus]).to eq(["", 0])
    expect(out).to include("side by side: 2 pairs, 2 finished, 2 passed")
    expect(records.size).to eq(5)
    expect(Dir.children(shared)).to eq([])
  end

  it "cleans up when a worktree can't be made" do
    before = repo_state
    env = shimmed_git("*'worktree add'*/b\\ *) echo no room; exit 1;;")
    _, err, code = run_script("--alone", "1", "--pairs", "0", mode: "pass", env: env)
    expect(code).to eq(1)
    expect(err).to include("could not make the worktree", "no room")
    expect(Dir.children(shared)).to eq([])
    expect_nothing_left(err, before)
  end

  it "keeps the finished run but is not ok when TERM comes while it cleans up" do
    before = repo_state
    env = shimmed_git("*'worktree remove'*/a) kill -TERM $PPID;;")
    out, err, code = run_script("--alone", "1", "--pairs", "0", "--json", mode: "pass", env: env)
    expect(code).to eq(1), out + err
    document = JSON.parse(out)
    expect(document).to include("ok" => false, "cut_short" => true)
    expect(document["sections"].first["alone"]).to include("finished" => 1, "passed" => 1)
    expect_nothing_left(err, before)
  end

  it "cleans up when the command can't be started" do
    before = repo_state
    _, err, status = Open3.capture3(RbConfig.ruby, script, "--out", results, "--", "/nowhere/suite")
    expect(status.exitstatus).to eq(1)
    expect(err).to include("/nowhere/suite")
    expect_nothing_left(err, before)
  end

  it "refuses a commit that does not exist, with exit 2, and makes nothing" do
    _, err, code = run_script("--commit", "nope", mode: "pass")
    expect(code).to eq(2)
    expect(err).to include("--commit nope: no such commit")
    expect(File.exist?(results)).to be(false)
  end
end
