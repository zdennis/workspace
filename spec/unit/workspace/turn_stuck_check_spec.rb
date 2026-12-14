RSpec.describe Workspace::TurnStuckCheck do
  let(:start) { Time.utc(2026, 12, 4, 12, 0, 0) }
  let(:times) { [start] }
  let(:limits) { [1800] }
  let(:limit_calls) { [] }
  let(:limit) do
    lambda do
      limit_calls << times[0]
      limits[0]
    end
  end
  let(:readings) { [:running] }
  let(:captures) { [] }
  let(:idle_prompt_check) { instance_double(Workspace::IdlePromptCheck) }
  let(:poll_interval) { 10 }
  let(:detector) { Workspace::AgentDetector.new }
  let(:processes) { [process(200, 1, "-zsh", start - 7200), process(250, 200, "claude", start - 3600)] }
  let(:pane) do
    Workspace::PaneEvents.new_pane("%2").merge(kind: "claude", hook_kind: "claude", pid: 200, agent_pid: 250,
      last_event_at: start, turn_began_at: start, last_activity_at: start, digest: "d0")
  end

  subject(:check) do
    described_class.new(limit: limit, idle_after: 30, poll_interval: poll_interval, detector: detector,
      idle_prompt_check: idle_prompt_check)
  end

  before { allow(idle_prompt_check).to receive(:turn_reading) { |_kind, _screen| readings[0] } }

  def process(pid, ppid, args, started)
    {pid: pid, ppid: ppid, command: args.split.first, args: args, lstart: started.utc.strftime("%a %b %e %H:%M:%S %Y")}
  end

  def child(args, started, ppid: 250) = processes << process(300 + processes.size, ppid, args, started)

  # One scan +seconds+ after the last, the screen moved since unless +still+.
  def scan(seconds = 10, still: false)
    times[0] += seconds
    unless still
      pane[:digest] = "d#{times[0].to_f}"
      pane[:last_activity_at] = times[0]
    end
    check.call(pane, Workspace::ProcessTree::Snapshot.new(processes), times[0], lambda {
      captures << times[0]
      "screen"
    })
  end

  def scan_for(seconds, every: 10) = (seconds / every).times { scan(every) }

  def event(name, **fields)
    pane.replace(Workspace::PaneEvents.apply(pane, {"event" => name, "pane_id" => "%2"}.merge(fields.transform_keys(&:to_s)), now: times[0]))
  end

  def stuck? = pane.key?(:turn_stuck)

  # Past the limit: the quiet minute, then the limit itself.
  def hang = scan_for(1860)

  describe "a hung turn" do
    it "is marked with a moving spinner and no events past the limit, and not before it" do
      scan_for(1840)
      expect(stuck?).to be(false)

      scan
      expect(pane[:turn_stuck]).to eq(at: start + 1850)
      expect(pane).not_to have_key(:unstuck_at)
    end

    it "keeps the time it was marked" do
      hang
      marked = pane[:turn_stuck][:at]
      scan_for(600)
      expect(pane[:turn_stuck][:at]).to eq(marked)
    end

    it "is marked with an MCP server child older than the turn, whatever that child runs" do
      child("node mcp-server.js", start - 1)
      child("sh -c helper", start + 100, ppid: 302)
      hang
      expect(stuck?).to be(true)
    end

    it "is marked with a caffeinate started during the turn" do
      child("caffeinate -i -t 300", start + 5)
      child("/usr/bin/caffeinate -i", start + 5)
      hang
      expect(stuck?).to be(true)
    end

    it "is marked when its Stop came before a hung /clear, with a session_end event and with none" do
      event("stop")
      hang
      expect(stuck?).to be(true)

      event("session_end")
      expect(stuck?).to be(false)
      scan_for(1870)
      expect(stuck?).to be(true)
    end

    it "is not marked after a 4 minute silence" do
      scan_for(240)
      expect(stuck?).to be(false)
      event("tool_start", tool: "Bash", tool_use_id: "t1")
      expect(pane).not_to have_key(:silent_seconds)
    end
  end

  describe "proof that the turn is not hung" do
    before { hang }

    def expect_proof(at = times[0])
      expect(pane).to include(unstuck_at: at)
      expect(pane.keys).not_to include(:turn_stuck, :silent_seconds)
    end

    it "is a hook event" do
      event("notification", message: "hello")
      expect_proof
    end

    it "is an agent that left the pane" do
      pane.merge!(kind: "shell", agent_pid: nil)
      scan
      expect_proof
    end

    it "is the same screen for idle_after seconds" do
      scan(10, still: true)
      scan(10, still: true)
      expect(stuck?).to be(true)
      scan(10, still: true)
      expect_proof
    end

    it "is not one frame seen again after the machine slept" do
      scan(8 * 3600, still: true)
      expect(stuck?).to be(true)
      expect(pane).not_to have_key(:unstuck_at)
      scan
      expect(stuck?).to be(true)
    end

    it "is not a capture that keeps failing" do
      pane[:digest] = Digest::SHA256.hexdigest("")
      10.times { scan(10, still: true) }
      expect(stuck?).to be(true)
      expect(pane).not_to have_key(:unstuck_at)
    end

    it "is two clear readings 10 seconds apart, and not the first" do
      readings[0] = :clear
      scan
      expect(stuck?).to be(true)
      expect(pane).not_to have_key(:unstuck_at)
      scan
      expect_proof
    end

    it "is not one clear frame that stands for two scans, until the screen changes" do
      readings[0] = :clear
      scan
      scan(10, still: true)
      expect(stuck?).to be(true)
      expect(pane).not_to have_key(:unstuck_at)

      readings[0] = :running
      scan
      expect(stuck?).to be(true)
      expect(pane).not_to have_key(:unstuck_at)
    end

    it "is a clear screen that never changes, once it was still for idle_after seconds" do
      readings[0] = :clear
      scan
      scan(10, still: true)
      scan(10, still: true)
      expect(pane).not_to have_key(:unstuck_at)
      scan(10, still: true)
      expect_proof
    end

    it "is not two clear readings a few milliseconds apart, which count as one" do
      readings[0] = :clear
      scan
      scan(0.005)
      expect(stuck?).to be(true)
      expect(pane).not_to have_key(:unstuck_at)
    end

    it "is not two clear readings with a running one between them" do
      3.times do
        readings[0] = :clear
        scan
        readings[0] = :running
        scan
      end
      expect(stuck?).to be(true)
      expect(pane).not_to have_key(:unstuck_at)
    end

    it "doesn't take a clear reading from before an event for one of the two" do
      readings[0] = :clear
      scan
      event("user_prompt")
      proved = times[0]
      scan(61)
      expect(pane[:unstuck_at]).to eq(proved)
    end
  end

  describe "a pane that can't be judged" do
    before { hang }

    def expect_forgotten
      expect(pane.keys).not_to include(:turn_stuck, :silent_seconds, :unstuck_at)
    end

    it "loses its count and mark with the limit off, and no screen is captured" do
      limits[0] = nil
      captures.clear
      scan
      expect_forgotten
      expect(captures).to be_empty
    end

    it "loses them with the limit off while a dialog is open, and no screen is captured" do
      pane[:waits][nil] = {since: times[0]}
      scan
      expect(stuck?).to be(true)

      limits[0] = nil
      captures.clear
      scan
      expect_forgotten
      expect(captures).to be_empty
    end

    it "loses them when another agent runs in it" do
      pane[:kind] = "codex"
      captures.clear
      scan
      expect_forgotten
      expect(captures).to be_empty
    end

    it "loses them when no hook of its agent reported to this daemon" do
      pane.delete(:hook_kind)
      scan
      expect_forgotten
    end

    it "loses them on a failed turn" do
      pane[:turn_failed] = {at: times[0]}
      scan
      expect_forgotten
    end

    it "counts nothing in the 60 seconds after an event" do
      event("tool_use")
      scan_for(50)
      expect(pane).not_to have_key(:silent_seconds)
      scan
      expect(pane[:silent_seconds]).to eq(10)
    end

    it "goes by a limit changed since" do
      limits[0] = 7200
      scan
      expect(stuck?).to be(false)
      limits[0] = 1800
      scan
      expect(stuck?).to be(true)
    end
  end

  describe "a pause" do
    def expect_paused
      before = pane[:silent_seconds]
      scan_for(3600)
      expect(pane[:silent_seconds]).to eq(before)
      expect(stuck?).to be(false)
      expect(pane).not_to have_key(:unstuck_at)
    end

    before { scan_for(600) }

    it "comes with an open tool" do
      pane[:open_tools] = {"t1" => {tool: "Bash", since: start}}
      expect_paused
    end

    it "comes with a running sub-agent" do
      pane[:agents] << {name: "explore", state: "running"}
      expect_paused
    end

    it "comes with a background sub-agent the turn's Stop marked done" do
      pane[:agents] << {name: "explore", state: "done"}
      pane[:background_subagents] = [{agent_id: "a1"}]
      expect_paused
    end

    it "comes with an open dialog" do
      pane[:waits][nil] = {since: start}
      expect_paused
    end

    it "comes with a screen that can't be read" do
      readings[0] = nil
      expect_paused
    end

    it "comes with a child started during the turn" do
      child("ruby slow_hook.rb", start + 5)
      expect_paused
    end

    it "comes with a child started in the turn's first second, which ps gives without its fraction" do
      pane[:turn_began_at] = start + 0.7
      child("ruby slow_hook.rb", start)
      expect_paused
    end

    it "comes with any child while the turn's start is unknown" do
      pane.delete(:turn_began_at)
      child("node mcp-server.js", start - 3000)
      expect_paused
    end

    it "comes with a child whose start can't be read" do
      child("node mcp-server.js", start - 3000)
      processes.last[:lstart] = "?"
      expect_paused
    end

    it "comes with a new child of the agent when the pane's pid is the shell above it" do
      pane[:agent_pid] = 200
      child("ruby slow_hook.rb", start + 5)
      expect_paused
    end

    it "keeps a mark that is there" do
      hang
      pane[:open_tools] = {"t1" => {tool: "Bash", since: start}}
      scan_for(100)
      expect(stuck?).to be(true)
    end

    it "delays the mark by one scan for a child seen by one scan" do
      scan_for(1240) # one scan short of the mark
      child("sh -c status", times[0])
      scan
      processes.pop
      expect(stuck?).to be(false)
      scan
      expect(stuck?).to be(true)
    end
  end

  describe "finding the agent's own children" do
    let(:pane) { super().merge(agent_pid: 200) }

    context "with claude-dev configured as an agent command" do
      let(:detector) { Workspace::AgentDetector.new(aliases: {"claude" => ["claude-dev"]}) }
      let(:processes) { [process(200, 1, "-zsh", start - 7200), process(250, 200, "claude-dev", start - 3600)] }

      it "doesn't mark with a child of it started during the turn" do
        child("ruby slow_hook.rb", start + 5)
        hang
        expect(stuck?).to be(false)
      end

      it "marks with an older child" do
        child("node mcp-server.js", start - 1)
        hang
        expect(stuck?).to be(true)
      end

      it "sees the children of a claude that claude-dev started" do
        processes << process(260, 250, "claude", start - 3600)
        child("ruby slow_hook.rb", start + 5, ppid: 260)
        hang
        expect(stuck?).to be(false)

        processes.pop
        hang
        expect(stuck?).to be(true)
      end
    end

    it "leaves out the new child of an older MCP server, with a claude below that server too" do
      child("node mcp-server.js", start - 3000)
      server = processes.last[:pid]
      child("claude -p summarize", start - 2000, ppid: server)
      child("ruby helper.rb", start + 5, ppid: server)
      hang
      expect(stuck?).to be(true)
    end

    it "looks past a background helper of the agent" do
      processes.insert(1, process(240, 200, "claude daemon run", start - 3600))
      child("ruby slow_hook.rb", start + 5)
      hang
      expect(stuck?).to be(false)
    end

    it "pauses when no agent it knows runs under the shell, a like name included" do
      processes[1] = process(250, 200, "claude-dev", start - 3600)
      hang
      expect(stuck?).to be(false)
      expect(pane).not_to have_key(:unstuck_at)
    end
  end

  describe "time that says nothing" do
    it "adds one capped gap for two scans 8 hours apart" do
      scan_for(100)
      counted = pane[:silent_seconds]
      scan(8 * 3600)
      expect(pane[:silent_seconds]).to eq(counted + 60)
      expect(stuck?).to be(false)
    end

    it "doesn't mark a turn that starts with no event after hours of quiet" do
      scan
      (3 * 360).times { scan(10, still: true) }
      scan
      scan
      expect(stuck?).to be(false)
      expect(pane[:silent_seconds]).to be <= 20
    end

    it "adds nothing for a clock that went back" do
      scan_for(100)
      counted = pane[:silent_seconds]
      scan(-20)
      expect(pane[:silent_seconds]).to eq(counted)
    end

    context "with a poll interval of two minutes" do
      let(:poll_interval) { 120 }

      it "counts up to two of them for one scan" do
        scan(120)
        scan(120)
        expect(pane[:silent_seconds]).to eq(120)
        scan(8 * 3600)
        expect(pane[:silent_seconds]).to eq(360)
      end
    end
  end

  describe "what it asks for" do
    it "reads the limit and the screen only for a moving pane with 60 quiet seconds" do
      scan_for(50)
      expect([limit_calls, captures]).to eq([[], []])

      scan
      expect([limit_calls.size, captures.size]).to eq([1, 1])
    end

    it "asks for neither for a still pane, a waiting one and a shell" do
      scan
      10.times { scan(10, still: true) }
      pane[:waits][nil] = {since: start}
      scan
      pane.merge!(kind: "shell", agent_pid: nil)
      scan
      expect([limit_calls, captures]).to eq([[], []])
    end

    it "captures a pane no event has come from once it has watched it for 60 seconds" do
      pane.delete(:last_event_at)
      pane.delete(:hook_kind)
      scan
      scan_for(50)
      expect(captures).to be_empty
      scan
      expect(captures.size).to eq(1)
    end
  end
end
