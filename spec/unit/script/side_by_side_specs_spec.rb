require "spec_helper"
load File.join(PROJECT_ROOT, "script/side-by-side-specs")

RSpec.describe SideBySideSpecs do
  def read(text, exit_status: 0, **opts) = SideBySideSpecs.read_log(text, exit_status: exit_status, **opts)

  def failing_log(*files)
    "\n#{files.size} examples, #{files.size} failures\n\nFailed examples:\n\n#{files.map { |f| "rspec #{f}:3 # fails\n" }.join}"
  end

  describe ".read_log" do
    it "passes a clean log" do
      result = read("Foo\n  works\n\nFinished in 2 seconds\n12 examples, 0 failures, 2 pending\n")
      expect(result.to_h).to include(state: :passed, examples: 12, failures: 0, files: [])
    end

    it "names the spec files of failures by line and by id, quoted or not, each once" do
      result = read(<<~LOG, exit_status: 1)
        9 examples, 4 failures

        Failed examples:

        rspec ./spec/unit/a_spec.rb:12 # A works
        rspec ./spec/unit/a_spec.rb:20 # A works again
        rspec ./spec/unit/b_spec.rb[1:2] # B works
        rspec './spec/unit/c_spec.rb[1:2:1]' # C works

        Randomized with seed 1
      LOG
      expect(result.to_h).to include(state: :failed, failures: 4, listed: 4,
        files: %w[./spec/unit/a_spec.rb ./spec/unit/b_spec.rb ./spec/unit/c_spec.rb])
      expect(result).not_to be_mismatch
    end

    it "reads through color codes and bytes that are not UTF-8" do
      log = "\xFF\n\e[31m1 example, 1 failure\e[0m\n\nFailed examples:\n\n\e[31mrspec ./spec/a_spec.rb:1\e[0m \e[36m# A\e[0m\n".b
      expect(read(log, exit_status: 1).to_h).to include(state: :failed, files: ["./spec/a_spec.rb"])
    end

    it "does not finish on a load error" do
      result = read("An error occurred while loading ./spec/a_spec.rb.\n\n0 examples, 0 failures, 1 error occurred outside of examples\n", exit_status: 1)
      expect(result.to_h).to include(state: :unfinished, reason: "errors outside of examples")
    end

    it "does not finish on an error that parallel_tests counts first" do
      expect(read("1 error, 10 examples, 0 failures\n", exit_status: 1).reason).to eq("errors outside of examples")
    end

    it "does not finish on a log that is cut off, missing, or of no examples" do
      expect(read("Foo\n  works\n").reason).to eq("no summary, exit 0")
      expect(read(nil).reason).to eq("its log is missing")
      expect(read("0 examples, 0 failures\n").reason).to eq("ran no examples")
    end

    it "does not finish on a signal or a time-out, whatever the log says" do
      clean = "1 example, 0 failures\n"
      expect(read(clean, exit_status: nil, signal: 9).reason).to eq("ended by signal 9")
      expect(read(clean, timed_out: true).reason).to eq("timed out")
    end

    it "never passes a suite that exits with an error and reports no failure" do
      expect(read("1 example, 0 failures\n", exit_status: 3).reason).to eq("exit 3 with no failure reported")
    end

    it "leaves out an indented rspec line and a nested summary, and takes the last summary" do
      result = read(<<~LOG, exit_status: 1)
        1 example, 1 failure
          7 examples, 7 failures
        5 examples, 1 failure

        Failed examples:

          rspec ./spec/nested_spec.rb:9 # printed by a spec
        rspec ./spec/a_spec.rb:1 # A
      LOG
      expect(result.to_h).to include(examples: 5, failures: 1, files: ["./spec/a_spec.rb"])
    end

    it "reads every Failed examples section of a parallel run, with the total at the end" do
      result = read("#{failing_log("./spec/a_spec.rb")}\n#{failing_log("./spec/b_spec.rb")}\n2 examples, 2 failures, 3 pendings\n", exit_status: 1)
      expect(result.to_h).to include(failures: 2, listed: 2, files: %w[./spec/a_spec.rb ./spec/b_spec.rb])
    end

    it "says when the summary counts other failures than the log lists" do
      expect(read("3 examples, 2 failures\n\nFailed examples:\n\nrspec ./spec/a_spec.rb:1 # A\n", exit_status: 1)).to be_mismatch
    end
  end

  describe ".clean_env" do
    it "unsets GIT_*, what bundle exec leaves and what changes the suite, and nothing else" do
      env = {"GIT_DIR" => "/x", "TEST_ENV_NUMBER" => "2", "SPEC_OPTS" => "-f p", "BUNDLE_GEMFILE" => "/x/Gemfile", "RUBYOPT" => "-w", "HOME" => "/h", "BUNDLE_PATH" => "/b"}
      expect(SideBySideSpecs.clean_env(env)).to eq("GIT_DIR" => nil, "TEST_ENV_NUMBER" => nil, "SPEC_OPTS" => nil, "BUNDLE_GEMFILE" => nil, "RUBYOPT" => nil)
    end
  end

  describe ".main" do
    def main(*argv)
      err = StringIO.new
      out = StringIO.new
      [SideBySideSpecs.main(argv, out: out, err: err, root: "/nowhere"), out.string, err.string]
    end

    [%w[--pairs -1], %w[--pairs x], %w[--timeout soon], %w[--timeout 0], %w[--alone 0 --pairs 0], %w[stray], %w[--nope], %w[--]].each do |argv|
      it "exits 2 with the usage for #{argv.join(" ")}" do
        code, out, err = main(*argv)
        expect([code, out]).to eq([2, ""])
        expect(err).to include("Usage: side-by-side-specs")
      end
    end

    it "prints help" do
      code, out, = main("--help")
      expect(code).to eq(0)
      expect(out).to include("--timeout DURATION")
    end

    it "says nothing is recorded, with exit 1, for a report on an empty directory" do
      Dir.mktmpdir do |dir|
        expect(main("--report", "--out", dir).first(2)).to eq([1, "no runs recorded\n"])
      end
    end

    it "prints the report of what is recorded as one JSON document" do
      Dir.mktmpdir do |dir|
        File.write(File.join(dir, "alone-1.log"), "4 examples, 0 failures\n")
        File.write(File.join(dir, "runs.jsonl"), JSON.generate("commit" => "c1", "command" => %w[rspec], "kind" => "alone", "number" => 1,
          "side" => "a", "wall_seconds" => 9.5, "exit_status" => 0, "timed_out" => false, "log" => "alone-1.log") + "\n")
        code, out, err = main("--report", "--json", "--out", dir)
        document = JSON.parse(out)
        expect([code, err]).to eq([0, ""])
        expect(document).to include("ok" => true, "cut_short" => false)
        expect(document["sections"].first).to include("commit" => "c1", "command" => %w[rspec], "only_side_by_side" => [])
        expect(document["sections"].first["alone"]).to include("finished" => 1, "passed" => 1, "median_wall_seconds" => 9.5)
      end
    end
  end

  describe ".median" do
    it "takes the middle value, the mean of the middle two for an even count, and nil for none" do
      expect([[3.0, 1.0, 2.0], [4.0, 1.0, 2.0, 3.0], []].map { |values| SideBySideSpecs.median(values) }).to eq([2.0, 2.5, nil])
    end
  end

  describe ".clock" do
    it "prints tenths of a second under a minute, minutes and seconds above, and a dash for no time" do
      expect([9.54, 60.0, 962.4, nil].map { |seconds| SideBySideSpecs.clock(seconds) }).to eq(["9.5s", "1m00s", "16m02s", "-"])
    end
  end

  describe ".parse_duration" do
    it "reads seconds, minutes and hours, and a plain number as seconds" do
      expect(%w[90 90s 1.5m 1h].map { |text| SideBySideSpecs.parse_duration(text) }).to eq([90.0, 90.0, 90.0, 3600.0])
    end
  end

  describe SideBySideSpecs::Records do
    around { |example| Dir.mktmpdir { |dir| (@dir = dir) && example.run } }

    let(:records) { described_class.new(@dir) }

    it "skips lines that are corrupt or cut off" do
      File.write(records.path, %({"kind":"alone","number":1}\nnot json\n[1]\n{"kind":"pair","number":2}\n{"kind":"pair","num))
      expect(records.all.map { |r| r["number"] }).to eq([1, 2])
    end

    it "numbers each kind on from what is recorded" do
      expect(records.next_number("pair")).to eq(1)
      records.append([{"kind" => "alone", "number" => 1}, {"kind" => "pair", "number" => 4, "side" => "a"}, {"kind" => "pair", "number" => 4, "side" => "b"}])
      expect([records.next_number("alone"), records.next_number("pair")]).to eq([2, 5])
    end
  end

  describe SideBySideSpecs::Git do
    def answer(text, success)
      allow(Open3).to receive(:capture2e).and_return([text, instance_double(Process::Status, success?: success)])
    end

    let(:git) { described_class.new("/repo") }

    it "finds a worktree by its whole path" do
      answer("worktree /repo\nHEAD c1\n\nworktree /tmp/sbs-1/a\nHEAD c1\n", true)
      expect(["/tmp/sbs-1/a", "/tmp/sbs-1"].map { |path| git.worktree?(path) }).to eq([true, false])
    end

    it "takes a worktree for still there when git can't list them" do
      answer("fatal: not a git repository\n", false)
      expect(git.worktree?("/tmp/sbs-1/a")).to be(true)
    end
  end

  describe SideBySideSpecs::Measurement do
    let(:git) { instance_double(SideBySideSpecs::Git, worktree?: false) }
    let(:err) { StringIO.new }

    around { |example| Dir.mktmpdir { |dir| (@dir = dir) && example.run } }

    def measure
      described_class.new(git: git, records: SideBySideSpecs::Records.new(@dir), commit: "c1", command: %w[rspec], timeout: 1, err: err).call(alone: 0, pairs: 0)
    end

    it "is clean when no signal came and the worktrees are gone" do
      allow(git).to receive(:call).and_return(["", true])
      expect(measure).to eq(clean: true, cut_short: false)
    end

    it "is cut short, not clean, when a signal comes while it cleans up" do
      allow(git).to receive(:call) do |_, verb|
        Process.kill("TERM", Process.pid) if verb == "remove"
        ["", true]
      end
      expect(measure).to eq(clean: false, cut_short: true)
      expect(err.string).to include("SIGTERM came after the last run had ended")
    end

    it "is not clean when a worktree can't be removed, and prints how to finish by hand" do
      allow(git).to receive(:worktree?).and_return(true)
      allow(git).to receive(:call) { |_, verb| ["busy", verb == "add"] }
      expect(measure).to eq(clean: false, cut_short: false)
      expect(err.string).to match(%r{finish by hand: git worktree remove --force --force \S+/a$})
      FileUtils.remove_entry(err.string[%r{\S+/sbs-\h+(?=/a)}])
    end

    it "leaves a directory alone that it did not make" do
      Dir.mktmpdir("sbs-", "/tmp") do |taken|
        allow(SecureRandom).to receive(:hex).and_return(File.basename(taken).delete_prefix("sbs-"))
        expect { measure }.to raise_error(Errno::EEXIST)
        expect(File.directory?(taken)).to be(true)
      end
    end
  end

  describe SideBySideSpecs::Report do
    def run(kind, number, log, side: "a", commit: "c1", command: %w[rspec], wall: 100.0, exit_status: log.include?(" 0 failures") ? 0 : 1)
      record = {"commit" => commit, "command" => command, "kind" => kind, "number" => number, "side" => side, "started_at" => "2026-12-13T10:00:00Z",
                "wall_seconds" => wall, "load_start" => [1.5, 1.0, 1.0], "load_end" => [2.5, 1.0, 1.0], "log" => "#{kind}-#{number}-#{side}.log"}
      [record, SideBySideSpecs.read_log(log, exit_status: exit_status)]
    end

    def sections(*runs) = described_class.new(runs).to_h[:sections]

    let(:clean) { "4 examples, 0 failures\n" }

    it "is not ok after a call that was not clean, and says whether it was cut short" do
      runs = [run("alone", 1, clean)]
      expect(described_class.new(runs).to_h).to include(ok: true, cut_short: false)
      expect(described_class.new(runs, clean: false).to_h).to include(ok: false, cut_short: false)
      expect(described_class.new(runs, clean: false, cut_short: true).to_h).to include(ok: false, cut_short: true)
    end

    it "counts runs and pairs, and a pair passes only when both suites do" do
      section = sections(
        run("alone", 1, clean, wall: 90.0),
        run("pair", 1, clean, side: "a", wall: 100.0), run("pair", 1, clean, side: "b", wall: 120.0),
        run("pair", 2, clean, side: "a", wall: 110.0), run("pair", 2, failing_log("./spec/a_spec.rb"), side: "b", wall: 130.0),
        run("pair", 3, clean, side: "a", wall: 10.0), run("pair", 3, "", side: "b", wall: 999.0)
      ).first
      expect(section[:alone]).to include(recorded: 1, finished: 1, passed: 1, median_wall_seconds: 90.0)
      expect(section[:pairs]).to include(recorded: 3, finished: 2, passed: 1, median_wall_seconds: 110.0)
      expect(section[:did_not_finish]).to eq([{run: "pair 3 b", reason: "no summary, exit 1", log: "pair-3-b.log"}])
    end

    it "names only the files that never failed alone as failing only side by side" do
      report = described_class.new([
        run("alone", 1, failing_log("./spec/flaky_spec.rb")),
        run("pair", 1, failing_log("./spec/flaky_spec.rb", "./spec/shared_spec.rb"), side: "a"), run("pair", 1, failing_log("./spec/shared_spec.rb"), side: "b")
      ])
      section = report.to_h[:sections].first
      expect(section[:files]).to eq([{file: "./spec/flaky_spec.rb", alone: 1, pairs: 1}, {file: "./spec/shared_spec.rb", alone: 0, pairs: 2}])
      expect(section[:only_side_by_side]).to eq(["./spec/shared_spec.rb"])
      expect(report).not_to be_ok
      expect(report.render).to include("failed only side by side: ./spec/shared_spec.rb")
    end

    it "is ok when the only failures were seen alone too" do
      flaky = failing_log("./spec/flaky_spec.rb")
      expect(described_class.new([run("alone", 1, flaky), run("pair", 1, flaky), run("pair", 1, clean, side: "b")])).to be_ok
    end

    it "is not ok when a run did not finish, a pair misses a side, or failures are not all listed" do
      expect(described_class.new([run("alone", 1, "")])).not_to be_ok
      expect(described_class.new([run("pair", 1, clean)])).not_to be_ok
      report = described_class.new([run("alone", 1, "3 examples, 2 failures\n")])
      expect(report).not_to be_ok
      expect(report.render).to include("alone 1: the summary counts 2 failures but the log lists 0; read alone-1-a.log")
    end

    it "keeps commits and commands in sections of their own" do
      runs = [run("alone", 1, failing_log("./spec/a_spec.rb")), run("pair", 1, failing_log("./spec/a_spec.rb"), commit: "c2"), run("alone", 2, clean, command: %w[other])]
      result = sections(*runs)
      expect(result.map { |s| [s[:commit], s[:command]] }).to eq([["c1", %w[rspec]], ["c2", %w[rspec]], ["c1", %w[other]]])
      expect(result.map { |s| s[:only_side_by_side] }).to eq([[], ["./spec/a_spec.rb"], []])
    end

    it "prints the wall time and the load of each run" do
      text = described_class.new([run("alone", 1, clean, wall: 962.0)]).render
      expect(text).to include("alone: 1 runs, 1 finished, 1 passed; wall 16m02s, median 16m02s")
      expect(text).to match(/^alone 1 .*16m02s\s+1\.5\s+2\.5  passed, 4 examples, 0 failures \(alone-1-a\.log\)$/)
    end
  end
end
