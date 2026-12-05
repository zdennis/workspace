require "spec_helper"
require "stringio"
require "json"

# The ai family through CLI#run: its rescue funnel, the main help, and the
# --json action document the family's Common#run_action builds.
RSpec.describe Workspace::CLI do
  include CLITestHelpers::AgentFamilyCli

  let(:ai_command) do
    double("ai_command", list: {exit_code: 0, results: [{"pane" => "0.1", "pane_id" => "%5", "kind" => "claude",
                                                         "state" => "done", "restartable" => true, "restart_command" => "cd -- /w && claude --resume x", "mode" => "resume"}]})
  end

  describe "#run ai list" do
    it "routes to the command" do
      cli, = build_test_cli(ai_command: ai_command)
      cli.run(["ai", "list", "--name", "myapp"])
      expect(ai_command).to have_received(:list).with(name: "myapp", pane: nil, json: false)
    end

    it "prints the action document with --json" do
      cli, output = build_test_cli(ai_command: ai_command)
      cli.run(["ai", "list", "--name", "myapp", "--json"])
      doc = JSON.parse(output.string)
      expect(doc).to include("ok" => true, "action" => "ai list", "status" => "ok")
      expect(doc["results"].first).to include("pane_id" => "%5")
    end

    it "prints ai in the main help" do
      cli, output = build_test_cli(ai_command: ai_command)
      cli.run(["--help"])
      expect(output.string).to include("ai              Show a workspace's AI panes")
    end
  end

  describe "#run ai restart" do
    let(:restart_command) do
      double("ai_restart", restart: {exit_code: 0, row: {"pane" => "0.1", "pane_id" => "%5", "outcome" => "started"}})
    end

    it "routes to the command with the parsed flags" do
      cli, = build_test_cli(ai_command: restart_command)
      cli.run(["ai", "restart", "--name", "myapp", "--pane", "%19", "--force"])
      expect(restart_command).to have_received(:restart).with(name: "myapp", pane: "%19", force: true, resume: nil,
        wait: false, timeout: nil, json: false)
    end

    it "reports a refused restart through the rescue funnel as an error envelope" do
      refused = double("refusing_command")
      allow(refused).to receive(:restart).and_raise(
        Workspace::Error.new("pane 0.1's input box holds a draft", code: "pane_has_draft", details: {"pane" => "0.1"})
      )
      cli, output = build_test_cli(ai_command: refused)
      expect { cli.run(["ai", "restart", "--name", "myapp", "--json"]) }.to raise_error(FakeSystemExit) { |e|
        expect(e.status).to eq(1)
      }
      doc = JSON.parse(output.string)
      expect(doc).to include("ok" => false, "code" => "pane_has_draft")
    end
  end
end
