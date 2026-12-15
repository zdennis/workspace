require "tmpdir"
require "json"

# The task list, the queue and its history are all real, in a temporary directory.
RSpec.describe Workspace::WorkQueueTaskAdds do
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "work-queue.json") }
  let(:history_path) { File.join(dir, "work-queue-history.jsonl") }
  let(:now) { Time.utc(2026, 12, 14, 12, 0, 0) }
  let(:clock) { double("clock", now: now) }
  let(:ids) { (1..99).map { |n| format("%08d", n) }.each }
  # A history that runs `on_read` once, just after a lookup has read it.
  let(:history_class) do
    Class.new(Workspace::WorkQueueHistory) do
      attr_writer :on_read

      def entries(**)
        hook = @on_read
        @on_read = nil
        super.tap { hook&.call }
      end
    end
  end
  let(:history) { history_class.new(path: history_path, clock: clock) }
  let(:store) { Workspace::WorkQueueStore.new(path: path, history: history, clock: clock, id_generator: -> { ids.next }) }

  after { FileUtils.remove_entry(dir) }

  # @param needs [Hash{String=>Array<String>}] task id to the ids it needs, in the list's order
  def list(needs)
    definition = {"id" => "rpiv", "inputs" => {"task" => {"required" => true}}}
    tasks = needs.map { |id, needed| {"id" => id, "title" => "Do #{id}", "text" => "Work on #{id}", "needs" => needed} }
    Workspace::WorkQueueTaskList.parse(JSON.generate("schema_version" => 1, "id" => "csv", "workflow" => "rpiv", "tasks" => tasks),
      label: "tasks.json", origin: {"type" => "file", "path" => "/w/tasks.json"}, find_workflow: ->(_id) { definition })
  end

  # A list whose tasks name their own worktree: T1 true, T2 false, T3 says nothing.
  def worktree_list(**list_keys)
    definition = {"id" => "rpiv", "inputs" => {"task" => {"required" => true}}}
    tasks = [true, false, nil].each_with_index.map do |value, index|
      {"id" => "T#{index + 1}", "text" => "Work"}.merge(value.nil? ? {} : {"worktree" => value})
    end
    Workspace::WorkQueueTaskList.parse(JSON.generate({"schema_version" => 1, "id" => "csv", "workflow" => "rpiv", "tasks" => tasks}.merge(list_keys)),
      label: "tasks.json", origin: {"type" => "file", "path" => "/w/tasks.json"}, find_workflow: ->(_id) { definition })
  end

  def adds(needs, headless: false, on_fail: "stop", added_by: nil, target: nil, added_via: nil)
    described_class.new(store: store, list: list(needs), headless: headless, on_fail: on_fail, added_by: added_by, target: target, added_via: added_via)
  end

  def add(needs, retry_failed: false)
    adds(needs).call(retry_failed: retry_failed)
  end

  def outcomes(entries)
    entries.to_h { |entry| [entry.task.id, entry.outcome] }
  end

  def positions(entries)
    entries.to_h { |entry| [entry.task.id, entry.position] }
  end

  def queued
    store.snapshot["items"].map { |item| item.dig("source", "task") }
  end

  # Ends a task that is on the queue.
  def finish(id, outcome)
    store.transaction do |queue|
      item = queue.items.find { |each| each["dedupe_key"] == "task-list:csv/#{id}" }
      queue.finish(item["id"], outcome: outcome)
    end
  end

  def past(id, outcome, finished_at: "2026-12-01T00:00:00.000Z")
    history.append("id" => "old-#{id}", "dedupe_key" => "task-list:csv/#{id}", "outcome" => outcome, "finished_at" => finished_at)
  end

  def claim(active: true)
    store.transaction do |queue|
      item = queue.claim_next(claimed_by: {"pid" => 1})
      queue.record_run(item["id"], claim: item["claim"], run_id: "wr_1") if active
      item["id"]
    end
  end

  def item_of(id)
    store.snapshot["items"].find { |item| item.dig("source", "task") == id }
  end

  # The id of the item each stored need of a task leads to now, and its state.
  def stands(id)
    needs = Workspace::WorkQueueNeeds.new(items: store.snapshot["items"], finished: -> { history.entries })
    needs.resolve(item_of(id)).map { |need| [need.id, need.state, need.verdict] }
  end

  def bytes
    [path, history_path].map { |file| File.binread(file) if File.exist?(file) }
  end

  describe "#call" do
    it "adds the tasks after their needs, then answers unchanged for each" do
      tasks = {"T3" => ["T2"], "T1" => [], "T2" => ["T1"]}
      first = add(tasks)
      expect(outcomes(first)).to eq("T1" => :added, "T2" => :added, "T3" => :added)
      expect(positions(first)).to eq("T1" => 1, "T2" => 2, "T3" => 3)
      expect(queued).to eq(%w[T1 T2 T3])
      before = bytes

      again = add(tasks)
      expect(outcomes(again)).to eq("T1" => :unchanged, "T2" => :unchanged, "T3" => :unchanged)
      expect(again.map { |entry| entry.item["id"] }).to eq(first.map { |entry| entry.item["id"] })
      expect(positions(again)).to eq("T1" => 1, "T2" => 2, "T3" => 3)
      expect(bytes).to eq(before)
    end

    it "puts the options, the spec and the source on each item" do
      adds({"T1" => []}, headless: true, on_fail: "continue", added_by: "%3", target: "any").call(retry_failed: false)
      expect(store.snapshot["items"].first).to include("kind" => "workflow", "spec" => {"workflow" => "rpiv", "prompt" => "Work on T1"},
        "headless" => true, "on_fail" => "continue", "added_by" => "%3", "target" => "any", "dedupe_key" => "task-list:csv/T1",
        "source" => {"type" => "file", "path" => "/w/tasks.json", "list" => "csv", "task" => "T1", "title" => "Do T1"})
    end

    it "stores the caller's via on each item, and no key without one" do
      adds({"T1" => []}, added_by: "agent", added_via: {"kind" => "claude"}).call(retry_failed: false)
      expect(store.snapshot["items"].first).to include("added_by" => "agent", "added_via" => {"kind" => "claude"})
    end

    it "asks for a worktree of its own, from the base given, for every task, and for none without" do
      described_class.new(store: store, list: list("T1" => [], "T2" => ["T1"]), headless: false, on_fail: "stop", added_by: nil, target: nil,
        worktree: true, base: "origin/next").call(retry_failed: false)
      add({"T3" => []})

      first, second, plain = store.snapshot["items"]
      expect([first, second]).to all(include("worktree" => true, "base" => "origin/next"))
      expect(plain.keys).not_to include("worktree", "base")
    end

    it "makes a worktree item of a task that says so, and of every task when the flag is given" do
      described_class.new(store: store, list: worktree_list, headless: false, on_fail: "stop", added_by: nil, target: nil).call(retry_failed: false)

      expect(store.snapshot["items"].map { |item| item["worktree"] }).to eq([true, nil, nil])
    end

    it "lets the flag win over a task's false, and takes the base for the tasks it applies to" do
      described_class.new(store: store, list: worktree_list(worktree: false), headless: false, on_fail: "stop", added_by: nil, target: nil,
        worktree: true, base: "origin/next").call(retry_failed: false)

      items = store.snapshot["items"]
      expect(items.map { |item| item["worktree"] }).to eq([true, true, true])
      expect(items.map { |item| item["base"] }).to eq(%w[origin/next origin/next origin/next])
    end

    it "leaves finished tasks out, and queues only those that ended badly with retry_failed" do
      bad = {"T2" => "failed", "T3" => "cancelled", "T4" => "skipped", "T5" => "interrupted", "T6" => "launch_failed"}
      past("T1", "succeeded")
      bad.each { |id, outcome| past(id, outcome) }
      tasks = %w[T1 T2 T3 T4 T5 T6].to_h { |id| [id, []] }

      entries = add(tasks)
      expect(outcomes(entries)).to eq({"T1" => :unchanged}.merge(bad.transform_values { :not_queued }))
      expect(entries.to_h { |entry| [entry.task.id, entry.last_outcome] }).to eq({"T1" => "succeeded"}.merge(bad))
      expect(entries.map(&:item) + entries.map(&:position)).to all(be_nil)
      expect(entries.map { |entry| entry.finished["id"] }).to eq(%w[old-T1 old-T2 old-T3 old-T4 old-T5 old-T6])
      expect(File.exist?(path)).to be(false)

      retried = add(tasks, retry_failed: true)
      expect(outcomes(retried)).to eq({"T1" => :unchanged}.merge(bad.transform_values { :added }))
      expect(retried.last).to have_attributes(finished: nil, last_outcome: nil)
      expect(queued).to eq(bad.keys)
    end

    it "answers unchanged once a retried task has succeeded" do
      past("T1", "failed")
      add({"T1" => []}, retry_failed: true)
      finish("T1", "succeeded")
      expect(add({"T1" => []}, retry_failed: true).first).to have_attributes(outcome: :unchanged, last_outcome: "succeeded")
      expect(queued).to eq([])
    end

    it "goes by the newest history entry of a task" do
      past("T1", "succeeded", finished_at: "2026-12-01T00:00:00.000Z")
      past("T1", "failed", finished_at: "2026-12-02T00:00:00.000Z")
      expect(add({"T1" => []}).first).to have_attributes(outcome: :not_queued, last_outcome: "failed")
    end

    it "answers unchanged for a held task, with and without retry_failed" do
      past("T1", "failed")
      add({"T1" => []}, retry_failed: true)
      id = claim
      store.transaction { |queue| queue.hold(id, reason: "run_failed") }
      [false, true].each do |retry_failed|
        expect(add({"T1" => []}, retry_failed: retry_failed).first).to have_attributes(outcome: :unchanged, position: 1, finished: nil)
      end
      expect(queued).to eq(%w[T1])
    end

    context "with a nearly full queue" do
      it "adds nothing when the new tasks don't all fit" do
        49.times { store.add(kind: "go", spec: {}) }
        before = bytes
        expect { add({"T1" => [], "T2" => []}) }.to raise_error(Workspace::Error) { |error|
          expect(error.code).to eq("queue_full")
          expect(error.details).to eq(limit: 50, needed: 2, free: 1)
        }
        expect(bytes).to eq(before)
      end

      it "doesn't count the tasks it leaves alone" do
        add({"T1" => []})
        past("T2", "succeeded")
        past("T3", "failed")
        48.times { store.add(kind: "go", spec: {}) }
        tasks = {"T1" => [], "T2" => [], "T3" => [], "T4" => []}
        expect(outcomes(add(tasks))).to eq("T1" => :unchanged, "T2" => :unchanged, "T3" => :not_queued, "T4" => :added)
        expect(outcomes(add(tasks))).to include("T4" => :unchanged)
      end
    end

    context "with a task that needs another" do
      let(:tasks) { {"T1" => [], "T2" => ["T1"]} }

      it "puts a retried need before its queued follower, and reports where both ended up" do
        add(tasks)
        finish("T1", "failed")
        store.add(kind: "go", spec: {})
        entries = add(tasks, retry_failed: true)
        expect(outcomes(entries)).to eq("T1" => :added, "T2" => :unchanged)
        expect(positions(entries)).to eq("T1" => 1, "T2" => 2)
        expect(queued).to eq(["T1", "T2", nil])
      end

      it "reports an added task's place after a later add went before it" do
        chain = {"A" => [], "B" => [], "C" => ["B"]}
        past("A", "failed")
        past("B", "failed")
        add(chain)
        # A goes to the end, after C; then B goes before C and moves A along.
        expect(positions(add(chain, retry_failed: true))).to eq("A" => 3, "B" => 1, "C" => 2)
        expect(queued).to eq(%w[B C A])
      end

      it "puts a retried need before a follower that needs it through another task" do
        chain = {"T1" => [], "T2" => ["T1"], "T3" => ["T2"]}
        past("T1", "failed")
        past("T2", "succeeded")
        add(chain)
        add(chain, retry_failed: true)
        expect(queued).to eq(%w[T1 T3])
      end

      {"starting" => false, "running" => true}.each do |state, active|
        it "doesn't go before a follower that is #{state}" do
          past("T1", "failed")
          add(tasks)
          claim(active: active)
          store.add(kind: "go", spec: {})
          expect(positions(add(tasks, retry_failed: true))).to eq("T1" => 3, "T2" => 1)
        end
      end

      it "adds a task whose need is left out and names the need, but not with retry_failed" do
        past("T1", "failed")
        entries = add(tasks.merge("T3" => ["T2"]))
        expect(outcomes(entries)).to eq("T1" => :not_queued, "T2" => :added, "T3" => :added)
        expect(entries.map(&:needs_unmet)).to eq([[], ["T1"], []])
        expect(add(tasks, retry_failed: true).map(&:needs_unmet)).to eq([[], []])
      end
    end

    describe "the needs it stores" do
      let(:tasks) { {"T1" => [], "T2" => ["T1"]} }

      it "are the items of the needed tasks, with their until, and none for a task without needs" do
        add({"T3" => [{"task" => "T1", "until" => "merged"}, "T2"], "T1" => [], "T2" => ["T1"]})
        one = item_of("T1")["id"]
        two = item_of("T2")["id"]
        expect(item_of("T1")).not_to have_key("needs")
        expect(item_of("T2")["needs"]).to eq([{"item" => one, "until" => "completed", "list" => "csv", "task" => "T1"}])
        expect(item_of("T3")["needs"]).to eq([
          {"item" => one, "until" => "merged", "list" => "csv", "task" => "T1"}, {"item" => two, "until" => "completed", "list" => "csv", "task" => "T2"}
        ])
      end

      it "name a task that is running" do
        add({"T1" => []})
        id = claim
        add(tasks)
        expect(stands("T2")).to eq([[id, "active", "need_waiting"]])
      end

      it "name a task that succeeded by its finished item" do
        add({"T1" => []})
        id = finish("T1", "succeeded")["id"]
        add(tasks)
        expect(item_of("T2")["needs"]).to eq([{"item" => id, "until" => "completed", "list" => "csv", "task" => "T1"}])
        expect(stands("T2")).to eq([[id, "succeeded", "ready"]])
      end

      it "name a task that is left out by its newest finished item" do
        add({"T1" => []})
        finish("T1", "failed")
        add({"T1" => []}, retry_failed: true)
        id = finish("T1", "cancelled")["id"]
        expect(outcomes(add(tasks))).to eq("T1" => :not_queued, "T2" => :added)
        expect(item_of("T2")["needs"]).to eq([{"item" => id, "until" => "completed", "list" => "csv", "task" => "T1"}])
        expect(stands("T2")).to eq([[id, "cancelled", "need_failed"]])
      end

      it "name the pending item of a task that is queued again, not its finished one" do
        add({"T1" => []})
        finish("T1", "failed")
        add({"T1" => []}, retry_failed: true)
        add(tasks)
        expect(item_of("T2")["needs"].first["item"]).to eq(item_of("T1")["id"])
      end

      it "stay as they are on a queued task, which then waits for the retry of the task it needs" do
        add(tasks)
        old = finish("T1", "failed")["id"]
        before = item_of("T2")["needs"]
        expect(stands("T2")).to eq([[old, "failed", "need_failed"]])

        expect(outcomes(add(tasks, retry_failed: true))).to eq("T1" => :added, "T2" => :unchanged)
        expect(item_of("T2")["needs"]).to eq(before)
        expect(stands("T2")).to eq([[item_of("T1")["id"], "queued", "need_waiting"]])
      end

      it "stay as they are on a queued task whose needs changed in the list" do
        add({"T1" => [], "T2" => []})
        before = bytes
        expect(outcomes(add(tasks))).to eq("T1" => :unchanged, "T2" => :unchanged)
        expect(bytes).to eq(before)
      end
    end

    it "names a left-out need of a queued task by the needs stored on it, not by the list" do
      add({"T1" => [], "T2" => ["T1"], "T3" => []})
      finish("T1", "failed")
      entries = add({"T1" => [], "T2" => [], "T3" => ["T1"]})
      expect(entries.to_h { |entry| [entry.task.id, entry.needs_unmet] }).to eq("T1" => [], "T2" => ["T1"], "T3" => [])
    end

    context "with a list edited so that a retried task needs a queued one that waits for it" do
      let(:edited) { {"T0" => [], "T1" => ["T3"], "T2" => [], "T3" => ["T2"]} }

      before do
        add({"T1" => [], "T2" => ["T1"]})
        finish("T1", "failed")
      end

      it "refuses the cycle in the dry run and in the add, and adds nothing" do
        before = bytes
        follower = item_of("T2")["id"]
        expect { adds(edited).preview(retry_failed: true) }.to raise_error(Workspace::Error) { |error|
          expect(error.code).to eq("queue_needs_cycle")
          expect(error.details).to eq(items: ["task-list:csv/T1", "task-list:csv/T3", follower, "task-list:csv/T1"])
          expect(error.message).to include("task-list:csv/T1 (Do T1) -> task-list:csv/T3 (Do T3) -> #{follower} (Do T2) -> task-list:csv/T1")
        }
        expect { add(edited, retry_failed: true) }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("queue_needs_cycle") }
        expect(bytes).to eq(before)
      end

      it "takes the list in both when the failed task is left out" do
        expect(outcomes(adds(edited).preview(retry_failed: false))).to eq("T0" => :would_add, "T2" => :unchanged, "T3" => :would_add, "T1" => :not_queued)
        expect(outcomes(add(edited))).to eq("T0" => :added, "T2" => :unchanged, "T3" => :added, "T1" => :not_queued)
      end
    end

    it "doesn't add a task twice when its item finishes during the call" do
      add({"T1" => []})
      finisher = nil
      still_waiting = nil
      history.on_read = lambda do
        finisher = Thread.new { finish("T1", "succeeded") }
        still_waiting = finisher.join(0.2).nil?
      end
      expect(add({"T1" => [], "T2" => []}).map(&:outcome)).to eq(%i[unchanged added])
      finisher.join
      expect(still_waiting).to be(true)
      expect(queued).to eq(%w[T2])
      expect(add({"T1" => [], "T2" => []}).first).to have_attributes(outcome: :unchanged, last_outcome: "succeeded")
      expect(queued).to eq(%w[T2])
    end
  end

  describe "#preview" do
    let(:tasks) { {"T1" => [], "T2" => ["T1"], "T3" => [], "T4" => []} }

    it "answers as the call would and writes nothing" do
      add({"T3" => []})
      past("T1", "failed")
      past("T4", "succeeded")
      before = bytes
      entries = adds(tasks).preview(retry_failed: false)
      expect(outcomes(entries)).to eq("T1" => :not_queued, "T2" => :would_add, "T3" => :unchanged, "T4" => :unchanged)
      expect(entries[1]).to have_attributes(item: nil, position: nil, finished: nil, needs_unmet: ["T1"])
      expect(entries[2].position).to eq(1)
      expect(outcomes(adds(tasks).preview(retry_failed: true))).to include("T1" => :would_add, "T2" => :would_add)
      expect(bytes).to eq(before)
    end

    it "makes no queue file" do
      adds(tasks).preview(retry_failed: false)
      expect(bytes).to eq([nil, nil])
    end

    it "refuses a list that doesn't fit" do
      49.times { store.add(kind: "go", spec: {}) }
      expect { adds({"T1" => [], "T2" => []}).preview(retry_failed: false) }.to raise_error(Workspace::Error) { |error|
        expect([error.code, error.details]).to eq(["queue_full", {limit: 50, needed: 2, free: 1}])
      }
    end

    it "sees a task that finishes between its two reads" do
      add({"T1" => []})
      history.on_read = -> { finish("T1", "succeeded") }
      expect(adds({"T1" => []}).preview(retry_failed: false).first.outcome).to eq(:unchanged)
    end
  end

  it "doesn't remove a history line past the retention by looking" do
    past("T2", "succeeded")
    old = JSON.generate("id" => "old", "dedupe_key" => "task-list:csv/T1", "outcome" => "succeeded", "finished_at" => "2024-01-01T00:00:00.000Z")
    File.write(history_path, "#{old}\n#{File.read(history_path)}")
    before = bytes
    expect(add({"T2" => []}).first.outcome).to eq(:unchanged)
    expect(adds({"T1" => []}).preview(retry_failed: false).first.outcome).to eq(:would_add)
    expect(bytes).to eq(before)
  end
end
