RSpec.describe Workspace::ProcessTree do
  # Columns as macOS `ps -axo pid=,ppid=,lstart=,comm=,args=` actually emits
  # them: lstart is always five whitespace-separated tokens, comm is
  # truncated at 16 characters (so any absolute path is mangled there and
  # only argv[0] is trustworthy).
  let(:ps_output) do
    <<~PS
      1     0 Thu Jan  1 00:00:00 1970 launchd         /sbin/launchd
      100   1 Fri Sep 25 08:00:00 2026 zsh             -zsh
      200 100 Fri Sep 25 08:00:01 2026 /private/tmp/cla /private/tmp/fakebin/claude --fork-session
      300 200 Fri Sep 25 08:00:02 2026 node            node /opt/helper.js
      400   1 Fri Sep 25 08:00:03 2026 claude bg-pty-ho claude bg-pty-host --bg-pty-host /tmp/x.sock
      500 100 Fri Sep 25 08:00:04 2026 /Users/zdennis/. /Users/zdennis/.local/share/claude/versions/2.1.282 --session-id abc
      600 100 Fri Sep 25 08:00:05 2026 claude          claude daemon run --origin transient
      700 600 Fri Sep 25 08:00:06 2026 bash            bash -c sleep 1
    PS
  end

  subject(:tree) { described_class.new(command: ["/usr/bin/printf", "%s", ps_output]) }

  describe "lstart parsing" do
    it "captures the five-token start time alongside the other columns" do
      expect(tree.snapshot.find(200)).to include(pid: 200, ppid: 100, lstart: "Fri Sep 25 08:00:01 2026")
    end
  end

  describe ".started_at" do
    def with_tz(zone)
      before = ENV["TZ"]
      ENV["TZ"] = zone
      yield
    ensure
      ENV["TZ"] = before
    end

    it "reads the start time as UTC whatever the caller's time zone" do
      started = with_tz("America/New_York") { described_class.started_at(tree.snapshot.find(200)) }

      expect(started).to eq(Time.utc(2026, 9, 25, 8, 0, 1))
      expect(started).to be_utc
    end

    it "reads a one-digit day, which ps pads with a space" do
      expect(described_class.started_at(tree.snapshot.find(1))).to eq(Time.utc(1970, 1, 1))
    end

    it "reads a real process's start time as UTC under another TZ" do
      started = with_tz("America/New_York") { described_class.started_at(described_class.new.snapshot.find(Process.pid)) }

      expect(started).to be_between(Time.now - 86_400, Time.now)
      expect(started.to_i).to be_within(2).of(Time.now.to_i - process_age)
    end

    def process_age
      days, clock = `ps -o etime= -p #{Process.pid}`.strip.then { |text| text.include?("-") ? text.split("-") : ["0", text] }
      clock.split(":").reduce(0) { |total, part| total * 60 + part.to_i } + days.to_i * 86_400
    end

    it "is nil for text that is no time, a missing one and no process" do
      expect(described_class.started_at({lstart: "not a date"})).to be_nil
      expect(described_class.started_at({pid: 1})).to be_nil
      expect(described_class.started_at(nil)).to be_nil
    end
  end

  describe "a callable timeout" do
    let(:calls) { [] }
    let(:timeout) {
      -> {
        calls << :called
        7
      }
    }
    let(:lazy) { described_class.new(timeout: timeout, command: ["/usr/bin/printf", "%s", ps_output]) }

    it "is not called at construction or until a snapshot is taken" do
      lazy
      expect(calls).to be_empty
    end

    it "is called once over several snapshots" do
      3.times { lazy.snapshot }
      expect(calls.size).to eq(1)
    end

    it "uses its value as the wait" do
      hung = described_class.new(timeout: -> { 0.2 }, command: ["/bin/sleep", "30"])
      expect { hung.snapshot }.to raise_error(Workspace::Error, /ps timed out after 0.2s/)
    end

    it "leaves a number as it was" do
      expect(described_class.new(timeout: 5, command: ["/usr/bin/printf", "%s", ps_output]).snapshot.processes).not_to be_empty
    end
  end

  describe "#snapshot" do
    it "raises when ps fails, rather than reporting every process as exited" do
      failing = described_class.new(command: ["/bin/sh", "-c", "echo 'ps: fork failed' >&2; exit 1"])

      expect { failing.snapshot }.to raise_error(Workspace::Error, /ps failed: ps: fork failed/)
    end

    it "runs ps under a fixed locale and time zone" do
      env_probe = described_class.new(command: ["/bin/sh", "-c", "echo \"$LC_ALL $TZ\" >&2; exit 1"])

      expect { env_probe.snapshot }.to raise_error(Workspace::Error, /ps failed: C UTC/)
    end

    it "kills and reaps a ps that outlives the timeout, then raises" do
      spawned = nil
      allow(Process).to receive(:spawn).and_wrap_original { |original, *args, **opts| spawned = original.call(*args, **opts) }
      hung = described_class.new(timeout: 0.2, command: ["/bin/sleep", "30"])

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      expect { hung.snapshot }.to raise_error(Workspace::Error, /ps timed out after 0.2s/)
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

      expect(elapsed).to be < 5
      expect { Process.kill(0, spawned) }.to raise_error(Errno::ESRCH)
    ensure
      # Only a child the implementation failed to reap is still ours to kill.
      begin
        if spawned && Process.wait(spawned, Process::WNOHANG).nil?
          Process.kill(:KILL, spawned)
          Process.wait(spawned)
        end
      rescue Errno::ECHILD
        nil
      end
    end

    it "kills and reaps ps, quietly, when the scan thread is killed mid-read" do
      spawned = nil
      allow(Process).to receive(:spawn).and_wrap_original { |original, *args, **opts| spawned = original.call(*args, **opts) }
      hung = described_class.new(timeout: 10, command: ["/bin/sleep", "30"])
      captured = StringIO.new
      original_stderr = $stderr
      $stderr = captured

      scan = Thread.new { hung.snapshot }
      sleep 0.1 until spawned
      sleep 0.2
      scan.kill
      scan.join
      sleep 0.2
      $stderr = original_stderr

      expect(captured.string).not_to include("stream closed")
      expect { Process.kill(0, spawned) }.to raise_error(Errno::ESRCH)
    ensure
      $stderr = original_stderr
      begin
        if spawned && Process.wait(spawned, Process::WNOHANG).nil?
          Process.kill(:KILL, spawned)
          Process.wait(spawned)
        end
      rescue Errno::ECHILD
        nil
      end
    end

    it "raises a Workspace::Error when ps cannot be spawned" do
      missing = described_class.new(command: ["/nonexistent/ps"])

      expect { missing.snapshot }.to raise_error(Workspace::Error, /could not read the process table \(Errno::ENOENT/)
    end
  end

  describe "#children" do
    it "answers the direct children, not theirs" do
      expect(tree.snapshot.children(100).map { |p| p[:pid] }).to eq([200, 500, 600])
    end

    it "answers nothing for a leaf or an unknown process" do
      expect(tree.snapshot.children(300)).to eq([])
      expect(tree.snapshot.children(9999)).to eq([])
    end
  end

  describe "#descendants" do
    it "walks the whole subtree, not just direct children" do
      expect(tree.snapshot.descendants(100).map { |p| p[:pid] }).to contain_exactly(200, 300, 500, 600, 700)
    end

    it "excludes the root itself" do
      expect(tree.snapshot.descendants(100).map { |p| p[:pid] }).not_to include(100)
    end

    it "returns nothing for a leaf" do
      expect(tree.snapshot.descendants(300)).to be_empty
    end
  end

  describe "#find_descendant" do
    it "matches on argv[0] when comm is truncated" do
      expect(tree.snapshot.find_descendant(100, ["claude"])[:pid]).to eq(200)
    end

    it "matches a versioned install by path segment" do
      expect(tree.snapshot.find_descendant(500, ["claude"], include_root: true)[:pid]).to eq(500)
    end

    it "skips processes whose arguments mark them as background helpers" do
      found = tree.snapshot.find_descendant(100, ["claude"], exclude: ["daemon run"])

      expect(found[:pid]).to eq(200)
      expect(tree.snapshot.find_descendant(600, ["claude"], exclude: ["daemon run"], include_root: true))
        .to be_nil
    end

    it "does not consider the root unless asked" do
      expect(tree.snapshot.find_descendant(200, ["claude"])).to be_nil
      expect(tree.snapshot.find_descendant(200, ["claude"], include_root: true)[:pid]).to eq(200)
    end

    it "returns nil when nothing matches" do
      expect(tree.snapshot.find_descendant(100, ["codex"])).to be_nil
    end

    context "with exact_only" do
      def snapshot_of(*entries)
        Workspace::ProcessTree::Snapshot.new(entries.map do |pid, ppid, args|
          {pid: pid, ppid: ppid, lstart: "start-#{pid}", command: args.split.first, args: args}
        end)
      end

      it "does not match an unrelated tool under a same-named directory when exact_only" do
        snapshot = snapshot_of([1, 0, "bash"], [10, 1, "/opt/pi/bin/tool --flag"])

        expect(snapshot.find_descendant(1, ["pi"], exact_only: ["pi"])).to be_nil
      end

      it "matches the path segment heuristic when the name is not exact_only" do
        snapshot = snapshot_of([1, 0, "bash"], [10, 1, "/opt/pi/bin/tool --flag"])

        expect(snapshot.find_descendant(1, ["pi"])[:pid]).to eq(10)
      end

      it "still matches a real basename" do
        snapshot = snapshot_of([1, 0, "bash"], [10, 1, "pi --session-id abc"])

        expect(snapshot.find_descendant(1, ["pi"], exact_only: ["pi"])[:pid]).to eq(10)
      end

      it "still allows the path-segment heuristic for names not listed" do
        expect(tree.snapshot.find_descendant(500, ["claude"], include_root: true, exact_only: ["pi"])[:pid]).to eq(500)
      end
    end
  end

  describe "#ancestors" do
    it "walks the ppid chain to the root, nearest first" do
      expect(tree.snapshot.ancestors(300).map { |p| p[:pid] }).to eq([200, 100, 1])
    end

    it "excludes the starting process itself" do
      expect(tree.snapshot.ancestors(300)).not_to include(hash_including(pid: 300))
    end

    it "returns nothing for a process with no known parent" do
      expect(tree.snapshot.ancestors(1)).to be_empty
    end
  end

  describe "#find_ancestor" do
    it "finds the nearest matching ancestor" do
      expect(tree.snapshot.find_ancestor(300, ["claude"])[:pid]).to eq(200)
    end

    it "skips ancestors whose arguments mark them as background helpers" do
      expect(tree.snapshot.find_ancestor(700, ["claude"], exclude: ["daemon run"])).to be_nil
    end

    it "returns nil when no ancestor matches" do
      expect(tree.snapshot.find_ancestor(300, ["codex"])).to be_nil
    end
  end

  describe "background-helper markers" do
    def snapshot_of(*entries)
      Workspace::ProcessTree::Snapshot.new(entries.map do |pid, ppid, args|
        {pid: pid, ppid: ppid, lstart: "start-#{pid}", command: args.split.first, args: args}
      end)
    end

    it "match only the leading subcommand, not the same words later in the arguments" do
      snapshot = snapshot_of([10, 1, "claude -p clean up stale bg-spare helpers"], [11, 10, "bash"])

      expect(snapshot.find_ancestor(11, ["claude"], exclude: ["bg-spare"])[:pid]).to eq(10)
    end

    it "apply a per-name Hash only to processes matched as that name" do
      snapshot = snapshot_of([5, 1, "claude daemon run"], [10, 5, "codex daemon run"], [11, 10, "bash"])
      exclude = {"claude" => ["daemon run"], "codex" => []}

      expect(snapshot.find_ancestor(11, ["claude", "codex"], exclude: exclude)[:pid]).to eq(10)
      expect(snapshot.find_ancestor(10, ["claude", "codex"], exclude: exclude)).to be_nil
    end
  end
end
