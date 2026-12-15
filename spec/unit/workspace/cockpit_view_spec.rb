require "spec_helper"

RSpec.describe Workspace::CockpitView do
  let(:now) { Time.utc(2026, 12, 6, 12, 0, 0) }

  def situation(key, klass: "need", workspace: "ws", reason: "why", refs: {}, last_seen: "2026-12-06T11:30:00Z")
    {"id" => "s_#{key}", "class" => klass, "key" => key, "workspace" => workspace, "refs" => refs,
     "reason" => reason, "count" => 1, "first_seen" => last_seen, "last_seen" => last_seen,
     "state" => "open", "notified_at" => nil, "rev" => 1}
  end

  def model_for(situations)
    Workspace::CockpitModel.new({"cursor" => "d1.1", "situations" => situations})
  end

  def render(model, width: 100, height: 40, **opts)
    described_class.new.render(model, width: width, height: height, now: now, **opts)
  end

  # A row of the frame: marker, workspace (18), reason, age (4), over 100 columns.
  def row(marker, workspace, reason, age, width: 100)
    reason_width = width - 26
    "#{marker}#{workspace.ljust(18)} #{reason.ljust(reason_width)} #{age.rjust(4)}"
  end

  let(:stuck) { situation("run-stuck:wr_1:x", klass: "stuck", workspace: "alpha", reason: "step plan failed twice", refs: {"run" => "wr_1", "pane" => "%3"}, last_seen: "2026-12-06T10:00:00Z") }
  let(:gate) { situation("gate:wr_2:plan:1", workspace: "beta", reason: "gate plan waits", refs: {"run" => "wr_2"}) }
  let(:review) { situation("review:x", klass: "default", workspace: "gamma", reason: "review ready", last_seen: "2026-12-04T12:00:00Z") }

  it "ages an ask row from first_seen and other rows from last_seen" do
    ask = situation("ask:ws:a1", klass: "default", workspace: "ask-ws", reason: "Use X?", last_seen: "2026-12-06T11:59:00Z").merge("first_seen" => "2026-12-06T11:00:00Z")
    frame = render(model_for([ask, gate]))
    expect(frame).to include(row("> ", "ask-ws", "Use X?", "1h")).or include(row("  ", "ask-ws", "Use X?", "1h"))
    expect(frame).to include(row("  ", "beta", "gate plan waits", "30m")).or include(row("> ", "beta", "gate plan waits", "30m"))
  end

  it "draws the full frame at 100x40" do
    frame = render(model_for([stuck, gate, review]), status: "following")

    expected = [
      "Cockpit  1 stuck · 1 need you · 1 to review",
      "STUCK (1)",
      row("> ", "alpha", "step plan failed twice", "2h"),
      "NEED YOU (1)",
      row("  ", "beta", "gate plan waits", "30m"),
      "TO REVIEW (1)",
      row("  ", "gamma", "review ready", "2d")
    ]
    expected += [""] * 27
    expected += [
      "── run-stuck:wr_1:x ".ljust(100, "─"),
      "Reason: step plan failed twice",
      "Refs: run=wr_1 pane=%3",
      "Actions: f focus  p peek  r resume",
      "following",
      "q quit j/k move f focus p peek P pause r resume u unpause a approve d done i ask h hold s skip t top"
    ]
    actual = frame.split("\n", -1)
    expect(actual.size).to eq(40)
    expected.each_with_index { |line, i| expect(actual[i]).to eq(line), "line #{i}" }
  end

  it "says all clear with nothing open" do
    lines = render(model_for([]), height: 12).split("\n", -1)

    expect(lines.size).to eq(12)
    expect(lines.first).to eq("Cockpit  all clear")
    expect(lines[1]).to eq("  Nothing is waiting on you: all clear.")
  end

  context "while reading" do
    it "says it is reading, not all clear, with no saved state" do
      frame = render(model_for([]), height: 12, reading: true, status: "Could not read work: boom")
      lines = frame.split("\n", -1)

      expect(lines.first).to eq("Cockpit  reading the digest…")
      expect(lines[1]).to eq("  Nothing to show yet: reading the digest…")
      expect(frame).not_to include("all clear")
    end

    it "marks saved counts with their age and that they are updating" do
      lines = render(model_for([stuck, gate]), reading: true, saved_at: "2026-12-06T11:58:00Z").split("\n", -1)

      expect(lines.first).to eq("Cockpit  1 stuck · 1 need you · saved 2m ago, updating…")
      expect(lines[1]).to eq("STUCK (1)")
    end

    it "says just now for a save under a minute old, and keeps all clear marked as saved" do
      lines = render(model_for([]), height: 12, reading: true, saved_at: "2026-12-06T11:59:30Z").split("\n", -1)

      expect(lines.first).to eq("Cockpit  all clear · saved just now, updating…")
      expect(lines[1]).to eq("  Nothing is waiting on you: all clear.")
    end

    it "leaves the age out when the saved time does not parse" do
      expect(render(model_for([]), reading: true, saved_at: "garbled").lines.first.chomp).to eq("Cockpit  all clear · saved, updating…")
    end

    it "says the digest could not be read, not all clear, when the first fold failed with no saved state" do
      lines = render(model_for([]), height: 12, reading: true, failed: true).split("\n", -1)

      expect(lines.first).to eq("Cockpit  could not read the digest")
      expect(lines[1]).to eq("  Nothing to show: could not read the digest.")
    end

    it "drops updating from the saved header when the first fold failed" do
      lines = render(model_for([stuck]), reading: true, failed: true, saved_at: "2026-12-06T11:58:00Z").split("\n", -1)

      expect(lines.first).to eq("Cockpit  1 stuck · saved 2m ago")
    end

    it "draws the plain header once not reading, whatever saved_at says" do
      expect(render(model_for([stuck]), saved_at: "2026-12-06T11:58:00Z").lines.first.chomp).to eq("Cockpit  1 stuck")
    end
  end

  it "draws no escape bytes with color off and inverse and bold with color on" do
    model = model_for([stuck, gate])

    expect(render(model, color: false)).not_to include("\e")
    colored = render(model, color: true)
    expect(colored).to include("\e[7m> alpha")
    expect(colored).to include("\e[1mSTUCK (1)\e[0m")
  end

  it "draws an escape sequence inside a reason escaped" do
    evil = situation("k", reason: "\e[2Jwipe\r\nnow", workspace: "w\e]0;x\a")
    frame = render(model_for([evil]))

    expect(frame).not_to include("\e")
    expect(frame).to include("\\e[2Jwipe\\r\\nnow")
    expect(frame).to include("w\\e]0;x\\u0007")
  end

  it "keeps every line within the width" do
    long = situation("k", reason: "x" * 200, workspace: "w" * 60)
    lines = render(model_for([long]), width: 70, height: 20, status: "s" * 300).split("\n", -1)

    expect(lines.size).to eq(20)
    expect(lines.map(&:length).max).to be <= 70
  end

  it "folds the lower groups at 40 situations in height 20 and keeps stuck and need" do
    list = 3.times.map { |i| situation("s#{i}", klass: "stuck", workspace: "stuck#{i}") }
    list += 3.times.map { |i| situation("n#{i}", klass: "need", workspace: "need#{i}") }
    list += 34.times.map { |i| situation("f#{i}", klass: "fyi", workspace: "fyi#{i}") }
    lines = render(model_for(list), height: 20).split("\n", -1)

    expect(lines.size).to eq(20)
    body = lines.join("\n")
    expect(body).to include("STUCK (3)", "NEED YOU (3)")
    3.times { |i| expect(body).to include("stuck#{i}", "need#{i}") }
    expect(body).to match(/… \d+ more/)
    expect(lines.first).to eq("Cockpit  3 stuck · 3 need you · 34 fyi")
  end

  it "counts the hidden rows in the fold line" do
    list = 3.times.map { |i| situation("s#{i}", klass: "stuck", workspace: "stuck#{i}") }
    list += 10.times.map { |i| situation("f#{i}", klass: "fyi", workspace: "fyi#{i}") }
    lines = render(model_for(list), height: 14).split("\n", -1)

    expect(lines).to include("… 9 more")
    expect(lines).to include("FYI (10)")
  end

  it "keeps a selected row in a lower group visible, with its heading" do
    list = 3.times.map { |i| situation("s#{i}", klass: "stuck", workspace: "stuck#{i}") }
    list += 3.times.map { |i| situation("n#{i}", klass: "need", workspace: "need#{i}") }
    list += 34.times.map { |i| situation("f#{i}", klass: "fyi", workspace: "fyi#{i}") }
    model = model_for(list)
    30.times { model.move(1) }
    deep = model.selected["workspace"]

    lines = render(model, height: 20, color: true).split("\n", -1)

    expect(lines.size).to eq(20)
    expect(lines.grep(/\e\[7m> #{deep}/).size).to eq(1)
    expect(lines.join("\n")).to include("FYI (34)")
    expect(lines.join("\n")).to match(/… \d+ more/)
  end

  it "lets the selected row win over pinned rows after it when the room is short" do
    list = 8.times.map { |i| situation("s#{i}", klass: "stuck", workspace: "stuck#{i}") }
    list += 8.times.map { |i| situation("n#{i}", klass: "need", workspace: "need#{i}") }
    model = model_for(list)
    10.times { model.move(1) }
    deep = model.selected["workspace"]

    lines = render(model, height: 14, color: true).split("\n", -1)

    expect(lines.grep(/\e\[7m> #{deep}/).size).to eq(1)
    expect(lines.join("\n")).to include("NEED YOU (8)")
  end

  describe "size sweep" do
    overlays = [
      nil,
      {type: :confirm, text: "Approve gate plan on wr_2? y/N"},
      {type: :prompt, text: "Answer:", input: "yes"},
      {type: :peek, title: "pane %3", text: "one\ntwo\n\e[31mthree"}
    ]

    [7, 12, 20, 40].each do |h|
      [60, 80, 200].each do |w|
        overlays.each do |overlay|
          [false, true].each do |color|
            it "draws #{h} lines within #{w} columns (overlay #{overlay&.fetch(:type).inspect}, color #{color})" do
              list = [stuck, gate, review] + 12.times.map { |i| situation("f#{i}", klass: "fyi", workspace: "fyi#{i}", reason: "r" * 150) }
              frame = render(model_for(list), width: w, height: h, color: color, overlay: overlay, status: "s" * 300)
              lines = frame.split("\n", -1)

              expect(lines.size).to eq(h)
              expect(lines.map { |l| l.gsub(/\e\[[0-9;]*m/, "").length }.max).to be <= w
            end
          end
        end
      end
    end
  end

  it "draws one line when the terminal is too narrow" do
    lines = render(model_for([stuck]), width: 59, height: 5).split("\n", -1)

    expect(lines.size).to eq(5)
    expect(lines.first).to eq("Terminal too narrow: the cockpit needs 60 columns.")
    expect(lines.drop(1)).to all(eq(""))
  end

  it "leaves the detail block out with detail: false and keeps the height" do
    lines = render(model_for([stuck, gate]), height: 12, detail: false).split("\n", -1)

    expect(lines.size).to eq(12)
    expect(lines.join("\n")).not_to include("Reason:")
    expect(lines).to include(row("  ", "beta", "gate plan waits", "30m"))
  end

  it "reads the age from the injected clock when no now: is given" do
    clock = double(now: now + 7200)
    frame = described_class.new(clock: clock).render(model_for([gate]), width: 100, height: 20)

    expect(frame).to include(" 2h")
  end

  describe "work rows" do
    def work_item(id, state: "running", title: "a task", workspace: "ws", queue: nil, position: nil, since: "2026-12-06T11:00:00Z", run: nil, text: "going", tmux: {})
      {"id" => id, "kind" => "queue", "state" => state, "title" => title, "workspace" => workspace, "project" => "proj",
       "queue" => queue, "position" => position, "run" => run, "tmux" => tmux,
       "reason" => {"code" => "x", "text" => text, "since" => since}}
    end

    def work_model(situations, items)
      Workspace::CockpitModel.new({"cursor" => "d1.1", "situations" => situations}, work: items)
    end

    it "draws a Work heading with owner, state, title, queue tag and age after stuck and need" do
      items = [work_item("run:a", title: "build it"), work_item("queue:ws:1", state: "queued", title: "later", queue: {"workspace" => "ws"}, position: 2),
        work_item("queue:@proj:2", state: "queued", title: "proj job", workspace: nil, queue: {"project" => "proj"}, position: 1)]
      lines = render(work_model([stuck, gate], items)).split("\n", -1)

      expect(lines.index("WORK (3)")).to be > lines.index("NEED YOU (1)")
      expect(lines.grep(/running: build it\s+1h/).size).to eq(1)
      expect(lines.grep(/\A  ws +queued: later\s+ws#2\s+1h\z/).size).to eq(1)
      expect(lines.grep(/\A  @proj +queued: proj job\s+@proj#1\s+1h\z/).size).to eq(1)
    end

    it "keeps the position when a long queue name is cut" do
      items = [work_item("queue:long:1", state: "queued", title: "job", workspace: "a-very-long-workspace-name", queue: {"workspace" => "a-very-long-workspace-name"}, position: 12)]
      lines = render(work_model([], items)).split("\n", -1)

      expect(lines.grep(/queued: job\s+a-very…#12\s+1h\z/).size).to eq(1)
    end

    it "labels u as release on a queue item and says when the work read is partial" do
      items = [work_item("queue:ws:1", state: "queued", queue: {"workspace" => "ws"}, position: 1).merge("on_hold" => true)]
      frame = render(work_model([], items), partial: true)

      expect(frame.lines.first).to include("work partial")
      expect(frame).to include("u release")
      expect(render(work_model([], items)).lines.first).not_to include("work partial")
    end

    it "keeps the work partial mark at 60 columns when every class is counted" do
      situations = Workspace::DigestDocument::CLASSES.map { |name| situation("k-#{name}", klass: name) }
      frame = render(work_model(situations, []), width: 60, partial: true)

      expect(frame.lines.first).to start_with("Cockpit · work partial")
    end

    it "draws work rows, not all clear, when only work rows exist, and selects the first" do
      frame = render(work_model([], [work_item("run:a", title: "build it")]), color: true)

      expect(frame).not_to include("all clear.")
      expect(frame).to include("\e[7m> ws")
    end

    it "shows the reason, run and keys of a selected work row" do
      model = work_model([], [work_item("run:a", run: {"id" => "wr_9"}, text: "step build running", tmux: {"pane" => "%4"})])
      lines = render(model).split("\n", -1)

      expect(lines).to include("── a task ".ljust(100, "─"), "Reason: step build running", "Run: wr_9", "Actions: f focus  p peek  P pause")
    end

    it "falls back to the id, no run and no actions for a bare work row" do
      item = {"id" => "queue:ws:1", "kind" => "queue", "state" => "queued", "workspace" => "ws"}
      lines = render(work_model([], [item])).split("\n", -1)

      expect(lines).to include("── queue:ws:1 ".ljust(100, "─"), "Reason: ", "Run: none", "Actions: none")
    end

    it "shows stuck and need first and counts every hidden row in one fold line at 100x30" do
      list = 6.times.map { |i| situation("s#{i}", klass: "stuck", workspace: "stuck#{i}") }
      list += 6.times.map { |i| situation("n#{i}", klass: "need", workspace: "need#{i}") }
      items = 20.times.map { |i| work_item("run:#{i}", workspace: "work#{i}") }
      lines = render(work_model(list, items), height: 30).split("\n", -1)
      body = lines[1, 23]

      expect(lines.size).to eq(30)
      6.times { |i| expect(body.join("\n")).to include("stuck#{i}", "need#{i}") }
      expect(body).to include("… 13 more")
      expect(body.grep(/more\z/).size).to eq(1)
    end

    it "keeps every stuck and need row and the selected later row, and counts all hidden rows, with rows after Work" do
      list = 4.times.map { |i| situation("s#{i}", klass: "stuck", workspace: "stuck#{i}") }
      list += 4.times.map { |i| situation("n#{i}", klass: "need", workspace: "need#{i}") }
      list += %w[default fyi progress done].flat_map { |k| 3.times.map { |i| situation("#{k}#{i}", klass: k, workspace: "#{k}#{i}") } }
      model = work_model(list, 10.times.map { |i| work_item("run:#{i}", workspace: "work#{i}") })
      model.move(1) until model.selected && model.selected["workspace"] == "progress1"
      lines = render(model, height: 30, color: true).split("\n", -1)
      body = lines[1, 23]
      text = body.join("\n").gsub(/\e\[[0-9;]*m/, "")
      shown = text.scan(/\b(?:stuck|need|work|default|fyi|progress|done)\d+\b/).uniq

      4.times { |i| expect(text).to include("stuck#{i}", "need#{i}") }
      expect(text.index("need3")).to be < text.index("WORK")
      expect(lines.grep(/\e\[7m> progress1/).size).to eq(1)
      expect(body.grep(/more\z/).size).to eq(1)
      expect(text[/… (\d+) more/, 1].to_i).to eq(8 + 10 + 12 - shown.size)
    end

    it "keeps a selected work row visible past the fold" do
      list = 6.times.map { |i| situation("s#{i}", klass: "stuck", workspace: "stuck#{i}") }
      model = work_model(list, 20.times.map { |i| work_item("run:#{i}", workspace: "work#{i}") })
      15.times { model.move(1) }
      lines = render(model, height: 20, color: true).split("\n", -1)

      expect(lines.grep(/\e\[7m> work/).size).to eq(1)
      expect(lines.join("\n")).to include("WORK (20)")
    end

    it "escapes item titles and stays within the width" do
      evil = work_item("run:e", title: "\e[2Jwipe\r\n" + "x" * 200, workspace: "w\e]0;x\a", queue: {"workspace" => "q\e[1m"}, position: 1)
      frame = render(work_model([], [evil]), width: 70, height: 20)

      expect(frame).not_to include("\e")
      expect(frame).to include("\\e[2Jwipe\\r\\n")
      expect(frame.split("\n", -1).map(&:length).max).to be <= 70
    end

    [7, 12, 20, 40].each do |h|
      [60, 80, 200].each do |w|
        it "draws #{h} lines within #{w} columns with work rows" do
          items = 12.times.map { |i| work_item("run:#{i}", title: "t" * 150, workspace: "w#{i}", queue: {"workspace" => "w#{i}"}, position: i + 1) }
          model = work_model([stuck, gate, review], items)
          4.times { model.move(1) }
          lines = render(model, width: w, height: h, color: true, status: "s" * 300).split("\n", -1)

          expect(lines.size).to eq(h)
          expect(lines.map { |l| l.gsub(/\e\[[0-9;]*m/, "").length }.max).to be <= w
        end
      end
    end
  end

  describe "folding" do
    it "shows the rows of the selected row's group that fit after a skipped group before it" do
      list = 4.times.map { |i| situation("n#{i}", klass: "need", workspace: "need#{i}") }
      list += 3.times.map { |i| situation("d#{i}", klass: "default", workspace: "dflt#{i}") }
      list += 3.times.map { |i| situation("f#{i}", klass: "fyi", workspace: "fyi#{i}") }
      model = model_for(list)
      model.move(1) until model.selected["workspace"] == "fyi0"
      lines = render(model, height: 16).split("\n", -1)

      expect(lines.grep(/dflt/)).to be_empty
      expect(lines.grep(/\A[> ] fyi\d/).size).to eq(2)
      expect(lines.grep(/more\z/)).to eq(["… 4 more"])
    end
  end

  describe "overlays" do
    let(:model) { model_for([stuck, gate]) }

    it "replaces the status line with a confirm line" do
      lines = render(model, overlay: {type: :confirm, text: "Approve gate plan on wr_2? y/N"}, status: "hidden").split("\n", -1)

      expect(lines[-2]).to eq("Approve gate plan on wr_2? y/N")
      expect(lines.join).not_to include("hidden")
    end

    it "shows the prompt with the typed text and a cursor" do
      lines = render(model, overlay: {type: :prompt, text: "Answer:", input: "yes"}).split("\n", -1)

      expect(lines[-2]).to eq("Answer: yes_")
    end

    it "draws a peek box with the last lines of the capture, escaped" do
      text = (1..30).map { |i| "line #{i}" }.join("\n") + "\n\e[31mred"
      lines = render(model, height: 12, width: 80, overlay: {type: :peek, title: "pane %3", text: text}).split("\n", -1)

      expect(lines.size).to eq(12)
      expect(lines[1]).to start_with("┌ pane %3 ")
      expect(lines[1]).to include("Esc to close")
      expect(lines[1]).to end_with("┐")
      expect(lines[-3]).to start_with("└")
      expect(lines[-4]).to eq("│ #{"\\e[31mred".ljust(76)} │")
      expect(lines.join("\n")).not_to include("\e")
      expect(lines.join("\n")).not_to include("line 1\n")
    end
  end
end
