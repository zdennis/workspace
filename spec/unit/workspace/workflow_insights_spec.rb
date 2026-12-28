require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "digest"

RSpec.describe Workspace::WorkflowInsights do
  let(:dir) { Dir.mktmpdir("wf-insights") }
  let(:runs_dir) { File.join(dir, "runs") }
  let(:archive_dir) { File.join(dir, "archive") }
  let(:store) { Workspace::WorkflowRunStore.new(dir: runs_dir, archive_dir: archive_dir) }
  let(:counting) do
    Class.new(Workspace::WorkflowRunLoader) do
      def calls = (@calls ||= [])

      def resumes(run)
        calls << run.id
        super
      end
    end.new(store: store, clock: -> { Time.utc(2026, 11, 1, 12) })
  end
  let(:loader) { counting }
  let(:stats) { Workspace::WorkflowStats.new(store: store, loader: loader) }
  let(:compare) { Workspace::WorkflowCompare.new(loader: loader) }
  subject(:insights) { described_class.new(loader: loader, stats: stats, compare: compare) }

  after { FileUtils.rm_rf(dir) }

  def attempt(n, outcome, **rest)
    {"n" => n, "outcome" => outcome, "started_at" => "2026-10-30T09:00:00Z", "ended_at" => "2026-10-30T09:01:00Z"}.merge(rest.transform_keys(&:to_s))
  end

  def reject_round(reviewer: "skeptic", **row)
    {"reviews" => [{"reviewer" => reviewer, "verdict" => "reject", "path" => "/secret/path", "summary" => "SECRET PROSE", "counted" => true}.merge(row.transform_keys(&:to_s))]}
  end

  def put(id, attempts: [attempt(1, "passed")], state: "completed", created: nil, events: [], reasons: nil, step: "plan", workflow: "rpiv", extra: {})
    created ||= "2026-10-30T09:%02d:00Z" % (id[/\d+/].to_i % 60)
    run = {"id" => id, "workflow" => workflow, "workspace" => "app", "state" => state, "current" => step, "created_at" => created,
           "definition_sha256" => Digest::SHA256.hexdigest("d1"), "definition" => {"steps" => [{"id" => step}]},
           "steps" => {step => {"state" => "passed", "attempts" => attempts}}}
    run["reasons"] = reasons if reasons
    target = %w[completed cancelled failed].include?(state) ? archive_dir : runs_dir
    FileUtils.mkdir_p(target)
    File.write(File.join(target, "#{id}.json"), JSON.generate(run.merge(extra)))
    File.write(File.join(target, "#{id}.events.jsonl"), events.map { |each| JSON.generate(each) + "\n" }.join) unless events.empty?
  end

  def read(**args) = insights.read(workflow: "rpiv", **args)

  it "pins its constants" do
    expect([described_class::DEFAULT_RUNS, described_class::MIN_RUNS, described_class::THEME_MIN_RUNS, described_class::MAX_PACKS, described_class::MAX_CODE]).to eq([20, 3, 3, 5, 64])
    expect(described_class::HOLD_CODES).to eq(%w[budget_spent run_timed_out failed_check waiting_agent_input])
  end

  describe "run selection" do
    before { 1.upto(25) { |n| put("run-#{n}") } }

    it "reads the newest 20 by default and reports how many are stored" do
      result = read
      expect(result).to include("runs" => 20, "stored" => 25, "enough" => true)
    end

    it "narrows to the count asked for, newest first" do
      result = read(runs: 4)
      expect(result["runs"]).to eq(4)
      expect(result["effects"]["definition"]["groups"].first["run_ids"]).to eq(%w[run-25 run-24 run-23 run-22])
    end

    it "carries the compare warning, which a small sample always triggers" do
      expect(read["effects"]["definition"]["warning"]).to start_with("Too few runs")
    end
  end

  describe "evidence_pruned" do
    before { 1.upto(4) { |n| put("run-#{n}") } }

    it "is 0 when no run had its evidence pruned" do
      expect(read["evidence_pruned"]).to eq(0)
    end

    it "counts the runs read that had their evidence pruned, and changes no other figure" do
      before_figures = read.except("evidence_pruned")
      store.mark_evidence_pruned("run-2")
      store.mark_evidence_pruned("run-4")

      result = read

      expect(result["evidence_pruned"]).to eq(2)
      expect(result.except("evidence_pruned")).to eq(before_figures)
    end

    it "counts only the runs it read" do
      store.mark_evidence_pruned("run-1")
      store.mark_evidence_pruned("run-4")

      expect(read(runs: 1)["evidence_pruned"]).to eq(1)
    end
  end

  it "is not enough with fewer than 3 runs" do
    put("run-1")
    put("run-2")
    expect(read).to include("runs" => 2, "enough" => false)
    put("run-3")
    expect(read).to include("runs" => 3, "enough" => true)
  end

  it "counts an unknown workflow as no runs" do
    expect(read).to include("runs" => 0, "stored" => 0, "enough" => false, "hot_steps" => [], "themes" => [])
  end

  describe "review rejections" do
    def rejected_in(id, times, **row)
      put(id, attempts: (1..times).map { |n| attempt(n, "failed", "rounds" => [reject_round(**row)]) })
    end

    it "makes a theme of a key in exactly 3 distinct runs, an older run's reject row the same theme as a comment one" do
      %w[run-1 run-2 run-3].each { |id| rejected_in(id, 1) }
      result = read
      expect(result["themes"].map { |row| row.slice("step", "reviewer", "verdict", "count") }).to eq([{"step" => "plan", "reviewer" => "skeptic", "verdict" => "comment", "count" => 3}])
      expect(result["themes"].first["run_ids"]).to eq(%w[run-3 run-2 run-1])
      expect(result["observations"]).to be_empty

      rejected_in("run-4", 1, verdict: "comment")
      rejected_in("run-5", 1)
      expect(read["themes"].first.slice("step", "reviewer", "verdict", "count")).to eq({"step" => "plan", "reviewer" => "skeptic", "verdict" => "comment", "count" => 5})
    end

    it "keeps 2 distinct runs as an observation" do
      %w[run-1 run-2].each { |id| rejected_in(id, 1) }
      result = read
      expect(result["themes"]).to be_empty
      expect(result["observations"].first).to include("count" => 2, "run_ids" => %w[run-2 run-1])
    end

    it "treats 3 rejections in one run as one observation" do
      rejected_in("run-1", 3)
      result = read
      expect(result["themes"]).to be_empty
      expect(result["observations"].first).to include("count" => 3, "run_ids" => ["run-1"])
    end

    it "skips review rows that were not counted" do
      %w[run-1 run-2 run-3].each { |id| rejected_in(id, 1, "counted" => false) }
      result = read
      expect(result["themes"] + result["observations"]).to be_empty
    end

    it "counts reviewer problem codes under their own key" do
      %w[run-1 run-2 run-3].each { |id| rejected_in(id, 1, "counted" => false, "verdict" => nil, "problem" => "wrong_revision") }
      expect(read["themes"].map { |row| row.slice("reviewer", "verdict", "problem") }).to eq([{"reviewer" => "skeptic", "verdict" => nil, "problem" => "wrong_revision"}])
    end

    it "never carries reviewer paths or summaries" do
      %w[run-1 run-2 run-3].each { |id| rejected_in(id, 1) }
      json = JSON.generate(read)
      expect(json).not_to include("SECRET PROSE")
      expect(json).not_to include("/secret/path")
    end
  end

  describe "failures and holds" do
    it "tallies failed attempt codes by step with their runs" do
      put("run-1", attempts: [attempt(1, "failed", "code" => "check_failed"), attempt(2, "passed")])
      put("run-2", attempts: [attempt(1, "failed", "code" => "check_failed")])
      put("run-3", attempts: [attempt(1, "passed", "code" => "ignored")])
      expect(read["failures"]).to eq([{"step" => "plan", "code" => "check_failed", "count" => 2, "run_ids" => %w[run-2 run-1]}])
    end

    it "cuts a long code and keeps control characters raw as data" do
      code = "x" * 100
      put("run-1", attempts: [attempt(1, "failed", "code" => "\e[31m" + code)])
      result = read
      expect(result["failures"].first["code"]).to eq(("\e[31m" + code)[0, 64])
      expect(result["failures"].first["code"].length).to eq(64)
    end

    it "tallies hold reasons on attempts and on the run, ignoring other codes" do
      reasons = [{"code" => "budget_spent"}, {"code" => "retry_backoff"}]
      put("run-1", attempts: [attempt(1, "failed", "reasons" => reasons)], reasons: [{"code" => "run_timed_out", "step" => "plan"}, {"code" => "failed_check"}])
      put("run-2", attempts: [attempt(1, "failed", "reasons" => [{"code" => "budget_spent"}])])
      holds = read["holds"].to_h { |row| [row["code"], row.slice("step", "count", "run_ids")] }
      expect(holds).to eq("budget_spent" => {"step" => "plan", "count" => 2, "run_ids" => %w[run-2 run-1]},
        "run_timed_out" => {"step" => "plan", "count" => 1, "run_ids" => ["run-1"]})
    end
  end

  describe "a hold for the agent's input" do
    it "counts needs_input and stuck holds apart by the state the agent reported" do
      held = ->(state) { [{"code" => "waiting_agent_input", "details" => {"step" => "plan", "attempt" => 1, "state" => state, "detail" => "x"}}] }
      put("run-1", attempts: [attempt(1, "failed", "reasons" => held.call("needs_input"))])
      put("run-2", attempts: [attempt(1, "failed", "reasons" => held.call("needs_input"))])
      put("run-3", attempts: [attempt(1, "failed", "reasons" => held.call("stuck"))])
      put("run-4", attempts: [attempt(1, "failed", "reasons" => [{"code" => "waiting_agent_input"}])])

      holds = read["holds"].to_h { |row| [row["code"], row["count"]] }

      expect(holds).to eq("waiting_agent_input (needs_input)" => 2, "waiting_agent_input (stuck)" => 1, "waiting_agent_input" => 1)
    end
  end

  describe "hot steps" do
    it "lists the runs behind retries, resumes and tokens, and reads each run's events once" do
      usage = {"input_tokens" => 10, "output_tokens" => 5, "cache_creation_input_tokens" => 0}
      put("run-1", attempts: [attempt(1, "failed", "usage" => usage), attempt(2, "passed", "retry_of" => 1, "usage" => usage)],
        events: [{"type" => "run_resumed", "step" => "plan"}])
      put("run-2", attempts: [attempt(1, "passed", "usage" => usage)])
      put("run-3", attempts: [attempt(1, "passed")])
      row = read["hot_steps"].first
      expect(counting.calls).to eq(%w[run-3 run-2 run-1])
      expect(row).to include("step" => "plan", "resumes" => 1, "retry_run_ids" => ["run-1"], "resume_run_ids" => ["run-1"])
      expect(row["token_run_ids"]).to eq(%w[run-2 run-1])
    end

    it "ranks by retry runs when there are enough runs and keeps stats order otherwise" do
      def two_steps(id, retry_step)
        attempts = ->(step) { (step == retry_step) ? [attempt(1, "failed"), attempt(2, "passed")] : [attempt(1, "passed")] }
        put(id, extra: {"definition" => {"steps" => [{"id" => "plan"}, {"id" => "build"}]},
                        "steps" => {"plan" => {"attempts" => attempts.call("plan")}, "build" => {"attempts" => attempts.call("build")}}})
      end
      two_steps("run-1", "build")
      two_steps("run-2", "build")
      expect(read["hot_steps"].map { |row| row["step"] }).to eq(%w[plan build])
      two_steps("run-3", "plan")
      expect(read["hot_steps"].map { |row| row["step"] }).to eq(%w[build plan])
    end
  end

  describe "effects" do
    it "compares by definition and version, plus each pack seen up to the cap" do
      packs = (1..7).map { |n| {"ref" => "play/pack-#{n}", "sha256" => Digest::SHA256.hexdigest("p#{n}")} }
      put("run-1", attempts: [attempt(1, "passed", "packs" => packs)])
      put("run-2", attempts: [attempt(1, "passed", "packs" => packs.first(2))])
      effects = read["effects"]
      expect(effects.keys).to eq(%w[definition version pack:pack-1 pack:pack-2 pack:pack-3 pack:pack-4 pack:pack-5])
      expect(effects["pack:pack-1"]["groups"].first["run_ids"]).to eq(%w[run-2 run-1])
    end
  end

  describe "bad data" do
    it "reads an old-shape run with no rounds, reasons or usage" do
      put("run-1", attempts: [{"n" => 1}], extra: {"reasons" => nil})
      expect(read).to include("runs" => 1, "unreadable" => 0, "failures" => [], "holds" => [], "themes" => [])
    end

    it "counts a malformed run as unreadable and still reads the rest" do
      put("run-1")
      put("run-2", extra: {"steps" => {"plan" => {"attempts" => [1, {"n" => 1, "rounds" => "x", "reasons" => 5}]}}})
      put("run-3", extra: {"steps" => 5})
      result = read
      expect(result["runs"] + result["unreadable"]).to be >= 3
      expect(result["unreadable"]).to be >= 1
      expect(result["effects"]["definition"]["groups"].flat_map { |g| g["run_ids"] }).to include("run-1")
    end

    it "takes unreadable from stats, counting the whole store" do
      put("run-1")
      FileUtils.mkdir_p(runs_dir)
      File.write(File.join(runs_dir, "broken.json"), "{nope")
      expect(read).to include("runs" => 1, "stored" => 1, "unreadable" => 1)
    end

    it "counts a run stats rejects as unreadable and keeps it out of every id list" do
      put("run-1", attempts: [attempt(1, "failed", code: "boom"), attempt(2, "passed")], extra: {"definition" => "not a hash"},
        reasons: [{"step" => "plan", "code" => "failed_check"}])
      put("run-2")
      result = read
      expect(result).to include("runs" => 1, "unreadable" => 1)
      ids = [result["hot_steps"].flat_map { |r| r.values_at("retry_run_ids", "resume_run_ids", "token_run_ids") },
        result["failures"], result["holds"], result["themes"], result["observations"]].flatten
      expect(ids.grep(/run-1/)).to be_empty
      expect(result["effects"]["definition"]["groups"].flat_map { |g| g["run_ids"] }).not_to include("run-1")
    end
  end

  it "keeps a step id longer than the code limit whole, so a failures row joins its hot_steps row" do
    id = "s" * 80
    put("run-1", step: id, attempts: [attempt(1, "failed", code: "boom"), attempt(2, "passed")])
    result = read
    expect(result["failures"].map { |r| r["step"] }).to eq([id])
    expect(result["hot_steps"].map { |r| r["step"] }).to include(id)
  end

  it "leaves the filesystem as it was" do
    %w[run-1 run-2 run-3].each { |id| put(id, events: [{"type" => "run_resumed", "step" => "plan"}]) }
    snapshot = -> { Dir.glob(File.join(dir, "**", "*"), File::FNM_DOTMATCH).sort.to_h { |path| [path, File.exist?(path) ? File.mtime(path) : nil] } }
    before = snapshot.call
    read
    expect(snapshot.call).to eq(before)
  end

  describe "resumes_by_actor" do
    it "counts old and new resumes by actor, reboot recovery apart, with the runs behind each" do
      put("run-1", events: [{"type" => "run_resumed", "actor" => "person", "step" => "plan"}, {"type" => "run_resumed", "actor" => "agent", "step" => "plan"}])
      put("run-2", events: [{"type" => "reboot_recovered", "workspace" => "app"}, {"type" => "run_resumed", "actor" => "person", "step" => "plan"},
        {"type" => "run_resumed", "actor" => "person", "step" => "plan"}])
      put("run-3", events: [{"type" => "run_resumed", "actor" => "person", "reboot_recovery" => true}, {"type" => "run_resumed", "actor" => "daemon", "infra_retry" => 1}])
      put("run-4", events: [{"type" => "run_resumed", "step" => "plan"}])

      rows = read["resumes_by_actor"]

      expect(rows.map { |row| [row["actor"], row["count"], row["run_ids"].sort] }).to eq([
        ["person", 2, %w[run-1 run-2]], ["agent", 1, %w[run-1]], ["reboot_recovery", 2, %w[run-2 run-3]], ["daemon", 1, %w[run-3]], ["unknown", 1, %w[run-4]]
      ])
    end

    it "counts an agent's resume marked reboot_recovery only under reboot recovery" do
      put("run-1", events: [{"type" => "run_resumed", "actor" => "agent", "reboot_recovery" => true, "step" => "plan"}])

      rows = read["resumes_by_actor"]

      expect(rows.map { |row| [row["actor"], row["count"]] }).to eq([["reboot_recovery", 1]])
    end

    it "counts a person's resume as a person's when another event sits between it and reboot_recovered" do
      put("run-1", events: [{"type" => "reboot_recovered", "workspace" => "app"}, {"type" => "step_dispatched", "step" => "plan"},
        {"type" => "run_resumed", "actor" => "person", "step" => "plan"}])
      put("run-2", events: [{"type" => "run_resumed", "actor" => "person", "step" => "plan"}, {"type" => "reboot_recovered", "workspace" => "app"}])

      rows = read["resumes_by_actor"]

      expect(rows.map { |row| [row["actor"], row["count"], row["run_ids"].sort] }).to eq([["person", 2, %w[run-1 run-2]]])
    end

    it "is empty when no run was resumed" do
      %w[run-1 run-2 run-3].each { |id| put(id) }
      expect(read["resumes_by_actor"]).to eq([])
    end
  end
end
