require "spec_helper"

RSpec.describe Workspace::CockpitModel do
  def situation(key, klass: "need", state: "open", rev: 1, last_seen: "2026-12-06T10:00:00.000Z", workspace: "ws", refs: {}, id: nil)
    {"id" => id || "s_#{key}", "class" => klass, "key" => key, "workspace" => workspace, "refs" => refs,
     "reason" => "why", "count" => 1, "first_seen" => last_seen, "last_seen" => last_seen,
     "state" => state, "notified_at" => nil, "rev" => rev}
  end

  def document(situations, revision: 5, counts: nil)
    open = situations.select { |s| s["state"] == "open" }
    counts ||= Workspace::DigestDocument::CLASSES.to_h { |c| [c, open.count { |s| s["class"] == c }] }
    {"cursor" => "d1.#{revision}", "situations" => situations, "counts" => counts}
  end

  def line(type, sit, revision)
    {"type" => type, "situation" => sit, "cursor" => "d1.#{revision}"}
  end

  def ids(model)
    model.rows.map { |s| s["id"] }
  end

  describe "#apply_document" do
    it "lists only open situations and takes the cursor and counts" do
      open = situation("a")
      handled = situation("b", state: "handled")
      model = described_class.new(document([open, handled], revision: 7))

      expect(ids(model)).to eq(["s_a"])
      expect(model.cursor).to eq("d1.7")
      expect(model.counts["need"]).to eq(1)
      expect(model.counts.keys).to eq(Workspace::DigestDocument::CLASSES)
    end

    it "replaces everything on a second document and clears reload_needed" do
      model = described_class.new(document([situation("a")], revision: 9))
      model.apply_line(line("situation_updated", situation("a"), 2))
      expect(model).to be_reload_needed

      model.apply_document(document([situation("z")], revision: 1))

      expect(ids(model)).to eq(["s_z"])
      expect(model).not_to be_reload_needed
      expect(model.cursor).to eq("d1.1")
    end

    it "accepts symbol keys, refs included" do
      sym = {id: "s_p", class: "need", key: "gate:wr_1:plan", workspace: "ws", refs: {run: "wr_1"}, state: "open", rev: 1}
      model = described_class.new({cursor: "d1.3", situations: [sym]})

      expect(ids(model)).to eq(["s_p"])
      expect(model.actions_for(model.selected)).to eq(["a"])
      expect(model.actions_for(sym)).to eq(["a"])
    end

    it "counts from the held situations, not the document's counts" do
      model = described_class.new(document([situation("a")], counts: {"need" => 9}))

      expect(model.counts["need"]).to eq(1)
    end

    it "is empty with no document" do
      expect(described_class.new).to be_empty
      expect(described_class.new.groups).to eq([])
      expect(described_class.new.selected).to be_nil
    end
  end

  describe "#apply_line" do
    let(:model) { described_class.new(document([situation("a")], revision: 5)) }

    it "adds a situation on situation_opened and counts it" do
      model.apply_line(line("situation_opened", situation("b", klass: "stuck", rev: 6), 6))

      expect(ids(model)).to eq(%w[s_b s_a])
      expect(model.counts["stuck"]).to eq(1)
      expect(model.cursor).to eq("d1.6")
    end

    it "replaces a situation on situation_updated" do
      updated = situation("a", rev: 6).merge("reason" => "new")
      model.apply_line(line("situation_updated", updated, 6))

      expect(model.rows.first["reason"]).to eq("new")
      expect(model.counts["need"]).to eq(1)
    end

    it "moves a situation to its new class on update" do
      model.apply_line(line("situation_updated", situation("a", klass: "stuck", rev: 6), 6))

      expect(model.groups.map { |g| g[:class] }).to eq(["stuck"])
      expect(model.counts).to include("need" => 0, "stuck" => 1)
    end

    it "removes a situation on situation_resolved" do
      model.apply_line(line("situation_resolved", situation("a", state: "handled", rev: 6), 6))

      expect(model).to be_empty
      expect(model.counts["need"]).to eq(0)
    end

    it "ignores a resolve for a situation it does not hold" do
      model.apply_line(line("situation_resolved", situation("nope", state: "handled"), 6))

      expect(ids(model)).to eq(["s_a"])
      expect(model.counts["need"]).to eq(1)
    end

    it "does not list an updated situation that is no longer open" do
      model.apply_line(line("situation_updated", situation("a", state: "deferred", rev: 6), 6))

      expect(model).to be_empty
    end

    it "takes only the cursor from follow_started, so its counts and the catch-up lines are not counted twice" do
      fresh = situation("b", klass: "stuck", rev: 6)
      model.apply_line({"type" => "follow_started", "cursor" => "d1.6", "counts" => {"stuck" => 1, "need" => 1}})
      expect(model.counts).to include("stuck" => 0, "need" => 1)

      model.apply_line(line("situation_opened", fresh, 6))

      expect(model.counts).to include("stuck" => 1, "need" => 1)
      expect(model.cursor).to eq("d1.6")
    end

    it "does not subtract twice for a catch-up resolve of a situation it never held" do
      model.apply_line(line("situation_resolved", situation("gone", state: "handled", rev: 6), 6))

      expect(model.counts["need"]).to eq(1)
    end

    it "drops an out-of-order older revision of a situation" do
      model.apply_line(line("situation_updated", situation("a", rev: 8).merge("reason" => "newer"), 8))
      model.apply_line(line("situation_updated", situation("a", rev: 6).merge("reason" => "older"), 8))

      expect(model.rows.first["reason"]).to eq("newer")
    end

    it "counts a repeated opened line once" do
      opened = line("situation_opened", situation("b", klass: "fyi", rev: 6), 6)
      2.times { model.apply_line(opened) }

      expect(ids(model).count("s_b")).to eq(1)
      expect(model.counts["fyi"]).to eq(1)
    end

    it "ignores unknown line types" do
      model.apply_line({"type" => "something_else", "cursor" => "d1.6"})

      expect(ids(model)).to eq(["s_a"])
    end

    it "flags a reload when the cursor revision goes backwards" do
      model.apply_line(line("situation_opened", situation("b", rev: 1), 1))

      expect(model).to be_reload_needed
      expect(model.cursor).to eq("d1.5")
    end

    it "does not flag a reload for an equal or higher revision" do
      model.apply_line(line("situation_updated", situation("a", rev: 5), 5))
      model.apply_line(line("situation_updated", situation("a", rev: 6), 6))

      expect(model).not_to be_reload_needed
    end
  end

  describe "#groups" do
    it "orders classes as the digest does, newest first, leaving out empty classes" do
      model = described_class.new(document([
        situation("done:1", klass: "done"),
        situation("old", klass: "need", last_seen: "2026-12-06T09:00:00.000Z"),
        situation("new", klass: "need", last_seen: "2026-12-06T11:00:00.000Z"),
        situation("st", klass: "stuck"),
        situation("fy", klass: "fyi")
      ]))

      expect(model.groups.map { |g| g[:class] }).to eq(%w[stuck need fyi done])
      need = model.groups.find { |g| g[:class] == "need" }
      expect(need[:count]).to eq(2)
      expect(need[:situations].map { |s| s["key"] }).to eq(%w[new old])
    end
  end

  describe "selection" do
    let(:model) do
      described_class.new(document([
        situation("st", klass: "stuck"),
        situation("n1", last_seen: "2026-12-06T11:00:00.000Z"),
        situation("n2", last_seen: "2026-12-06T10:00:00.000Z")
      ]))
    end

    it "starts on the first row" do
      expect(model.selected["key"]).to eq("st")
    end

    it "moves along the flattened rows and stops at the ends" do
      expect(model.move(1)["key"]).to eq("n1")
      expect(model.move(1)["key"]).to eq("n2")
      expect(model.move(1)["key"]).to eq("n2")
      model.move(-1)
      model.move(-1)
      expect(model.move(-1)["key"]).to eq("st")
    end

    it "returns nil when moving over nothing" do
      expect(described_class.new.move(1)).to be_nil
    end

    it "keeps the selected situation when others arrive above it" do
      model.move(1)
      model.apply_line(line("situation_opened", situation("st2", klass: "stuck", rev: 6), 6))

      expect(model.selected["key"]).to eq("n1")
    end

    it "keeps the selection across a document reload" do
      model.move(2)
      model.apply_document(document([situation("n2"), situation("x", klass: "stuck")]))

      expect(model.selected["key"]).to eq("n2")
    end

    it "moves to the next row when the selected situation resolves" do
      model.move(1)
      model.apply_line(line("situation_resolved", situation("n1", state: "handled", rev: 6), 6))

      expect(model.selected["key"]).to eq("n2")
    end

    it "moves to the previous row when the last row resolves" do
      model.move(2)
      model.apply_line(line("situation_resolved", situation("n2", state: "handled", rev: 6), 6))

      expect(model.selected["key"]).to eq("n1")
    end

    it "selects nothing when the last situation resolves" do
      single = described_class.new(document([situation("a")]))
      single.apply_line(line("situation_resolved", situation("a", state: "handled", rev: 6), 6))

      expect(single.selected).to be_nil
      expect(single.selected_id).to be_nil
    end

    it "selects the first row of a document that fills an empty model" do
      empty = described_class.new
      empty.apply_document(document([situation("a")]))

      expect(empty.selected["key"]).to eq("a")
    end
  end

  describe "#actions_for" do
    let(:model) { described_class.new }

    def actions(key, refs, workspace: "ws", klass: "need")
      model.actions_for(situation(key, klass: klass, refs: refs, workspace: workspace))
    end

    it "offers focus and peek on a permission request" do
      expect(actions("perm:%1:3", {"pane" => "%1", "request_seq" => 3})).to eq(%w[f p])
    end

    it "offers focus and peek on a waiting pane" do
      expect(actions("waiting:%1", {"pane" => "%1"})).to eq(%w[f p])
    end

    it "offers approve on a gate" do
      expect(actions("gate:wr_1:plan", {"run" => "wr_1"})).to eq(%w[a])
    end

    it "offers no approve on a gate key without a step" do
      expect(actions("gate:wr_1", {"run" => "wr_1"})).to eq([])
    end

    it "offers resume on a stuck run" do
      expect(actions("run-stuck:wr_1:pane_gone", {"run" => "wr_1"}, klass: "stuck")).to eq(%w[r])
    end

    it "offers focus, peek and resume on a stuck run with a pane" do
      expect(actions("run-stuck:wr_1:agent_gone", {"run" => "wr_1", "pane" => "%2"}, klass: "stuck")).to eq(%w[f p r])
    end

    it "offers answer on an ask, with focus when it has a pane" do
      expect(actions("ask:ws:q1", {"ask" => "q1", "pane" => "%3"}, klass: "default")).to eq(%w[f p i])
      expect(actions("ask:ws:q1", {"ask" => "q1"}, klass: "default")).to eq(%w[i])
    end

    it "offers inbox done on an inbox group" do
      expect(actions("inbox-group:ws:todo:x", {"inbox" => %w[i1 i2]}, klass: "fyi")).to eq(%w[d])
    end

    it "offers inbox done on a group with no workspace" do
      expect(actions("inbox-group:global:note:x", {"inbox" => ["i1"]}, workspace: nil, klass: "fyi")).to eq(%w[d])
    end

    it "offers unpause, not resume, on a paused run" do
      expect(actions("run-paused:wr_1", {"run" => "wr_1"}, klass: "stuck")).to eq(%w[u])
      expect(actions("run-paused:wr_1", {"run" => "wr_1", "pane" => "%2"}, klass: "stuck")).to eq(%w[f p u])
    end

    it "offers no unpause on a stuck run" do
      expect(actions("run-stuck:wr_1:pane_gone", {"run" => "wr_1"}, klass: "stuck")).not_to include("u")
    end

    it "offers no resume on a stuck lock-wait" do
      expect(actions("lock-wait:repo:edit", {"run" => "wr_1"}, klass: "stuck")).to eq([])
    end

    it "offers nothing on progress and done situations" do
      expect(actions("progress:wr_1", {}, klass: "progress")).to eq([])
      expect(actions("done:wr_1", {"run" => "wr_1"}, klass: "done")).to eq([])
    end

    it "offers no focus or peek without a workspace or a pane" do
      expect(actions("waiting:%1", {"pane" => "%1"}, workspace: nil)).to eq([])
      expect(actions("waiting:%1", {"pane" => ""})).to eq([])
    end

    it "offers nothing for no situation or an empty inbox list" do
      expect(model.actions_for(nil)).to eq([])
      expect(actions("inbox-group:ws:todo:x", {"inbox" => []})).to eq([])
    end
  end
  describe "work rows" do
    def item(id, state: "queued", kind: "queue", workspace: "ws", queue: nil, position: 1, pane: nil, queued_ahead: position - 1)
      {"id" => id, "kind" => kind, "workspace" => workspace, "state" => state, "title" => id,
       "queue" => queue || {"workspace" => workspace}, "position" => position, "queued_ahead" => queued_ahead, "tmux" => {"pane" => pane}}
    end

    def work_ids(model)
      model.work_rows.map { |row| row["id"] }
    end

    it "lists running and queued items, running first, then by queue and position" do
      model = described_class.new(nil, work: [
        item("queue:b:2", position: 2, workspace: "b"),
        item("queue:a:3", position: 3, workspace: "a"),
        item("queue:a:1", position: 1, workspace: "a"),
        item("run:r1", state: "running", kind: "run", workspace: "z", queue: {}),
        item("queue:b:1", state: "running", position: 1, workspace: "b"),
        item("goal:x", state: "dormant", kind: "goal"),
        item("run:r2", state: "needs_you", kind: "run")
      ])

      expect(work_ids(model)).to eq(%w[queue:b:1 run:r1 queue:a:1 queue:a:3 queue:b:2])
      expect(model.work_rows.first["row_id"]).to eq("work:queue:b:1")
    end

    it "keeps a needs_you queue item unless a queue-held situation shows it" do
      shown = situation("queue-held:ws:i1", klass: "stuck")
      model = described_class.new(document([shown]), work: [
        item("queue:ws:i1", state: "needs_you"),
        item("queue:@proj:i2", state: "needs_you", workspace: nil, queue: {"project" => "proj"})
      ])

      expect(work_ids(model)).to eq(["queue:@proj:i2"])
    end

    it "offers s on a queue-held situation, with the owner and id from its key" do
      model = described_class.new
      held = situation("queue-held:ws:i:1", klass: "stuck")

      expect(model.actions_for(held)).to eq(["s"])
      expect(described_class.held_item(held)).to include("id" => "queue:ws:i:1", "queue" => {"workspace" => "ws"})
      expect(model.actions_for(situation("queue-held:", klass: "stuck"))).to eq([])
      expect(described_class.held_item(situation("queue-held:ws:paused", klass: "stuck"))).to be_nil
      expect(model.actions_for(situation("queue-held:ws:paused", klass: "stuck"))).not_to include("s")
    end

    it "moves the selection to the row now at the hidden work row's place when a queue-held situation hides it" do
      model = described_class.new(document([situation("n")]), work: [item("queue:ws:1", state: "needs_you"), item("queue:ws:2", position: 2), item("queue:ws:3", position: 3)])
      model.move(1)
      expect(model.selected_id).to eq("work:queue:ws:1")

      model.apply_line({"type" => "situation_opened", "cursor" => "d1.6", "situation" => situation("queue-held:ws:1", klass: "stuck")})

      expect(work_ids(model)).to eq(%w[queue:ws:2 queue:ws:3])
      expect(model.selected_id).to eq("s_n")
    end

    it "orders the selection stuck, need, work, then default, fyi, progress, done" do
      model = described_class.new(document([
        situation("d", klass: "done"), situation("df", klass: "default"), situation("n"), situation("s", klass: "stuck")
      ]), work: [item("queue:ws:1")])

      keys = model.selection_ids.map { |id| id.start_with?("work:") ? id : model.situation(id)["key"] }
      expect(keys).to eq(["s", "n", "work:queue:ws:1", "df", "d"])
    end

    it "moves the selection across situations and work rows" do
      model = described_class.new(document([situation("n"), situation("df", klass: "default")]), work: [item("queue:ws:1")])

      expect(model.move(1)).to be_nil
      expect(model.selected_id).to eq("work:queue:ws:1")
      expect(model.selected_work["id"]).to eq("queue:ws:1")
      expect(model.move(1)["key"]).to eq("df")
      expect(model.selected_work).to be_nil
      expect(model.move(1)["key"]).to eq("df")
    end

    it "keeps the selection on a work item that stays through replace_work" do
      model = described_class.new(nil, work: [item("queue:ws:1"), item("queue:ws:2", position: 2)])
      model.move(1)
      model.replace_work([item("queue:ws:0", state: "running"), item("queue:ws:1"), item("queue:ws:2", position: 2)])

      expect(model.selected_work["id"]).to eq("queue:ws:2")
    end

    it "moves the selection to the row now at its place when the item goes" do
      model = described_class.new(nil, work: [item("queue:ws:1"), item("queue:ws:2", position: 2), item("queue:ws:3", position: 3)])
      model.move(1)
      model.replace_work([item("queue:ws:1"), item("queue:ws:3", position: 3)])

      expect(model.selected_id).to eq("work:queue:ws:3")
      model.replace_work([item("queue:ws:1")])
      expect(model.selected_id).to eq("work:queue:ws:1")
      model.replace_work([])
      expect(model.selected_id).to be_nil
      expect(model).to be_empty
    end

    it "falls back to a situation when the selected item goes" do
      model = described_class.new(document([situation("n")]), work: [item("queue:ws:1")])
      model.move(1)
      model.replace_work([])

      expect(model.selected["key"]).to eq("n")
    end

    it "gives work rows no counts and leaves situation rows unchanged" do
      model = described_class.new(document([situation("n")]), work: [item("queue:ws:1")])

      expect(model.counts["need"]).to eq(1)
      expect(model.rows.map { |s| s["key"] }).to eq(["n"])
    end

    it "offers focus and peek on a work row with a pane and a workspace only" do
      model = described_class.new(nil, work: [item("run:r", state: "running", kind: "run", pane: "%3"), item("queue:ws:1")])

      expect(model.work_rows.map { |row| model.actions_for(row) }).to eq([%w[f p], %w[h]])
      expect(model.actions_for(nil)).to eq([])
    end

    describe "item keys" do
      def keys_of(**given)
        extra = given.delete(:extra) || {}
        row = item("queue:ws:7", **given).merge(extra)
        described_class.new(nil, work: [row]).work_rows.first.then { |r| described_class.new.actions_for(r) }
      end

      def run_item(code: "working", state: "running")
        item("run:r1", state: state, kind: "run", queue: {}).merge("run" => {"id" => "wr_1"}, "reason" => {"code" => code})
      end

      def keys_of_row(row)
        model = described_class.new(nil, work: [row])
        model.actions_for(model.work_rows.first)
      end

      it "offers hold on a queued item and move to top once a queued item sits ahead of it" do
        expect(keys_of(position: 1)).to eq(%w[h])
        expect(keys_of(position: 2)).to eq(%w[h t])
      end

      it "offers no move to top to a queued item behind only an active one" do
        active = item("queue:ws:1", state: "running", position: 1)
        queued = item("queue:ws:2", position: 2, queued_ahead: 0)
        model = described_class.new(nil, work: [active, queued])

        expect(model.actions_for(model.work_row("work:queue:ws:2"))).to eq(%w[h])
      end

      it "offers move to top on the second of two queued items only" do
        first = item("queue:ws:1", position: 1, queued_ahead: 0)
        second = item("queue:ws:2", position: 2, queued_ahead: 1)
        model = described_class.new(nil, work: [first, second])

        expect([first, second].map { |r| model.actions_for(model.work_row("work:#{r["id"]}")) }).to eq([%w[h], %w[h t]])
      end

      it "offers release on an item on hold, by reason code or flag" do
        expect(keys_of(position: 3, extra: {"reason" => {"code" => "on_hold"}})).to eq(%w[u t])
        expect(keys_of(position: 1, extra: {"on_hold" => {"at" => "x"}})).to eq(%w[u])
      end

      it "offers skip on a queue item held for a person, in a project queue too" do
        row = item("queue:@app:9", state: "needs_you", workspace: nil, queue: {"project" => "app"})

        expect(keys_of_row(row)).to eq(%w[s])
      end

      it "offers pause on a running run and unpause on a paused one" do
        expect(keys_of_row(run_item)).to eq(%w[P])
        expect(keys_of_row(run_item(code: "paused"))).to eq(%w[u])
      end

      it "offers nothing to a queue item with no queue owner or a running one with no run" do
        expect(keys_of(position: 2, queue: {})).to eq([])
        expect(keys_of_row(item("run:r", state: "running", kind: "run"))).to eq([])
      end

      it "finds a work row by its row id" do
        model = described_class.new(nil, work: [item("queue:ws:1")])

        expect(model.work_row("work:queue:ws:1")["id"]).to eq("queue:ws:1")
        expect(model.work_row("work:nope")).to be_nil
      end
    end
  end
end
