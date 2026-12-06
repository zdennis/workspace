require "spec_helper"

RSpec.describe Workspace::Commands::Ai do
  let(:session_id) { "123e4567-e89b-12d3-a456-426614174000" }
  let(:claude_row) do
    {"pane_id" => "%5", "window" => 0, "index" => 1, "kind" => "claude", "label" => "Claude Code", "state" => "done",
     "cwd" => "/work", "session_id" => session_id}
  end
  let(:codex_row) do
    {"pane_id" => "%7", "window" => 0, "index" => 2, "kind" => "codex", "label" => "Codex", "state" => "working",
     "cwd" => "/work", "session_id" => nil}
  end
  let(:shell_row) do
    {"pane_id" => "%8", "window" => 0, "index" => 3, "kind" => "shell", "state" => "idle"}
  end
  let(:snapshot) { {"workspace" => "ws", "panes" => [claude_row, codex_row, shell_row]} }
  let(:snapshot_client) { double("snapshot_client", fetch: snapshot) }
  let(:restart_reply) {
    {"ok" => true, "status" => "restarted", "pane" => "0.1", "kind" => "claude", "mode" => "resume",
     "session_before" => session_id, "session_after" => session_id}
  }
  let(:message_client) { double("message_client", call: restart_reply) }
  let(:report) { instance_double(Workspace::TmuxinatorReport, show: {"windows" => [{"panes" => [{"kind" => "claude", "flags" => []}]}]}) }
  let(:output) { StringIO.new }
  let(:unmanaged) { nil }
  let(:ai) do
    Workspace::Commands::Ai.new(message_client: message_client, snapshot_client: snapshot_client,
      resume_command: Workspace::AgentResumeCommand.new(tmuxinator_report: report),
      unmanaged_agents: unmanaged, output: output)
  end

  describe "#list" do
    it "appends the raw-tmux-session agents read-only, marked not restartable" do
      unmanaged = double("unmanaged", call: [{"session" => "growth-engine-wt-puffins-1911", "pane" => "1.0",
                                              "pane_id" => "%12", "kind" => "claude", "label" => "Claude Code", "state" => nil, "session_id" => nil,
                                              "restartable" => false, "mode" => nil, "restart_command" => "cd -- /code && claude --continue", "unmanaged" => true}])
      pane_ai = Workspace::Commands::Ai.new(message_client: message_client, snapshot_client: snapshot_client,
        resume_command: Workspace::AgentResumeCommand.new(tmuxinator_report: report),
        unmanaged_agents: unmanaged, output: output)
      rows = pane_ai.list(name: "ws", json: true)[:results]
      expect(rows.map { |row| row["unmanaged"] }).to eq([false, false, true])
      expect(rows[2]).to include("restartable" => false, "state" => nil, "pane_id" => "%12")
    end
    it "reports every AI pane with its would-be restart command" do
      result = ai.list(name: "ws", json: true)
      expect(result[:exit_code]).to eq(0)
      expect(result[:results].map { |row| row["pane_id"] }).to eq(["%5", "%7"])
      claude, codex = result[:results]
      expect(claude).to include("restartable" => true, "mode" => "resume", "state" => "done")
      expect(claude["restart_command"]).to eq("cd -- /work && claude --resume #{session_id}")
      expect(codex).to include("restartable" => true, "mode" => "continue", "state" => "working")
      expect(codex["restart_command"]).to eq("cd -- /work && codex resume --last")
    end

    it "marks a kind that can't be restarted, and shows no command for it" do
      snapshot["panes"] = [claude_row.merge("kind" => "opencode")]
      row = ai.list(name: "ws", json: true)[:results].first
      expect(row).to include("restartable" => false, "restart_command" => nil)
    end

    it "shows no command when the flags can't be read from the config" do
      allow(report).to receive(:show).and_raise(Workspace::Error, "no config")
      row = ai.list(name: "ws", json: true)[:results].first
      expect(row["restart_command"]).to be_nil
    end

    it "reports one pane when --pane names it" do
      result = ai.list(name: "ws", pane: "%7", json: true)
      expect(result[:results].map { |row| row["pane_id"] }).to eq(["%7"])
    end

    it "refuses a pane that runs no coding agent" do
      expect { ai.list(name: "ws", pane: "0.3", json: true) }
        .to raise_error(Workspace::Error, /runs a coding agent/) { |e| expect(e.code).to eq("no_such_pane") }
    end

    it "refuses a workspace with no daemon" do
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("gone", reason: :no_daemon))
      expect { ai.list(name: "ws") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("no_daemon") }
    end

    it "prints one line per pane without --json" do
      ai.list(name: "ws")
      lines = output.string.lines.map(&:chomp)
      expect(lines.first).to eq("pane 0.1 (%5): claude, done — restart: cd -- /work && claude --resume #{session_id}")
      expect(lines).to contain_exactly(a_string_starting_with("pane 0.1"), a_string_starting_with("pane 0.2"))
    end
  end

  describe "#status" do
    it "reports the same rows list does" do
      expect(ai.status(name: "ws", json: true)[:results].length).to eq(2)
    end
  end

  describe "#restart" do
    it "targets the first restartable pane in the snapshot's own order by default" do
      # An unrestartable pane ahead of the restartable one is passed over,
      # not just skipped because it happens to come second.
      snapshot["panes"] = [claude_row.merge("pane_id" => "%4", "index" => 0, "kind" => "opencode"), claude_row]
      expect(message_client).to receive(:call).with("ws", a_hash_including("pane" => "%5"))
      expect(ai.restart(name: "ws")[:exit_code]).to eq(0)
    end

    it "passes --pane, --force, --resume, --wait and --timeout through" do
      expect(message_client).to receive(:call).with("ws", a_hash_including("pane" => "%7", "force" => true,
        "resume" => session_id, "wait" => true, "timeout" => 30))
      ai.restart(name: "ws", pane: "%7", force: true, resume: session_id, wait: true, timeout: 30)
    end

    it "refuses a workspace with no restartable pane before sending anything" do
      snapshot["panes"] = [shell_row]
      expect { ai.restart(name: "ws") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("no_agent_pane") }
    end

    it "raises the daemon's refusal with its code and the --force retry hint" do
      allow(message_client).to receive(:call).and_return({"ok" => false, "error" => "pane_has_draft",
        "message" => "pane 0.1's input box holds a draft", "pane" => "0.1"})
      expect { ai.restart(name: "ws") }.to raise_error(Workspace::Error, /draft/) do |e|
        expect(e.code).to eq("pane_has_draft")
        expect(e.retry).to eq({"flags" => ["--force"], "destructive" => true})
      end
    end

    it "names the stale daemon behind an unknown_type reply instead of showing an empty error" do
      allow(message_client).to receive(:call).and_return({"ok" => false, "error" => "unknown_type"})
      expect { ai.restart(name: "ws") }.to raise_error(Workspace::Error, /predates ai restart.*agentd restart ws/m) do |e|
        expect(e.code).to eq("unknown_type")
        expect(e.message).not_to be_empty
      end
    end

    it "falls back to the daemon's error code when a refusal carries no message or fix" do
      allow(message_client).to receive(:call).and_return({"ok" => false, "error" => "relaunch_failed"})
      expect { ai.restart(name: "ws") }.to raise_error(Workspace::Error, /relaunch_failed/)
    end

    it "carries the relaunch failure's details, with the line to type by hand" do
      allow(message_client).to receive(:call).and_return({"ok" => false, "error" => "relaunch_failed",
        "message" => "the agent was stopped but no ready agent appeared", "pane" => "0.1",
        "stopped" => true, "relaunched" => false,
        "details" => {"stopped" => true, "relaunched" => false, "typed" => true, "command" => "cd -- /work && claude --continue"}})
      expect { ai.restart(name: "ws", json: true) }.to raise_error(Workspace::Error, /stopped but no ready agent/) do |e|
        expect(e.code).to eq("relaunch_failed")
        expect(e.details).to include("command" => "cd -- /work && claude --continue", "stopped" => true)
      end
    end

    it "surfaces the daemon's warning on the row and in the text" do
      allow(message_client).to receive(:call).and_return(restart_reply.merge("warning" => "codex has no draft check",
        "warning_code" => "unsupported_agent"))
      result = ai.restart(name: "ws", json: true)
      expect(result[:row]["warning"]).to eq("codex has no draft check")
      expect(result[:row]["warning_code"]).to eq("unsupported_agent")
      ai.restart(name: "ws")
      expect(output.string).to include("Warning: codex has no draft check")
    end

    it "raises the refusal in --json mode too, for the rescue funnel to envelope" do
      allow(message_client).to receive(:call).and_return({"ok" => false, "error" => "pane_has_draft",
        "message" => "pane 0.1's input box holds a draft", "pane" => "0.1"})
      expect { ai.restart(name: "ws", json: true) }.to raise_error(Workspace::Error, /draft/) { |e|
        expect(e.code).to eq("pane_has_draft")
      }
      expect(output.string).to be_empty
    end

    it "reports a started restart and its outcome row" do
      allow(message_client).to receive(:call).and_return({"ok" => true, "status" => "started", "pane" => "0.1"})
      result = ai.restart(name: "ws", json: true)
      expect(result[:exit_code]).to eq(0)
      expect(result[:row]).to include("outcome" => "started", "pane_id" => "%5")
    end

    it "reports the outcome row of a waited restart" do
      result = ai.restart(name: "ws", wait: true, json: true)
      expect(result[:row]).to include("outcome" => "restarted", "kind" => "claude", "mode" => "resume")
    end

    it "prints what the daemon will do without --json" do
      allow(message_client).to receive(:call).and_return({"ok" => true, "status" => "started", "pane" => "0.1"})
      ai.restart(name: "ws")
      expect(output.string).to include("Restart started on pane 0.1 (%5)")
    end
  end
end
