require "spec_helper"
require "stringio"
require "workspace/errors"
require "workspace/commands/self_update"

RSpec.describe Workspace::Commands::SelfUpdate do
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:env) { {} }
  let(:calls) { [] }
  let(:ok_result) { Struct.new(:outcome) { def ok? = outcome != "failed" } }

  let(:daemon_impl) do
    -> {
      output.puts "daemon detail"
      [["ws1", ok_result.new("restarted")]]
    }
  end
  let(:library_impl) do
    -> {
      output.puts "library detail"
      {"sources" => [{"outcome" => "unchanged"}], "failed" => false}
    }
  end
  let(:workflow_impl) do
    -> {
      output.puts "workflow detail"
      {"outcome" => "installed", "sources" => []}
    }
  end

  let(:summaries_impl) do
    -> {
      output.puts "summaries detail"
      {exit_code: 0, unreadable: 0, failed: 0}
    }
  end

  let(:daemon) { double("daemon") }
  let(:library) { double("library") }
  let(:workflow) { double("workflow") }
  let(:bundle) { double("bundle") }
  let(:bundle_impl) do
    -> {
      output.puts "bundle detail"
      []
    }
  end

  subject(:command) do
    described_class.new(daemon: daemon, library: library, workflow: workflow, bundle: bundle,
      output: output, error_output: error_output, env: env)
  end

  before do
    allow(daemon).to receive(:restart_all) { calls << :daemon && daemon_impl.call }
    allow(library).to receive(:install_sources) { calls << :library && library_impl.call }
    allow(workflow).to receive(:install) { calls << :workflow && workflow_impl.call }
    allow(bundle).to receive(:refresh) { calls << :bundle && bundle_impl.call }
    allow(workflow).to receive(:backfill_summaries) { calls << :summaries && summaries_impl.call }
  end

  it "runs daemon, library, workflow, bundle, then summaries" do
    command.call
    expect(calls).to eq(%i[daemon library workflow bundle summaries])
  end

  it "reports ok when every step passes" do
    result = command.call
    expect(result["status"]).to eq("ok")
    expect(result["steps"].map { |s| [s["id"], s["outcome"]] }).to eq(
      [["daemons", "ok"], ["library", "ok"], ["workflows", "ok"], ["bundles", "ok"], ["summaries", "ok"]]
    )
  end

  it "prints a header, the collaborator's output, then a verdict for each step" do
    command.call
    expect(output.string).to eq(<<~TEXT)
      ==> Agent daemons: workspace daemon restart --all
      daemon detail
      ✓ Agent daemons ok
      ==> Library sources: workspace library install
      library detail
      ✓ Library sources ok
      ==> Workflow sources: workspace workflow install
      workflow detail
      ✓ Workflow sources ok
      ==> Bundles: workspace bundle install SOURCE
      bundle detail
      ✓ Bundles ok
      ==> Run summaries: workspace workflow learn backfill
      summaries detail
      ✓ Run summaries ok
    TEXT
  end

  context "when a collaborator raises" do
    let(:daemon_impl) { -> { raise Workspace::Error, "no socket" } }

    it "still runs the later steps and reports partial" do
      result = command.call
      expect(calls).to eq(%i[daemon library workflow bundle summaries])
      expect(result["status"]).to eq("partial")
      expect(result["steps"].first).to include("outcome" => "failed", "reason" => "no socket")
      expect(output.string).to include("✗ Agent daemons failed: no socket")
      expect(error_output.string).to include("no socket")
    end
  end

  context "when every step fails" do
    let(:daemon_impl) { -> { raise Workspace::Error, "a" } }
    let(:library_impl) { -> { raise Workspace::Error, "b" } }
    let(:workflow_impl) { -> { raise Workspace::Error, "c" } }
    let(:summaries_impl) { -> { raise Workspace::Error, "d" } }
    let(:bundle_impl) { -> { raise Workspace::Error, "e" } }

    it "reports failed" do
      expect(command.call["status"]).to eq("failed")
    end
  end

  context "when the daemon step returns a failed Result row" do
    let(:daemon_impl) { -> { [["ws1", ok_result.new("restarted")], ["ws2", ok_result.new("failed")]] } }

    it "fails the step without a raise and names the workspace" do
      result = command.call
      expect(result["status"]).to eq("partial")
      expect(result["steps"].first["reason"]).to eq("restart failed for ws2")
      expect(output.string).to include("✗ Agent daemons failed: restart failed for ws2")
    end
  end

  context "when the library report has a refused source" do
    let(:library_impl) { -> { {"sources" => [{"outcome" => "added"}, {"outcome" => "refused"}], "failed" => false} } }

    it "fails the library step and runs the later steps" do
      result = command.call
      expect(result["steps"][1]).to include("outcome" => "failed", "reason" => "1 source(s) refused")
      expect(calls).to eq(%i[daemon library workflow bundle summaries])
    end
  end

  context "when the library report is failed with no rows" do
    let(:library_impl) { -> { {"sources" => [], "failed" => true} } }

    it "fails the library step" do
      expect(command.call["steps"][1]["outcome"]).to eq("failed")
    end
  end

  context "when the workflow action row is failed" do
    let(:workflow_impl) { -> { {"outcome" => "failed", "sources" => []} } }

    it "fails the workflow step" do
      result = command.call
      expect(result["steps"][2]["outcome"]).to eq("failed")
      expect(result["status"]).to eq("partial")
    end
  end

  describe "the bundles step" do
    let(:rows) do
      [{"id" => "ops", "outcome" => "failed", "message" => "it needs things:\n  file\e[2J a"}, {"id" => "team", "outcome" => "updated", "message" => nil},
        {"id" => "web", "outcome" => "failed", "message" => "no network."}]
    end
    let(:bundle_impl) { -> { rows } }

    it "fails with each failed bundle and its message on one safe line, carries every row, and goes on" do
      step = command.call["steps"][3]
      expect(step).to include("id" => "bundles", "outcome" => "failed", "reason" => "ops: it needs things: file\\e[2J a web: no network.", "bundles" => rows)
      expect(calls.last).to eq(:summaries)
    end

    it "is ok without a failed bundle, also without any" do
      rows.select! { |row| row["outcome"] == "updated" }
      expect(command.call["steps"][3]).to include("outcome" => "ok", "bundles" => rows)
      rows.clear
      expect(command.call["steps"][3]).to include("outcome" => "ok", "bundles" => [])
    end

    it "passes the yes on, which is no unless it was given" do
      command.call
      command.call(yes: true)
      expect(bundle).to have_received(:refresh).with(yes: false).ordered
      expect(bundle).to have_received(:refresh).with(yes: true).ordered
    end

    context "when the bundle record can't be read" do
      let(:bundle_impl) { -> { raise Workspace::Error, "Can't use the bundle record" } }

      it "fails with the message and runs the last step" do
        step = command.call["steps"][3]
        expect(step).to include("outcome" => "failed", "reason" => "Can't use the bundle record")
        expect(step).not_to have_key("bundles")
        expect(calls.last).to eq(:summaries)
      end
    end
  end

  context "when some archived runs could not be summarised" do
    let(:summaries_impl) { -> { {exit_code: 3, unreadable: 1, failed: 2} } }

    it "fails the summaries step with the number of runs, and the status is partial" do
      result = command.call
      expect(result["steps"].last).to include("id" => "summaries", "outcome" => "failed", "reason" => a_string_starting_with("3 archived runs could not be summarised (see"))
      expect(result["status"]).to eq("partial")
      expect(output.string).to include("✗ Run summaries failed: 3 archived runs could not be summarised")
    end

    it "says run, not runs, for one" do
      allow(workflow).to receive(:backfill_summaries).and_return({exit_code: 3, unreadable: 0, failed: 1})
      expect(command.call["steps"].last["reason"]).to start_with("1 archived run could not be summarised (see")
    end
  end

  context "when the summary file can't be written" do
    let(:summaries_impl) { -> { raise Workspace::Error, "could not write /s/runs-summary.jsonl (No space left on device)" } }

    it "fails the step with that reason and keeps the earlier steps' results" do
      result = command.call
      expect(result["steps"].last).to include("outcome" => "failed", "reason" => "could not write /s/runs-summary.jsonl (No space left on device)")
      expect(result["steps"].first(4).map { |step| step["outcome"] }).to eq(%w[ok ok ok ok])
    end
  end

  describe "color" do
    it "paints on a terminal with NO_COLOR empty" do
      allow(output).to receive(:tty?).and_return(true)
      command.call
      expect(output.string).to include("\e[32m✓ Agent daemons ok\e[0m")
    end

    it "paints failures red" do
      allow(output).to receive(:tty?).and_return(true)
      allow(workflow).to receive(:install).and_return({"outcome" => "failed"})
      command.call
      expect(output.string).to include("\e[31m✗ Workflow sources failed: install failed\e[0m")
    end

    it "does not paint when NO_COLOR is non-empty" do
      allow(output).to receive(:tty?).and_return(true)
      env["NO_COLOR"] = "1"
      command.call
      expect(output.string).not_to include("\e[")
    end

    it "does not paint off a terminal" do
      allow(output).to receive(:tty?).and_return(false)
      command.call
      expect(output.string).not_to include("\e[")
    end

    it "treats an empty NO_COLOR as unset" do
      allow(output).to receive(:tty?).and_return(true)
      env["NO_COLOR"] = ""
      command.call
      expect(output.string).to include("\e[32m")
    end
  end
end
