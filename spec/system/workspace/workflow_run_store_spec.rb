require "spec_helper"
require "tmpdir"
require "digest"

RSpec.describe Workspace::WorkflowRunStore do
  around do |example|
    Dir.mktmpdir("wf-runs") do |dir|
      @dir = dir
      example.run
    end
  end

  let(:runs_dir) { File.join(@dir, ".workflows", "runs") }
  let(:archive_dir) { File.join(@dir, ".workflows", "archive") }
  let(:now) { [Time.utc(2026, 10, 4, 12, 0, 0)] }
  let(:ids) { %w[wr_1 wr_2 wr_3] }
  let(:after_archive) { nil }
  subject(:store) { described_class.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }, id_generator: -> { ids.shift }, after_archive: after_archive) }

  # The least a run file holds to be read as a run: a current step among its steps and in its definition.
  let(:whole) do
    {"current" => "plan", "steps" => {"plan" => {"state" => "running", "attempts" => []}}, "definition" => {"steps" => [{"id" => "plan"}]}}
  end

  def create(fields = {})
    store.create({"workflow" => "rpiv", "workspace" => "app", "state" => "running", "created_at" => now.first.utc.iso8601}.merge(whole).merge(fields))
  end

  # The run with +fields+ set at its top level, a new WorkflowRun for a #change block to return.
  def merged(run, fields)
    Workspace::WorkflowRun.from_h(run.to_h.merge(fields))
  end

  it "writes a new run under an id, where RunLiveness finds it alive" do
    run = create

    expect(run["id"]).to eq("wr_1")
    expect(JSON.parse(File.read(File.join(runs_dir, "wr_1.json")))).to eq(run)
    expect(File.stat(File.join(runs_dir, "wr_1.json")).mode & 0o777).to eq(0o600)
    expect(Workspace::RunLiveness.new(dir: runs_dir).alive?("wr_1")).to be true
    expect(store.run("wr_1").to_h).to eq(run)
  end

  it "never gives a new run the id of a run going or finished" do
    create
    store.change("wr_1") { |run| merged(run, "state" => "completed") }
    ids.unshift("wr_1")

    expect(create["id"]).to eq("wr_2")
  end

  it "makes ids from the time by default, as names RunLiveness accepts" do
    id = described_class.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }).create("state" => "running")["id"]

    expect(id).to match(/\Awr_261004120000[a-z0-9]{4}\z/)
    expect(id).to match(Workspace::RunLiveness::ID_PATTERN)
  end

  it "stores nothing when the block raises" do
    create

    expect { store.change("wr_1") { |run| merged(run, "note" => "kept?") and raise Workspace::Error, "no" } }.to raise_error(Workspace::Error, "no")
    expect(store.run("wr_1").to_h).not_to have_key("note")
  end

  describe "#change with after_write" do
    it "calls after_write with the run as stored, once the run file is written" do
      create
      seen = nil
      store.change("wr_1", after_write: ->(stored) { seen = [stored.note, JSON.parse(File.read(File.join(runs_dir, "wr_1.json")))["note"]] }) do |run|
        merged(run, "note" => "written")
      end

      expect(seen).to eq(%w[written written])
    end

    it "does not call after_write when the block raises" do
      create
      called = false

      expect { store.change("wr_1", after_write: ->(_stored) { called = true }) { raise Workspace::Error, "no" } }.to raise_error(Workspace::Error, "no")
      expect(called).to be(false)
    end

    it "calls after_write while the run's lock is still held" do
      create
      busy = :not_called
      store.change("wr_1", after_write: ->(_stored) { busy = described_class.new(dir: runs_dir, archive_dir: archive_dir).change("wr_1", nonblocking: true) { nil } }) { nil }

      expect(busy).to be_nil
    end

    it "calls after_write for a finished run before the archive move, so the lines it writes move with the run" do
      create
      seen = nil
      after_write = lambda do |_stored|
        seen = File.exist?(File.join(archive_dir, "wr_1.json"))
        store.record_event("wr_1", "run_completed")
      end
      store.change("wr_1", after_write: after_write) { |run| merged(run, "state" => "completed") }

      expect(seen).to be(false)
      expect(File.exist?(File.join(runs_dir, "wr_1.events.jsonl"))).to be(false)
      expect(store.events("wr_1")["events"].map { |event| event["type"] }).to eq(["run_completed"])
    end
  end

  it "appends a going events file to one already archived instead of renaming over it" do
    create
    FileUtils.mkdir_p(archive_dir)
    archived = File.join(archive_dir, "wr_1.events.jsonl")
    File.write(archived, %({"type":"a"}\n{"type":"b"}\n))
    after_write = lambda do |_stored|
      store.record_event("wr_1", "c")
      store.record_event("wr_1", "d")
    end
    store.change("wr_1", after_write: after_write) { |run| merged(run, "state" => "completed") }

    expect(File.exist?(File.join(runs_dir, "wr_1.events.jsonl"))).to be(false)
    expect(store.events("wr_1")["events"].map { |event| event["type"] }).to eq(%w[a b c d])
  end

  it "ends an archived last line that has no newline before appending to it" do
    create
    FileUtils.mkdir_p(archive_dir)
    File.write(File.join(archive_dir, "wr_1.events.jsonl"), %({"type":"a"}\n{"type":"cut))
    after_write = ->(_stored) { store.record_event("wr_1", "c") }
    store.change("wr_1", after_write: after_write) { |run| merged(run, "state" => "completed") }

    result = store.events("wr_1")
    expect(result["events"].map { |event| event["type"] }).to eq(%w[a c])
    expect(result["warnings"].size).to eq(1)
  end

  describe "#record_event when the write fails" do
    let(:log_path) { File.join(@dir, ".workflows", "event-errors.log") }
    let(:logging) { described_class.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }, event_errors_path: log_path) }

    before { FileUtils.mkdir_p([runs_dir, File.join(runs_dir, "wr_1.events.jsonl"), File.join(runs_dir, "wr_2.events.jsonl")]) }

    it "returns without raising, logs a JSON line, and reads back only that run's lines" do
      expect { logging.record_event("wr_1", "step_dispatched", "step" => "a") }.not_to raise_error
      logging.record_event("wr_2", "run_started")

      expect(logging.event_errors("wr_1")).to match([a_hash_including("ts" => "2026-10-04T12:00:00.000Z", "run_id" => "wr_1", "type" => "step_dispatched", "errno" => "EISDIR", "message" => a_kind_of(String))])
      expect(logging.event_errors("wr_2").size).to eq(1)
      expect(logging.event_errors("wr_9")).to eq([])
    end

    it "logs the class name for an event that can't be encoded" do
      logging.record_event("wr_1", "x", "bad" => "\xFF".b.force_encoding("UTF-8"))

      expect(logging.event_errors("wr_1").first["errno"]).to eq("JSON::GeneratorError")
    end

    it "skips lines that are not JSON" do
      logging.record_event("wr_1", "x")
      File.open(log_path, "a") { |file| file.puts("garbage") }

      expect(logging.event_errors("wr_1").size).to eq(1)
    end

    it "writes nothing when no path is given" do
      expect { store.record_event("wr_1", "x") }.not_to raise_error

      expect(File.exist?(log_path)).to be(false)
      expect(store.event_errors("wr_1")).to eq([])
    end
  end

  describe "#stamp" do
    it "is the same for the same runs directory and differs for another, 16 hex digits" do
      other = described_class.new(dir: File.join(@dir, "elsewhere", "runs"), archive_dir: archive_dir)

      expect(store.stamp).to match(/\A\h{16}\z/)
      expect(described_class.new(dir: runs_dir, archive_dir: archive_dir).stamp).to eq(store.stamp)
      expect(other.stamp).not_to eq(store.stamp)
    end

    it "is the same through a symlinked state directory, before and after the runs directory is made" do
      real = File.join(File.realpath(@dir), "real-state")
      FileUtils.mkdir_p(real)
      linked = File.join(@dir, "linked-state")
      File.symlink(real, linked)
      through_link = described_class.new(dir: File.join(linked, "runs"), archive_dir: archive_dir)
      direct = described_class.new(dir: File.join(real, "runs"), archive_dir: archive_dir)

      expect(through_link.stamp).to eq(direct.stamp)
      before = through_link.stamp
      FileUtils.mkdir_p(File.join(real, "runs"))
      expect(through_link.stamp).to eq(before)
      expect(through_link.stamps).to eq([through_link.stamp, Digest::SHA256.hexdigest(File.join(linked, "runs"))[0, 16]])
      expect(direct.stamps).to eq([direct.stamp])
    end
  end

  describe "#unarchived" do
    it "lists every run in the runs directory, a finished one not yet archived included" do
      going = create
      ended = create
      path = File.join(runs_dir, "#{ended["id"]}.json")
      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("state" => "completed")))
      archived = create
      store.change(archived["id"]) { |read| merged(read, "state" => "completed") }

      expect(store.unarchived.map(&:id)).to contain_exactly(going["id"], ended["id"])
      expect(store.going.map(&:id)).to eq([going["id"]])
    end
  end

  describe "#finished_since" do
    it "reads only the archived runs whose state file changed at or after the time" do
      old = create
      store.change(old["id"]) { |read| merged(read, "state" => "completed") }
      recent = create
      store.change(recent["id"]) { |read| merged(read, "state" => "failed") }
      File.utime(Time.utc(2026, 1, 1), Time.utc(2026, 1, 1), File.join(archive_dir, "#{old["id"]}.json"))
      create

      expect(store.finished_since(Time.utc(2026, 6, 1)).map(&:id)).to eq([recent["id"]])
      expect(store.finished_since(Time.utc(2025, 1, 1)).map(&:id)).to contain_exactly(old["id"], recent["id"])
      expect(store.finished_since(Time.now + 3600)).to eq([])
    end
  end

  describe "#archived?" do
    it "is true only once the run's state file is in the archive" do
      run = create
      expect(store.archived?(run["id"])).to be(false)

      store.change(run["id"]) { |read| merged(read, "state" => "completed") }

      expect(store.archived?(run["id"])).to be(true)
      expect(store.archived?("wr_nope")).to be(false)
      expect(store.archived?("../x")).to be(false)
    end
  end

  describe "archive pruning reads" do
    let(:ids) { %w[wr_a wr_b wr_c wr_d] }

    def finish(id_count = 1)
      Array.new(id_count) do
        run = create
        store.change(run["id"]) { |read| merged(read, "state" => "completed") }
        run["id"]
      end
    end

    def age(id, time)
      File.utime(time, time, File.join(archive_dir, "#{id}.json"))
    end

    describe "#archived_ids_by_age" do
      it "lists archived ids newest first by file time, ignoring runs going and other files" do
        a, b, c = finish(3)
        create
        age(a, Time.utc(2026, 1, 3))
        age(b, Time.utc(2026, 1, 1))
        age(c, Time.utc(2026, 1, 2))
        File.write(File.join(archive_dir, "wr_a.events.jsonl"), "")
        File.write(File.join(archive_dir, "..bad.json"), "{}")

        expect(store.archived_ids_by_age).to eq([a, c, b])
      end

      it "breaks a tie on equal times by id, the later id first" do
        a, b, c = finish(3)
        [a, b, c].each { |id| age(id, Time.utc(2026, 1, 1)) }

        expect(store.archived_ids_by_age).to eq([c, b, a])
      end

      it "opens no file and skips one that vanishes meanwhile" do
        a, b = finish(2)
        gone = File.join(archive_dir, "#{a}.json")
        globber = ->(pattern) { Dir.glob(pattern).tap { File.delete(gone) } }
        racing = described_class.new(dir: runs_dir, archive_dir: archive_dir, globber: globber)
        expect(File).not_to receive(:open)
        expect(File).not_to receive(:read)

        expect(racing.archived_ids_by_age).to eq([b])
      end

      it "skips a run that is also in the runs directory, so a going run is never pruned" do
        a, b = finish(2)
        FileUtils.cp(File.join(archive_dir, "#{a}.json"), File.join(runs_dir, "#{a}.json"))

        expect(store.archived_ids_by_age).to eq([b])
      end

      it "is empty with no archive" do
        expect(store.archived_ids_by_age).to eq([])
      end
    end

    describe "#mark_evidence_pruned and #evidence_pruned_at" do
      it "makes an empty 0600 marker and answers true" do
        id, = finish

        expect(store.evidence_pruned_at(id)).to be_nil
        expect(store.mark_evidence_pruned(id)).to be(true)

        marker = File.join(archive_dir, "#{id}.evidence-pruned")
        expect(File.size(marker)).to eq(0)
        expect(File.stat(marker).mode & 0o777).to eq(0o600)
        expect(store.evidence_pruned_at(id)).to match(/\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ\z/)
      end

      it "keeps the first time when called again" do
        id, = finish
        store.mark_evidence_pruned(id)
        marker = File.join(archive_dir, "#{id}.evidence-pruned")
        File.utime(Time.utc(2026, 1, 1), Time.utc(2026, 1, 1), marker)

        expect(store.mark_evidence_pruned(id)).to be(true)
        expect(store.evidence_pruned_at(id)).to eq("2026-01-01T00:00:00Z")
      end

      it "makes no marker for an unknown run, a run still going or an id that is not a run id" do
        going = create["id"]
        FileUtils.mkdir_p(archive_dir)

        expect(store.mark_evidence_pruned("wr_nope")).to be(false)
        expect(store.mark_evidence_pruned(going)).to be(false)
        expect(store.mark_evidence_pruned("../x")).to be(false)
        expect(store.mark_evidence_pruned(nil)).to be(false)
        expect(Dir.children(archive_dir)).to eq([])
        expect(store.evidence_pruned_at("../x")).to be_nil
      end
    end

    describe "#delete_archived" do
      it "removes the events file, the marker, then the run file last" do
        id, = finish
        store.record_event(id, "run_started")
        store.mark_evidence_pruned(id)
        removed = []
        allow(File).to receive(:delete).and_wrap_original do |original, *paths|
          removed.concat(paths.map { |path| File.basename(path) })
          original.call(*paths)
        end

        store.delete_archived(id)

        expect(removed).to eq(["#{id}.events.jsonl", "#{id}.evidence-pruned", "#{id}.json"])
        expect(Dir.children(archive_dir)).to eq([])
      end

      it "leaves the run file when an earlier removal fails, and works with no events or marker" do
        id, = finish
        allow(File).to receive(:delete).and_raise(Errno::EACCES)

        expect { store.delete_archived(id) }.to raise_error(Workspace::Error)
        expect(File.exist?(File.join(archive_dir, "#{id}.json"))).to be(true)

        allow(File).to receive(:delete).and_call_original
        store.delete_archived(id)
        expect(Dir.children(archive_dir)).to eq([])
      end

      it "touches nothing for an id that is not a run id" do
        id, = finish
        store.delete_archived("../x")
        store.delete_archived(nil)

        expect(File.exist?(File.join(archive_dir, "#{id}.json"))).to be(true)
      end
    end
  end

  describe "#count_events" do
    it "counts the lines of one type the block accepts, skipping a line that is not JSON" do
      create
      store.record_event("wr_1", "permission_guarded", "step" => "plan", "attempt" => 1)
      store.record_event("wr_1", "permission_guarded", "step" => "plan", "attempt" => 2)
      store.record_event("wr_1", "command_denied", "step" => "plan", "attempt" => 1)
      File.write(store.events_path("wr_1"), "{not json \"type\":\"permission_guarded\"\n", mode: "a")

      expect(store.count_events("wr_1", "permission_guarded")).to eq(2)
      expect(store.count_events("wr_1", "permission_guarded") { |event| event["attempt"] == 1 }).to eq(1)
    end

    it "is 0 for a run with no history" do
      create
      expect(store.count_events("wr_1", "permission_guarded")).to eq(0)
    end
  end

  describe "#events" do
    def record(*types)
      types.each { |type| store.record_event("wr_1", type, "step" => "plan") }
    end

    it "answers each line as {n, ts, type, ...}, oldest first, n counting lines from 1" do
      create
      record("run_started", "step_dispatched")

      expect(store.events("wr_1")).to eq(
        "events" => [
          {"n" => 1, "ts" => "2026-10-04T12:00:00.000Z", "type" => "run_started", "step" => "plan"},
          {"n" => 2, "ts" => "2026-10-04T12:00:00.000Z", "type" => "step_dispatched", "step" => "plan"}
        ],
        "truncated" => false, "next_since" => 2, "warnings" => [], "last_n" => 2
      )
    end

    it "reports last_n as the count of complete lines, counting lines at or before since" do
      create
      record("a", "b", "c")

      expect(store.events("wr_1")["last_n"]).to eq(3)
      expect(store.events("wr_1", since: 2)["last_n"]).to eq(3)
    end

    it "reports last_n nil with no history file and 0 for an empty one" do
      create
      expect(store.events("wr_1")["last_n"]).to be_nil

      FileUtils.touch(store.events_path("wr_1"))
      expect(store.events("wr_1")["last_n"]).to eq(0)
    end

    it "does not count a last line with no newline in last_n" do
      create
      record("a")
      File.open(store.events_path("wr_1"), "a") { |file| file.write('{"type":"b"') }

      expect(store.events("wr_1")["last_n"]).to eq(1)
    end

    it "gives a last_n below since when since is past the end" do
      create
      record("a", "b")

      result = store.events("wr_1", since: 99)
      expect(result["last_n"]).to eq(2)
      expect(result["last_n"]).to be < 99
    end

    it "reports the last line a truncated read reached" do
      create
      record("a", "b", "c", "d", "e")

      expect(store.events("wr_1", limit: 2)).to include("truncated" => true, "last_n" => 3)
    end

    it "answers only the lines after since, and nothing new when since is the last line" do
      create
      record("a", "b", "c")

      expect(store.events("wr_1", since: 1)["events"].map { |event| event["n"] }).to eq([2, 3])
      expect(store.events("wr_1", since: 3)).to include("events" => [], "next_since" => 3, "truncated" => false)
      expect(store.events("wr_1", since: 99)).to include("events" => [], "next_since" => 99)
    end

    it "stops at the limit, says more follows and gives the line to continue from" do
      create
      record("a", "b", "c", "d", "e")

      first = store.events("wr_1", limit: 2)
      expect(first["events"].map { |event| event["type"] }).to eq(%w[a b])
      expect(first).to include("truncated" => true, "next_since" => 2)

      rest = store.events("wr_1", since: first["next_since"], limit: 3)
      expect(rest["events"].map { |event| event["n"] }).to eq([3, 4, 5])
      expect(rest).to include("truncated" => false, "next_since" => 5)
    end

    it "is not truncated when the history is exactly the limit" do
      create
      record("a", "b")

      expect(store.events("wr_1", limit: 2)).to include("truncated" => false, "next_since" => 2)
    end

    it "skips a line that is not a JSON object and names it, keeping later lines' numbers" do
      create
      record("a")
      File.open(store.events_path("wr_1"), "a") { |file| file.write("not json\n[1,2]\n\"text\"\n\n") }
      record("b")

      result = store.events("wr_1")
      expect(result["events"].map { |event| [event["n"], event["type"]] }).to eq([[1, "a"], [6, "b"]])
      expect(result["warnings"].size).to eq(4)
      expect(result["warnings"].first).to match(/Line 2 .*not a JSON object/)
    end

    it "leaves a last line with no newline for the next poll, then returns it once complete" do
      create
      record("a")
      File.open(store.events_path("wr_1"), "a") { |file| file.write('{"ts":"t","type":"b"') }

      partial = store.events("wr_1")
      expect(partial["events"].map { |event| event["n"] }).to eq([1])
      expect(partial).to include("next_since" => 1, "warnings" => [])

      File.open(store.events_path("wr_1"), "a") { |file| file.write("}\n") }
      done = store.events("wr_1", since: partial["next_since"])
      expect(done["events"]).to eq([{"n" => 2, "ts" => "t", "type" => "b"}])
      expect(done["next_since"]).to eq(2)
    end

    it "does not trust an n inside a line" do
      create
      File.write(store.events_path("wr_1"), JSON.generate("n" => 99, "ts" => "t", "type" => "a") + "\n")

      expect(store.events("wr_1")["events"]).to eq([{"n" => 1, "ts" => "t", "type" => "a"}])
    end

    it "is empty for a run with no history file" do
      create

      expect(store.events("wr_1")).to eq("events" => [], "truncated" => false, "next_since" => 0, "warnings" => [], "last_n" => nil)
    end

    it "reads the history of a run that finished" do
      create
      record("a", "b")
      store.change("wr_1") { |run| merged(run, "state" => "completed", "ended_at" => "2026-10-04T12:05:00Z") }

      expect(store.events("wr_1")["events"].map { |event| event["type"] }).to eq(%w[a b])
    end

    it "refuses an unknown run with unknown_run" do
      expect { store.events("wr_nope") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }
    end
  end

  it "moves a run that finished to the archive with its history, so it is no longer alive and still found" do
    create
    store.record_event("wr_1", "run_started", "workflow" => "rpiv")

    store.change("wr_1") { |run| merged(run, "state" => "cancelled", "ended_at" => "2026-10-04T12:05:00Z") }

    expect(Dir.children(runs_dir)).to eq([])
    expect(Dir.children(archive_dir).sort).to eq(%w[wr_1.events.jsonl wr_1.json])
    expect(Workspace::RunLiveness.new(dir: runs_dir).alive?("wr_1")).to be false
    expect(store.run("wr_1").state).to eq("cancelled")
    expect(store.events_path("wr_1")).to eq(File.join(archive_dir, "wr_1.events.jsonl"))
    expect(store.going).to eq([])
    expect(store.finished.map(&:id)).to eq(["wr_1"])
  end

  it "refuses to change a finished run, with its state" do
    create
    store.change("wr_1") { |run| merged(run, "state" => "completed") }

    expect { store.change("wr_1") { |run| merged(run, "state" => "running") } }
      .to raise_error(Workspace::Error, "Workflow run wr_1 is completed; nothing more can happen to it.") { |error|
        expect(error.code).to eq("run_not_active")
        expect(error.details).to eq("run_id" => "wr_1", "state" => "completed")
      }
    expect(Dir.children(runs_dir)).to eq([])
  end

  it "lets the caller fill in what depends on the id before the run's file is written" do
    run = store.create(whole.merge("state" => "waiting")) { |created| created["artifacts_dir"] = "/src/app/.workflow/#{created["id"]}" }

    expect(run["artifacts_dir"]).to eq("/src/app/.workflow/wr_1")
    expect(JSON.parse(File.read(File.join(runs_dir, "wr_1.json")))).to eq(run)
  end

  it "does not hand out a finished run that is still among the runs going: it archives it and refuses" do
    create
    path = File.join(runs_dir, "wr_1.json")
    File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("state" => "cancelled")))
    yielded = false

    expect { store.change("wr_1") { (yielded = true) && nil } }.to raise_error(Workspace::Error) { |error|
      expect(error.code).to eq("run_not_active")
      expect(error.details).to eq("run_id" => "wr_1", "state" => "cancelled")
    }
    expect(yielded).to be false
    expect(Dir.children(runs_dir)).to eq([])
    expect(Dir.children(archive_dir)).to eq(["wr_1.json"])
  end

  describe "a run file that can't be read as a run" do
    before do
      create
      create
      File.write(File.join(runs_dir, "wr_1.json"), "{not json")
      # The file's name is the id: a file naming another run is not that run, nor this one.
      File.write(File.join(runs_dir, "wr_2.json"), JSON.generate({"id" => "wr_3", "state" => "waiting", "workspace" => "app"}.merge(whole)))
    end

    it "lists an unreadable archived file only when asked for the archive too" do
      FileUtils.mkdir_p(archive_dir)
      File.write(File.join(archive_dir, "wr_9.json"), "{not json")

      expect(store.unreadable).not_to include(File.join(archive_dir, "wr_9.json"))
      expect(store.unreadable(archived: true)).to include(File.join(archive_dir, "wr_9.json"), File.join(runs_dir, "wr_1.json"))
    end

    it "is listed by path, and is not among the runs" do
      expect(store.unreadable).to eq([File.join(runs_dir, "wr_1.json"), File.join(runs_dir, "wr_2.json")])
      expect(store.going).to eq([])
    end

    it "includes a run without the steps every verb goes by, however it lacks them" do
      path = File.join(runs_dir, "wr_1.json")
      base = {"id" => "wr_1", "state" => "running"}.merge(whole)
      broken = [
        base.except("steps"), base.except("current"), base.except("definition"), base.merge("current" => "verify"),
        base.merge("steps" => {"plan" => {"state" => "running"}}), base.merge("steps" => {"plan" => {"attempts" => [1]}}),
        base.merge("steps" => []), base.merge("definition" => {"steps" => [{"id" => "other"}]}), base.merge("definition" => {"steps" => {}}),
        base.merge("definition" => "x"), base.merge("definition" => ["x"]), base.merge("definition" => {"steps" => ["plan"]}),
        base.merge("steps" => {"plan" => "x"}),
        # Every step of the definition needs its state, not only the current one.
        base.merge("definition" => {"steps" => [{"id" => "plan"}, {"id" => "verify"}]}),
        base.merge("definition" => {"steps" => [{"id" => "plan"}, {"id" => "verify"}]},
          "steps" => {"plan" => {"state" => "running", "attempts" => []}, "verify" => {"state" => "pending"}}),
        [base]
      ]

      broken.each do |content|
        File.write(path, JSON.generate(content))
        expect(store.unreadable).to include(path), "expected #{content.inspect[0, 80]} to be unreadable"
        expect { store.change("wr_1") { |run| run } }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_run") }
      end
      File.write(path, JSON.generate(base))
      expect(store.run("wr_1").to_h).to eq(base)
    end

    it "does not count a run that finished between the listing and the read" do
      gone = File.join(runs_dir, "wr_9.json")
      pattern = File.join(runs_dir, "*.json")
      racing = ->(glob) { (glob == pattern) ? [gone, File.join(runs_dir, "wr_1.json")] : Dir.glob(glob) }
      store = described_class.new(dir: runs_dir, archive_dir: archive_dir, id_generator: -> { ids.shift }, globber: racing)

      expect(store.unreadable).to eq([File.join(runs_dir, "wr_1.json")])
    end

    it "includes a file that may not be read, and one whose name is not a run id" do
      skip "root reads any file" if Process.uid.zero?
      create
      path = File.join(runs_dir, "wr_3.json")
      odd = File.join(runs_dir, "not an id.json")
      File.write(odd, JSON.generate({"id" => "not an id", "state" => "running"}.merge(whole)))
      File.chmod(0o000, path)

      expect(store.unreadable).to include(path, odd)
      expect(store.going).to eq([])
      expect { store.run("wr_3") }.to raise_error(Workspace::Error) { |error| expect(error.details).to eq("run_id" => "wr_3", "path" => path) }
    ensure
      File.chmod(0o600, path) if path && File.exist?(path)
    end

    it "is not found or changed under its id, and the error names the file and the way out" do
      %w[wr_1 wr_2].each do |id|
        path = File.join(runs_dir, "#{id}.json")
        before = File.read(path)
        [-> { store.run(id) }, -> { store.change(id) { |run| merged(run, "state" => "cancelled") } }].each do |call|
          expect(&call).to raise_error(Workspace::Error, /The file of workflow run #{id} can't be read as a run \(#{Regexp.escape(path)}\).*workspace lock clear NAME.*delete the file/) { |error|
            expect(error.code).to eq("unknown_run")
            expect(error.details).to eq("run_id" => id, "path" => path)
          }
        end
        expect(File.read(path)).to eq(before)
      end
      expect(Dir.exist?(archive_dir)).to be false
    end
  end

  describe "read by a process with no UTF-8 locale" do
    it "reads back the non-ASCII text a run holds, as UTF-8, through every way a run is read" do
      create("inputs" => {"task" => "café"})
      store.change("wr_1") { |run| merged(run, "note" => "naïve") }

      without_utf8_locale do
        expect(File.read(File.join(runs_dir, "wr_1.json")).encoding).to eq(Encoding::US_ASCII)
        run = store.run("wr_1").to_h
        expect(run).to include("inputs" => {"task" => "café"}, "note" => "naïve")
        expect(run["note"].encoding).to eq(Encoding::UTF_8)
        expect(store.going.map(&:id)).to eq(["wr_1"])
        expect(store.unreadable).to eq([])
        expect(store.change("wr_1") { |each| merged(each, "note" => "déjà vu") }.to_h["note"]).to eq("déjà vu")
        expect(store.create(whole.merge("title" => "Über"))["id"]).to eq("wr_2")
      end
      expect(JSON.parse(File.read(File.join(runs_dir, "wr_1.json"), encoding: "UTF-8"))["note"]).to eq("déjà vu")
      expect(store.run("wr_2").to_h["title"]).to eq("Über")
    end

    it "calls a run file whose bytes are not UTF-8 unreadable, in any locale" do
      create
      path = File.join(runs_dir, "wr_1.json")
      File.binwrite(path, File.binread(path).sub("rpiv", "rp\xFFiv".b))

      [-> { without_utf8_locale { store.unreadable } }, -> { store.unreadable }].each { |call| expect(call.call).to eq([path]) }
      without_utf8_locale do
        expect { store.run("wr_1") }.to raise_error(Workspace::Error) { |error| expect(error.details).to eq("run_id" => "wr_1", "path" => path) }
      end
    end
  end

  it "refuses, as a workspace error, to store text that is not valid UTF-8, and leaves the run as it was" do
    create
    bad = (+"caf\xC3").force_encoding("UTF-8")

    expect { store.change("wr_1") { |run| merged(run, "note" => bad) } }
      .to raise_error(Workspace::Error, /Could not write the workflow run: it holds text that is not valid UTF-8/)
    expect { store.create(whole.merge("note" => bad)) }.to raise_error(Workspace::Error, /not valid UTF-8/)
    expect(store.run("wr_1").to_h).not_to have_key("note")
    expect(Dir.children(runs_dir).grep(/tmp/)).to eq([])
  end

  it "raises unknown_run for an id no run has, or one that is not an id, and leaves no lock file" do
    expect { store.run("wr_9") }.to raise_error(Workspace::Error) { |error| expect(error.details).to eq("run_id" => "wr_9") }
    ["wr_9", "../wr_1", "", nil].each do |id|
      expect { store.run(id) }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_run") }
      expect { store.change(id) { |run| run } }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_run") }
    end
    expect(Dir.exist?(runs_dir) ? Dir.children(runs_dir) : []).to eq([])
  end

  it "lists the runs still going, oldest first, and finished runs newest first" do
    create("created_at" => "2026-10-04T12:00:02Z")
    create("created_at" => "2026-10-04T12:00:01Z")
    create("created_at" => "2026-10-04T12:00:03Z")
    store.change("wr_1") { |run| merged(run, "state" => "completed", "ended_at" => "2026-10-04T13:00:00Z") }
    store.change("wr_3") { |run| merged(run, "state" => "cancelled", "ended_at" => "2026-10-04T14:00:00Z") }

    expect(store.going.map(&:id)).to eq(["wr_2"])
    expect(store.finished.map(&:id)).to eq(%w[wr_3 wr_1])
  end

  it "skips a file that is not a run when listing" do
    create
    File.write(File.join(runs_dir, "junk.json"), "{not json")
    File.write(File.join(runs_dir, "list.json"), "[]")

    expect(store.going.map(&:id)).to eq(["wr_1"])
  end

  it "runs the check under a lock shared by every creator, so of two concurrent creations only one passes it" do
    checker = lambda do |store_for_child|
      lambda do
        raise Workspace::Error.new("taken", code: "checkout_has_run") if store_for_child.going.any?
        sleep 0.2
      end
    end
    results = 2.times.map do
      reader, writer = IO.pipe
      pid = fork do
        child = described_class.new(dir: runs_dir, archive_dir: archive_dir)
        outcome = begin
          child.create(whole.merge("state" => "running", "created_at" => "t"), checker.call(child))["id"]
          "created"
        rescue Workspace::Error => e
          e.code
        end
        writer.puts outcome
        exit!(0)
      end
      writer.close
      [pid, reader]
    end
    outcomes = results.map do |pid, reader|
      Process.wait(pid)
      reader.read.strip
    end

    expect(outcomes.sort).to eq(%w[checkout_has_run created])
    expect(store.going.size).to eq(1)
  end

  it "reports an unusable create lock as a store error, and runs no check" do
    FileUtils.mkdir_p(File.join(File.dirname(runs_dir), ".create.lock"))
    called = false

    expect { store.create(whole.merge("state" => "running", "created_at" => "t"), -> { called = true }) }
      .to raise_error(Workspace::Error, /Could not access the workflow run store/)
    expect(called).to be(false)
  end

  it "appends one line per event to the run's history" do
    create
    store.record_event("wr_1", "run_started", "workflow" => "rpiv")
    now[0] += 5
    store.record_event("wr_1", "step_dispatched", "step" => "research", "attempt" => 1)

    lines = File.readlines(store.events_path("wr_1")).map { |line| JSON.parse(line) }
    expect(lines).to eq([
      {"ts" => "2026-10-04T12:00:00.000Z", "type" => "run_started", "workflow" => "rpiv"},
      {"ts" => "2026-10-04T12:00:05.000Z", "type" => "step_dispatched", "step" => "research", "attempt" => 1}
    ])
  end

  it "stamps events with millisecond resolution" do
    create
    now[0] = Time.utc(2026, 10, 4, 12, 0, 0, 123_000)
    store.record_event("wr_1", "run_started")

    expect(JSON.parse(File.readlines(store.events_path("wr_1")).last)["ts"]).to match(/\.\d{3}Z\z/).and eq("2026-10-04T12:00:00.123Z")
  end

  it "does not raise when the history can't be written" do
    expect(store.record_event("wr_1", "run_started")).to be_nil
  end

  describe "after_archive" do
    let(:archived) { [] }
    let(:after_archive) { ->(run) { archived << run } }

    def finish(id, n = 1)
      store.change(id) { |run| merged(run, "state" => "completed", "ended_at" => "2026-10-04T13:00:0#{n}Z") }
    end

    it "is called after the run's lock is released" do
      # The archive step deletes the lock file, so the probe opens the one the change holds while it is still there.
      held = nil
      taken = {}
      probe = ->(_run) { taken[:after] = held.flock(File::LOCK_EX | File::LOCK_NB) }
      probing = described_class.new(dir: runs_dir, archive_dir: archive_dir, id_generator: -> { "wr_1" }, after_archive: probe)
      probing.create({"workflow" => "rpiv", "workspace" => "app", "state" => "running"}.merge(whole))
      probing.change("wr_1") do |run|
        held = File.open(File.join(runs_dir, "wr_1.lock"))
        taken[:during] = held.flock(File::LOCK_EX | File::LOCK_NB)
        merged(run, "state" => "completed", "ended_at" => "2026-10-04T13:00:01Z")
      end

      expect(taken).to eq(during: false, after: 0)
    ensure
      held&.close
    end

    it "is not called for a run that is still going" do
      create
      store.change("wr_1") { |run| merged(run, "current" => "plan") }

      expect(archived).to be_empty
    end

    it "is called once with the run, which is by then in the archive" do
      create
      finish("wr_1")

      expect(archived.map(&:id)).to eq(["wr_1"])
      expect(archived.first).to be_a(Workspace::WorkflowRun)
      expect(File.exist?(File.join(archive_dir, "wr_1.json"))).to be(true)
    end

    it "is called, then run_not_active is raised, when a finished run was still in the runs directory" do
      create
      path = File.join(runs_dir, "wr_1.json")
      File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("state" => "completed", "ended_at" => "2026-10-04T13:00:01Z")))

      expect { store.change("wr_1") { |run| run } }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("run_not_active") }
      expect(archived.map(&:id)).to eq(["wr_1"])
    end

    it "is not called when the move to the archive failed" do
      create
      FileUtils.mkdir_p(File.dirname(archive_dir))
      File.write(archive_dir, "a file where the archive directory should be")

      expect { finish("wr_1") }.to raise_error(Workspace::Error)
      expect(archived).to be_empty
    end

    context "when it raises" do
      let(:after_archive) { ->(_run) { raise "boom" } }

      it "still returns the run" do
        create

        expect(finish("wr_1").state).to eq("completed")
      end
    end
  end

  it "deletes nothing without after_archive, however many runs it archives" do
    ids.replace((1..6).map { |n| "wr_#{n}" })
    6.times do |n|
      create
      store.change("wr_#{n + 1}") { |run| merged(run, "state" => "completed", "ended_at" => "2026-10-04T13:00:0#{n}Z") }
    end

    expect(Dir.children(archive_dir).sort).to eq((1..6).map { |n| "wr_#{n}.json" })
  end

  it "reports a store it can't write as an error" do
    FileUtils.mkdir_p(File.dirname(runs_dir))
    File.write(runs_dir, "a file where the directory should be")

    expect { create }.to raise_error(Workspace::Error, /Could not access the workflow run store at #{Regexp.escape(runs_dir)}/)
  end

  describe "typed methods" do
    it "reads a run, the runs going and the runs finished as frozen WorkflowRun values equal to what their files hold" do
      create
      create
      store.change("wr_2") { |run| merged(run, "state" => "completed", "ended_at" => "2026-10-04T13:00:01Z") }
      going_file = JSON.parse(File.read(File.join(runs_dir, "wr_1.json")))
      finished_file = JSON.parse(File.read(File.join(archive_dir, "wr_2.json")))

      expect(store.run("wr_1")).to be_a(Workspace::WorkflowRun).and be_frozen
      expect(store.run("wr_1").to_h).to eq(going_file)
      expect(store.run("wr_2").to_h).to eq(finished_file)
      expect(store.going.map(&:to_h)).to eq([going_file])
      expect(store.finished.map(&:to_h)).to eq([finished_file])
      expect(store.going.size).to eq(1)
      expect(store.finished.size).to eq(1)
      expect { store.run("wr_nope") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }
    end

    it "finds the run going on a checkout by realpath" do
      checkout = File.join(@dir, "checkout")
      FileUtils.mkdir_p(checkout)
      link = File.join(@dir, "link")
      File.symlink(checkout, link)
      create("worktree" => checkout)
      create("worktree" => File.join(@dir, "missing"))

      expect(store.on_checkout(link).to_h["id"]).to eq("wr_1")
      expect(store.on_checkout(@dir)).to be_nil
      expect(store.on_checkout(File.join(@dir, "missing"))).to be_nil
    end

    it "says whether a run is going, false for a finished or unknown one" do
      create
      create
      store.change("wr_2") { |run| merged(run, "state" => "completed", "ended_at" => "2026-10-04T13:00:01Z") }

      expect(store.going?("wr_1")).to be true
      expect(store.going?("wr_2")).to be false
      expect(store.going?("wr_nope")).to be false
    end

    it "finds the other run whose parked resume still waits for a pane" do
      later = (now.first + 60).utc.iso8601
      earlier = (now.first - 60).utc.iso8601
      create("pane" => "%1", "parked" => {"expires_at" => later})
      create("pane" => "%9", "parked" => {"expires_at" => later, "pane" => "%2"})
      create("pane" => "%3", "parked" => {"expires_at" => earlier})

      expect(store.parked_on("%1", except: nil, now: now.first).id).to eq("wr_1")
      expect(store.parked_on("%2", except: nil, now: now.first).id).to eq("wr_2")
      expect(store.parked_on("%9", except: nil, now: now.first)).to be_nil
      expect(store.parked_on("%1", except: "wr_1", now: now.first)).to be_nil
      expect(store.parked_on("%3", except: nil, now: now.first)).to be_nil
    end

    it "finds the other waiting run whose retry or budget hold keeps a pane while it is the same pane" do
      create("state" => "waiting", "pane" => "%1", "backoff" => {"identity" => "a"})
      create("state" => "waiting", "pane" => "%9", "budget_hold" => {"pane" => "%2", "identity" => "b"})
      create("state" => "waiting", "pane" => "%3", "backoff" => {"blocked" => "pane_busy"})
      create("state" => "running", "pane" => "%4", "backoff" => {})
      asked = []
      same = ->(pane, identity) { (asked << [pane, identity]) && identity != "b" }

      expect(store.backoff_on("%1", except: nil, same_pane: same).id).to eq("wr_1")
      expect(store.backoff_on("%2", except: nil, same_pane: same)).to be_nil
      expect(store.backoff_on("%1", except: "wr_1", same_pane: same)).to be_nil
      expect(store.backoff_on("%3", except: nil, same_pane: same)).to be_nil
      expect(store.backoff_on("%4", except: nil, same_pane: same)).to be_nil
      expect(asked).to eq([["%1", "a"], ["%2", "b"]])
    end

    it "stores the run the block returns and returns it" do
      create

      result = store.change("wr_1") { |run| Workspace::WorkflowRun.from_h(run.to_h.merge("note" => "kept")) }

      expect(result).to be_a(Workspace::WorkflowRun)
      expect(result.to_h["note"]).to eq("kept")
      expect(store.run("wr_1").to_h["note"]).to eq("kept")
    end

    it "stores the run it read when the block returns nil" do
      create
      before = File.read(File.join(runs_dir, "wr_1.json"))

      result = store.change("wr_1") { |_run| nil }

      expect(result.to_h).to eq(store.run("wr_1").to_h)
      expect(File.read(File.join(runs_dir, "wr_1.json"))).to eq(before)
    end

    it "archives a run the block finished" do
      create

      store.change("wr_1") { |run| Workspace::WorkflowRun.from_h(run.to_h.merge("state" => "completed", "ended_at" => "2026-10-04T13:00:01Z")) }

      expect(File.exist?(File.join(runs_dir, "wr_1.json"))).to be(false)
      expect(File.exist?(File.join(archive_dir, "wr_1.json"))).to be(true)
      expect(File.exist?(File.join(runs_dir, "wr_1.lock"))).to be(false)
      expect(store.finished.map { |r| r.to_h["id"] }).to eq(["wr_1"])
    end

    it "raises unknown_run and run_not_active, and retries the archive of a finished run still going" do
      create
      expect { store.change("wr_nope") { |run| run } }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }

      path = File.join(runs_dir, "wr_1.json")
      File.write(path, JSON.pretty_generate(store.run("wr_1").to_h.merge("state" => "failed", "ended_at" => "2026-10-04T13:00:01Z")))
      expect { store.change("wr_1") { |run| run } }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("run_not_active") }
      expect(File.exist?(path)).to be(false)
      expect(File.exist?(File.join(archive_dir, "wr_1.json"))).to be(true)
      expect { store.change("wr_1") { |run| run } }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("run_not_active") }
    end

    it "returns nil from a nonblocking change while another process changes the run, without yielding" do
      create
      reader, writer = IO.pipe
      release_reader, release_writer = IO.pipe
      pid = fork do
        described_class.new(dir: runs_dir, archive_dir: archive_dir).change("wr_1") do |run|
          writer.puts "held"
          release_reader.gets
          merged(run, "note" => "held")
        end
        exit!(0)
      end
      reader.gets
      yielded = false

      expect(store.change("wr_1", nonblocking: true) { |run| (yielded = true) && run }).to be_nil
      expect(yielded).to be(false)

      release_writer.puts "go"
      Process.wait(pid)
      expect(store.run("wr_1").to_h["note"]).to eq("held")
    end
  end

  describe "#change_owed" do
    let(:entry) { {"kind" => "alert", "key" => "k", "since" => "2026-10-04T11:00:00Z", "claimed_at" => nil} }

    it "rewrites only owed on a running run, with no history line and the other keys untouched" do
      create("note" => "kept")
      before = store.run("wr_1").to_h

      stored = store.change_owed("wr_1") { |owed| owed + [entry] }

      expect(stored.owed).to eq([entry])
      expect(store.run("wr_1").to_h).to eq(before.merge("owed" => [entry]))
      expect(File.exist?(File.join(runs_dir, "wr_1.events.jsonl"))).to be(false)
    end

    it "removes the owed key when the block returns an empty list, and changes nothing for nil" do
      create
      store.change_owed("wr_1") { [entry] }
      expect(store.change_owed("wr_1") { nil }.owed).to eq([entry])

      store.change_owed("wr_1") { [] }

      expect(JSON.parse(File.read(File.join(runs_dir, "wr_1.json")))).not_to have_key("owed")
    end

    it "yields an empty list for a run file with no owed key" do
      create
      seen = nil
      store.change_owed("wr_1") { |owed| (seen = owed) && nil }

      expect(seen).to eq([])
    end

    it "rewrites an archived run in the archive, without archiving again or calling the keeper" do
      archived = []
      keeping = described_class.new(dir: runs_dir, archive_dir: archive_dir, clock: -> { now.first }, id_generator: -> { "wr_1" }, after_archive: ->(run) { archived << run["id"] })
      keeping.create({"workflow" => "rpiv", "workspace" => "app", "state" => "running"}.merge(whole))
      keeping.change("wr_1") { |run| merged(run, "state" => "completed", "owed" => [entry]) }
      archived.clear
      before = JSON.parse(File.read(File.join(archive_dir, "wr_1.json")))

      keeping.change_owed("wr_1") { [] }

      after = JSON.parse(File.read(File.join(archive_dir, "wr_1.json")))
      expect(after).to eq(before.except("owed"))
      expect(archived).to eq([])
      expect(Dir.children(runs_dir)).to eq([])
    end

    it "raises unknown_run for a run in neither place or an id that is not a run id" do
      expect { store.change_owed("wr_nope") { [] } }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_run") }
      expect { store.change_owed("../x") { [] } }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_run") }
      expect(Dir.children(runs_dir)).to eq([]) if File.directory?(runs_dir)
    end
  end

  describe "#delete_archived with owed entries" do
    def archive_with(owed)
      run = create
      store.change(run["id"]) { |read| merged(read, "state" => "completed", "owed" => owed) }
      run["id"]
    end

    it "keeps a run holding an entry younger than the maximum age" do
      id = archive_with([{"kind" => "alert", "key" => "k", "since" => (now.first - 3600).iso8601}])
      store.record_event(id, "run_started")

      store.delete_archived(id)

      expect(File.exist?(File.join(archive_dir, "#{id}.json"))).to be(true)
      expect(store.run(id)).not_to be_nil
    end

    it "deletes a run whose entries have expired" do
      id = archive_with([{"kind" => "alert", "key" => "k", "since" => (now.first - Workspace::WorkflowOwed::OWED_MAX_AGE - 1).iso8601}])

      store.delete_archived(id)

      expect(Dir.children(archive_dir)).to eq([])
    end
  end
end
