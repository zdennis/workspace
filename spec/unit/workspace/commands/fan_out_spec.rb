RSpec.describe Workspace::Commands::FanOut do
  let(:names) { %w[myproject.worktree-a MyProject-b other web] }
  let(:alive) { names.to_h { |n| [n, true] } }
  let(:project_config) { instance_double(Workspace::ProjectConfig, available_projects: names) }
  let(:liveness) { instance_double(Workspace::Liveness) }
  let(:panes) { instance_double(Workspace::PaneDispatch) }
  let(:binder) { instance_double(Workspace::Commands::Binding, owning_run: nil) }
  let(:sender) { instance_double(Workspace::Commands::Send) }
  let(:command) { described_class.new(project_config: project_config, liveness: liveness, panes: panes, binder: binder, sender: sender) }

  before do
    allow(liveness).to receive(:call) { |candidates| alive.slice(*candidates) }
    allow(panes).to receive(:panes) { |name| [{"pane_id" => "%#{name.length}"}] }
    allow(panes).to receive(:main_pane) { |_name, rows, **| rows.first }
    allow(sender).to receive(:through_daemon).and_return({"delivered" => true, "submitted" => true})
  end

  def sent_to
    sent = []
    allow(sender).to receive(:through_daemon) { |name:, **| sent << name && {"delivered" => true} }
    yield
    sent
  end

  def outcomes(result)
    result[:results].to_h { |row| [row["workspace"], row["outcome"]] }
  end

  describe "selection" do
    it "matches case-insensitively by substring" do
      result = command.call(patterns: ["MYPROJECT"], body: "hi")
      expect(result[:results].map { |r| r["workspace"] }).to eq(%w[myproject.worktree-a MyProject-b])
    end

    it "unions several patterns" do
      result = command.call(patterns: %w[web other], body: "hi")
      expect(result[:results].map { |r| r["workspace"] }).to contain_exactly("web", "other")
    end

    it "selects every running workspace with no pattern" do
      result = command.call(patterns: [], body: "hi")
      expect(result[:results].size).to eq(4)
    end

    context "with a stopped workspace" do
      let(:alive) { names.to_h { |n| [n, n != "web"] } }

      it "leaves it out" do
        result = command.call(patterns: [], body: "hi")
        expect(result[:results].map { |r| r["workspace"] }).not_to include("web")
      end
    end

    context "with unknown liveness" do
      let(:alive) { names.to_h { |n| [n, (n == "web") ? nil : true] } }

      it "skips it without sending" do
        result = nil
        sent = sent_to { result = command.call(patterns: [], body: "hi") }
        expect(result[:results]).to include({"workspace" => "web", "outcome" => "skipped", "reason" => "unknown_liveness"})
        expect(sent).not_to include("web")
      end
    end

    context "when every match has unknown liveness" do
      let(:alive) { names.to_h { |n| [n, nil] } }

      it "skips them all without raising no_matching_workspaces, and fails because nothing was sent" do
        result = command.call(patterns: [], body: "hi")
        expect(result[:results].size).to eq(4)
        expect(result[:results]).to all(include("outcome" => "skipped", "reason" => "unknown_liveness"))
        expect(result).to include(status: "failed", exit_code: 1)
      end
    end

    it "ignores spaces around a pattern" do
      sent = sent_to { command.call(patterns: [" web "], body: "hi") }
      expect(sent).to include("web")
    end

    it "refuses a blank pattern instead of matching every workspace" do
      expect { command.call(patterns: ["web", "  "], body: "hi") }.to raise_error(Workspace::UsageError, /blank/)
      expect(liveness).not_to have_received(:call)
    end

    it "raises no_matching_workspaces when nothing matches" do
      expect { command.call(patterns: ["zzz"], body: "hi") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("no_matching_workspaces")
        expect(e.details).to eq("patterns" => ["zzz"])
      }
    end

    context "when every match is stopped" do
      let(:alive) { names.to_h { |n| [n, false] } }

      it "raises no_matching_workspaces" do
        expect { command.call(patterns: ["web"], body: "hi") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("no_matching_workspaces") }
      end
    end
  end

  describe "sending" do
    it "reports delivered and queued rows with exit 0" do
      allow(sender).to receive(:through_daemon).with(hash_including(name: "web")).and_return({"queued" => true, "id" => "q1", "position" => 2})
      result = command.call(patterns: %w[web other], body: "hi")

      expect(result[:results]).to include(
        {"workspace" => "web", "outcome" => "queued", "pane" => "%3", "id" => "q1", "position" => 2},
        {"workspace" => "other", "outcome" => "delivered", "pane" => "%5"}
      )
      expect(result).to include(exit_code: 0, status: "ok")
      expect(sender).to have_received(:through_daemon).with(name: "web", pane: "%3", body: "hi", when_idle: true, json: true)
    end

    it "skips the caller's own pane" do
      sent = sent_to do
        result = command.call(patterns: ["web"], body: "hi", self_pane: "%3")
        expect(result[:results]).to eq([{"workspace" => "web", "outcome" => "skipped", "reason" => "self", "pane" => "%3"}])
        expect(result).to include(status: "failed", exit_code: 1)
      end
      expect(sent).to be_empty
    end

    it "exits 0 when another pane got the message beside a skipped own pane" do
      result = command.call(patterns: %w[web other], body: "hi", self_pane: "%3")
      expect(outcomes(result)).to eq("web" => "skipped", "other" => "delivered")
      expect(result).to include(status: "ok", exit_code: 0)
    end

    context "with a run-owned pane" do
      before { allow(binder).to receive(:owning_run).with(pane: "%3").and_return("wr_1") }

      it "skips it with the run id" do
        sent = sent_to do
          result = command.call(patterns: ["web"], body: "hi")
          expect(result[:results]).to eq([{"workspace" => "web", "outcome" => "skipped", "reason" => "run_owned", "pane" => "%3", "run" => "wr_1"}])
        end
        expect(sent).to be_empty
      end

      it "sends with include_runs" do
        result = command.call(patterns: ["web"], body: "hi", include_runs: true)
        expect(outcomes(result)).to eq("web" => "delivered")
        expect(binder).not_to have_received(:owning_run)
      end
    end

    it "sends nothing on a dry run" do
      sent = sent_to do
        result = command.call(patterns: ["web"], body: "hi", dry_run: true)
        expect(result).to include(status: "dry_run", exit_code: 0)
        expect(result[:results]).to eq([{"workspace" => "web", "outcome" => "would_send", "pane" => "%3"}])
      end
      expect(sent).to be_empty
    end
  end

  describe "failures" do
    it "turns no_daemon and no_agent_pane into failed rows and keeps going" do
      allow(panes).to receive(:panes).with("other").and_raise(Workspace::Error.new("down", code: "no_daemon", details: {"workspace" => "other"}))
      allow(panes).to receive(:main_pane).with("web", anything, any_args).and_raise(Workspace::Error.new("none", code: "no_agent_pane"))
      result = command.call(patterns: %w[web other myproject.worktree-a], body: "hi")

      expect(outcomes(result)).to eq("web" => "failed", "other" => "failed", "myproject.worktree-a" => "delivered")
      other = result[:results].find { |r| r["workspace"] == "other" }
      expect(other).to include("code" => "no_daemon", "message" => "down", "details" => {"workspace" => "other"})
      expect(other).not_to have_key("maybe_delivered")
      expect(result).to include(status: "partial", exit_code: 3)
    end

    it "carries maybe_delivered through" do
      allow(sender).to receive(:through_daemon).with(hash_including(name: "web")).and_raise(
        Workspace::Error.new("slow", code: "connection_failed", details: {"maybe_delivered" => true})
      )
      allow(sender).to receive(:through_daemon).with(hash_including(name: "other")).and_raise(
        Workspace::Commands::Run::NotSubmittedError.new("unsure")
      )
      result = command.call(patterns: %w[web other], body: "hi")
      expect(result[:results]).to all(include("outcome" => "failed", "maybe_delivered" => true))
    end

    it "exits 1 when every row failed" do
      allow(sender).to receive(:through_daemon).and_raise(Workspace::Error.new("no", code: "no_daemon"))
      result = command.call(patterns: %w[web other], body: "hi")
      expect(result).to include(status: "failed", exit_code: 1)
    end

    it "does not count skipped rows as failures" do
      allow(binder).to receive(:owning_run).with(pane: "%3").and_return("wr_1")
      expect(command.call(patterns: %w[web other], body: "hi")).to include(status: "ok", exit_code: 0)
    end

    it "fails when every row was skipped, since nothing was sent" do
      allow(binder).to receive(:owning_run).and_return("wr_1")
      expect(command.call(patterns: ["web"], body: "hi")).to include(status: "failed", exit_code: 1)
    end
  end

  it "refuses an oversized body once, before any send" do
    big = "x" * (Workspace::PromptQueueStore::MAX_BYTES + 1)
    expect { command.call(patterns: [], body: big) }.to raise_error(Workspace::UsageError, /at most/)
    expect(sender).not_to have_received(:through_daemon)
    expect(liveness).not_to have_received(:call)
  end
end
