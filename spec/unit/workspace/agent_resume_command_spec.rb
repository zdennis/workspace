require "spec_helper"

RSpec.describe Workspace::AgentResumeCommand do
  let(:id) { "123e4567-e89b-12d3-a456-426614174000" }
  let(:panes) { [{"kind" => "claude", "flags" => ["--dangerously-skip-permissions", "--model", "opus"]}] }
  let(:report) { instance_double(Workspace::TmuxinatorReport, show: {"windows" => [{"panes" => panes}]}) }
  let(:agent_commands) { nil }
  let(:command) { described_class.new(tmuxinator_report: report, agent_commands: agent_commands) }

  describe "#flags_for" do
    it "keeps only the carried flags of the claude pane" do
      expect(command.flags_for("ws")).to eq(["--dangerously-skip-permissions"])
    end

    it "answers an empty list when the pane has none" do
      allow(report).to receive(:show).and_return({"windows" => [{"panes" => [{"kind" => "shell"}]}]})
      expect(command.flags_for("ws")).to eq([])
    end

    it "answers nil when the config can't be read" do
      allow(report).to receive(:show).and_raise(Workspace::Error, "no config")
      expect(command.flags_for("ws")).to be_nil
    end
  end

  describe ".carried_flags" do
    let(:flag) { "--dangerously-skip-permissions" }

    it "keeps the carried flags of a process's args" do
      expect(described_class.carried_flags("claude #{flag}")).to eq([flag])
      expect(described_class.carried_flags("/Users/z/.local/bin/claude --model opus #{flag} --resume id")).to eq([flag])
    end

    it "answers an empty list for a plain agent, and for flags that only look alike" do
      expect(described_class.carried_flags("claude")).to eq([])
      expect(described_class.carried_flags("claude --model opus")).to eq([])
      expect(described_class.carried_flags("claude --allow-dangerously-skip-permissions")).to eq([])
    end

    it "doesn't take a prompt's words for flags" do
      expect(described_class.carried_flags("claude why does #{flag} fail")).to eq([])
      expect(described_class.carried_flags("claude --model opus fix #{flag} handling")).to eq([])
      expect(described_class.carried_flags("claude -- #{flag}")).to eq([])
      expect(described_class.carried_flags("claude --verbose why #{flag}")).to eq([])
      expect(described_class.carried_flags("claude --allowedTools Bash #{flag}")).to eq([flag])
      expect(described_class.carried_flags("claude --continue fix #{flag}")).to eq([])
    end

    it "lets only a named option take a bare word as its value" do
      expect(described_class.carried_flags("claude -r abc #{flag}")).to eq([flag])
      expect(described_class.carried_flags("claude --session-id abc --settings s.json #{flag}")).to eq([flag])
      expect(described_class.carried_flags("claude --model=opus why #{flag}")).to eq([])
    end

    it "reads a flag past a second value of a multi-value option as absent" do
      expect(described_class.carried_flags("claude --mcp-config a.json #{flag}")).to eq([flag])
      expect(described_class.carried_flags("claude --mcp-config a.json b.json #{flag}")).to eq([])
    end

    it "takes an apostrophe in a prompt without raising" do
      expect(described_class.carried_flags("claude #{flag} don't stop")).to eq([flag])
    end

    it "answers nil when ps gave no arguments" do
      expect(described_class.carried_flags("")).to be_nil
      expect(described_class.carried_flags(nil)).to be_nil
      expect(described_class.carried_flags("(claude)")).to be_nil
    end
  end

  describe "#call" do
    def line(**overrides)
      command.call(workspace: "ws", cwd: "/work/ws", session_id: id, flags: [], **overrides)
    end

    it "changes into the directory and resumes the session" do
      expect(line).to eq("cd -- /work/ws && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --resume #{id}")
    end

    it "keeps the flags before --resume" do
      expect(line(flags: ["--dangerously-skip-permissions"])).to eq("cd -- /work/ws && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --dangerously-skip-permissions --resume #{id}")
    end

    it "quotes an odd directory" do
      expect(line(cwd: "/work/my dir/$x")).to eq("cd -- /work/my\\ dir/\\$x && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --resume #{id}")
    end

    it "uses the configured command" do
      agent_commands = instance_double(Workspace::AgentCommands)
      allow(agent_commands).to receive(:command_for).with("ws", "claude").and_return("claude-dev")
      command = described_class.new(tmuxinator_report: report, agent_commands: agent_commands)
      expect(command.call(workspace: "ws", cwd: "/w", session_id: id, flags: [])).to eq("cd -- /w && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev --resume #{id}")
    end

    it "answers nil for a session id that isn't one in explicit resume mode" do
      expect(line(session_id: "latest", mode: :resume)).to be_nil
      expect(line(session_id: nil, mode: :resume)).to be_nil
    end

    it "answers nil when the flags could not be read" do
      expect(line(flags: nil)).to be_nil
    end

    it "continues with no session id when the mode says so" do
      expect(line(mode: :continue, flags: [])).to eq("cd -- /work/ws && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --continue")
      expect(line(mode: :continue, session_id: "not-an-id", flags: [])).to eq("cd -- /work/ws && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --continue")
    end

    it "keeps the flags before --continue" do
      expect(line(mode: :continue, flags: ["--dangerously-skip-permissions"])).to eq("cd -- /work/ws && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --dangerously-skip-permissions --continue")
    end

    it "refuses continue mode too when the flags could not be read" do
      expect(line(mode: :continue, flags: nil)).to be_nil
    end

    it "infers resume from a real session id and continue from anything else" do
      expect(line).to eq("cd -- /work/ws && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --resume #{id}")
      expect(line(session_id: nil, flags: [])).to eq("cd -- /work/ws && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --continue")
    end

    it "answers nil for an unknown kind" do
      expect(line(kind: "opencode", flags: [])).to be_nil
    end

    it "carries the prompt-suggestion value the reader holds, and false without one" do
      expect(line).to eq("cd -- /work/ws && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --resume #{id}")

      reader = Workspace::ClaudePromptSuggestionConfig.allocate
      allow(reader).to receive(:enabled?).with("ws").and_return(true)
      enabled = described_class.new(tmuxinator_report: report, agent_commands: agent_commands, prompt_suggestion: reader)
      expect(enabled.call(workspace: "ws", cwd: "/work/ws", session_id: id, flags: [])).to eq("cd -- /work/ws && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=true claude --resume #{id}")
    end
  end

  describe "#call with kind codex" do
    def codex_line(**overrides)
      command.call(workspace: "ws", cwd: "/work/ws", kind: "codex", flags: [], **overrides)
    end

    it "resumes the session by id" do
      expect(codex_line(session_id: id, mode: :resume)).to eq("cd -- /work/ws && codex resume #{id}")
    end

    it "falls back to --last without a session id" do
      expect(codex_line(mode: :resume)).to eq("cd -- /work/ws && codex resume --last")
      expect(codex_line(mode: :continue)).to eq("cd -- /work/ws && codex resume --last")
    end

    it "treats a session id that isn't one as no session id" do
      expect(codex_line(session_id: "latest", mode: :resume)).to eq("cd -- /work/ws && codex resume --last")
    end

    it "never carries the prompt-suggestion prefix" do
      reader = Workspace::ClaudePromptSuggestionConfig.allocate
      allow(reader).to receive(:enabled?).with("ws").and_return(true)
      enabled = described_class.new(tmuxinator_report: report, agent_commands: agent_commands, prompt_suggestion: reader)
      expect(enabled.call(workspace: "ws", cwd: "/work/ws", kind: "codex", session_id: id, mode: :resume, flags: [])).to eq("cd -- /work/ws && codex resume #{id}")
    end

    it "uses the configured command and carries no flags" do
      agent_commands = instance_double(Workspace::AgentCommands)
      allow(agent_commands).to receive(:command_for).with("ws", "codex").and_return("codex-dev")
      command = described_class.new(tmuxinator_report: report, agent_commands: agent_commands)
      expect(command.call(workspace: "ws", cwd: "/w", kind: "codex", session_id: id, mode: :resume, flags: ["--dangerously-skip-permissions"])).to eq("cd -- /w && codex-dev resume #{id}")
    end
  end
end
