require "spec_helper"
require "tmpdir"
require "fileutils"
require "json"
require "stringio"

RSpec.describe Workspace::WorkflowArchiveKeeper do
  around do |example|
    Dir.mktmpdir("wf-keeper") do |dir|
      @root = File.realpath(dir)
      example.run
    end
  end

  let(:state) { File.join(@root, ".workflows") }
  let(:archive_dir) { File.join(state, "archive") }
  let(:evidence_dir) { File.join(state, "evidence") }
  let(:summary_path) { File.join(state, "runs-summary.jsonl") }
  let(:store) { Workspace::WorkflowRunStore.new(dir: File.join(state, "runs"), archive_dir: archive_dir) }
  let(:evidence) { Workspace::WorkflowEvidence.new(dir: evidence_dir) }
  let(:summary_log) { Workspace::WorkflowRunSummaryLog.new(path: summary_path) }
  let(:loader) { Workspace::WorkflowRunLoader.new(store: store) }
  let(:events) { [] }
  let(:event_log) do
    log = double("event_log")
    allow(log).to receive(:record) { |**args| events << args }
    log
  end
  let(:limits) { -> { {runs: 3, evidence: 2} } }
  let(:lock_path) { File.join(state, "archive-prune.lock") }
  let(:errors) { StringIO.new }
  let(:keeper) do
    described_class.new(store: store, loader: loader, summary_log: summary_log, evidence: evidence, limits: limits,
      event_log: event_log, lock_path: lock_path, workspace_version: "9.9.9", error_output: errors)
  end

  def run_hash(id, ended_at)
    {"id" => id, "workflow" => "rpiv", "workspace" => "app", "state" => "completed", "created_at" => ended_at,
     "ended_at" => ended_at, "current" => "plan", "steps" => {"plan" => {"state" => "passed", "attempts" => []}},
     "definition" => {"steps" => [{"id" => "plan"}]}}
  end

  # Archives a run file whose file time is +age+ seconds before a fixed point; a larger age is older.
  def archive(id, age, summary: true, events: false)
    FileUtils.mkdir_p(archive_dir)
    path = File.join(archive_dir, "#{id}.json")
    File.write(path, JSON.generate(run_hash(id, "2026-10-04T12:00:00Z")))
    File.write(File.join(archive_dir, "#{id}.events.jsonl"), "") if events
    time = Time.utc(2026, 10, 4, 12, 0, 0) - age
    File.utime(time, time, path)
    summary_log.add([Workspace::WorkflowRunSummary.build(run_hash(id, "2026-10-04T12:00:00Z"), resumes: nil)]) if summary
    run_hash(id, "2026-10-04T12:00:00Z")
  end

  def put_evidence(id, *names)
    FileUtils.mkdir_p(File.join(evidence_dir, id))
    names.each { |name| File.write(File.join(evidence_dir, id, name), "x") }
  end

  def archived = Dir.children(archive_dir).sort

  it "appends the run's line, deletes the oldest run past keep_runs with its files, and records one event" do
    archive("wr_1", 400, events: true)
    archive("wr_2", 300)
    archive("wr_3", 200)
    finished = archive("wr_4", 100, summary: false)
    put_evidence("wr_1", "plan.1.prompt.md", "reflection.md")
    store.mark_evidence_pruned("wr_1")

    keeper.call(finished)

    expect(archived).not_to include("wr_1.json", "wr_1.events.jsonl", "wr_1.evidence-pruned")
    expect(File.exist?(File.join(evidence_dir, "wr_1"))).to be(false)
    expect(summary_log.ids).to include("wr_1", "wr_4")
    expect(summary_log.entries(["wr_4"]).first["workspace_version"]).to eq("9.9.9")
    expect(events).to eq([{type: "workflow_run_pruned", project: "app", data: {"run" => "wr_1", "workflow" => "rpiv", "ended_at" => "2026-10-04T12:00:00Z"}}])
    expect(errors.string).to eq("")
  end

  it "prunes the evidence past keep_evidence and keeps the run file, its marker and its reflection" do
    archive("wr_1", 300)
    archive("wr_2", 200)
    finished = archive("wr_3", 100)
    put_evidence("wr_1", "plan.1.prompt.md", "reflection.md")
    put_evidence("wr_2", "plan.1.prompt.md")
    put_evidence("wr_3", "plan.1.prompt.md")

    keeper.call(finished)

    expect(Dir.children(File.join(evidence_dir, "wr_1"))).to eq(["reflection.md"])
    expect(archived).to include("wr_1.json", "wr_1.evidence-pruned")
    expect(File.exist?(File.join(evidence_dir, "wr_2", "plan.1.prompt.md"))).to be(true)
    expect(File.exist?(File.join(evidence_dir, "wr_3", "plan.1.prompt.md"))).to be(true)
    expect(events).to eq([])
  end

  it "keeps a reflection written after the prune through the next pass" do
    archive("wr_1", 300)
    archive("wr_2", 200)
    finished = archive("wr_3", 100)
    put_evidence("wr_1", "plan.1.prompt.md")
    keeper.call(finished)
    FileUtils.mkdir_p(File.join(evidence_dir, "wr_1"))
    File.write(File.join(evidence_dir, "wr_1", "reflection.md"), "later")

    keeper.call(finished)

    expect(File.read(File.join(evidence_dir, "wr_1", "reflection.md"))).to eq("later")
  end

  it "opens no other file in the archive directory to finish a run among 2000 with lines" do
    limit = -> { {runs: 2000, evidence: 2000} }
    keeper = described_class.new(store: store, loader: loader, summary_log: summary_log, evidence: evidence, limits: limit,
      event_log: event_log, lock_path: lock_path, error_output: errors)
    lines = (1..2001).map { |i| Workspace::WorkflowRunSummary.build(run_hash(format("wr_%04d", i), "2026-10-04T12:00:00Z"), resumes: nil) }
    summary_log.add(lines)
    FileUtils.mkdir_p(archive_dir)
    (1..2001).each do |i|
      path = File.join(archive_dir, format("wr_%04d.json", i))
      File.write(path, "{}")
      time = Time.utc(2026, 10, 4, 12, 0, 0) - (3000 - i)
      File.utime(time, time, path)
    end
    opened = []
    allow(File).to receive(:open).and_wrap_original do |original, *args, **options, &block|
      opened << args.first.to_s
      original.call(*args, **options, &block)
    end
    allow(File).to receive(:read).and_wrap_original do |original, *args, **options, &block|
      opened << args.first.to_s
      original.call(*args, **options, &block)
    end
    allow(File).to receive(:binread).and_wrap_original do |original, *args, **options, &block|
      opened << args.first.to_s
      original.call(*args, **options, &block)
    end

    keeper.call(run_hash("wr_2001", "2026-10-04T12:00:00Z"))

    # the finishing run's own file is read for its resumes, and the one run pruned has its file read for owed entries; no other archived run or history is
    expect(opened.select { |path| path.start_with?(archive_dir) && path.end_with?(".json", ".jsonl") } - [File.join(archive_dir, "wr_2001.json"), File.join(archive_dir, "wr_2001.events.jsonl"), File.join(archive_dir, "wr_0001.json")]).to eq([])
    expect(events.size).to eq(1)
    expect(File.exist?(File.join(archive_dir, "wr_0001.json"))).to be(false)
  end

  it "gives a pruned run with no line one first, and keeps an unreadable run file without a warning each time" do
    archive("wr_1", 400, summary: false)
    archive("wr_2", 300, summary: false)
    File.write(File.join(archive_dir, "wr_2.json"), "not json")
    time = Time.utc(2026, 10, 4, 12, 0, 0) - 300
    File.utime(time, time, File.join(archive_dir, "wr_2.json"))
    archive("wr_3", 200)
    archive("wr_4", 150)
    finished = archive("wr_5", 100)
    limits = -> { {runs: 3, evidence: 3} }
    keeper = described_class.new(store: store, loader: loader, summary_log: summary_log, evidence: evidence, limits: limits,
      event_log: event_log, lock_path: lock_path, error_output: errors)

    keeper.call(finished)

    expect(summary_log.ids).to include("wr_1")
    expect(archived).not_to include("wr_1.json")
    expect(archived).to include("wr_2.json")
    expect(errors.string).to eq("")
  end

  it "does not count a damaged line as proof of a summary" do
    archive("wr_1", 400, summary: false)
    FileUtils.mkdir_p(state)
    File.write(summary_path, %({"id":"wr_1", broken\n))
    archive("wr_2", 300)
    archive("wr_3", 200)
    finished = archive("wr_4", 100)

    keeper.call(finished)

    expect(archived).to include("wr_1.json")
    expect(events).to eq([])
    expect(errors.string.lines.size).to eq(1)
  end

  it "deletes nothing and warns once when the limits raise" do
    archive("wr_1", 300)
    archive("wr_2", 200)
    archive("wr_3", 150)
    finished = archive("wr_4", 100)
    put_evidence("wr_1", "plan.1.prompt.md")
    bad = -> { raise Workspace::Error.new("workflows.archive.keep_runs must be a positive integer") }
    keeper = described_class.new(store: store, loader: loader, summary_log: summary_log, evidence: evidence, limits: bad,
      event_log: event_log, lock_path: lock_path, error_output: errors)

    expect { keeper.call(finished) }.not_to raise_error

    expect(archived.grep(/\.json\z/).size).to eq(4)
    expect(File.exist?(File.join(evidence_dir, "wr_1", "plan.1.prompt.md"))).to be(true)
    expect(summary_log.ids).to include("wr_4")
    expect(errors.string.lines.size).to eq(1)
    expect(errors.string).to include("kept until the config is fixed")
  end

  it "warns once and deletes no run without a line when the summary log can't be written" do
    archive("wr_1", 300, summary: false)
    archive("wr_2", 200, summary: false)
    archive("wr_3", 150, summary: false)
    finished = archive("wr_4", 100, summary: false)
    FileUtils.mkdir_p(state)
    FileUtils.mkdir_p(summary_path)

    expect { keeper.call(finished) }.not_to raise_error

    expect(archived.grep(/\.json\z/).size).to eq(4)
    expect(errors.string.lines.size).to eq(1)
  end

  it "appends the line and deletes nothing when the prune lock is held elsewhere" do
    archive("wr_1", 300)
    archive("wr_2", 200)
    archive("wr_3", 150)
    finished = archive("wr_4", 100, summary: false)
    other = Workspace::FileLock.new(lock_path)

    other.hold { keeper.call(finished) }

    expect(summary_log.ids).to include("wr_4")
    expect(archived.grep(/\.json\z/).size).to eq(4)
  end

  it "leaves the run that just finished alone, even when its own file time is past both limits" do
    archive("wr_1", 100)
    archive("wr_2", 150)
    archive("wr_3", 200)
    finished = archive("wr_4", 5000, summary: false)
    put_evidence("wr_4", "plan.1.prompt.md")

    keeper.call(finished)

    expect(archived).to include("wr_4.json")
    expect(File.exist?(File.join(evidence_dir, "wr_4", "plan.1.prompt.md"))).to be(true)
    expect(summary_log.ids).to include("wr_4")
    expect(events).to eq([])
  end

  it "keeps the evidence when it can't be marked as pruned" do
    archive("wr_1", 300)
    archive("wr_2", 200)
    finished = archive("wr_3", 100)
    put_evidence("wr_1", "plan.1.prompt.md")
    allow(store).to receive(:mark_evidence_pruned).and_return(false)

    keeper.call(finished)

    expect(File.exist?(File.join(evidence_dir, "wr_1", "plan.1.prompt.md"))).to be(true)
  end

  it "keeps a run whose evidence can't be removed, marked as pruned, and says so once" do
    archive("wr_0", 500)
    archive("wr_1", 400)
    archive("wr_2", 300)
    archive("wr_3", 200)
    finished = archive("wr_4", 100)
    allow(evidence).to receive(:remove).and_return(false)

    keeper.call(finished)

    expect(archived).to include("wr_0.json", "wr_1.json", "wr_0.evidence-pruned", "wr_1.evidence-pruned")
    expect(events).to eq([])
    expect(errors.string.lines.size).to eq(1)
    expect(errors.string).to include("tries again")
  end

  it "keeps a run whose files can't be deleted and goes on to the next one" do
    archive("wr_0", 500)
    archive("wr_1", 400)
    archive("wr_2", 300)
    archive("wr_3", 200)
    finished = archive("wr_4", 100)
    # A directory where the history file should be can't be deleted as a file.
    FileUtils.mkdir_p(File.join(archive_dir, "wr_1.events.jsonl"))

    keeper.call(finished)

    expect(archived).to include("wr_1.json")
    expect(archived).not_to include("wr_0.json")
    expect(events.map { |event| event[:data]["run"] }).to eq(["wr_0"])
    expect(errors.string).to include("could not delete the finished workflow run wr_1")
  end

  it "still prunes a run that has its line when the finishing run's own can't be built" do
    archive("wr_1", 400)
    archive("wr_2", 300)
    archive("wr_3", 200)
    finished = archive("wr_4", 100, summary: false)
    allow(loader).to receive(:resumes).and_raise(Workspace::Error.new("no history"))

    keeper.call(finished)

    expect(archived).not_to include("wr_1.json")
    expect(archived).to include("wr_4.json")
    expect(errors.string.lines.size).to eq(1)
  end

  it "leaves a going run alone, even with a copy of it in the archive, and the evidence of an unknown id" do
    archive("wr_1", 300)
    archive("wr_2", 200)
    finished = archive("wr_3", 100)
    put_evidence("wr_going", "plan.1.prompt.md")
    put_evidence("wr_unknown", "plan.1.prompt.md")
    FileUtils.mkdir_p(File.join(state, "runs"))
    File.write(File.join(state, "runs", "wr_going.json"), "{}")
    archive("wr_going", 9000, summary: false)

    keeper.call(finished)

    expect(File.exist?(File.join(evidence_dir, "wr_going", "plan.1.prompt.md"))).to be(true)
    expect(File.exist?(File.join(evidence_dir, "wr_unknown", "plan.1.prompt.md"))).to be(true)
    expect(archived).to include("wr_going.json")
    expect(summary_log.ids).not_to include("wr_going")
  end

  describe "#backfill" do
    it "adds a line, with no workspace version, for each archived run that has none, and a second pass adds nothing" do
      archive("wr_1", 300, summary: false)
      archive("wr_2", 200, summary: false)
      archive("wr_3", 100)

      expect(keeper.backfill).to eq(added: 2, present: 1, unreadable: 0, failed: 0, unsummarised: [])
      expect(summary_log.ids).to contain_exactly("wr_1", "wr_2", "wr_3")
      expect(summary_log.entries(["wr_1"]).first).to include("workspace_version" => nil, "workflow" => "rpiv")
      expect(summary_log.entries(["wr_3"]).first["workspace_version"]).to be_nil
      before = File.binread(summary_path)

      expect(keeper.backfill).to eq(added: 0, present: 3, unreadable: 0, failed: 0, unsummarised: [])
      expect(File.binread(summary_path)).to eq(before)
      expect(archived).to include("wr_1.json", "wr_2.json", "wr_3.json")
    end

    it "writes the resumes a run's history holds, and null when the history is gone" do
      archive("wr_1", 300, summary: false)
      archive("wr_2", 200, summary: false)
      archive("wr_3", 100, summary: false)
      File.write(File.join(archive_dir, "wr_1.events.jsonl"), %({"type":"run_started"}\n{"type":"run_resumed","step":"plan"}\n))
      File.write(File.join(archive_dir, "wr_2.events.jsonl"), %({"type":"run_started"}\n))
      FileUtils.rm_f(File.join(archive_dir, "wr_3.events.jsonl"))

      keeper.backfill

      resumes = summary_log.entries(%w[wr_1 wr_2 wr_3]).to_h { |line| [line["id"], line["resumes"]] }
      expect(resumes).to eq("wr_1" => 1, "wr_2" => 0, "wr_3" => nil)
    end

    it "counts an archived file that is not a run as unreadable and does not summarise it" do
      archive("wr_1", 200, summary: false)
      File.write(File.join(archive_dir, "wr_2.json"), "{not json")

      expect(keeper.backfill).to eq(added: 1, present: 0, unreadable: 1, failed: 0, unsummarised: ["wr_2"])
      expect(summary_log.ids).to eq(["wr_1"])
    end

    it "counts a run whose id holds only a damaged line as failed, since the log will not take a second line for it" do
      archive("wr_1", 200, summary: false)
      File.write(summary_path, %({"id":"wr_1","oops\n))

      expect(keeper.backfill).to eq(added: 0, present: 0, unreadable: 0, failed: 1, unsummarised: ["wr_1"])
      expect(File.read(summary_path)).to eq(%({"id":"wr_1","oops\n))
    end

    it "counts a run whose line can't be built as failed" do
      archive("wr_1", 200, summary: false)
      allow(loader).to receive(:resumes).and_raise(Workspace::Error.new("no history"))

      expect(keeper.backfill).to eq(added: 0, present: 0, unreadable: 0, failed: 1, unsummarised: ["wr_1"])
    end

    it "raises with the reason and the path when the summary file can't be written" do
      archive("wr_1", 200, summary: false)
      allow(summary_log).to receive(:add).and_raise(Errno::ENOSPC)

      expect { keeper.backfill }.to raise_error(Workspace::Error, /could not read or write #{Regexp.escape(summary_path)} \(No space left on device/)
    end

    it "raises with the reason when the summary file can't be read" do
      archive("wr_1", 200, summary: false)
      FileUtils.mkdir_p(summary_path)

      expect { keeper.backfill }.to raise_error(Workspace::Error, /could not read or write #{Regexp.escape(summary_path)}/)
    end

    it "has counts that add up to the archived runs and deletes nothing" do
      archive("wr_1", 400, summary: false)
      archive("wr_2", 300)
      archive("wr_3", 200, summary: false)
      File.write(File.join(archive_dir, "wr_4.json"), "")
      limits_before = archived

      counts = keeper.backfill

      expect(counts).to eq(added: 2, present: 1, unreadable: 1, failed: 0, unsummarised: ["wr_4"])
      expect(archived).to eq(limits_before)
    end
  end
end
