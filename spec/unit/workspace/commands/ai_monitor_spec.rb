require "spec_helper"
require "stringio"

RSpec.describe Workspace::Commands::AiMonitor do
  let(:play) { {"ref" => "play/ai-monitor", "path" => "/lib/library/play/ai-monitor.md"} }
  let(:binding_fields) { {"kind" => "play", "id" => "play/ai-monitor", "instructions" => play["path"], "plays" => []} }
  let(:library) do
    double("Library").tap do |lib|
      allow(lib).to receive(:pack).with("ai-monitor", cwd: "/work").and_return([play, "body"])
      allow(lib).to receive(:play_prompt) { |plays, extra| ["Read \"#{plays.first["path"]}\" and follow it.", extra].compact.join("\n\n") }
      allow(lib).to receive(:play_binding).with([play]).and_return(binding_fields)
    end
  end
  let(:kind) { "claude" }
  let(:command) { "claude --model opus" }
  let(:agent_commands) do
    double("AgentCommands").tap do |ac|
      allow(ac).to receive(:kind).with("ws").and_return(kind)
      allow(ac).to receive(:command_for).with("ws", kind).and_return(command)
    end
  end
  let(:binder) { double("Binding", bind: {}, owning_run: nil) }
  let(:output) { StringIO.new }
  let(:error_output) { StringIO.new }
  let(:execed) { [] }
  let(:exec) { ->(*argv) { execed << argv } }
  let(:monitor) do
    described_class.new(agent_commands: agent_commands, library: library, binder: binder,
      output: output, error_output: error_output, exec: exec)
  end

  def run(**opts)
    monitor.call(workspace: "ws", pane: "%7", cwd: "/work", **opts)
  end

  it "execs the agent with a prose, harness-agnostic prompt, never the --continue form, keeping configured flags" do
    run
    argv = execed.fetch(0)
    expect(argv.first(3)).to eq(%w[claude --model opus])
    expect(argv.last).to start_with('Read "/lib/library/play/ai-monitor.md" and follow it.')
    expect(argv.last).to include("recurring schedule of five minutes or less")
    expect(argv.last).to include("workspace inbox add")
    expect(argv.last).not_to include("/loop")
    expect(argv.last).not_to match(/claude|codex/i)
    expect(argv.join(" ")).not_to include("--continue")
  end

  context "when the configured command resumes with --continue before a fresh start" do
    let(:command) { "claude --skip --continue || claude --skip" }

    it "starts the fresh alternative, so it never resumes the main agent's conversation" do
      run
      expect(execed.fetch(0)[0..-2]).to eq(%w[claude --skip])
    end
  end

  context "when the configured command starts with an environment setting" do
    let(:command) { "FOO=1 claude --skip" }

    it "runs it through env, since exec takes no shell settings" do
      run
      expect(execed.fetch(0)[0..-2]).to eq(%w[env FOO=1 claude --skip])
    end
  end

  it "leaves the prompt without a main pane line when the pinned pane is empty" do
    run(main_pane: "")
    expect(execed.fetch(0).last).not_to include("main agent pane")
  end

  it "names a pinned main pane in the prompt" do
    run(main_pane: "%3")
    expect(execed.fetch(0).last).to include("%3")
  end

  it "binds the pane with the play's binding fields before exec" do
    run
    expect(binder).to have_received(:bind).with(workspace: "ws", pane: "%7", kind: "play", id: "play/ai-monitor",
      instructions: play["path"], plays: [])
  end

  it "warns and still starts when the binding fails" do
    allow(binder).to receive(:bind).and_raise(Workspace::Error.new("no pane", code: "pane_not_found"))
    run
    expect(error_output.string).to include("will not hand the pack back")
    expect(execed.size).to eq(1)
  end

  it "raises monitor_no_pane without a pane" do
    expect { monitor.call(workspace: "ws", pane: nil, cwd: "/work") }
      .to raise_error(Workspace::Error) { |e| expect(e.code).to eq("monitor_no_pane") }
    expect(execed).to be_empty
  end

  context "with a kind that has no scheduler, such as codex" do
    let(:kind) { "codex" }
    let(:command) { "codex" }

    it "starts the monitor anyway, with the same prose prompt" do
      run
      argv = execed.fetch(0)
      expect(argv.first).to eq("codex")
      expect(argv.last).to start_with('Read "/lib/library/play/ai-monitor.md" and follow it.')
      expect(argv.last).to include("recurring schedule of five minutes or less")
      expect(argv.last).to include("workspace inbox add")
      expect(error_output.string).to be_empty
    end
  end

  it "refuses a pane a going workflow run owns and neither binds nor execs" do
    allow(binder).to receive(:owning_run).with(pane: "%7").and_return("wr_1")
    expect { run }.to raise_error(Workspace::Error) { |e|
      expect(e.code).to eq("pane_bound_to_run")
      expect(e.details).to eq("workspace" => "ws", "pane" => "%7", "run" => "wr_1")
    }
    expect(binder).not_to have_received(:bind)
    expect(execed).to be_empty
  end

  it "prints the argv on a dry run and neither execs nor binds" do
    run(dry_run: true)
    expect(output.string).to start_with("claude --model opus ")
    expect(output.string).to include("ai-monitor.md")
    expect(output.string).not_to include("/loop")
    expect(execed).to be_empty
    expect(binder).not_to have_received(:bind)
  end
end
