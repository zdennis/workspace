RSpec.describe Workspace::Commands::Capture do
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:tmux) { double("tmux") }
  let(:window_zero) { [{id: "%10", window: 0, index: 0}, {id: "%11", window: 0, index: 1}, {id: "%12", window: 0, index: 2}] }

  subject(:command) do
    described_class.new(tmux: tmux, output: output, error_output: error_output)
  end

  before do
    allow(tmux).to receive(:session_name_for).with("myproject").and_return("myproject")
    allow(tmux).to receive(:sessions).and_return(["myproject"])
    allow(tmux).to receive(:panes).with("myproject", window: "0").and_return([0, 1, 2])
    allow(tmux).to receive(:pane_details).with("myproject", window: "0").and_return(window_zero)
    allow(tmux).to receive(:capture_pane_by_id).and_return("some output\n")
  end

  describe "#call" do
    context "when no active tmux session exists" do
      it "raises Workspace::Error with a launch hint" do
        allow(tmux).to receive(:sessions).and_return([])

        expect { command.call("myproject") }.to raise_error(
          Workspace::Error, /No active tmux session.*workspace launch/m
        )
      end
    end

    context "with default options (bottommost pane, 100 lines)" do
      it "captures the last pane index" do
        command.call("myproject")
        expect(tmux).to have_received(:capture_pane_by_id).with("%12", lines: 100, all: false)
      end

      it "prints the captured output to @output" do
        command.call("myproject")
        expect(output.string).to eq("some output\n")
      end

      it "resolves the session name from the config" do
        allow(tmux).to receive(:session_name_for).with("myproject").and_return("my-tmux-session")
        allow(tmux).to receive(:sessions).and_return(["my-tmux-session"])
        allow(tmux).to receive(:panes).with("my-tmux-session", window: "0").and_return([0, 1])
        allow(tmux).to receive(:pane_details).with("my-tmux-session", window: "0").and_return(window_zero.first(2))
        allow(tmux).to receive(:capture_pane_by_id).with("%11", lines: 100, all: false).and_return("text\n")

        command.call("myproject")

        expect(output.string).to eq("text\n")
      end
    end

    context "with pane: :bottom (explicit symbol)" do
      it "targets the last pane" do
        command.call("myproject", pane: :bottom)
        expect(tmux).to have_received(:capture_pane_by_id).with("%12", lines: 100, all: false)
      end
    end

    context "with pane: \"bottom\" (string)" do
      it "targets the last pane" do
        command.call("myproject", pane: "bottom")
        expect(tmux).to have_received(:capture_pane_by_id).with("%12", lines: 100, all: false)
      end
    end

    context "with pane: 0" do
      it "targets pane 0" do
        command.call("myproject", pane: 0)
        expect(tmux).to have_received(:capture_pane_by_id).with("%10", lines: 100, all: false)
      end
    end

    context "with pane: 1" do
      it "targets pane 1" do
        command.call("myproject", pane: 1)
        expect(tmux).to have_received(:capture_pane_by_id).with("%11", lines: 100, all: false)
      end
    end

    context "when pane index is out of range" do
      it "raises Workspace::Error" do
        expect { command.call("myproject", pane: 99) }.to raise_error(
          Workspace::Error, /Pane 99 does not exist/
        )
      end
    end

    context "when the window has no panes" do
      it "raises Workspace::Error" do
        allow(tmux).to receive(:panes).with("myproject", window: "0").and_return([])

        expect { command.call("myproject") }.to raise_error(
          Workspace::Error, /No panes found for session 'myproject'/
        )
      end
    end

    context "with lines: 200" do
      it "passes lines: 200 to capture_pane_by_id" do
        command.call("myproject", lines: 200)
        expect(tmux).to have_received(:capture_pane_by_id).with("%12", lines: 200, all: false)
      end
    end

    context "with all: true" do
      it "passes all: true to capture_pane_by_id" do
        command.call("myproject", all: true)
        expect(tmux).to have_received(:capture_pane_by_id).with("%12", lines: 100, all: true)
      end
    end

    context "when capture_pane_by_id returns nil (tmux failure)" do
      it "raises Workspace::Error" do
        allow(tmux).to receive(:capture_pane_by_id).and_return(nil)

        expect { command.call("myproject") }.to raise_error(
          Workspace::Error, /Failed to capture pane/
        )
      end
    end

    context "when capture_pane_by_id returns empty string (valid empty buffer)" do
      it "prints nothing and does not raise" do
        allow(tmux).to receive(:capture_pane_by_id).and_return("")

        expect { command.call("myproject") }.not_to raise_error
        expect(output.string).to eq("")
      end
    end
  end

  describe "a claude-dev pane found by agent label" do
    let(:output) { StringIO.new }
    let(:tmux) { double("tmux") }
    let(:claude_dev) { Workspace::AgentDetector.new(aliases: {"claude" => ["claude-dev"]}) }
    let(:label_details) do
      [{id: "%10", window: 0, index: 0, pid: 100, command: "zsh", title: "a"},
        {id: "%11", window: 0, index: 1, pid: 200, command: "claude-dev", title: "b"},
        {id: "%12", window: 0, index: 2, pid: 300, command: "zsh", title: "c"}]
    end
    let(:labels) { Workspace::AgentLabels.new(process_tree: instance_double(Workspace::ProcessTree, snapshot: Workspace::ProcessTree::Snapshot.new([]))) }
    let(:configured) do
      settings = instance_double(Workspace::ProjectSettings, load_global: {"agent" => {"commands" => {"claude" => "claude-dev"}}}, load: {})
      Workspace::AgentCommands.new(config_resolver: Workspace::ConfigResolver.new(project_settings: settings))
    end

    before do
      allow(tmux).to receive(:session_name_for).with("myproject").and_return("myproject")
      allow(tmux).to receive(:sessions).and_return(["myproject"])
      allow(tmux).to receive(:panes).with("myproject", window: "0").and_return([0, 1, 2])
      allow(tmux).to receive(:find_pane_by_title).and_return(nil)
      allow(tmux).to receive(:pane_details).with("myproject", window: "0").and_return(label_details)
      allow(tmux).to receive(:capture_pane_by_id).and_return("text\n")
    end

    it "is captured through the configured detector" do
      described_class.new(tmux: tmux, agent_labels: labels, agent_commands: configured, output: output).call("myproject", pane: "Claude Code")

      expect(tmux).to have_received(:capture_pane_by_id).with("%11", lines: 100, all: false)
    end

    it "is not found without the configuration" do
      expect { described_class.new(tmux: tmux, agent_labels: labels, output: output).call("myproject", pane: "Claude Code") }
        .to raise_error(Workspace::Error, /No pane matching/)
    end
  end

  describe "error codes" do
    def code_of(&block)
      block.call
    rescue Workspace::Error => e
      e.code
    end

    def details_of(&block)
      block.call
    rescue Workspace::Error => e
      e.details
    end

    it "codes a missing session no_session" do
      allow(tmux).to receive(:sessions).and_return([])
      expect(code_of { command.call("myproject") }).to eq("no_session")
    end

    it "names the workspace in a no_session error" do
      allow(tmux).to receive(:sessions).and_return([])
      expect(details_of { command.call("myproject") }).to eq("workspace" => "myproject")
    end

    it "names the pane as given in a no_such_pane error" do
      expect(details_of { command.call("myproject", pane: 99) }).to eq("pane" => "99")
      allow(tmux).to receive(:find_pane_by_title).and_return(nil)
      expect(details_of { command.call("myproject", pane: "nothing here") }).to eq("pane" => "nothing here")
      allow(tmux).to receive(:pane_details).with("myproject", window: nil).and_return(window_zero)
      expect(details_of { command.call("myproject", pane: "%99") }).to eq("pane" => "%99")
    end

    it "codes an out-of-range index no_such_pane" do
      expect(code_of { command.call("myproject", pane: 99) }).to eq("no_such_pane")
    end

    it "codes a window with no panes no_such_pane" do
      allow(tmux).to receive(:panes).with("myproject", window: "0").and_return([])
      expect(code_of { command.call("myproject") }).to eq("no_such_pane")
    end

    it "codes an unknown pane id no_such_pane" do
      allow(tmux).to receive(:pane_details).with("myproject", window: nil).and_return(window_zero)
      expect(code_of { command.call("myproject", pane: "%99") }).to eq("no_such_pane")
    end

    it "codes an unmatched title no_such_pane" do
      allow(tmux).to receive(:find_pane_by_title).and_return(nil)
      expect(code_of { command.call("myproject", pane: "nothing here") }).to eq("no_such_pane")
    end

    it "codes a failed read pane_gone" do
      allow(tmux).to receive(:capture_pane_by_id).and_return(nil)
      expect(code_of { command.call("myproject") }).to eq("pane_gone")
    end
  end

  describe "a pane in another window" do
    let(:rows) do
      [{id: "%1", window: 0, index: 0}, {id: "%7", window: 1, index: 0}, {id: "%9", window: 1, index: 2}]
    end

    before do
      allow(tmux).to receive(:pane_details).with("myproject", window: nil).and_return(rows)
      allow(tmux).to receive(:pane_details).with("myproject", window: "1").and_return(rows.select { |r| r[:window] == 1 })
      allow(tmux).to receive(:panes).with("myproject", window: "1").and_return([0, 1, 2])
      allow(tmux).to receive(:capture_pane_by_id).with("%7", lines: 100, all: false).and_return("window one\n")
      allow(tmux).to receive(:capture_pane_by_id).with("%9", lines: 100, all: false).and_return("pane nine\n")
    end

    it "reads a pane id's own window, not window 0" do
      command.call("myproject", pane: "%7")
      expect(output.string).to eq("window one\n")
    end

    it "reads a window.pane spec's own window, not window 0" do
      command.call("myproject", pane: "1.2")
      expect(output.string).to eq("pane nine\n")
    end
  end

  describe "--json" do
    let(:snapshot_client) { double("snapshot_client") }
    let(:snapshot) { {"panes" => [{"pane_id" => "%12", "kind" => "claude", "state" => "idle"}, {"pane_id" => "%10", "kind" => "shell", "state" => "idle"}]} }
    let(:json_command) do
      described_class.new(tmux: tmux, snapshot_client: snapshot_client, output: output, error_output: error_output)
    end
    let(:doc) { JSON.parse(output.string) }

    before { allow(snapshot_client).to receive(:fetch).with("myproject", timeout: 0.5).and_return(snapshot) }

    it "writes one line with the pane facts, lines and cursor" do
      json_command.call("myproject", json: true)

      expect(output.string.lines.size).to eq(1)
      expect(doc).to eq(
        "schema_version" => 1, "ok" => true, "workspace" => "myproject",
        "pane" => {"id" => "%12", "window" => 0, "index" => 2, "kind" => "claude", "state" => "idle"},
        "lines" => ["some output"], "truncated" => false,
        "cursor" => Workspace::CaptureText.cursor("%12", ["some output"])
      )
    end

    it "names the pane that was read when it is in window 1" do
      rows = [{id: "%1", window: 0, index: 0}, {id: "%7", window: 1, index: 0}]
      allow(tmux).to receive(:pane_details).with("myproject", window: nil).and_return(rows)
      allow(tmux).to receive(:pane_details).with("myproject", window: "1").and_return([rows.last])
      allow(tmux).to receive(:panes).with("myproject", window: "1").and_return([0])
      allow(tmux).to receive(:capture_pane_by_id).with("%7", lines: 100, all: false).and_return("one\n")

      json_command.call("myproject", pane: "1.0", json: true)

      expect(doc["pane"]).to include("id" => "%7", "window" => 1, "index" => 0, "kind" => nil, "state" => nil)
    end

    it "caps the lines to --lines and sets truncated" do
      allow(tmux).to receive(:capture_pane_by_id).and_return("a\nb\nc\nd\n")
      json_command.call("myproject", lines: 2, json: true)
      expect(doc).to include("lines" => %w[c d], "truncated" => true)
    end

    it "caps --all at the line limit" do
      allow(tmux).to receive(:capture_pane_by_id).with("%12", lines: 100, all: true).and_return((1..2500).map(&:to_s).join("\n") + "\n")
      json_command.call("myproject", all: true, json: true)
      expect(doc["lines"].size).to eq(2000)
      expect(doc["truncated"]).to eq(true)
    end

    it "truncates by bytes" do
      allow(tmux).to receive(:capture_pane_by_id).and_return(("x" * 1000 + "\n") * 400)
      json_command.call("myproject", lines: 400, json: true)
      expect(doc["truncated"]).to eq(true)
      expect(doc["lines"].sum { |l| l.to_json.bytesize + 1 }).to be <= Workspace::CaptureText::MAX_BYTES
    end

    it "gives null kind and state when the daemon is unavailable" do
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::AgentSnapshotClient::Unavailable.new("none", reason: :no_daemon))
      json_command.call("myproject", json: true)
      expect(doc["pane"]).to include("kind" => nil, "state" => nil)
    end

    it "gives null kind and state when the client raises a plain Workspace::Error" do
      allow(snapshot_client).to receive(:fetch).and_raise(Workspace::Error, "Malformed reply")
      json_command.call("myproject", json: true)
      expect(doc).to include("ok" => true)
      expect(doc["pane"]).to include("kind" => nil, "state" => nil)
    end

    it "leaves the plain text unchanged without --json" do
      json_command.call("myproject")
      expect(output.string).to eq("some output\n")
      expect(snapshot_client).not_to have_received(:fetch)
    end
    [
      ["a snapshot that is not a Hash", ["panes"]],
      ["null panes", {"panes" => nil}],
      ["panes that are not an Array", {"panes" => "none"}],
      ["rows that are not Hashes", {"panes" => [nil, "row", 3]}]
    ].each do |label, reply|
      it "gives null kind and state for #{label}" do
        allow(snapshot_client).to receive(:fetch).and_return(reply)
        json_command.call("myproject", json: true)
        expect(doc).to include("ok" => true)
        expect(doc["pane"]).to include("kind" => nil, "state" => nil)
      end
    end
  end

  describe "--follow" do
    let(:snapshot_client) { double("snapshot_client") }
    let(:follower) { double("follower", call: nil) }
    let(:follow_command) do
      described_class.new(tmux: tmux, snapshot_client: snapshot_client, follower: follower, output: output, error_output: error_output)
    end

    before do
      allow(snapshot_client).to receive(:fetch).with("myproject", timeout: 0.5).and_return({"panes" => [{"pane_id" => "%12", "kind" => "claude", "state" => "idle"}]})
    end

    it "hands the resolved pane, with its agent facts fetched once, to the follower" do
      follow_command.call("myproject", lines: 50, json: true, follow: true, since: "c1.x", interval: 0.5, max_polls: 2)

      expect(follower).to have_received(:call).with(
        session_name: "myproject", pane: {id: "%12", window: 0, index: 2, kind: "claude", state: "idle"},
        lines: 50, interval: 0.5, since: "c1.x", max_polls: 2
      )
      expect(snapshot_client).to have_received(:fetch).once
      expect(tmux).not_to have_received(:capture_pane_by_id)
    end

    it "polls every second when no interval is given" do
      follow_command.call("myproject", json: true, follow: true)

      expect(follower).to have_received(:call).with(hash_including(interval: 1.0, since: nil))
    end

    it "streams through the default follower over the same tmux and output" do
      allow(tmux).to receive(:capture_pane_by_id).with("%12", lines: 100).and_return("hi\n")
      command = described_class.new(tmux: tmux, output: output, error_output: error_output)

      command.call("myproject", json: true, follow: true, max_polls: 1)

      expect(JSON.parse(output.string)).to include("type" => "lines", "seq" => 1, "text" => ["hi"], "reset" => true)
    end
  end
end
