require "spec_helper"

RSpec.describe Workspace::IdlePromptCheck do
  subject(:check) { described_class.new }

  let(:facts) { {kind: "claude", state: "idle", open_tools: []} }
  let(:rule) { "─" * 40 }

  def screen(*above, input: "", below: ["  [Model] example status"])
    [*above, rule, "❯ #{input}", rule, *below, ""].join("\n")
  end

  it "passes an empty box with nothing running" do
    expect(check.refusal(facts, screen("✻ Churned for 22s · done 9:59 AM", ""))).to be_nil
  end

  it "passes a suggestion" do
    expect(check.refusal(facts, screen(input: "\e[2msend the reply\e[0m"))).to be_nil
  end

  it "refuses a draft that starts on the second row of the box" do
    expect(check.refusal(facts, screen(input: "\n  please keep this draft"))[:reason]).to eq("input_not_empty")
  end

  it "refuses a nil capture" do
    expect(check.refusal(facts, nil)).to include(reason: "no_input_prompt")
  end

  it "refuses a pane the monitor has not seen" do
    expect(check.refusal(nil, screen)).to include(reason: "unknown")
  end

  it "keeps TypingSafety's reason for a draft and answers only reason and message" do
    refused = check.refusal(facts, screen(input: "half a thought"))

    expect(refused.keys).to contain_exactly(:reason, :message)
    expect(refused[:reason]).to eq("input_not_empty")
  end

  it "keeps TypingSafety's reason for a dialog" do
    expect(check.refusal(facts, "Do you want to proceed?\n❯ 1. Yes\n")[:reason]).to eq("no_input_prompt")
  end

  [
    "✻ Razzle-dazzling… (12s)",
    "✢ Beboppin'… (3s)",
    "✽ Frosting… (1m 18s · ↓ 1.4k tokens)",
    "  ⎿  Running… (54s · timeout 5m)",
    "✶ Thinking…",
    "  ☐ Write tests…",
    "  ctrl+c, esc to interrupt",
    "  Retrying in 12 seconds"
  ].each do |row|
    it "reads #{row.inspect} as busy" do
      expect(check.refusal(facts, screen(row, ""))).to include(reason: "turn_started")
    end
  end

  [
    "  ◯ Explore  Searching bar tests for questio… 3m 5s",
    "✻ Waiting for 1 background agent to finish",
    "· 1 shell still running",
    "  ⎿  Tip: press ctrl+o to expand the output and look…",
    "✻ Crunched for 14s · done 11:05 AM · 1 shell still running",
    "     … +6 lines (ctrl+o to expand)"
  ].each do |row|
    it "does not read #{row.inspect} as busy" do
      expect(check.refusal(facts, screen(row, ""))).to be_nil
    end
  end

  it "reads a sub-agent row below the box as not busy" do
    row = "  ◯ general-purpose  Editing attention CLAUDE.md wai… 4m 41s · ↓ 99.3k tokens"

    expect(check.refusal(facts, screen(below: [row]))).to be_nil
  end

  it "reads a custom status line cut short with an ellipsis as not busy" do
    expect(check.refusal(facts, screen(below: ["  📁 proj | 🌿 long-branch…"]))).to be_nil
  end

  it "reads `Retrying in` below the box as busy" do
    expect(check.refusal(facts, screen(below: ["  Retrying in 12 seconds"]))).to include(reason: "turn_started")
  end

  it "reads `esc to interrupt` below the box as busy" do
    expect(check.refusal(facts, screen(below: ["  esc to interrupt"]))).to include(reason: "turn_started")
  end

  it "reads a spinner row above a long task list as busy" do
    tasks = Array.new(10) { |n| "  ⎿  ☐ task #{n}" }

    expect(check.refusal(facts, screen("✽ Frosting… (2s)", *tasks, "  ⎿  Tip: try something", ""))).to include(reason: "turn_started")
  end

  it "does not read that wording far above the box as busy" do
    quoted = ["✽ Frosting… (2s)", "press esc to interrupt", "Retrying in 3s"]
    filler = Array.new(described_class::ROWS_ABOVE) { |n| "line #{n}" }

    expect(check.refusal(facts, screen(*quoted, *filler))).to be_nil
  end

  describe "rows above the last finished-turn line" do
    it "does not read a real idle pane whose reply quotes `esc to interrupt` as busy" do
      captured = File.read(File.join(PROJECT_ROOT, "spec", "fixtures", "claude_screens", "quoted_busy_words_after_done.txt"))

      expect(check.refusal(facts, captured)).to be_nil
    end

    it "does not read the turn's own rows as busy" do
      above = ["⏺ Done. It no longer prints esc to interrupt or ends a line in an ellipsis…", "",
        "✻ Cogitated for 1m 19s · done 1:23 PM", ""]

      expect(check.refusal(facts, screen(*above))).to be_nil
    end

    it "reads a new turn's spinner below the line as busy" do
      above = ["✻ Brewed for 6s · done 1:28 PM", "", "❯ next prompt", "", "✽ Incubating… (8s · ↓ 381 tokens)", ""]

      expect(check.refusal(facts, screen(*above))).to include(reason: "turn_started")
    end

    it "does not take an indented, quoted done-line for the end of a turn" do
      above = ["  press esc to interrupt", "  ✻ Brewed for 25s · done", ""]

      expect(check.refusal(facts, screen(*above))).to include(reason: "turn_started")
    end

    it "takes a done-line with background shells left for the end of a turn" do
      above = ["  Retrying in 3s is quoted here", "✻ Churned for 1m 8s · done 12:53 PM · 1 shell still running", ""]

      expect(check.refusal(facts, screen(*above))).to be_nil
    end
  end

  # Captured from Claude Code with identifying text replaced. A live spinner
  # row has no `esc to interrupt` (`✽ Incubating… (8s · ↓ 381 tokens)`), so its
  # ellipsis is what marks it; a finished-turn line has the same glyph-and-verb
  # shape without one.
  describe "finished-turn lines and live spinners as Claude Code draws them" do
    def fixture(name)
      File.read(File.join(PROJECT_ROOT, "spec", "fixtures", "claude_screens", name))
    end

    it "reads a finished turn with its clock time as idle" do
      expect(check.refusal(facts, fixture("done_line_idle.txt"))).to be_nil
    end

    it "reads a finished turn with a shell still running as idle" do
      expect(check.refusal(facts, fixture("done_line_shell_running.txt"))).to be_nil
    end

    it "reads a live spinner as a turn started" do
      expect(check.refusal(facts, fixture("live_spinner.txt"))).to include(reason: "turn_started")
    end

    it "reads a done-line with no clock time as idle" do
      expect(check.refusal(facts, screen("✻ Brewed for 25s · done", ""))).to be_nil
    end

    it "still reads a spinner with a timer as busy" do
      expect(check.refusal(facts, screen("✢ Brewing… (3s)", ""))).to include(reason: "turn_started")
    end

    it "reads `esc to interrupt` below a done-line as busy" do
      above = ["✻ Brewed for 25s · done", "  esc to interrupt", ""]

      expect(check.refusal(facts, screen(*above))).to include(reason: "turn_started")
    end
  end

  it "goes by the last input box on screen" do
    text = screen("✽ Frosting… (2s)", "") + Array.new(30) { "line" }.join("\n") + "\n" + screen

    expect(check.refusal(facts, text)).to be_nil
  end

  describe "#turn_reading" do
    def reading(capture, kind: "claude") = check.turn_reading(kind, capture)

    def fixture(name)
      File.read(File.join(PROJECT_ROOT, "spec", "fixtures", "claude_screens", name))
    end

    [
      "✽ Frosting… (1m 18s · ↓ 1.4k tokens)",
      "✶ Thinking…",
      "✻ Fixing T5: the readings… (12s)",
      "✢ Checking the parser (second pass)… (3s · esc to see more)",
      "· Reading (a: b)…",
      "* #{"Reworking the detector " * 4}now… (40m 2s)",
      "  ctrl+c, esc to interrupt"
    ].each do |row|
      it "reads #{row.inspect} as running" do
        expect(reading(screen(row, ""))).to eq(:running)
      end
    end

    [
      "✻ Churned for 22s · done 9:59 AM",
      "✻ Crunched for 14s · done 11:05 AM · 1 shell still running",
      "· 1 shell still running",
      "✻ Waiting for 1 background agent to finish",
      "  ⎿  Interrupted · What should Claude do instead?",
      "  ⎿  Tip: press ctrl+o to expand the output and look…",
      "  ✻ Fixing T5: quoted in a reply… (12s)"
    ].each do |row|
      it "reads #{row.inspect} as clear" do
        expect(reading(screen(row, ""))).to eq(:clear)
      end
    end

    ["  ⎿  Running…", "  ⎿  Running… (54s · timeout 5m)"].each do |row|
      it "reads #{row.inspect} left on an interrupted screen as clear, and as running under a live spinner" do
        expect(reading(screen("⏺ Bash(bin/slow)", row, "  ⎿  Interrupted · What should Claude do instead?", ""))).to eq(:clear)
        expect(reading(screen("⏺ Bash(bin/slow)", row, "", "✽ Frosting… (2s)", ""))).to eq(:running)
      end
    end

    it "reads `esc to interrupt` on a nested row as running" do
      expect(reading(screen("  ⎿  Running… (3s · esc to interrupt)", ""))).to eq(:running)
    end

    it "reads a real live spinner as running and real finished turns as clear" do
      expect(reading(fixture("live_spinner.txt"))).to eq(:running)
      expect(reading(fixture("done_line_idle.txt"))).to eq(:clear)
      expect(reading(fixture("done_line_shell_running.txt"))).to eq(:clear)
      expect(reading(fixture("quoted_busy_words_after_done.txt"))).to eq(:clear)
    end

    it "reads `esc to interrupt` below the box as running" do
      expect(reading(screen(below: ["  esc to interrupt"]))).to eq(:running)
    end

    {
      "the status row itself" => ["✻ Retrying in 12 seconds… (attempt 2/10)", ""],
      "a status row with the error first" => ["✻ API error · Retrying in 5s · attempt 2", ""],
      "a nested row under the spinner" => ["✽ Frosting… (2s)", "  ⎿  API Error (Overloaded) · Retrying in 5 seconds", ""],
      "a nested row over the spinner, under a blank one" => ["⏺ On it.", "", "  ⎿  API Error · Retrying in 5 seconds", "✽ Frosting… (2s)", ""]
    }.each do |where, above|
      it "reads a retry in #{where} as clear" do
        expect(reading(screen(*above))).to eq(:clear)
      end
    end

    it "reads a retry below the box as clear, beside a spinner or `esc to interrupt` too" do
      expect(reading(screen(below: ["  Retrying in 12 seconds"]))).to eq(:clear)
      expect(reading(screen("✽ Frosting… (2s)", "", below: ["  Retrying in 5s · esc to interrupt"]))).to eq(:clear)
    end

    {
      "a reply" => ["⏺ The client logs Retrying in 5 seconds and goes on.", "  Retrying in 5 seconds", ""],
      "a prompt" => ["❯ why does it say Retrying in 5 seconds?", ""],
      "tool output" => ["⏺ Bash(bin/fetch)", "  ⎿  Retrying in 5 seconds", "     Retrying in 10 seconds", ""],
      "tool output that touches the spinner" => ["⏺ Bash(bin/fetch)", "  ⎿  Retrying in 5 seconds"]
    }.each do |where, above|
      it "reads a live spinner as running with a retry quoted in #{where}" do
        expect(reading(screen(*above, "✽ Frosting… (2s)", "  ⎿  Tip: try something", ""))).to eq(:running)
      end
    end

    it "reads a live spinner as running with a retry in a draft, on its first row or a later one" do
      expect(reading(screen("✽ Frosting… (2s)", "", input: "Retrying in 5 seconds"))).to eq(:running)
      expect(reading(screen("✽ Frosting… (2s)", "", input: "look:\n  Retrying in 5 seconds"))).to eq(:running)
      expect(reading(screen("✽ Frosting… (2s)", "", input: "look:\n  ─────\n  Retrying in 5 seconds"))).to eq(:running)
    end

    it "reads a live spinner as running with a retry quoted in a status line" do
      expect(reading(screen("✽ Frosting… (2s)", "", below: ["  last prompt: Retrying in 5s"]))).to eq(:running)
    end

    [
      "✽ Testing the Retrying in 5s row… (41m 2s)",
      "✽ Draw the row · Retrying in 5s… (41m 2s)",
      "✽ Fix API error · Retrying in 5s… (41m 2s)",
      "✽ API error banner · Retrying in 5s… (41m 2s)",
      "✻ Retrying in 3 regions… (12s)",
      "✻ Retrying in CI… (12s)"
    ].each do |row|
      it "reads the spinner #{row.inspect}, named for its task, as running" do
        expect(reading(screen(row, ""))).to eq(:running)
      end
    end

    [
      "  ⎿  ◻ Show Retrying in 5 seconds on the row",
      "  ⎿  ✔ Handle the Retrying in 5s row",
      "  ⎿  Next: Show Retrying in 5 seconds on the row",
      "  ⎿  ◻ Draw the row · Retrying in 5s"
    ].each do |row|
      it "reads a live spinner with #{row.inspect} under it as running" do
        expect(reading(screen("✽ Frosting… (2s)", row, ""))).to eq(:running)
      end
    end

    it "reads a retry after an API error's own text as clear" do
      expect(reading(screen("✽ Frosting… (2s)", "  ⎿  API Error: 529 overloaded_error · Retrying in 1m 5s", ""))).to eq(:clear)
    end

    it "reads a retry row it can't place as running" do
      expect(reading(screen("  Retrying in 12 seconds", ""))).to eq(:running)
    end

    it "does not read busy wording in a draft as a running turn" do
      expect(reading(screen(input: "press esc to interrupt\n  or Retrying in 5s"))).to eq(:clear)
    end

    it "reads busy wording as running when the box's closing rule is off screen" do
      expect(reading([rule, "❯ ", "  esc to interrupt", ""].join("\n"))).to eq(:running)
    end

    it "reads a spinner over a typed draft as running" do
      expect(reading(screen("✽ Frosting… (2s)", "", input: "half a thought"))).to eq(:running)
    end

    it "reads a spinner with a colon above the last finished turn as clear" do
      expect(reading(screen("✻ Fixing T5: the readings… (12s)", "✻ Brewed for 25s · done", ""))).to eq(:clear)
    end

    it "reads a custom status line that ends in an ellipsis as clear" do
      expect(reading(screen(below: ["* proj: long-branch…"]))).to eq(:clear)
    end

    it "says nothing for a failed capture, an empty one or a dialog" do
      expect(reading(nil)).to be_nil
      expect(reading("")).to be_nil
      expect(reading("✽ Frosting… (2s)\nDo you want to proceed?\n❯ 1. Yes\n")).to be_nil
      expect(reading(fixture("question_open_single.txt"))).to be_nil
    end

    it "says nothing for an agent it does not know" do
      expect(reading(screen("✽ Frosting… (2s)", ""), kind: "unknown")).to be_nil
      expect(reading(screen("✽ Frosting… (2s)", ""), kind: nil)).to be_nil
    end

    it "leaves the refusal's narrower spinner test as it was" do
      expect(check.refusal(facts, screen("✻ Fixing T5: the readings… (12s)", ""))).to be_nil
    end
  end

  describe "with scrollback rows" do
    let(:capture) { Struct.new(:raw, :history_rows) }

    it "passes a short pane whose opening rule is in history and whose box is empty" do
      raw = [*Array.new(4) { "old" }, rule, "❯ ", rule, *Array.new(6) { "" }, ""].join("\n")

      expect(check.refusal(facts, capture.new(raw, 5))).to be_nil
    end

    it "refuses a prompt that is only in history" do
      raw = [rule, "❯ ", rule, "history", "more", "text"].join("\n")

      expect(check.refusal(facts, capture.new(raw, 4))).to include(reason: "no_input_prompt")
    end

    it "reads a spinner row in history above a rule that is also in history as busy" do
      raw = ["✻ Razzle-dazzling… (12s)", rule, "❯ ", rule, "  [Model] example status", ""].join("\n")

      expect(check.refusal(facts, capture.new(raw, 2))).to include(reason: "turn_started")
    end

    it "reads a spinner row in history above the box as busy" do
      raw = ["✻ Razzle-dazzling… (12s)", rule, "❯ ", rule, "  [Model] example status", ""].join("\n")

      expect(check.refusal(facts, capture.new(raw, 1))).to include(reason: "turn_started")
    end
  end
end
