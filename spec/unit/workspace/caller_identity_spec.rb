require "spec_helper"

RSpec.describe Workspace::CallerIdentity do
  let(:lock_holder) { instance_double(Workspace::LockHolder) }
  let(:ledger) { instance_double(Workspace::SessionLedger) }
  let(:tmux) { instance_double(Workspace::Tmux) }
  let(:env) { {"TMUX_PANE" => "%7"} }
  let(:claude) { {pid: 10, lstart: "Mon Dec 14 09:00:00 2026", command: "claude", args: "/usr/local/bin/claude --resume"} }

  subject(:identity) { described_class.new(lock_holder: lock_holder, session_ledger: ledger, tmux: tmux, env: env) }

  it "is an agent with its kind, pane and open session when an ancestor is an agent" do
    allow(lock_holder).to receive(:ancestor_agent).and_return(claude)
    allow(tmux).to receive(:server_pid_for_pane).with("%7").and_return(555)
    allow(ledger).to receive(:open_session_for).with(pane_id: "%7", tmux_server: 555).and_return("sess-1")

    result = identity.current

    expect(result.actor).to eq("agent")
    expect(result.via).to eq("kind" => "claude", "pane" => "%7", "session" => "sess-1")
    expect(result).to be_frozen
  end

  it "names an unknown session nil" do
    allow(lock_holder).to receive(:ancestor_agent).and_return(claude)
    allow(tmux).to receive(:server_pid_for_pane).and_return(555)
    allow(ledger).to receive(:open_session_for).and_return(nil)

    expect(identity.current.via).to eq("kind" => "claude", "pane" => "%7", "session" => nil)
  end

  it "names the session nil, not a failure, when the lookup raises" do
    allow(lock_holder).to receive(:ancestor_agent).and_return(claude)
    allow(tmux).to receive(:server_pid_for_pane).and_raise(Workspace::Error, "tmux gone")

    expect(identity.current.via).to eq("kind" => "claude", "pane" => "%7", "session" => nil)
  end

  it "has no pane and no session outside tmux" do
    allow(lock_holder).to receive(:ancestor_agent).and_return(claude)

    expect(described_class.new(lock_holder: lock_holder, session_ledger: ledger, tmux: tmux, env: {}).current.via)
      .to eq("kind" => "claude", "pane" => nil, "session" => nil)
  end

  it "has no pane when TMUX_PANE is empty" do
    allow(lock_holder).to receive(:ancestor_agent).and_return(claude)

    expect(described_class.new(lock_holder: lock_holder, session_ledger: ledger, tmux: tmux, env: {"TMUX_PANE" => ""}).current.via)
      .to eq("kind" => "claude", "pane" => nil, "session" => nil)
  end

  it "reads the kind of a codex ancestor from its command" do
    allow(lock_holder).to receive(:ancestor_agent).and_return({pid: 11, lstart: "x", command: "codex", args: "codex"})
    allow(tmux).to receive(:server_pid_for_pane)
    allow(ledger).to receive(:open_session_for)

    expect(identity.current.via["kind"]).to eq("codex")
  end

  it "is a person with no via when no ancestor is an agent" do
    allow(lock_holder).to receive(:ancestor_agent).and_return(nil)

    expect(identity.current).to have_attributes(actor: "person", via: nil)
  end

  it "is a person with no via when the process table cannot be read" do
    allow(lock_holder).to receive(:ancestor_agent).and_raise(Workspace::Error, "ps timed out")

    expect(identity.current).to have_attributes(actor: "person", via: nil)
  end

  it "is a person with no via when ps cannot run" do
    allow(lock_holder).to receive(:ancestor_agent).and_raise(Errno::ENOENT)

    expect(identity.current).to have_attributes(actor: "person", via: nil)
  end

  it "resolves once per instance" do
    allow(lock_holder).to receive(:ancestor_agent).and_return(nil)

    2.times { identity.current }

    expect(lock_holder).to have_received(:ancestor_agent).once
  end

  describe Workspace::CallerIdentity::Person do
    it "always answers a person" do
      expect(described_class.new.current).to have_attributes(actor: "person", via: nil)
    end
  end
end
