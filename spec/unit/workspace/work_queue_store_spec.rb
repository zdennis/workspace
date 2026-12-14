require "tmpdir"
require "json"

RSpec.describe Workspace::WorkQueueStore do
  let(:dir) { Dir.mktmpdir }
  let(:path) { File.join(dir, "api", "work-queue.json") }
  let(:history_path) { File.join(dir, "api", "work-queue-history.jsonl") }
  let(:now) { Time.utc(2026, 11, 20, 12, 0, 0) }
  let(:clock) { double("clock", now: now) }
  let(:ids) { %w[aaaa1111 bbbb2222 cccc3333 dddd4444 eeee5555].each }
  let(:history) { Workspace::WorkQueueHistory.new(path: history_path, clock: clock) }
  let(:max_items) { 50 }
  let(:store) { described_class.new(path: path, history: history, clock: clock, id_generator: -> { ids.next }, max_items: max_items) }

  after { FileUtils.remove_entry(dir) }

  def add(spec = {"workflow" => "rpiv"}, **options)
    store.add(kind: "workflow", spec: spec, **options)
  end

  def order
    store.snapshot["items"].map { |i| i["id"] }
  end

  def code_of
    yield
    nil
  rescue Workspace::Error => e
    e.code
  end

  describe "#snapshot" do
    it "reads an empty queue, and makes no file, when there is none" do
      expect(store.snapshot).to eq("revision" => 0, "paused" => nil, "items" => [])
      expect(File.exist?(path)).to be(false)
    end
  end

  describe "#add" do
    it "appends a queued item with the design's fields and stable id" do
      outcome, item, position = add({"workflow" => "rpiv"}, headless: true, on_fail: "continue", dedupe_key: "k", added_by: "%3")
      expect([outcome, position]).to eq([:added, 1])
      expect(item).to include("id" => "aaaa1111", "kind" => "workflow", "spec" => {"workflow" => "rpiv"}, "headless" => true,
        "on_fail" => "continue", "added_at" => "2026-11-20T12:00:00.000Z", "added_by" => "%3", "dedupe_key" => "k",
        "state" => "queued", "started_at" => nil, "reason" => nil,
        "result" => {"run_id" => nil, "log_path" => nil, "error" => nil})
      expect(store.snapshot["items"]).to eq([item])
    end

    it "keeps a source on the item and in the history, and has no such key without one" do
      _, with, = add({}, source: {"type" => "file", "task" => "T1"})
      _, without, = add
      expect(with["source"]).to eq("type" => "file", "task" => "T1")
      expect(without).not_to have_key("source")
      store.transaction { |queue| [with, without].each { |item| queue.finish(item["id"], outcome: "succeeded") } }
      expect(history.entries.map { |entry| entry["source"] }).to eq([{"type" => "file", "task" => "T1"}, nil])
      expect(history.entries.last).not_to have_key("source")
    end

    it "adds a dedupe key that is only in the history" do
      _, item, = add({}, dedupe_key: "k")
      store.transaction { |queue| queue.finish(item["id"], outcome: "succeeded") }
      expect(add({}, dedupe_key: "k").first).to eq(:added)
    end

    it "writes the file at mode 0600" do
      add
      expect(File.stat(path).mode & 0o777).to eq(0o600)
    end

    it "leaves a target off the options as nil" do
      _, item, = add
      expect(item["target"]).to be_nil
    end

    it "records a target of any" do
      _, item, = add({}, target: "any")
      expect(item["target"]).to eq("any")
      expect(store.snapshot["items"].first["target"]).to eq("any")
    end

    it "records a target naming a workspace" do
      _, item, = add({}, target: "api")
      expect(item["target"]).to eq("api")
    end

    it "refuses an empty target" do
      expect(code_of { add({}, target: "") }).to eq("invalid_queue_target")
    end

    it "refuses a blank target" do
      expect(code_of { add({}, target: "   ") }).to eq("invalid_queue_target")
    end

    it "refuses a target that is not a string" do
      expect(code_of { add({}, target: 12) }).to eq("invalid_queue_target")
    end

    it "retries an id that is taken" do
      store
      generated = %w[aaaa1111 aaaa1111 bbbb2222].each
      other = described_class.new(path: path, history: history, clock: clock, id_generator: -> { generated.next })
      other.add(kind: "go", spec: {})
      other.add(kind: "go", spec: {})
      expect(other.snapshot["items"].map { |i| i["id"] }).to eq(%w[aaaa1111 bbbb2222])
    end

    context "with positions" do
      before { 3.times { add } }

      it "puts :top first among the queued items" do
        add({}, position: :top)
        expect(order.first).to eq("dddd4444")
      end

      it "puts a before: item before the target" do
        _, _, position = add({}, position: {before: "cccc"})
        expect(order).to eq(%w[aaaa1111 bbbb2222 dddd4444 cccc3333])
        expect(position).to eq(3)
      end

      it "puts an after: item after the target" do
        add({}, position: {after: "aaaa"})
        expect(order).to eq(%w[aaaa1111 dddd4444 bbbb2222 cccc3333])
      end

      it "puts :after_current at the top when nothing is current" do
        add({}, position: :after_current)
        expect(order.first).to eq("dddd4444")
      end

      it "puts :after_current right after the current item" do
        store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
        add({}, position: :after_current)
        expect(order).to eq(%w[aaaa1111 dddd4444 bbbb2222 cccc3333])
      end

      it "puts :top after the current item too" do
        store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
        add({}, position: :top)
        expect(order).to eq(%w[aaaa1111 dddd4444 bbbb2222 cccc3333])
      end

      it "refuses to go before the current item" do
        store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
        expect(code_of { add({}, position: {before: "aaaa"}) }).to eq("item_starting")
      end

      it "refuses an unknown target" do
        expect(code_of { add({}, position: {after: "zzzz"}) }).to eq("unknown_queue_item")
      end
    end

    it "gives unchanged for a repeated dedupe key and adds nothing" do
      add({}, dedupe_key: "k")
      revision = store.snapshot["revision"]
      outcome, item, position = add({}, dedupe_key: "k")
      expect([outcome, item["id"], position]).to eq([:unchanged, "aaaa1111", 1])
      expect(store.snapshot).to include("revision" => revision)
      expect(order).to eq(%w[aaaa1111])
    end

    context "with a cap of two" do
      let(:max_items) { 2 }

      it "refuses past it with queue_full" do
        2.times { add }
        error = begin
          add
        rescue Workspace::Error => e
          e
        end
        expect(error.code).to eq("queue_full")
        expect(error.details).to eq(limit: 2)
        expect(order.size).to eq(2)
      end
    end
  end

  describe "#find and prefixes" do
    before { 2.times { add } }

    it "finds by unique prefix" do
      expect(store.find("bb")["id"]).to eq("bbbb2222")
    end

    it "names an unknown id" do
      expect(code_of { store.find("zz") }).to eq("unknown_queue_item")
    end

    it "refuses an empty prefix as unknown, with a message that asks for an id" do
      error = begin
        store.find("")
      rescue Workspace::Error => e
        e
      end
      expect(error.code).to eq("unknown_queue_item")
      expect(error.message).to match(/Give an item id/)
      expect(code_of { store.find(nil) }).to eq("unknown_queue_item")
    end

    it "refuses a prefix of several items" do
      error = begin
        described_class.new(path: path, history: history, clock: clock, id_generator: -> { "aaaa9999" }).add(kind: "go", spec: {})
        store.find("aaaa")
      rescue Workspace::Error => e
        e
      end
      expect(error.code).to eq("ambiguous_queue_item")
      expect(error.details[:matches]).to eq(%w[aaaa1111 aaaa9999])
    end
  end

  describe "#remove" do
    before { 3.times { add } }

    it "removes queued items" do
      removed = store.remove(%w[aaaa cccc])
      expect(removed.map { |i| i["id"] }).to eq(%w[aaaa1111 cccc3333])
      expect(order).to eq(%w[bbbb2222])
    end

    it "removes none when one id is unknown" do
      expect(code_of { store.remove(%w[aaaa zzzz]) }).to eq("unknown_queue_item")
      expect(order.size).to eq(3)
    end

    it "refuses a starting item with item_starting" do
      store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
      expect(code_of { store.remove(%w[aaaa]) }).to eq("item_starting")
    end

    it "refuses an active or held item with item_active" do
      store.transaction do |q|
        item = q.claim_next(claimed_by: {"pid" => 1})
        q.record_run(item["id"], claim: item["claim"], run_id: "r1")
      end
      expect(code_of { store.remove(%w[aaaa]) }).to eq("item_active")
      store.transaction { |q| q.hold("aaaa1111", reason: "gate") }
      expect(code_of { store.remove(%w[aaaa]) }).to eq("item_active")
    end
  end

  describe "#edit" do
    before do
      add({"workflow" => "rpiv", "prompt" => "old", "inputs" => {"a" => "1"}})
      add({"workflow" => "rpiv"})
    end

    it "changes spec and on_fail, merging inputs, and keeps id, place and the rest" do
      before_item = store.snapshot["items"].first
      outcome, item = store.edit("aaaa", prompt: "new", inputs: {"b" => "2"}, on_fail: "continue")
      expect(outcome).to eq(:edited)
      expect(item["spec"]).to eq("workflow" => "rpiv", "prompt" => "new", "inputs" => {"a" => "1", "b" => "2"})
      after_item = store.snapshot["items"].first
      expect(after_item.except("spec", "on_fail")).to eq(before_item.except("spec", "on_fail"))
      expect(order).to eq(%w[aaaa1111 bbbb2222])
    end

    it "answers unchanged for the same values and bumps no revision" do
      revision = store.snapshot["revision"]
      expect(store.edit("aaaa", prompt: "old", inputs: {"a" => "1"}).first).to eq(:unchanged)
      expect(store.snapshot["revision"]).to eq(revision)
    end

    it "keeps a hold" do
      store.put_on_hold("aaaa")
      store.edit("aaaa", prompt: "new")
      expect(store.snapshot["items"].first["on_hold"]).not_to be_nil
    end

    it "checks the revision first, then that the item is queued" do
      expect(code_of { store.edit("aaaa", prompt: "x", if_revision: 99) }).to eq("stale_revision")
      item = store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
      expect(code_of { store.edit("aaaa", prompt: "x") }).to eq("item_starting")
      store.transaction { |q| q.record_run(item["id"], claim: item["claim"], run_id: "r1") }
      expect(code_of { store.edit("aaaa", prompt: "x") }).to eq("item_active")
      expect(code_of { store.edit("aaaa", prompt: "x", if_revision: 99) }).to eq("stale_revision")
    end

    it "refuses the prompt of a go item whose argument is a ref, with reason ref" do
      store.add(kind: "go", spec: {"argument" => "PROJ-1"})
      error = begin
        store.edit("cccc", prompt: "Some new text")
      rescue Workspace::Error => e
        e
      end
      expect([error.code, error.details]).to eq(["item_not_editable", {id: "cccc3333", reason: "ref"}])
      expect(store.edit("cccc", on_fail: "continue").first).to eq(:edited)
    end
  end

  describe "#put_on_hold and #release" do
    before { 3.times { add } }

    it "writes who held, released and edited when given, and nothing when not" do
      via = {"kind" => "claude", "pane" => "%2", "session" => nil}
      stamp = {"actor" => "agent", "via" => via, "at" => "2026-11-20T12:00:00.000Z"}
      expect(store.put_on_hold("aaaa", actor: "agent", via: via).last["held_by"]).to eq(stamp)
      expect(store.release("aaaa", actor: "agent", via: via).last).to include("released_by" => stamp)
      expect(store.release("aaaa", actor: "agent", via: via).last).not_to have_key("held_by")
      expect(store.edit("aaaa", on_fail: "continue", actor: "person").last["edited_by"]).to eq(stamp.merge("actor" => "person", "via" => nil))
      expect(store.put_on_hold("bbbb").last).not_to have_key("held_by")
    end

    it "writes actor and via on a finished history entry, and neither when not given" do
      store.transaction do |queue|
        queue.finish("aaaa1111", outcome: "skipped", actor: "person", via: nil)
        queue.finish("bbbb2222", outcome: "skipped")
      end
      expect(history.entries.first).to include("actor" => "person", "via" => nil)
      expect(history.entries.last).not_to have_key("actor")
    end

    it "stores added_via only when given" do
      _, item, = add({}, added_via: {"kind" => "claude"})
      expect(item["added_via"]).to eq("kind" => "claude")
    end

    def on_hold_ids
      store.snapshot["items"].select { |i| i["on_hold"] }.map { |i| i["id"] }
    end

    it "puts a queued item on hold, keeping its state and place, and says unchanged the second time" do
      outcome, item = store.put_on_hold("bbbb")
      expect([outcome, item["state"], item["on_hold"]]).to eq([:on_hold, "queued", {"at" => "2026-11-20T12:00:00.000Z"}])
      expect(store.put_on_hold("bbbb").first).to eq(:unchanged)
      expect(order).to eq(%w[aaaa1111 bbbb2222 cccc3333])
      expect(on_hold_ids).to eq(%w[bbbb2222])
    end

    it "releases it, and says unchanged for one that is not on hold" do
      store.put_on_hold("bbbb")
      expect(store.release("bbbb").first).to eq(:released)
      expect(on_hold_ids).to eq([])
      expect(store.release("bbbb").first).to eq(:unchanged)
    end

    it "refuses a starting item with item_starting and an active one with item_active" do
      item = store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
      expect(code_of { store.put_on_hold("aaaa") }).to eq("item_starting")
      expect(code_of { store.release("aaaa") }).to eq("item_starting")
      store.transaction { |q| q.record_run(item["id"], claim: item["claim"], run_id: "r1") }
      expect(code_of { store.put_on_hold("aaaa") }).to eq("item_active")
      expect(code_of { store.release("aaaa") }).to eq("item_active")
    end

    it "is not claimed while on hold, and is claimed again in its old place once released" do
      store.put_on_hold("aaaa")
      expect(store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }["id"]).to eq("bbbb2222")
      store.transaction { |q| q.finish("bbbb2222", outcome: "cancelled") }
      store.release("aaaa")
      expect(store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }["id"]).to eq("aaaa1111")
    end

    it "keeps its place through a move of another item and a top add" do
      store.put_on_hold("bbbb")
      store.move("cccc", top: true)
      add
      expect(order).to eq(%w[cccc3333 aaaa1111 bbbb2222 dddd4444])
      expect(on_hold_ids).to eq(%w[bbbb2222])
    end

    it "leaves on_hold out of the history entry" do
      store.put_on_hold("aaaa")
      entry = store.transaction { |q| q.finish("aaaa1111", outcome: "cancelled") }
      expect(entry).not_to have_key("on_hold")
      expect(history.entries.last).not_to have_key("on_hold")
    end

    it "records no event" do
      events = []
      log = double("event_log")
      allow(log).to receive(:record) { |*args, **opts| events << [args, opts] }
      own = described_class.new(path: File.join(dir, "ev", "work-queue.json"), history: history, clock: clock, id_generator: -> { "ffff0001" }, workspace: "api", event_log: log)
      own.add(kind: "workflow", spec: {})
      events.clear
      own.put_on_hold("ffff")
      own.release("ffff")
      expect(events).to be_empty
      own.pause("x")
      expect(events.size).to eq(1)
    end
  end

  describe "#move" do
    before { 3.times { add } }

    it "moves before, after, to the top and to the bottom" do
      expect(store.move("cccc", before: "aaaa")[0]).to eq(:moved)
      expect(order).to eq(%w[cccc3333 aaaa1111 bbbb2222])
      store.move("cccc", after: "bbbb")
      expect(order).to eq(%w[aaaa1111 bbbb2222 cccc3333])
      store.move("cccc", top: true)
      expect(order.first).to eq("cccc3333")
      store.move("cccc", bottom: true)
      expect(order.last).to eq("cccc3333")
    end

    it "returns the item and its new position" do
      _, item, position = store.move("cccc", top: true)
      expect([item["id"], position]).to eq(["cccc3333", 1])
    end

    it "gives unchanged, and bumps no revision, when nothing moves" do
      revision = store.snapshot["revision"]
      expect(store.move("aaaa", top: true)[0]).to eq(:unchanged)
      expect(store.move("cccc", bottom: true)[0]).to eq(:unchanged)
      expect(store.move("bbbb", after: "aaaa")[0]).to eq(:unchanged)
      expect(store.snapshot["revision"]).to eq(revision)
    end

    it "needs exactly one target" do
      expect { store.move("aaaa") }.to raise_error(ArgumentError)
      expect { store.move("aaaa", top: true, bottom: true) }.to raise_error(ArgumentError)
    end

    it "refuses a stale --if-revision with the current one" do
      error = begin
        store.move("cccc", top: true, if_revision: 1)
      rescue Workspace::Error => e
        e
      end
      expect(error.code).to eq("stale_revision")
      expect(error.details).to include(revision: 3, path: path)
      expect(order).to eq(%w[aaaa1111 bbbb2222 cccc3333])
    end

    it "moves when --if-revision matches" do
      expect(store.move("cccc", top: true, if_revision: 3)[0]).to eq(:moved)
    end

    it "gives unchanged when before: or after: names the item itself" do
      expect(store.move("bbbb", before: "bbbb")).to include(:unchanged)
      expect(store.move("bbbb", after: "bbb")[0]).to eq(:unchanged)
      expect(order).to eq(%w[aaaa1111 bbbb2222 cccc3333])
    end

    it "refuses before: a starting item and before: an active item" do
      store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
      expect(code_of { store.move("cccc", before: "aaaa") }).to eq("item_starting")
      store.transaction { |q| q.adopt("aaaa1111", run_id: "r") }
      expect(code_of { store.move("cccc", before: "aaaa") }).to eq("item_active")
      expect(code_of { add({}, position: {before: "aaaa"}) }).to eq("item_active")
      expect(order).to eq(%w[aaaa1111 bbbb2222 cccc3333])
    end

    it "moves after: the current item to the top of the queued items" do
      store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
      store.move("cccc", after: "aaaa")
      expect(order).to eq(%w[aaaa1111 cccc3333 bbbb2222])
    end

    it "refuses a starting item and an active item" do
      store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
      expect(code_of { store.move("aaaa", bottom: true) }).to eq("item_starting")
      store.transaction { |q| q.adopt("aaaa1111", run_id: "r1") }
      expect(code_of { store.move("aaaa", bottom: true) }).to eq("item_active")
    end

    it "keeps the current item first when another goes to the top" do
      store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
      store.move("cccc", top: true)
      expect(order).to eq(%w[aaaa1111 cccc3333 bbbb2222])
    end
  end

  describe "revision" do
    it "starts at 0 and goes up by one on each write" do
      add
      expect(store.snapshot["revision"]).to eq(1)
      add
      store.remove(%w[bbbb])
      expect(store.snapshot["revision"]).to eq(3)
    end

    it "does not change on a read or a transaction that changes nothing" do
      add
      store.transaction { |q| q.items }
      store.find("aaaa")
      expect(store.snapshot["revision"]).to eq(1)
    end

    it "does not write when the block raises" do
      add
      expect { store.transaction { |q| q.set_enabled(true) && raise("boom") } }.to raise_error("boom")
      expect(store.snapshot).to include("revision" => 1)
      expect(store.snapshot).not_to have_key("enabled")
    end
  end

  describe "toggle and pause" do
    it "leaves enabled absent until set, then keeps true and false" do
      add
      expect(store.snapshot).not_to have_key("enabled")
      expect(store.set_enabled(true)).to be(true)
      expect(store.snapshot["enabled"]).to be(true)
      expect(store.set_enabled(true)).to be(false)
      store.set_enabled(false)
      expect(store.snapshot["enabled"]).to be(false)
    end

    it "pauses with a reason and the time, keeping the first reason" do
      expect(store.pause("failed_check")).to be(true)
      expect(store.snapshot["paused"]).to eq("reason" => "failed_check", "at" => "2026-11-20T12:00:00.000Z")
      expect(store.pause("claim_lost")).to be(false)
      expect(store.snapshot["paused"]["reason"]).to eq("failed_check")
    end

    it "resumes, saying whether it was paused" do
      store.pause("x")
      expect(store.resume).to be(true)
      expect(store.snapshot["paused"]).to be_nil
      expect(store.resume).to be(false)
    end
  end

  describe "claims" do
    let(:holder) { {"pid" => 42, "started" => "Thu Nov 20 11:59:00 2026"} }

    before { 2.times { add } }

    it "claims the first queued item as starting with its claim fields" do
      item = store.transaction { |q| q.claim_next(claimed_by: holder) }
      expect(item).to include("id" => "aaaa1111", "state" => "starting", "claimed_at" => "2026-11-20T12:00:00.000Z",
        "claimed_by" => holder, "started_at" => "2026-11-20T12:00:00.000Z")
      expect(item["claim"]).to match(/\A\h{16}\z/)
      expect(store.find("aaaa")).to eq(item)
      expect(store.snapshot["items"].last).not_to have_key("claim")
    end

    it "claims nothing when no item is queued" do
      store.remove(%w[aaaa bbbb])
      expect(store.transaction { |q| q.claim_next(claimed_by: holder) }).to be_nil
    end

    it "claims nothing while a starting, active or held item exists" do
      store.transaction { |q| q.claim_next(claimed_by: holder) }
      expect(store.transaction { |q| q.claim_next(claimed_by: holder) }).to be_nil
      store.transaction { |q| q.adopt("aaaa1111", run_id: "r") }
      expect(store.transaction { |q| q.claim_next(claimed_by: holder) }).to be_nil
      store.transaction { |q| q.hold("aaaa1111", reason: "gate") }
      expect(store.transaction { |q| q.claim_next(claimed_by: holder) }).to be_nil
      expect(store.find("bbbb")["state"]).to eq("queued")
    end

    it "claims the next queued item once the current one is finished" do
      store.transaction { |q| q.claim_next(claimed_by: holder) }
      store.transaction { |q| q.finish("aaaa1111", outcome: "interrupted") }
      expect(store.transaction { |q| q.claim_next(claimed_by: holder) }["id"]).to eq("bbbb2222")
    end

    it "records the run, goes active and clears the claim fields" do
      item = store.transaction { |q| q.claim_next(claimed_by: holder) }
      expect(store.transaction { |q| q.record_run("aaaa1111", claim: item["claim"], run_id: "run-9") }).to eq(:recorded)
      stored = store.find("aaaa")
      expect(stored).to include("state" => "active")
      expect(stored["result"]).to include("run_id" => "run-9")
      expect(stored.keys & %w[claim claimed_at claimed_by]).to eq([])
    end

    it "stores the start branch on the item and keeps it in the history entry" do
      item = store.transaction { |q| q.claim_next(claimed_by: holder) }
      store.transaction { |q| q.record_run("aaaa1111", claim: item["claim"], run_id: "run-9", branch: "feature") }
      expect(store.find("aaaa")).to include("start_branch" => "feature")
      store.transaction { |q| q.finish("aaaa1111", outcome: "succeeded") }
      expect(history.entries.first).to include("start_branch" => "feature")
    end

    it "leaves the start_branch key out when no branch is given" do
      item = store.transaction { |q| q.claim_next(claimed_by: holder) }
      store.transaction { |q| q.record_run("aaaa1111", claim: item["claim"], run_id: "run-9") }
      expect(store.find("aaaa").keys).not_to include("start_branch")
    end

    it "refuses to record when the claim no longer matches" do
      store.transaction { |q| q.claim_next(claimed_by: holder) }
      expect(store.transaction { |q| q.record_run("aaaa1111", claim: "other", run_id: "r") }).to eq(:lost)
      expect(store.find("aaaa")).to include("state" => "starting")
      expect(store.find("aaaa")["result"]["run_id"]).to be_nil
    end

    it "refuses to record when the item is gone or not starting" do
      item = store.transaction { |q| q.claim_next(claimed_by: holder) }
      store.transaction { |q| q.finish("aaaa1111", outcome: "interrupted") }
      expect(store.transaction { |q| q.record_run("aaaa1111", claim: item["claim"], run_id: "r") }).to eq(:lost)
      expect(store.transaction { |q| q.record_run("bbbb2222", claim: item["claim"], run_id: "r") }).to eq(:lost)
    end

    it "adopts a starting item as active, and nothing else" do
      store.transaction { |q| q.claim_next(claimed_by: holder) }
      expect(store.transaction { |q| q.adopt("aaaa1111", run_id: "r7") }["state"]).to eq("active")
      expect(store.transaction { |q| q.adopt("aaaa1111", run_id: "r8") }).to be_nil
      expect(store.transaction { |q| q.adopt("bbbb2222", run_id: "r8") }).to be_nil
    end

    it "holds with a reason and puts a held item back to active" do
      store.transaction { |q| q.adopt(q.claim_next(claimed_by: holder)["id"], run_id: "r") }
      store.transaction { |q| q.hold("aaaa1111", reason: "gate") }
      expect(store.find("aaaa")).to include("state" => "held", "reason" => "gate")
      store.transaction { |q| q.unhold("aaaa1111") }
      expect(store.find("aaaa")).to include("state" => "active", "reason" => nil)
      expect(store.transaction { |q| q.hold("zzzz", reason: "x") }).to be_nil
    end

    describe "a held item's detail" do
      let(:detail) { {"problem" => "commits", "commits" => [{"sha" => "abc1234", "subject" => "Work"}]} }

      before { store.transaction { |q| q.adopt(q.claim_next(claimed_by: holder)["id"], run_id: "r") } }

      it "stores the detail on the held item, leaves the key out without one, and drops it on unhold" do
        store.transaction { |q| q.hold("aaaa1111", reason: "failed_work_on_branch", detail: detail) }
        expect(store.find("aaaa")).to include("state" => "held", "detail" => detail)
        store.transaction { |q| q.unhold("aaaa1111") }
        expect(store.find("aaaa")).not_to have_key("detail")
        store.transaction { |q| q.hold("aaaa1111", reason: "gate") }
        expect(store.find("aaaa")).not_to have_key("detail")
      end

      it "keeps the detail in the history entry when the item finishes" do
        store.transaction { |q| q.hold("aaaa1111", reason: "failed_work_on_branch", detail: detail) }
        store.transaction { |q| q.finish("aaaa1111", outcome: "skipped", reason: "failed_work_on_branch") }
        expect(history.entries(prune: false).last).to include("detail" => detail)
      end

      it "replaces the detail of a held item with refresh_detail, touching neither state, reason nor pause" do
        store.transaction { |q| q.hold("aaaa1111", reason: "failed_work_on_branch", detail: detail) }
        store.pause("failed_work_on_branch")
        paused = store.snapshot["paused"]
        newer = detail.merge("problem" => "cleared")
        store.transaction { |q| q.refresh_detail("aaaa1111", newer) }
        expect(store.find("aaaa")).to include("state" => "held", "reason" => "failed_work_on_branch", "detail" => newer)
        expect(store.snapshot["paused"]).to eq(paused)
      end

      it "does not move the revision when the same detail is given again" do
        store.transaction { |q| q.hold("aaaa1111", reason: "failed_work_on_branch", detail: detail) }
        before = store.snapshot["revision"]
        store.transaction { |q| q.refresh_detail("aaaa1111", detail.dup) }
        expect(store.snapshot["revision"]).to eq(before)
      end

      it "removes the detail key when given nil, and changes nothing for an item with none" do
        store.transaction { |q| q.hold("aaaa1111", reason: "gate", detail: {"step" => "b"}) }
        store.transaction { |q| q.refresh_detail("aaaa1111", nil) }
        expect(store.find("aaaa")).not_to have_key("detail")
        before = store.snapshot["revision"]
        store.transaction { |q| q.refresh_detail("aaaa1111", nil) }
        expect(store.snapshot["revision"]).to eq(before)
      end

      it "refreshes only a held item" do
        expect(store.transaction { |q| q.refresh_detail("aaaa1111", detail) }).to be_nil
        expect(store.transaction { |q| q.refresh_detail("zzzz", detail) }).to be_nil
        expect(store.find("aaaa")).not_to have_key("detail")
      end
    end

    it "holds only an active item and unholds only a held one, returning nil otherwise" do
      expect(store.transaction { |q| q.hold("aaaa1111", reason: "gate") }).to be_nil
      expect(store.transaction { |q| q.unhold("aaaa1111") }).to be_nil
      store.transaction { |q| q.claim_next(claimed_by: holder) }
      expect(store.transaction { |q| q.hold("aaaa1111", reason: "gate") }).to be_nil
      store.transaction { |q| q.adopt("aaaa1111", run_id: "r") }
      expect(store.transaction { |q| q.unhold("aaaa1111") }).to be_nil
      store.transaction { |q| q.hold("aaaa1111", reason: "gate") }
      expect(store.transaction { |q| q.hold("aaaa1111", reason: "parked") }).to be_nil
      expect(store.find("aaaa")["reason"]).to eq("gate")
      expect(store.find("bbbb")["state"]).to eq("queued")
      expect(store.transaction { |q| q.unhold("bbbb2222") }).to be_nil
    end
  end

  describe "a worktree item" do
    let(:holder) { {"pid" => 42, "started" => "Thu Nov 20 11:59:00 2026"} }
    let(:checkout) { {"branch" => "fix-aaaa1111", "workspace" => "w-fix", "path" => "/tmp/w-fix", "base" => "origin/main"} }

    def claim
      store.transaction { |q| q.claim_next(claimed_by: holder) }
    end

    it "leaves the worktree and base keys out unless asked" do
      add
      expect(store.find("aaaa").keys & %w[worktree base checkout interrupted_starts]).to eq([])
    end

    it "stores worktree and base when asked" do
      add(worktree: true, base: "origin/dev")
      expect(store.find("aaaa")).to include("worktree" => true, "base" => "origin/dev")
    end

    it "stores worktree alone without a base" do
      add(worktree: true)
      expect(store.find("aaaa")).to include("worktree" => true)
      expect(store.find("aaaa")).not_to have_key("base")
    end

    describe "#record_checkout" do
      before { add(worktree: true) }

      it "stores the checkout on the starting item that holds the claim" do
        item = claim
        expect(store.transaction { |q| q.record_checkout("aaaa1111", claim: item["claim"], checkout: checkout) }).to eq(:recorded)
        expect(store.find("aaaa")["checkout"]).to eq(checkout)
      end

      it "is lost for another claim" do
        claim
        expect(store.transaction { |q| q.record_checkout("aaaa1111", claim: "other", checkout: checkout) }).to eq(:lost)
        expect(store.find("aaaa")).not_to have_key("checkout")
      end

      it "is lost for a gone item" do
        item = claim
        store.transaction { |q| q.finish("aaaa1111", outcome: "interrupted") }
        expect(store.transaction { |q| q.record_checkout("aaaa1111", claim: item["claim"], checkout: checkout) }).to eq(:lost)
      end

      it "is lost for an active item" do
        item = claim
        store.transaction { |q| q.record_run("aaaa1111", claim: item["claim"], run_id: "r1") }
        expect(store.transaction { |q| q.record_checkout("aaaa1111", claim: item["claim"], checkout: checkout) }).to eq(:lost)
      end

      it "keeps the checkout through the run and into the history" do
        item = claim
        store.transaction do |q|
          q.record_checkout("aaaa1111", claim: item["claim"], checkout: checkout)
          q.record_run("aaaa1111", claim: item["claim"], run_id: "r1")
        end
        expect(store.find("aaaa")["checkout"]).to eq(checkout)
        store.transaction { |q| q.finish("aaaa1111", outcome: "succeeded") }
        expect(history.entries.first["checkout"]).to eq(checkout)
      end
    end

    describe "#requeue" do
      before do
        add(worktree: true)
        add
      end

      it "puts the item back first, queued, without its claim, keeping the checkout" do
        item = claim
        store.transaction { |q| q.record_checkout("aaaa1111", claim: item["claim"], checkout: checkout) }
        requeued = store.transaction { |q| q.requeue("aaaa1111") }
        expect(requeued).to include("state" => "queued", "started_at" => nil, "checkout" => checkout, "interrupted_starts" => 1)
        expect(requeued.keys & %w[claim claimed_at claimed_by]).to eq([])
        expect(order).to eq(%w[aaaa1111 bbbb2222])
      end

      it "lets claim_next take it again with a new claim" do
        first = claim
        store.transaction { |q| q.requeue("aaaa1111") }
        second = claim
        expect(second["id"]).to eq("aaaa1111")
        expect(second["claim"]).not_to eq(first["claim"])
      end

      it "stops requeueing once the start would be the last allowed" do
        results = Array.new(described_class::MAX_STARTS) do
          claim
          store.transaction { |q| q.requeue("aaaa1111") }
        end
        expect(results.map { |r| r&.fetch("interrupted_starts") }).to eq([1, 2, nil])
        expect(store.find("aaaa")).to include("state" => "starting", "interrupted_starts" => 2)
      end

      it "refuses an ordinary item and changes nothing" do
        store.remove(["aaaa1111"])
        claim
        expect(store.transaction { |q| q.requeue("bbbb2222") }).to be_nil
        expect(store.find("bbbb")["state"]).to eq("starting")
      end

      it "refuses an item that is not starting" do
        expect(store.transaction { |q| q.requeue("aaaa1111") }).to be_nil
      end
    end
  end

  describe "finish" do
    before do
      add
      store.transaction do |q|
        item = q.claim_next(claimed_by: {"pid" => 1})
        q.record_run(item["id"], claim: item["claim"], run_id: "run-1")
      end
    end

    it "moves the item to history inside the lock, without its claim fields or state" do
      entry = store.transaction { |q| q.finish("aaaa1111", outcome: "failed", reason: "failed_check") }
      expect(store.snapshot["items"]).to eq([])
      expect(history.entries).to eq([entry])
      expect(entry).to include("id" => "aaaa1111", "outcome" => "failed", "reason" => "failed_check",
        "finished_at" => "2026-11-20T12:00:00.000Z")
      expect(entry["result"]).to include("run_id" => "run-1", "error" => nil)
      expect(entry.keys & %w[state claim claimed_at claimed_by]).to eq([])
    end

    it "stores a commit on the entry, and leaves the key out without one" do
      entry = store.transaction { |q| q.finish("aaaa1111", outcome: "succeeded", commit: "a" * 40) }
      expect(entry["commit"]).to eq("a" * 40)
      expect(history.entries.last["commit"]).to eq("a" * 40)
    end

    it "has no commit key when none is given" do
      entry = store.transaction { |q| q.finish("aaaa1111", outcome: "succeeded") }
      expect(entry).not_to have_key("commit")
    end

    it "records an error in the result" do
      entry = store.transaction { |q| q.finish("aaaa1111", outcome: "launch_failed", reason: "start_failed", error: "boom") }
      expect(entry["result"]["error"]).to eq("boom")
    end

    it "returns nil for an item that is gone" do
      expect(store.transaction { |q| q.finish("zzzz", outcome: "skipped") }).to be_nil
    end

    it "prunes history older than its retention on a write and keeps a recent entry" do
      old = (now - (400 * 24 * 3600)).utc.iso8601(3)
      recent = (now - (2 * 24 * 3600)).utc.iso8601(3)
      FileUtils.mkdir_p(File.dirname(history_path))
      File.write(history_path, [{"id" => "old", "finished_at" => old}, {"id" => "recent", "finished_at" => recent}].map { |e| JSON.generate(e) + "\n" }.join)
      add({}, dedupe_key: "z")
      expect(history.entries.map { |e| e["id"] }).to eq(%w[recent])
    end

    it "appends nothing to the history when the block raises after finish" do
      expect {
        store.transaction do |q|
          q.finish("aaaa1111", outcome: "failed")
          raise "boom"
        end
      }.to raise_error("boom")
      expect(store.find("aaaa")["state"]).to eq("active")
      expect(File.exist?(history_path)).to be(false)
    end

    it "appends nothing to the history when the queue file can't be written" do
      allow(Workspace::AtomicFile).to receive(:write).and_raise(Errno::EACCES)
      expect { store.transaction { |q| q.finish("aaaa1111", outcome: "failed") } }.to raise_error(Workspace::Error)
      expect(File.exist?(history_path)).to be(false)
    end

    it "gives :lost and changes nothing when the claim does not match or the item is gone" do
      add
      claimed = store.transaction do |q|
        q.finish("aaaa1111", outcome: "succeeded")
        q.claim_next(claimed_by: {"pid" => 1})
      end
      expect(claimed["id"]).to eq("bbbb2222")
      expect(store.transaction { |q| q.finish("bbbb2222", outcome: "launch_failed", claim: "other") }).to eq(:lost)
      expect(store.transaction { |q| q.finish("zzzz", outcome: "launch_failed", claim: claimed["claim"]) }).to eq(:lost)
      expect(store.find("bbbb")["state"]).to eq("starting")
      expect(history.entries.map { |e| e["id"] }).to eq(%w[aaaa1111])
      entry = store.transaction { |q| q.finish("bbbb2222", outcome: "launch_failed", claim: claimed["claim"], error: "e") }
      expect(entry).to include("outcome" => "launch_failed")
      expect(history.entries.map { |e| e["id"] }).to eq(%w[aaaa1111 bbbb2222])
    end
  end

  describe "a file that can't be read" do
    before do
      FileUtils.mkdir_p(File.dirname(path))
    end

    ["not json", "[]", '{"items": "x"}', '{"items": [], "revision": "1"}', '{"items": [], "enabled": "yes"}'].each do |content|
      it "refuses #{content.inspect}, reads and writes alike, and leaves it as it was" do
        File.write(path, content)
        expect { store.snapshot }.to raise_error(Workspace::Error, /can't be read/)
        expect { add }.to raise_error(Workspace::Error, /nothing was changed/)
        expect(File.read(path)).to eq(content)
      end
    end

    it "treats a blank file as an empty queue" do
      File.write(path, "  \n")
      expect(store.snapshot["items"]).to eq([])
    end
  end

  describe "limits" do
    let(:later) { Time.utc(2026, 11, 20, 13, 0, 0) }

    def start_run(run_id)
      id = add[1]["id"]
      claim = nil
      store.transaction { |q| claim = q.claim_next(claimed_by: {"pid" => 1})["claim"] }
      store.transaction { |q| q.record_run(id, claim: claim, run_id: run_id) }
      id
    end

    def limits
      store.snapshot["limits"]
    end

    it "leaves a fresh snapshot with no limits key" do
      store.add(kind: "workflow", spec: {"workflow" => "rpiv"})
      expect(store.snapshot.keys).to contain_exactly("revision", "paused", "items")
    end

    it "keeps limits through an unrelated write and a second store over the same file" do
      store.transaction { |q| q.set_limits(max_runs: 2, max_tokens: nil) }
      add
      other = described_class.new(path: path, history: history, clock: clock)
      other.pause("failed")
      expect(described_class.new(path: path, history: history, clock: clock).snapshot["limits"])
        .to eq("max_runs" => 2, "max_tokens" => nil, "set_at" => "2026-11-20T12:00:00.000Z", "runs" => [])
    end

    it "counts a run once whether it is recorded or adopted" do
      store.transaction { |q| q.set_limits(max_runs: 5, max_tokens: nil) }
      id = start_run("wr_1")
      store.transaction { |q| q.count_run("wr_1", started_at: nil) }
      expect(limits["runs"]).to eq([{"run_id" => "wr_1"}])
      store.transaction { |q| q.finish(id, outcome: "succeeded") }

      second = add[1]["id"]
      store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
      store.transaction { |q| q.adopt(second, run_id: "wr_2") }
      expect(limits["runs"].map { |r| r["run_id"] }).to eq(%w[wr_1 wr_2])
    end

    it "counts nothing without limits" do
      start_run("wr_1")
      expect(store.snapshot).not_to have_key("limits")
    end

    it "does not count a run started before the limits were set" do
      id = add[1]["id"]
      claim = nil
      store.transaction { |q| claim = q.claim_next(claimed_by: {"pid" => 1})["claim"] }
      allow(clock).to receive(:now).and_return(later)
      store.transaction { |q| q.set_limits(max_runs: 2, max_tokens: nil) }
      store.transaction { |q| q.record_run(id, claim: claim, run_id: "wr_old") }
      expect(limits["runs"]).to eq([])
    end

    it "set_limits clears a limit pause with one resumed event and leaves another pause" do
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
      store.pause("queue_limit_reached", detail: {"reached" => true})
      store.transaction { |q| q.set_limits(max_runs: 3, max_tokens: 100) }
      expect(store.snapshot["paused"]).to be_nil
      expect(limits).to include("max_runs" => 3, "max_tokens" => 100, "runs" => [])

      store.pause("failed")
      store.transaction { |q| q.set_limits(max_runs: 4, max_tokens: nil) }
      expect(store.snapshot["paused"]).to include("reason" => "failed")
    end

    it "settles a run's figures and leaves the revision alone for the same figures" do
      store.transaction { |q| q.set_limits(max_runs: 5, max_tokens: nil) }
      start_run("wr_1")
      store.transaction { |q| q.settle_run("wr_1", tokens: 10, uncounted: 1) }
      revision = store.snapshot["revision"]
      store.transaction { |q| q.settle_run("wr_1", tokens: 10, uncounted: 1) }
      expect(store.snapshot["revision"]).to eq(revision)
      expect(limits["runs"]).to eq([{"run_id" => "wr_1", "tokens" => 10, "uncounted" => 1}])
    end

    it "drops limits and a limit pause when a queue that was not on is turned on, and keeps them on to on" do
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
      store.set_enabled(false)
      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
      store.pause("queue_limit_reached")
      expect(store.set_enabled(true)).to be(true)
      expect(store.snapshot).not_to have_key("limits")
      expect(store.snapshot["paused"]).to be_nil

      store.transaction { |q| q.set_limits(max_runs: 1, max_tokens: nil) }
      store.pause("queue_limit_reached")
      expect(store.set_enabled(true)).to be(false)
      expect(limits).not_to be_nil
      expect(store.snapshot["paused"]["reason"]).to eq("queue_limit_reached")
    end

    it "keeps the first reason and stores detail on a pause" do
      store.pause("queue_limit_reached", detail: {"a" => 1})
      store.pause("failed", detail: {"b" => 2})
      expect(store.snapshot["paused"]).to include("reason" => "queue_limit_reached", "detail" => {"a" => 1})
    end

    it "reads a queue_limit_reached pause with no limits without failing" do
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, JSON.generate("revision" => 1, "paused" => {"reason" => "queue_limit_reached", "at" => "x"}, "items" => []))
      expect(store.transaction { |q| [q.limits, q.pause("failed")] }).to eq([nil, false])
    end

    [
      "nope", {"max_runs" => 0, "set_at" => "2026-11-20T12:00:00.000Z", "runs" => []}, {"max_runs" => 1.5, "set_at" => "2026-11-20T12:00:00.000Z", "runs" => []},
      {"max_runs" => 1, "set_at" => 5, "runs" => []}, {"max_runs" => 1, "set_at" => "soon", "runs" => []}, {"max_runs" => 1, "set_at" => "2026-11-20T12:00:00.000Z", "runs" => "x"},
      {"max_runs" => 1, "set_at" => "2026-11-20T12:00:00.000Z", "runs" => [{"run_id" => 3}]}, {"max_tokens" => -1, "set_at" => "2026-11-20T12:00:00.000Z", "runs" => []},
      {"set_at" => "2026-11-20T12:00:00.000Z", "runs" => []}, {"max_runs" => 1, "set_at" => "2026-11-20T12:00:00.000Z", "runs" => [{"run_id" => "wr_1", "tokens" => "9"}]}
    ].each do |bad|
      it "raises and leaves the file alone for limits #{bad.inspect}" do
        content = JSON.generate("revision" => 1, "paused" => nil, "items" => [], "limits" => bad)
        FileUtils.mkdir_p(File.dirname(path))
        File.write(path, content)
        expect { store.set_enabled(true) }.to raise_error(Workspace::Error, /can't be read/)
        expect(File.read(path)).to eq(content)
      end
    end
  end

  describe "#peek" do
    def listing = (Dir.glob("**/*", File::FNM_DOTMATCH, base: dir) - ["."]).sort

    it "has the shape of snapshot and writes nothing" do
      add
      store.pause("why")
      before = listing

      expect(store.peek).to eq(store.snapshot)
      expect(store.peek["items"].size).to eq(1)
      expect(listing).to eq(before)
    end

    it "is an empty queue, and makes nothing, when there is no file" do
      expect(store.peek).to eq("revision" => 0, "paused" => nil, "items" => [])
      expect(listing).to eq([])
    end

    it "raises Workspace::Error for a file that isn't valid UTF-8" do
      FileUtils.mkdir_p(File.dirname(path))
      File.binwrite(path, "[\"\xFF\"]")

      expect { store.peek }.to raise_error(Workspace::Error, /can't be read/)
    end

    it "raises for corrupt JSON" do
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "{nope")

      expect { store.peek }.to raise_error(Workspace::Error, /can't be read/)
    end

    it "raises for the wrong JSON type" do
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "[]")

      expect { store.peek }.to raise_error(Workspace::Error, /not a work queue document/)
    end

    it "raises for a directory that can't be searched" do
      skip "root ignores directory modes" if Process.uid.zero?
      add
      queue_dir = File.dirname(path)
      File.chmod(0o000, queue_dir)
      begin
        expect { store.peek }.to raise_error(Workspace::Error, /Could not access/)
      ensure
        File.chmod(0o700, queue_dir)
      end
    end
  end

  describe "needs" do
    let(:other_ids) { %w[feed0001 feed0002 beef0003 dddd4444 eeee5555].each }
    let(:store) { described_class.new(path: path, history: history, clock: clock, id_generator: -> { other_ids.next }, max_items: max_items) }

    def finish_entry(id, outcome: "succeeded", **extra)
      history.append({"id" => id, "outcome" => outcome, "finished_at" => "2026-11-20T11:00:00.000Z"}.merge(extra))
    end

    def need(item, untill = "completed")
      {"item" => item, "until" => untill}
    end

    it "stores the full id of a pending item with its list and task from the source" do
      add({"workflow" => "a"}, source: {"list" => "export", "task" => "T1"})
      item = add({"workflow" => "b"}, needs: [need("feed")]).then { |_, i| i }
      expect(item["needs"]).to eq([{"item" => "feed0001", "until" => "completed", "list" => "export", "task" => "T1"}])
      expect(store.snapshot["items"].last["needs"]).to eq(item["needs"])
    end

    it "leaves the key out without needs, so the snapshot shape is unchanged" do
      add
      expect(store.snapshot["items"].first).not_to have_key("needs")
      add(needs: [])
      expect(store.snapshot["items"].last).not_to have_key("needs")
    end

    it "finds a finished item and keeps its list and task" do
      finish_entry("abcd9999", source: {"list" => "x", "task" => "T2"})
      _, item = add(needs: [need("abcd", "merged")])
      expect(item["needs"]).to eq([{"item" => "abcd9999", "until" => "merged", "list" => "x", "task" => "T2"}])
    end

    it "stores one item named twice once, merged winning" do
      add
      _, item = add(needs: [need("feed0001", "merged"), need("feed", "completed")])
      expect(item["needs"]).to eq([{"item" => "feed0001", "until" => "merged"}])
    end

    it "takes a pending item and history entries of one id as one match" do
      add
      finish_entry("feed0001")
      finish_entry("feed0001")
      _, item = add(needs: [need("feed")])
      expect(item["needs"].map { |n| n["item"] }).to eq(["feed0001"])
    end

    it "raises unknown_queue_item, naming finished items too" do
      error = begin
        add(needs: [need("zzzz")])
      rescue Workspace::Error => e
        e
      end
      expect(error.code).to eq("unknown_queue_item")
      expect(error.message).to include("finished")
      expect(order).to eq([])
    end

    it "raises ambiguous_queue_item across pending and finished ids" do
      add
      finish_entry("feed9999")
      error = begin
        add(needs: [need("feed")])
      rescue Workspace::Error => e
        e
      end
      expect(error.code).to eq("ambiguous_queue_item")
      expect(error.details[:matches]).to eq(%w[feed0001 feed9999])
    end

    it "prefers an exact id over longer ones" do
      add
      finish_entry("feed0001a")
      _, item = add(needs: [need("feed0001")])
      expect(item["needs"].first["item"]).to eq("feed0001")
    end

    it "refuses an until that is not completed or merged" do
      add
      expect { add(needs: [need("feed", "soon")]) }.to raise_error(ArgumentError)
    end

    it "still answers :unchanged for a repeated dedupe key and keeps the stored needs" do
      add
      _, first = add(dedupe_key: "k", needs: [need("feed")])
      result, same = add(dedupe_key: "k", needs: [])
      expect(result).to eq(:unchanged)
      expect(same["needs"]).to eq(first["needs"])
    end

    it "refuses a cycle and leaves the file as it was" do
      add
      store.transaction do |q|
        q.items.first["needs"] = [{"item" => "feed0002", "until" => "completed"}]
      end
      before = File.read(path)
      error = begin
        add(needs: [need("feed0001")])
      rescue Workspace::Error => e
        e
      end
      expect(error.code).to eq("queue_needs_cycle")
      expect(File.read(path)).to eq(before)
    end

    it "reads the history at most once per transaction and not for an add without needs" do
      reads = []
      counting = Class.new(Workspace::WorkQueueHistory) do
        define_method(:entries) do |**options|
          reads << options
          super(**options)
        end
      end
      counted = described_class.new(path: path, history: counting.new(path: history_path, clock: clock), clock: clock, id_generator: -> { other_ids.next })
      counted.add(kind: "workflow", spec: {})
      expect(reads).to eq([])
      counted.transaction do |q|
        2.times { q.add(kind: "workflow", spec: {}, needs: [need("feed0001")]) }
      end
      expect(reads).to eq([{prune: false}])
    end

    it "keeps needs through claim, requeue, which stamps them as met, and into the history" do
      needs = [{"item" => "feed0001", "until" => "completed"}]
      add
      _, item = add(needs: [need("feed")], worktree: true)
      store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}, where: ->(i) { i["id"] == item["id"] }) }
      expect(store.find(item["id"])).to include("state" => "starting", "needs" => needs)
      store.transaction { |q| q.requeue(item["id"]) }
      needs = [needs.first.merge("met_at" => "2026-11-20T12:00:00.000Z")]
      expect(store.find(item["id"])).to include("state" => "queued", "needs" => needs)
      store.transaction { |q| q.finish(item["id"], outcome: "cancelled") }
      expect(history.entries.last["needs"]).to eq(needs)
    end

    it "keeps an item ready when its start is interrupted after the history that met its need was cleared" do
      add
      _, item = add(needs: [need("feed")], worktree: true)
      store.transaction { |q| q.finish("feed0001", outcome: "succeeded") }
      store.transaction { |q| q.claim_next(claimed_by: {"pid" => 1}) }
      history.clear(all: true)
      store.transaction { |q| q.requeue(item["id"]) }
      items = store.snapshot["items"]
      expect(Workspace::WorkQueueNeeds.new(items: items, finished: -> { history.entries }).verdict(items.first)).to be_ready
    end

    describe "Transaction#finished" do
      it "gives history entries oldest first, then this transaction's" do
        finish_entry("old00001")
        add
        add
        seen = store.transaction do |q|
          q.finish("feed0001", outcome: "succeeded")
          q.finished.map { |e| e["id"] }
        end
        expect(seen).to eq(%w[old00001 feed0001])
      end

      it "lets a follower added after a finish in the same transaction find it" do
        add
        _, item = store.transaction do |q|
          q.finish("feed0001", outcome: "succeeded")
          q.add(kind: "workflow", spec: {}, needs: [need("feed0001")])
        end
        expect(item["needs"].first["item"]).to eq("feed0001")
      end
    end

    describe "Transaction#meet" do
      it "stamps met_at once and bumps the revision once" do
        add
        add(needs: [need("feed", "merged")])
        stored = store.snapshot["items"].last["needs"]
        revision = store.snapshot["revision"]
        stamped = store.transaction { |q| q.meet(q.items.last["needs"]) }
        expect(stamped.size).to eq(1)
        snap = store.snapshot
        expect(snap["items"].last["needs"].first["met_at"]).to eq("2026-11-20T12:00:00.000Z")
        expect(snap["revision"]).to eq(revision + 1)
        again = store.transaction { |q| q.meet(q.items.last["needs"]) }
        expect(again).to eq([])
        expect(store.snapshot["revision"]).to eq(revision + 1)
        expect(stored.first).not_to have_key("met_at")
      end
    end
  end
end
