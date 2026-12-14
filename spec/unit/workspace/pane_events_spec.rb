RSpec.describe Workspace::PaneEvents do
  let(:now) { Time.utc(2026, 9, 26, 12, 0, 0) }
  let(:new_pane) { described_class.new_pane("%2") }

  def pane = @pane ||= new_pane

  def apply(name, extra = {}, at = now)
    @pane = described_class.apply(pane, {"event" => name, "pane_id" => "%2"}.merge(extra), now: at)
  end

  describe ".new_pane" do
    it "is an unscanned pane with no agents, waits or requests" do
      expect(described_class.new_pane("%7")).to eq(
        pane_id: "%7", agents: [], waits: {}, permission_requests: {}, kind: "unknown", index: nil
      )
    end
  end

  describe ".apply" do
    it "answers a new pane and leaves the one it is given, nested collections included, unchanged" do
      given = described_class.new_pane("%2").merge(
        session_id: "s1", transcript_path: "/t.jsonl", last_prompt: "fix it", done: {since: now - 60, stop_reason: "end_turn"},
        waits: {nil => {since: now - 30}, "a1" => {since: now - 20, tool: "Bash", input: "ls"}},
        permission_requests: {"a1" => {tool: "Bash", input: "ls"}},
        agents: [{name: "agent", state: "running", started_at: now - 40, agent_id: "a1"}, {name: "agent", state: "running", started_at: now - 35}],
        background_subagents: [{agent_id: "a1"}, {agent_id: nil}],
        open_tools: {"t1" => {tool: "Read", since: now - 10}}, alerted_waits: {"a2" => now - 50},
        turn_failed: {session_id: "s1"}
      )
      before = Marshal.load(Marshal.dump(given))
      events = [
        {"event" => "tool_start", "tool" => "Bash", "tool_use_id" => "t2"}, {"event" => "tool_use", "tool_use_id" => "t1"},
        {"event" => "permission_request", "agent_id" => "a2", "tool" => "Edit"},
        {"event" => "notification", "notification_type" => "permission_prompt", "message" => "Allow?"},
        {"event" => "notification", "agent_id" => "a2", "message" => "Asking"},
        {"event" => "tool_start", "agent_id" => "a3", "tool" => "Read"},
        {"event" => "subagent_start", "tool_use_id" => "t3"}, {"event" => "subagent_stop", "agent_id" => "a1"},
        {"event" => "stop"}, {"event" => "user_prompt", "prompt" => "go on"},
        {"event" => "session_start", "session_id" => "s2", "source" => "clear"}, {"event" => "session_end"},
        {"event" => "turn_failed"}
      ]

      events.each do |event|
        answer = described_class.apply(given, event.merge("pane_id" => "%2"), now: now)
        expect(answer).not_to equal(given)
        expect(given).to eq(before)
      end
    end

    it "stamps the event's time, session and agent kind" do
      apply("user_prompt", "session_id" => "s1", "agent_kind" => "codex")

      expect(pane).to include(last_event_at: now, session_id: "s1", hook_kind: "codex", last_user_prompt_at: now)
    end

    it "takes an event with no kind as Claude Code's and keeps the session an event leaves out" do
      apply("user_prompt", "session_id" => "s1")
      apply("stop")

      expect(pane).to include(session_id: "s1", hook_kind: "claude")
    end

    it "records a session start with its source" do
      apply("session_start", "session_id" => "s1", "source" => "clear")

      expect(pane[:last_session_start]).to eq(at: now, source: "clear", session_id: "s1")
    end
  end

  describe "label sources" do
    it "keeps the transcript path and the cleaned last prompt" do
      apply("user_prompt", "session_id" => "s1", "transcript_path" => "/t/a.jsonl", "prompt" => "fix\nthe  bug")

      expect(pane).to include(transcript_path: "/t/a.jsonl", last_prompt: "fix the bug")
    end

    it "forgets them when another session takes the pane" do
      apply("user_prompt", "session_id" => "s1", "transcript_path" => "/t/a.jsonl", "prompt" => "old work")
      apply("session_start", "session_id" => "s2")

      expect(pane).not_to include(:transcript_path, :last_prompt)
    end
  end

  describe "open tools" do
    it "keeps the main agent's tools by id until each ends" do
      apply("tool_start", "tool" => "Bash", "tool_use_id" => "t1")
      apply("tool_start", {"tool" => "Read", "tool_use_id" => "t2"}, now + 1)
      apply("tool_use", "tool" => "Bash", "tool_use_id" => "t1")

      expect(pane[:open_tools]).to eq("t2" => {tool: "Read", since: now + 1})
    end

    it "leaves a sub-agent's tools out" do
      apply("tool_start", "tool" => "Bash", "tool_use_id" => "t1", "agent_id" => "a1")

      expect(pane[:open_tools]).to be_empty
    end

    it "clears them when the turn ends" do
      apply("tool_start", "tool" => "Bash", "tool_use_id" => "t1")
      apply("stop")

      expect(pane[:open_tools]).to be_empty
    end
  end

  describe "the main turn" do
    it "marks a main Stop done and remembers when" do
      apply("stop", "stop_reason" => "max_tokens")

      expect(pane).to include(done: {since: now, stop_reason: "max_tokens", by: "stop"}, main_stopped_at: now, turn_ended: true)
    end

    it "notes main activity after a Stop" do
      apply("stop")
      apply("tool_start", {"tool" => "Bash"}, now + 3)

      expect(pane).to include(main_active_at: now + 3, main_active_event: "tool_start")
    end

    it "ignores a sub-agent's Stop" do
      apply("stop", "agent_id" => "a1")

      expect(pane).not_to include(:done, :main_stopped_at)
    end

    it "keeps a failed turn until a prompt, and through a resume of the same session" do
      apply("turn_failed", "session_id" => "s1", "error" => "rate_limit")
      apply("session_start", "session_id" => "s1")
      expect(pane[:turn_failed]).to eq(session_id: "s1", at: now, kind: "rate_limit")

      apply("user_prompt")
      expect(pane).not_to include(:turn_failed)
    end
  end

  describe "when the turn began" do
    %w[stop session_start session_end].each do |boundary|
      it "is set by a main #{boundary} and again by the first main activity after it only" do
        apply(boundary)
        expect(pane).to include(turn_began_at: now, turn_start_due: true)

        apply("user_prompt", {}, now + 60)
        expect(pane[:turn_began_at]).to eq(now + 60)
        expect(pane).not_to include(:turn_start_due)

        apply("tool_start", {"tool" => "Bash"}, now + 70)
        apply("user_prompt", {}, now + 80)
        expect(pane[:turn_began_at]).to eq(now + 60)
      end
    end

    it "is set by a tool that starts a turn with no prompt" do
      apply("stop")
      apply("tool_start", {"tool" => "Bash"}, now + 5)

      expect(pane[:turn_began_at]).to eq(now + 5)
    end

    it "moves on through a /clear: the session's end, its new start, then the prompt" do
      apply("stop")
      apply("session_end", {"reason" => "clear"}, now + 1)
      apply("session_start", {"source" => "clear"}, now + 2)
      expect(pane).to include(turn_began_at: now + 2, turn_start_due: true)

      apply("user_prompt", {}, now + 3)
      expect(pane[:turn_began_at]).to eq(now + 3)
    end

    it "does not move for the session start compaction sends in mid-turn" do
      apply("stop")
      apply("user_prompt", {}, now + 5)
      apply("session_start", {"source" => "compact"}, now + 60)
      expect(pane[:turn_began_at]).to eq(now + 5)
      expect(pane).not_to include(:turn_start_due)

      apply("tool_start", {"tool" => "Bash"}, now + 70)
      expect(pane[:turn_began_at]).to eq(now + 5)
    end

    it "still waits for the turn's first activity after a compaction between turns" do
      apply("stop")
      apply("session_start", {"source" => "compact"}, now + 5)
      expect(pane).to include(turn_began_at: now, turn_start_due: true)

      apply("user_prompt", {}, now + 10)
      expect(pane[:turn_began_at]).to eq(now + 10)
    end

    it "does not move for an event that is neither a boundary nor activity" do
      apply("stop")
      apply("notification", {"notification_type" => "idle_prompt"}, now + 60)

      expect(pane).to include(turn_began_at: now, turn_start_due: true)
    end

    it "does not move for a sub-agent's events" do
      apply("stop")
      apply("tool_start", {"agent_id" => "a1", "tool" => "Bash"}, now + 1)
      apply("subagent_start", {"agent_id" => "a1"}, now + 2)
      apply("stop", {"agent_id" => "a1"}, now + 3)

      expect(pane).to include(turn_began_at: now, turn_start_due: true)
    end

    it "is unknown while the first events seen may be in mid-turn" do
      apply("tool_start", "tool" => "Bash", "tool_use_id" => "t1")
      apply("tool_use", "tool_use_id" => "t1")
      apply("user_prompt")
      apply("session_start", "source" => "compact")
      apply("stop", "agent_id" => "a1")

      expect(pane).not_to include(:turn_began_at, :turn_start_due)
    end

    context "with a pane read back as done or idle" do
      before { pane[:restored_ready] = true }

      it "is set by the first prompt and not by a later one" do
        apply("user_prompt")
        apply("user_prompt", {}, now + 30)

        expect(pane[:turn_began_at]).to eq(now)
        expect(pane).not_to include(:turn_start_due)
      end

      it "stays unknown when a compaction came before the prompt, since it may be in mid-turn" do
        apply("session_start", "source" => "compact")
        apply("user_prompt", {}, now + 30)
        expect(pane).not_to include(:turn_began_at, :turn_start_due)

        apply("stop", {}, now + 60)
        expect(pane).to include(turn_began_at: now + 60, turn_start_due: true)
      end

      it "stays unknown when a tool came before the prompt, which was then typed in mid-turn" do
        apply("tool_start", "tool" => "Bash")
        apply("user_prompt", {}, now + 30)

        expect(pane).not_to include(:turn_began_at)
      end
    end
  end

  describe "waits" do
    it "opens a wait on a notification, with its cleaned message" do
      apply("notification", "message" => "Pick\none")

      expect(pane[:waits]).to eq(nil => {since: now, by: "notification", other_prompt: true, message: "Pick one"})
    end

    it "records the hook event that raised a permission wait" do
      apply("notification", "notification_type" => "permission_prompt")

      expect(pane[:waits][nil]).to include(by: "notification")
    end

    it "keeps the first start through a repeat notification" do
      apply("notification", "message" => "Pick one")
      apply("notification", {"message" => "Pick one"}, now + 10)

      expect(pane[:waits][nil][:since]).to eq(now)
    end

    it "ends only the waiting agent's wait on its next event" do
      apply("notification", "agent_id" => "a1")
      apply("notification")
      apply("tool_use", "agent_id" => "a1", "tool" => "Bash")

      expect(pane[:waits].keys).to eq([nil])
    end

    it "clears every wait on a turn event" do
      apply("notification", "agent_id" => "a1")
      apply("notification")
      apply("user_prompt")

      expect(pane[:waits]).to be_empty
    end

    it "keeps a sub-agent's wait, request and alerted mark across a main Stop" do
      apply("permission_request", "agent_id" => "a1", "tool" => "Bash")
      apply("notification", "notification_type" => "permission_prompt")
      pane[:alerted_waits] = {"a1" => now - 5}
      apply("stop")

      expect(pane[:waits].keys).to eq(["a1"])
      expect(pane[:permission_requests].keys).to eq(["a1"])
      expect(pane[:alerted_waits]).to eq("a1" => now - 5)
    end

    it "clears the main and screen waits on a main Stop" do
      apply("notification")
      pane[:waits]["screen"] = {since: now}
      pane[:alerted_waits] = {nil => now, "screen" => now}
      apply("stop")

      expect(pane[:waits]).to be_empty
      expect(pane[:alerted_waits]).to be_empty
    end

    it "keeps a sub-agent's wait across a failed turn, and a subagent_stop then clears it" do
      apply("permission_request", "agent_id" => "a1", "tool" => "Bash")
      apply("notification", "notification_type" => "permission_prompt")
      apply("turn_failed", "error" => "rate_limit")
      expect(pane[:waits].keys).to eq(["a1"])

      apply("subagent_stop", "agent_id" => "a1")
      expect(pane[:waits]).to be_empty
      expect(pane[:permission_requests]).to be_empty
    end

    it "clears a sub-agent's wait on a prompt, session start and session end" do
      %w[user_prompt session_start session_end].each do |name|
        @pane = nil
        apply("permission_request", "agent_id" => "a1", "tool" => "Bash")
        apply("notification", "notification_type" => "permission_prompt")
        apply(name)

        expect(pane[:waits]).to be_empty
        expect(pane[:permission_requests]).to be_empty
      end
    end

    it "opens none for the idle prompt after a Stop" do
      apply("stop")
      apply("notification", "notification_type" => "idle_prompt", "message" => "Claude is waiting for your input")

      expect(pane[:waits]).to be_empty
    end

    it "keeps the start and alerted mark of a wait the last daemon alerted for" do
      pane[:alerted_waits] = {nil => now - 60}
      apply("notification")

      expect(pane[:waits][nil]).to include(since: now - 60, alerted: true)
    end
  end

  describe "permission requests" do
    it "files a permission wait under the one agent with a request pending" do
      apply("permission_request", "agent_id" => "a1", "tool" => "Bash", "input" => {"command" => "ls"})
      apply("notification", "notification_type" => "permission_prompt", "message" => "Allow?")

      expect(pane[:waits].keys).to eq(["a1"])
      expect(pane[:waits]["a1"]).to include(tool: "Bash", message: "Allow?")
    end

    it "names no tool when two requests are pending" do
      apply("permission_request", "agent_id" => "a1", "tool" => "Bash")
      apply("permission_request", "agent_id" => "a2", "tool" => "Edit")
      apply("notification", "notification_type" => "permission_prompt")

      expect(pane[:waits].keys).to eq([nil])
      expect(pane[:waits][nil]).not_to include(:tool)
    end

    it "drops a request when its tool ends" do
      apply("permission_request", "tool" => "Bash")
      apply("tool_use", "tool" => "Bash")

      expect(pane[:permission_requests]).to be_empty
    end

    it "marks an ask request's permission wait with its tool and permission: true" do
      apply("permission_request", "agent_id" => "a1", "tool" => "Bash", "decision" => "ask")
      apply("notification", "notification_type" => "permission_prompt")

      expect(pane[:waits]["a1"]).to include(tool: "Bash", permission: true)
    end

    it "marks a wait opened with two requests pending as permission, with no tool" do
      apply("permission_request", "agent_id" => "a1", "tool" => "Bash")
      apply("permission_request", "agent_id" => "a2", "tool" => "Edit")
      apply("notification", "notification_type" => "permission_prompt")

      expect(pane[:waits][nil]).to include(permission: true)
      expect(pane[:waits][nil]).not_to include(:tool)
    end

    it "keeps no pending request for a decided one and opens no wait for the prompt that follows" do
      apply("permission_request", "tool" => "Bash", "decision" => "allow", "rule" => "Bash(ls)")
      apply("notification", {"notification_type" => "permission_prompt"}, now + 2)

      expect(pane[:permission_requests]).to be_empty
      expect(pane[:waits]).to be_empty
    end

    it "opens a wait for a permission prompt after the marker expires" do
      apply("permission_request", "tool" => "Bash", "decision" => "deny")
      apply("notification", {"notification_type" => "permission_prompt"}, now + 6)

      expect(pane[:waits][nil]).to include(permission: true)
    end

    it "does not let a decided request hide another agent's wait" do
      apply("permission_request", "agent_id" => "a1", "tool" => "Bash", "decision" => "allow")
      apply("notification", {"notification_type" => "permission_prompt", "agent_id" => "a2"}, now + 1)

      expect(pane[:waits].keys).to eq(["a2"])
    end

    it "does not hide a wait while another request is pending" do
      apply("permission_request", "tool" => "Edit", "decision" => "ask")
      apply("permission_request", "tool" => "Bash", "decision" => "allow")
      apply("notification", {"notification_type" => "permission_prompt"}, now + 1)

      expect(pane[:waits][nil]).to include(tool: "Edit", permission: true)
    end

    it "opens a permission wait for a Codex approval notification, with its tool and input" do
      apply("notification", "notification_type" => "permission_request", "agent_id" => "a1", "tool" => "Bash", "input" => "ls")

      expect(pane[:waits]["a1"]).to include(permission: true, tool: "Bash", input: "ls")
      expect(pane[:waits]["a1"]).not_to include(:other_prompt)
    end

    it "uses the decided marker once: a second permission prompt opens a wait" do
      apply("permission_request", "tool" => "Bash", "decision" => "allow")
      apply("notification", {"notification_type" => "permission_prompt"}, now + 1)
      apply("notification", {"notification_type" => "permission_prompt"}, now + 2)

      expect(pane[:waits][nil]).to include(permission: true)
    end

    it "clears the decided marker on a turn event" do
      apply("permission_request", "tool" => "Bash", "decision" => "allow")
      apply("stop")
      expect(pane).not_to include(:decided_request)
    end

    it "does not keep the marker fresh when the clock steps back" do
      apply("permission_request", "tool" => "Bash", "decision" => "allow")
      apply("notification", {"notification_type" => "permission_prompt"}, now - 1)

      expect(pane[:waits][nil]).to include(permission: true)
    end

    it "leaves one kind flag when a wait is reused for the other kind" do
      apply("notification", "notification_type" => "permission_prompt")
      expect(pane[:waits][nil]).to include(permission: true)
      expect(pane[:waits][nil]).not_to include(:other_prompt)

      apply("notification", "message" => "Pick again")
      expect(pane[:waits][nil]).to include(other_prompt: true)
      expect(pane[:waits][nil]).not_to include(:permission)
    end

    it "keeps an elicitation wait an elicitation when a permission prompt meets it with nothing to bind" do
      apply("notification", "message" => "Pick")
      apply("notification", "notification_type" => "permission_prompt")

      expect(pane[:waits][nil]).to include(other_prompt: true)
      expect(pane[:waits][nil]).not_to include(:permission)
    end

    it "marks an elicitation notification other_prompt, not permission" do
      apply("notification", "notification_type" => "elicitation_dialog")

      expect(pane[:waits][nil]).to include(other_prompt: true)
      expect(pane[:waits][nil]).not_to include(:permission)
    end
  end

  describe "sub-agents" do
    it "adds a running sub-agent, named and described" do
      apply("subagent_start", "agent" => {"name" => "eval"}, "description" => "check it", "tool_use_id" => "t1")

      expect(pane[:agents]).to eq([{name: "eval", state: "running", started_at: now, description: "check it", tool_use_id: "t1"}])
      expect(pane[:background_subagents]).to eq([{agent_id: nil}])
    end

    it "binds an id to the one unnamed running sub-agent" do
      apply("subagent_start")
      apply("tool_start", "tool" => "Bash", "agent_id" => "a1")

      expect(pane[:agents].first[:agent_id]).to eq("a1")
    end

    it "closes the named sub-agent on its stop, else the oldest" do
      apply("subagent_start", "subagent_id" => "a1")
      apply("subagent_start", "subagent_id" => "a2")
      apply("subagent_stop", {"agent_id" => "a2"}, now + 5)

      expect(pane[:agents].map { |a| [a[:agent_id], a[:state], a[:ended_at]] })
        .to eq([["a1", "running", nil], ["a2", "done", now + 5]])
      expect(pane[:background_subagents]).to eq([{agent_id: "a1"}])
    end

    it "ends running sub-agents on a main Stop but keeps them in the background" do
      apply("subagent_start", "subagent_id" => "a1")
      apply("stop")

      expect(pane[:agents].first[:state]).to eq("done")
      expect(pane[:background_subagents]).to eq([{agent_id: "a1"}])
    end

    it "forgets background sub-agents on a session start" do
      apply("subagent_start", "subagent_id" => "a1")
      apply("session_start")

      expect(pane[:background_subagents]).to be_empty
    end
  end

  describe "proof that a turn is not hung" do
    %w[user_prompt tool_start tool_use notification permission_request subagent_stop stop session_start session_end turn_failed].each do |name|
      it "is a #{name} event, which drops the mark and the count" do
        pane.merge!(turn_stuck: {at: now - 60}, silent_seconds: 1860, first_clear: {at: now - 5, digest: "d"})

        apply(name)

        expect(pane[:unstuck_at]).to eq(now)
        expect(pane.keys).not_to include(:turn_stuck, :silent_seconds, :first_clear)
      end
    end
  end

  describe ".clear_waiting" do
    it "ends every wait, the waiting agents' requests and the alerted marks" do
      pane[:waits] = {"a1" => {since: now}}
      pane[:permission_requests] = {"a1" => {tool: "Bash"}, "a2" => {tool: "Edit"}}
      pane[:alerted_waits] = {nil => now}

      described_class.clear_waiting(pane)

      expect(pane).to include(waits: {}, permission_requests: {"a2" => {tool: "Edit"}})
      expect(pane).not_to include(:alerted_waits)
    end
  end

  describe ".resumed_wait" do
    it "starts a new wait now" do
      expect(described_class.resumed_wait(pane, "screen", now: now)).to eq(since: now)
    end

    it "takes the alerted mark of a wait carried over" do
      pane[:alerted_waits] = {"screen" => now - 30}

      expect(described_class.resumed_wait(pane, "screen", now: now)).to eq(since: now - 30, alerted: true)
      expect(pane[:alerted_waits]).to be_empty
    end
  end
end
