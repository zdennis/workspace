require "spec_helper"
require "tmpdir"
require "digest"

RSpec.describe Workspace::WorkflowProtected do
  let(:guard_class) do
    Class.new do
      attr_reader :ranges
      attr_accessor :paths, :now

      def initialize
        @ranges = []
        @paths = []
        @now = "f" * 40
      end

      def head(_worktree) = @now

      def committed_paths(worktree, from:, to:)
        @ranges << [worktree, from, to]
        @paths&.map(&:b)
      end
    end
  end

  let(:commands_class) do
    Class.new do
      def initialize(globs) = @globs = globs

      def test_files(_workspace)
        raise Workspace::Error, "bad config" if @globs == :broken
        @globs
      end
    end
  end

  let(:guard) { guard_class.new }
  let(:test_globs) { ["spec/**/*_spec.rb"] }
  let(:protected) { described_class.new(guard: guard, commands_config: commands_class.new(test_globs)) }

  around do |example|
    Dir.mktmpdir("wf-protected") do |dir|
      @artifacts = File.join(dir, "artifacts")
      @checkout = File.join(dir, "checkout")
      FileUtils.mkdir_p([@artifacts, @checkout])
      example.run
    end
  end

  def write(root, name, text = "content\n")
    path = File.join(root, name)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
    path
  end

  def sha(text = "content\n") = Digest::SHA256.hexdigest(text)

  def run(extra = {})
    {"id" => "wr_1", "workspace" => "ws", "worktree" => @checkout, "artifacts_dir" => @artifacts}.merge(extra)
  end

  def attempt(n, before:, after:, outcome: "passed")
    {"n" => n, "outcome" => outcome, "head" => {"before" => before, "after" => after}}
  end

  let(:a) { "a" * 40 }
  let(:b) { "b" * 40 }
  let(:c) { "c" * 40 }

  describe "#entry" do
    it "hashes the step's protected produces files under the artifacts directory" do
      write(@artifacts, "acceptance.md", "goals\n")
      step = {"id" => "goals", "protect" => {"files" => ["acceptance.md"], "committed" => []}}

      entry = protected.entry(run, step, [attempt(1, before: a, after: a)])

      expect(entry).to eq("files" => {"acceptance.md" => sha("goals\n")}, "committed" => {})
      expect(guard.ranges).to be_empty
    end

    it "hashes the committed files the globs match, in the checkout, over the pass's range" do
      write(@checkout, "spec/a_spec.rb", "spec\n")
      write(@checkout, "lib/a.rb", "code\n")
      guard.paths = ["lib/a.rb", "spec/a_spec.rb"]
      step = {"protect" => {"files" => [], "committed" => ["tests"]}}

      entry = protected.entry(run, step, [attempt(1, before: a, after: b)])

      expect(entry).to eq("files" => {}, "committed" => {"spec/a_spec.rb" => sha("spec\n")})
      expect(guard.ranges).to eq([[@checkout, a, b]])
    end

    it "matches a plain glob with FNM_PATHNAME and extglob" do
      write(@checkout, "docs/x.md", "x\n")
      write(@checkout, "docs/deep/y.md", "y\n")
      guard.paths = ["docs/deep/y.md", "docs/x.md"]
      step = {"protect" => {"committed" => ["docs/*.{md,txt}"]}}

      expect(protected.entry(run, step, [attempt(1, before: a, after: b)])["committed"].keys).to eq(["docs/x.md"])
    end

    it "starts the range at the first attempt of this pass, so a retried pass covers every attempt" do
      guard.paths = []
      attempts = [
        attempt(1, before: a, after: b, outcome: "passed"),
        attempt(2, before: b, after: c, outcome: "failed"),
        attempt(3, before: c, after: "d" * 40, outcome: "passed")
      ]

      protected.entry(run, {"protect" => {"committed" => ["tests"]}}, attempts)

      expect(guard.ranges).to eq([[@checkout, b, "d" * 40]])
    end

    it "counts an overridden attempt as the end of a pass" do
      guard.paths = []
      attempts = [attempt(1, before: a, after: b, outcome: "overridden"), attempt(2, before: b, after: c)]

      protected.entry(run, {"protect" => {"committed" => ["tests"]}}, attempts)

      expect(guard.ranges).to eq([[@checkout, b, c]])
    end

    it "reads HEAD now when the passing attempt has no head.after" do
      guard.paths = []

      protected.entry(run, {"protect" => {"committed" => ["tests"]}}, [attempt(1, before: a, after: nil)])

      expect(guard.ranges).to eq([[@checkout, a, "f" * 40]])
    end

    it "uses a later attempt's head.before when the first one's is nil, and says the range is partial" do
      guard.paths = []
      attempts = [attempt(1, before: nil, after: b, outcome: "failed"), attempt(2, before: b, after: c)]

      entry = protected.entry(run, {"protect" => {"committed" => ["tests"]}}, attempts)

      expect(guard.ranges).to eq([[@checkout, b, c]])
      expect(entry["unprotected"]).to eq([{"kind" => "committed", "reason" => "range_partial"}])
    end

    it "protects nothing committed when no head.before is set, and says so" do
      entry = protected.entry(run, {"protect" => {"committed" => ["tests"]}}, [attempt(1, before: nil, after: b)])

      expect(guard.ranges).to be_empty
      expect(entry["committed"]).to eq({})
      expect(entry["unprotected"]).to eq([{"kind" => "committed", "reason" => "range_unread"}])
    end

    it "says range_unread when git can't list the commits" do
      guard.paths = nil

      entry = protected.entry(run, {"protect" => {"committed" => ["tests"]}}, [attempt(1, before: a, after: b)])

      expect(entry["unprotected"]).to eq([{"kind" => "committed", "reason" => "range_unread"}])
    end

    context "when the step passes again after a gate rejection" do
      let(:step) { {"id" => "tests_first", "protect" => {"files" => [], "committed" => ["tests"]}} }
      let(:attempts) { [attempt(1, before: a, after: b), attempt(2, before: b, after: c)] }

      def earlier = run("protected" => {"tests_first" => {"files" => {}, "committed" => {"spec/a_spec.rb" => sha("a\n"), "spec/b_spec.rb" => sha("b\n")}}})

      it "keeps protecting the earlier pass's committed files when this pass commits only some of them, hashed now" do
        write(@checkout, "spec/a_spec.rb", "a tweaked\n")
        write(@checkout, "spec/b_spec.rb", "b\n")
        guard.paths = ["spec/a_spec.rb"]

        entry = protected.entry(earlier, step, attempts)

        expect(guard.ranges).to eq([[@checkout, b, c]])
        expect(entry).to eq("files" => {}, "committed" => {"spec/a_spec.rb" => sha("a tweaked\n"), "spec/b_spec.rb" => sha("b\n")})
      end

      it "keeps them all when this pass commits nothing" do
        write(@checkout, "spec/a_spec.rb", "a\n")
        write(@checkout, "spec/b_spec.rb", "b\n")

        entry = protected.entry(earlier, step, [attempt(1, before: a, after: b), attempt(2, before: b, after: b)])

        expect(guard.ranges).to be_empty
        expect(entry["committed"]).to eq("spec/a_spec.rb" => sha("a\n"), "spec/b_spec.rb" => sha("b\n"))
      end

      it "drops an earlier file that is gone from the checkout, without calling it unreadable" do
        write(@checkout, "spec/a_spec.rb", "a\n")
        guard.paths = []

        entry = protected.entry(earlier, step, attempts)

        expect(entry).to eq("files" => {}, "committed" => {"spec/a_spec.rb" => sha("a\n")})
      end
    end

    it "is empty, asking git nothing, for a step with no protect" do
      expect(protected.entry(run, {"id" => "plain"}, [attempt(1, before: a, after: b)])).to eq("files" => {}, "committed" => {})
      expect(guard.ranges).to be_empty
    end

    it "asks git nothing when the pass committed nothing" do
      entry = protected.entry(run, {"protect" => {"committed" => ["tests"]}}, [attempt(1, before: a, after: a)])

      expect(guard.ranges).to be_empty
      expect(entry).to eq("files" => {}, "committed" => {})
    end

    context "when commands.test_files is unset" do
      let(:test_globs) { [] }

      it "protects nothing for tests and says so" do
        entry = protected.entry(run, {"protect" => {"committed" => ["tests"]}}, [attempt(1, before: a, after: b)])

        expect(entry["committed"]).to eq({})
        expect(entry["unprotected"]).to eq([{"kind" => "committed", "reason" => "no_test_files"}])
      end
    end

    context "when commands.test_files can't be read" do
      let(:test_globs) { :broken }

      it "says test_files_unread" do
        entry = protected.entry(run, {"protect" => {"committed" => ["tests"]}}, [attempt(1, before: a, after: b)])

        expect(entry["unprotected"]).to eq([{"kind" => "committed", "reason" => "test_files_unread"}])
      end
    end

    it "leaves a file past the size cap unprotected, as too_large" do
      write(@artifacts, "big.md", "x" * 11)
      small = described_class.new(guard: guard, commands_config: commands_class.new([]), max_hash_bytes: 10)

      entry = small.entry(run, {"protect" => {"files" => ["big.md"]}}, [attempt(1, before: a, after: a)])

      expect(entry["files"]).to eq({})
      expect(entry["unprotected"]).to eq([{"kind" => "artifact", "path" => "big.md", "reason" => "too_large"}])
    end

    it "leaves a missing file or a link unprotected, as unreadable" do
      target = write(@artifacts, "real.md")
      File.symlink(target, File.join(@artifacts, "link.md"))

      entry = protected.entry(run, {"protect" => {"files" => ["link.md", "gone.md"]}}, [attempt(1, before: a, after: a)])

      expect(entry["files"]).to eq({})
      expect(entry["unprotected"]).to eq([
        {"kind" => "artifact", "path" => "gone.md", "reason" => "unreadable"},
        {"kind" => "artifact", "path" => "link.md", "reason" => "unreadable"}
      ])
    end

    it "leaves a committed name that is not UTF-8 unprotected" do
      guard.paths = ["spec/\xFF_spec.rb".b]

      entry = protected.entry(run, {"protect" => {"committed" => ["spec/*"]}}, [attempt(1, before: a, after: b)])

      expect(entry["committed"]).to eq({})
      expect(entry["unprotected"].map { |row| row["reason"] }).to eq(["name_not_utf8"])
    end
  end

  describe "#changed" do
    before do
      write(@artifacts, "acceptance.md")
      write(@checkout, "spec/a_spec.rb")
    end

    let(:stored) do
      {"goals" => {"files" => {"acceptance.md" => sha}, "committed" => {}},
       "tests_first" => {"files" => {}, "committed" => {"spec/a_spec.rb" => sha}}}
    end

    def changed(except: "implement", **options)
      protected.changed(run("protected" => stored), except_step: except, **options)
    end

    it "is empty when nothing is stored" do
      expect(protected.changed(run, except_step: "implement")).to eq([])
    end

    it "is empty when every protected file is unchanged" do
      expect(changed).to eq([])
    end

    it "is empty after a rebase that keeps content: only content is compared" do
      FileUtils.rm(File.join(@checkout, "spec/a_spec.rb"))
      write(@checkout, "spec/a_spec.rb")

      expect(changed).to eq([])
    end

    it "lists an edited file with its owner and kind" do
      write(@checkout, "spec/a_spec.rb", "weakened\n")

      expect(changed).to eq([{"path" => "spec/a_spec.rb", "step" => "tests_first", "kind" => "committed"}])
    end

    it "lists a deleted file" do
      FileUtils.rm(File.join(@artifacts, "acceptance.md"))

      expect(changed).to eq([{"path" => "acceptance.md", "step" => "goals", "kind" => "artifact"}])
    end

    it "lists a file replaced by a link to the same content" do
      other = write(@checkout, "other.md")
      FileUtils.rm(File.join(@artifacts, "acceptance.md"))
      File.symlink(other, File.join(@artifacts, "acceptance.md"))

      expect(changed).to eq([{"path" => "acceptance.md", "step" => "goals", "kind" => "artifact"}])
    end

    it "lists a file grown past the size cap" do
      write(@artifacts, "acceptance.md", "x" * 11)
      small = described_class.new(guard: guard, commands_config: commands_class.new([]), max_hash_bytes: 10)

      expect(small.changed(run("protected" => stored), except_step: "implement")).to eq([{"path" => "acceptance.md", "step" => "goals", "kind" => "artifact"}])
    end

    it "does not check the excepted step's own files" do
      write(@checkout, "spec/a_spec.rb", "weakened\n")

      expect(changed(except: "tests_first")).to eq([])
    end

    context "when the owner step runs again after the pass its entry records" do
      def reopened(owner_attempts)
        stored["goals"]["attempt"] = 1
        run("protected" => stored, "steps" => {"goals" => {"state" => "failed", "attempts" => owner_attempts}})
      end

      it "does not check the owner's files while it has a later attempt and has not passed again" do
        write(@artifacts, "acceptance.md", "rewritten\n")
        steps = [attempt(1, before: a, after: a), attempt(2, before: a, after: a, outcome: "failed")]

        expect(protected.changed(reopened(steps), except_step: "implement")).to eq([])
      end

      it "still checks the owner's files when it has no attempt after the recorded one" do
        write(@artifacts, "acceptance.md", "rewritten\n")

        expect(protected.changed(reopened([attempt(1, before: a, after: a)]), except_step: "implement"))
          .to eq([{"path" => "acceptance.md", "step" => "goals", "kind" => "artifact"}])
      end

      it "still checks an entry with no recorded attempt, as an older run file has" do
        write(@artifacts, "acceptance.md", "rewritten\n")
        steps = [attempt(1, before: a, after: a), attempt(2, before: a, after: a, outcome: "failed")]
        legacy = run("protected" => stored, "steps" => {"goals" => {"attempts" => steps}})

        expect(protected.changed(legacy, except_step: "implement"))
          .to eq([{"path" => "acceptance.md", "step" => "goals", "kind" => "artifact"}])
      end
    end

    it "sorts by path and caps the list at WorkflowGuard::MAX_PATHS, unless limit is nil" do
      many = (1..25).to_h { |i| [format("f%02d.md", i), sha] }
      big = {"bulk" => {"files" => many, "committed" => {}}}

      found = protected.changed(run("protected" => big), except_step: nil)
      all = protected.changed(run("protected" => big), except_step: nil, limit: nil)

      expect(found.size).to eq(Workspace::WorkflowGuard::MAX_PATHS)
      expect(found.first["path"]).to eq("f01.md")
      expect(all.size).to eq(25)
    end
  end

  describe ".record" do
    it "stores the owner's pass attempt with the hashes, and leaves the unprotected rows out" do
      stored = run
      found = {"files" => {"acceptance.md" => sha}, "committed" => {}, "unprotected" => [{"kind" => "committed", "reason" => "range_unread"}]}

      data = described_class.record(stored, "goals", found, attempt: 3)

      expect(stored["protected"]["goals"]).to eq("files" => {"acceptance.md" => sha}, "committed" => {}, "attempt" => 3)
      expect(data["files"]).to eq([{"path" => "acceptance.md", "sha256" => sha, "kind" => "artifact"}])
    end
  end

  it "names its guard code" do
    expect(described_class::CODES).to eq(["protected_changed"])
  end
end
