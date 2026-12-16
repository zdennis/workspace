require "spec_helper"

RSpec.describe Workspace::UnmanagedAgents do
  let(:session_names) { ["managed-ws", "growth-engine-wt-puffins-1911"] }
  let(:detail) { {id: "%12", window: 1, index: 0, pid: 500, command: "claude", cwd: "/code/growth-engine"} }
  let(:detector) { double("detector", call: {provider: "claude", pid: 501}) }
  let(:session_workspace) { double("session_workspace") }
  let(:resume_command) do
    Workspace::AgentResumeCommand.new(tmuxinator_report: instance_double(Workspace::TmuxinatorReport))
  end
  let(:agents) do
    described_class.new(sessions: -> { session_names },
      pane_details: ->(session) { (session == "managed-ws") ? [] : [detail] },
      session_workspace: session_workspace, detector: detector,
      process_tree: instance_double(Workspace::ProcessTree, snapshot: Object.new),
      resume_command: resume_command)
  end

  before do
    allow(session_workspace).to receive(:call).with("managed-ws").and_return("managed.ws")
    allow(session_workspace).to receive(:call).with("growth-engine-wt-puffins-1911").and_return(nil)
  end

  it "shows the agents of raw tmux sessions only" do
    rows = agents.call
    expect(rows.length).to eq(1)
    expect(rows[0]).to include("session" => "growth-engine-wt-puffins-1911", "pane_id" => "%12", "kind" => "claude",
      "state" => nil, "mode" => nil, "session_id" => nil, "restartable" => false, "unmanaged" => true)
  end

  it "shows the continue command the pane would need, read-only" do
    expect(agents.call[0]["restart_command"]).to eq("cd -- /code/growth-engine && CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude --continue")
  end

  it "leaves a session its daemon owns out" do
    allow(session_workspace).to receive(:call).with("growth-engine-wt-puffins-1911").and_return("growth.engine")
    expect(agents.call).to be_empty
  end

  it "leaves a pane that runs no coding agent out" do
    allow(detector).to receive(:call).and_return(nil)
    expect(agents.call).to be_empty
  end

  it "orders rows by session, window and index" do
    second = detail.merge(id: "%13", window: 1, index: 1)
    agents_two = described_class.new(sessions: -> { session_names.reverse },
      pane_details: ->(session) { (session == "managed-ws") ? [] : [second, detail] },
      session_workspace: session_workspace, detector: detector,
      process_tree: instance_double(Workspace::ProcessTree, snapshot: Object.new))
    expect(agents_two.call.map { |row| row["pane_id"] }).to eq(["%12", "%13"])
  end
end
