require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "digest"
require "stringio"
load File.join(PROJECT_ROOT, "script/learning-example")

RSpec.describe LearningExample do
  let(:root) { Dir.mktmpdir("learning-example") }
  let(:dir) { File.join(root, "workflows") }

  before { %w[runs archive evidence].each { |name| FileUtils.mkdir_p(File.join(dir, name)) } }

  after do
    Dir.glob(File.join(root, "**", "*")).select { |path| File.directory?(path) }.each { |path| File.chmod(0o755, path) }
    FileUtils.rm_rf(root)
  end

  def usage(tokens) = {"input_tokens" => tokens, "output_tokens" => 0, "cache_creation_input_tokens" => 0, "cache_read_input_tokens" => 9_999}

  def attempt(n = 1, outcome = "passed", **rest)
    {"n" => n, "outcome" => outcome, "started_at" => "2026-12-01T09:00:00Z", "ended_at" => "2026-12-01T09:10:00Z"}.merge(rest.transform_keys(&:to_s))
  end

  # `steps` maps a step id to its attempts; `groups` maps a step id to its group and `on_fail` to its `on_fail`; `reasons`
  # are the run's own.
  def put(id, steps:, groups: {}, on_fail: {}, reasons: nil, state: "completed", workflow: "flow", ended: "2026-12-01T10:00:00Z", definition: "d1")
    run = {"id" => id, "workflow" => workflow, "state" => state, "current" => steps.keys.first, "created_at" => "2026-12-01T09:00:00Z",
           "started_at" => "2026-12-01T09:00:00Z", "ended_at" => ended, "definition_sha256" => Digest::SHA256.hexdigest(definition),
           "definition" => {"steps" => steps.keys.map { |step| {"id" => step, "group" => groups[step], "on_fail" => on_fail[step]}.compact }}, "reasons" => reasons,
           "steps" => steps.transform_values { |attempts| {"state" => "passed", "attempts" => attempts} }}
    target = File.join(dir, (state == "completed") ? "archive" : "runs")
    File.write(File.join(target, "#{id}.json"), JSON.generate(run.compact))
  end

  def evidence(id, name, text)
    FileUtils.mkdir_p(File.join(dir, "evidence", id))
    File.binwrite(File.join(dir, "evidence", id, name), text)
    {"name" => name, "kind" => "output", "sha256" => Digest::SHA256.hexdigest(text), "bytes" => text.bytesize}
  end

  # A run whose group `panel` has one step per reviewer; the first holds the group's usage, as a sub-agent group stores it.
  def panel_run(id, verdicts, tokens: 300, **rest)
    steps = verdicts.each_with_index.to_h do |(reviewer, verdict), index|
      step = "judge-#{index}"
      claim = index.zero? ? {usage: tokens && usage(tokens)} : {usage: nil, usage_shared: {"group" => "panel", "step" => "judge-0", "attempt" => 1}}
      [step, [attempt(**claim, evidence: [evidence(id, "#{step}.1.out.0.md", "reviewer: #{reviewer}\nverdict: #{verdict}\nplan_revision: abc\n\nnotes\n")])]]
    end
    put(id, steps: steps, groups: steps.to_h { |step, _| [step, "panel"] }, **rest)
  end

  def panel_runs(count, quiet: "calm")
    1.upto(count) { |n| panel_run("run-%02d" % n, {"strict" => (n == 1) ? "reject" : "approve", quiet => "approve"}) }
  end

  def main(*argv, at: dir)
    out = StringIO.new
    err = StringIO.new
    [described_class.main(["flow", "--workflows-dir", at, *argv], out: out, err: err), out.string, err.string]
  end

  def document(*argv)
    code, out, err = main(*argv, "--json")
    expect([code, err]).to eq([0, ""])
    JSON.parse(out)
  end

  def tree(path)
    Dir.glob(File.join(path, "**", "*"), File::FNM_DOTMATCH).sort.to_h do |each|
      stat = File.lstat(each)
      [each, [stat.size, stat.mtime, stat.file? ? Digest::SHA256.file(each).hexdigest : nil]]
    end
  end

  describe "reading" do
    it "changes nothing in the archive it reads or in the original of a copy, and needs no write access" do
      panel_runs(20)
      put("run-live", steps: {"judge-0" => [attempt]}, state: "running", ended: nil)
      copy = File.join(root, "copy")
      FileUtils.cp_r(dir, copy)
      before = [tree(dir), tree(copy)]

      first = main(at: copy)

      expect(first.values_at(0, 2)).to eq([0, ""])
      expect(first[1]).to include("candidates: 1", "reviewer calm")
      expect([tree(dir), tree(copy)]).to eq(before)

      Dir.glob(File.join(copy, "**", "*")).sort.reverse_each { |path| File.chmod(File.directory?(path) ? 0o555 : 0o444, path) }
      File.chmod(0o555, copy)
      expect(main(at: copy)).to eq(first)
    end

    it "leaves out and counts runs after the cutoff, excluded, live, of another workflow and unreadable" do
      panel_run("run-kept", {"calm" => "approve"}, definition: "d1")
      panel_run("run-other-definition", {"calm" => "approve"}, definition: "d2")
      panel_run("run-at-cutoff", {"calm" => "approve"}, ended: "2026-12-02T00:00:00Z")
      panel_run("run-demo", {"calm" => "approve"})
      panel_run("run-live", {"calm" => "approve"}, state: "running", ended: nil)
      panel_run("run-elsewhere", {"calm" => "approve"}, workflow: "other")
      File.write(File.join(dir, "archive", "run-broken.json"), "{")

      header = document("--until", "2026-12-02T00:00:00Z", "--exclude", "run-demo")["header"]

      expect(header).to eq(
        "workflow" => "flow", "until" => "2026-12-02T00:00:00Z", "runs" => 2,
        "first_start" => "2026-12-01T09:00:00Z", "last_start" => "2026-12-01T09:00:00Z",
        "excluded" => ["run-demo"], "unfinished" => 1, "after_until" => 1, "other_workflows" => 1, "unreadable" => 1,
        "evidence_problems" => {}, "definitions" => {Digest::SHA256.hexdigest("d1") => 1, Digest::SHA256.hexdigest("d2") => 1}
      )
    end

    it "counts a finished run with no end time as unfinished" do
      panel_run("run-1", {"calm" => "approve"})
      panel_run("run-2", {"calm" => "approve"}, ended: nil)
      expect(document["header"]).to include("runs" => 1, "unfinished" => 1)
    end

    it "counts a run that ended but was not moved to the archive as unfinished" do
      panel_run("run-1", {"calm" => "approve"})
      panel_run("run-2", {"calm" => "approve"}, state: "failed")
      expect(document["header"]).to include("runs" => 1, "unfinished" => 1, "other_workflows" => 0)
    end

    it "notes on stderr each --exclude that matches no run of the workflow, and keeps stdout one document" do
      panel_run("run-1", {"calm" => "approve"})
      panel_run("run-2", {"calm" => "approve"}, workflow: "other")
      code, out, err = main("--json", "--exclude", "run-2", "--exclude", "run-typo", "--exclude", "run-typo")
      expect(code).to eq(0)
      expect(JSON.parse(out)["header"]).to include("runs" => 1, "excluded" => [])
      expect(err.lines(chomp: true)).to eq(["note: --exclude run-2 matches no run of flow", "note: --exclude run-typo matches no run of flow"])
    end

    it "leaves out and counts an evidence copy whose bytes changed" do
      panel_runs(20)
      File.write(File.join(dir, "evidence", "run-20", "judge-1.1.out.0.md"), "reviewer: calm\nverdict: reject\n")

      result = document

      expect(result["header"]["evidence_problems"]).to eq("changed" => 1)
      expect(result["candidates"]).to eq([])
      expect(main[1]).to include("evidence copies not read: changed 1")
    end
  end

  describe "the quiet_reviewer rule" do
    it "lists a reviewer that never rejected beside one that did, with every run id and an even share of the tokens" do
      panel_runs(20)

      candidates = document["candidates"]

      expect(candidates.size).to eq(1)
      expect(candidates.first).to include("rule" => "quiet_reviewer", "kind" => "reviewer",
        "saving" => {"tokens" => 3_000, "minutes" => nil, "basis" => "estimated", "missing_usage" => 0, "missing_times" => 0})
      expect(candidates.first["seen"]).to eq("reviewer" => "calm", "group" => "panel", "verdicts" => 20, "rejections" => 0, "verdicts_not_understood" => 0,
        "other_reviewers" => {"strict" => {"verdicts" => 20, "rejections" => 1, "verdicts_not_understood" => 0}})
      expect(candidates.first["runs"]).to eq((1..20).map { |n| "run-%02d" % n }.reverse)
    end

    it "prints the first five runs and the total as text, and ends by saying it gives no verdict and that savings can overlap" do
      panel_runs(20)
      text = main[1]
      expect(text).to include("runs: 20 (run-20, run-19, run-18, run-17, run-16, ...)", "saving: 3,000 tokens, minutes unknown (estimated)")
      expect(text.lines.last).to include("gives no verdict", "Do not add up the savings")
      expect(document["note"]).to eq(text.lines.last.chomp)
    end

    it "leaves out a reviewer that rejected once" do
      panel_runs(20)
      panel_run("run-21", {"strict" => "approve", "calm" => "reject"})
      expect(document["candidates"]).to eq([])
    end

    it "counts verdicts in words it does not know apart, and not towards the 20" do
      panel_runs(20)
      panel_run("run-21", {"strict" => "approve", "calm" => "changes requested"})
      expect(document["candidates"].first["seen"]).to include("reviewer" => "calm", "verdicts" => 20, "rejections" => 0, "verdicts_not_understood" => 1)

      panel_run("run-20", {"strict" => "approve", "calm" => "changes requested"})
      expect(document["candidates"]).to eq([])
    end

    it "leaves out a reviewer with 19 verdicts" do
      panel_runs(19)
      panel_run("run-20", {"strict" => "approve"})
      expect(document["candidates"]).to eq([])
    end

    it "leaves out 20 verdicts that are all in one run, and lists them with a second run" do
      engine_run = lambda do |id, count|
        rounds = (1..count).map do |n|
          rows = {"strict" => (n == 1) ? "comment" : "approve", "calm" => "approve"}.map { |name, word| {"reviewer" => name, "verdict" => word, "counted" => true} }
          {"round" => n, "pane" => "%1", "usage" => usage(200), "reviews" => rows}
        end
        put(id, steps: {"work" => [attempt(usage: usage(5_000), reviews: rounds.last["reviews"], rounds: rounds)]})
      end
      engine_run.call("run-1", 20)
      expect(document["candidates"]).to eq([])

      engine_run.call("run-2", 1)
      expect(document["candidates"].first["seen"]).to include("reviewer" => "calm", "verdicts" => 21)
    end

    it "leaves out a reviewer when no other one of its group rejected" do
      1.upto(20) { |n| panel_run("run-#{n}", {"strict" => "approve", "calm" => "approve"}) }
      expect(document["candidates"]).to eq([])
    end

    it "takes each verdict from the attempt's own evidence, not from the file its number names" do
      panel_runs(19)
      id = "run-20"
      own = evidence(id, "judge-1.1.out.0.md", "reviewer: calm\nverdict: approve\n")
      evidence(id, "judge-1.2.out.0.md", "reviewer: calm\nverdict: reject\n")
      put(id, groups: {"judge-0" => "panel", "judge-1" => "panel"}, steps: {
        "judge-0" => [attempt(usage: usage(300), evidence: [evidence(id, "judge-0.1.out.0.md", "reviewer: strict\nverdict: approve\n")])],
        "judge-1" => [attempt(1, "not_delivered"), attempt(2, usage: usage(100), evidence: [own])]
      })

      candidate = document["candidates"].first

      expect(candidate["seen"]).to include("reviewer" => "calm", "verdicts" => 20, "rejections" => 0)
      expect(candidate["runs"]).to include(id)
      expect(candidate["saving"]).to include("tokens" => 19 * 150 + 200, "missing_usage" => 0)
    end

    # A group of two reviewers and a step that gives no verdict; `claim` is what the reviewers' attempts store.
    def group_with_a_worker(claim)
      1.upto(20) do |n|
        id = "run-#{n}"
        reviews = {"judge-0" => "strict", "judge-1" => "calm"}.to_h do |step, name|
          text = "reviewer: #{name}\nverdict: #{(n == 1 && name == "strict") ? "reject" : "approve"}\n"
          [step, [attempt(**claim, evidence: [evidence(id, "#{step}.1.out.0.md", text)])]]
        end
        steps = {"worker" => [attempt(usage: usage(7_000))]}.merge(reviews)
        put(id, steps: steps, groups: steps.to_h { |step, _| [step, "panel"] })
      end
    end

    it "leaves out the tokens of a sibling that gives no verdict and has a usage of its own" do
      group_with_a_worker({usage: usage(100)})
      expect(document["candidates"].first["saving"]).to include("tokens" => 2_000, "missing_usage" => 0)
    end

    it "keeps the tokens of such a sibling whole when the reviewers' usage is stored on it" do
      group_with_a_worker({usage: nil, usage_shared: {"group" => "panel", "step" => "worker", "attempt" => 1}})
      expect(document["candidates"].first["saving"]).to include("tokens" => 70_000, "missing_usage" => 0)
    end

    it "counts an attempt with no usage of its own or shared, and an unknown saving when none has any" do
      panel_runs(20)
      panel_run("run-21", {"strict" => "approve", "calm" => "approve"}, tokens: nil)
      expect(document["candidates"].first["saving"]).to include("tokens" => 3_000, "missing_usage" => 1)

      1.upto(21) { |n| panel_run("run-%02d" % n, {"strict" => (n == 1) ? "reject" : "approve", "calm" => "approve"}, tokens: nil) }
      expect(document["candidates"].first["saving"]).to include("tokens" => nil, "missing_usage" => 21)
    end

    it "reads the engine's reviewers of a step, counts only counted rows and leaves the author's tokens out" do
      1.upto(20) do |n|
        rows = [{"reviewer" => "strict", "verdict" => (n == 1) ? "comment" : "approve", "counted" => true},
          {"reviewer" => "calm", "verdict" => "approve", "counted" => true},
          {"reviewer" => "absent", "verdict" => "approve", "counted" => false}]
        put("run-#{n}", steps: {"work" => [attempt(usage: usage(5_000), reviews: rows, rounds: [{"round" => 1, "pane" => "%1", "usage" => usage(200), "reviews" => rows}])]})
      end

      candidates = document["candidates"]

      expect(candidates.map { |each| each["seen"].slice("reviewer", "step", "verdicts") }).to eq([{"reviewer" => "calm", "step" => "work", "verdicts" => 20}])
      expect(candidates.first["saving"]).to include("tokens" => 2_000, "missing_usage" => 0)
    end

    it "reads an engine reviewer's rejection in a round that decided nothing" do
      approvals = %w[strict calm].map { |name| {"reviewer" => name, "verdict" => "approve", "counted" => true} }
      engine_run = lambda do |n, first_round|
        rounds = [first_round, approvals].each_with_index.map { |rows, index| {"round" => index + 1, "pane" => "%1", "usage" => usage(200), "reviews" => rows} }
        put("run-#{n}", steps: {"work" => [attempt(usage: usage(5_000), reviews: approvals, rounds: rounds)]})
      end
      1.upto(20) { |n| engine_run.call(n, [{"reviewer" => "strict", "verdict" => "comment", "counted" => true}]) }
      expect(document["candidates"].map { |each| each["seen"]["reviewer"] }).to eq(["calm"])

      engine_run.call(20, [{"reviewer" => "calm", "verdict" => "comment", "counted" => true}])
      expect(document["candidates"]).to eq([])
    end

    it "counts an engine reviewer once in a round that was read again after another reviewer ran again" do
      calm = {"reviewer" => "calm", "verdict" => "approve", "counted" => true}
      missing = {"reviewer" => "strict", "verdict" => nil, "counted" => false}
      twice_read = lambda do |n|
        full = [{"reviewer" => "strict", "verdict" => (n == 1) ? "comment" : "approve", "counted" => true}, calm]
        rounds = [[missing, calm], full].map { |rows| {"round" => 1, "pane" => "%1", "usage" => usage(200), "reviews" => rows} }
        put("run-#{n}", steps: {"work" => [attempt(usage: usage(5_000), reviews: full, rounds: rounds)]})
      end
      1.upto(19) { |n| twice_read.call(n) }
      expect(document["candidates"]).to eq([])

      twice_read.call(20)
      expect(document["candidates"].first["seen"]).to include("reviewer" => "calm", "verdicts" => 20)
    end

    it "prints an escape sequence in a reviewer's name escaped, and a long name cut" do
      panel_runs(20, quiet: "\e[31mcalm#{"x" * 200}")
      text = main[1]
      expect(text).not_to include("\e")
      expect(text).to include("\\e[31mcalm")
      expect(text).not_to include("x" * 80)
    end
  end

  def candidates(rule) = document["candidates"].select { |each| each["rule"] == rule }

  # A time on the day every run here starts, so many minutes after nine.
  def at(minutes) = (Time.utc(2026, 12, 1, 9) + (minutes * 60).round).iso8601

  def span(from, to) = {started_at: at(from), ended_at: at(to)}

  describe "the constant_output rule" do
    def note_run(n, text, **rest)
      id = "run-%02d" % n
      put(id, steps: {"note" => [attempt(usage: usage(100), evidence: [evidence(id, "note.1.out.0.md", text)], **rest)]})
    end

    it "lists a step whose output opens with the same line in 20 runs, with the step's measured tokens and minutes" do
      1.upto(20) { |n| note_run(n, "\n---\nnothing to do\n\nrun #{n}\n") }

      expect(candidates("constant_output")).to match([include(
        "kind" => "check", "runs" => (1..20).map { |n| "run-%02d" % n }.reverse,
        "seen" => {"step" => "note", "first_line" => "nothing to do", "runs" => 20, "attempts" => 20,
                   "attempts_with_no_readable_output" => 0, "failures" => {}},
        "saving" => {"tokens" => 2_000, "minutes" => 200.0, "basis" => "measured", "missing_usage" => 0, "missing_times" => 0}
      )])
      expect(main[1]).to include("first line nothing to do", "failures (none)", "2,000 tokens, 200.0 minutes (measured)")
    end

    it "leaves out a step with one differing first line" do
      1.upto(20) { |n| note_run(n, "nothing to do\n") }
      note_run(21, "started the next one\n")
      expect(candidates("constant_output")).to eq([])
    end

    it "leaves out a step with 19 runs" do
      1.upto(19) { |n| note_run(n, "nothing to do\n") }
      expect(candidates("constant_output")).to eq([])
    end

    it "leaves out a step that writes a reviewer's file, with or without a verdict" do
      1.upto(20) { |n| note_run(n, "reviewer: calm\nnotes #{n}\n") }
      expect(candidates("constant_output")).to eq([])
    end

    it "counts the attempts with no usage, and gives no token figure when none has any" do
      1.upto(20) { |n| note_run(n, "nothing to do\n", **((n <= 3) ? {usage: nil} : {})) }
      expect(candidates("constant_output").first["saving"]).to include("tokens" => 1_700, "missing_usage" => 3)

      1.upto(20) { |n| note_run(n, "nothing to do\n", usage: nil) }
      expect(candidates("constant_output").first["saving"]).to include("tokens" => nil, "minutes" => 200.0, "missing_usage" => 20)
    end

    it "leaves attempts that were not delivered out of every count" do
      1.upto(20) do |n|
        id = "run-#{n}"
        put(id, steps: {"note" => [attempt(1, "not_delivered"), attempt(2, usage: usage(100), evidence: [evidence(id, "note.2.out.0.md", "nothing to do\n")])]})
      end
      expect(candidates("constant_output").first["seen"]).to include("attempts" => 20, "attempts_with_no_readable_output" => 0)
    end

    it "counts attempts with no readable output in the listed runs only" do
      1.upto(20) { |n| note_run(n, "nothing to do\n") }
      put("run-21", steps: {"note" => [attempt(1, "failed"), attempt(2, evidence: [evidence("run-21", "note.2.out.0.md", "nothing to do\n")])]})
      put("run-22", steps: {"note" => [attempt(1, "failed")]})
      expect(candidates("constant_output").first["seen"]).to include("runs" => 21, "attempts" => 22, "attempts_with_no_readable_output" => 1)
    end

    it "counts an attempt that ends before it starts, or has no end, as one with no readable times" do
      1.upto(18) { |n| note_run(n, "nothing to do\n") }
      note_run(19, "nothing to do\n", **span(10, 0))
      note_run(20, "nothing to do\n", ended_at: nil)
      expect(candidates("constant_output").first["saving"]).to include("minutes" => 180.0, "missing_times" => 2)
      expect(main[1]).to include("attempts with no usage: 0, with no readable times: 2")
    end

    it "counts time that attempts of one run share once, and splits a usage that siblings share as an estimate" do
      1.upto(20) do |n|
        id = "run-#{n}"
        note = evidence(id, "note.1.out.0.md", "nothing to do\n")
        put(id, groups: {"work" => "pair", "note" => "pair"}, steps: {
          "work" => [attempt(usage: usage(300))],
          "note" => [attempt(1, usage: nil, usage_shared: {"group" => "pair", "step" => "work", "attempt" => 1}, evidence: [note], **span(0, 10)),
            attempt(2, usage: usage(50), evidence: [note], **span(5, 12)), attempt(3, "not_delivered", **span(12, 60))]
        })
      end
      expect(candidates("constant_output").first["saving"]).to eq("tokens" => 4_000, "minutes" => 240.0, "basis" => "estimated", "missing_usage" => 0, "missing_times" => 0)
    end
  end

  describe "the restated_verdicts rule" do
    def judged(id, step, n, reviewer, verdict, **times)
      attempt(n, usage: usage(10), evidence: [evidence(id, "#{step}.#{n}.out.0.md", "reviewer: #{reviewer}\nverdict: #{verdict}\n")], **times)
    end

    def tally(id, n, said, outcome: "passed", **rest)
      text = "# Round #{id} #{n}\n" + said.map { |reviewer, verdict| "#{reviewer}: #{verdict}\n" }.join
      attempt(n, outcome, usage: usage(40), evidence: [evidence(id, "tally.#{n}.out.0.md", text)], **rest)
    end

    # One round: two reviewers side by side, then a step that writes what `said` gives for them.
    def tally_run(n, said: {"strict" => "approve", "calm" => "approve"}, **rest)
      id = "run-%02d" % n
      put(id, groups: {"judge-0" => "panel", "judge-1" => "panel"}, steps: {
        "judge-0" => [judged(id, "judge-0", 1, "strict", "approve", **span(0, 5))],
        "judge-1" => [judged(id, "judge-1", 1, "calm", "approve", **span(0, 5))],
        "tally" => [tally(id, 1, said, **span(5, 7), **rest)]
      })
    end

    it "lists a step that repeated its reviewers' verdicts in 20 rounds, with its failures by code" do
      1.upto(19) { |n| tally_run(n) }
      tally_run(20, outcome: "failed", code: "moved")

      expect(candidates("restated_verdicts")).to match([include(
        "kind" => "check", "runs" => (1..20).map { |n| "run-%02d" % n }.reverse,
        "seen" => {"step" => "tally", "rounds" => 20, "mismatches" => 0, "tallies" => 20, "tallies_not_compared" => 0,
                   "restated" => {"strict" => 20, "calm" => 20}, "attempts" => 20, "failures" => {"moved" => 1}},
        "saving" => {"tokens" => 800, "minutes" => 40.0, "basis" => "measured", "missing_usage" => 0, "missing_times" => 0}
      )])
    end

    it "leaves out a step with one mismatched verdict" do
      1.upto(20) { |n| tally_run(n) }
      tally_run(21, said: {"strict" => "approve", "calm" => "reject"})
      expect(candidates("restated_verdicts")).to eq([])
    end

    it "leaves out a step with 19 rounds and one that names a single reviewer" do
      1.upto(19) { |n| tally_run(n) }
      tally_run(20, said: {"strict" => "approve", "someone" => "approve"})
      expect(candidates("restated_verdicts")).to eq([])
    end

    it "reads the first 10 lines: a verdict on line 10 counts and one on line 11 does not" do
      verdicts = {"strict" => "approve", "calm" => "approve"}
      fillers = ->(count) { (1..count).to_h { |n| ["filler #{n}", "approve"] } }
      1.upto(19) { |n| tally_run(n) }
      # Line 1 is a heading, so 8 fillers put the two verdicts on lines 10 and 11.
      tally_run(20, said: fillers.call(8).merge(verdicts))
      expect(candidates("restated_verdicts")).to eq([])

      tally_run(20, said: fillers.call(7).merge(verdicts))
      expect(candidates("restated_verdicts").first["seen"]).to include("rounds" => 20)
    end

    # A run given as [verdict, from, to] for each attempt of a reviewer's step, and [what it says, from, to] for each tally.
    # A nil in place of the first is an attempt that was never delivered. `judge-2` is a second step of the reviewer calm.
    def timed_run(id, tally:, **judges)
      steps = judges.to_h do |key, attempts|
        step = key.to_s.tr("_", "-")
        [step, attempts.map.with_index(1) do |(verdict, from, to), n|
          next attempt(n, "not_delivered", **span(from, to)) unless verdict
          judged(id, step, n, (step == "judge-0") ? "strict" : "calm", verdict, **span(from, to))
        end]
      end
      tallies = tally.map.with_index(1) do |(said, from, to), n|
        said ? tally(id, n, {"strict" => said[0], "calm" => said[1]}, **span(from, to)) : attempt(n, "not_delivered", **span(from, to))
      end
      put(id, groups: steps.to_h { |step, _| [step, "panel"] }, steps: steps.merge("tally" => tallies))
    end

    def twenty_runs(**run) = 1.upto(20) { |n| timed_run("run-%02d" % n, **run) }

    def compared = candidates("restated_verdicts").first&.fetch("seen")&.slice("rounds", "tallies_not_compared")

    it "joins by time, not by attempt number, when an undelivered attempt shifted the numbers" do
      rounds = [[%w[reject approve], 5, 7], [%w[approve reject], 15, 17], [%w[reject approve], 25, 27]]
      judges = {judge_0: [["reject", 0, 5], [nil, 8, 9], ["approve", 10, 15], ["reject", 20, 25]],
                judge_1: [["approve", 0, 5], ["reject", 10, 15], ["approve", 20, 25]]}
      twenty_runs(tally: rounds, **judges)
      expect(compared).to eq("rounds" => 60, "tallies_not_compared" => 0)

      timed_run("run-21", tally: rounds.first(2) + [[%w[approve approve], 25, 27]], **judges)
      expect(compared).to be_nil
    end

    it "takes the verdict that ended last, not the one with the highest attempt number, when a reviewer has two steps" do
      twenty_runs(judge_0: [["approve", 0, 5]], judge_1: [[nil, 0, 1], ["approve", 1, 2]], judge_2: [["reject", 3, 5]], tally: [[%w[approve reject], 5, 7]])
      expect(compared).to eq("rounds" => 20, "tallies_not_compared" => 0)
    end

    it "passes over an attempt that was not delivered between a verdict and its tally" do
      twenty_runs(judge_0: [["approve", 0, 5]], judge_1: [["reject", 0, 5], [nil, 5, 6]], tally: [[%w[approve reject], 6, 8]])
      expect(compared).to eq("rounds" => 20, "tallies_not_compared" => 0)
    end

    it "passes over a verdict whose attempt was still running when the tally started" do
      twenty_runs(judge_0: [["approve", 0, 5]], judge_1: [["approve", 0, 5], ["reject", 5, 12]], tally: [[%w[approve approve], 6, 8]])
      expect(compared).to eq("rounds" => 20, "tallies_not_compared" => 0)
    end

    it "counts a round tallied twice once" do
      1.upto(19) { |n| tally_run(n) }
      timed_run("run-20", judge_0: [["approve", 0, 5]], judge_1: [["reject", 0, 5]], tally: [[%w[approve reject], 5, 7], [%w[approve reject], 8, 9]])
      expect(candidates("restated_verdicts").first["seen"]).to include("rounds" => 20, "tallies" => 21)

      FileUtils.rm(File.join(dir, "archive", "run-01.json"))
      expect(compared).to be_nil
    end

    it "leaves out 20 rounds that are all in one run, and lists them with a second run" do
      starts = (0...20).map { |n| n * 10 }
      timed_run("run-21", judge_0: starts.map { |from| ["approve", from, from + 5] }, judge_1: starts.map { |from| ["approve", from, from + 5] },
        tally: starts.map { |from| [%w[approve approve], from + 5, from + 7] })
      expect(compared).to be_nil

      tally_run(1)
      expect(compared).to eq("rounds" => 21, "tallies_not_compared" => 0)
    end

    # A 21st run whose second reviewer gave no verdict in its last attempt.
    def half_known_run(strict:)
      id = "run-21"
      put(id, groups: {"judge-0" => "panel", "judge-1" => "panel"}, steps: {
        "judge-0" => [judged(id, "judge-0", 1, "strict", "approve", **span(0, 5))],
        "judge-1" => [judged(id, "judge-1", 1, "calm", "reject", **span(0, 2)), attempt(2, "failed", **span(2, 5))],
        "tally" => [tally(id, 1, {"strict" => strict, "calm" => "approve"}, **span(5, 7))]
      })
    end

    it "does not compare a round when a reviewer's last delivered attempt gave no verdict, unless another verdict differs" do
      1.upto(20) { |n| tally_run(n) }
      half_known_run(strict: "approve")
      expect(candidates("restated_verdicts").first["seen"]).to include("rounds" => 20, "tallies_not_compared" => 1)

      half_known_run(strict: "reject")
      expect(candidates("restated_verdicts")).to eq([])
    end
  end

  describe "the repeated_check rule" do
    def checked(head, from, to, exit_code: 0, command: "run tests")
      attempt(head: {"before" => "old", "after" => head}.compact, usage: usage(10), **span(from - 1, to),
        check: {"command" => command, "started_at" => at(from), "ended_at" => at(to), "exit_code" => exit_code})
    end

    def check_run(n, first: {}, second: {}, heads: %w[abc abc], seconds: 60)
      put("run-#{n}", steps: {"build" => [checked(heads.first, 1, 3, **first)], "recheck" => [checked(heads.last, 5, 5 + seconds / 60.0, **second)]})
    end

    it "lists a pair of steps that ran the same check on the same commit in 2 runs, with the minutes of each later check that passed" do
      check_run(1)
      check_run(2, seconds: 90, second: {exit_code: 1})

      expect(candidates("repeated_check")).to match([include(
        "kind" => "check", "runs" => %w[run-2 run-1],
        "seen" => {"earlier_step" => "build", "later_step" => "recheck", "command" => "run tests", "repeats" => 2, "repeats_that_did_not_pass" => 1,
                   "note" => "the same commit does not prove the same working tree"},
        "saving" => {"tokens" => 0, "minutes" => 1.0, "basis" => "measured", "missing_usage" => 0, "missing_times" => 0}
      )])
      expect(main[1]).to include("the same commit does not prove the same working tree")
    end

    it "pairs a third check with the one just before it, so its time counts once" do
      1.upto(2) do |n|
        put("run-#{n}", steps: {"build" => [checked("abc", 1, 3)], "recheck" => [checked("abc", 5, 7)], "last" => [checked("abc", 8, 12)]})
      end
      found = candidates("repeated_check").map { |each| [each["seen"].values_at("earlier_step", "later_step"), each["saving"]["minutes"]] }
      expect(found).to contain_exactly([%w[build recheck], 4.0], [%w[recheck last], 8.0])
    end

    {
      "the commit differs" => {heads: %w[abc def]},
      "the commit is not known" => {heads: [nil, nil]},
      "the later check took under 60 seconds" => {seconds: 59},
      "the earlier check failed" => {first: {exit_code: 1}},
      "the command differs" => {second: {command: "run lint"}}
    }.each do |reason, change|
      it "leaves a run out when #{reason}, and a pair seen in 1 run" do
        check_run(1)
        check_run(2, **change)
        expect(candidates("repeated_check")).to eq([])
      end
    end

    it "reads an attempt whose stored head is no table as one whose commit is not known" do
      1.upto(2) { |n| put("run-#{n}", steps: {"build" => [checked("abc", 1, 3)], "recheck" => [checked("abc", 5, 7).merge("head" => "abc")]}) }
      expect(candidates("repeated_check")).to eq([])
    end

    it "leaves out checks that ran side by side" do
      1.upto(2) { |n| put("run-#{n}", steps: {"build" => [checked("abc", 1, 5)], "recheck" => [checked("abc", 2, 6)]}) }
      expect(candidates("repeated_check")).to eq([])
    end
  end

  describe "the repeated_failure rule" do
    def worked(n, outcome, from, to, tokens: 100, **rest) = attempt(n, outcome, usage: tokens && usage(tokens), **span(from, to), **rest)

    # A build that a failed check sends back once: the rework is build 2 and check 2.
    def looped_run(n, code: "check_failed", goto: "build", except: nil)
      put("run-#{n}", on_fail: {"check" => goto && {"goto" => goto, "max" => 1, "except" => except}.compact}, steps: {
        "build" => [worked(1, "passed", 0, 10), worked(2, "passed", 12, 15)],
        "check" => [worked(1, "failed", 10, 12, code: code), worked(2, "passed", 15, 16)],
        "last" => [worked(1, "passed", 16, 30)]
      })
    end

    it "lists a code that failed a step in 2 runs, aimed at the step it goes back to, with the rework as an estimate" do
      looped_run(1)
      looped_run(2)

      expect(candidates("repeated_failure")).to match([include(
        "kind" => "prompt line", "title" => "Add a line to the prompt of step build against check_failed failures of step check", "runs" => %w[run-2 run-1],
        "seen" => {"step" => "check", "outcome" => "failed", "code" => "check_failed", "failures" => 2, "failures_with_no_later_attempt" => 0, "prompt_of_step" => "build"},
        "saving" => {"tokens" => 400, "minutes" => 8.0, "basis" => "estimated", "missing_usage" => 0, "missing_times" => 0}
      )])
    end

    it "leaves out a code that failed a step in 1 run, however often" do
      put("run-1", steps: {"check" => [worked(1, "failed", 0, 1, code: "a"), worked(2, "failed", 1, 2, code: "a"), worked(3, "passed", 2, 3)]})
      looped_run(2, code: "b")
      expect(candidates("repeated_failure")).to eq([])
    end

    it "aims at the failing step itself when the newest definition goes back to no step" do
      looped_run(1)
      looped_run(2, goto: nil)
      expect(candidates("repeated_failure").first["seen"]).to include("prompt_of_step" => "check")
    end

    it "aims at the failing step itself for a rejected review and for a code its on_fail excepts" do
      [{code: "review_rejected"}, {code: "guard", except: ["guard"]}].each do |change|
        1.upto(2) { |n| looped_run(n, **change) }
        expect(candidates("repeated_failure").first["seen"]).to include("prompt_of_step" => "check")
      end
    end

    it "counts each attempt once when failures follow each other" do
      1.upto(2) do |n|
        put("run-#{n}", steps: {"check" => [worked(1, "failed", 0, 1), worked(2, "failed", 2, 4), worked(3, "passed", 5, 9), worked(4, "passed", 9, 20)]})
      end
      found = candidates("repeated_failure").first
      expect(found["seen"]).to include("code" => "no code", "failures" => 4)
      expect(found["saving"]).to include("tokens" => 400, "minutes" => 12.0)
    end

    def undelivered(n, from, to, **rest) = worked(n, "not_delivered", from, to, tokens: nil, code: "busy", **rest)

    it "lists a line that was not delivered as a check, whose saving is its own time and not the attempt delivered next" do
      1.upto(2) { |n| put("run-#{n}", steps: {"check" => [undelivered(1, 0, 1), worked(2, "passed", 2, 9)], "last" => [worked(1, "passed", 9, 20)]}) }

      expect(candidates("repeated_failure")).to match([include(
        "kind" => "check", "title" => "Check for busy before the line of step check is typed",
        "seen" => {"step" => "check", "outcome" => "not_delivered", "code" => "busy", "failures" => 2, "failures_with_no_later_attempt" => 0,
                   "note" => "the saving leaves out the attempt delivered next, whose work was needed anyway"},
        "saving" => {"tokens" => 0, "minutes" => 2.0, "basis" => "estimated", "missing_usage" => 0, "missing_times" => 0}
      )])
    end

    it "counts another step's work between undelivered attempts and the next delivered one, once" do
      1.upto(2) do |n|
        put("run-#{n}", steps: {
          "check" => [undelivered(1, 0, 1), undelivered(2, 2, 3), worked(3, "passed", 8, 15)],
          "build" => [worked(1, "passed", 4, 8, tokens: 30), worked(2, "passed", 8, 20, tokens: 5_000)]
        })
      end
      expect(candidates("repeated_failure").first["saving"]).to include("tokens" => 60, "minutes" => 12.0)
    end

    it "counts an undelivered attempt with no readable end once, and the own time of one never followed" do
      put("run-1", steps: {"check" => [undelivered(1, 0, 1, ended_at: nil), worked(2, "passed", 2, 9)]})
      put("run-2", steps: {"check" => [undelivered(1, 0, 3)], "last" => [worked(1, "passed", 4, 9)]})
      found = candidates("repeated_failure").first
      expect(found["seen"]).to include("failures" => 2, "failures_with_no_later_attempt" => 1)
      expect(found["saving"]).to include("tokens" => 0, "minutes" => 3.0, "missing_times" => 1)
    end

    it "saves nothing for a failure whose step was not delivered again, whatever ran after it" do
      1.upto(2) do |n|
        put("run-#{n}", steps: {"check" => [worked(1, "failed", 0, 1), worked(2, "not_delivered", 2, 3)], "last" => [worked(1, "passed", 4, 9)]})
      end
      found = candidates("repeated_failure").find { |each| each["seen"]["outcome"] == "failed" }
      expect(found["seen"]).to include("failures" => 2, "failures_with_no_later_attempt" => 2)
      expect(found["saving"]).to eq("tokens" => 0, "minutes" => 0, "basis" => "estimated", "missing_usage" => 0, "missing_times" => 0)
    end

    it "counts rework with no usage or no end, and a failure with no readable end" do
      put("run-1", steps: {"check" => [worked(1, "failed", 0, 1), worked(2, "passed", 2, 4, tokens: nil, ended_at: nil)]})
      put("run-2", steps: {"check" => [worked(1, "failed", 0, 1, ended_at: "soon"), worked(2, "passed", 2, 4)]})
      found = candidates("repeated_failure").first
      expect(found["seen"]).to include("failures" => 2, "failures_with_no_later_attempt" => 0)
      expect(found["saving"]).to include("tokens" => nil, "minutes" => nil, "missing_usage" => 1, "missing_times" => 2)
    end
  end

  describe "the long_wait rule" do
    def reason(code, from, to, **rest) = {"code" => code, "since" => at(from), "until" => to && at(to)}.compact.merge(rest.transform_keys(&:to_s))

    def waiting_run(n, *own, unowned: []) = put("run-#{n}", steps: {"build" => [attempt(reasons: own, **span(0, 60))]}, reasons: unowned)

    it "lists a wait of 30 minutes over 2 runs, from attempts and from the run's own reasons" do
      waiting_run(1, reason("lock", 0, 10))
      waiting_run(2, unowned: [reason("lock", 70, 90, step: "build")])

      expect(candidates("long_wait")).to match([include(
        "kind" => "check", "title" => "Shorten the lock wait of step build", "runs" => %w[run-2 run-1],
        "seen" => {"step" => "build", "code" => "lock", "waits" => 2, "longest_minutes" => 20.0},
        "saving" => {"tokens" => 0, "minutes" => 30.0, "basis" => "measured", "missing_usage" => 0, "missing_times" => 0}
      )])
    end

    it "leaves out a wait one second short of 30 minutes, and one of 1 run" do
      waiting_run(1, reason("lock", 0, 10), reason("person", 0, 50))
      waiting_run(2, reason("lock", 0, 20 - 1 / 60.0))
      expect(candidates("long_wait")).to eq([])
    end

    it "does not add up different codes, or the same code of different steps" do
      waiting_run(1, reason("lock", 0, 20), reason("person", 0, 20))
      waiting_run(2, reason("person", 0, 5), unowned: [reason("lock", 0, 20, step: "ship")])
      expect(candidates("long_wait")).to eq([])
    end

    it "leaves out an agent's wait for its own sub-agents" do
      1.upto(2) { |n| waiting_run(n, reason("turn_ended_background", 0, 50)) }
      expect(candidates("long_wait")).to eq([])
    end

    it "counts time that reasons of one attempt share once" do
      waiting_run(1, reason("lock", 0, 15), reason("lock", 5, 15))
      waiting_run(2, reason("lock", 0, 10))
      expect(candidates("long_wait")).to eq([])

      waiting_run(2, reason("lock", 0, 15))
      expect(candidates("long_wait").first["saving"]).to include("minutes" => 30.0)
    end

    it "ends an open wait at the attempt's end, and skips and counts one that has no end" do
      waiting_run(1, reason("lock", 20, nil))
      waiting_run(2, reason("lock", 0, 5), unowned: [reason("lock", 70, nil, step: "build")])
      found = candidates("long_wait").first
      expect(found["seen"]).to include("waits" => 3, "longest_minutes" => 40.0)
      expect(found["saving"]).to include("minutes" => 45.0, "missing_times" => 1)

      waiting_run(2, unowned: [reason("lock", 70, nil, step: "build")])
      expect(candidates("long_wait")).to eq([])
    end
  end

  describe "the unused_limit rule" do
    # A run whose step `check` failed so many times before it passed.
    def limited_run(n, failures: 0, max: 5)
      attempts = (1..failures).map { |each| attempt(each, "failed", code: "code #{n}") } + [attempt(failures + 1)]
      put("run-%02d" % n, steps: {"build" => [attempt], "check" => attempts}, on_fail: {"build" => "stop", "check" => {"goto" => "build", "max" => max}})
    end

    it "lists a limit more than twice the most failures of any of 20 runs, with a saving of nothing" do
      1.upto(20) { |n| limited_run(n, failures: (n == 3) ? 2 : 0) }

      expect(candidates("unused_limit")).to match([include(
        "kind" => "limit", "title" => "Lower on_fail.max of step check from 5 to 2", "runs" => (1..20).map { |n| "run-%02d" % n }.reverse,
        "seen" => {"step" => "check", "max" => 5, "most_failures_in_a_run" => 2, "runs_with_a_failure" => 1, "note" => "no stored run would have stopped sooner"},
        "saving" => {"tokens" => 0, "minutes" => 0, "basis" => "measured", "missing_usage" => 0, "missing_times" => 0}
      )])
    end

    it "leaves out a limit of exactly twice the most failures" do
      1.upto(20) { |n| limited_run(n, failures: (n == 3) ? 2 : 0, max: 4) }
      expect(candidates("unused_limit")).to eq([])
    end

    it "suggests no limit under 1 for a step that never failed, so one of 1 or 2 is left out and one of 3 is listed" do
      [1, 2].each do |max|
        1.upto(20) { |n| limited_run(n, max: max) }
        expect(candidates("unused_limit")).to eq([])
      end

      1.upto(20) { |n| limited_run(n, max: 3) }
      expect(candidates("unused_limit").map { |each| each["title"] }).to eq(["Lower on_fail.max of step check from 3 to 1"])
    end

    it "leaves out a step that 19 runs reached" do
      1.upto(19) { |n| limited_run(n) }
      put("run-20", steps: {"build" => [attempt], "check" => [attempt(1, "not_delivered")]}, on_fail: {"check" => {"goto" => "build", "max" => 5}})
      expect(candidates("unused_limit")).to eq([])
    end

    it "reads the limit of the newest run's definition" do
      1.upto(19) { |n| limited_run(n, failures: 1, max: 9) }
      limited_run(20, failures: 1, max: 2)
      expect(candidates("unused_limit")).to eq([])
    end
  end

  it "keeps the keys of the JSON document and of each candidate" do
    panel_runs(20)
    1.upto(2) do |n|
      put("run-x#{n}", steps: {"build" => [attempt(1, "failed", reasons: [{"code" => "lock", "since" => at(0), "until" => at(20)}]), attempt(2, **span(10, 20))]})
    end

    result = document

    expect(result.keys).to eq(%w[header candidates note])
    expect(result["header"].keys).to eq(%w[workflow until runs first_start last_start excluded unfinished after_until other_workflows unreadable evidence_problems definitions])
    expect(result["candidates"].map { |each| each["rule"] }).to eq(%w[quiet_reviewer repeated_failure long_wait])
    expect(result["candidates"].map(&:keys).uniq).to eq([%w[rule kind title seen runs suggestion saving]])
    expect(result["candidates"].map { |each| each["saving"].keys }.uniq).to eq([%w[tokens minutes basis missing_usage missing_times]])
  end

  describe "bad input" do
    def refused(*argv)
      out = StringIO.new
      err = StringIO.new
      expect([described_class.main(argv, out: out, err: err), out.string]).to eq([2, ""])
      err.string
    end

    it "exits 2 with a message and nothing on stdout" do
      panel_run("run-1", {"calm" => "approve"})
      panel_run("run-2", {"calm" => "approve"}, workflow: "live-only", state: "running", ended: nil)
      bare = File.join(root, "bare").tap { |path| FileUtils.mkdir_p(path) }

      expect(refused("flow", "--nope")).to include("invalid option: --nope")
      expect(refused("flow", "--workflows-dir", dir, "--until", "yesterday")).to include("yesterday: not an ISO 8601 time")
      %w[2026-12-14T16:00:00 2026-12-14].each do |time|
        expect(refused("flow", "--workflows-dir", dir, "--until", time)).to include("#{time}: not an ISO 8601 time with Z or an offset")
      end
      expect(refused("--workflows-dir", dir)).to include("name one workflow", "Usage: learning-example")
      expect(refused("flow", "other", "--workflows-dir", dir)).to include("name one workflow")
      expect(refused("flow", "--workflows-dir", File.join(root, "gone"))).to include("is not a directory")
      expect(refused("flow", "--workflows-dir", bare)).to include("has no archive/ directory")
      expect(refused("unknown", "--workflows-dir", dir)).to include("no finished run of unknown")
      expect(refused("live-only", "--workflows-dir", dir)).to include("no finished run of live-only", "1 unfinished")
      expect(refused("flow", "--workflows-dir", dir, "--exclude", "run-1")).to include("1 excluded")
    end
  end

  it "groups the digits of whole numbers only" do
    amounts = [812.3456, 1234.5678, 1_234_567, 999, 0, nil].map { |value| LearningExample::Text.amount(value, "minutes") }
    expect(amounts).to eq(["812.3456 minutes", "1,234.5678 minutes", "1,234,567 minutes", "999 minutes", "0 minutes", "minutes unknown"])
  end

  it "prints help" do
    code, out, = main("--help")
    expect([code, out]).to match([0, include("--workflows-dir DIR", "--until TIME", "--exclude RUN", "--json")])
  end
end
