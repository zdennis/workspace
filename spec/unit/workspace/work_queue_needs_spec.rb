# frozen_string_literal: true

require "spec_helper"

RSpec.describe Workspace::WorkQueueNeeds do
  let(:sha) { "1234abcd" + "0" * 32 }
  let(:other_sha) { "99998888" + "0" * 32 }
  let(:reads) { [] }

  def item(id, needs: nil, state: "queued", title: nil, list: nil, task: nil, prompt: "Do #{id}")
    source = {"title" => title, "list" => list, "task" => task}.compact
    hash = {"id" => id, "kind" => "workflow", "spec" => {"workflow" => "rpiv", "prompt" => prompt}, "state" => state}
    hash["source"] = source unless source.empty?
    hash["needs"] = needs if needs
    hash
  end

  def entry(id, outcome: "succeeded", commit: nil, **options)
    hash = item(id, **options).except("state").merge("outcome" => outcome)
    hash["commit"] = commit if commit
    hash
  end

  def need(id, until_: "completed", **extra)
    {"item" => id, "until" => until_}.merge(extra.transform_keys(&:to_s))
  end

  def needs_of(items, finished = [])
    described_class.new(items: items, finished: -> {
      reads << :read
      finished
    })
  end

  def blocker(id, state, until_: "completed", title: "rpiv Do #{id}", **extra)
    {"item" => id, "title" => title, "until" => until_, "state" => state}.merge(extra.transform_keys(&:to_s))
  end

  describe ".timed?" do
    def snapshot(items, enabled: true, paused: nil)
      {"enabled" => enabled, "paused" => paused, "items" => items}
    end

    let(:waiting) { item("b", needs: [need("a")]) }

    it "is true for an on, unpaused queue with a queued item holding a need without met_at" do
      expect(described_class.timed?(snapshot([item("a"), waiting]))).to be(true)
    end

    it "is false when the queue is off, never set or paused" do
      expect(described_class.timed?(snapshot([waiting], enabled: false))).to be(false)
      expect(described_class.timed?(snapshot([waiting], enabled: nil))).to be(false)
      expect(described_class.timed?(snapshot([waiting], paused: {"reason" => "limit"}))).to be(false)
    end

    it "is false without needs, with every need met, or when the item with the need is not queued" do
      expect(described_class.timed?(snapshot([item("a")]))).to be(false)
      expect(described_class.timed?(snapshot([item("b", needs: [need("a", met_at: "2026-12-14T00:00:00Z")])]))).to be(false)
      expect(described_class.timed?(snapshot([item("b", needs: [need("a")], state: "active")]))).to be(false)
    end
  end

  describe "#verdict" do
    it "is ready without needs, and never reads the finished entries" do
      verdict = needs_of([item("a")]).verdict(item("a"))

      expect(verdict).to be_ready
      expect(verdict.to_h).to eq(state: "ready", blockers: [])
      expect(reads).to be_empty
    end

    it "is ready once met_at is set, whatever is pending or finished, and reads nothing" do
      b = item("b", needs: [need("a", until_: "merged", met_at: "2026-12-14T00:00:00Z")])

      expect(needs_of([item("a"), b], [entry("a", outcome: "failed")]).verdict(b)).to be_ready
      expect(reads).to be_empty
    end

    %w[queued starting active held].each do |state|
      it "waits with the state of a pending item that is #{state}, ahead of a finished one" do
        b = item("b", needs: [need("a")])
        verdict = needs_of([item("a", state: state), b], [entry("a")]).verdict(b)

        expect(verdict.to_h).to eq(state: "need_waiting", blockers: [blocker("a", state)])
        expect(reads).to be_empty
      end
    end

    it "is ready when a completed need succeeded, with or without a commit" do
      b = item("b", needs: [need("a")])

      expect(needs_of([b], [entry("a")]).verdict(b)).to be_ready
      expect(needs_of([b], [entry("a", commit: sha)]).verdict(b)).to be_ready
    end

    it "is ready when a merged need's commit is known to be on the default branch" do
      b = item("b", needs: [need("a", until_: "merged")])

      expect(needs_of([b], [entry("a", commit: sha)]).verdict(b, on_base: [other_sha, sha])).to be_ready
    end

    it "waits as not_merged, naming the commit, while it is not known to be there" do
      b = item("b", needs: [need("a", until_: "merged")])

      expect(needs_of([b], [entry("a", commit: sha)]).verdict(b, on_base: [other_sha]).to_h)
        .to eq(state: "need_waiting", blockers: [blocker("a", "not_merged", until_: "merged", commit: sha)])
    end

    it "fails as no_commit when a merged need succeeded with no commit recorded" do
      b = item("b", needs: [need("a", until_: "merged")])

      expect(needs_of([b], [entry("a")]).verdict(b).to_h)
        .to eq(state: "need_failed", blockers: [blocker("a", "no_commit", until_: "merged")])
    end

    %w[failed cancelled skipped interrupted launch_failed].each do |outcome|
      it "fails when the need ended as #{outcome}, for both kinds of need" do
        %w[completed merged].each do |until_|
          b = item("b", needs: [need("a", until_: until_)])

          expect(needs_of([b], [entry("a", outcome: outcome, commit: sha)]).verdict(b, on_base: [sha]).to_h)
            .to eq(state: "need_failed", blockers: [blocker("a", outcome, until_: until_)])
        end
      end
    end

    it "fails as removed when nothing matches" do
      b = item("b", needs: [need("a")])

      expect(needs_of([b], [entry("z")]).verdict(b).to_h)
        .to eq(state: "need_failed", blockers: [blocker("a", "removed", title: nil)])
    end

    it "is need_failed when one need failed and another waits, and names both in stored order" do
      c = item("c", needs: [need("b"), need("a")])
      verdict = needs_of([item("b"), c], [entry("a", outcome: "failed")]).verdict(c)

      expect(verdict.to_h).to eq(state: "need_failed", blockers: [blocker("b", "queued"), blocker("a", "failed")])
    end

    it "leaves a met need out of the blockers" do
      c = item("c", needs: [need("a"), need("b")])

      expect(needs_of([item("b"), c], [entry("a")]).verdict(c).blockers).to eq([blocker("b", "queued")])
    end

    it "does not pass a failed need on to the follower's follower" do
      b = item("b", needs: [need("a")])
      c = item("c", needs: [need("b")])

      expect(needs_of([b, c], [entry("a", outcome: "failed")]).verdict(c).to_h)
        .to eq(state: "need_waiting", blockers: [blocker("b", "queued")])
    end

    it "is ready for an item that was claimed, whose needs were met then" do
      b = item("b", state: "active", needs: [need("a")])

      expect(needs_of([b]).verdict(b)).to be_ready
      expect(reads).to be_empty
    end

    it "reads the finished entries once for many questions" do
      b = item("b", needs: [need("a"), need("z")])
      needs = needs_of([b], [entry("a")])
      3.times { needs.verdict(b) }

      expect(reads.size).to eq(1)
    end

    it "gives the task's title as the blocker's title" do
      b = item("b", needs: [need("a")])

      expect(needs_of([item("a", title: "Add the writer"), b]).verdict(b).blockers.first["title"]).to eq("Add the writer")
    end
  end

  describe "following a task to its retry" do
    let(:follower) { item("b", needs: [need("a1", list: "export", task: "T1")]) }

    it "waits for the retry that is pending, under its id" do
      items = [item("a2", list: "export", task: "T1"), follower]

      expect(needs_of(items, [entry("a1", outcome: "failed", list: "export", task: "T1")]).verdict(follower).to_h)
        .to eq(state: "need_waiting", blockers: [blocker("a2", "queued")])
    end

    it "goes by the newest finished entry of the task" do
      first = entry("a1", outcome: "failed", list: "export", task: "T1")
      second = entry("a2", list: "export", task: "T1")

      expect(needs_of([follower], [first, second]).verdict(follower)).to be_ready
      expect(needs_of([follower], [second, first]).verdict(follower).blockers).to eq([blocker("a1", "failed")])
    end

    it "does not take the same task id of another list" do
      items = [item("a2", list: "import", task: "T1"), follower]

      expect(needs_of(items).verdict(follower).blockers).to eq([blocker("a1", "removed", title: nil)])
    end

    it "does not follow an item that came from no list" do
      b = item("b", needs: [need("a1")])
      items = [item("a2", list: "export", task: "T1"), b]

      expect(needs_of(items, [entry("a1", outcome: "failed")]).verdict(b).blockers).to eq([blocker("a1", "failed")])
    end
  end

  describe "#find" do
    let(:task_need) { need("a", list: "l", task: "t") }

    it "gives the pending item, then the newest finished entry, of the need's task whatever its id" do
      entries = [entry("a", list: "l", task: "t"), entry("a2", list: "l", task: "t", outcome: "failed")]

      expect(needs_of([item("a3", list: "l", task: "t")], entries).find(task_need)["id"]).to eq("a3")
      expect(needs_of([item("b")], entries).find(task_need)["id"]).to eq("a2")
    end

    it "gives nil when nothing matches, as for a need by id when only another id is there" do
      expect(needs_of([item("b")], [entry("c")]).find(need("a"))).to be_nil
    end
  end

  describe "#resolve" do
    it "is empty for an item without needs, and reads nothing" do
      expect(needs_of([item("a")]).resolve(item("a"))).to eq([])
      expect(reads).to be_empty
    end

    it "gives met and unmet needs in stored order with what was found" do
      done = entry("a", commit: sha)
      b = item("b")
      c = item("c", needs: [need("a", until_: "merged"), need("b"), need("gone")])
      met, waits, gone = needs_of([b, c], [done]).resolve(c, on_base: [sha])

      expect(met.to_h).to eq(need: c["needs"][0], id: "a", found: done, state: "succeeded", verdict: "ready", commit: sha)
      expect([met.met?, met.until]).to eq([true, "merged"])
      expect(waits.to_h).to eq(need: c["needs"][1], id: "b", found: b, state: "queued", verdict: "need_waiting", commit: nil)
      expect(gone.to_h).to eq(need: c["needs"][2], id: "gone", found: nil, state: "removed", verdict: "need_failed", commit: nil)
    end

    it "finds the entry that met a need with met_at, not a later one that failed" do
      b = item("b", needs: [need("a1", until_: "merged", list: "export", task: "T1", met_at: "2026-12-14T00:00:00Z")])
      good = entry("a2", commit: sha, list: "export", task: "T1")
      later = entry("a3", outcome: "failed", list: "export", task: "T1")

      found = needs_of([b], [good, later]).resolve(b).first
      expect([found.id, found.found, found.state, found.met?]).to eq(["a2", good, "succeeded", true])
    end

    it "reads the needs of a claimed item as met when nothing is found any more" do
      b = item("b", state: "active", needs: [need("a")])

      found = needs_of([b]).resolve(b).first
      expect([found.id, found.found, found.state, found.met?]).to eq(["a", nil, "succeeded", true])
    end
  end

  describe "#pick" do
    let(:undecided) { item("b", needs: [need("a", until_: "merged")]) }
    let(:finished) { [entry("a", commit: sha), entry("x", outcome: "failed"), entry("y", commit: other_sha)] }

    def pick(items, final: false, on_base: [])
      needs_of(items, finished).pick(items, final: final, on_base: on_base)
    end

    it "takes the first item when none has needs, in either round, and reads nothing" do
      items = [item("p"), item("q")]

      [false, true].each do |final|
        expect(pick(items, final: final).to_h).to eq(item: items.first, commits: [], waiting: nil, verdict: nil)
      end
      expect(reads).to be_empty
    end

    it "passes over items that wait or failed for the first ready one" do
      failed = item("f", needs: [need("x")])
      waits = item("w", needs: [need("r")])
      ready = item("r")

      expect(pick([failed, waits, ready, item("s")]).to_h).to eq(item: ready, commits: [], waiting: nil, verdict: nil)
    end

    it "takes an item whose need is met before a later one with none" do
      met = item("m", needs: [need("a")])

      expect(pick([met, item("r")]).item).to equal(met)
    end

    it "asks for the commits first when an undecided item is before a ready one" do
      expect(pick([undecided, item("r")]).to_h).to eq(item: nil, commits: [sha], waiting: nil, verdict: nil)
    end

    it "then starts the undecided item when its commit is there, and the ready one when it is not" do
      ready = item("r")

      expect(pick([undecided, ready], final: true, on_base: [sha]).item).to equal(undecided)
      expect(pick([undecided, ready], final: true)).to have_attributes(item: ready, commits: [])
    end

    it "asks for nothing when the ready item is before the undecided one" do
      ready = item("r")

      expect(pick([ready, undecided])).to have_attributes(item: ready, commits: [])
    end

    it "asks for each commit once, from every undecided item before the ready one and none after it" do
      both = item("c", needs: [need("a", until_: "merged"), need("y", until_: "merged")])

      expect(pick([undecided, both, item("r")]).commits).to eq([sha, other_sha])
      expect(pick([undecided, item("r"), both]).commits).to eq([sha])
    end

    it "asks for nothing for an item that also waits for something else or has a failed need" do
      ready = item("r")
      also_waits = item("c", needs: [need("a", until_: "merged"), need("r")])
      also_failed = item("d", needs: [need("a", until_: "merged"), need("x")])

      expect(pick([also_waits, also_failed, ready])).to have_attributes(item: ready, commits: [])
    end

    it "gives the first waiting item with its verdict when nothing is ready" do
      failed = item("f", needs: [need("x")])
      picked = pick([failed, undecided], final: true)

      expect(picked).to have_attributes(item: nil, commits: [], waiting: failed)
      expect(picked.verdict.to_h).to eq(state: "need_failed", blockers: [blocker("x", "failed")])
    end

    it "names the commit an item still waits for after the final round" do
      expect(pick([undecided], final: true).verdict.blockers)
        .to eq([blocker("a", "not_merged", until_: "merged", commit: sha)])
    end

    it "gives nothing for no candidates" do
      expect(pick([]).to_h).to eq(item: nil, commits: [], waiting: nil, verdict: nil)
    end

    it "judges a need over the whole queue, not only the candidates" do
      elsewhere = item("e")
      b = item("b", needs: [need("e")])

      expect(needs_of([elsewhere, b]).pick([b], final: true).verdict.blockers).to eq([blocker("e", "queued")])
    end
  end

  describe "#proven" do
    it "gives the stored merged needs whose commits are on the default branch" do
      b = item("b", needs: [need("a", until_: "merged"), need("y", until_: "merged"), need("a")])
      proven = needs_of([b], [entry("a", commit: sha), entry("y", commit: other_sha)]).proven([b], [sha])

      expect(proven.size).to eq(1)
      expect(proven.first).to equal(b["needs"].first)
    end

    it "leaves out a need that has met_at, one that did not succeed and one of a claimed item" do
      met = item("b", needs: [need("a", until_: "merged", met_at: "2026-12-14T00:00:00Z")])
      failed = item("c", needs: [need("x", until_: "merged")])
      claimed = item("d", state: "active", needs: [need("a", until_: "merged")])
      items = [met, failed, claimed]

      expect(needs_of(items, [entry("a", commit: sha), entry("x", outcome: "failed", commit: sha)]).proven(items, [sha])).to eq([])
    end

    it "reads nothing when no commit is there" do
      b = item("b", needs: [need("a", until_: "merged")])

      expect(needs_of([b]).proven([b], [])).to eq([])
      expect(reads).to be_empty
    end
  end

  describe ".check_cycle!" do
    def cycle_of(items, item)
      described_class.check_cycle!(items, item)
      nil
    rescue Workspace::Error => e
      e
    end

    it "takes a chain and a diamond" do
      items = [item("a"), item("b", needs: [need("a")]), item("c", needs: [need("a")])]

      expect(cycle_of(items, item("d", needs: [need("b"), need("c")]))).to be_nil
    end

    it "refuses an item that needs itself, by id or by its task" do
      by_task = item("a2", list: "export", task: "T1", needs: [need("a1", list: "export", task: "T1")])

      expect(cycle_of([], item("a", needs: [need("a")])).details).to eq(items: %w[a a])
      expect(cycle_of([], by_task).details).to eq(items: %w[a2 a2])
    end

    it "refuses the cycle of two an edited list makes, and names it" do
      second = item("b", title: "Use the writer", list: "export", task: "T2", needs: [need("a1", list: "export", task: "T1")])
      retried = item("a2", title: "Add the writer", list: "export", task: "T1", needs: [need("b", list: "export", task: "T2")])
      error = cycle_of([second], retried)

      expect(error.code).to eq("queue_needs_cycle")
      expect(error.details).to eq(items: %w[a2 b a2])
      expect(error.message).to include("a2 (Add the writer) -> b (Use the writer) -> a2 (Add the writer)")
    end

    it "refuses a cycle of three, also when the item is among the items already" do
      items = [item("a", needs: [need("c")]), item("b", needs: [need("a")]), item("c", needs: [need("b")])]

      expect(cycle_of(items.first(2), items.last).details).to eq(items: %w[c b a c])
      expect(cycle_of(items, items.last).details).to eq(items: %w[c b a c])
    end

    it "ends on a cycle the item is no part of, and leaves it alone" do
      items = [item("a", needs: [need("b")]), item("b", needs: [need("a")])]

      expect(cycle_of(items, item("c", needs: [need("a")]))).to be_nil
    end

    it "does not count a claimed item's needs or a need with met_at" do
      claimed = item("a", state: "active", needs: [need("b")])
      met = item("c", needs: [need("d", met_at: "2026-12-14T00:00:00Z")])

      expect(cycle_of([claimed], item("b", needs: [need("a")]))).to be_nil
      expect(cycle_of([met], item("d", needs: [need("c")]))).to be_nil
    end
  end

  describe ".text" do
    def text(state, **options)
      described_class.text(blocker("a1b2c3d4", state, title: "Add the writer", **options))
    end

    it "says what a waiting need waits for" do
      expect(text("active")).to eq("needs a1b2c3d4 (Add the writer) to succeed; it is active")
      expect(text("queued", until_: "merged")).to eq("needs a1b2c3d4 (Add the writer) on the default branch; it is queued")
      expect(text("not_merged", until_: "merged", commit: sha))
        .to eq("needs a1b2c3d4 (Add the writer) on the default branch; commit 1234abcd is not there yet")
    end

    it "says how a failed need ended and what helps" do
      expect(text("launch_failed")).to start_with("needs a1b2c3d4 (Add the writer) to succeed, but it ended as launch failed; ")
        .and include("--retry-failed", "remove this item and add it again without the need")
      expect(text("removed", title: nil)).to include("no longer in the queue or its history", "remove this item")
    end

    it "does not offer a retry for a need that succeeded with no commit" do
      expect(text("no_commit", until_: "merged")).to include("no commit was recorded", "remove this item and add it again")
      expect(text("no_commit", until_: "merged")).not_to include("--retry-failed")
    end

    it "names only the id when there is no title" do
      expect(described_class.text(blocker("a1b2c3d4", "removed", title: nil))).to start_with("needs a1b2c3d4 to succeed, ")
    end

    it "escapes a hostile title and cuts a long one" do
      hostile = described_class.text(blocker("a", "queued", title: "x\e[2J\n\u202Eok"))

      expect(hostile).to include("x\\e[2J\\n\\u202Eok")
      expect(hostile).not_to match(/[\e\n\u202E]/)
      expect(described_class.text(blocker("a", "queued", title: "y" * 500))).to include("(#{"y" * 57}...)")
    end
  end

  describe "an item on hold" do
    it "makes a follower wait, with the needed item's state on_hold and the words 'it is on hold'" do
      held = item("a").merge("on_hold" => {"at" => "2026-12-14T00:00:00Z"})
      verdict = needs_of([held, item("b", needs: [need("a")])]).verdict(item("b", needs: [need("a")]))
      expect(verdict.state).to eq("need_waiting")
      expect(verdict.blockers.first).to include("item" => "a", "state" => "on_hold")
      expect(described_class.text(verdict.blockers.first)).to end_with("it is on hold")
    end

    it "still has its own needs judged" do
      held = item("b", needs: [need("a")]).merge("on_hold" => {"at" => "2026-12-14T00:00:00Z"})
      verdict = needs_of([item("a"), held]).verdict(held)
      expect(verdict.state).to eq("need_waiting")
      expect(verdict.blockers.first).to include("item" => "a", "state" => "queued")
    end

    it "does not make the queue timed" do
      held = item("b", needs: [need("a")]).merge("on_hold" => {"at" => "2026-12-14T00:00:00Z"})
      expect(described_class.timed?({"enabled" => true, "paused" => nil, "items" => [held]})).to be(false)
    end
  end
end
