require "spec_helper"

RSpec.describe Workspace::LockHolder do
  let(:process_tree) { instance_double(Workspace::ProcessTree) }
  let(:snapshot) { instance_double(Workspace::ProcessTree::Snapshot) }
  let(:provider) { Workspace::AgentProvider.find("claude") }
  let(:env) { {} }
  let(:tmux) { instance_double(Workspace::Tmux) }

  subject(:holder) { described_class.new(process_tree: process_tree, providers: [provider], env: env, tmux: tmux) }

  before { allow(process_tree).to receive(:snapshot).and_return(snapshot) }

  describe "#initialize" do
    it "raises when two providers share an executable, rather than silently overwriting its markers" do
      duplicate = Workspace::AgentProvider.new(key: "claude2", label: "Claude Code 2", executable: "claude")

      expect { described_class.new(process_tree: process_tree, providers: [provider, duplicate], env: env) }
        .to raise_error(Workspace::Error, /duplicate agent provider executable.*claude/)
    end
  end

  describe "#current" do
    context "inside tmux" do
      let(:env) { {"TMUX_PANE" => "%12"} }

      it "falls back to walking down from the pane's process when no ancestor is an agent" do
        allow(snapshot).to receive(:find_ancestor).and_return(nil)
        allow(tmux).to receive(:pane_pid).with("%12").and_return(4200)
        allow(snapshot).to receive(:find_descendant)
          .with(4200, ["claude"], exclude: {"claude" => provider.background_markers}, include_root: true, exact_only: [])
          .and_return({pid: 4411, ppid: 4200, lstart: "Sat Sep 26 09:12:03 2026", command: "claude", args: "claude"})

        result = holder.current

        expect(result).to eq(kind: "agent", pid: 4411, started: "Sat Sep 26 09:12:03 2026", pane: "%12", worktree: Dir.pwd)
      end

      it "prefers the nearest agent ancestor without asking tmux for the pane" do
        allow(tmux).to receive(:pane_pid)
        allow(snapshot).to receive(:find_ancestor)
          .with(Process.pid, ["claude"], exclude: {"claude" => provider.background_markers}, exact_only: [])
          .and_return({pid: 999, ppid: 1, lstart: "start-999", command: "claude", args: "claude"})

        expect(holder.current).to include(pid: 999, started: "start-999")
        expect(tmux).not_to have_received(:pane_pid)
      end
    end

    context "outside tmux" do
      let(:env) { {} }

      it "walks ancestors to find the nearest matching agent process" do
        allow(snapshot).to receive(:find_ancestor)
          .with(Process.pid, ["claude"], exclude: {"claude" => provider.background_markers}, exact_only: [])
          .and_return({pid: 555, ppid: 1, lstart: "start-555", command: "claude", args: "claude"})

        result = holder.current

        expect(result).to eq(kind: "agent", pid: 555, started: "start-555", pane: nil, worktree: Dir.pwd)
      end

      it "returns nil when no agent process can be found" do
        allow(snapshot).to receive(:find_ancestor).and_return(nil)

        expect(holder.current).to be_nil
      end
    end
  end

  describe "#current with the default provider registry" do
    subject(:holder) { described_class.new(process_tree: process_tree, env: env, tmux: tmux) }

    let(:env) { {} }
    let(:snapshot) { Workspace::ProcessTree::Snapshot.new(processes) }

    def process(pid, ppid, args)
      {pid: pid, ppid: ppid, lstart: "start-#{pid}", command: args.split.first, args: args}
    end

    context "when the calling agent is not Claude Code" do
      let(:processes) do
        [
          process(1, 0, "launchd"),
          process(700, 1, "codex"),
          process(701, 700, "/bin/zsh -c workspace lock"),
          process(Process.pid, 701, "ruby bin/workspace lock")
        ]
      end

      it "resolves to that agent's process" do
        expect(holder.current).to include(pid: 700, started: "start-700")
      end
    end

    context "when the calling agent is Claude Code" do
      let(:processes) do
        [
          process(1, 0, "launchd"),
          process(800, 1, "claude"),
          process(801, 800, "claude daemon run"),
          process(Process.pid, 800, "ruby bin/workspace lock")
        ]
      end

      it "still resolves to the claude process, skipping its background helpers" do
        expect(holder.current).to include(pid: 800, started: "start-800")
      end
    end

    context "when an unrelated tool lives under a /pi/ path segment" do
      let(:processes) do
        [
          process(1, 0, "launchd"),
          process(900, 1, "/opt/pi/bin/tool --flag"),
          process(Process.pid, 900, "ruby bin/workspace lock")
        ]
      end

      it "does not mistake it for the pi provider" do
        expect(holder.current).to be_nil
      end
    end

    context "when a second agent was launched from inside another in the same pane" do
      let(:env) { {"TMUX_PANE" => "%12"} }
      let(:processes) do
        [
          process(1, 0, "launchd"),
          process(4200, 1, "-zsh"),
          process(4300, 4200, "claude"),
          process(4350, 4300, "/bin/zsh -c codex"),
          process(4400, 4350, "codex"),
          process(Process.pid, 4400, "ruby bin/workspace lock")
        ]
      end

      before do
        allow(tmux).to receive(:pane_pid).with("%12").and_return(4200)
      end

      it "resolves to the nearest agent above the caller, not the outermost one in the pane" do
        expect(holder.current).to include(pid: 4400, started: "start-4400", pane: "%12")
      end
    end

    context "when the caller has no agent ancestor inside tmux" do
      let(:env) { {"TMUX_PANE" => "%12"} }
      let(:processes) do
        [
          process(1, 0, "launchd"),
          process(4200, 1, "-zsh"),
          process(4300, 4200, "claude"),
          process(Process.pid, 1, "ruby bin/workspace lock")
        ]
      end

      before do
        allow(tmux).to receive(:pane_pid).with("%12").and_return(4200)
      end

      it "falls back to the agent running in the pane" do
        expect(holder.current).to include(pid: 4300, started: "start-4300")
      end
    end
  end

  describe "#ancestor_agent" do
    let(:env) { {"TMUX_PANE" => "%12"} }

    it "returns the nearest agent ancestor" do
      process = {pid: 4411, ppid: 4200, lstart: "Sat Sep 26 09:12:03 2026", command: "claude", args: "claude"}
      allow(snapshot).to receive(:find_ancestor)
        .with(Process.pid, ["claude"], exclude: {"claude" => provider.background_markers}, exact_only: [])
        .and_return(process)

      expect(holder.ancestor_agent).to eq(process)
    end

    it "does not fall back to the pane's process when no ancestor is an agent" do
      allow(snapshot).to receive(:find_ancestor).and_return(nil)
      allow(tmux).to receive(:pane_pid)

      expect(holder.ancestor_agent).to be_nil
      expect(tmux).not_to have_received(:pane_pid)
    end

    it "lets a process table error reach the caller" do
      allow(process_tree).to receive(:snapshot).and_raise(Workspace::Error, "ps timed out")

      expect { holder.ancestor_agent }.to raise_error(Workspace::Error, /ps timed out/)
    end
  end

  describe "#start_time" do
    it "returns the process's lstart" do
      allow(snapshot).to receive(:find).with(123).and_return({pid: 123, lstart: "start-123"})

      expect(holder.start_time(123)).to eq("start-123")
    end

    it "returns nil for an unknown pid" do
      allow(snapshot).to receive(:find).with(123).and_return(nil)

      expect(holder.start_time(123)).to be_nil
    end
  end

  describe "#run_alive?" do
    it "counts every run as alive without a run liveness checker" do
      expect(holder.run_alive?("wr_1")).to be true
    end

    it "asks its run liveness checker" do
      runs = instance_double(Workspace::RunLiveness)
      allow(runs).to receive(:alive?).with("wr_1").and_return(false)
      allow(runs).to receive(:alive?).with("wr_2").and_return(true)
      with_runs = described_class.new(process_tree: process_tree, run_liveness: runs)

      expect(with_runs.run_alive?("wr_1")).to be false
      expect(with_runs.run_alive?("wr_2")).to be true
    end

    it "lets an unreadable run state raise, so the lock store counts the run as alive" do
      runs = instance_double(Workspace::RunLiveness)
      allow(runs).to receive(:alive?).and_raise(Workspace::Error, "could not read")

      expect { described_class.new(process_tree: process_tree, run_liveness: runs).run_alive?("wr_1") }.to raise_error(Workspace::Error)
    end
  end

  describe "#holder_alive?" do
    it "matches the start time when one was recorded" do
      allow(snapshot).to receive(:find).with(100).and_return({pid: 100, lstart: "different-start"})

      expect(holder.holder_alive?(pid: 100, started: "start-100")).to be false
    end

    it "takes a running pid as alive when no start time was recorded, and a gone one as dead" do
      allow(snapshot).to receive(:find).with(100).and_return({pid: 100, lstart: "start-100"})
      allow(snapshot).to receive(:find).with(101).and_return(nil)

      expect(holder.holder_alive?(pid: 100, started: nil)).to be true
      expect(holder.holder_alive?(pid: 101, started: nil)).to be false
      expect(holder.holder_alive?(pid: nil, started: nil)).to be false
    end
  end

  describe "#alive?" do
    it "is true when the pid is running with a matching start time" do
      allow(snapshot).to receive(:find).with(100).and_return({pid: 100, lstart: "start-100"})

      expect(holder.alive?(pid: 100, started: "start-100")).to be true
    end

    it "is false when the pid is not running" do
      allow(snapshot).to receive(:find).with(100).and_return(nil)

      expect(holder.alive?(pid: 100, started: "start-100")).to be false
    end

    it "is false when the pid was reused (start time no longer matches)" do
      allow(snapshot).to receive(:find).with(100).and_return({pid: 100, lstart: "different-start"})

      expect(holder.alive?(pid: 100, started: "start-100")).to be false
    end

    it "is false for a nil pid" do
      expect(holder.alive?(pid: nil, started: "start-100")).to be false
    end

    it "raises when the process table cannot be read" do
      allow(process_tree).to receive(:snapshot).and_raise(Workspace::Error, "ps failed")

      expect { holder.alive?(pid: 100, started: "start-100") }.to raise_error(Workspace::Error)
    end
  end

  describe "#within_snapshot" do
    it "answers every check inside the block from one snapshot" do
      allow(snapshot).to receive(:find).and_return({pid: 100, lstart: "start-100"})

      holder.within_snapshot do
        holder.alive?(pid: 100, started: "start-100")
        holder.alive?(pid: 100, started: "start-100")
        holder.start_time(100)
      end

      expect(process_tree).to have_received(:snapshot).once
    end

    it "takes a fresh snapshot for each check outside a block" do
      allow(snapshot).to receive(:find).and_return(nil)

      holder.alive?(pid: 100, started: "start-100")
      holder.alive?(pid: 100, started: "start-100")

      expect(process_tree).to have_received(:snapshot).twice
    end

    it "does not retry a failed snapshot within the block" do
      allow(process_tree).to receive(:snapshot).and_raise(Workspace::Error, "ps failed")

      holder.within_snapshot do
        2.times { expect { holder.alive?(pid: 100, started: "s") }.to raise_error(Workspace::Error) }
      end

      expect(process_tree).to have_received(:snapshot).once
    end
  end
end
