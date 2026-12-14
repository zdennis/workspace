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

  # `steps` maps a step id to its attempts; `groups` maps a step id to its group.
  def put(id, steps:, groups: {}, state: "completed", workflow: "flow", ended: "2026-12-01T10:00:00Z", definition: "d1")
    run = {"id" => id, "workflow" => workflow, "state" => state, "current" => steps.keys.first, "created_at" => "2026-12-01T09:00:00Z",
           "started_at" => "2026-12-01T09:00:00Z", "ended_at" => ended, "definition_sha256" => Digest::SHA256.hexdigest(definition),
           "definition" => {"steps" => steps.keys.map { |step| {"id" => step, "group" => groups[step]}.compact }},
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
        "saving" => {"tokens" => 3_000, "minutes" => nil, "basis" => "estimated", "missing_usage" => 0})
      expect(candidates.first["seen"]).to eq("reviewer" => "calm", "group" => "panel", "verdicts" => 20, "rejections" => 0,
        "other_reviewers" => {"strict" => {"verdicts" => 20, "rejections" => 1}})
      expect(candidates.first["runs"]).to eq((1..20).map { |n| "run-%02d" % n }.reverse)
    end

    it "prints the first five runs and the total as text, and ends by saying it gives no verdict" do
      panel_runs(20)
      text = main[1]
      expect(text).to include("runs: 20 (run-20, run-19, run-18, run-17, run-16, ...)", "saving: 3,000 tokens, minutes unknown (estimated)")
      expect(text.lines.last).to include("gives no verdict")
    end

    it "leaves out a reviewer that rejected once" do
      panel_runs(20)
      panel_run("run-21", {"strict" => "approve", "calm" => "reject"})
      expect(document["candidates"]).to eq([])
    end

    it "leaves out a reviewer with 19 verdicts" do
      panel_runs(19)
      panel_run("run-20", {"strict" => "approve"})
      expect(document["candidates"]).to eq([])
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

    it "prints an escape sequence in a reviewer's name escaped, and a long name cut" do
      panel_runs(20, quiet: "\e[31mcalm#{"x" * 200}")
      text = main[1]
      expect(text).not_to include("\e")
      expect(text).to include("\\e[31mcalm")
      expect(text).not_to include("x" * 80)
    end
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
