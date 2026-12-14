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
      "j/k move  f focus  p peek  r resume  u unpause  a approve  d done  i ask  q quit"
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
