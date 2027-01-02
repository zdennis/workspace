require "spec_helper"
require "stringio"
require "json"
require "tmpdir"

RSpec.describe Workspace::Commands::Workflow do
  around do |example|
    zone = ENV["TZ"]
    ENV["TZ"] = "UTC"
    example.run
  ensure
    ENV["TZ"] = zone
  end

  let(:catalog) { instance_double(Workspace::WorkflowCatalog, import_lookup: nil, confine_dir: nil) }
  let(:engine) { instance_double(Workspace::WorkflowEngine) }
  let(:status) { instance_double(Workspace::WorkflowStatus) }
  let(:store) { instance_double(Workspace::WorkflowRunStore) }
  let(:panes) { instance_double(Workspace::WorkflowPanes) }

  # An author's pane is bound_on's answer wherever a spec stubs run_on.
  before { allow(panes).to receive(:bound_on) { |pane| (run = panes.run_on(pane)) && {run_id: run, role: "author"} } }
  # No pane is bound to a fan_out group whole, unless a spec says so.
  before { allow(panes).to receive(:group_on).and_return(nil) }
  # tmux lists no pane by default, so no caller is found under one.
  before { allow(panes).to receive(:pane_pid).and_return(nil) }
  let(:output) { StringIO.new }
  let(:process_tree) { instance_double(Workspace::ProcessTree) }
  let(:lock_holder) { instance_double(Workspace::LockHolder) }
  let(:workspace_facts) { nil }
  let(:default_stall) { 600 }
  let(:workflow_config) { instance_double(Workspace::WorkflowConfig, default_stall: default_stall) }
  let(:infra_retry) { nil }
  subject(:command) do
    described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workspace_facts: workspace_facts, workflow_config: workflow_config, store: store, panes: panes, files: nil, run_files: nil,
      process_tree: process_tree, lock_holder: lock_holder, infra_retry: infra_retry, pid: 4242,
      clock: -> { Time.utc(2026, 10, 4, 13, 0, 0) }, columns: -> { 100 }, output: output)
  end

  let(:definition) do
    Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
      title: Flow
      description: Plan, then verify.
      inputs:
        task: {description: What to build, required: true}
        spec:
      steps:
        plan:
          prompt: Plan.
          produces: [plan.md]
          gate: approve
        verify:
          prompt: Verify.
          uses: [test-db]
          status: {command: test}
          context: continue
          on_fail: {goto: plan, max: 2}
    YAML
  end

  def shown(overrides = {})
    {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "state" => "running",
     "current" => {"step" => "plan", "attempt" => 1, "state" => "running", "reason" => nil, "flags" => []}}.merge(overrides)
  end

  def reason(code, details, actions = [])
    {"code" => code, "since" => "2026-10-04T12:00:00Z", "details" => details, "actions" => actions}
  end

  def json
    JSON.parse(output.string)
  end

  describe "a checkout whose path is unsafe in shell commands" do
    let(:unsafe) { Workspace::Error.new("unsafe", code: "unsafe_checkout_path") }

    before do
      allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(definition)
      allow(engine).to receive(:preflight).and_raise(unsafe)
    end

    it "refuses run --dry-run" do
      allow(panes).to receive(:default_pane).and_return(nil)

      expect { command.run(id: "flow", workspace: "app", worktree: "/x/a'b", dry_run: true) }
        .to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unsafe_checkout_path") }
      expect(engine).to have_received(:preflight).with(hash_including(worktree: "/x/a'b"))
    end

    it "refuses run without starting anything" do
      allow(panes).to receive(:default_pane).and_return(nil)
      allow(engine).to receive(:start).and_raise(unsafe)

      expect { command.run(id: "flow", workspace: "app", worktree: "/x/a'b") }
        .to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unsafe_checkout_path") }
    end
  end

  describe "#cancel's reason" do
    let(:agent_command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
        process_tree: process_tree, lock_holder: lock_holder, caller_identity: FixedCaller.agent(pane: "%3"), output: output)
    end

    before do
      allow(engine).to receive(:cancel).and_return("id" => "wr_1", "workspace" => "app")
      allow(status).to receive(:run).and_return("runs" => [{"id" => "wr_1", "state" => "cancelled", "current" => {"flags" => []}, "steps" => []}], "warnings" => [])
    end

    it "refuses an agent that gives no reason, naming --reason TEXT with an example, and cancels nothing" do
      expect { agent_command.cancel(run: "wr_1") }.to raise_error(Workspace::UsageError, /needs --reason TEXT.*e\.g\. workspace workflow cancel wr_1 --reason "/)
      expect(engine).not_to have_received(:cancel)
    end

    it "lets an agent cancel with a reason, handing it and the caller to the engine" do
      agent_command.cancel(run: "wr_1", reason: "plan changed")

      expect(engine).to have_received(:cancel).with("wr_1", actor: "agent", via: hash_including("pane" => "%3"), reason: "plan changed")
    end

    it "prints the reason with the cancel's own output, escaped" do
      allow(status).to receive(:run).and_return("runs" => [{"id" => "wr_1", "state" => "cancelled", "cancel_reason" => "gone \e[31mred", "current" => {"flags" => []}, "steps" => []}], "warnings" => [])

      agent_command.cancel(run: "wr_1", reason: "gone \e[31mred")

      expect(output.string).to include("  cancel reason: ")
      expect(output.string).not_to include("\e")
    end

    it "lets a person cancel with no reason" do
      expect(command.cancel(run: "wr_1")).to include("outcome" => "cancelled")
      expect(engine).to have_received(:cancel).with("wr_1", actor: "person", via: nil, reason: nil)
    end
  end

  describe "#recover" do
    it "says it is not available when no recover was wired" do
      expect { command.recover }.to raise_error(Workspace::Error, /workflow recover is not available/)
    end

    it "delegates to the recover with dry_run and the launch block, prints a line per row and returns its outcome" do
      row = {"run_id" => "wr_1", "workspace" => "app", "step" => "plan", "outcome" => "would_restart", "reason" => nil, "message" => "would restore workspace 'app'"}
      outcome = {exit_code: 0, results: [row], status: "dry_run", extra: {}}
      recover = double("recover")
      launched = nil
      allow(recover).to receive(:call) { |dry_run:, &launch| (launched = launch) && outcome }
      wired = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, recover: recover, output: output)

      expect(wired.recover(dry_run: true) { |missing| missing }).to eq(outcome)

      expect(recover).to have_received(:call).with(dry_run: true)
      expect(launched.call(["app"])).to eq(["app"])
      expect(output.string).to include("wr_1  app  step plan  would restore workspace 'app'", "1 would restart.", "Dry run: nothing was changed. Run `workspace workflow recover` to do it.")
    end

    it "names the manual command on a refused or failed row, counts them as needing you, and says so when there is nothing to recover" do
      rows = [{"run_id" => "wr_1", "workspace" => "app", "step" => "plan", "outcome" => "restarted", "message" => "restarted step plan"},
        {"run_id" => "wr_2", "workspace" => "app", "step" => "plan", "outcome" => "refused", "message" => "limit reached",
         "next_actions" => [{"action" => "restore", "args" => ["app"], "needs" => []}, {"action" => "workflow resume", "args" => ["wr_2", "--restart-step"], "needs" => []}]},
        {"run_id" => "wr_3", "workspace" => "web", "step" => "plan", "outcome" => "failed", "message" => "no pane"}]
      recover = double("recover", call: {exit_code: 3, results: rows, status: "partial", extra: {}})
      wired = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, recover: recover, output: output)

      wired.recover

      expect(output.string).to include("limit reached. Run: `workspace restore app` or `workspace workflow resume wr_2 --restart-step`", "no pane. Run: `workspace workflow status wr_3`", "1 restarted, 2 need you.")

      output.truncate(0)
      output.rewind
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree, lock_holder: lock_holder,
        recover: double("recover", call: {exit_code: 1, results: [{"run_id" => nil, "workspace" => nil, "step" => nil, "outcome" => "failed", "message" => "The run file x.json can't be read."}], status: "failed", extra: {}}), output: output).recover
      expect(output.string).to include("can't be read.\n", "1 needs you.")
      expect(output.string).not_to include("Run:")

      output.truncate(0)
      output.rewind
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree, lock_holder: lock_holder,
        recover: double("recover", call: {exit_code: 0, results: [], status: "ok", extra: {}}), output: output).recover
      expect(output.string).to eq("No going runs to recover.\n")
    end
  end

  describe "#step_expect_fail" do
    let(:expect_err) { StringIO.new }

    def wired(result)
      checker = double("expect fail", call: result)
      [described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree,
        lock_holder: lock_holder, expect_fail: checker, output: output, error_output: expect_err), checker]
    end

    it "raises when built without a check" do
      command = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree,
        lock_holder: lock_holder, output: output, error_output: expect_err)

      expect { command.step_expect_fail(cwd: "/src/app", files: ["a_spec.rb"]) }.to raise_error(Workspace::Error, /no check was wired/)
    end

    it "prints the tests' output, then the passing line on stdout, and exits 0" do
      command, checker = wired(Workspace::WorkflowExpectFail::Result.new(passed: true, message: "expect-fail: the tests failed as expected (exit 1)", output: "1 failure"))

      expect(command.step_expect_fail(cwd: "/src/app", files: ["a_spec.rb"], match_file: "f.txt", timeout: 840)).to eq(exit_code: 0)

      expect(checker).to have_received(:call).with(cwd: "/src/app", files: ["a_spec.rb"], match_file: "f.txt", timeout: 840)
      expect(output.string).to eq("1 failure\nexpect-fail: the tests failed as expected (exit 1)\n")
      expect(expect_err.string).to eq("")
    end

    it "says so above the output when it was cut" do
      command, = wired(Workspace::WorkflowExpectFail::Result.new(passed: false, message: "expect-fail: the tests passed (exit 0)", output: "last line\n", cut: true))

      command.step_expect_fail(cwd: "/src/app", files: ["a_spec.rb"])

      expect(output.string).to eq("expect-fail: output cut; its last 10 bytes follow\nlast line\n")
    end

    it "puts a refusal on stderr and exits 1, printing no output for tests that never ran" do
      command, = wired(Workspace::WorkflowExpectFail::Result.new(passed: false, message: "expect-fail: no test files given", output: nil))

      expect(command.step_expect_fail(cwd: "/src/app", files: [])).to eq(exit_code: 1)

      expect([output.string, expect_err.string]).to eq(["", "expect-fail: no test files given\n"])
    end
  end

  describe "#step_expect_fail exit codes" do
    def exit_for(**fields)
      checker = double("expect fail", call: Workspace::WorkflowExpectFail::Result.new(passed: false, message: "expect-fail: x", **fields))
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree,
        lock_holder: lock_holder, expect_fail: checker, output: output, error_output: StringIO.new).step_expect_fail(cwd: "/src/app", files: ["a_spec.rb"])
    end

    it "exits 126 for an undecided result and 1 for a verdict of not failing" do
      expect(exit_for(undecided: true)).to eq(exit_code: 126)
      expect(exit_for(output: "1 example, 0 failures\n")).to eq(exit_code: 1)
    end
  end

  describe "#step_check_ids" do
    let(:check_err) { StringIO.new }
    let(:keywords) { {prefixes: ["R"], defined: "req.md", covered: "plan.md", base_dir: "/art"} }

    def result(**fields)
      Workspace::WorkflowCheckIds::Result.new(passed: true, defined: ["R1"], covered: ["R1"], missing: [], reason: nil, message: "check-ids: all 1 IDs covered", defined_path: "/art/req.md", covered_path: "/art/plan.md", **fields)
    end

    def wired(checker)
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree,
        lock_holder: lock_holder, check_ids: checker, output: output, error_output: check_err)
    end

    it "raises when built without a check" do
      command = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree,
        lock_holder: lock_holder, output: output, error_output: check_err)

      expect { command.step_check_ids(**keywords) }.to raise_error(Workspace::Error, /no check was wired/)
    end

    it "prints the passing line on stdout and exits 0" do
      checker = double("check ids", call: result)

      expect(wired(checker).step_check_ids(**keywords, allow_missing: true)).to eq(exit_code: 0)

      expect(checker).to have_received(:call).with(prefixes: ["R"], defined: "req.md", covered: "plan.md", plan_details_for: nil, line_regex: nil, allow_missing: true, base_dir: "/art")
      expect([output.string, check_err.string]).to eq(["check-ids: all 1 IDs covered\n", ""])
    end

    it "prints the failing line on stderr, escaped, and exits 1" do
      checker = double("check ids", call: result(passed: false, missing: ["R2"], reason: "uncovered", message: "check-ids: not in \e[31mx: R2"))

      expect(wired(checker).step_check_ids(**keywords)).to eq(exit_code: 1)

      expect(output.string).to eq("")
      expect(check_err.string).not_to include("\e")
      expect(check_err.string).to start_with("check-ids: not in")
    end

    it "exits 126 when a file could not be read, and marks the document undecided" do
      checker = double("check ids", call: result(passed: false, reason: "defined_absent", undecided: true, message: "check-ids: x can't be read (Errno::EACCES)"))

      expect(wired(checker).step_check_ids(**keywords)).to eq(exit_code: 126)
      output.truncate(0)
      output.rewind
      expect(wired(checker).step_check_ids(**keywords, json: true)).to eq(exit_code: 126)
      expect(JSON.parse(output.string)).to include("reason" => "defined_absent", "undecided" => true)
    end

    it "prints one document with --json, on stdout whatever the verdict" do
      checker = double("check ids", call: result(passed: false, missing: ["R2"], reason: "uncovered", message: "check-ids: not in /art/plan.md: R2"))

      expect(wired(checker).step_check_ids(**keywords, json: true)).to eq(exit_code: 1)

      expect(JSON.parse(output.string)).to eq("schema_version" => 1, "ok" => false, "prefixes" => ["R"], "defined" => ["R1"], "covered" => ["R1"], "missing" => ["R2"],
        "reason" => "uncovered", "undecided" => false, "defined_path" => "/art/req.md", "covered_path" => "/art/plan.md")
      expect(check_err.string).to eq("")
    end

    it "turns a regex that runs out of time into one check-ids line and exit 126" do
      checker = double("check ids", call: result(passed: false, reason: "regex_timeout", undecided: true, message: "check-ids: --each-line-matches /(a+)+$/ took too long on a line"))

      expect(wired(checker).step_check_ids(**keywords, line_regex: /(a+)+$/)).to eq(exit_code: 126)

      expect(check_err.string).to match(/\Acheck-ids: --each-line-matches .* took too long on a line\n\z/)
    end

    it "reports a regex that runs out of time as regex_timeout in --json" do
      checker = double("check ids", call: result(passed: false, reason: "regex_timeout", undecided: true, message: "check-ids: --each-line-matches /(a+)+$/ took too long on a line"))

      expect(wired(checker).step_check_ids(**keywords, line_regex: /(a+)+$/, json: true)).to eq(exit_code: 126)

      expect(JSON.parse(output.string)).to include("ok" => false, "reason" => "regex_timeout", "undecided" => true, "defined_path" => "/art/req.md")
    end
  end

  describe "#list" do
    it "lists only the ids, one per line" do
      allow(catalog).to receive(:list).and_return([
        {"id" => "bad", "title" => "bad", "source" => "global", "path" => "/defs/bad.yml", "problems" => ["steps must be a mapping"]},
        {"id" => "rpiv", "title" => "Research, Plan, Implement, Verify", "source" => "builtin", "path" => "/lib/rpiv.yml", "problems" => []}
      ])

      command.list

      expect(output.string).to eq("bad\nrpiv\n")
    end

    it "prints a table of id, source and description with --table, marking one that is not valid" do
      allow(catalog).to receive(:list).and_return([
        {"id" => "bad", "title" => "bad", "source" => "global", "path" => "/defs/bad.yml", "problems" => ["steps must be a mapping"]},
        {"id" => "rpiv", "title" => "Research, Plan, Implement, Verify", "source" => "builtin", "path" => "/lib/rpiv.yml", "problems" => []}
      ])

      command.list(table: true)

      expect(output.string).to eq(
        "ID    SOURCE   DESCRIPTION\n" \
        "bad   global   INVALID: steps must be a mapping\n" \
        "rpiv  builtin  Research, Plan, Implement, Verify\n"
      )
    end

    it "prefers the description over the title with --table" do
      allow(catalog).to receive(:list).and_return([
        {"id" => "rpiv", "title" => "RPIV", "description" => "One feature end to end.", "source" => "builtin", "path" => "/lib/rpiv.yml", "problems" => []}
      ])

      command.list(table: true)

      expect(output.string).to include("rpiv")
      expect(output.string).to include("One feature end to end.")
      expect(output.string).not_to include("RPIV")
    end

    it "lists the definitions as one document" do
      entries = [{"id" => "rpiv", "title" => "RPIV", "source" => "builtin", "path" => "/lib/rpiv.yml", "problems" => []}]
      allow(catalog).to receive(:list).and_return(entries)

      command.list(json: true)

      expect(json).to eq("schema_version" => 1, "ok" => true, "workflows" => entries)
    end

    it "prints the version after use_when, and has it in the JSON" do
      data = Workspace::WorkflowDefinition.parse("use_when: Go.\nversion: 4\nsteps:\n  a:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
      allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(data)

      command.show(id: "flow")
      expect(output.string).to include("Use when: Go.\nVersion: 4\n")

      output.truncate(0)
      output.rewind
      command.show(id: "flow", json: true)
      expect(json.dig("workflow", "version")).to eq(4)
    end

    it "prints no Version line when unset" do
      data = Workspace::WorkflowDefinition.parse("steps:\n  a:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
      allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(data)

      command.show(id: "flow")

      expect(output.string).not_to include("Version:")
    end

    it "prints one Needs line when the definition declares needs, and none otherwise" do
      with = Workspace::WorkflowDefinition.parse("needs:\n  programs: [gh]\n  remotes: [origin]\n  workspace: {workflow: 70}\nsteps:\n  a:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
      allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(with)
      command.show(id: "flow")
      expect(output.string).to include("Needs: programs gh; remotes origin; workspace workflow 70\n")

      output.truncate(0)
      output.rewind
      command.show(id: "flow", json: true)
      expect(JSON.parse(output.string).dig("workflow", "needs")).to eq("programs" => ["gh"], "remotes" => ["origin"], "workspace" => {"workflow" => 70})

      output.truncate(0)
      output.rewind
      without = Workspace::WorkflowDefinition.parse("steps:\n  a:\n    prompt: Go.\n", id: "plain", source: "global", path: "/defs/plain.yml")
      allow(catalog).to receive(:resolve).with("plain", project: anything).and_return(without)
      command.show(id: "plain")
      expect(output.string).not_to include("Needs:")
    end

    it "says so when there are none" do
      allow(catalog).to receive(:list).and_return([])

      command.list

      expect(output.string).to eq("No workflows.\n")
    end

    it "says so when there are none with --table, instead of a header" do
      allow(catalog).to receive(:list).and_return([])

      command.list(table: true)

      expect(output.string).to eq("No workflows.\n")
    end
  end

  describe "#show" do
    it "prints use_when and applies_to of one definition" do
      data = Workspace::WorkflowDefinition.parse("use_when: Feedback to act on.\napplies_to: [github_pr, branch]\nsteps:\n  a:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml")
      allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(data)

      command.show(id: "flow")

      expect(output.string).to include("Use when: Feedback to act on.\nApplies to: github_pr, branch\n")
    end

    it "says so when there are none" do
      allow(catalog).to receive(:list).and_return([])

      command.show

      expect(output.string).to eq("No workflows.\n")
    end

    it "prints one definition: where it came from, its inputs and what each step does" do
      allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(definition)

      command.show(id: "flow")

      expect(output.string).to eq(<<~TEXT)
        flow — Flow
        (global, /defs/flow.yml)
        Plan, then verify.

        Inputs
          task * What to build
          spec

        Steps
          plan         produces plan.md · gate: approve
          verify       uses test-db · check · on fail: back to plan, 2 time(s) · continues the conversation
      TEXT
    end

    it "says which steps continue on a repeated failure" do
      data = Workspace::WorkflowDefinition.parse("steps:\n  a:\n    prompt: Go.\n    on_repeat: continue\n  b:\n    prompt: Go.\n    on_repeat: stop\n", id: "flow", source: "global", path: "/defs/flow.yml")
      allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(data)

      command.show(id: "flow")

      expect(output.string.lines.grep(/on repeat/)).to eq(["  a            on repeat: continue\n"])
    end

    it "prints one definition as a document, with its source, path and hash" do
      allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(definition)

      command.show(id: "flow", json: true)

      expect(json).to eq("schema_version" => 1, "ok" => true,
        "workflow" => definition.to_h.merge("effective_stall" => 600, "stall_source" => "default").merge("inputs" => definition.to_h["inputs"].merge("task" => definition.to_h["inputs"]["task"].merge("fills_from_branch" => true))).merge("source" => "global", "project" => nil, "path" => "/defs/flow.yml", "sha256" => definition.sha256, "resolved_sha256" => definition.resolved_sha256))
    end
  end

  describe "#graph" do
    before { allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(definition) }

    let(:model) { Workspace::WorkflowGraph.build(definition.to_h).to_h }

    it "draws ascii by default" do
      command.graph(id: "flow")

      expect(output.string).to eq(Workspace::WorkflowGraphAscii.render(model))
    end

    it "draws mermaid and dot" do
      command.graph(id: "flow", format: "mermaid")
      command.graph(id: "flow", format: "dot")

      expect(output.string).to eq(Workspace::WorkflowGraphMermaid.render(model) + Workspace::WorkflowGraphDot.render(model))
    end

    it "prints the workflow id and the marks for --format line" do
      command.graph(id: "flow", format: "line")

      expect(output.string).to eq("flow #{Workspace::WorkflowGraphLine.render(model)}\n")
    end

    it "escapes the id it prefixes to the line" do
      allow(catalog).to receive(:resolve).with("a\e[31mb", project: anything).and_return(definition)

      command.graph(id: "a\e[31mb", format: "line")

      expect(output.string).not_to include("\e")
    end

    it "prints the model under graph for --format json and --json alike" do
      command.graph(id: "flow", format: "json")
      first = output.string.dup
      output.truncate(0)
      output.rewind
      command.graph(id: "flow", json: true)

      expect(output.string).to eq(first)
      expect(json).to eq("schema_version" => 1, "ok" => true, "graph" => JSON.parse(JSON.generate(model)),
        "source" => "global", "path" => "/defs/flow.yml")
    end

    it "uses the renderers it was given" do
      renderer = double("renderer", render: "drawn")
      drawing = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
        process_tree: process_tree, lock_holder: lock_holder, graph_renderers: {"ascii" => renderer}, output: output)

      drawing.graph(id: "flow")

      expect(output.string).to eq("drawn\n")
    end

    it "passes the project to the catalog" do
      allow(catalog).to receive(:resolve).with("flow", project: "web").and_return(definition)

      command.graph(id: "flow", project: "web")

      expect(catalog).to have_received(:resolve).with("flow", project: "web")
    end

    it "refuses an unknown format, naming the formats" do
      expect { command.graph(id: "flow", format: "svg") }.to raise_error(Workspace::UsageError, /mermaid, dot, ascii, json, line/)
    end

    it "draws a definition graph uncolored even on a terminal, whose nodes have no state" do
      allow(output).to receive(:tty?).and_return(true)

      command.graph(id: "flow", no_color: false)

      expect(output.string).to eq(Workspace::WorkflowGraphAscii.render(model))
      expect(output.string).not_to include("\e")
    end

    it "refuses --json with --format line" do
      expect { command.graph(id: "flow", format: "line", json: true) }.to raise_error(Workspace::UsageError, /--json prints the graph as json/)
      expect(output.string).to be_empty
    end

    it "refuses --watch with --format line" do
      expect { command.graph(id: "flow", format: "line", run: "wr_simulated", watch: true) }.to raise_error(Workspace::UsageError, /--watch draws ascii/)
    end

    it "refuses --json with another format" do
      expect { command.graph(id: "flow", format: "dot", json: true) }.to raise_error(Workspace::UsageError, /--json prints the graph as json/)
      expect(output.string).to be_empty
    end

    it "raises the catalog's unknown_workflow for an unknown id" do
      allow(catalog).to receive(:resolve).with("nope", project: anything).and_raise(Workspace::Error.new("No workflow nope.", code: "unknown_workflow"))

      expect { command.graph(id: "nope") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workflow") }
    end

    describe "with run:" do
      let(:looped) { JSON.parse(File.read(File.join(PROJECT_ROOT, "spec/fixtures/workflow_runs/looped_twice.json"))) }
      let(:looped_run) { Workspace::WorkflowRun.from_h(looped) }
      let(:marked) { Workspace::WorkflowGraphStates.mark(Workspace::WorkflowGraph.build(looped_run.definition).to_h, looped_run) }

      it "draws the run's stored definition marked with its states, without reading the catalog" do
        allow(store).to receive(:run).with("wr_simulated").and_return(looped_run)
        allow(catalog).to receive(:resolve)

        command.graph(id: "rpiv", run: "wr_simulated")

        expect(output.string).to eq(Workspace::WorkflowGraphAscii.render(marked))
        expect(catalog).not_to have_received(:resolve)
      end

      describe "with --json" do
        let(:row) { {"id" => "wr_simulated", "current" => {}} }
        let(:now) { {"since" => nil, "reason" => {"code" => "working", "text" => "An agent is working on it."}, "waiting_on" => "agent"} }

        before { allow(store).to receive(:run).with("wr_simulated").and_return(looped_run) }

        it "prints the marked model under graph, with now on the current step node built from the status row" do
          allow(status).to receive(:run).with("wr_simulated").and_return("runs" => [row], "warnings" => [])
          allow(Workspace::WorkflowGraphNow).to receive(:build).with(row: row, run: looped_run).and_return(now)

          command.graph(id: "rpiv", run: "wr_simulated", json: true)

          nodes = json["graph"]["nodes"]
          expect(nodes.find { |node| node["id"] == "verify" }).to include("state" => "current", "passes" => 0, "attempts" => 3, "now" => now)
          expect(nodes.count { |node| node.key?("now") }).to eq(1)
        end

        it "still draws the graph, without now, when status raises a Workspace::Error" do
          allow(status).to receive(:run).and_raise(Workspace::Error.new("gone", code: "unknown_run"))

          command.graph(id: "rpiv", run: "wr_simulated", json: true)

          nodes = json["graph"]["nodes"]
          expect(nodes.find { |node| node["id"] == "verify" }).to include("state" => "current")
          expect(nodes.none? { |node| node.key?("now") }).to be(true)
        end

        it "does not ask status for ascii, mermaid, dot or line" do
          allow(status).to receive(:run)

          %w[ascii mermaid dot line].each { |format| command.graph(id: "rpiv", run: "wr_simulated", format: format) }

          expect(status).not_to have_received(:run)
        end

        it "refuses a run of another workflow before asking status" do
          allow(status).to receive(:run)

          expect { command.graph(id: "explore", run: "wr_simulated", json: true) }.to raise_error(Workspace::UsageError, /is of workflow "rpiv"/)
          expect(status).not_to have_received(:run)
        end
      end

      describe "with watch:" do
        let(:sleeps) { [] }
        let(:completed_run) { Workspace::WorkflowRun.from_h(looped.merge("state" => "completed")) }
        let(:watching) do
          described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workflow_config: workflow_config, store: store, panes: panes, files: nil, run_files: nil,
            process_tree: process_tree, lock_holder: lock_holder, pid: 4242, watch_loop: Workspace::WatchLoop.new(output: output, sleeper: ->(seconds) { sleeps << seconds }), output: output)
        end

        it "draws a frame per change, stops after the finished one and sleeps once between" do
          allow(store).to receive(:run).with("wr_simulated").and_return(looped_run, completed_run)

          expect(watching.graph(id: "rpiv", run: "wr_simulated", watch: true, interval: 5)).to eq(exit_code: 0)

          expect(output.string).to include(Workspace::WorkflowGraphAscii.render(marked))
          expect(output.string).to include("[passed")
          expect(sleeps).to eq([5])
          expect(store).to have_received(:run).twice
        end

        it "draws an already finished run once, without sleeping" do
          allow(store).to receive(:run).with("wr_simulated").and_return(completed_run)

          expect(watching.graph(id: "rpiv", run: "wr_simulated", watch: true)).to eq(exit_code: 0)

          expect(sleeps).to be_empty
          expect(store).to have_received(:run).once
        end

        it "returns exit 0 on Ctrl-C from the sleeper" do
          allow(store).to receive(:run).with("wr_simulated").and_return(looped_run)
          interrupting = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workflow_config: workflow_config, store: store, panes: panes, files: nil, run_files: nil,
            process_tree: process_tree, lock_holder: lock_holder, pid: 4242, watch_loop: Workspace::WatchLoop.new(output: output, sleeper: ->(_) { raise Interrupt }), output: output)

          expect(interrupting.graph(id: "rpiv", run: "wr_simulated", watch: true)).to eq(exit_code: 0)
        end

        it "raises unknown_run when the run is gone on a later read" do
          gone = Workspace::Error.new("No workflow run \"wr_simulated\".", code: "unknown_run")
          calls = 0
          allow(store).to receive(:run).with("wr_simulated") { ((calls += 1) == 1) ? looped_run : raise(gone) }

          expect { watching.graph(id: "rpiv", run: "wr_simulated", watch: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }
        end

        it "refuses watch without a run, with json, or with a format other than ascii" do
          expect { watching.graph(id: "rpiv", watch: true) }.to raise_error(Workspace::UsageError, /--watch needs --run/)
          expect { watching.graph(id: "rpiv", run: "wr_simulated", watch: true, json: true) }.to raise_error(Workspace::UsageError, /cannot be combined with --json/)
          expect { watching.graph(id: "rpiv", run: "wr_simulated", watch: true, format: "dot") }.to raise_error(Workspace::UsageError, /draws ascii/)
        end
      end

      describe "coloring, on a tty with NO_COLOR unset" do
        subject(:command) do
          described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workflow_config: workflow_config, store: store, panes: panes, files: nil, run_files: nil,
            process_tree: process_tree, lock_holder: lock_holder, output: output, env: color_env)
        end

        let(:color_env) { {} }

        before do
          allow(store).to receive(:run).with("wr_simulated").and_return(looped_run)
          allow(output).to receive(:tty?).and_return(true)
        end

        it "colors the ascii render by node state" do
          command.graph(id: "rpiv", run: "wr_simulated")

          expect(output.string).to eq(Workspace::WorkflowGraphAscii.render(marked, color: true))
          expect(output.string).to include("\e[92m")
        end

        it "colors the line render's marks by node state" do
          command.graph(id: "rpiv", run: "wr_simulated", format: "line")

          expect(output.string).to eq("rpiv #{Workspace::WorkflowGraphLine.render(marked, color: true)}\n")
        end

        it "draws the watch frames colored like a one-shot render" do
          watching = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workflow_config: workflow_config, store: store, panes: panes, files: nil, run_files: nil,
            process_tree: process_tree, lock_holder: lock_holder, pid: 4242, watch_loop: Workspace::WatchLoop.new(output: output, sleeper: ->(_) { raise Interrupt }), output: output, env: color_env)

          watching.graph(id: "rpiv", run: "wr_simulated", watch: true)

          expect(output.string).to include(Workspace::WorkflowGraphAscii.render(marked, color: true))
        end

        it "draws the watch frames plain under no_color: true" do
          watching = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workflow_config: workflow_config, store: store, panes: panes, files: nil, run_files: nil,
            process_tree: process_tree, lock_holder: lock_holder, pid: 4242, watch_loop: Workspace::WatchLoop.new(output: output, sleeper: ->(_) { raise Interrupt }), output: output, env: color_env)

          watching.graph(id: "rpiv", run: "wr_simulated", watch: true, no_color: true)

          expect(output.string).to include(Workspace::WorkflowGraphAscii.render(marked))
          expect(output.string).not_to include("\e[9")
        end

        it "draws plain under no_color: true" do
          command.graph(id: "rpiv", run: "wr_simulated", no_color: true)

          expect(output.string).to eq(Workspace::WorkflowGraphAscii.render(marked))
          expect(output.string).not_to include("\e")
        end

        it "draws the line format plain under no_color: true" do
          command.graph(id: "rpiv", run: "wr_simulated", format: "line", no_color: true)

          expect(output.string).to eq("rpiv #{Workspace::WorkflowGraphLine.render(marked)}\n")
        end

        it "leaves mermaid and dot uncolored" do
          command.graph(id: "rpiv", run: "wr_simulated", format: "mermaid")
          command.graph(id: "rpiv", run: "wr_simulated", format: "dot")

          expect(output.string).to eq(Workspace::WorkflowGraphMermaid.render(marked) + Workspace::WorkflowGraphDot.render(marked))
          expect(output.string).not_to include("\e[9")
        end

        it "carries no escape code in any --json field" do
          row = {"id" => "wr_simulated", "current" => {}}
          allow(status).to receive(:run).with("wr_simulated").and_return("runs" => [row], "warnings" => [])
          allow(Workspace::WorkflowGraphNow).to receive(:build).and_return({"since" => nil})

          command.graph(id: "rpiv", run: "wr_simulated", json: true)

          expect(JSON.generate(json)).not_to include("\\u001b", "\e")
        end

        it "draws plain on a pipe" do
          allow(output).to receive(:tty?).and_return(false)

          command.graph(id: "rpiv", run: "wr_simulated")

          expect(output.string).not_to include("\e")
        end

        it "draws plain when NO_COLOR is set, and colored again when it is empty" do
          plain = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workflow_config: workflow_config, store: store, panes: panes, files: nil, run_files: nil,
            process_tree: process_tree, lock_holder: lock_holder, output: output, env: {"NO_COLOR" => "1"})
          plain.graph(id: "rpiv", run: "wr_simulated")
          expect(output.string).not_to include("\e")

          output.truncate(0)
          output.rewind
          colored = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workflow_config: workflow_config, store: store, panes: panes, files: nil, run_files: nil,
            process_tree: process_tree, lock_holder: lock_holder, output: output, env: {"NO_COLOR" => ""})
          colored.graph(id: "rpiv", run: "wr_simulated")
          expect(output.string).to include("\e[92m")
        end
      end

      it "raises the store's unknown_run for an unknown run" do
        allow(store).to receive(:run).with("wr_nope").and_raise(Workspace::Error.new("No workflow run \"wr_nope\".", code: "unknown_run"))

        expect { command.graph(id: "rpiv", run: "wr_nope") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }
      end

      it "refuses a run of another workflow by its workflow key" do
        allow(store).to receive(:run).with("wr_simulated").and_return(looped_run)

        expect { command.graph(id: "demo", run: "wr_simulated") }.to raise_error(Workspace::UsageError, /of workflow "rpiv", not "demo"/)
        expect(output.string).to be_empty
      end

      it "falls back to the stored definition's id for a legacy run with no workflow key" do
        legacy = Workspace::WorkflowRun.from_h(looped.except("workflow"))
        allow(store).to receive(:run).with("wr_simulated").and_return(legacy)

        expect { command.graph(id: "demo", run: "wr_simulated") }.to raise_error(Workspace::UsageError, /of workflow "rpiv", not "demo"/)
        command.graph(id: "rpiv", run: "wr_simulated")
        expect(output.string).to eq(Workspace::WorkflowGraphAscii.render(marked))
      end
    end
  end

  describe "#show stall" do
    def stall_definition(stall)
      Workspace::WorkflowDefinition.parse("#{"stall: #{stall}\n" if stall}steps:\n  a:\n    prompt: Go.\n", id: "flow", source: "global", path: "/defs/flow.yml").tap do |defn|
        allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(defn)
      end
    end

    it "prints the definition's own stall, between the sections" do
      stall_definition("20m")
      command.show(id: "flow")
      expect(output.string).to include("Stall: 20m\n\nSteps")
    end

    it "prints no Stall line when the definition sets none" do
      stall_definition(nil)
      command.show(id: "flow")
      expect(output.string).not_to include("Stall:")
    end

    it "prints no Stall line when the definition's stall is the default" do
      stall_definition("10m")
      command.show(id: "flow")
      expect(output.string).not_to include("Stall:")
    end

    context "when the default is off" do
      let(:default_stall) { nil }

      it "prints no Stall line when the definition sets none" do
        stall_definition(nil)
        command.show(id: "flow")
        expect(output.string).not_to include("Stall:")
      end

      it "prints the definition's own stall when the default is off" do
        stall_definition("20m")
        command.show(id: "flow")
        expect(output.string).to include("Stall: 20m\n\nSteps")
      end

      it "gives a null effective stall in JSON" do
        stall_definition(nil)
        command.show(id: "flow", json: true)
        expect(json["workflow"]).to include("effective_stall" => nil, "stall_source" => "default")
      end
    end

    it "gives the definition's stall in JSON" do
      stall_definition("20m")
      command.show(id: "flow", json: true)
      expect(json["workflow"]).to include("stall" => 1200, "effective_stall" => 1200, "stall_source" => "definition")
    end

    it "gives the default in JSON" do
      stall_definition(nil)
      command.show(id: "flow", json: true)
      expect(json["workflow"]).to include("stall" => nil, "effective_stall" => 600, "stall_source" => "default")
    end
  end

  describe "#show wrapping" do
    def narrow_definition(yaml)
      Workspace::WorkflowDefinition.parse(yaml, id: "flow", source: "global", path: "/defs/flow.yml").tap do |defn|
        allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(defn)
      end
    end

    def narrow_command
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
        process_tree: process_tree, lock_holder: lock_holder, workflow_config: workflow_config, columns: -> { 40 }, output: output)
    end

    it "wraps a long description to the width" do
      narrow_definition("title: Flow\ndescription: One two three four five six seven eight nine ten\nsteps:\n  a:\n    prompt: Go.\n")
      narrow_command.show(id: "flow")

      expect(output.string).to eq(<<~TEXT)
        flow — Flow
        (global, /defs/flow.yml)
        One two three four five six seven eight
        nine ten

        Steps
          a
      TEXT
    end

    it "hangs a wrapped use_when under its text, not its label" do
      narrow_definition("title: Flow\nuse_when: Feedback to act on, even when it stings a little bit today.\nsteps:\n  a:\n    prompt: Go.\n")
      narrow_command.show(id: "flow")

      expect(output.string).to eq(<<~TEXT)
        flow — Flow
        (global, /defs/flow.yml)
        Use when: Feedback to act on, even when
                  it stings a little bit today.

        Steps
          a
      TEXT
    end

    it "wraps an input's description under its column, and marks required inputs" do
      narrow_definition(%(title: Flow\ninputs:\n  task: {description: "What to build, and where it comes from when the branch has one.", required: true}\n  spec:\nsteps:\n  a:\n    prompt: Go.\n))
      narrow_command.show(id: "flow")

      expect(output.string).to eq(<<~TEXT)
        flow — Flow
        (global, /defs/flow.yml)

        Inputs
          task * What to build, and where it
                 comes from when the branch has
                 one.
          spec

        Steps
          a
      TEXT
    end

    it "sizes the input name column to the longest visible name" do
      narrow_definition("title: Flow\ninputs:\n  pr: {required: true}\n  branch: {description: X}\nsteps:\n  a:\n    prompt: Go.\n")
      narrow_command.show(id: "flow")

      expect(output.string).to eq(<<~TEXT)
        flow — Flow
        (global, /defs/flow.yml)

        Inputs
          pr *
          branch X

        Steps
          a
      TEXT
    end
    it "keeps a word wider than the width on its own line" do
      narrow_definition("title: Flow\ndescription: pneumonoultramicroscopicsilicovolcanoconiosis\nsteps:\n  a:\n    prompt: Go.\n")
      narrow_command.show(id: "flow")

      expect(output.string).to eq(<<~TEXT)
        flow — Flow
        (global, /defs/flow.yml)
        pneumonoultramicroscopicsilicovolcanoconiosis

        Steps
          a
      TEXT
    end

    it "keeps one word per line when the width is narrower than a step's column" do
      narrow_definition("title: Flow\nsteps:\n  a:\n    prompt: Go.\n    produces: [plan.md]\n")
      narrow = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
        process_tree: process_tree, lock_holder: lock_holder, workflow_config: workflow_config, columns: -> { 8 }, output: output)
      narrow.show(id: "flow")

      expect(output.string).to eq(<<~TEXT)
        flow — Flow
        (global, /defs/flow.yml)

        Steps
          a            produces
                       plan.md
      TEXT
    end
  end

  describe "#show marking inputs a branch fills" do
    def shown_inputs(yaml)
      defn = Workspace::WorkflowDefinition.parse(yaml, id: "flow", source: "global", path: "/defs/flow.yml")
      allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(defn)
      before = Marshal.load(Marshal.dump(defn.to_h))
      command.show(id: "flow", json: true)
      expect(defn.to_h).to eq(before)
      json.dig("workflow", "inputs")
    end

    it "marks task and pr" do
      inputs = shown_inputs("inputs:\n  task:\n  pr:\n  other:\nsteps:\n  a:\n    prompt: Go.\n")
      expect(inputs["task"]).to include("fills_from_branch" => true)
      expect(inputs["pr"]).to include("fills_from_branch" => true)
      expect(inputs["other"]).not_to include("fills_from_branch")
    end

    it "marks task but not spec" do
      inputs = shown_inputs("inputs:\n  task:\n  spec:\nsteps:\n  a:\n    prompt: Go.\n")
      expect(inputs["task"]).to include("fills_from_branch" => true)
      expect(inputs["spec"]).not_to include("fills_from_branch")
    end

    it "marks nothing when neither is declared" do
      inputs = shown_inputs("inputs:\n  spec:\nsteps:\n  a:\n    prompt: Go.\n")
      expect(inputs.values.flat_map(&:keys)).not_to include("fills_from_branch")
    end
  end

  describe "#show of a project's definition" do
    let(:project_definition) { Workspace::WorkflowDefinition.parse("title: Team\nsteps:\n  a:\n    prompt: P\n", id: "team", source: "project", path: "/cfg/projects/app/workflows/team.yml") }

    it "names the project in the document, and the scope in the text" do
      allow(catalog).to receive(:resolve).with("team", project: "app").and_return(project_definition)

      command.show(id: "team", json: true, project: "app")
      expect(json["workflow"]).to include("source" => "project", "project" => "app", "path" => "/cfg/projects/app/workflows/team.yml")

      output.truncate(0)
      output.rewind
      command.show(id: "team", project: "app")
      expect(output.string.lines.take(2)).to eq(["team — Team\n", "(project, /cfg/projects/app/workflows/team.yml)\n"])
    end
  end

  describe "#run" do
    before { allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(definition) }

    it "starts the run in the workspace's Claude pane and reports where it stands" do
      allow(panes).to receive(:default_pane).with("app").and_return("%5")
      allow(engine).to receive(:start).and_return("id" => "wr_1", "workspace" => "app")
      allow(status).to receive(:run).with("wr_1").and_return("runs" => [shown], "warnings" => [])

      row = command.run(id: "flow", workspace: "app", worktree: "/src/app", inputs: {"task" => "X-1"}, note: "Small.")

      expect(engine).to have_received(:start).with(definition: definition, actor: "person", via: nil, workspace: "app", worktree: "/src/app", inputs: {"task" => "X-1"}, pane: "%5", note: "Small.")
      expect(row).to eq("workspace" => "app", "outcome" => "started", "reason" => nil, "message" => nil, "run" => shown, "inputs_from" => {})
      expect(output.string).to eq("wr_1  flow  app  running  step plan (attempt 1), running\n")
    end

    it "starts the run from a definition it is given without asking the catalog" do
      other = instance_double(Workspace::WorkflowDefinition, to_h: {"id" => "flow"})
      allow(catalog).to receive(:resolve).and_raise("catalog must not be asked")
      allow(panes).to receive(:default_pane).with("app").and_return("%5")
      allow(engine).to receive(:start).and_return("id" => "wr_1", "workspace" => "app")
      allow(status).to receive(:run).with("wr_1").and_return("runs" => [shown], "warnings" => [])

      command.run(id: "flow", workspace: "app", worktree: "/src/app", definition: other)

      expect(catalog).not_to have_received(:resolve)
      expect(engine).to have_received(:start).with(hash_including(definition: other))
    end

    it "loads a definition file through the catalog and runs it without a find" do
      loaded = instance_double(Workspace::WorkflowDefinition, id: "from-file", to_h: {"id" => "from-file"})
      allow(catalog).to receive(:load_file!).with("x/f.yml", project: "proj").and_return(loaded)
      allow(catalog).to receive(:resolve).and_raise("catalog must not be asked")
      allow(panes).to receive(:default_pane).with("app").and_return("%5")
      allow(engine).to receive(:start).and_return("id" => "wr_1", "workspace" => "app")
      allow(status).to receive(:run).with("wr_1").and_return("runs" => [shown], "warnings" => [])

      command.run(file: "x/f.yml", workspace: "app", worktree: "/src/app", project: "proj")

      expect(catalog).to have_received(:load_file!).with("x/f.yml", project: "proj")
      expect(engine).to have_received(:start).with(hash_including(definition: loaded))
    end

    it "names a dry run of a file by the loaded definition's id" do
      loaded = instance_double(Workspace::WorkflowDefinition, id: "from-file", to_h: {"id" => "from-file"})
      allow(catalog).to receive(:load_file!).and_return(loaded)
      allow(panes).to receive(:default_pane).and_return("%5")
      allow(engine).to receive(:preflight).and_return("step" => "plan", "inputs" => {}, "packs" => [])

      row = command.run(file: "x/f.yml", workspace: "app", worktree: "/src/app", dry_run: true)

      expect(row["workflow"]).to eq("from-file")
      expect(output.string).to start_with("Would start from-file in app")
    end

    it "refuses a file that names no id" do
      allow(catalog).to receive(:load_file!)
        .and_raise(Workspace::UsageError, "x/f.yml has no workflow id: add an `id:` key to the YAML, or name the file after its id (ID.yml).")

      expect { command.run(file: "x/f.yml", workspace: "app", worktree: "/src/app") }
        .to raise_error(Workspace::UsageError, "x/f.yml has no workflow id: add an `id:` key to the YAML, or name the file after its id (ID.yml).")
    end

    it "resolves a pane the caller named" do
      allow(panes).to receive(:locate).with("app", "0.1").and_return("%7")
      allow(engine).to receive(:start).and_return("id" => "wr_1", "workspace" => "app")
      allow(status).to receive(:run).and_return("runs" => [shown], "warnings" => [])

      command.run(id: "flow", workspace: "app", worktree: "/src/app", pane: "0.1")

      expect(engine).to have_received(:start).with(hash_including(pane: "%7"))
    end

    it "reports a run whose first step could not be started as failed, with why and what to do" do
      allow(panes).to receive(:default_pane).and_return("%5")
      allow(engine).to receive(:start).and_return("id" => "wr_1", "workspace" => "app")
      stuck = shown("state" => "waiting", "current" => {"step" => "plan", "attempt" => 1, "state" => "waiting", "flags" => [],
                                                        "reason" => reason("pane_gone", {"kind" => "dispatch", "step" => "plan", "pane" => "%5", "workspace" => "app", "message" => "no pane %5"},
                                                          [{"action" => "workflow resume", "args" => ["wr_1"], "needs" => []}])})
      allow(status).to receive(:run).and_return("runs" => [stuck], "warnings" => [])

      row = command.run(id: "flow", workspace: "app", worktree: "/src/app")

      expect(row).to include("outcome" => "failed", "reason" => "pane_gone", "message" => "no pane %5")
      expect(output.string).to eq(
        "wr_1  flow  app  waiting  step plan (attempt 1), waiting\n" \
        "  pane_gone: pane %5 of app is not running: no pane %5\n" \
        "    workspace workflow resume wr_1\n"
      )
    end

    it "only checks with dry_run: no daemon is started and no run is made" do
      allow(panes).to receive(:default_pane).with("app", start_daemon: false).and_return(nil)
      allow(engine).to receive(:preflight).with(definition: definition, workspace: "app", worktree: "/src/app", inputs: {"task" => "X"}, pane: nil)
        .and_return("workflow" => "flow", "step" => "plan", "inputs" => {"task" => "X", "spec" => ""}, "packs" => ["play/binding"])

      row = command.run(id: "flow", workspace: "app", worktree: "/src/app", inputs: {"task" => "X"}, dry_run: true)

      line = "Would start flow in app at step plan (its agent daemon is not running; starting the run starts it and picks the Claude pane)."
      expect(row).to eq("workspace" => "app", "outcome" => "dry_run", "reason" => nil, "message" => line, "workflow" => "flow", "step" => "plan", "pane" => nil,
        "inputs" => {"task" => "X", "spec" => ""}, "packs" => ["play/binding"], "inputs_from" => {})
      expect(output.string).to eq("#{line}\n")
    end

    it "does not ask for the Claude pane on a dry run with find_pane: false and no pane" do
      allow(panes).to receive(:default_pane)
      allow(engine).to receive(:preflight).with(definition: definition, workspace: "app", worktree: "/src/app", inputs: {"task" => "X"}, pane: nil)
        .and_return("workflow" => "flow", "step" => "plan", "inputs" => {"task" => "X"}, "packs" => [])

      row = command.run(id: "flow", workspace: "app", worktree: "/src/app", inputs: {"task" => "X"}, dry_run: true, find_pane: false)

      line = "Would start flow in app at step plan, in the Claude pane --headless finds or starts."
      expect(panes).not_to have_received(:default_pane)
      expect(row).to include("message" => line, "pane" => nil)
      expect(output.string).to eq("#{line}\n")
    end

    it "asks for the Claude pane on a dry run by default" do
      allow(panes).to receive(:default_pane).with("app", start_daemon: false).and_return("%3")
      allow(engine).to receive(:preflight).with(definition: definition, workspace: "app", worktree: "/src/app", inputs: {"task" => "X"}, pane: "%3")
        .and_return("workflow" => "flow", "step" => "plan", "inputs" => {"task" => "X"}, "packs" => [])

      row = command.run(id: "flow", workspace: "app", worktree: "/src/app", inputs: {"task" => "X"}, dry_run: true)

      expect(panes).to have_received(:default_pane).with("app", start_daemon: false)
      expect(row).to include("message" => "Would start flow in app at step plan in pane %3.", "pane" => "%3")
    end

    context "with fill_from_branch" do
      let(:branch_inputs) { instance_double(Workspace::WorkflowBranchInputs) }
      let(:pr_filled) { {"task" => "#12: Fix it", "pr" => "12"} }
      let(:pr_from) { {"task" => "pull_request", "pr" => "pull_request"} }
      let(:filling) do
        described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
          branch_inputs: branch_inputs, process_tree: process_tree, lock_holder: lock_holder, output: output)
      end

      before do
        allow(panes).to receive(:default_pane).and_return("%5")
        allow(engine).to receive(:start).and_return("id" => "wr_1", "workspace" => "app")
        allow(engine).to receive(:preflight).and_return("step" => "plan", "inputs" => pr_filled, "packs" => [])
        allow(status).to receive(:run).and_return("runs" => [shown], "warnings" => [])
      end

      it "passes the same pull request fill to a dry run and a real run" do
        allow(branch_inputs).to receive(:call).with(definition, "/src/app", {}).and_return([pr_filled, pr_from])

        dry = filling.run(id: "flow", workspace: "app", worktree: "/src/app", dry_run: true, fill_from_branch: true)
        real = filling.run(id: "flow", workspace: "app", worktree: "/src/app", fill_from_branch: true)

        expect(engine).to have_received(:preflight).with(hash_including(inputs: pr_filled))
        expect(engine).to have_received(:start).with(hash_including(inputs: pr_filled))
        expect(dry).to include("inputs_from" => pr_from, "message" => "Would start flow in app at step plan in pane %5. Fills task and pr from pull request #12.")
        expect(real).to include("inputs_from" => pr_from)
      end

      it "says a branch fill" do
        allow(branch_inputs).to receive(:call).and_return([{"task" => "Branch fix-x"}, {"task" => "branch"}])

        row = filling.run(id: "flow", workspace: "app", worktree: "/src/app", dry_run: true, fill_from_branch: true)

        expect(row["message"]).to end_with(" Fills task from branch fix-x.")
        expect(row["inputs_from"]).to eq("task" => "branch")
      end

      it "says a pr filled alone from a pull request" do
        allow(branch_inputs).to receive(:call).and_return([{"task" => "X-1", "pr" => "12"}, {"pr" => "pull_request"}])

        row = filling.run(id: "flow", workspace: "app", worktree: "/src/app", inputs: {"task" => "X-1"}, dry_run: true, fill_from_branch: true)

        expect(row["message"]).to end_with(" Fills pr from pull request #12.")
      end

      it "says a task filled alone from a pull request" do
        allow(branch_inputs).to receive(:call).and_return([{"task" => "#12: Fix it"}, {"task" => "pull_request"}])

        row = filling.run(id: "flow", workspace: "app", worktree: "/src/app", dry_run: true, fill_from_branch: true)

        expect(row["message"]).to end_with(" Fills task from pull request #12.")
      end

      it "names the pull request the task came from, not a pr given by --input" do
        allow(branch_inputs).to receive(:call).and_return([{"pr" => "99", "task" => "#12: Fix it"}, {"task" => "pull_request"}])

        row = filling.run(id: "flow", workspace: "app", worktree: "/src/app", inputs: {"pr" => "99"}, dry_run: true, fill_from_branch: true)

        expect(engine).to have_received(:preflight).with(hash_including(inputs: {"pr" => "99", "task" => "#12: Fix it"}))
        expect(row["message"]).to end_with(" Fills task from pull request #12.")
      end

      it "keeps an explicit input the fill left alone" do
        allow(branch_inputs).to receive(:call).and_return([{"task" => "X-1"}, {}])

        filling.run(id: "flow", workspace: "app", worktree: "/src/app", inputs: {"task" => "X-1"}, fill_from_branch: true)

        expect(engine).to have_received(:start).with(hash_including(inputs: {"task" => "X-1"}))
      end

      it "carries inputs_from on a parked row" do
        allow(branch_inputs).to receive(:call).and_return([pr_filled, pr_from])
        allow(filling).to receive(:caller_in_pane?).and_return(true)
        allow(panes).to receive(:parkable?).and_return(true)
        allow(filling).to receive(:park_resume).and_return("outcome" => "parked")

        row = filling.run(id: "flow", workspace: "app", worktree: "/src/app", caller_pane: "%5", fill_from_branch: true)

        expect(engine).to have_received(:start).with(hash_including(inputs: pr_filled, dispatch: false))
        expect(row).to eq("outcome" => "parked", "inputs_from" => pr_from)
      end

      it "does not ask the branch by default" do
        expect(branch_inputs).not_to receive(:call)

        row = filling.run(id: "flow", workspace: "app", worktree: "/src/app", inputs: {"task" => "X"})

        expect(row["inputs_from"]).to eq({})
      end
    end

    it "names the pane a dry run would use when the daemon is up" do
      allow(panes).to receive(:default_pane).with("app", start_daemon: false).and_return("%5")
      allow(engine).to receive(:preflight).and_return("step" => "plan", "inputs" => {}, "packs" => [])

      command.run(id: "flow", workspace: "app", worktree: "/src/app", dry_run: true)

      expect(output.string).to eq("Would start flow in app at step plan in pane %5.\n")
    end
  end

  describe "#show with an entry that has no source it could be read from" do
    it "lists it without raising" do
      allow(catalog).to receive(:list).and_return([
        {"id" => "mine", "title" => "mine", "source" => "global", "path" => "/defs/mine.yml", "problems" => ["/defs/mine.yml is a link to a file that is not there"]}
      ])

      command.show

      expect(output.string).to eq("mine\n")
    end
  end

  describe "#render" do
    let(:error_output) { StringIO.new }
    let(:tty) { Class.new(StringIO) { def tty? = true } }
    let(:rendered) do
      {"workflow" => "flow", "step" => "plan", "workspace" => "app", "worktree" => "/w/app", "inputs" => {"task" => "x"}, "gate" => "approve",
       "text" => "Plan x.\n\tdone\e[31m\n", "packs" => ["play/binding"], "run" => "wr_preview", "artifacts_dir" => "/w/app/.workflow/wr_preview",
       "instructions" => "/w/app/.workflow/wr_preview/steps/plan.1.prompt.md", "in_checkout" => true}
    end

    def build(out)
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
        process_tree: process_tree, lock_holder: lock_holder, output: out, error_output: error_output)
    end

    before do
      allow(catalog).to receive(:resolve).with("flow", project: anything).and_return(definition)
      allow(engine).to receive(:render).and_return(rendered)
    end

    it "writes the text as it is to a pipe, and the preview values and the gate to the error output" do
      build(output).render(id: "flow", step: "plan", workspace: "app", worktree: "/w/app", inputs: {"task" => "x"})

      expect(output.string).to eq("Plan x.\n\tdone\e[31m\n")
      expect(error_output.string).to include("{{run}} = wr_preview", "{{artifacts}} = /w/app/.workflow/wr_preview", "has gate: approve")
      expect(error_output.string).not_to include("{{workspace}}")
      expect(engine).to have_received(:render).with(definition: definition, step: "plan", workspace: "app", worktree: "/w/app", inputs: {"task" => "x"})
    end

    it "looks the workflow up in the project it is given, and in none without one" do
      allow(catalog).to receive(:resolve).and_return(definition)

      build(output).render(id: "flow", step: "plan", workspace: "app.worktree-fix", worktree: "/w/app", project: "app")
      build(output).render(id: "flow", step: "plan", workspace: nil, worktree: "/w/app")

      expect(catalog).to have_received(:resolve).with("flow", project: "app")
      expect(catalog).to have_received(:resolve).with("flow", project: nil)
    end

    it "escapes control characters, keeping tabs and lines, when the output is a terminal" do
      terminal = tty.new
      build(terminal).render(id: "flow", step: "plan", workspace: "app", worktree: "/w/app")

      expect(terminal.string).to eq("Plan x.\n\tdone\\e[31m\n")
    end

    it "shows the workspace as a preview and warns outside a checkout, when it has neither" do
      allow(engine).to receive(:render).and_return(rendered.merge("workspace" => "<workspace>", "in_checkout" => false))
      build(output).render(id: "flow", step: "plan", workspace: nil, worktree: "/w/x")

      expect(engine).to have_received(:render).with(hash_including(workspace: "<workspace>"))
      expect(error_output.string).to include("warning: /w/x is not in a git checkout", "{{workspace}} = <workspace>")
    end

    it "prints one document with the previews and warnings under --json, and nothing on the error output" do
      build(output).render(id: "flow", step: "plan", workspace: nil, worktree: "/w/app", json: true)
      doc = JSON.parse(output.string)

      expect(doc).to include("ok" => true, "schema_version" => 1, "workflow" => "flow", "step" => "plan", "gate" => "approve", "text" => rendered["text"],
        "packs" => ["play/binding"], "warnings" => [], "instructions_path" => rendered["instructions"])
      expect(doc["previews"].map { |each| each["name"] }).to eq(%w[run workspace artifacts])
      expect(error_output.string).to eq("")
    end

    it "lets an unknown workflow through as the catalog's error" do
      allow(catalog).to receive(:resolve).with("nope", project: anything).and_raise(Workspace::Error.new("No workflow nope.", code: "unknown_workflow"))

      expect { build(output).render(id: "nope", step: "plan", workspace: "app", worktree: "/w/app") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workflow") }
    end
  end

  describe "#status" do
    def workspace_scope(name) = Workspace::StatusScope::Scope.new(kind: :workspace, workspace: name)

    it "prints the guard's warnings, the run having gone on" do
      warned = shown("guard_warnings" => [{"code" => "config_changed", "step" => "plan", "attempt" => 2, "message" => "the config changed"}])
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [warned], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("warning: config_changed at step plan (attempt 2): the config changed\n")
    end

    it "prints the recovery hint of a guard stop, escaped, before the actions" do
      stopped = shown("state" => "waiting", "current" => {"step" => "plan", "attempt" => 1, "state" => "failed", "flags" => [],
                                                          "reason" => {"code" => "failed_check", "details" => {"step" => "plan", "cause" => "guard", "guard" => "head_moved", "code" => "head_moved"},
                                                                       "recovery" => "Move HEAD back to abc\e[31m123, then resume.", "actions" => [{"action" => "workflow resume", "args" => ["wr_1"], "needs" => []}]}})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [stopped], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  recovery: Move HEAD back to abc\\e[31m123, then resume.\n    workspace workflow resume wr_1\n")
      expect(output.string).not_to include("\e")
    end

    it "prints a line for each fan_out sibling under way after the cursor's, with its reason and flags" do
      gate = {"code" => "waiting_you", "details" => {"kind" => "gate", "step" => "lint", "artifacts" => []}}
      grouped = shown("current" => {"step" => "test", "attempt" => 1, "state" => "running", "reason" => nil, "flags" => []},
        "steps" => [{"id" => "lint", "state" => "passed", "group" => "checks", "attempt" => 1, "reason" => gate, "flags" => ["idle"]},
          {"id" => "test", "state" => "running", "group" => "checks", "attempt" => 1, "reason" => nil, "flags" => []},
          {"id" => "docs", "state" => "pending", "group" => "checks"}, {"id" => "report", "state" => "pending"}])
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [grouped], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  step test (attempt 1), running\n  sibling lint (attempt 1), passed: waiting_you: step lint passed and waits for approval\n    flag: idle\n")
      expect(output.string).not_to include("sibling test", "sibling docs", "sibling report")
    end

    it "prints a cancelled run's reason in the human status, escaped" do
      row = shown("state" => "cancelled", "cancel_reason" => "gone \e[31mred")
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [row], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  cancel reason: gone ")
      expect(output.string).not_to include("\e")
    end

    describe "an automatic restart" do
      def printed(retry_row, reason: nil)
        row = shown("current" => {"step" => "plan", "attempt" => 1, "state" => "running", "reason" => reason, "flags" => [], "infra_retry" => retry_row})
        allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [row], "warnings" => [])
        command.status(scope: workspace_scope("app"))
        output.string
      end

      let(:base) { {"cause" => "pane_gone", "n" => 1, "max" => 2, "due" => "2026-10-04T13:04:00Z", "state" => "scheduled", "reason" => nil} }

      it "says when a scheduled restart comes due" do
        expect(printed(base)).to include("  step restarts on its own: restart 1 of 2 in 4m\n")
      end

      it "says a restart whose time has come is due now" do
        expect(printed(base.merge("due" => "2026-10-04T12:59:00Z"))).to include("  step restarts on its own: restart 1 of 2 due now\n")
      end

      it "says a pause holds the restart" do
        paused = {"code" => "paused", "since" => "2026-10-04T12:55:00Z", "actions" => []}
        expect(printed(base, reason: paused)).to include("  step restart held (run paused): restart 1 of 2; unpause the run to continue\n")
      end

      it "says a claimed restart is under way" do
        expect(printed(base.merge("state" => "restarting"))).to include("  restarting the step now (restart 1 of 2)\n")
      end

      it "says the retries are spent, or the reason that ended them" do
        expect(printed(base.merge("state" => "exhausted", "reason" => "retries_spent"))).to include("  automatic restarts used up (pane closed): resume, resume --restart-step, or cancel\n")
        expect(printed(base.merge("state" => "exhausted", "cause" => "agent_gone", "reason" => "agent_not_ready"))).to include("  automatic restart stopped (agent exited): the new agent never became ready\n")
        expect(printed(base.merge("state" => "exhausted", "reason" => "odd\e[31m"))).to include('automatic restart stopped (pane closed): odd\e[31m' + "\n")
      end

      it "prints nothing for a row with no restart" do
        expect(printed(nil)).not_to include("retry")
      end
    end

    it "prints the source and file the run's definition was read from" do
      sourced = shown("definition_source" => "builtin", "definition_path" => "/lib/rpiv.yml")
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [sourced], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  definition: builtin, /lib/rpiv.yml\n")
    end

    it "prints the path alone when a run records no definition source" do
      unsourced = shown("definition_source" => nil, "definition_path" => "/lib/rpiv.yml")
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [unsourced], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  definition: /lib/rpiv.yml\n")
      expect(output.string).not_to include("  definition: , ")
    end

    it "escapes run-file values in the definition line" do
      escaped = shown("definition_source" => "builtin\e[31m", "definition_path" => "/lib/rpiv\e[31m.yml")
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [escaped], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  definition: builtin\\e[31m, /lib/rpiv\\e[31m.yml\n")
      expect(output.string).not_to include("\e")
    end

    it "prints no definition line for a run that does not record where its definition came from" do
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [shown], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).not_to include("definition:")
    end

    it "prints the run timeout with the clock it is measured on" do
      timed = shown("deadline" => {"clock" => "active", "used" => 11400.0, "limit" => 28800, "timeout" => 28800, "spent" => false})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [timed], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  time: active 3h 10m of 8h 0m\n")
    end

    it "prints the token spend, adding the live figure and marking it" do
      budgeted = shown("budget" => {"allowance" => 40_000_000, "used" => 12_000_000, "live" => 400_000, "spent" => false, "live_spent" => false})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [budgeted], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  tokens: spent 12.4M of 40M (live)\n")
    end

    it "prints the stored token spend alone when there is no live figure" do
      budgeted = shown("budget" => {"allowance" => 40_000_000, "used" => 12_000_000, "live" => nil, "spent" => false, "live_spent" => false})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [budgeted], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  tokens: spent 12M of 40M\n")
    end

    it "prints where a parked resume waits and until when" do
      parked = shown("state" => "running", "current" => {"step" => "plan", "attempt" => 1, "state" => "running", "flags" => ["parked"], "reason" => nil,
                                                         "parked" => {"pane" => "%5", "expires_at" => "2026-10-04T14:00:00Z"}})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [parked], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("flag: parked\n  parked: pane %5 until 2026-10-04T14:00:00Z; carried out once that pane's turn ends\n")
    end

    it "says on a line under the current step what a refused continue line saw" do
      refused = shown("pane" => "%5", "current" => {"step" => "plan", "attempt" => 1, "state" => "running", "reason" => nil, "flags" => [],
                                                    "refusal" => {"error" => "pane_busy", "seen" => {"state" => "working", "state_since" => "2026-10-04T12:01:02Z", "changed_by" => "screen"}}})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [refused], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  refused: the next line was not typed because pane %5 looked busy: working since 12:01:02, judged from the pane's screen\n")
    end

    it "says a pane marked as hung looked hung, since when and how long it has been silent" do
      refused = shown("pane" => "%5", "current" => {"step" => "plan", "attempt" => 1, "state" => "running", "reason" => nil, "flags" => [],
                                                    "refusal" => {"error" => "pane_busy", "reason" => "turn_stuck",
                                                                  "seen" => {"state" => "working", "turn_stuck" => true, "turn_stuck_since" => "2026-10-04T12:31:02.000Z", "last_event_at" => "2026-10-04T12:01:02Z"}}})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [refused], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  refused: the next line was not typed because pane %5 looked hung: working, marked as hung at 12:31:02, no events since 12:01:02\n")
    end

    it "names an agent hook as what set a refused pane's state, and leaves out a since it does not have" do
      refused = shown("current" => {"step" => "plan", "attempt" => 1, "state" => "running", "reason" => nil, "flags" => [],
                                    "refusal" => {"error" => "pane_busy", "seen" => {"state" => "working", "changed_by" => "UserPromptSubmit"}}})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [refused], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("looked busy: working, reported by the agent's UserPromptSubmit hook\n")
    end

    it "says under the review line what a refused review round saw" do
      round = {"round" => 1, "max_rounds" => 3, "need" => 1, "approvals" => 0, "pending" => ["owl"], "pane" => "%9", "stopped" => false, "held" => nil, "next_round" => nil, "reviews" => [],
               "refusal" => {"error" => "pane_busy", "seen" => {"state" => "waiting", "state_since" => "2026-10-04T12:01:02Z", "changed_by" => "restore", "read_after" => true}}}
      refused = shown("current" => {"step" => "plan", "attempt" => 1, "state" => "reviewing", "reason" => nil, "flags" => [], "review" => round})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [refused], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("review pane %9\n    refused: the next line was not typed because pane %9 looked busy: waiting since 12:01:02, read back after a daemon restart, read after the refusal\n")
    end

    it "prints a step being reviewed: the round, the approvals, who is out and the review pane, escaped" do
      round = {"round" => 2, "max_rounds" => 6, "need" => 2, "approvals" => 1, "pending" => ["sk\e[31meptic"], "pane" => "%9", "stopped" => true, "held" => nil, "next_round" => 3,
               "reviews" => [{"reviewer" => "owl", "verdict" => "approve", "isolation" => "review_pane"}, {"reviewer" => "scribe", "verdict" => nil, "problem" => "missing", "isolation" => "review_pane"}]}
      stopped = shown("state" => "waiting", "current" => {"step" => "plan", "attempt" => 1, "state" => "reviewing", "flags" => [], "review" => round,
                                                          "reason" => reason("review_incomplete", {"step" => "plan", "round" => 2, "problem" => "a verdict is missing"},
                                                            [{"action" => "workflow resume", "args" => ["wr_1"], "needs" => []}])})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [stopped], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to eq(<<~TEXT)
        1 going
        wr_1  flow  app  waiting  step plan (attempt 1), reviewing
          review_incomplete: step plan's review round 2 stopped: a verdict is missing
          review: round 2 of 6, stopped; a resume starts round 3; 1 of 2 approvals, waiting for sk\\e[31meptic, review pane %9
            owl: approve [review_pane]
            scribe: no verdict (missing) [review_pane]
            workspace workflow resume wr_1
      TEXT
    end

    it "says a round an unchanged revision stopped was not delivered, and who a rerun runs again" do
      round = {"round" => 2, "max_rounds" => 6, "need" => 2, "approvals" => 1, "pending" => ["scribe"], "pane" => "%9", "stopped" => false, "held" => nil, "next_round" => 2,
               "rerun" => ["scribe"], "reviews" => []}
      stopped = shown("state" => "waiting", "current" => {"step" => "plan", "attempt" => 2, "state" => "reviewing", "flags" => [], "review" => round,
                                                          "reason" => reason("review_no_change", {"step" => "plan", "round" => 2, "rejected_round" => 1}, [])})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [stopped], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  review_no_change: step plan's review round 2 was not delivered: the retry changed nothing the review reads since round 1 rejected it; " \
        "resume to review it as it is, or resume --from plan to run the step again\n")
      expect(output.string).to include("  review: round 2 of 6, running again for scribe; 1 of 2 approvals, waiting for scribe, review pane %9\n")
    end

    it "says a step that has spent its review rounds starts no further round" do
      round = {"round" => 6, "max_rounds" => 6, "need" => 1, "approvals" => 0, "pending" => [], "pane" => "%9", "stopped" => true, "held" => nil, "next_round" => 7,
               "rounds_spent" => true, "reviews" => []}
      stopped = shown("state" => "waiting", "current" => {"step" => "plan", "attempt" => 1, "state" => "reviewing", "flags" => [], "review" => round,
                                                          "reason" => reason("review_incomplete", {"step" => "plan", "round" => 6}, [])})
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [stopped], "warnings" => [])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to include("  review: round 6 of 6, every round spent; no further round starts; 0 of 1 approvals, review pane %9\n")
    end

    let(:gate) do
      shown("state" => "waiting", "current" => {"step" => "plan", "attempt" => 1, "state" => "passed", "flags" => ["timed_out"],
                                                "reason" => reason("waiting_you", {"kind" => "gate", "step" => "plan", "artifacts" => ["/src/app/.workflow/wr_1/plan.md"]},
                                                  [{"action" => "workflow approve", "args" => ["wr_1"], "needs" => []},
                                                    {"action" => "workflow reject", "args" => ["wr_1"], "needs" => [{"name" => "note", "flag" => "--note"}]},
                                                    {"action" => "ask answer", "args" => ["a1", "--name", "app"], "needs" => [{"name" => "answer", "flag" => nil}]}])})
    end

    it "prints each run with its step, and why it is not moving with the commands that resolve it" do
      allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [gate], "warnings" => ["The daemon did not answer."])

      command.status(scope: workspace_scope("app"))

      expect(output.string).to eq(<<~TEXT)
        1 going
        wr_1  flow  app  waiting  step plan (attempt 1), passed
          waiting_you: step plan passed and waits for approval (/src/app/.workflow/wr_1/plan.md)
          flag: timed_out
            workspace workflow approve wr_1
            workspace workflow reject wr_1 --note NOTE
            workspace ask answer a1 --name app -- ANSWER
        Warning: The daemon did not answer.
      TEXT
    end

    describe "a failed agent turn" do
      def failed_run(turn_failed)
        shown("current" => {"step" => "plan", "attempt" => 1, "state" => "running", "flags" => [], "reason" => nil, "turn_failed" => turn_failed})
      end

      def printed(turn_failed)
        allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [failed_run(turn_failed)], "warnings" => [])
        command.status(scope: workspace_scope("app"))
        output.string
      end

      let(:since) { "2026-10-04T12:48:00Z" }

      it "says how long ago and how far recovery has got" do
        expect(printed("since" => since, "attempts" => 4, "max_attempts" => 12, "gave_up" => false)).to include("  turn failed 12m ago (recovery 4 of 12)\n")
      end

      it "says recovery gave up" do
        expect(printed("since" => since, "attempts" => 12, "max_attempts" => 12, "gave_up" => true)).to include("  turn failed 12m ago (recovery gave up)\n")
      end

      it "leaves out the age when the time is missing or does not parse" do
        [nil, "not a time"].each do |bad|
          output.truncate(0)
          output.rewind
          expect(printed("since" => bad, "attempts" => 4, "max_attempts" => 12, "gave_up" => false)).to include("  turn failed (recovery 4 of 12)\n")
        end
      end

      it "says there is no recovery" do
        expect(printed("since" => since, "attempts" => nil, "max_attempts" => 12, "gave_up" => false)).to include("  turn failed 12m ago (no recovery)\n")
      end
    end

    describe "a hung agent turn" do
      let(:fix) { "Try Escape in that pane; if the agent doesn't answer, stop it. Resume only after that: while the hung agent holds the pane, it takes no new line." }
      let(:actions) { [{"action" => "focus", "args" => %w[app --pane %5], "needs" => []}, {"action" => "workflow resume", "args" => ["wr_1"], "needs" => []}, {"action" => "workflow cancel", "args" => ["wr_1"], "needs" => []}] }
      let(:commands) { "    workspace focus app --pane %5\n    workspace workflow resume wr_1\n    workspace workflow cancel wr_1\n" }
      let(:since) { "2026-10-04T12:30:00Z" }

      def printed(current, **rest)
        row = shown({"current" => {"step" => "plan", "attempt" => 1, "state" => "running", "flags" => [], "reason" => nil}.merge(current)}.merge(rest.transform_keys(&:to_s)))
        allow(status).to receive(:runs).with(workspace: "app", all: false, going: false, since: nil).and_return("runs" => [row], "warnings" => [])
        command.status(scope: workspace_scope("app"))
        output.string
      end

      def stuck(state, cause: "turn_stuck")
        {"code" => "stalled", "cause" => cause, "since" => since, "pane" => "%5", "turn_stuck_state" => state, "actions" => actions}
      end

      def refused(state, kind: "dispatch")
        reason("waiting_you", {"kind" => kind, "step" => "plan", "pane" => "%5", "error" => "clear_not_confirmed", "message" => "the /clear did not land",
                               "turn_stuck" => true, "turn_stuck_since" => since, "turn_stuck_state" => state}, actions)
      end

      it "names the hang of a running step and the commands that help" do
        expect(printed({"stuck" => stuck("hung")})).to include(
          "  turn hung: pane %5's agent looks hung since #{since}. #{fix}\n#{commands}"
        )
      end

      it "says of a hang a resume is parked on that the park is carried out by itself, and prints no resume" do
        parked = stuck("hung").merge("actions" => [actions.first, actions.last])
        text = printed({"stuck" => parked, "parked" => {"pane" => "%5", "from" => "plan", "expires_at" => "2026-10-04T14:00:00Z"}})

        expect(text).to include("looks hung since #{since}. Try Escape in that pane. Once the agent's turn is over and its input box is empty, the agent daemon carries out the parked resume by itself. If the agent doesn't answer, stop it: with only a shell left in the pane, the parked resume ends without being carried out, and you have to give it again.\n    workspace focus app --pane %5\n    workspace workflow cancel wr_1\n")
        expect(text).not_to include("workflow resume")
      end

      it "says of a hang only on the run's record that the daemon has no current reading of the pane" do
        expect(printed({"stuck" => stuck("standing")})).to include(
          "  turn hung: pane %5's agent was recorded as hung at #{since}. The agent daemon has no current reading of the pane and may have restarted. #{fix}\n"
        )
      end

      it "leads with the hang for a line that can't be typed, then gives the stored error" do
        expect(printed({"reason" => refused("hung"), "state" => "waiting"})).to include(
          "  waiting_you: pane %5's agent looks hung since #{since}, so the step's line was not typed. #{fix} " \
          "Step plan could not be started (clear_not_confirmed): the /clear did not land\n#{commands}"
        )
      end

      it "leads with the hang for a line that may have been lost, without saying it was not typed" do
        text = printed({"reason" => refused("standing", kind: "delivery")})

        expect(text).to include("was recorded as hung at #{since}, so the step's line may not have arrived. The agent daemon", "Step plan's line was on its way to pane %5")
        expect(text).not_to include("not typed")
      end

      it "says the hang once when the stored refusal says it too" do
        told = refused("hung")
        told["details"].merge!("error" => "pane_busy", "reason" => "turn_stuck", "message" => "the agent in pane %5 looks hung: it has sent no events; try Escape",
          "seen" => {"state" => "working", "turn_stuck" => true, "turn_stuck_since" => since})

        expect(printed({"reason" => told, "state" => "waiting"})).to include("#{fix} Step plan could not be started (pane_busy)\n#{commands}")
        expect(output.string.scan("hung since").size + output.string.scan("marked as hung").size).to eq(1)
      end

      it "says the hang once beside a refused continue line" do
        refusal = {"error" => "pane_busy", "reason" => "turn_stuck", "seen" => {"state" => "working", "turn_stuck" => true}}

        expect(printed({"stuck" => stuck("hung"), "refusal" => refusal})).to include("  refused: the next line was not typed\n")
      end

      it "prints nothing more for a step stuck in another way" do
        expect(printed({"stuck" => stuck(nil, cause: "agent_gone")})).not_to include("turn hung", "workspace focus")
      end

      it "names the hang of a fan_out sibling under its line" do
        sibling = {"id" => "lint", "state" => "running", "group" => "checks", "attempt" => 1, "reason" => nil, "flags" => [], "stuck" => stuck("hung")}

        expect(printed({}, steps: [sibling])).to include("  sibling lint (attempt 1), running\n    turn hung: pane %5's agent looks hung since #{since}.", commands)
      end
    end

    describe "header line" do
      let(:waiting_run) do
        shown("state" => "waiting", "current" => {"step" => "plan", "attempt" => 1, "state" => "passed", "flags" => [], "reason" => reason("waiting_you", {"kind" => "gate", "step" => "plan", "artifacts" => []}, [])})
      end
      let(:finished_run) { shown("id" => "wr_2", "state" => "completed") }
      let(:needs_me) { instance_double(Workspace::WorkflowNeedsMe) }
      let(:with_needs_me) do
        described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workspace_facts: workspace_facts, workflow_config: workflow_config, store: store, panes: panes, files: nil, run_files: nil,
          needs_me: needs_me, process_tree: process_tree, lock_holder: lock_holder, pid: 4242, clock: -> { Time.utc(2026, 10, 4, 13, 0, 0) }, output: output)
      end

      before { allow(status).to receive(:runs).and_return("runs" => [waiting_run, finished_run], "warnings" => []) }

      it "counts going runs and the runs waiting for you, with the oldest wait" do
        allow(needs_me).to receive(:rows).with([waiting_run, finished_run]).and_return([{"waiting_seconds" => 840}])

        with_needs_me.status

        expect(output.string.lines.first).to eq("1 going, 1 waiting you (oldest 14m)\n")
      end

      it "leaves out the oldest wait when it is unknown" do
        allow(needs_me).to receive(:rows).and_return([{"waiting_seconds" => nil}])

        with_needs_me.status

        expect(output.string.lines.first).to eq("1 going, 1 waiting you\n")
      end

      it "leaves out the waiting part when no run waits" do
        allow(needs_me).to receive(:rows).and_return([])

        with_needs_me.status

        expect(output.string.lines.first).to eq("1 going\n")
      end

      it "prints 0 going when only finished runs show" do
        allow(status).to receive(:runs).and_return("runs" => [finished_run], "warnings" => [])
        allow(needs_me).to receive(:rows).and_return([])

        with_needs_me.status

        expect(output.string.lines.first).to eq("0 going\n")
      end

      it "prints only the going count when no needs-me reader is wired" do
        expect { command.status }.not_to raise_error

        expect(output.string.lines.first).to eq("1 going\n")
      end

      it "prints no header for one run, as JSON, or when no run shows" do
        allow(status).to receive(:run).with("wr_1").and_return("runs" => [waiting_run], "warnings" => [])
        command.status(run: "wr_1")
        expect(output.string.lines.first).to start_with("wr_1  ")

        output.truncate(0)
        output.rewind
        allow(status).to receive(:runs).and_return("runs" => [], "warnings" => [])
        command.status
        expect(output.string).to eq("No workflow runs.\n")
      end
    end

    it "says the reported status on its own line when no hold already says it, and prints nothing without one" do
      report = {"state" => "done", "detail" => "all <green>", "at" => "2026-11-01T09:00:00Z"}
      allow(status).to receive(:runs).and_return("runs" => [shown("current" => shown["current"].merge("status_report" => report))], "warnings" => [])

      command.status

      expect(output.string.lines[2]).to eq("  reported: done: all <green>\n")

      output.truncate(0)
      output.rewind
      held = reason("waiting_agent_input", {"step" => "plan", "state" => "needs_input", "detail" => "which database?"})
      allow(status).to receive(:runs).and_return("runs" => [shown("current" => shown["current"].merge("reason" => held, "status_report" => report.merge("state" => "needs_input")))], "warnings" => [])

      command.status

      expect(output.string).not_to include("reported:")
    end

    it "words every reason for a person" do
      texts = {
        reason("waiting_lock", {"resource" => "test-db", "position" => 1, "total" => 2, "holder" => {"run_id" => "wr_9", "step" => "verify", "workspace" => "app.b"}}) =>
          "waiting_lock: queued for test-db, 1 of 2, held by run wr_9 (step verify) in app.b",
        reason("waiting_lock", {"resource" => "devenv", "position" => 2, "total" => 3, "holder" => {"pid" => 4242, "kind" => "process", "worktree" => "/src/app-tax"}}) =>
          "waiting_lock: queued for devenv, 2 of 3, held by the dev environment in /src/app-tax (pid 4242)",
        reason("waiting_lock", {"resource" => "test-db", "position" => 1, "total" => 1, "holder" => {"pid" => 77, "kind" => "agent", "worktree" => "/src/app"}}) =>
          "waiting_lock: queued for test-db, 1 of 1, held by an agent in /src/app (pid 77)",
        reason("budget_spent", {"step" => "build", "used" => 4_120_000, "allowance" => 4_000_000, "uncounted" => 0, "suggested" => 1_000_000}) =>
          "budget_spent: step build was not started: 4,120,000 of 4,000,000 tokens  (resume --extra-tokens 1000000)",
        reason("budget_spent", {"step" => "build", "used" => 950, "allowance" => 900, "uncounted" => 2, "suggested" => 100_000}) =>
          "budget_spent: step build was not started: 950 of 900 tokens (at least; 2 ended attempts or review rounds not counted)  (resume --extra-tokens 100000)",
        reason("retry_backoff", {"step" => "verify", "to" => "build", "until" => "2026-10-04T12:02:00Z", "seconds" => 120.0}) =>
          "retry_backoff: step verify failed; step build starts again at 2026-10-04T12:02:00Z (after 120 seconds), or sooner with a resume",
        reason("waiting_you", {"kind" => "prompt", "pane" => "%5", "message" => "Claude needs your permission"}) =>
          "waiting_you: pane %5 is waiting for an answer: Claude needs your permission",
        reason("waiting_you", {"kind" => "permission", "pane" => "%5", "tool" => "Bash", "summary" => "rm -rf x\e[31m"}) =>
          "waiting_you: pane %5 is waiting for a permission answer: Bash rm -rf x\\e[31m",
        reason("waiting_you", {"kind" => "permission", "role" => "reviewer", "pane" => "%9", "message" => "needs permission"}) =>
          "waiting_you: review pane %9 is waiting for a permission answer: needs permission",
        reason("waiting_you", {"kind" => "ask", "ask" => "a1", "question" => "Postgres or sqlite?"}) =>
          "waiting_you: open question a1: Postgres or sqlite?",
        reason("waiting_you", {"kind" => "dispatch", "step" => "plan", "error" => "pane_busy", "message" => "pane %5 did not go quiet"}) =>
          "waiting_you: step plan could not be started (pane_busy): pane %5 did not go quiet",
        reason("waiting_you", {"kind" => "dispatch", "step" => "plan", "pane" => "%5", "error" => "pane_busy", "message" => "pane %5 did not go quiet",
          "seen" => {"state" => "working", "changed_by" => "screen", "turn_failed" => true, "turn_failed_kind" => "rate_limit"}}) =>
          "waiting_you: step plan could not be started (pane_busy): pane %5 did not go quiet; the pane showed working, judged from the pane's screen, its last turn failed (rate_limit)",
        reason("waiting_you", {"kind" => "delivery", "step" => "plan", "attempt" => 1, "pane" => "%5"}) =>
          "waiting_you: step plan's line was on its way to pane %5 when the process typing it stopped; the agent may not have it",
        reason("turn_ended_incomplete", {"missing" => ["/a/plan.md", "/a/risks.md"]}) =>
          "turn_ended_incomplete: the turn ended without /a/plan.md, /a/risks.md",
        reason("turn_ended_incomplete", {"missing" => [], "stale" => ["/a/plan.md"]}) =>
          "turn_ended_incomplete: the turn ended with /a/plan.md left by an earlier attempt and not written again",
        reason("turn_ended_incomplete", {"missing" => ["/a/risks.md"], "invalid" => [{"file" => "/a/plan.md", "rule" => "empty"}, {"file" => "/a/l.md", "rule" => "symlink"}, {"file" => "/a/d", "rule" => "not_regular_file"}]}) =>
  "turn_ended_incomplete: the turn ended without /a/risks.md with /a/plan.md (empty; write its content), /a/l.md (a link; write a regular file), /a/d (not a regular file)",
        reason("turn_ended_incomplete", {"missing" => ["/a/plan.md"], "background_tasks" => [{"id" => "b1a2c3d4e", "type" => "shell"}, {"id" => "k\e[31m1", "type" => "sub\nagent"}]}) =>
          "turn_ended_incomplete: the turn ended without /a/plan.md and background tasks were still listed after 90 minutes: shell b1a2c3d4e, sub\\nagent k\\e[31m1",
        reason("failed_check", {"step" => "verify", "cause" => "check", "exit_code" => 1, "log" => "/a/verify.1.check.log"}) =>
          "failed_check: step verify's check exited 1; log: /a/verify.1.check.log",
        reason("failed_check", {"step" => "verify", "cause" => "check", "exit_code" => 1, "log" => "/a/2.log", "repeated" => true,
          "repeated_attempts" => [{"attempt" => 1, "log" => "/a/1.log"}, {"attempt" => 2, "log" => "/a/\e[31m2.log"}]}) =>
          "failed_check: step verify's check exited 1; log: /a/2.log. This is the same failure twice: attempt 1 (log /a/1.log), attempt 2 (log /a/\\e[31m2.log)",
        reason("failed_check", {"step" => "verify", "cause" => "reported", "summary" => "no", "repeated" => true,
          "repeated_attempts" => [{"attempt" => 1}, {"attempt" => 2}, {"attempt" => 3}]}) =>
          "failed_check: step verify was reported failed: no. This is the same failure 3 times in a row: attempt 1, attempt 2, attempt 3",
        reason("failed_check", {"step" => "verify", "cause" => "reported", "summary" => "The push was refused.", "repeated" => true,
          "repeated_attempts" => [{"attempt" => 1}, {"attempt" => 2}, {"attempt" => 3}]}) =>
          "failed_check: step verify was reported failed: The push was refused. This is the same failure 3 times in a row: attempt 1, attempt 2, attempt 3",
        reason("failed_check", {"step" => "verify", "cause" => "check", "timed_out" => true, "log" => "/a/v.log"}) =>
          "failed_check: step verify's check ran past its time limit; log: /a/v.log",
        reason("failed_check", {"step" => "verify", "cause" => "reported", "summary" => "two specs red"}) =>
          "failed_check: step verify was reported failed: two specs red",
        reason("failed_check", {"step" => "verify", "cause" => "permission_wait", "pane" => "%5", "waited" => 3700}) =>
          "failed_check: step verify was failed by the sweep: pane %5 waited at a permission dialog nobody answered for 3700 seconds. " \
          "Deny or close it (or stop the agent) before you resume the run: allowed, the old attempt carries on without the run's locks and its work is ignored",
        reason("failed_check", {"step" => "verify", "cause" => "permission_wait", "pane" => "%5", "screen" => true}) =>
          "failed_check: step verify was failed by the sweep: pane %5 waited at a waiting screen nobody answered. " \
          "Deny or close it (or stop the agent) before you resume the run: allowed, the old attempt carries on without the run's locks and its work is ignored",
        reason("failed_check", {"step" => "verify", "code" => "before_failed", "cause" => "before", "entry" => 1, "program" => "bin/ready", "exit_code" => 4, "timed_out" => false, "log" => "/a/verify.before-1.x.log"}) =>
          "failed_check: step verify was not started: its before check 1 (bin/ready) exited 4 (log: /a/verify.before-1.x.log)",
        reason("failed_check", {"step" => "verify", "code" => "before_failed", "cause" => "before", "entry" => 2, "program" => "bin/\e[31mready", "timed_out" => true, "log" => "/a/b.log"}) =>
          "failed_check: step verify was not started: its before check 2 (bin/\\e[31mready) ran past its time limit (log: /a/b.log)",
        reason("failed_check", {"step" => "verify", "code" => "before_failed", "cause" => "before", "entry" => 1, "program" => "bin/ready", "timed_out" => false, "error" => "no checker is available"}) =>
          "failed_check: step verify was not started: its before check 1 (bin/ready) could not be run (no checker is available)",
        reason("waiting_agent_input", {"step" => "plan", "state" => "needs_input", "detail" => "which database?"}) =>
          "waiting_agent_input: step plan's agent says it needs input: which database?",
        reason("waiting_agent_input", {"step" => "plan", "state" => "stuck", "detail" => "no\e[31m access"}) =>
          "waiting_agent_input: step plan's agent says it is stuck: no\\e[31m access",
        reason("waiting_agent_input", {"step" => "plan", "state" => "stuck", "detail" => ""}) =>
          "waiting_agent_input: step plan's agent says it is stuck",
        reason("pane_gone", {"pane" => "%5", "workspace" => "app"}) => "pane_gone: pane %5 of app is not running"
      }
      texts.each do |each_reason, text|
        output.truncate(0)
        output.rewind
        allow(status).to receive(:runs).and_return("runs" => [shown("current" => shown["current"].merge("reason" => each_reason))], "warnings" => [])

        command.status

        expect(output.string.lines[2]).to eq("  #{text}\n")
      end
    end

    it "prints a finished run without a step" do
      allow(status).to receive(:run).with("wr_1").and_return("runs" => [shown("state" => "completed")], "warnings" => [])

      command.status(run: "wr_1")

      expect(output.string).to eq("wr_1  flow  app  completed\n")
    end

    it "says when no run is going, in a workspace, a named workspace, a project or at all" do
      allow(status).to receive(:runs).and_return("runs" => [], "warnings" => [])
      allow(status).to receive(:in_project).and_return("runs" => [], "warnings" => [])

      command.status(scope: workspace_scope("app"))
      command.status(scope: workspace_scope("app"), hint: false)
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :project, project: Struct.new(:name).new("my-app")))
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all))

      expect(output.string).to eq(<<~TEXT)
        No workflow runs in app still going.
        Finished runs show with --project or --all. Runs waiting for you show with --needs-me.
        No workflow runs in app still going.
        No workflow runs in project my-app.
        No workflow runs.
      TEXT
    end

    it "reads a workspace's runs still going, a project's runs, or every run, by scope" do
      project = Struct.new(:name).new("my-app")
      allow(status).to receive(:runs).and_return("runs" => [], "warnings" => [])
      allow(status).to receive(:in_project).and_return("runs" => [], "warnings" => [])

      command.status(scope: workspace_scope("app"), json: true)
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :project, project: project), json: true)
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), json: true)

      expect(status).to have_received(:runs).with(workspace: "app", all: false, going: false, since: nil)
      expect(status).to have_received(:in_project).with(project, going: false, since: nil)
      expect(status).to have_received(:runs).with(workspace: nil, all: true, going: false, since: nil)
    end

    it "passes going and a cutoff Time from the clock to every scope" do
      project = Struct.new(:name).new("my-app")
      cutoff = Time.utc(2026, 10, 4, 13, 0, 0) - 172_800
      allow(status).to receive(:runs).and_return("runs" => [], "warnings" => [])
      allow(status).to receive(:in_project).and_return("runs" => [], "warnings" => [])

      command.status(scope: workspace_scope("app"), json: true, since: 172_800)
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :project, project: project), json: true, going: true)
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :project, project: project), json: true, since: 172_800)
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), json: true, going: true, since: nil)

      expect(status).to have_received(:runs).with(workspace: "app", all: false, going: false, since: cutoff)
      expect(status).to have_received(:in_project).with(project, going: true, since: nil)
      expect(status).to have_received(:in_project).with(project, going: false, since: cutoff)
      expect(status).to have_received(:runs).with(workspace: nil, all: true, going: true, since: nil)
    end

    context "with --table" do
      let(:workspace_facts) { instance_double(Workspace::WorkflowWorkspaceFacts, call: {}) }

      it "passes going to the table path, which reads finished runs at workspace scope" do
        allow(status).to receive(:runs).and_return("runs" => [], "warnings" => [])

        command.status(scope: workspace_scope("app"), json: true, table: true, going: true)

        expect(status).to have_received(:runs).with(workspace: "app", all: true, going: true, since: nil)
      end
    end

    it "says no run matched the filter when a filter leaves none, without the finished-runs hint" do
      allow(status).to receive(:runs).and_return("runs" => [], "warnings" => [])

      command.status(scope: workspace_scope("app"), going: true)
      command.status(scope: workspace_scope("app"), since: 3600)

      expect(output.string).to eq("No workflow runs matched the filter.\nNo workflow runs matched the filter.\n")
    end

    it "prints one document with the time it was made" do
      allow(status).to receive(:runs).with(workspace: nil, all: true, going: false, since: nil).and_return("runs" => [gate], "warnings" => [])

      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), json: true)

      expect(json).to eq("schema_version" => 1, "ok" => true, "generated_at" => "2026-10-04T13:00:00Z", "runs" => [gate], "warnings" => [])
    end
  end

  describe "#status over real runs on disk" do
    around do |example|
      Dir.mktmpdir("wf-status-scope") do |dir|
        @dir = dir
        example.run
      end
    end

    let(:now) { Time.utc(2026, 10, 4, 13, 0, 0) }
    let(:ids) { %w[wr_1 wr_2 wr_3] }
    let(:store) do
      Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now }, id_generator: -> { ids.shift })
    end
    let(:status) do
      Workspace::WorkflowStatus.new(store: store, panes: instance_double(Workspace::WorkflowPanes, pane_of: "%5", alive?: true, daemon_running?: true),
        snapshot_client: instance_double(Workspace::AgentSnapshotClient, fetch: {"panes" => [{"pane_id" => "%5", "kind" => "claude", "state" => "working"}]}),
        ask_store_for: ->(_workspace) { instance_double(Workspace::AskStore, list: []) },
        gate_note: instance_double(Workspace::WorkflowGateNote), clock: -> { now })
    end
    let(:project) { Struct.new(:name, :members).new("app", [Struct.new(:workspace).new("app")]) }

    def create(created_at, workspace: "app")
      store.create({
        "workflow" => "flow", "title" => "Flow", "workspace" => workspace, "project" => "app", "worktree" => "/src/app", "task" => "t",
        "inputs" => {}, "state" => "running", "created_at" => created_at, "started_at" => created_at, "ended_at" => nil,
        "current" => "plan", "pane" => "%5", "loops" => {}, "reason" => nil, "artifacts_dir" => "/src/app/.workflow/wr",
        "definition" => {"steps" => [{"id" => "plan", "title" => "Plan", "timeout" => nil}]},
        "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => created_at}]}}
      })
    end

    def finish(id)
      edit_run(store, id) do |run|
        run["state"] = "completed"
        run["ended_at"] = "2026-10-04T12:59:00Z"
      end
    end

    def workspace_scope(name) = Workspace::StatusScope::Scope.new(kind: :workspace, workspace: name)

    def run_ids = json["runs"].map { |run| run["id"] }

    it "writes runs: [] for a workspace with no runs" do
      command.status(scope: workspace_scope("app"), json: true)

      expect(json).to include("ok" => true, "runs" => [], "warnings" => [])
    end

    context "with only a finished run" do
      before do
        create("2026-10-04T12:00:00Z")
        finish("wr_1")
      end

      it "writes runs: [] in JSON" do
        command.status(scope: workspace_scope("app"), json: true)

        expect(json["runs"]).to eq([])
      end

      it "prints the empty wording, with the hint" do
        command.status(scope: workspace_scope("app"))

        expect(output.string).to eq("No workflow runs in app still going.\nFinished runs show with --project or --all. Runs waiting for you show with --needs-me.\n")
      end
    end

    context "with one run going and one finished" do
      before do
        create("2026-10-04T12:00:00Z")
        finish("wr_1")
        create("2026-10-04T12:10:00Z")
        create("2026-10-04T12:05:00Z")
      end

      it "lists only the going runs, oldest first, for a named workspace" do
        command.status(scope: workspace_scope("app"), json: true, hint: false)

        expect(run_ids).to eq(%w[wr_3 wr_2])
      end

      it "includes the finished run, after the going ones, for :project" do
        command.status(scope: Workspace::StatusScope::Scope.new(kind: :project, project: project), json: true)

        expect(run_ids).to eq(%w[wr_3 wr_2 wr_1])
      end

      it "includes the finished run, after the going ones, for :all" do
        command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), json: true)

        expect(run_ids).to eq(%w[wr_3 wr_2 wr_1])
      end
    end
  end

  describe "#status --table" do
    around do |example|
      Dir.mktmpdir("wf-status-table") do |dir|
        @dir = dir
        example.run
      end
    end

    let(:now) { Time.utc(2026, 10, 4, 13, 0, 0) }
    let(:ids) { %w[wr_1 wr_2 wr_3] }
    let(:store) do
      Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now }, id_generator: -> { ids.shift })
    end
    let(:status) do
      Workspace::WorkflowStatus.new(store: store, panes: instance_double(Workspace::WorkflowPanes, pane_of: "%5", alive?: true, daemon_running?: true),
        snapshot_client: instance_double(Workspace::AgentSnapshotClient, fetch: {"panes" => [{"pane_id" => "%5", "kind" => "claude", "state" => "working"}]}),
        ask_store_for: ->(_workspace) { instance_double(Workspace::AskStore, list: []) },
        gate_note: instance_double(Workspace::WorkflowGateNote), clock: -> { now })
    end
    let(:live) { {"status" => "live", "agent" => "working", "config" => true, "tmux_session" => true, "state_dir" => true} }
    let(:gone) { {"status" => "gone", "agent" => nil, "config" => false, "tmux_session" => false, "state_dir" => true} }
    let(:facts) { {"app" => live, "old" => gone} }
    let(:workspace_facts) { instance_double(Workspace::WorkflowWorkspaceFacts) }
    let(:project) { Struct.new(:name, :members).new("app", [Struct.new(:workspace).new("app")]) }

    before { allow(workspace_facts).to receive(:call) { |names| facts.slice(*names) } }

    def create(created_at, workspace: "app", worktree: @dir)
      store.create({
        "workflow" => "flow", "title" => "Flow", "workspace" => workspace, "project" => "app", "worktree" => worktree, "task" => "t",
        "inputs" => {}, "state" => "running", "created_at" => created_at, "started_at" => created_at, "ended_at" => nil,
        "current" => "plan", "pane" => "%5", "loops" => {}, "reason" => nil, "artifacts_dir" => "#{@dir}/wr",
        "definition" => {"steps" => [{"id" => "plan", "title" => "Plan", "timeout" => nil}]},
        "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => created_at}]}}
      })
    end

    def finish(id)
      edit_run(store, id) do |run|
        run["state"] = "completed"
        run["ended_at"] = "2026-10-04T12:59:00Z"
      end
    end

    def workspace_scope(name) = Workspace::StatusScope::Scope.new(kind: :workspace, workspace: name)

    def lines = output.string.lines.map(&:chomp)

    it "shows a finished run at :workspace scope, which the plain read leaves out" do
      create("2026-10-04T12:00:00Z")
      finish("wr_1")

      command.status(scope: workspace_scope("app"), table: true)
      expect(lines.last).to start_with("wr_1  completed")

      output.truncate(0)
      output.rewind
      command.status(scope: workspace_scope("app"), json: true)
      expect(json["runs"]).to eq([])
    end

    it "prints a running row and a killed row against real and missing directories" do
      create("2026-10-04T12:00:00Z")
      create("2026-10-04T12:01:00Z", workspace: "old", worktree: File.join(@dir, "missing"))
      finish("wr_2")

      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), table: true)

      expect(lines).to eq([
        "Run   State           Workspace  Status               Config  tmux session  Worktree  State dir",
        "wr_1  running (plan)  app        Live, agent working  yes     yes           yes       yes",
        "wr_2  completed       old        Gone                 no      no            no        yes"
      ])
    end

    it "lists a project's runs and one run by id" do
      create("2026-10-04T12:00:00Z")
      create("2026-10-04T12:01:00Z", workspace: "old")
      finish("wr_2")

      command.status(scope: Workspace::StatusScope::Scope.new(kind: :project, project: project), table: true)
      expect(lines.size).to eq(3)

      output.truncate(0)
      output.rewind
      command.status(run: "wr_2", table: true)
      expect(lines.size).to eq(2)
      expect(lines.last).to start_with("wr_2  completed")
    end

    it "reads the facts of two runs in one workspace once" do
      create("2026-10-04T12:00:00Z")
      create("2026-10-04T12:01:00Z")

      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), table: true)

      expect(workspace_facts).to have_received(:call).once
    end

    it "words every status, and prints ? for what is not known" do
      %w[a b c].each { |name| create("2026-10-04T12:00:00Z", workspace: name) }
      allow(workspace_facts).to receive(:call).and_return(
        "a" => {"status" => "live", "agent" => nil, "config" => nil, "tmux_session" => nil, "state_dir" => nil},
        "b" => {"status" => "stopped", "agent" => nil, "config" => true, "tmux_session" => false, "state_dir" => true},
        "c" => {"status" => "unknown", "agent" => nil, "config" => nil, "tmux_session" => nil, "state_dir" => nil}
      )

      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), table: true)

      expect(output.string).to include("Live, agent unknown  ?       ?             yes", "Stopped", "Unknown")
    end

    it "prints a worktree that is not a string or holds a NUL byte as ?" do
      create("2026-10-04T12:00:00Z", worktree: "bad\0path")
      create("2026-10-04T12:01:00Z", worktree: nil)

      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), table: true, json: true)

      expect(json["rows"].map { |row| row["has_worktree"] }).to eq([nil, nil])
    end

    it "escapes control characters in a cell and keeps the columns aligned" do
      create("2026-10-04T12:00:00Z", workspace: "ap\e[2Jp")
      create("2026-10-04T12:01:00Z")
      allow(workspace_facts).to receive(:call).and_return("ap\e[2Jp" => gone, "app" => live)

      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), table: true)

      expect(output.string).not_to include("\e")
      expect(lines[1]).to include("ap\\e[2Jp")
      expect(lines.map { |line| line.index(/Live|Gone|Status/) }.uniq.size).to eq(1)
    end

    it "prints warnings after the table" do
      create("2026-10-04T12:00:00Z")
      File.write(File.join(@dir, "runs", "bad.json"), "{")

      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), table: true)

      expect(lines.last).to start_with("Warning: The run file")
    end

    it "writes the rows document with typed keys" do
      create("2026-10-04T12:00:00Z")
      create("2026-10-04T12:01:00Z", workspace: "old", worktree: File.join(@dir, "missing"))
      finish("wr_2")

      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), table: true, json: true)

      expect(json.keys).to eq(%w[schema_version ok generated_at rows warnings])
      expect(json["rows"]).to eq([
        {"id" => "wr_1", "workflow" => "flow", "state" => "running", "step" => "plan", "workspace" => "app", "workspace_status" => "live",
         "agent" => "working", "has_config" => true, "has_tmux_session" => true, "has_worktree" => true, "has_state_dir" => true},
        {"id" => "wr_2", "workflow" => "flow", "state" => "completed", "step" => nil, "workspace" => "old", "workspace_status" => "gone",
         "agent" => nil, "has_config" => false, "has_tmux_session" => false, "has_worktree" => false, "has_state_dir" => true}
      ])
    end

    it "leaves the plain --json document without rows" do
      create("2026-10-04T12:00:00Z")

      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), json: true)

      expect(json.keys).to eq(%w[schema_version ok generated_at runs warnings])
      expect(workspace_facts).not_to have_received(:call)
    end

    it "says each scope has no runs, without the finished-runs hint" do
      command.status(scope: workspace_scope("app"), table: true)
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :project, project: project), table: true)
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :all), table: true)

      expect(output.string).to eq("No workflow runs in app.\nNo workflow runs in project app.\nNo workflow runs.\n")
    end
  end

  describe "moving a run" do
    let(:stored) do
      {"id" => "wr_1", "workspace" => "app", "state" => "running", "current" => "plan", "pane" => "%5", "reason" => nil,
       "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1}]}}}
    end

    before do
      allow(status).to receive(:run).with("wr_1").and_return("runs" => [shown], "warnings" => [])
      allow(store).to receive(:run).with("wr_1") { Workspace::WorkflowRun.from_h(stored) }
      allow(panes).to receive_messages(alive?: true, pane_of: "%5", idle?: false, parkable?: false)
      allow(engine).to receive(:refuse_resume)
      allow(engine).to receive(:resume).and_return("id" => "wr_1", "workspace" => "app")
    end

    it "resumes a run whose pane is still there, in that pane" do
      row = command.resume(run: "wr_1", from: "plan", note: "Again.")

      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: "plan", note: "Again.", pane: nil, turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil)
      expect(row).to include("outcome" => "resumed", "message" => nil, "run" => shown)
    end

    describe "saying what the run waits for" do
      def waiting(current)
        live = shown("pane" => "%5", "current" => {"step" => "plan", "attempt" => 1, "state" => "running", "reason" => nil, "flags" => []}.merge(current))
        allow(status).to receive(:run).with("wr_1").and_return("runs" => [live], "warnings" => [])
      end

      it "has no waits when the resume went through" do
        row = command.resume(run: "wr_1")

        expect(row).to include("outcome" => "resumed", "waits" => nil)
        expect(output.string).not_to include("waits")
      end

      it "names the pane and the expiry of a pending park" do
        waiting("flags" => ["parked"], "parked" => {"pane" => "%5", "expires_at" => "2026-10-04T14:00:00Z"})

        row = command.resume(run: "wr_1")

        sentence = "The run waits for the turn in pane %5 to end, then the agent daemon carries out the resume; the park expires at #{Time.iso8601("2026-10-04T14:00:00Z").localtime.strftime("%H:%M:%S")}."
        expect(output.string).to end_with("#{sentence}\n")
        expect(row["waits"]).to eq("kind" => "parked", "pane" => "%5", "expires_at" => "2026-10-04T14:00:00Z", "text" => sentence)
      end

      it "names when a retry backoff ends" do
        waiting("state" => "waiting", "reason" => reason("retry_backoff", {"step" => "verify", "to" => "build", "until" => "2026-10-04T12:02:00Z", "seconds" => 120}))

        row = command.resume(run: "wr_1")

        expect(row["waits"]).to eq("kind" => "backoff", "until" => "2026-10-04T12:02:00Z",
          "text" => "The run waits out its retry backoff: step build starts again at #{Time.iso8601("2026-10-04T12:02:00Z").localtime.strftime("%H:%M:%S")}.")
        expect(output.string).to end_with("#{row["waits"]["text"]}\n")
        expect(output.string.scan("starts again at").size).to eq(1)
        expect(output.string).not_to include("2026-10-04T12:02:00Z")
      end

      it "gives the refusal of a pane that looked busy" do
        waiting("refusal" => {"error" => "pane_busy", "seen" => {"state" => "working"}})

        row = command.resume(run: "wr_1")

        expect(output.string.scan("looked busy").size).to eq(1)
        expect(row["waits"]).to include("kind" => "pane_busy", "pane" => "%5",
          "text" => "The run waits for its pane: the next line was not typed because pane %5 looked busy: working.")
      end

      it "says the run waits for a pane that looks hung, under the same kind" do
        waiting("refusal" => {"error" => "pane_busy", "reason" => "turn_stuck", "seen" => {"state" => "working", "turn_stuck" => true}})

        expect(command.resume(run: "wr_1")["waits"]).to include("kind" => "pane_busy", "pane" => "%5",
          "text" => "The run waits for its pane: the next line was not typed because pane %5 looked hung: working, marked as hung.")
      end

      it "still shows a refusal that a pending park comes before" do
        waiting("flags" => ["parked"], "parked" => {"pane" => "%5", "expires_at" => "2026-10-04T14:00:00Z"},
          "refusal" => {"error" => "pane_busy", "seen" => {"state" => "working"}})

        row = command.resume(run: "wr_1")

        expect(row["waits"]).to include("kind" => "parked")
        expect(output.string).to include("  refused: the next line was not typed because pane %5 looked busy: working")
      end

      it "says there is nothing to wait for when the resume did nothing" do
        allow(engine).to receive(:resume).and_return("id" => "wr_1", "workspace" => "app", "unchanged" => "an agent is working on step plan")

        row = command.resume(run: "wr_1")

        expect(row["waits"]).to eq("kind" => "nothing", "text" => "The run waits for nothing, so there is nothing for a resume to do.")
        expect(output.string).to end_with("Nothing was done: an agent is working on step plan.\n")
      end
    end

    it "hands --extra-attempts to the engine" do
      command.resume(run: "wr_1", extra_attempts: 2)

      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: nil, turn_over: nil, extra_attempts: 2, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil)
    end

    it "hands --extra-tokens to the engine" do
      command.resume(run: "wr_1", extra_tokens: 500)

      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: nil, turn_over: nil, extra_attempts: nil, extra_tokens: 500, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil)
    end

    it "hands --extra-time to the engine as seconds" do
      command.resume(run: "wr_1", extra_seconds: 3600)

      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: nil, turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: 3600, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil)
    end

    it "moves a run whose pane is gone to the workspace's Claude pane, or to the pane the caller names" do
      allow(panes).to receive(:alive?).with("wr_1").and_return(false)
      allow(panes).to receive(:default_pane).with("app").and_return("%9")
      allow(panes).to receive(:locate).with("app", "0.2").and_return("%8")

      command.resume(run: "wr_1")
      command.resume(run: "wr_1", pane: "0.2")

      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: "%9", turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil).ordered
      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: "%8", turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil).ordered
    end

    describe "--restart-step and its hint" do
      let(:error_output) { StringIO.new }
      let(:hint) { "This step's agent looks gone. To close its attempt and start it again in a fresh conversation, run `workspace workflow resume wr_1 --restart-step`." }
      let(:stalled_attempt) { {"n" => 1, "stalls" => [{"cause" => "pane_gone", "since" => "2026-10-04T12:00:00Z"}]} }

      subject(:command) do
        described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workspace_facts: workspace_facts, workflow_config: workflow_config, store: store, panes: panes, files: nil, run_files: nil,
          process_tree: process_tree, lock_holder: lock_holder, pid: 4242, clock: -> { Time.utc(2026, 10, 4, 13, 0, 0) }, output: output, error_output: error_output)
      end

      before { stored["definition"] = {"steps" => [{"id" => "plan", "guard" => nil, "status" => nil}]} }

      it "hands the engine the located pane, the bound pane's fact and the restart, skipping the idle path" do
        allow(panes).to receive(:locate).with("app", "0.2").and_return("%8")
        allow(panes).to receive(:restart_target).with("app", "wr_1", bound: "%5", named: "%8", caller: "%3").and_return("pane" => "%8", "bound" => "gone")

        command.resume(run: "wr_1", pane: "0.2", restart_step: true, caller_pane: "%3")

        expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: "%8", turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil,
          accept_guard: false, guard_retry: false, caller_pane: "%3", restart_step: true, bound: "gone")
        expect(panes).not_to have_received(:idle?)
        expect(engine).to have_received(:refuse_resume)
      end

      it "refuses a paused run before asking the daemon for a target" do
        allow(engine).to receive(:refuse_resume).and_raise(Workspace::Error.new("Run wr_1 is paused.", code: "run_paused"))
        allow(panes).to receive(:restart_target)

        expect { command.resume(run: "wr_1", restart_step: true, caller_pane: "%3") }
          .to raise_error(Workspace::Error) { |e| expect(e.code).to eq("run_paused") }
        expect(panes).not_to have_received(:restart_target)
        expect(engine).not_to have_received(:resume)
      end

      it "asks for the target without a named pane when none is given" do
        allow(panes).to receive(:restart_target).with("app", "wr_1", bound: "%5", named: nil, caller: nil).and_return("pane" => "%5", "bound" => "idle")

        command.resume(run: "wr_1", restart_step: true)

        expect(engine).to have_received(:resume).with("wr_1", hash_including(pane: "%5", restart_step: true, bound: "idle"))
      end

      it "refuses to restart from the run's own pane, and never parks" do
        allow(panes).to receive(:pane_pid).with("app", "%5").and_return(200)
        allow(process_tree).to receive(:snapshot).and_return(instance_double(Workspace::ProcessTree::Snapshot, ancestors: [{pid: 4242}, {pid: 200}]))
        allow(lock_holder).to receive(:current).and_return(nil)
        allow(panes).to receive(:restart_target)

        expect { command.resume(run: "wr_1", restart_step: true, caller_pane: "%5") }
          .to raise_error(Workspace::Error, /A step is restarted by a person, from another pane/) { |e| expect(e.code).to eq("bound_pane") }
        expect(engine).not_to have_received(:resume)
        expect(panes).not_to have_received(:restart_target)
      end

      it "hints at --restart-step on stderr and in the row for a plain resume of a step with an open pane_gone stall" do
        stored["steps"]["plan"]["attempts"] = [stalled_attempt]

        row = command.resume(run: "wr_1")

        expect(error_output.string).to eq("#{hint}\n")
        expect(row["hint"]).to eq(hint)
      end

      it "hints for an open agent_gone stall too" do
        stored["steps"]["plan"]["attempts"] = [{"n" => 1, "stalls" => [{"cause" => "agent_gone", "since" => "2026-10-04T12:00:00Z"}]}]

        expect(command.resume(run: "wr_1")["hint"]).to eq(hint)
      end

      it "hints when the bound pane is gone and the attempt is open" do
        allow(panes).to receive(:alive?).with("wr_1").and_return(false)
        allow(panes).to receive(:default_pane).and_return("%9")

        expect(command.resume(run: "wr_1")["hint"]).to eq(hint)
      end

      it "does not hint for a healthy run" do
        row = command.resume(run: "wr_1")

        expect(error_output.string).to be_empty
        expect(row).not_to have_key("hint")
      end

      it "does not hint for a pane_gone reason whose attempt is already closed" do
        stored.merge!("state" => "waiting", "reason" => {"code" => "pane_gone", "details" => {"kind" => "dispatch"}})
        stored["steps"]["plan"] = {"state" => "waiting", "attempts" => [{"n" => 1, "ended_at" => "2026-10-04T12:00:00Z", "stalls" => [{"cause" => "pane_gone", "since" => "2026-10-04T12:00:00Z"}]}]}
        allow(panes).to receive(:default_pane).and_return("%9")

        expect(command.resume(run: "wr_1")).not_to have_key("hint")
        expect(error_output.string).to be_empty
      end
    end

    it "moves a run whose step could not be started because its pane was gone" do
      stored.merge!("state" => "waiting", "reason" => {"code" => "pane_gone", "details" => {"kind" => "dispatch"}})
      stored["steps"]["plan"]["state"] = "waiting"
      allow(panes).to receive(:default_pane).with("app").and_return("%9")

      command.resume(run: "wr_1")

      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: "%9", turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil)
    end

    it "keeps a run that was never bound (it waits for its first lock) in the pane it was started in, and starts no daemon" do
      stored.merge!("state" => "waiting", "pane" => "%7", "reason" => {"code" => "waiting_lock", "details" => {}})
      stored["steps"]["plan"] = {"state" => "waiting", "attempts" => []}
      allow(panes).to receive_messages(pane_of: nil, alive?: false)
      allow(panes).to receive(:default_pane)

      command.resume(run: "wr_1")

      expect(panes).not_to have_received(:default_pane)
      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: nil, turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil)
    end

    it "refuses what the engine would refuse before it looks for a pane or starts a daemon" do
      allow(panes).to receive(:alive?).with("wr_1").and_return(false)
      allow(panes).to receive(:default_pane)
      allow(panes).to receive(:locate)
      allow(engine).to receive(:refuse_resume).with(stored, from: "deploy", note: nil, accept_guard: false, guard_retry: false).and_raise(Workspace::UsageError, "No step \"deploy\"")

      expect { command.resume(run: "wr_1", from: "deploy", pane: "0.2") }.to raise_error(Workspace::UsageError)

      expect(panes).not_to have_received(:default_pane)
      expect(panes).not_to have_received(:locate)
      expect(engine).not_to have_received(:resume)
    end

    it "has the engine decide a step that reads running when the daemon says its pane's agent is idle" do
      allow(panes).to receive(:idle?).with("app", "%5").and_return(true)

      command.resume(run: "wr_1")

      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: nil, turn_over: {"step" => "plan", "attempt" => 1}, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil)
    end

    it "leaves a step running, deciding nothing, on a failed idle pane, and decides it once the flag clears" do
      shown_pane = {"pane_id" => "%5", "kind" => "claude", "state" => "idle", "turn_failed" => true}
      allow(panes).to receive(:idle?) { Workspace::WorkflowPanes.turn_over?(shown_pane, Time.now) }

      command.resume(run: "wr_1")
      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: nil, turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil)

      shown_pane["turn_failed"] = false
      command.resume(run: "wr_1")
      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: nil, turn_over: {"step" => "plan", "attempt" => 1}, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil)
    end

    it "asks about the pane the run is bound to now, wherever `restore` moved it, and the pane it was started in when it is bound to none" do
      allow(panes).to receive(:pane_of).with("wr_1").and_return("%7")
      command.resume(run: "wr_1")
      expect(panes).to have_received(:idle?).with("app", "%7")

      allow(panes).to receive(:pane_of).with("wr_1").and_return(nil)
      command.resume(run: "wr_1")
      expect(panes).to have_received(:idle?).with("app", "%5")
    end

    it "does not ask whether the pane is idle for a step with a reason, a named step, or a step that is not running" do
      allow(panes).to receive(:idle?).and_return(true)

      command.resume(run: "wr_1", from: "plan")
      stored["reason"] = {"code" => "turn_ended_incomplete", "details" => {}}
      command.resume(run: "wr_1")
      stored["reason"] = nil
      stored["steps"]["plan"]["state"] = "checking"
      command.resume(run: "wr_1")

      expect(panes).not_to have_received(:idle?)
      expect(engine).to have_received(:resume).with("wr_1", hash_including(actor: "person", turn_over: nil)).exactly(3).times
    end

    it "says nothing was done, and why, when an agent is working on the step" do
      allow(engine).to receive(:resume).and_return("id" => "wr_1", "workspace" => "app", "unchanged" => "an agent is working on step plan")

      row = command.resume(run: "wr_1")

      # The daemon was asked about the run's pane, said its agent is working, and the engine was not told the turn is over.
      expect(panes).to have_received(:idle?).with("app", "%5")
      expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: nil, turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: nil)
      expect(row).to include("outcome" => "unchanged", "reason" => nil, "message" => "Nothing was done: an agent is working on step plan.")
      expect(output.string.lines.last).to eq("Nothing was done: an agent is working on step plan.\n")
    end

    describe "from the run's own pane" do
      let(:parked_run) { {"id" => "wr_1", "workspace" => "app", "parked" => {"pane" => nil, "expires_at" => "2026-10-04T14:00:00Z"}} }
      let(:own_message) do
        "Run from the run's own pane, so nothing was typed. Once this turn ends, the agent daemon will carry out the resume. " \
          "End your turn now; a sub-agent should finish and let the main agent end its turn."
      end

      before do
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => nil, "status" => nil}]}
        allow(panes).to receive(:run_on).and_return(nil)
        allow(panes).to receive(:parkable?).with("app", "%5").and_return(true)
        allow(engine).to receive(:park).and_return(parked_run)
      end

      it "parks instead of typing when $TMUX_PANE names the pane" do
        live = shown("pane" => "%5", "current" => {"step" => "plan", "attempt" => 1, "state" => "running", "reason" => nil, "flags" => ["parked"],
                                                   "parked" => {"pane" => "%5", "expires_at" => "2026-10-04T14:00:00Z"}})
        allow(status).to receive(:run).with("wr_1").and_return("runs" => [live], "warnings" => [])
        row = command.resume(run: "wr_1", note: "say \"hi\"\nplease", caller_pane: "%5")

        expect(engine).to have_received(:park).with("wr_1", actor: "person", via: nil, from: nil, note: "say \"hi\"\nplease", pane: nil, turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil)
        expect(engine).not_to have_received(:resume)
        expect(row).to include("outcome" => "parked", "reason" => nil, "message" => own_message,
          "parked" => {"pane" => "%5", "expires_at" => "2026-10-04T14:00:00Z"})
        expect(output.string).not_to include("please")
        expect(row["waits"]).to include("kind" => "parked", "pane" => "%5")
        expect(output.string.scan("%5").size).to eq(1)
        expect(output.string.scan(Time.iso8601("2026-10-04T14:00:00Z").localtime.strftime("%H:%M:%S")).size).to eq(1)
        expect(output.string).not_to include("2026-10-04T14:00:00Z")
      end

      it "parks when only the process table puts the caller under the pane" do
        allow(panes).to receive(:pane_pid).with("app", "%5").and_return(200)
        allow(process_tree).to receive(:snapshot).and_return(instance_double(Workspace::ProcessTree::Snapshot, ancestors: [{pid: 4242}, {pid: 200}]))

        command.resume(run: "wr_1")

        expect(engine).to have_received(:park)
      end

      it "runs as today for --pane elsewhere, and parks for --pane naming the caller's pane" do
        allow(panes).to receive(:locate).with("app", "0.2").and_return("%8")
        command.resume(run: "wr_1", pane: "0.2", caller_pane: "%5")
        expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: "%8", turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: "%5")
        expect(engine).not_to have_received(:park)

        allow(panes).to receive(:locate).with("app", "0.1").and_return("%5")
        command.resume(run: "wr_1", pane: "0.1", caller_pane: "%5")
        expect(engine).to have_received(:park).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: "%5", turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil)
      end

      it "parks when the old pane is gone and the default pane is the caller's" do
        allow(panes).to receive(:alive?).with("wr_1").and_return(false)
        allow(panes).to receive(:default_pane).with("app").and_return("%5")
        allow(panes).to receive(:pane_of).with("wr_1").and_return("%2")

        command.resume(run: "wr_1", caller_pane: "%5")

        expect(engine).to have_received(:park).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: "%5", turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil)
      end

      it "resumes at once on a step being reviewed, which types only into the review pane, and parks --from there" do
        stored["steps"]["plan"]["state"] = "reviewing"

        command.resume(run: "wr_1", caller_pane: "%5")
        expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: nil, pane: nil, turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil, accept_guard: false, guard_retry: false, caller_pane: "%5")
        expect(engine).not_to have_received(:park)

        command.resume(run: "wr_1", from: "plan", caller_pane: "%5")
        expect(engine).to have_received(:park).with("wr_1", actor: "person", via: nil, from: "plan", note: nil, pane: nil, turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil)
      end

      it "keeps today's path when the pane cannot be parked on" do
        allow(panes).to receive(:parkable?).and_return(false)

        command.resume(run: "wr_1", caller_pane: "%5")

        expect(engine).to have_received(:resume)
        expect(engine).not_to have_received(:park)
      end

      it "still refuses a guarded step from its own pane" do
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => "unchanged", "status" => nil}]}
        allow(panes).to receive(:run_on).with("%5").and_return("wr_1")

        expect { command.resume(run: "wr_1", caller_pane: "%5") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("bound_pane") }
        expect(engine).not_to have_received(:park)
      end

      it "reports unchanged when the engine stores nothing" do
        allow(engine).to receive(:park).and_return(parked_run.merge("unchanged" => "an agent is working on step plan"))

        row = command.resume(run: "wr_1", caller_pane: "%5")

        expect(row).to include("outcome" => "unchanged", "message" => "Nothing was done: an agent is working on step plan.")
        expect(row).not_to have_key("parked")
      end

      it "tells a repeated call to end its turn, and what was not kept" do
        stored["parked"] = {"id" => "p1", "expires_at" => "2026-10-04T14:00:00Z"}
        allow(engine).to receive(:park).and_return(parked_run.merge("unchanged" => "a resume is already parked for pane %5"))

        live = shown("pane" => "%5", "current" => {"step" => "plan", "attempt" => 1, "state" => "running", "reason" => nil, "flags" => ["parked"],
                                                   "parked" => {"pane" => "%5", "expires_at" => "2026-10-04T14:00:00Z"}})
        allow(status).to receive(:run).with("wr_1").and_return("runs" => [live], "warnings" => [])

        plain = command.resume(run: "wr_1", caller_pane: "%5")
        expect(plain["waits"]).to include("kind" => "parked", "pane" => "%5", "expires_at" => "2026-10-04T14:00:00Z")
        expect(output.string.scan("%5").size).to eq(1)
        expect(output.string.scan(Time.iso8601("2026-10-04T14:00:00Z").localtime.strftime("%H:%M:%S")).size).to eq(1)
        given = command.resume(run: "wr_1", note: "more", caller_pane: "%5")

        expect(plain["message"]).to eq("Nothing was done: a resume is already parked. End your turn now.")
        expect(given["message"]).to eq("Nothing was done: a resume is already parked. End your turn now. " \
          "The --from, --note or --pane given to this call was not kept.")
      end

      it "shows no reason and no resume action over a stored pane_busy while parked" do
        live = shown("current" => {"step" => "plan", "attempt" => 1, "state" => "running", "reason" => nil, "flags" => ["parked"],
                                   "parked" => {"pane" => "%5", "expires_at" => "2026-10-04T14:00:00Z"}})
        allow(status).to receive(:run).with("wr_1").and_return("runs" => [live], "warnings" => [])
        stored["reason"] = {"code" => "waiting_you", "details" => {"kind" => "dispatch", "error" => "pane_busy"}}

        row = command.resume(run: "wr_1", caller_pane: "%5")

        expect(row).to include("outcome" => "parked", "reason" => nil)
        expect(output.string).not_to match(/waiting_you|workspace workflow resume/)
        expect(Workspace::JsonEnvelope::FAILED_OUTCOMES).not_to include("parked")
      end
    end

    it "leaves a finished run to the engine, which refuses it, and looks nothing up for it" do
      stored["state"] = "completed"
      allow(panes).to receive(:alive?).with("wr_1").and_return(false)
      allow(panes).to receive(:default_pane)
      allow(engine).to receive(:resume).and_raise(Workspace::Error.new("finished", code: "run_not_active"))

      expect { command.resume(run: "wr_1") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("run_not_active") }
      expect(panes).not_to have_received(:default_pane)
      expect(engine).not_to have_received(:refuse_resume)
    end

    # The engine runs the guard under the run's lock, after its own step checks; this one does the same.
    def guarded(verb)
      allow(engine).to receive(verb) do |_id, guard:, **|
        guard.call(stored)
        {"id" => "wr_1", "workspace" => "app"}
      end
    end

    def process(pid, ppid)
      {pid: pid, ppid: ppid, lstart: "start-#{pid}", command: "proc"}
    end

    # This process (4242) under a shell (300) under the pane's own shell (200) when +under+; else under 999.
    def tree(under: true)
      ancestors = under ? [process(300, 200), process(200, 1)] : [process(999, 1)]
      snapshot = instance_double(Workspace::ProcessTree::Snapshot)
      allow(snapshot).to receive(:ancestors).with(4242).and_return(ancestors)
      allow(process_tree).to receive(:snapshot).and_return(snapshot)
    end

    before do
      allow(panes).to receive(:run_on).and_return(nil)
      allow(panes).to receive(:pane_pid).with("app", "%5").and_return(200)
      allow(panes).to receive(:pane_pid).with("app", "%6").and_return(210)
      tree(under: false)
    end

    it "cancels and rejects, handing the engine the step and attempt the caller saw" do
      allow(engine).to receive(:cancel).with("wr_1", actor: "person", via: nil, reason: nil).and_return("id" => "wr_1", "workspace" => "app")
      allow(engine).to receive(:reject).with("wr_1", actor: "person", via: nil, note: "Too big.", to: "plan", step: "plan", attempt: 2, guard: kind_of(Proc), extra_attempts: 3, extra_tokens: nil, extra_seconds: nil)
        .and_return("id" => "wr_1", "workspace" => "app")

      expect(command.cancel(run: "wr_1")).to include("outcome" => "cancelled")
      expect(command.reject(run: "wr_1", note: "Too big.", to: "plan", step: "plan", attempt: 2, extra_attempts: 3)).to include("outcome" => "rejected")
    end

    it "pauses as the person, handing the engine the reason and --interrupt, and answers whether the keys were pressed" do
      allow(engine).to receive(:pause).with("wr_1", actor: "person", via: nil, text: "look first", interrupt: true)
        .and_return("id" => "wr_1", "workspace" => "app", "interrupted" => true)
      allow(engine).to receive(:pause).with("wr_1", actor: "person", via: nil, text: nil, interrupt: false)
        .and_return("id" => "wr_1", "workspace" => "app", "interrupted" => false)

      expect(command.pause(run: "wr_1", interrupt: true, reason: "look first")).to include("outcome" => "paused", "interrupted" => true)
      expect(command.pause(run: "wr_1")).to include("outcome" => "paused", "interrupted" => false)
    end

    it "unpauses as the person and answers what the unpause did" do
      unpaused = {"action" => "dispatch", "held" => "attempt", "continued" => true}
      allow(engine).to receive(:unpause).with("wr_1", actor: "person", via: nil).and_return("id" => "wr_1", "workspace" => "app", "unpaused" => unpaused)

      expect(command.unpause(run: "wr_1")).to include("outcome" => "unpaused", "unpaused" => unpaused)
    end

    it "lets the engine's refusals of a pause and an unpause through" do
      allow(engine).to receive(:pause).and_raise(Workspace::Error.new("already", code: "already_paused"))
      allow(engine).to receive(:unpause).and_raise(Workspace::Error.new("not", code: "not_paused"))

      expect { command.pause(run: "wr_1") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("already_paused") }
      expect { command.unpause(run: "wr_1") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("not_paused") }
    end

    it "refuses unpause and pause --interrupt from a pane bound to the run, so its agent can't lift or force a hold, but lets a plain pause through" do
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
      allow(engine).to receive(:pause).and_return("id" => "wr_1", "workspace" => "app", "interrupted" => false)
      allow(engine).to receive(:unpause)

      expect { command.unpause(run: "wr_1", caller_pane: "%5") }
        .to raise_error(Workspace::Error, /A pause is lifted by a person: .*so `workflow unpause` is refused here/) { |error| expect(error.code).to eq("bound_pane") }
      expect { command.pause(run: "wr_1", interrupt: true, caller_pane: "%5") }
        .to raise_error(Workspace::Error, /so `workflow pause --interrupt` is refused here/) { |error| expect(error.code).to eq("bound_pane") }
      expect(engine).not_to have_received(:unpause)
      expect(command.pause(run: "wr_1", caller_pane: "%5")).to include("outcome" => "paused")
    end

    it "refuses unpause from a process under the run's pane" do
      tree(under: true)
      allow(lock_holder).to receive(:current).and_return(nil)
      allow(engine).to receive(:unpause)

      expect { command.unpause(run: "wr_1") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("bound_pane") }
      expect(engine).not_to have_received(:unpause)
    end

    it "says the interrupt keys could not be pressed, with the failure as the row's warning" do
      allow(engine).to receive(:pause).and_return("id" => "wr_1", "workspace" => "app", "interrupted" => false, "interrupt_warning" => "tmux said no")

      row = command.pause(run: "wr_1", interrupt: true)

      expect(row).to include("outcome" => "paused", "interrupted" => false, "warning" => "tmux said no")
      expect(row["run"]).not_to have_key("interrupt_warning")
      expect(output.string).to include("Paused, but the interrupt keys could not be pressed.", "warning: tmux said no")
    end

    it "hands --extra-tokens of a reject to the engine" do
      allow(engine).to receive(:reject).and_return("id" => "wr_1", "workspace" => "app")

      command.reject(run: "wr_1", note: "No.", extra_tokens: 9)

      expect(engine).to have_received(:reject).with("wr_1", hash_including(actor: "person", extra_tokens: 9))
    end

    it "approves a gate from a terminal, or from a pane bound to nothing, handing the engine what the caller saw" do
      guarded(:approve)

      expect(command.approve(run: "wr_1", note: "Go.")).to include("outcome" => "approved")
      expect(command.approve(run: "wr_1", note: "Go.", step: "plan", attempt: 1, note_sha256: "a" * 64, caller_pane: "%3")).to include("outcome" => "approved")
      expect(engine).to have_received(:approve).with("wr_1", actor: "person", via: nil, note: "Go.", step: "plan", attempt: 1, note_sha256: "a" * 64, guard: kind_of(Proc))
    end

    it "refuses to approve or reject from a pane a run is bound to, so an agent doesn't pass its own gate" do
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
      guarded(:approve)
      guarded(:reject)

      expect { command.approve(run: "wr_1", caller_pane: "%5") }
        .to raise_error(Workspace::Error, /A gate is passed by a person: this pane \(%5\) is bound to workflow run wr_1, so `workflow approve` is refused here/) { |error|
          expect(error.code).to eq("bound_pane")
          expect(error.details).to eq("pane" => "%5", "run_id" => "wr_1")
        }
      expect { command.reject(run: "wr_1", note: "No.", caller_pane: "%5") }
        .to raise_error(Workspace::Error, /so `workflow reject` is refused here/) { |error| expect(error.code).to eq("bound_pane") }
    end

    it "refuses approve and reject from a review pane of the run, as from its author's pane" do
      allow(panes).to receive(:run_on).with("%9").and_return(nil)
      allow(panes).to receive(:bound_on).with("%9").and_return(run_id: "wr_1", role: "reviewer")
      guarded(:approve)

      expect { command.approve(run: "wr_1", caller_pane: "%9") }.to raise_error(Workspace::Error) { |error|
        expect(error.code).to eq("bound_pane")
        expect(error.details).to eq("pane" => "%9", "run_id" => "wr_1")
      }
    end

    it "refuses approve and reject from a process under the run's pane, with TMUX_PANE unset or another pane's, naming the agent" do
      tree(under: true)
      allow(lock_holder).to receive(:current).and_return(kind: "agent", pid: 300, started: "start-300", pane: nil, worktree: "/src/app")
      guarded(:approve)
      guarded(:reject)

      [-> { command.approve(run: "wr_1") }, -> { command.approve(run: "wr_1", caller_pane: "%6") },
        -> { command.reject(run: "wr_1", note: "No.") }].each do |call|
        expect(&call).to raise_error(Workspace::Error, /this process runs under pane %5, which workflow run wr_1 is bound to/) { |error|
          expect(error.code).to eq("bound_pane")
          expect(error.details).to eq("pane" => "%5", "run_id" => "wr_1", "agent" => {"pid" => 300, "started" => "start-300"})
        }
      end
    end

    it "checks the pane the run is bound to now, else the one it was started in" do
      allow(panes).to receive(:pane_of).with("wr_1").and_return("%6")
      tree(under: true)
      guarded(:approve)

      # The run moved to %6 (pid 210); this process is under %5's shell, not %6's.
      expect(command.approve(run: "wr_1")).to include("outcome" => "approved")

      allow(panes).to receive(:pane_of).with("wr_1").and_return(nil)
      allow(lock_holder).to receive(:current).and_return(nil)
      expect { command.approve(run: "wr_1") }.to raise_error(Workspace::Error) { |error|
        expect(error.details).to eq("pane" => "%5", "run_id" => "wr_1", "agent" => nil)
      }
    end

    it "runs only the TMUX_PANE check when tmux or the process table can't be read" do
      guarded(:approve)
      allow(panes).to receive(:pane_pid).and_return(nil)
      expect(command.approve(run: "wr_1")).to include("outcome" => "approved")

      allow(panes).to receive(:pane_pid).with("app", "%5").and_return(200)
      allow(process_tree).to receive(:snapshot).and_raise(Workspace::Error, "ps timed out")
      expect(command.approve(run: "wr_1")).to include("outcome" => "approved")

      allow(process_tree).to receive(:snapshot).and_raise(Errno::ENOENT, "ps")
      expect(command.approve(run: "wr_1")).to include("outcome" => "approved")
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
      expect { command.approve(run: "wr_1", caller_pane: "%5") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("bound_pane") }
    end

    it "refuses `resume --from` at a waiting gate from a pane a run is bound to, and allows it elsewhere" do
      stored["state"] = "waiting"
      stored["steps"]["plan"] = {"state" => "passed", "attempts" => [{"n" => 1}], "gate" => {"state" => "waiting"}}
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
      allow(panes).to receive(:run_on).with("%3").and_return(nil)

      expect { command.resume(run: "wr_1", from: "verify", caller_pane: "%5") }
        .to raise_error(Workspace::Error, /so `workflow resume --from` is refused here/) { |error| expect(error.code).to eq("bound_pane") }
      expect(engine).not_to have_received(:resume)

      command.resume(run: "wr_1", from: "verify", caller_pane: "%3")
      command.resume(run: "wr_1", from: "verify")
      expect(engine).to have_received(:resume).twice
    end

    describe "accepting a guard stop" do
      before do
        stored.merge!("state" => "waiting", "reason" => {"code" => "failed_check", "details" => {"cause" => "guard", "guard" => "head_moved"}})
        stored["steps"]["plan"]["state"] = "failed"
        allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
        allow(panes).to receive(:run_on).with("%3").and_return(nil)
      end

      it "hands --accept-guard, --retry, the note and the caller's pane to the engine's refusal check and resume" do
        command.resume(run: "wr_1", note: "Mine.", accept_guard: true, guard_retry: true, caller_pane: "%3")

        expect(engine).to have_received(:refuse_resume).with(stored, from: nil, note: "Mine.", accept_guard: true, guard_retry: true)
        expect(engine).to have_received(:resume).with("wr_1", actor: "person", via: nil, from: nil, note: "Mine.", pane: nil, turn_over: nil, extra_attempts: nil, extra_tokens: nil, extra_seconds: nil, extra_rounds: nil,
          accept_guard: true, guard_retry: true, caller_pane: "%3")
      end

      it "is refused from the run's bound pane, and never parked" do
        allow(panes).to receive(:parkable?).and_return(true)

        expect { command.resume(run: "wr_1", note: "Mine.", accept_guard: true, caller_pane: "%5") }
          .to raise_error(Workspace::Error, /A guard stop is accepted by a person.*`workflow resume --accept-guard` is refused here/m) { |error| expect(error.code).to eq("bound_pane") }
        expect(engine).not_to have_received(:resume)
      end
    end

    describe "a plain resume of a step with a guard or a check" do
      before do
        allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
        allow(panes).to receive(:run_on).with("%3").and_return(nil)
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => "unchanged", "status" => nil}]}
      end

      it "is refused from the bound pane, with the run left alone" do
        expect { command.resume(run: "wr_1", caller_pane: "%5") }
          .to raise_error(Workspace::Error, /A guarded or checked step is resumed by a person.*`workflow resume` is refused here/m) { |error| expect(error.code).to eq("bound_pane") }
        expect(engine).not_to have_received(:resume)
      end

      it "is refused for a step with only a status check" do
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => nil, "status" => {"run" => "bin/check"}}]}

        expect { command.resume(run: "wr_1", caller_pane: "%5") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("bound_pane") }
      end

      it "is refused for a step with a command proof, which runs a shell" do
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => nil, "status" => nil, "require" => [{"command" => "lint"}]}]}

        expect { command.resume(run: "wr_1", caller_pane: "%5") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("bound_pane") }
      end

      it "is refused for a step with an exec proof, which runs a program" do
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => nil, "status" => nil, "require" => [{"exec" => ["bin/check", "--all"], "timeout" => 300}]}]}

        expect { command.resume(run: "wr_1", caller_pane: "%5") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("bound_pane") }
      end

      it "is not refused for the other proofs, which use the guard's own git" do
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => nil, "status" => nil, "require" => [{"commits" => 1}, {"remote_unchanged" => true}]}]}

        expect { command.resume(run: "wr_1", caller_pane: "%5") }.not_to raise_error
      end

      it "is allowed from another pane, and from the bound pane with --from" do
        command.resume(run: "wr_1", caller_pane: "%3")
        command.resume(run: "wr_1", from: "plan", caller_pane: "%5")

        expect(engine).to have_received(:resume).twice
      end

      it "is allowed from the bound pane for a step with neither" do
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => nil, "status" => nil}]}

        command.resume(run: "wr_1", caller_pane: "%5")

        expect(engine).to have_received(:resume)
      end
    end

    describe "#advance on a paused run" do
      let(:now) { Time.utc(2026, 10, 4, 13, 0, 0) }
      subject(:command) do
        described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
          process_tree: process_tree, lock_holder: lock_holder, pid: 4242, clock: -> { now }, output: output, error_output: StringIO.new)
      end

      before do
        stored["paused"] = {"since" => "2026-10-04T12:00:00Z", "by" => "person"}
        allow(engine).to receive(:turn_ended)
        allow(engine).to receive(:tick)
      end

      it "still hands a turn end to the engine, which evaluates it" do
        command.advance(run: "wr_1", turn_ended: true, pane: "%5", stopped_at: now)

        expect(engine).to have_received(:turn_ended).with("wr_1", actor: "daemon", pane: "%5", turn_started: nil, stopped_at: now, background: [], transcript_path: nil)
        expect(engine).not_to have_received(:tick)
      end

      it "hands the transcript path on to the engine" do
        command.advance(run: "wr_1", turn_ended: true, pane: "%5", stopped_at: now, transcript_path: "/t/s.jsonl")

        expect(engine).to have_received(:turn_ended).with("wr_1", actor: "daemon", pane: "%5", turn_started: nil, stopped_at: now, background: [], transcript_path: "/t/s.jsonl")
      end

      it "hands a tick without a turn end to the engine's tick" do
        command.advance(run: "wr_1")

        expect(engine).to have_received(:tick).with("wr_1", actor: "daemon")
        expect(engine).not_to have_received(:turn_ended)
      end
    end

    describe "#advance with a parked resume" do
      let(:error_output) { StringIO.new }
      let(:now) { Time.utc(2026, 10, 4, 13, 0, 0) }
      subject(:command) do
        described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
          process_tree: process_tree, lock_holder: lock_holder, pid: 4242, clock: -> { now }, output: output, error_output: error_output)
      end

      before do
        stored["parked"] = {"id" => "p1", "pane" => nil, "expires_at" => "2026-10-04T13:30:00Z"}
        allow(engine).to receive(:turn_ended)
        allow(engine).to receive(:tick)
        allow(engine).to receive(:release_park).and_return("id" => "wr_1")
        allow(engine).to receive(:park_failed)
        allow(panes).to receive(:pane_of).with("wr_1").and_return("%5")
        allow(panes).to receive(:main_turn_over?).and_return(false)
        allow(panes).to receive(:pane_gone?).and_return(false)
        allow(panes).to receive(:agent_gone?).and_return(false)
      end

      def expired!
        stored["parked"]["expires_at"] = "2026-10-04T12:59:59Z"
      end

      it "releases on proof, for a Stop's advance and a tick's, and never decides the step" do
        allow(panes).to receive(:main_turn_over?).with("app", "%5").and_return(true)

        command.advance(run: "wr_1", turn_ended: true, pane: "%5", stopped_at: now)
        command.advance(run: "wr_1")

        expect(engine).to have_received(:release_park).with("wr_1", "p1", actor: "daemon").twice
        expect(engine).not_to have_received(:turn_ended)
        expect(engine).not_to have_received(:tick)
      end

      it "looks at the pane the resume named before the bound one, and the stored one last" do
        stored["parked"]["pane"] = "%6"
        command.advance(run: "wr_1")
        expect(panes).to have_received(:main_turn_over?).with("app", "%6")

        stored["parked"]["pane"] = nil
        allow(panes).to receive(:pane_of).with("wr_1").and_return(nil)
        command.advance(run: "wr_1")
        expect(panes).to have_received(:main_turn_over?).with("app", "%5")
      end

      it "leaves the park for the next tick with no proof" do
        command.advance(run: "wr_1")

        expect(engine).not_to have_received(:release_park)
        expect(engine).not_to have_received(:park_failed)
        expect(engine).not_to have_received(:tick)
      end

      it "ends the park as parked_timeout past its limit" do
        expired!

        command.advance(run: "wr_1")

        expect(engine).to have_received(:park_failed).with("wr_1", "p1", actor: "daemon", code: "parked_timeout", message: Workspace::WorkflowEngine.park_timeout_message("%5"))
      end

      it "says why when the release raises after the park is gone" do
        allow(engine).to receive(:release_park).and_raise(TypeError, "bad run file")
        allow(panes).to receive(:main_turn_over?).and_return(true)

        command.advance(run: "wr_1")

        expect(error_output.string).to include("the parked resume of run wr_1 failed: bad run file")
      end

      it "names the thrown-away check in the timeout of a step that reads checking" do
        expired!
        stored["steps"]["plan"]["state"] = "checking"

        command.advance(run: "wr_1")

        expect(engine).to have_received(:park_failed).with("wr_1", "p1", actor: "daemon", code: "parked_timeout",
          message: Workspace::WorkflowEngine.park_timeout_message("%5", checking: true))
      end

      it "releases past the limit when the turn is proven over" do
        expired!
        allow(panes).to receive(:main_turn_over?).and_return(true)

        command.advance(run: "wr_1")

        expect(engine).to have_received(:release_park)
        expect(engine).not_to have_received(:park_failed)
      end

      it "ends the park when the pane is gone" do
        allow(panes).to receive(:pane_gone?).with("%5", workspace: "app").and_return(true)

        command.advance(run: "wr_1")

        expect(engine).to have_received(:park_failed).with("wr_1", "p1", actor: "daemon", code: "pane_gone", message: /pane %5 of 'app' is gone/)
      end

      it "ends the park when the pane shows a shell" do
        allow(panes).to receive(:agent_gone?).with("app", "%5").and_return(true)

        command.advance(run: "wr_1")

        expect(engine).to have_received(:park_failed).with("wr_1", "p1", actor: "daemon", code: "not_an_agent", message: "the agent in pane %5 has exited, so nothing was typed")
      end

      it "does not end the park over a daemon that does not answer: agent_gone? is false and the next tick looks again" do
        command.advance(run: "wr_1")

        expect(panes).to have_received(:agent_gone?)
        expect(engine).not_to have_received(:park_failed)
      end

      it "turns a refused release into the end of the park" do
        %w[gate_waiting pane_has_run].each do |code|
          allow(engine).to receive(:release_park).and_raise(Workspace::Error.new("Refused.\nMore.", code: code))
          allow(panes).to receive(:main_turn_over?).and_return(true)

          command.advance(run: "wr_1")

          expect(engine).to have_received(:park_failed).with("wr_1", "p1", actor: "daemon", code: code, message: "Refused.")
        end
      end

      it "asks tmux again for a release that raised no_such_pane and passes the answer" do
        allow(engine).to receive(:release_park).and_raise(Workspace::Error.new("No pane.", code: "no_such_pane"))
        allow(panes).to receive(:main_turn_over?).and_return(true)

        command.advance(run: "wr_1")
        expect(panes).to have_received(:pane_gone?).with("%5", workspace: "app")
        expect(engine).to have_received(:park_failed).with("wr_1", "p1", actor: "daemon", code: "no_such_pane", message: "No pane.", gone: false)

        allow(panes).to receive(:pane_gone?).and_return(true)
        command.advance(run: "wr_1")
        expect(engine).to have_received(:park_failed).with("wr_1", "p1", actor: "daemon", code: "no_such_pane", message: "No pane.", gone: true)
      end

      it "records nothing when the run ended under the release" do
        %w[run_not_active unknown_run].each do |code|
          allow(engine).to receive(:release_park).and_raise(Workspace::Error.new("gone", code: code))
          allow(panes).to receive(:main_turn_over?).and_return(true)

          expect(command.advance(run: "wr_1")).to be_nil
        end
        expect(engine).not_to have_received(:park_failed)
      end

      it "turns any other failure of the release into code error" do
        allow(engine).to receive(:release_park).and_raise(TypeError, "bad run file")
        allow(panes).to receive(:main_turn_over?).and_return(true)

        command.advance(run: "wr_1")

        expect(engine).to have_received(:park_failed).with("wr_1", "p1", actor: "daemon", code: "error", message: "bad run file")
      end

      it "logs a park_failed that raises, and returns" do
        expired!
        allow(engine).to receive(:park_failed).and_raise(Workspace::Error.new("disk full", code: "error"))
        expect(command.advance(run: "wr_1")).to be_nil

        allow(engine).to receive(:park_failed).and_raise(TypeError, "bad run file")
        expect(command.advance(run: "wr_1")).to be_nil

        expect(error_output.string).to include("could not end the parked resume of run wr_1: disk full", "could not end the parked resume of run wr_1: bad run file")
      end

      it "stays quiet about a park_failed the run's end got ahead of" do
        expired!
        allow(engine).to receive(:park_failed).and_raise(Workspace::Error.new("gone", code: "run_not_active"))

        expect(command.advance(run: "wr_1")).to be_nil
        expect(error_output.string).to eq("")
      end

      it "logs a release that did nothing, without ending the park" do
        allow(panes).to receive(:main_turn_over?).and_return(true)
        allow(engine).to receive(:release_park).and_return("id" => "wr_1", "unchanged" => "an agent is working on step plan")

        command.advance(run: "wr_1")

        expect(error_output.string).to include("the parked resume of run wr_1 did nothing: an agent is working on step plan")
        expect(engine).not_to have_received(:park_failed)
      end

      describe "from inside the target pane" do
        before do
          allow(panes).to receive(:pane_pid).with("app", "%5").and_return(200)
          allow(panes).to receive(:main_turn_over?).and_return(true)
          allow(panes).to receive(:pane_gone?).and_return(true)
          allow(panes).to receive(:agent_gone?).and_return(true)
        end

        def under_pane(under)
          snapshot = instance_double(Workspace::ProcessTree::Snapshot)
          ancestors = [{pid: 300, ppid: under ? 200 : 1}, {pid: under ? 200 : 999, ppid: 1}]
          allow(snapshot).to receive(:ancestors).with(4242).and_return(ancestors)
          allow(process_tree).to receive(:snapshot).and_return(snapshot)
        end

        it "does nothing through $TMUX_PANE, with no look at the process table" do
          command.advance(run: "wr_1", caller_pane: "%5")

          expect(engine).not_to have_received(:release_park)
          expect(engine).not_to have_received(:park_failed)
        end

        it "does nothing through the process table, with $TMUX_PANE unset or another pane's" do
          under_pane(true)

          command.advance(run: "wr_1")
          command.advance(run: "wr_1", caller_pane: "%6")

          expect(engine).not_to have_received(:release_park)
          expect(engine).not_to have_received(:park_failed)
        end

        it "still records parked_timeout past the limit, and releases nothing" do
          under_pane(true)
          expired!

          command.advance(run: "wr_1")

          expect(engine).not_to have_received(:release_park)
          expect(engine).to have_received(:park_failed).with("wr_1", "p1", actor: "daemon", code: "parked_timeout", message: /did not end within 1 hour/)
        end

        it "releases from a process under another pane" do
          under_pane(false)

          command.advance(run: "wr_1")

          expect(engine).to have_received(:release_park)
        end
      end

      it "keeps the checked-step refusal ahead of the park" do
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => "unchanged", "status" => nil}]}
        allow(panes).to receive(:run_on).with("%5").and_return("wr_1")

        expect { command.advance(run: "wr_1", caller_pane: "%5") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("bound_pane") }
        expect(engine).not_to have_received(:release_park)
      end
    end

    describe "#advance for a step with a guard or a check" do
      before do
        allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
        allow(panes).to receive(:run_on).with("%3").and_return(nil)
        allow(engine).to receive(:turn_ended)
        allow(engine).to receive(:tick)
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => "unchanged", "status" => nil}]}
      end

      it "is refused from the bound pane, with nothing decided" do
        expect { command.advance(run: "wr_1", turn_ended: true, pane: "%5", caller_pane: "%5") }
          .to raise_error(Workspace::Error) { |error| expect(error.code).to eq("bound_pane") }
        expect { command.advance(run: "wr_1", caller_pane: "%5") }.to raise_error(Workspace::Error)
        expect(engine).not_to have_received(:turn_ended)
        expect(engine).not_to have_received(:tick)
      end

      it "is what the daemon's process does: no caller pane, so the turn's end is decided" do
        command.advance(run: "wr_1", turn_ended: true, pane: "%5", caller_pane: nil)
        command.advance(run: "wr_1", caller_pane: "%3")

        expect(engine).to have_received(:turn_ended).with("wr_1", actor: "daemon", pane: "%5", turn_started: nil, stopped_at: nil, background: [], transcript_path: nil)
        expect(engine).to have_received(:tick).with("wr_1", actor: "daemon")
      end

      it "is allowed from the bound pane for a step with neither" do
        stored["definition"] = {"steps" => [{"id" => "plan", "guard" => nil, "status" => nil}]}

        command.advance(run: "wr_1", turn_ended: true, pane: "%5", caller_pane: "%5")

        expect(engine).to have_received(:turn_ended)
      end

      it "leaves a run the store doesn't have to the engine's own refusal" do
        allow(store).to receive(:run).with("wr_9").and_raise(Workspace::Error.new("no run", code: "unknown_run"))

        command.advance(run: "wr_9", turn_ended: true, caller_pane: "%5")

        expect(engine).to have_received(:turn_ended).with("wr_9", actor: "daemon", pane: nil, turn_started: nil, stopped_at: nil, background: [], transcript_path: nil)
      end
    end

    it "lets the run's own pane resume from a step when the run is not at a gate" do
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")

      command.resume(run: "wr_1", from: "plan", caller_pane: "%5")

      expect(engine).to have_received(:resume)
    end
  end

  describe "#advance" do
    it "hands the step a fan_out sibling's pane was bound for to the engine, and judges that step's checks" do
      run = Workspace::WorkflowRun.from_h("id" => "wr_1", "current" => "test", "definition" => {"steps" => [{"id" => "lint", "group" => "checks", "status" => "true"}, {"id" => "test", "group" => "checks"}]})
      allow(store).to receive(:run).with("wr_1").and_return(run)
      allow(engine).to receive(:turn_ended)
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")

      expect { command.advance(run: "wr_1", turn_ended: true, pane: "%5", step: "lint", caller_pane: "%5") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("bound_pane") }
      command.advance(run: "wr_1", turn_ended: true, pane: "%6", step: "test")

      expect(engine).to have_received(:turn_ended).with("wr_1", actor: "daemon", pane: "%6", turn_started: nil, stopped_at: nil, background: [], transcript_path: nil, step: "test")
    end

    it "tells the engine a turn ended in a pane, or takes the timer's look" do
      allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h("id" => "wr_1", "current" => "plan", "definition" => {"steps" => [{"id" => "plan"}]}))
      allow(engine).to receive(:turn_ended)
      allow(engine).to receive(:tick)

      command.advance(run: "wr_1", turn_ended: true, pane: "%5")
      command.advance(run: "wr_1", turn_ended: true, pane: "%5", turn_started: Time.utc(2026, 10, 4, 12))
      command.advance(run: "wr_1")

      expect(engine).to have_received(:turn_ended).with("wr_1", actor: "daemon", pane: "%5", turn_started: nil, stopped_at: nil, background: [], transcript_path: nil)
      expect(engine).to have_received(:turn_ended).with("wr_1", actor: "daemon", pane: "%5", turn_started: Time.utc(2026, 10, 4, 12), stopped_at: nil, background: [], transcript_path: nil)
      expect(engine).to have_received(:tick).with("wr_1", actor: "daemon")
      expect(output.string).to eq("")
    end

    it "passes the background tasks to the engine, and [] for nil from the nudger" do
      allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h("id" => "wr_1", "current" => "plan", "definition" => {"steps" => [{"id" => "plan"}]}))
      allow(engine).to receive(:turn_ended)
      tasks = [{"id" => "k12345678", "type" => "MCP task"}]

      command.advance(run: "wr_1", turn_ended: true, pane: "%5", background: tasks, transcript_path: nil)
      command.advance(run: "wr_1", turn_ended: true, pane: "%5", background: nil)

      expect(engine).to have_received(:turn_ended).with("wr_1", actor: "daemon", pane: "%5", turn_started: nil, stopped_at: nil, background: tasks, transcript_path: nil)
      expect(engine).to have_received(:turn_ended).with("wr_1", actor: "daemon", pane: "%5", turn_started: nil, stopped_at: nil, background: [], transcript_path: nil)
    end

    context "with a run whose infra retry is due" do
      let(:infra_retry) { instance_double(Workspace::WorkflowInfraRetry, call: [:restarted, 1, "%9"]) }
      let(:due_run) do
        Workspace::WorkflowRun.from_h("id" => "wr_1", "workspace" => "app", "current" => "plan", "state" => "running", "definition" => {"steps" => [{"id" => "plan"}]},
          "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:00:00Z"}]}},
          "sweep" => {"step" => "plan", "attempt" => 1, "stalled" => {"agent_gone" => {"at" => "2026-10-04T12:50:00Z"}},
                      "infra_retry" => {"cause" => "agent_gone", "n" => 1, "max" => 2, "scheduled_at" => "2026-10-04T12:50:00Z", "due" => "2026-10-04T12:51:00Z"}})
      end

      before do
        allow(store).to receive(:run).with("wr_1").and_return(due_run)
        allow(engine).to receive(:tick)
        allow(engine).to receive(:turn_ended)
      end

      it "hands it to the infra retry on the timer's look, instead of the engine's tick" do
        expect(command.advance(run: "wr_1")).to be_nil

        expect(infra_retry).to have_received(:call).with(due_run)
        expect(engine).not_to have_received(:tick)
      end

      it "still tells the engine a turn ended, and never starts the retry for it" do
        command.advance(run: "wr_1", turn_ended: true, pane: "%5")

        expect(engine).to have_received(:turn_ended).with("wr_1", actor: "daemon", pane: "%5", turn_started: nil, stopped_at: nil, background: [], transcript_path: nil)
        expect(infra_retry).not_to have_received(:call)
      end

      it "ticks a run whose retry is still waiting" do
        waiting = Workspace::WorkflowRun.from_h(due_run.to_h.merge("sweep" => due_run.to_h["sweep"].merge("infra_retry" => due_run.to_h["sweep"]["infra_retry"].merge("due" => "2026-10-04T13:05:00Z"))))
        allow(store).to receive(:run).with("wr_1").and_return(waiting)

        command.advance(run: "wr_1")

        expect(engine).to have_received(:tick).with("wr_1", actor: "daemon")
        expect(infra_retry).not_to have_received(:call)
      end
    end
  end

  describe "#step_done" do
    it "reports on the step a sibling's pane is bound for" do
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
      allow(panes).to receive(:step_on).with("%5").and_return("lint")
      allow(engine).to receive(:report).with("wr_1", actor: "agent", status: "pass", summary: nil, code: nil, step: "lint")
        .and_return("run_id" => "wr_1", "step" => "lint", "attempt" => 1, "reported" => {"status" => "pass", "summary" => nil, "at" => "t"})
      allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h("workspace" => "app"))

      expect(command.step_done(pane: "%5")).to include("step" => "lint")
    end

    describe "a pane bound to a fan_out group whole" do
      let(:grouped) do
        Workspace::WorkflowDefinition.parse(<<~YAML, id: "flow", source: "global", path: "/defs/flow.yml")
          steps:
            checks:
              fan_out:
                lint:
                  prompt: L
                  produces: [lint.md]
                test:
                  prompt: T
                  produces: [test.md]
        YAML
      end

      before do
        allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
        allow(panes).to receive(:group_on).with("%5").and_return("checks")
        allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h("workspace" => "app", "definition" => grouped.to_h))
      end

      it "reports the sibling --step names" do
        allow(engine).to receive(:report).with("wr_1", actor: "agent", status: "pass", summary: nil, code: nil, step: "lint")
          .and_return("run_id" => "wr_1", "step" => "lint", "attempt" => 1, "reported" => {"status" => "pass", "summary" => nil, "at" => "t"})

        expect(command.step_done(pane: "%5", step: "lint")).to include("step" => "lint")
      end

      it "refuses a report with no --step, and one outside the group, with the same message" do
        expect { command.step_done(pane: "%5") }
          .to raise_error(Workspace::UsageError, /bound to the fan_out group checks of run wr_1, not to one step\. Report a sibling of the group with --step SIBLING \(one of lint, test\)/)
        expect { command.step_done(pane: "%5", step: "other") }
          .to raise_error(Workspace::UsageError, /bound to the fan_out group checks of run wr_1, not to one step\./)
      end
    end

    it "keeps the pane's own bound step for a pane bound to one step, whatever --step says" do
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
      allow(panes).to receive(:step_on).with("%5").and_return("lint")
      allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h("workspace" => "app"))
      allow(engine).to receive(:report).with("wr_1", actor: "agent", status: "pass", summary: nil, code: nil, step: "lint")
        .and_return("run_id" => "wr_1", "step" => "lint", "attempt" => 1, "reported" => {"status" => "pass", "summary" => nil, "at" => "t"})

      expect(command.step_done(pane: "%5", step: "test")).to include("step" => "lint")
    end

    it "records the report for the run this pane is bound to and tells the agent to end its turn" do
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
      allow(engine).to receive(:report).with("wr_1", actor: "agent", status: "fail", summary: "Two specs red.", code: nil)
        .and_return("run_id" => "wr_1", "step" => "verify", "attempt" => 2,
          "reported" => {"status" => "fail", "summary" => "Two specs red.", "at" => "2026-10-04T12:00:00Z"})
      allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h("workspace" => "app"))

      row = command.step_done(pane: "%5", status: "fail", summary: "Two specs red.")

      expect(row).to eq("workspace" => "app", "outcome" => "recorded", "reason" => nil, "message" => nil, "run_id" => "wr_1", "step" => "verify",
        "attempt" => 2, "reported" => {"status" => "fail", "summary" => "Two specs red."})
      expect(output.string).to eq("Recorded fail for step verify (attempt 2) of run wr_1. End your turn now; the step is decided when the turn ends.\n")
    end

    it "stores an agent's code and shows it in the row" do
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
      allow(engine).to receive(:report).with("wr_1", actor: "agent", status: "fail", summary: nil, code: "not_reproduced")
        .and_return("run_id" => "wr_1", "step" => "reproduce", "attempt" => 1,
          "reported" => {"status" => "fail", "summary" => nil, "code" => "not_reproduced", "at" => "t"})
      allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h("workspace" => "app"))

      row = command.step_done(pane: "%5", status: "fail", code: "not_reproduced")

      expect(row["reported"]).to eq("status" => "fail", "summary" => nil, "code" => "not_reproduced")
    end

    ["Bad-Code", "-x", "UPPER", "1abc", "has space", "a" * 41, ""].each do |code|
      it "refuses the code #{code.inspect}, and records nothing" do
        expect { command.step_done(pane: "%5", status: "fail", code: code) }.to raise_error(Workspace::UsageError, /--code must be a lowercase word that starts with a letter/)
        expect(engine).not_to have_received(:report) if engine.respond_to?(:report)
      end
    end

    %w[check_failed head_moved reported config_changed].each do |code|
      it "refuses #{code}, a word the engine sets itself" do
        expect { command.step_done(pane: "%5", status: "fail", code: code) }.to raise_error(Workspace::UsageError, /is a word the engine sets itself/)
      end
    end

    it "accepts a code of 40 characters" do
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
      allow(engine).to receive(:report).and_return("run_id" => "wr_1", "step" => "s", "attempt" => 1, "reported" => {"status" => "fail", "summary" => nil})
      allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h("workspace" => "app"))

      expect { command.step_done(pane: "%5", status: "fail", code: "a" * 40) }.not_to raise_error
    end

    it "refuses a status outside the vocabulary" do
      expect { command.step_done(pane: "%5", status: "bogus") }.to raise_error(Workspace::UsageError, '--status must be one of pass, fail, done, running, needs_input, stuck, got "bogus".')
    end

    %w[done running needs_input stuck].each do |state|
      it "refuses --code with #{state}" do
        expect { command.step_done(pane: "%5", status: state, code: "not_reproduced") }
          .to raise_error(Workspace::UsageError, "--code applies to pass/fail reports, not to --status #{state}.")
      end
    end

    %w[pass fail].each do |state|
      it "still accepts a valid --code with #{state}" do
        allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
        allow(engine).to receive(:report).and_return("run_id" => "wr_1", "step" => "s", "attempt" => 1, "reported" => {"status" => state, "summary" => nil, "code" => "why_not"})
        allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h("workspace" => "app"))

        expect(command.step_done(pane: "%5", status: state, code: "why_not")["reported"]).to include("code" => "why_not")
      end
    end

    %w[done running needs_input stuck].each do |state|
      it "records #{state} as a stated status with the summary as its detail" do
        allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
        allow(engine).to receive(:report).with("wr_1", actor: "agent", status: state, summary: "why", code: nil)
          .and_return("run_id" => "wr_1", "step" => "plan", "attempt" => 1,
            "reported" => {"state" => state, "detail" => "why", "at" => "t", "source" => "report"})
        allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h("workspace" => "app"))

        row = command.step_done(pane: "%5", status: state, summary: "why")

        expect(row["reported"]).to eq("status" => state, "summary" => "why")
        expect(output.string).to start_with("Recorded #{state} for step plan")
      end
    end

    it "refuses outside a run's pane, and outside tmux" do
      allow(panes).to receive(:run_on).with("%5").and_return(nil)

      expect { command.step_done(pane: "%5") }.to raise_error(Workspace::Error, "This pane is not bound to a workflow run.") { |error|
        expect(error.code).to eq("not_bound")
      }
      expect { command.step_done(pane: nil) }.to raise_error(Workspace::Error, "This pane is not bound to a workflow run (not inside tmux).")
      expect { command.step_status(pane: "") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("not_bound") }
    end

    it "refuses step done and step status in a run\x27s review pane with review_pane_bound" do
      allow(panes).to receive(:bound_on).with("%9").and_return({run_id: "wr_1", role: "reviewer"})

      [-> { command.step_done(pane: "%9") }, -> { command.step_status(pane: "%9") }].each do |call|
        expect { call.call }.to raise_error(Workspace::Error) { |error|
          expect(error.code).to eq("review_pane_bound")
          expect(error.details).to eq({"pane" => "%9", "run_id" => "wr_1"})
        }
      end
    end

    it "reports on the run --run names, without reading a pane" do
      allow(engine).to receive(:report).with("wr_2", actor: "agent", status: "pass", summary: "Plan written.", code: nil)
        .and_return("run_id" => "wr_2", "step" => "plan", "attempt" => 1, "reported" => {"status" => "pass", "summary" => "Plan written.", "at" => "t"})
      allow(store).to receive(:run).with("wr_2").and_return(Workspace::WorkflowRun.from_h("workspace" => "app"))

      expect(command.step_done(pane: nil, run_id: "wr_2", summary: "Plan written.")).to include("run_id" => "wr_2", "step" => "plan")
    end

    it "falls back to the checkout's one going run when no pane binding names the run" do
      allow(panes).to receive(:run_on).and_return(nil)
      allow(store).to receive(:going).and_return([Workspace::WorkflowRun.from_h("id" => "wr_2", "worktree" => Dir.pwd, "state" => "running")])
      allow(engine).to receive(:report).with("wr_2", actor: "agent", status: "pass", summary: nil, code: nil)
        .and_return("run_id" => "wr_2", "step" => "plan", "attempt" => 1, "reported" => {"status" => "pass", "summary" => nil, "at" => "t"})
      allow(store).to receive(:run).with("wr_2").and_return(Workspace::WorkflowRun.from_h("workspace" => "app"))

      expect(command.step_done(pane: nil, cwd: Dir.pwd)).to include("run_id" => "wr_2", "step" => "plan")
    end

    it "keeps the not_bound refusal when the checkout has no going run, and ignores another checkout's" do
      allow(panes).to receive(:run_on).and_return(nil)
      allow(store).to receive(:going).and_return([Workspace::WorkflowRun.from_h("id" => "wr_other", "worktree" => "/some/other/checkout")])

      expect { command.step_done(pane: nil, cwd: Dir.pwd) }
        .to raise_error(Workspace::Error, "This pane is not bound to a workflow run (not inside tmux).") { |error|
          expect(error.code).to eq("not_bound")
          expect(error.details).to eq("pane" => nil)
        }
    end

    it "refuses to pick between a checkout's several going runs with ambiguous_run" do
      allow(panes).to receive(:run_on).and_return(nil)
      allow(store).to receive(:going).and_return([
        Workspace::WorkflowRun.from_h("id" => "wr_1", "worktree" => Dir.pwd),
        Workspace::WorkflowRun.from_h("id" => "wr_2", "worktree" => Dir.pwd)
      ])

      expect { command.step_done(pane: nil, cwd: Dir.pwd) }.to raise_error(Workspace::Error, /Several workflow runs are going in this checkout \(#{Regexp.escape(Dir.pwd)}\): wr_2, wr_1/) { |error|
        expect(error.code).to eq("ambiguous_run")
        expect(error.details["workspace"]).to eq(Dir.pwd)
        expect(error.details["runs"].map { |each| each["id"] }).to eq(%w[wr_2 wr_1])
      }
    end

    it "still refuses a review pane that names the run with --run" do
      allow(panes).to receive(:bound_on).with("%9").and_return({run_id: "wr_1", role: "reviewer"})

      expect { command.step_done(pane: "%9", run_id: "wr_1") }.to raise_error(Workspace::Error) { |error|
        expect(error.code).to eq("review_pane_bound")
      }
    end
  end

  describe "#step_status" do
    around do |example|
      Dir.mktmpdir("wf-step") do |dir|
        @dir = dir
        example.run
      end
    end

    let(:run) do
      {"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "current" => "plan", "artifacts_dir" => @dir,
       "definition" => definition.to_h,
       "steps" => {"plan" => {"state" => "running", "attempts" => [{"n" => 1, "started_at" => "2026-10-04T12:00:00Z",
                                                                    "prompt_file" => "#{@dir}/steps/plan.1.prompt.md",
                                                                    "reported" => {"status" => "pass", "summary" => "Plan written.", "at" => "2026-10-04T12:10:00Z"}}]}}}
    end

    before do
      allow(panes).to receive(:run_on).with("%5").and_return("wr_1")
      allow(store).to receive(:run).with("wr_1") { Workspace::WorkflowRun.from_h(run) }
    end

    it "prints the step this pane is on, and whether the files it must leave exist" do
      command.step_status(pane: "%5")

      expect(output.string).to eq(<<~TEXT)
        Step plan (attempt 1, running) of workflow run wr_1 (flow) in app.
        Instructions: #{@dir}/steps/plan.1.prompt.md
        Must be written by the time your turn ends: #{@dir}/plan.md (missing)
        Reported: pass (Plan written.)
      TEXT
    end

    it "prints the run --run names, without reading a pane" do
      command.step_status(pane: nil, run_id: "wr_1", json: true)

      expect(json["step"]).to include("run_id" => "wr_1", "step" => "plan")
    end

    it "adds the attempt's proofs to the document once one has run" do
      proofs = [{"proof" => "command", "log" => "/l", "exit_code" => 3}]
      run["steps"]["plan"]["attempts"].last["proofs"] = proofs

      command.step_status(pane: "%5", json: true)

      expect(json["step"]["proofs"]).to eq(proofs)
    end

    it "prints it as one document, the report as `step done` gives it" do
      File.write(File.join(@dir, "plan.md"), "plan\n")
      File.utime(Time.utc(2026, 10, 4, 12, 5), Time.utc(2026, 10, 4, 12, 5), File.join(@dir, "plan.md"))

      command.step_status(pane: "%5", json: true)

      expect(json).to eq("schema_version" => 1, "ok" => true, "step" => {
        "run_id" => "wr_1", "workflow" => "flow", "workspace" => "app", "step" => "plan", "attempt" => 1, "state" => "running",
        "instructions" => "#{@dir}/steps/plan.1.prompt.md", "artifacts_dir" => @dir,
        "produces" => [{"path" => "#{@dir}/plan.md", "exists" => true, "problem" => nil, "current" => true}], "check" => false,
        "reported" => {"status" => "pass", "summary" => "Plan written."}
      })
    end

    it "says a symlink and a directory are not regular files" do
      strict = run.merge("definition" => definition.to_h.merge("produces_check" => "strict"))
      allow(store).to receive(:run).with("wr_1") { Workspace::WorkflowRun.from_h(strict) }
      File.write(File.join(@dir, "real.md"), "x")
      File.symlink(File.join(@dir, "real.md"), File.join(@dir, "plan.md"))

      command.step_status(pane: "%5")
      expect(output.string).to include("#{@dir}/plan.md (a link; write a regular file)\n")

      File.delete(File.join(@dir, "plan.md"))
      Dir.mkdir(File.join(@dir, "plan.md"))
      output.truncate(0)
      output.rewind
      command.step_status(pane: "%5", json: true)
      expect(json["step"]["produces"]).to eq([{"path" => "#{@dir}/plan.md", "exists" => true, "problem" => "not_regular_file", "current" => false}])
      output.truncate(0)
      output.rewind
      command.step_status(pane: "%5")
      expect(output.string).to include("#{@dir}/plan.md (not a regular file)\n")
    end

    it "says a file an earlier attempt left has to be written again" do
      File.write(File.join(@dir, "plan.md"), "plan\n")
      File.utime(Time.utc(2026, 10, 4, 11, 0), Time.utc(2026, 10, 4, 11, 0), File.join(@dir, "plan.md"))

      command.step_status(pane: "%5")

      expect(output.string).to include("Must be written by the time your turn ends: #{@dir}/plan.md (left by an earlier attempt; write it again)\n")
      output.truncate(0)
      output.rewind
      command.step_status(pane: "%5", json: true)
      expect(json["step"]["produces"]).to eq([{"path" => "#{@dir}/plan.md", "exists" => true, "problem" => nil, "current" => false}])
    end

    it "names the rule an empty file or a link breaks in a strict run" do
      run["definition"] = definition.to_h.merge("produces_check" => "strict")
      File.write(File.join(@dir, "plan.md"), "")

      command.step_status(pane: "%5")
      expect(output.string).to include("plan.md (empty; write its content)\n")
      output.truncate(0)
      output.rewind
      File.delete(File.join(@dir, "plan.md"))
      File.symlink("/nowhere", File.join(@dir, "plan.md"))
      command.step_status(pane: "%5", json: true)

      expect(json["step"]["produces"]).to eq([{"path" => "#{@dir}/plan.md", "exists" => true, "problem" => "symlink", "current" => false}])
    end

    it "says a check will run for a step that has one" do
      run["current"] = "verify"
      run["steps"]["verify"] = {"state" => "running", "attempts" => [{"n" => 1}]}

      command.step_status(pane: "%5")

      expect(output.string).to eq("Step verify (attempt 1, running) of workflow run wr_1 (flow) in app.\nWhen your turn ends, the runner runs the step's check.\n")
    end
  end

  describe "#show with source" do
    let(:error_output) { StringIO.new }
    let(:global_dir) { File.join(dir, "global") }
    let(:builtin_dir) { File.join(dir, "builtin") }
    let(:dir) { Dir.mktmpdir }
    let(:real_catalog) do
      Workspace::WorkflowCatalog.new(config: instance_double(Workspace::Config, workflows_dir: global_dir, builtin_workflows_dir: builtin_dir, workspace_projects_dir: File.join(File.dirname(global_dir), "no-projects"), project_workflows_dir: nil))
    end
    let(:valid) { "title: Flow\nsteps:\n  plan:\n    prompt: Plan.\n" }
    subject(:command) do
      described_class.new(lint: nil, catalog: real_catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output, error_output: error_output)
    end

    before { FileUtils.mkdir_p([global_dir, builtin_dir]) }

    after { FileUtils.remove_entry(dir) }

    it "answers a global file's bytes with their sha256, and the definition's fields" do
      File.write(File.join(global_dir, "flow.yml"), valid)

      command.show(id: "flow", json: true, source: true)

      expect(json["workflow"]).to include("id" => "flow", "source" => "global", "path" => File.join(global_dir, "flow.yml"), "text" => valid,
        "sha256" => Digest::SHA256.hexdigest(valid), "problems" => [], "title" => "Flow")
      expect(json["workflow"]["steps"].map { |step| step["id"] }).to eq(["plan"])
    end

    it "works the same for a preset" do
      File.write(File.join(builtin_dir, "rpiv.yml"), valid)

      command.show(id: "rpiv", json: true, source: true)

      expect(json["workflow"]).to include("id" => "rpiv", "source" => "builtin", "text" => valid, "sha256" => Digest::SHA256.hexdigest(valid), "problems" => [])
    end

    it "answers an invalid global file: its text, the raw-byte sha and every problem, with no definition fields" do
      bad = "title: Flow\nbogus: 1\nmax_attempts: 0\nsteps:\n  plan:\n    nope: 1\n"
      File.write(File.join(global_dir, "bad.yml"), bad)

      command.show(id: "bad", json: true, source: true)

      expect(json["ok"]).to eq(true)
      expect(json["workflow"]).to include("text" => bad, "sha256" => Digest::SHA256.hexdigest(bad))
      expect(json["workflow"]["problems"].size).to be >= 3
      expect(json["workflow"]).not_to have_key("steps")
      expect { command.show(id: "bad") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
    end

    it "gives text null for bytes that are not UTF-8, with the sha of the raw bytes" do
      bytes = (+"title: \xFF\xFE").b
      File.binwrite(File.join(global_dir, "bin.yml"), bytes)

      command.show(id: "bin", json: true, source: true)

      expect(json["workflow"]).to include("text" => nil, "sha256" => Digest::SHA256.hexdigest(bytes))
      expect(json["workflow"]["problems"]).not_to be_empty
    end

    it "prints the text alone for a person, and the problems to stderr" do
      File.write(File.join(global_dir, "bad.yml"), "steps: 1\n")

      command.show(id: "bad", source: true)

      expect(output.string).to eq("steps: 1\n")
      expect(error_output.string).to start_with("bad: ")
    end

    it "raises unknown_workflow for an id with no file" do
      expect { command.show(id: "nope", source: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workflow") }
    end
  end

  describe "#edit" do
    let(:dir) { Dir.mktmpdir }
    let(:global_dir) { File.join(dir, "global") }
    let(:builtin_dir) { File.join(dir, "builtin") }
    let(:project_dir) { File.join(dir, "project") }
    let(:config) do
      instance_double(Workspace::Config, workflows_dir: global_dir, builtin_workflows_dir: builtin_dir, workspace_projects_dir: File.join(dir, "no-projects")).tap do |c|
        allow(c).to receive(:project_workflows_dir).with("app").and_return(project_dir)
      end
    end
    let(:real_catalog) { Workspace::WorkflowCatalog.new(config: config) }
    let(:valid) { "title: Flow\nsteps:\n  plan:\n    prompt: Plan.\n" }
    subject(:command) do
      described_class.new(lint: nil, catalog: real_catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output)
    end

    before { FileUtils.mkdir_p([global_dir, builtin_dir, project_dir]) }

    after { FileUtils.remove_entry(dir) }

    it "answers the project file's path when the project has one" do
      File.write(File.join(project_dir, "flow.yml"), valid)
      File.write(File.join(global_dir, "flow.yml"), valid)

      row = command.edit(id: "flow", project: "app")

      expect(row).to include(workflow: "flow", path: File.join(project_dir, "flow.yml"))
      expect(row[:source]).to include("source" => "project", "path" => File.join(project_dir, "flow.yml"))
    end

    it "falls through to the user's file, then the preset's" do
      File.write(File.join(global_dir, "mine.yml"), valid)
      File.write(File.join(builtin_dir, "stock.yml"), valid)

      expect(command.edit(id: "mine", project: "app")[:path]).to eq(File.join(global_dir, "mine.yml"))
      expect(command.edit(id: "stock", project: "app")).to include(path: File.join(builtin_dir, "stock.yml"))
    end

    it "raises unknown_workflow with the known ids for an unknown id" do
      File.write(File.join(global_dir, "mine.yml"), valid)

      expect { command.edit(id: "nope", project: "app") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_workflow")
        expect(e.details["known"]).to include("mine")
      }
    end

    it "answers the path of a file with broken YAML" do
      File.write(File.join(global_dir, "bad.yml"), "steps: [unclosed\n  - : :\n")

      expect(command.edit(id: "bad")[:path]).to eq(File.join(global_dir, "bad.yml"))
    end

    it "calls the opener with the path, and writes nothing" do
      File.write(File.join(global_dir, "flow.yml"), valid)
      opened = []

      command.edit(id: "flow", opener: ->(path) { opened << path })

      expect(opened).to eq([File.join(global_dir, "flow.yml")])
      expect(output.string).to eq("")
      expect(File.read(File.join(global_dir, "flow.yml"))).to eq(valid)
    end
  end

  describe "#files" do
    around do |example|
      Dir.mktmpdir("wf-files") do |dir|
        @root = File.realpath(dir)
        @runs = File.join(@root, "runs")
        example.run
      end
    end

    let(:real_store) do
      Workspace::WorkflowRunStore.new(dir: @runs, archive_dir: File.join(@root, "archive"), id_generator: -> { "wr_2610250930abcd" })
    end
    let(:files_command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: real_store, panes: panes, files: nil, run_files: Workspace::WorkflowRunFiles.new, process_tree: process_tree, lock_holder: lock_holder, output: output)
    end
    let(:artifacts) { File.join(@root, "app", ".workflow", "wr_2610250930abcd") }

    # The run the docs' example (docs/README.workflow.md, "workflow files --json") shows.
    def fixture_run
      FileUtils.mkdir_p(File.join(artifacts, "steps"))
      File.write(File.join(artifacts, "steps", "research.1.prompt.md"), "prompt text\n")
      File.write(File.join(artifacts, "steps", "research.1.check.log"), "ok\n")
      File.write(File.join(artifacts, "research.md"), "# Research\n")
      File.write(File.join(@root, "big.bin"), "x" * 5000)
      File.symlink(File.join(@root, "big.bin"), File.join(artifacts, "notes.md"))
      real_store.create("workflow" => "rpiv", "workspace" => "app", "worktree" => File.join(@root, "app"), "state" => "running", "current" => "research",
        "artifacts_dir" => artifacts,
        "steps" => {"research" => {"state" => "running", "attempts" => [{"n" => 1, "prompt_file" => File.join(artifacts, "steps", "research.1.prompt.md"), "check" => {"log" => File.join(artifacts, "steps", "research.1.check.log")}}]}},
        "definition" => {"produces_check" => "strict", "steps" => [{"id" => "research", "produces" => ["research.md", "plan.md", "notes.md", "../../../outside.md"]}]})
    end

    it "prints the documented JSON for the fixture run" do
      fixture_run

      files_command.files(run: "wr_2610250930abcd", json: true)

      shown = JSON.parse(output.string.gsub(File.join(@root, "app"), "/work/app"))
      expect(shown["files"].map { |row| row["kind"] }).to eq(%w[prompt check_log produces produces produces])
      docs = File.read(File.join(PROJECT_ROOT, "docs", "README.workflow.md"))
      example = docs[/<!-- workflow-files-example -->\n```json\n(.*?)\n```/m, 1]
      expect(JSON.parse(example)).to eq(shown)
    end

    it "prints one line per file" do
      fixture_run

      files_command.files(run: "wr_2610250930abcd")

      expect(output.string.gsub(@root, "").lines.map(&:chomp)).to eq([
        "prompt     research  attempt 1  12 bytes  /app/.workflow/wr_2610250930abcd/steps/research.1.prompt.md",
        "check_log  research  attempt 1  3 bytes  /app/.workflow/wr_2610250930abcd/steps/research.1.check.log",
        "produces   research  -  11 bytes  /app/.workflow/wr_2610250930abcd/research.md",
        "produces   research  -  missing  /app/.workflow/wr_2610250930abcd/plan.md",
        "produces   research  -  link  /app/.workflow/wr_2610250930abcd/notes.md"
      ])
    end

    it "says so when a run records no files" do
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "research", "worktree" => File.join(@root, "app"), "definition" => {"steps" => [{"id" => "research", "produces" => []}]}, "steps" => {"research" => {"attempts" => []}})

      files_command.files(run: "wr_2610250930abcd")

      expect(output.string).to eq("No files recorded for wr_2610250930abcd.\n")
    end

    it "uses the default artifacts directory for a run without one" do
      FileUtils.mkdir_p(artifacts)
      File.write(File.join(artifacts, "research.md"), "# Research\n")
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "research", "worktree" => File.join(@root, "app"), "steps" => {"research" => {"attempts" => []}}, "definition" => {"steps" => [{"id" => "research", "produces" => ["research.md"]}]})

      files_command.files(run: "wr_2610250930abcd", json: true)

      expect(json).to include("artifacts_dir" => artifacts, "files" => [include("exists" => true, "bytes" => 11)])
    end

    it "answers a null artifacts_dir and no files for a run with neither artifacts_dir nor worktree" do
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "research", "steps" => {"research" => {"attempts" => []}}, "definition" => {"steps" => [{"id" => "research", "produces" => ["research.md"]}]})

      files_command.files(run: "wr_2610250930abcd", json: true)

      expect(json).to include("artifacts_dir" => nil, "files" => [])
    end

    it "refuses an unknown run with unknown_run" do
      expect { files_command.files(run: "wr_nope") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }
    end
  end

  describe "#attempts" do
    around do |example|
      Dir.mktmpdir("wf-attempts") do |dir|
        @runs = File.join(dir, "runs")
        @archive = File.join(dir, "archive")
        example.run
      end
    end

    let(:real_store) { Workspace::WorkflowRunStore.new(dir: @runs, archive_dir: @archive, id_generator: -> { "wr_2611010900abcd" }) }
    let(:attempts_command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: real_store, panes: panes, files: nil, run_files: nil, attempts: Workspace::WorkflowAttempts.new, process_tree: process_tree, lock_holder: lock_holder, output: output)
    end
    let(:attempt_one) do
      {"n" => 1, "started_at" => "2026-11-01T09:00:00Z", "ended_at" => "2026-11-01T09:02:05Z", "outcome" => "failed", "code" => "require_commits",
       "head" => {"before" => "4f2a91c" + "0" * 33, "after" => "4f2a91c" + "0" * 33}, "usage" => {"input_tokens" => 412000, "output_tokens" => 18300},
       "check" => {"command" => "bin/test", "log" => "/x.log", "exit_code" => 1}, "reasons" => [{"code" => "turn_ended_incomplete", "since" => "a", "until" => "b"}]}
    end

    def create_run(extra = {})
      real_store.create({"workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "implement",
                         "definition" => {"steps" => [{"id" => "plan"}, {"id" => "implement"}]},
                         "steps" => {"plan" => {"attempts" => []}, "implement" => {"state" => "running", "attempts" => [attempt_one, {"n" => 2, "started_at" => "2026-11-01T09:05:00Z"}]}}}.merge(extra))
    end

    it "marks an attempt the sweep typed again, in the table and as redelivered in json" do
      create_run
      edit_run(real_store, "wr_2611010900abcd") { |stored| stored["steps"]["implement"]["attempts"][0].merge!("outcome" => "not_delivered", "redelivered" => true) }

      attempts_command.attempts(run: "wr_2611010900abcd")

      expect(output.string.lines[1]).to include("not_delivered (retried)")
    end

    it "says under a refused attempt what the pane looked like, and prints nothing for the others" do
      create_run
      edit_run(real_store, "wr_2611010900abcd") do |stored|
        stored["steps"]["implement"]["attempts"][1]["refusal"] = {"error" => "pane_busy", "reason" => "working",
          "seen" => {"state" => "working", "state_since" => "2026-11-01T09:05:00Z", "changed_by" => "screen"}}
      end

      attempts_command.attempts(run: "wr_2611010900abcd")

      lines = output.string.lines.map(&:rstrip)
      expect(lines.size).to eq(4)
      expect(lines[3]).to eq("  refused: the next line was not typed because the pane looked busy: working since 09:05:00, judged from the pane's screen")
    end

    it "prints a refused attempt's refusal in --json, and null for the other" do
      create_run
      refusal = {"error" => "pane_busy", "message" => "busy", "reason" => "working", "seen" => {"state" => "working", "changed_by" => "screen"}}
      edit_run(real_store, "wr_2611010900abcd") { |stored| stored["steps"]["implement"]["attempts"][1]["refusal"] = refusal }

      attempts_command.attempts(run: "wr_2611010900abcd", json: true)

      expect(JSON.parse(output.string)["attempts"].map { |row| row["refusal"] }).to eq([nil, refusal])
    end

    it "says the reported status under its attempt in the table, and in --json" do
      create_run
      report = {"state" => "stuck", "detail" => "no access", "at" => "2026-11-01T09:06:00Z", "source" => "report"}
      edit_run(real_store, "wr_2611010900abcd") { |stored| stored["steps"]["implement"]["attempts"][1]["status_report"] = report }

      attempts_command.attempts(run: "wr_2611010900abcd")

      expect(output.string.lines.map(&:rstrip).last).to eq("  reported: stuck: no access")
      expect(output.string.lines.count { |line| line.include?("reported:") }).to eq(1)

      output.truncate(0)
      output.rewind
      attempts_command.attempts(run: "wr_2611010900abcd", json: true)

      expect(JSON.parse(output.string)["attempts"].map { |row| row["status_report"] }).to eq([nil, report.slice("state", "detail", "at")])
    end

    it "prints one table row per attempt" do
      create_run

      attempts_command.attempts(run: "wr_2611010900abcd")

      expect(output.string.lines.map(&:rstrip)).to eq([
        "STEP       ATTEMPT  OUTCOME  CODE             HEAD             DURATION  TOKENS",
        "implement  1        failed   require_commits  4f2a91c>4f2a91c  125s      412000/18300",
        "implement  2        -        -                ->-              -         -"
      ])
    end

    it "adds a REVIEW column only when an attempt was reviewed" do
      create_run
      edit_run(real_store, "wr_2611010900abcd") do |stored|
        stored["steps"]["implement"]["attempts"][0].merge!("reviews" => [{"reviewer" => "skeptic", "verdict" => "reject"}, {"reviewer" => "owl", "verdict" => "approve"}])
      end

      attempts_command.attempts(run: "wr_2611010900abcd")

      expect(output.string.lines.map(&:rstrip).first).to end_with("TOKENS        REVIEW")
      expect(output.string.lines[1].rstrip).to end_with("1/2 approve, skeptic comment")
      expect(output.string.lines[2].rstrip).to end_with("-")
    end

    it "prints the documented fields as JSON, with an old attempt's missing keys null" do
      create_run

      attempts_command.attempts(run: "wr_2611010900abcd", json: true)

      doc = JSON.parse(output.string)
      expect(doc).to include("schema_version" => 1, "ok" => true, "run" => "wr_2611010900abcd", "unowned_reasons" => [])
      expect(doc["attempts"][0]).to include("step" => "implement", "attempt" => 1, "outcome" => "failed", "code" => "require_commits",
        "check" => {"command" => "bin/test", "log" => "/x.log", "exit_code" => 1}, "usage" => {"input_tokens" => 412000, "output_tokens" => 18300},
        "reasons" => [{"code" => "turn_ended_incomplete", "since" => "a", "until" => "b"}])
      expect(doc["attempts"][1]).to include("attempt" => 2, "outcome" => nil, "code" => nil, "agent" => nil, "session" => nil, "head" => nil, "packs" => nil, "outputs" => nil, "usage" => nil, "evidence" => nil, "reasons" => nil, "rounds" => nil)
    end

    it "carries a reviewed attempt's review rounds as stored" do
      rounds = [{"round" => 1, "pane" => "%9", "started_at" => "s", "ended_at" => "e", "session" => nil, "agent" => nil, "usage" => {"input_tokens" => 40}, "ended" => "incomplete", "reviews" => []}]
      create_run
      edit_run(real_store, "wr_2611010900abcd") { |stored| stored["steps"]["implement"]["attempts"][0].merge!("outcome" => "checks_passed", "rounds" => rounds) }

      attempts_command.attempts(run: "wr_2611010900abcd", json: true)

      expect(JSON.parse(output.string)["attempts"][0]["rounds"]).to eq(rounds)
    end

    it "reads a run that finished and was archived" do
      create_run
      edit_run(real_store, "wr_2611010900abcd") { |run| run.merge!("state" => "completed", "ended_at" => "2026-11-01T10:00:00Z") }

      attempts_command.attempts(run: "wr_2611010900abcd", json: true)

      expect(JSON.parse(output.string)["attempts"].size).to eq(2)
      expect(File.exist?(File.join(@archive, "wr_2611010900abcd.json"))).to be(true)
    end

    it "limits to one step and keeps that step's unowned reasons" do
      create_run("reasons" => [{"step" => "plan", "code" => "waiting_lock", "since" => "s", "until" => "u"}, {"step" => "implement", "code" => "waiting_lock", "since" => "t", "until" => nil}])

      attempts_command.attempts(run: "wr_2611010900abcd", step: "implement", json: true)

      doc = JSON.parse(output.string)
      expect(doc["unowned_reasons"]).to eq([{"step" => "implement", "code" => "waiting_lock", "since" => "t", "until" => nil}])
      attempts_command.attempts(run: "wr_2611010900abcd", step: "plan")
      expect(output.string).to include("No attempts recorded for wr_2611010900abcd step plan.", "Reason outside any attempt: plan  waiting_lock  s  u")
    end

    it "escapes stored text in the table" do
      create_run
      edit_run(real_store, "wr_2611010900abcd") { |run| run["steps"]["implement"]["attempts"][0]["code"] = "x\e[2Jy" }

      attempts_command.attempts(run: "wr_2611010900abcd")

      expect(output.string).not_to include("\e")
      expect(output.string).to include("x\\e[2Jy")
    end

    it "refuses an unknown step with unknown_step and an unknown run with unknown_run" do
      create_run

      expect { attempts_command.attempts(run: "wr_2611010900abcd", step: "nope") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("unknown_step")
        expect(e.details).to include("steps" => %w[plan implement])
      }
      expect { attempts_command.attempts(run: "wr_nope") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }
    end

    def json_attempts(run_id = "wr_2611010900abcd")
      attempts_command.attempts(run: run_id, json: true)
      JSON.parse(output.string)["attempts"]
    end

    it "orders interleaved attempts by start time, and a same-second tie by step then attempt number" do
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan",
        "definition" => {"steps" => [{"id" => "plan"}, {"id" => "implement"}]},
        "steps" => {"plan" => {"attempts" => [{"n" => 1, "started_at" => "2026-11-01T09:00:00Z"}, {"n" => 3, "started_at" => "2026-11-01T09:20:00Z"},
          {"n" => 4, "started_at" => "2026-11-01T09:30:00Z"}]},
                    "implement" => {"attempts" => [{"n" => 2, "started_at" => "2026-11-01T09:10:00Z"}, {"n" => 1, "started_at" => "2026-11-01T09:30:00Z"}]}})

      expect(json_attempts.map { |row| [row["step"], row["attempt"]] }).to eq([["plan", 1], ["implement", 2], ["plan", 3], ["plan", 4], ["implement", 1]])
    end

    it "orders a same-second tie by step index, then attempt number" do
      stamp = "2026-11-01T09:00:00Z"
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan",
        "definition" => {"steps" => [{"id" => "plan"}, {"id" => "implement"}]},
        "steps" => {"plan" => {"attempts" => [{"n" => 2, "started_at" => stamp}, {"n" => 1, "started_at" => stamp}]}, "implement" => {"attempts" => [{"n" => 1, "started_at" => stamp}]}})

      expect(json_attempts.map { |row| [row["step"], row["attempt"]] }).to eq([["plan", 1], ["plan", 2], ["implement", 1]])
    end

    it "shows the end fields of a cancelled run's open attempt, and a resumed attempt's two reasons" do
      create_run
      edit_run(real_store, "wr_2611010900abcd") do |run|
        run["steps"]["implement"]["attempts"][1].merge!("head" => {"before" => "a" * 40, "after" => "b" * 40}, "outputs" => [{"file" => "x.md", "sha256" => nil, "bytes" => nil}],
          "reasons" => [{"code" => "waiting_lock", "since" => "s1", "until" => "u1"}, {"code" => "turn_ended_incomplete", "since" => "s2", "until" => nil}])
        run.merge!("state" => "cancelled", "ended_at" => "2026-11-01T10:00:00Z")
      end

      row = json_attempts.last
      expect(row).to include("attempt" => 2, "outcome" => nil, "ended_at" => nil, "head" => {"before" => "a" * 40, "after" => "b" * 40},
        "outputs" => [{"file" => "x.md", "sha256" => nil, "bytes" => nil}])
      expect(row["reasons"].map { |reason| reason["code"] }).to eq(%w[waiting_lock turn_ended_incomplete])
    end

    it "carries check.log, reported and proofs" do
      create_run
      edit_run(real_store, "wr_2611010900abcd") do |run|
        run["steps"]["implement"]["attempts"][0].merge!("reported" => {"status" => "fail", "code" => "x"}, "proofs" => [{"proof" => "command", "exit_code" => 0}])
      end

      row = json_attempts.first
      expect(row).to include("reported" => {"status" => "fail", "code" => "x"}, "proofs" => [{"proof" => "command", "exit_code" => 0}])
      expect(row["check"]).to include("log" => "/x.log")
    end

    it "prints every key as null for a bare attempt, a non-hash check as null, and falls back to the stored steps without a definition" do
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "a", "definition" => {"steps" => [{"id" => "a"}]},
        "steps" => {"a" => {"attempts" => [{"n" => 1}, {"n" => 2, "check" => "x"}]}})
      rows = json_attempts
      expect(rows[0].except("step", "attempt").values).to all(be_nil)
      expect(rows[0].keys).to include("agent", "session", "head", "definition_sha256", "prompt_sha256", "packs", "outputs", "check", "usage", "evidence", "reasons", "reported", "proofs", "code", "outcome", "redelivered")
      expect(rows[1]["check"]).to be_nil

      stored = stored_run(real_store, "wr_2611010900abcd")
      stored.delete("definition")
      expect(Workspace::WorkflowAttempts.new.read(stored)["attempts"].map { |row| row["step"] }).to eq(%w[a a])
    end

    it "lists a step the definition no longer names, and accepts it for --attempt-of" do
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "a", "definition" => {"steps" => [{"id" => "a"}]},
        "steps" => {"a" => {"attempts" => []}, "old" => {"attempts" => [{"n" => 1, "started_at" => "2026-11-01T09:00:00Z"}]}})

      expect(json_attempts.map { |row| row["step"] }).to eq(["old"])
      output.truncate(0)
      output.rewind
      attempts_command.attempts(run: "wr_2611010900abcd", step: "old", json: true)
      expect(JSON.parse(output.string)["attempts"].size).to eq(1)
    end

    it "prints - for a missing attempt number and cuts a long code in the table only" do
      long = "c" * 100
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "a", "definition" => {"steps" => [{"id" => "a"}]},
        "steps" => {"a" => {"attempts" => [{"code" => long}]}})

      attempts_command.attempts(run: "wr_2611010900abcd")
      cells = output.string.lines.last.split
      expect(cells[1]).to eq("-")
      expect(cells[3]).to eq("#{"c" * 39}~")
      output.truncate(0)
      output.rewind
      expect(json_attempts.first["code"]).to eq(long)
    end

    it "prints a run with a bare steps record without failing" do
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "a", "definition" => {"steps" => [{"id" => "a"}]}, "steps" => {"a" => {"attempts" => [{"n" => 1}]}})

      attempts_command.attempts(run: "wr_2611010900abcd")

      expect(output.string.lines.last.split).to eq(%w[a 1 - - ->- - -])
    end
  end

  describe "#events" do
    around do |example|
      Dir.mktmpdir("wf-events") do |dir|
        @runs = File.join(dir, "runs")
        example.run
      end
    end

    let(:real_store) do
      Workspace::WorkflowRunStore.new(dir: @runs, archive_dir: File.join(File.dirname(@runs), "archive"),
        clock: -> { Time.utc(2026, 10, 25, 9, 30, 0) }, id_generator: -> { "wr_2610250930abcd" })
    end
    let(:events_command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: real_store, panes: panes, files: nil, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output)
    end

    # The run the docs' example (docs/README.workflow.md, "workflow events --json") shows.
    def fixture_run
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "research", "steps" => {"research" => {"state" => "running", "attempts" => []}}, "definition" => {"steps" => [{"id" => "research"}]})
      real_store.record_event("wr_2610250930abcd", "run_started", "workflow" => "rpiv")
      real_store.record_event("wr_2610250930abcd", "step_dispatched", "step" => "research", "attempt" => 1)
      File.open(real_store.events_path("wr_2610250930abcd"), "a") { |file| file.write("not an object\n") }
      real_store.record_event("wr_2610250930abcd", "step_done", "step" => "research", "attempt" => 1, "status" => "pass")
    end

    it "prints the documented JSON for the fixture run" do
      fixture_run

      events_command.events(run: "wr_2610250930abcd", since: 1, json: true)

      expect(json).to eq(
        "schema_version" => 1, "ok" => true, "run" => "wr_2610250930abcd",
        "events" => [
          {"n" => 2, "ts" => "2026-10-25T09:30:00.000Z", "type" => "step_dispatched", "step" => "research", "attempt" => 1},
          {"n" => 4, "ts" => "2026-10-25T09:30:00.000Z", "type" => "step_done", "step" => "research", "attempt" => 1, "status" => "pass"}
        ],
        "truncated" => false, "next_since" => 4,
        "warnings" => ["Line 3 of the history is not a JSON object; skipped."]
      )
      docs = File.read(File.join(PROJECT_ROOT, "docs", "README.workflow.md"))
      example = docs[/<!-- workflow-events-example -->\n```json\n(.*?)\n```/m, 1]
      expect(JSON.parse(example)).to eq(json)
    end

    it "prints a line with the change keys beside one without them, each key keeping its name and type" do
      fixture_run
      real_store.record_event("wr_2610250930abcd", "step_dispatching", "step" => "research", "attempt" => 2, "from_state" => "running", "to_state" => "waiting", "actor" => "person", "cause" => "reject", "retry_of" => 1)

      events_command.events(run: "wr_2610250930abcd", json: true)

      old, new = json["events"].values_at(0, -1)
      expect(old).to eq("n" => 1, "ts" => "2026-10-25T09:30:00.000Z", "type" => "run_started", "workflow" => "rpiv")
      expect(new).to include("n" => 5, "type" => "step_dispatching", "step" => "research", "attempt" => 2, "from_state" => "running", "to_state" => "waiting", "actor" => "person", "cause" => "reject", "retry_of" => 1)
    end

    describe "a run whose lines were refused as busy" do
      before do
        fixture_run
        real_store.record_event("wr_2610250930abcd", "step_dispatched", "step" => "research", "attempt" => 2, "delivered" => false, "reason" => "working",
          "seen_state" => "working", "seen_changed_by" => "screen")
        real_store.record_event("wr_2610250930abcd", "review_delivery_failed", "step" => "research", "attempt" => 2, "round" => 1, "code" => "pane_busy", "reason" => "working",
          "seen_state" => "working", "seen_read_after" => true)
      end

      it "prints the seen keys as key=value" do
        events_command.events(run: "wr_2610250930abcd")

        expect(output.string.lines.map(&:chomp)).to include(
          "   5  2026-10-25T09:30:00.000Z  step_dispatched  step=research  attempt=2  delivered=false  reason=working  seen_state=working  seen_changed_by=screen",
          "   6  2026-10-25T09:30:00.000Z  review_delivery_failed  step=research  attempt=2  round=1  code=pane_busy  reason=working  seen_state=working  seen_read_after=true"
        )
      end

      it "carries the seen keys in --json" do
        events_command.events(run: "wr_2610250930abcd", json: true)

        expect(json["events"].last(2)).to include(
          include("type" => "step_dispatched", "reason" => "working", "seen_state" => "working", "seen_changed_by" => "screen"),
          include("type" => "review_delivery_failed", "reason" => "working", "seen_state" => "working", "seen_read_after" => true)
        )
      end
    end

    it "prints one line per event, then the warnings" do
      fixture_run

      events_command.events(run: "wr_2610250930abcd")

      expect(output.string.lines.map(&:chomp)).to eq([
        "   1  2026-10-25T09:30:00.000Z  run_started  workflow=rpiv",
        "   2  2026-10-25T09:30:00.000Z  step_dispatched  step=research  attempt=1",
        "   4  2026-10-25T09:30:00.000Z  step_done  step=research  attempt=1  status=pass",
        "Warning: Line 3 of the history is not a JSON object; skipped."
      ])
    end

    it "keeps a note with a line break on its event's one line" do
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan", "steps" => {"plan" => {"state" => "running", "attempts" => []}}, "definition" => {"steps" => [{"id" => "plan"}]})
      real_store.record_event("wr_2610250930abcd", "gate_rejected", "step" => "plan", "to" => "plan", "note" => "Too big.\nSplit it.")

      events_command.events(run: "wr_2610250930abcd")

      expect(output.string).to eq(%(   1  2026-10-25T09:30:00.000Z  gate_rejected  step=plan  to=plan  note="Too big.\\nSplit it."\n))
    end

    it "says so when there is nothing after since, and how to continue when capped" do
      fixture_run
      events_command.events(run: "wr_2610250930abcd", since: 4)
      expect(output.string).to eq("No events after line 4 for wr_2610250930abcd.\n")

      allow(real_store).to receive(:events).and_return("events" => [{"n" => 1, "ts" => "t", "type" => "a"}], "truncated" => true, "next_since" => 1, "warnings" => [])
      output.truncate(0)
      events_command.events(run: "wr_2610250930abcd")
      expect(output.string).to end_with("More events follow: pass --since 1.\n")
    end

    it "refuses an unknown run with unknown_run" do
      expect { events_command.events(run: "wr_nope") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }
    end

    describe "with follow" do
      let(:errors) { StringIO.new }
      let(:sleeps) { [] }
      let(:steps) { [] }
      let(:sleeper) {
        lambda do |seconds|
          sleeps << seconds
          steps.shift&.call
        end
      }
      let(:follow_command) do
        described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: real_store, panes: panes, files: nil, run_files: nil, process_tree: process_tree,
          lock_holder: lock_holder, output: output, error_output: errors, sleeper: sleeper, clock: -> { tick.first })
      end
      let(:tick) { [Time.utc(2026, 10, 25, 9, 30, 0)] }

      def advance(seconds)
        tick[0] += seconds
      end

      def finish_run(attrs = {"state" => "completed"})
        real_store.change("wr_2610250930abcd") { |run| Workspace::WorkflowRun.from_h(run.to_h.merge(attrs)) }
      end

      def json_lines
        output.string.lines.map { |line| JSON.parse(line) }
      end

      it "prints events appended between polls and stops once the run is archived and drained" do
        fixture_run
        steps << -> { real_store.record_event("wr_2610250930abcd", "step_dispatched", "step" => "research", "attempt" => 2) }
        steps << -> {
          real_store.record_event("wr_2610250930abcd", "run_finished", "state" => "completed")
          finish_run
        }

        follow_command.events(run: "wr_2610250930abcd", follow: true, max_polls: 10)

        lines = output.string.lines.map(&:chomp)
        expect(lines.map { |line| line[/\A\s*\d+\s+\S+\s+(\S+)/, 1] }).to eq(%w[run_started step_dispatched step_done step_dispatched run_finished] + [nil])
        expect(lines.last).to eq("Run wr_2610250930abcd completed; no more events.")
        expect(sleeps).to eq([0.25, 0.25])
        expect(errors.string).to eq("Warning: Line 3 of the history is not a JSON object; skipped.\n")
      end

      it "keeps following a run whose terminal state is written before its last events and its move to the archive" do
        fixture_run
        path = File.join(File.dirname(real_store.events_path("wr_2610250930abcd")), "wr_2610250930abcd.json")
        steps << -> { File.write(path, JSON.generate(JSON.parse(File.read(path)).merge("state" => "completed"))) }
        steps << -> {
          real_store.record_event("wr_2610250930abcd", "run_finished", "state" => "completed")
          expect { real_store.change("wr_2610250930abcd") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("run_not_active") }
        }

        follow_command.events(run: "wr_2610250930abcd", since: 4, follow: true, max_polls: 10)

        lines = output.string.lines.map(&:chomp)
        expect(lines.first).to match(/\A\s+5\s+\S+\s+run_finished/)
        expect(lines.last).to eq("Run wr_2610250930abcd completed; no more events.")
        expect(sleeps.size).to eq(2)
      end

      it "prints one JSON line per event and a follow_ended line, from --since" do
        fixture_run
        steps << -> { finish_run }

        follow_command.events(run: "wr_2610250930abcd", since: 4, json: true, follow: true, max_polls: 10)

        expect(json_lines).to eq([
          {"type" => "follow_started", "run" => "wr_2610250930abcd", "since" => 4, "state" => "running", "current" => "research", "definition_sha256" => nil},
          {"type" => "follow_ended", "run" => "wr_2610250930abcd", "state" => "completed", "reason" => "completed", "next_since" => 4}
        ])
      end

      it "prints no follow_started line in text mode" do
        fixture_run
        steps << -> { finish_run }

        follow_command.events(run: "wr_2610250930abcd", since: 4, follow: true, max_polls: 10)

        expect(output.string).not_to include("follow_started")
      end

      {
        "a completed run" => [{"state" => "completed"}, "completed", "completed", 0],
        "a cancelled run" => [{"state" => "cancelled", "cancelled_by" => "cancel"}, "cancelled", "cancelled", 1],
        "a run cancelled by a workspace kill" => [{"state" => "cancelled", "cancelled_by" => "kill"}, "cancelled", "killed", 1],
        "a run cancelled by workspace_killed" => [{"state" => "cancelled", "cancelled_by" => "workspace_killed"}, "cancelled", "killed", 1],
        "a failed run" => [{"state" => "failed"}, "failed", "failed", 1]
      }.each do |name, (attrs, state, reason, code)|
        it "ends #{name} with reason #{reason} and exit code #{code}" do
          fixture_run
          steps << -> { finish_run(attrs) }

          result = follow_command.events(run: "wr_2610250930abcd", since: 4, json: true, follow: true, max_polls: 10)

          expect(json_lines.last).to eq("type" => "follow_ended", "run" => "wr_2610250930abcd", "state" => state, "reason" => reason, "next_since" => 4)
          expect(result).to eq(exit_code: code)
        end
      end

      it "names the reason in the text end line when it differs from the state" do
        fixture_run
        steps << -> { finish_run("state" => "cancelled", "cancelled_by" => "kill") }

        follow_command.events(run: "wr_2610250930abcd", since: 4, follow: true, max_polls: 10)

        expect(output.string.lines.last).to eq("Run wr_2610250930abcd cancelled (killed); no more events.\n")
      end

      it "prints only the --types events in a plain read, with next_since from the store" do
        fixture_run

        events_command.events(run: "wr_2610250930abcd", json: true, types: %w[step_done])

        shown = JSON.parse(output.string)
        expect(shown["events"].map { |event| event["type"] }).to eq(%w[step_done])
        expect(shown["next_since"]).to eq(4)
        output.truncate(0)
        output.rewind
        follow_command.events(run: "wr_2610250930abcd", types: %w[nothing])
        expect(output.string).to start_with("No events for wr_2610250930abcd.")
      end

      it "follows only the --types events, always printing follow_started and follow_ended, and resumes without repeat or skip" do
        fixture_run
        steps << -> {
          real_store.record_event("wr_2610250930abcd", "step_dispatched", "step" => "plan", "attempt" => 1)
          real_store.record_event("wr_2610250930abcd", "run_finished", "state" => "completed")
          finish_run
        }

        follow_command.events(run: "wr_2610250930abcd", json: true, follow: true, types: %w[step_done run_finished], max_polls: 10)

        lines = json_lines
        expect(lines.map { |line| line["type"] }).to eq(%w[follow_started step_done run_finished follow_ended])
        expect(lines.last["next_since"]).to eq(6)
        output.truncate(0)
        output.rewind
        follow_command.events(run: "wr_2610250930abcd", json: true, follow: true, since: 4, types: %w[step_done run_finished step_dispatched], max_polls: 10)
        expect(json_lines.map { |line| [line["type"], line["n"]] }).to eq([["follow_started", nil], ["step_dispatched", 5], ["run_finished", 6], ["follow_ended", nil]])
      end

      it "advances next_since over a poll whose events all fail the --types filter" do
        fixture_run
        steps << -> { real_store.record_event("wr_2610250930abcd", "step_dispatched", "step" => "plan", "attempt" => 1) }
        steps << -> {
          real_store.record_event("wr_2610250930abcd", "run_finished", "state" => "completed")
          finish_run
        }

        follow_command.events(run: "wr_2610250930abcd", json: true, follow: true, since: 4, types: %w[run_finished], max_polls: 10)

        lines = json_lines
        expect(lines.map { |line| line["type"] }).to eq(%w[follow_started run_finished follow_ended])
        expect(lines.last["next_since"]).to eq(6)
      end

      it "stops with reason timeout and exit 75 when the deadline passes while the run is going" do
        fixture_run
        steps << -> { advance(200) }
        steps << -> { advance(200) }

        result = follow_command.events(run: "wr_2610250930abcd", follow: true, timeout: 300, max_polls: 10)

        expect(output.string.lines.last).to eq("Stopped following wr_2610250930abcd after 5m; run is running.\n")
        expect(result).to eq(exit_code: 75)
        expect(sleeps.size).to eq(2)
      end

      it "prints the timeout as follow_ended with the current state and next_since in JSON" do
        fixture_run
        steps << -> { advance(31) }

        result = follow_command.events(run: "wr_2610250930abcd", json: true, follow: true, timeout: 30, max_polls: 10)

        expect(json_lines.last).to eq("type" => "follow_ended", "run" => "wr_2610250930abcd", "state" => "running", "reason" => "timeout", "next_since" => 4)
        expect(result).to eq(exit_code: 75)
      end

      it "reports completed, not timeout, when the run finishes in the poll the deadline passes" do
        fixture_run
        steps << -> {
          advance(600)
          real_store.record_event("wr_2610250930abcd", "run_finished", "state" => "completed")
          finish_run
        }

        result = follow_command.events(run: "wr_2610250930abcd", json: true, follow: true, timeout: 300, max_polls: 10)

        expect(json_lines.last).to include("type" => "follow_ended", "state" => "completed", "reason" => "completed")
        expect(result).to eq(exit_code: 0)
      end

      it "stops on the deadline in the middle of a backlog read in pages, without sleeping" do
        fixture_run
        6.times { |i| real_store.record_event("wr_2610250930abcd", "step_dispatched", "step" => "s#{i}", "attempt" => 1) }
        ticking = Class.new(SimpleDelegator) do
          def initialize(store, ticker)
            super(store)
            @ticker = ticker
          end

          def events(id, since: 0, limit: 1000)
            @ticker.call
            super(id, since: since, limit: 2)
          end
        end.new(real_store, -> { advance(1) })
        paged = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: ticking, panes: panes, files: nil, run_files: nil, process_tree: process_tree,
          lock_holder: lock_holder, output: output, error_output: errors, sleeper: sleeper, clock: -> { tick.first })

        result = paged.events(run: "wr_2610250930abcd", json: true, follow: true, timeout: 2, max_polls: 20)

        expect(result).to eq(exit_code: 75)
        expect(sleeps).to eq([])
        ended = json_lines.last
        expect(ended).to include("reason" => "timeout", "state" => "running")
        expect(ended["next_since"]).to be < 10
        expect(ended["next_since"]).to be > 0
      end

      it "drains the backlog of a finished run past the deadline and ends with its own reason" do
        fixture_run
        6.times { |i| real_store.record_event("wr_2610250930abcd", "step_dispatched", "step" => "s#{i}", "attempt" => 1) }
        real_store.record_event("wr_2610250930abcd", "run_finished", "state" => "completed")
        finish_run
        ticking = Class.new(SimpleDelegator) do
          def initialize(store, ticker)
            super(store)
            @ticker = ticker
          end

          def events(id, since: 0, limit: 1000)
            @ticker.call
            super(id, since: since, limit: 2)
          end
        end.new(real_store, -> { advance(1) })
        paged = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: ticking, panes: panes, files: nil, run_files: nil, process_tree: process_tree,
          lock_holder: lock_holder, output: output, error_output: errors, sleeper: sleeper, clock: -> { tick.first })

        result = paged.events(run: "wr_2610250930abcd", json: true, follow: true, timeout: 2, max_polls: 20)

        expect(result).to eq(exit_code: 0)
        expect(json_lines.last).to include("type" => "follow_ended", "state" => "completed", "reason" => "completed")
        expect(json_lines.count { |line| line["type"] == "step_dispatched" }).to eq(7)
      end

      it "answers exit code 0 for a plain read, max_polls and a closed pipe" do
        fixture_run
        expect(follow_command.events(run: "wr_2610250930abcd")).to eq(exit_code: 0)
        expect(follow_command.events(run: "wr_2610250930abcd", json: true)).to eq(exit_code: 0)
        expect(follow_command.events(run: "wr_2610250930abcd", follow: true, max_polls: 1)).to eq(exit_code: 0)
        steps << -> { raise Interrupt }
        expect(follow_command.events(run: "wr_2610250930abcd", follow: true, max_polls: 5)).to eq(exit_code: 0)
      end

      it "prints a gap and ends as pruned when the run is pruned mid-follow" do
        fixture_run
        allow(real_store).to receive(:events).and_return({"events" => [], "truncated" => false, "next_since" => 4, "last_n" => 4, "warnings" => []})
          .and_raise(Workspace::Error.new("no run", code: "unknown_run"))

        result = follow_command.events(run: "wr_2610250930abcd", since: 4, json: true, follow: true, max_polls: 10)

        lines = json_lines
        expect(lines[1]).to include("type" => "gap", "run" => "wr_2610250930abcd", "reason" => "not_retained", "next_since" => 4, "at" => match(/\A\d{4}-\d\d-\d\dT[\d:.]+Z\z/))
        expect(lines.last).to eq("type" => "follow_ended", "run" => "wr_2610250930abcd", "state" => "finished", "reason" => "pruned", "next_since" => 4)
        expect(result).to eq(exit_code: 0)
      end

      it "prints a gap and resets the cursor when the history is shorter than the cursor" do
        fixture_run
        path = real_store.events_path("wr_2610250930abcd")
        steps << -> { File.write(path, File.readlines(path).first(1).join) }
        steps << -> {
          real_store.record_event("wr_2610250930abcd", "step_dispatched", "step" => "research", "attempt" => 2)
          finish_run
        }

        follow_command.events(run: "wr_2610250930abcd", since: 4, follow: true, max_polls: 10)

        lines = output.string.lines.map(&:chomp)
        expect(lines[0]).to eq("Gap in wr_2610250930abcd's history (history_shorter); continuing from line 1.")
        expect(lines[1]).to match(/\A\s+2\s+\S+\s+step_dispatched/)
        expect(lines.last).to eq("Run wr_2610250930abcd completed; no more events.")
      end

      it "prints no gap and replays nothing in the archive window" do
        fixture_run
        id = "wr_2610250930abcd"
        live = real_store.events_path(id)
        archive_dir = File.join(File.dirname(@runs), "archive")
        state_live = File.join(File.dirname(live), "#{id}.json")
        steps << -> {
          real_store.record_event(id, "run_finished", "state" => "completed")
          FileUtils.mkdir_p(archive_dir)
          FileUtils.mv(live, File.join(archive_dir, File.basename(live)))
        }
        steps << -> {
          File.write(state_live, JSON.generate(JSON.parse(File.read(state_live)).merge("state" => "completed")))
          FileUtils.mv(state_live, File.join(archive_dir, File.basename(state_live)))
        }

        follow_command.events(run: id, json: true, follow: true, max_polls: 10)

        lines = json_lines
        expect(lines.select { |l| l["type"] == "gap" }).to be_empty
        expect(lines.filter_map { |l| l["n"] }).to eq([1, 2, 4, 5])
        expect(lines.last).to include("type" => "follow_ended", "reason" => "completed")
      end

      it "prints no gap for --since past a history file that does not exist yet" do
        fixture_run
        FileUtils.rm_f(real_store.events_path("wr_2610250930abcd"))
        steps << -> { finish_run }

        follow_command.events(run: "wr_2610250930abcd", since: 7, json: true, follow: true, max_polls: 10)

        expect(json_lines.map { |l| l["type"] }).to eq(%w[follow_started follow_ended])
      end

      it "ends as finished when the archive prunes the run before its state is read" do
        fixture_run
        steps << -> {
          finish_run
          finished = real_store.run("wr_2610250930abcd")
          reads = 0
          # The history read still finds the run; the state read after it does not.
          allow(real_store).to receive(:run) { ((reads += 1) > 1) ? raise(Workspace::Error.new("no run", code: "unknown_run")) : finished }
        }

        follow_command.events(run: "wr_2610250930abcd", since: 4, json: true, follow: true, max_polls: 10)

        expect(JSON.parse(output.string.lines.last)).to include("type" => "follow_ended", "state" => "finished", "reason" => "pruned")
      end

      it "stops after max_polls while the run is going" do
        fixture_run

        follow_command.events(run: "wr_2610250930abcd", follow: true, max_polls: 3)

        expect(sleeps.size).to eq(2)
        expect(output.string).not_to include("no more events")
      end

      it "reads again at once while the history is cut off" do
        fixture_run
        allow(real_store).to receive(:events).and_return(
          {"events" => [{"n" => 1, "ts" => "t", "type" => "a"}], "truncated" => true, "next_since" => 1, "warnings" => []},
          {"events" => [{"n" => 2, "ts" => "t", "type" => "b"}], "truncated" => false, "next_since" => 2, "warnings" => []}
        )

        follow_command.events(run: "wr_2610250930abcd", follow: true, max_polls: 2)

        expect(output.string.lines.size).to eq(2)
        expect(sleeps).to eq([])
        expect(real_store).to have_received(:events).with("wr_2610250930abcd", since: 1)
      end

      it "ends quietly on a closed pipe or Ctrl-C" do
        fixture_run
        allow(output).to receive(:puts).and_raise(Errno::EPIPE)
        expect { follow_command.events(run: "wr_2610250930abcd", follow: true, max_polls: 2) }.not_to raise_error

        steps << -> { raise Interrupt }
        expect { follow_command.events(run: "wr_2610250930abcd", follow: true, max_polls: 5) }.not_to raise_error
      end

      it "refuses an unknown run" do
        expect { follow_command.events(run: "wr_nope", follow: true, max_polls: 1) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }
      end
    end
  end

  describe "#validate" do
    let(:input) { StringIO.new }
    let(:dir) { Dir.mktmpdir }
    let(:lint) { instance_double(Workspace::WorkflowLint, call: {"warnings" => [], "not_checked" => []}) }
    before { allow(catalog).to receive_messages(scope_of: nil, library_scope_of: nil) }
    subject(:command) do
      described_class.new(lint: lint, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output, input: input)
    end

    after { FileUtils.remove_entry(dir) }

    def write(name, text)
      File.join(dir, name).tap { |path| File.write(path, text) }
    end

    let(:valid) { "title: Flow\nsteps:\n  plan:\n    prompt: Plan.\n" }

    it "answers the checked definition for a valid file, named for its file, and writes nothing" do
      path = write("flow.yml", valid)

      command.validate(path: path, json: true)

      expect(json).to include("ok" => true, "schema_version" => 1)
      expect(json["workflow"]).to include("id" => "flow", "source" => "file", "path" => path, "sha256" => Digest::SHA256.hexdigest(valid))
      expect(json["workflow"]["steps"].map { |step| step["id"] }).to eq(["plan"])
      expect(Dir.children(dir)).to eq(["flow.yml"])
    end

    it "lists warnings in JSON and keeps the document ok" do
      input.string = "steps:\n  plan:\n    prompt: Plan.\n"

      command.validate(path: "-", json: true)

      expect(json).to include("ok" => true)
      expect(json["warnings"]).to match([include("code" => "step_without_proof", "step" => "plan", "message" => /plan/)])
    end

    context "with lint" do
      before do
        allow(lint).to receive(:call).and_return(
          "warnings" => [{"code" => "unknown_pack", "step" => "plan", "message" => "step plan includes pack nope"}],
          "not_checked" => [{"code" => "commands_not_checked", "step" => nil, "message" => "the steps use test"}]
        )
        input.string = "steps:\n  plan:\n    prompt: Plan.\n    gate: approve\n"
      end

      it "adds its warnings and not_checked to the JSON document" do
        command.validate(path: "-", json: true)

        expect(json).to include("ok" => true, "warnings" => [include("code" => "unknown_pack")], "not_checked" => [include("code" => "commands_not_checked")])
      end

      it "escapes control characters in warning and not checked lines" do
        allow(lint).to receive(:call).and_return(
          "warnings" => [{"code" => "unknown_pack", "step" => nil, "message" => "pack evil\e[31mX\a"}],
          "not_checked" => [{"code" => "pack_not_checked", "step" => nil, "message" => "pack evil\e[31mY"}]
        )

        command.validate(path: "-")

        expect(output.string).not_to match(/[\e\a]/)
        expect(output.string).to include("warning: pack evil\\e[31mX\\u0007", "not checked: pack evil\\e[31mY")
      end

      it "prints them as warning and not checked lines" do
        command.validate(path: "-")

        expect(output.string).to include("warning: step plan includes pack nope", "not checked: the steps use test")
      end
    end

    it "refuses an on_fail route to an unknown step and warns on a route code nothing but the agent reports" do
      routed = "title: Flow\nsteps:\n  plan:\n    prompt: Plan.\n    gate: approve\n  build:\n    prompt: Build.\n    status: \"true\"\n    on_fail: {routes: {flaky: {goto: %s}}}\n"
      input.string = format(routed, "nowhere")
      expect { command.validate(path: "-") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("invalid_workflow")
        expect(e.details["problems"]).to eq(["step build: on_fail routes flaky: goto must name this step or an earlier one (plan, build), got \"nowhere\""])
      }

      input.string = format(routed, "plan")
      command.validate(path: "-", json: true)
      expect(json).to include("ok" => true, "warnings" => [include("code" => "route_code_unreportable", "step" => "build")])
    end

    it "gives an empty warnings array for a definition with proof" do
      input.string = "steps:\n  plan:\n    prompt: Plan.\n    gate: approve\n"

      command.validate(path: "-", json: true)

      expect(json["warnings"]).to eq([])
    end

    it "prints a warning line after valid in text" do
      input.string = valid

      command.validate(path: "-")

      expect(output.string).to match(/\Astdin: valid \(1 steps\)\nwarning: step plan has no produces/)
    end

    it "prints one warning line per warned step in text" do
      input.string = "steps:\n  a:\n    prompt: A.\n  b:\n    prompt: B.\n"

      command.validate(path: "-")

      expect(output.string.lines.grep(/\Awarning: /).size).to eq(2)
      expect(output.string).to match(/warning: step a .*\nwarning: step b /)
    end

    it "reads stdin for -, checked as the placeholder id stdin" do
      input.string = valid

      command.validate(path: "-", json: true)

      expect(json["workflow"]).to include("id" => "stdin", "source" => "stdin", "path" => nil)
    end

    it "takes the id from a string id: key, and --id over both" do
      input.string = "id: ship\n#{valid}"
      command.validate(path: "-", json: true)
      expect(json["workflow"]["id"]).to eq("ship")

      output.truncate(0)
      output.rewind
      input.string = valid
      command.validate(path: "-", id: "other", json: true)
      expect(json["workflow"]["id"]).to eq("other")
    end

    it "prints a line for a person" do
      command.validate(path: write("flow.yml", "title: Flow\nsteps:\n  plan:\n    prompt: Plan.\n    gate: approve\n"))

      expect(output.string).to eq("flow: valid (1 steps)\n")
    end

    it "uses the placeholder when the file's name is not an id" do
      command.validate(path: write("Bad Name.yml", valid), json: true)

      expect(json["workflow"]["id"]).to eq("file")
    end

    it "fails an --id that differs from the file's id: key" do
      input.string = "id: ship\n#{valid}"

      expect { command.validate(path: "-", id: "other") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("invalid_workflow")
        expect(e.details["problems"]).to include(a_string_matching(/id must be "other"/))
      }
    end

    it "lists every problem at once" do
      input.string = "title: Flow\nbogus: 1\nmax_attempts: 0\nsteps:\n  plan:\n    nope: 1\n"

      expect { command.validate(path: "-") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("invalid_workflow")
        expect(e.details["problems"].size).to be >= 3
        expect(e.details["path"]).to be_nil
      }
    end

    it "fails text that is not YAML or not UTF-8 with the same code" do
      input.string = "a: [unclosed"
      expect { command.validate(path: "-") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }

      input.string = (+"title: \xFF\xFE").b
      expect { command.validate(path: "-") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("invalid_workflow")
        expect(e.details["problems"]).to include("the file is not valid UTF-8 text")
      }
    end

    it "reads a relative prompt_file beside the file, and from the current directory for stdin" do
      File.write(File.join(dir, "p.md"), "Do it.")
      text = "title: Flow\nsteps:\n  plan:\n    prompt_file: p.md\n"

      command.validate(path: write("flow.yml", text), json: true)
      expect(json["workflow"]["steps"].first["prompt"]).to eq("Do it.")

      input.string = text
      Dir.chdir(Dir.mktmpdir) { expect { command.validate(path: "-") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") } }
      input.string = text
      Dir.chdir(dir) { expect { command.validate(path: "-") }.not_to raise_error }
    end

    it "refuses a PATH that can't be read as a usage error" do
      expect { command.validate(path: File.join(dir, "nope.yml")) }.to raise_error(Workspace::UsageError, /Can't read .*nope\.yml: No such file or directory\z/)
    end
  end

  describe "definitions that extend another" do
    let(:input) { StringIO.new }
    let(:error_output) { StringIO.new }
    let(:dir) { Dir.mktmpdir }
    let(:global_dir) { File.join(dir, "global") }
    let(:builtin_dir) { File.join(dir, "builtin") }
    let(:config) { instance_double(Workspace::Config, workflows_dir: global_dir, builtin_workflows_dir: builtin_dir, workspace_projects_dir: File.join(File.dirname(global_dir), "no-projects"), project_workflows_dir: nil) }
    let(:real_catalog) { Workspace::WorkflowCatalog.new(config: config) }
    let(:files) { Workspace::WorkflowFiles.new(config: config, catalog: real_catalog) }
    let(:base_text) { "title: Base\nsteps:\n  plan:\n    prompt: Plan.\n" }
    subject(:command) do
      described_class.new(lint: nil, catalog: real_catalog, files: files, engine: engine, status: status, store: store, panes: panes, run_files: nil,
        process_tree: process_tree, lock_holder: lock_holder, output: output, input: input, error_output: error_output)
    end

    before do
      FileUtils.mkdir_p([global_dir, builtin_dir])
      File.write(File.join(builtin_dir, "base.yml"), base_text)
      File.write(File.join(global_dir, "kid.yml"), "extends: base\n")
    end

    after { FileUtils.remove_entry(dir) }

    it "shows each parent with where it came from, and the digest a run would store" do
      command.show(id: "kid")
      expect(output.string).to include("Extends: base (builtin, #{File.join(builtin_dir, "base.yml")})")

      output.truncate(0)
      output.rewind
      command.show(id: "kid", json: true)
      expect(json["workflow"]["extends"]).to eq([{"id" => "base", "source" => "builtin", "path" => File.join(builtin_dir, "base.yml"), "sha256" => Digest::SHA256.hexdigest(base_text)}])
      expect(json["workflow"]).to include("sha256" => Digest::SHA256.hexdigest("extends: base\n"), "resolved_sha256" => real_catalog.find("kid").resolved_sha256)
    end

    it "shows a parent that is the user's own file as global" do
      File.write(File.join(global_dir, "base.yml"), base_text)

      command.show(id: "kid", json: true)

      expect(json["workflow"]["extends"].first).to include("source" => "global")
    end

    it "warns on stderr and in the row, naming the children, when add, update or remove changes what they extend" do
      draft = File.join(dir, "draft.yml")
      File.write(draft, base_text)

      added = command.add(id: "base", path: draft)
      expect(added["extended_by"]).to eq(%w[kid])
      expect(error_output.string).to eq("warning: kid extends base, directly or through another workflow, so this change affects it.\n")

      File.write(draft, base_text.sub("Plan.", "Plan more."))
      updated = command.update(id: "base", path: draft, if_sha256: Digest::SHA256.hexdigest(base_text))
      expect(updated["extended_by"]).to eq(%w[kid])

      removed = command.remove(id: "base", yes: true)
      expect(removed["extended_by"]).to eq(%w[kid])
      expect(error_output.string.scan("warning:").size).to eq(3)
    end

    it "refuses a draft that makes a cycle through the file it will be installed as, before writing, in add, update and validate" do
      File.write(File.join(global_dir, "tail.yml"), "extends: base\n")
      draft = File.join(dir, "draft.yml")
      File.write(draft, "extends: tail\n")
      File.write(File.join(global_dir, "other.yml"), base_text)

      expect { command.add(id: "base", path: draft) }.to raise_error(Workspace::Error) { |e| expect([e.code, e.details["problems"].last]).to match(["invalid_workflow", /extends makes a cycle: base -> tail -> base\z/]) }
      expect { command.validate(path: draft, id: "base") }.to raise_error(Workspace::Error, /extends makes a cycle/)
      expect(File.exist?(File.join(global_dir, "base.yml"))).to be(false)

      File.write(File.join(global_dir, "tail.yml"), "extends: other\n")
      File.write(draft, "extends: tail\n")
      expect { command.update(id: "other", path: draft, if_sha256: Digest::SHA256.hexdigest(base_text)) }.to raise_error(Workspace::Error, /extends makes a cycle: other -> tail -> other\z/)
      expect(File.read(File.join(global_dir, "other.yml"))).to eq(base_text)
    end

    it "accepts a draft that extends the preset it will shadow, reading the preset and not itself" do
      draft = File.join(dir, "draft.yml")
      File.write(draft, "extends: base\ntitle: Shadow\n")

      row = command.add(id: "base", path: draft)

      expect(row["outcome"]).to eq("added")
      expect(real_catalog.find("base").parents).to contain_exactly(include("id" => "base", "source" => "builtin"))
    end

    it "warns before the remove question, not only after" do
      File.write(File.join(global_dir, "base.yml"), base_text)
      input.string = "n\n"

      command.remove(id: "base")

      expect(error_output.string).to include("kid extends base")
      expect(output.string).to include("[y/N]")
    end

    it "adds no field and prints no warning when nothing extends the id" do
      draft = File.join(dir, "draft.yml")
      File.write(draft, base_text)

      row = command.add(id: "alone", path: draft)

      expect(row).not_to have_key("extended_by")
      expect(error_output.string).to eq("")
    end
  end

  describe "#add" do
    let(:input) { StringIO.new }
    let(:dir) { Dir.mktmpdir }
    let(:global_dir) { File.join(dir, "home", ".config", "workspace", "workflows") }
    let(:builtin_dir) { File.join(dir, "lib", "workflows") }
    let(:config) { instance_double(Workspace::Config, workflows_dir: global_dir, builtin_workflows_dir: builtin_dir, workspace_projects_dir: File.join(File.dirname(global_dir), "no-projects"), project_workflows_dir: nil) }
    let(:real_catalog) { Workspace::WorkflowCatalog.new(config: config) }
    let(:files) { Workspace::WorkflowFiles.new(config: config, catalog: real_catalog) }
    let(:valid) { "title: Flow\nsteps:\n  plan:\n    prompt: Plan.\n" }
    let(:target) { File.join(global_dir, "flow.yml") }
    subject(:command) do
      described_class.new(lint: nil, catalog: real_catalog, files: files, engine: engine, status: status, store: store, panes: panes, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output, input: input)
    end

    after { FileUtils.remove_entry(dir) }

    def write(name, text)
      File.join(dir, name).tap { |path| File.write(path, text) }
    end

    def code_of
      yield
      nil
    rescue Workspace::Error => e
      e.code
    end

    it "checks a file and writes it as the user's ID.yml, answering added with its path and sha256" do
      row = command.add(id: "flow", path: write("draft.yml", valid))

      expect(row).to eq("workspace" => nil, "outcome" => "added", "reason" => nil, "message" => "Added workflow flow at #{target}.",
        "workflow" => "flow", "path" => target, "sha256" => Digest::SHA256.hexdigest(valid))
      expect(File.read(target)).to eq(valid)
      expect(real_catalog.find("flow").source).to eq("global")
    end

    it "reads stdin for -" do
      input.string = valid

      expect(command.add(id: "flow", path: "-")["outcome"]).to eq("added")
      expect(File.read(target)).to eq(valid)
    end

    it "writes nothing under dry_run" do
      row = command.add(id: "flow", path: write("draft.yml", valid), dry_run: true)

      expect(row).to include("outcome" => "dry_run", "path" => target, "sha256" => Digest::SHA256.hexdigest(valid))
      expect(File.exist?(target)).to be(false)
    end

    it "refuses workflow_exists over a user's file, also under dry_run, leaving its bytes" do
      FileUtils.mkdir_p(global_dir)
      File.write(target, "mine\n")
      path = write("draft.yml", valid)

      expect(code_of { command.add(id: "flow", path: path) }).to eq("workflow_exists")
      expect(code_of { command.add(id: "flow", path: path, dry_run: true) }).to eq("workflow_exists")
      expect(File.read(target)).to eq("mine\n")
    end

    it "writes nothing for text that doesn't pass, listing every problem" do
      path = write("draft.yml", "title: Flow\nbogus: 1\nsteps:\n  plan:\n    nope: 1\n")

      expect { command.add(id: "flow", path: path) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("invalid_workflow")
        expect(e.details["problems"].size).to be >= 2
      }
      expect(File.exist?(global_dir)).to be(false)
    end

    it "refuses an id: in the text that differs from ID as invalid_workflow" do
      path = write("draft.yml", "id: other\n#{valid}")

      expect(code_of { command.add(id: "flow", path: path) }).to eq("invalid_workflow")
      expect(File.exist?(global_dir)).to be(false)
    end

    it "refuses a bad ID before it reads the text or builds a path" do
      input.string = valid
      expect(File).not_to receive(:open)

      expect(code_of { command.add(id: "../flow", path: "-") }).to eq("invalid_workflow")
      expect(input.read).to eq(valid)
      expect(File.exist?(global_dir)).to be(false)
    end

    it "shadows a preset of the same id and leaves the preset's file alone" do
      FileUtils.mkdir_p(builtin_dir)
      preset = File.join(builtin_dir, "rpiv.yml")
      File.write(preset, "title: Preset\nsteps:\n  plan:\n    prompt: Preset.\n")
      before = File.binread(preset)

      row = command.add(id: "rpiv", path: write("draft.yml", valid))

      expect(row["message"]).to include("shadows the preset")
      expect(File.binread(preset)).to eq(before)
      expect(Dir.children(builtin_dir)).to eq(["rpiv.yml"])
      expect(real_catalog.find("rpiv").to_h["title"]).to eq("Flow")
    end

    it "reads a relative prompt_file: from the workflows directory, where the file will load" do
      FileUtils.mkdir_p(global_dir)
      File.write(File.join(global_dir, "plan.md"), "Plan it.")
      File.write(File.join(dir, "elsewhere.md"), "x")
      text = "title: Flow\nsteps:\n  plan:\n    prompt_file: plan.md\n"

      expect(command.add(id: "flow", path: write("draft.yml", text))["outcome"]).to eq("added")
      expect(code_of { command.add(id: "other", path: write("other.yml", text.sub("plan.md", "elsewhere.md"))) }).to eq("invalid_workflow")
    end
  end

  describe "#update" do
    let(:input) { StringIO.new }
    let(:error_output) { StringIO.new }
    let(:dir) { Dir.mktmpdir }
    let(:global_dir) { File.join(dir, "home", ".config", "workspace", "workflows") }
    let(:builtin_dir) { File.join(dir, "lib", "workflows") }
    let(:config) { instance_double(Workspace::Config, workflows_dir: global_dir, builtin_workflows_dir: builtin_dir, workspace_projects_dir: File.join(File.dirname(global_dir), "no-projects"), project_workflows_dir: nil) }
    let(:real_catalog) { Workspace::WorkflowCatalog.new(config: config) }
    let(:files) { Workspace::WorkflowFiles.new(config: config, catalog: real_catalog) }
    let(:old_text) { "title: Old\nsteps:\n  plan:\n    prompt: Old.\n" }
    let(:valid) { "title: Flow\nsteps:\n  plan:\n    prompt: Plan.\n" }
    let(:target) { File.join(global_dir, "flow.yml") }
    subject(:command) do
      described_class.new(lint: nil, catalog: real_catalog, files: files, engine: engine, status: status, store: store, panes: panes, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output, input: input, error_output: error_output)
    end

    before do
      FileUtils.mkdir_p([global_dir, builtin_dir])
      File.write(target, old_text)
    end

    after { FileUtils.remove_entry(dir) }

    def write(name, text)
      File.join(dir, name).tap { |path| File.write(path, text) }
    end

    def sha(text)
      Digest::SHA256.hexdigest(text.b)
    end

    def code_of
      yield
      nil
    rescue Workspace::Error => e
      e.code
    end

    it "replaces the file, answering updated with its path and the new sha256" do
      row = command.update(id: "flow", path: write("draft.yml", valid), if_sha256: sha(old_text))

      expect(row).to eq("workspace" => nil, "outcome" => "updated", "reason" => nil, "message" => "Updated workflow flow at #{target}.",
        "workflow" => "flow", "path" => target, "sha256" => sha(valid))
      expect(File.read(target)).to eq(valid)
    end

    it "reads stdin for -" do
      input.string = valid

      expect(command.update(id: "flow", path: "-", if_sha256: sha(old_text))["outcome"]).to eq("updated")
      expect(File.read(target)).to eq(valid)
    end

    it "writes nothing under dry_run" do
      row = command.update(id: "flow", path: write("draft.yml", valid), if_sha256: sha(old_text), dry_run: true)

      expect(row).to include("outcome" => "dry_run", "sha256" => sha(valid))
      expect(File.read(target)).to eq(old_text)
    end

    it "refuses stale_workflow for another sha, with the current sha256 in the details, and leaves the bytes" do
      before = File.binread(target)

      expect { command.update(id: "flow", path: write("draft.yml", valid), if_sha256: "f" * 64) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("stale_workflow")
        expect(e.details["sha256"]).to eq(sha(old_text))
      }
      expect(File.binread(target)).to eq(before)
    end

    it "writes nothing for text that doesn't pass, before it looks at the sha" do
      path = write("draft.yml", "title: Flow\nbogus: 1\nsteps:\n  plan:\n    nope: 1\n")

      expect(code_of { command.update(id: "flow", path: path, if_sha256: "f" * 64) }).to eq("invalid_workflow")
      expect(File.read(target)).to eq(old_text)
    end

    it "refuses an id: in the text that differs from ID" do
      expect(code_of { command.update(id: "flow", path: write("draft.yml", "id: other\n#{valid}"), if_sha256: sha(old_text)) }).to eq("invalid_workflow")
    end

    it "refuses builtin_workflow for a preset with no file of the user's, leaving the preset" do
      preset = File.join(builtin_dir, "rpiv.yml")
      File.write(preset, old_text)

      expect(code_of { command.update(id: "rpiv", path: write("draft.yml", valid), if_sha256: sha(old_text)) }).to eq("builtin_workflow")
      expect(File.binread(preset)).to eq(old_text)
      expect(Dir.children(global_dir)).not_to include("rpiv.yml")
    end

    it "refuses unknown_workflow when nothing has the id" do
      expect(code_of { command.update(id: "nope", path: write("draft.yml", valid), if_sha256: sha(old_text)) }).to eq("unknown_workflow")
    end

    it "refuses a bad ID before it reads the text" do
      input.string = valid

      expect(code_of { command.update(id: "../flow", path: "-", if_sha256: "f" * 64) }).to eq("invalid_workflow")
      expect(input.read).to eq(valid)
    end

    it "reads a relative prompt_file: from the workflows directory" do
      File.write(File.join(global_dir, "plan.md"), "Plan it.")
      text = "title: Flow\nsteps:\n  plan:\n    prompt_file: plan.md\n"

      expect(command.update(id: "flow", path: write("draft.yml", text), if_sha256: sha(old_text))["outcome"]).to eq("updated")
    end

    describe "replacing a file that does not pass the checks" do
      def broken_sha_from_show(id)
        output.truncate(0)
        output.rewind
        command.show(id: id, json: true, source: true)
        JSON.parse(output.string)["workflow"]["sha256"]
      end

      def broken_sha_from_list(id)
        output.truncate(0)
        output.rewind
        command.show(json: true)
        JSON.parse(output.string)["workflows"].find { |row| row["id"] == id }["sha256"]
      end

      {"invalid YAML structure" => "title: Flow\nbogus: 1\nmax_attempts: 0\nsteps:\n  plan:\n    nope: 1\n",
       "bytes that are not UTF-8" => (+"title: \xFF\xFE\nsteps: [").b}.each do |label, bytes|
        context "with #{label}" do
          before { File.binwrite(File.join(global_dir, "broken.yml"), bytes) }

          it "updates with the sha256 from show --source --json" do
            sha = broken_sha_from_show("broken")
            expect(sha).to eq(Digest::SHA256.hexdigest(bytes))

            row = command.update(id: "broken", path: write("fixed.yml", valid), if_sha256: sha)

            expect(row["outcome"]).to eq("updated")
            expect(File.binread(File.join(global_dir, "broken.yml"))).to eq(valid)
            expect(real_catalog.find("broken").to_h["title"]).to eq("Flow")
          end

          it "updates with the sha256 from the list" do
            row = command.update(id: "broken", path: write("fixed.yml", valid), if_sha256: broken_sha_from_list("broken"))

            expect(row["outcome"]).to eq("updated")
            expect(File.binread(File.join(global_dir, "broken.yml"))).to eq(valid)
          end
        end
      end
    end
  end

  describe "#remove" do
    let(:input) { StringIO.new }
    let(:dir) { Dir.mktmpdir }
    let(:global_dir) { File.join(dir, "home", ".config", "workspace", "workflows") }
    let(:builtin_dir) { File.join(dir, "lib", "workflows") }
    let(:config) { instance_double(Workspace::Config, workflows_dir: global_dir, builtin_workflows_dir: builtin_dir, workspace_projects_dir: File.join(File.dirname(global_dir), "no-projects"), project_workflows_dir: nil) }
    let(:real_catalog) { Workspace::WorkflowCatalog.new(config: config) }
    let(:files) { Workspace::WorkflowFiles.new(config: config, catalog: real_catalog) }
    let(:target) { File.join(global_dir, "flow.yml") }
    let(:body) { "title: Flow\nsteps:\n  plan:\n    prompt: Plan.\n" }
    subject(:command) do
      described_class.new(lint: nil, catalog: real_catalog, files: files, engine: engine, status: status, store: store, panes: panes, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output, input: input)
    end

    before do
      FileUtils.mkdir_p([global_dir, builtin_dir])
      File.write(target, body)
    end

    after { FileUtils.remove_entry(dir) }

    it "removes the file with yes, answering removed with its path, and asks nothing" do
      row = command.remove(id: "flow", yes: true)

      expect(row).to eq("workspace" => nil, "outcome" => "removed", "reason" => nil, "message" => "Removed workflow flow at #{target}.", "workflow" => "flow", "path" => target)
      expect(File.exist?(target)).to be(false)
      expect(output.string).not_to include("[y/N]")
    end

    it "answers dry_run with no yes and deletes nothing" do
      row = command.remove(id: "flow", dry_run: true)

      expect(row).to include("outcome" => "dry_run", "message" => "Would remove workflow flow at #{target}.")
      expect(File.read(target)).to eq(body)
    end

    it "says the preset is in effect again" do
      File.write(File.join(builtin_dir, "flow.yml"), body)
      row = command.remove(id: "flow", yes: true)
      expect(row["message"]).to eq("Removed workflow flow at #{target}; the preset of the same id is in effect again.")
    end

    it "prompts, and removes on y" do
      input.string = "y\n"
      expect(command.remove(id: "flow")).to include("outcome" => "removed")
      expect(output.string).to include("Remove workflow flow (#{target})? [y/N] ")
    end

    it "answers nothing on a declined prompt and keeps the file" do
      input.string = "n\n"
      expect(command.remove(id: "flow")).to be_nil
      expect(output.string).to include("Cancelled.")
      expect(File.exist?(target)).to be(true)
    end

    it "refuses with confirmation_required under no-input, before touching anything" do
      guarded = Workspace::PromptInput.new(StringIO.new("y\n"), no_input: true)
      cmd = described_class.new(lint: nil, catalog: real_catalog, files: files, engine: engine, status: status, store: store, panes: panes, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output, input: guarded)
      expect { cmd.remove(id: "flow") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("confirmation_required") }
      expect(File.exist?(target)).to be(true)
      expect(File.exist?(File.join(global_dir, ".flow.yml.lock"))).to be(false)
    end

    it "refuses a bad id before prompting, and a missing file or a lone preset after yes" do
      expect { command.remove(id: "../x") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
      expect(output.string).to eq("")
      expect { command.remove(id: "nope", yes: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workflow") }
      File.write(File.join(builtin_dir, "rpiv.yml"), body)
      expect { command.remove(id: "rpiv", yes: true) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("builtin_workflow") }
    end

    it "names an unknown id or a lone preset before any prompt, even under no-input" do
      File.write(File.join(builtin_dir, "rpiv.yml"), body)
      guarded = Workspace::PromptInput.new(StringIO.new("y\n"), no_input: true)
      cmd = described_class.new(lint: nil, catalog: real_catalog, files: files, engine: engine, status: status, store: store, panes: panes, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output, input: guarded)
      expect { cmd.remove(id: "nope") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_workflow") }
      expect { cmd.remove(id: "rpiv") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("builtin_workflow") }
      expect(output.string).to eq("")
    end

    it "removes a broken file" do
      File.write(target, "not: [valid")
      expect(command.remove(id: "flow", yes: true)).to include("outcome" => "removed")
    end
  end
  describe "#audit" do
    around do |example|
      Dir.mktmpdir("wf-audit") do |dir|
        @runs = File.join(dir, "runs")
        @archive = File.join(dir, "archive")
        example.run
      end
    end

    let(:real_store) { Workspace::WorkflowRunStore.new(dir: @runs, archive_dir: @archive, id_generator: -> { "wr_2611010900abcd" }) }
    let(:audit_reader) { instance_double(Workspace::WorkflowAudit) }
    let(:audit_command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: real_store, panes: panes, files: nil, run_files: nil, audit: audit_reader, process_tree: process_tree, lock_holder: lock_holder, output: output)
    end
    let(:row) { {"step" => "plan", "attempt" => 1, "name" => "plan.1.check.log\e[2J", "kind" => "check_log", "status" => "changed", "recorded_sha256" => "a" * 64, "now_sha256" => "b" * 64, "source_status" => "differs"} }

    before do
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan", "definition" => {"steps" => [{"id" => "plan"}]}, "steps" => {"plan" => {"attempts" => []}})
    end

    it "prints a row per file with both hashes, escapes stored text, and asks for exit 1 on a mismatch" do
      allow(audit_reader).to receive(:read).and_return("files" => [row], "without_evidence" => [{"step" => "x", "attempt" => 2}], "counts" => {"changed" => 1}, "clean" => false, "directory" => "/e/wr_2611010900abcd")

      result = audit_command.audit(run: "wr_2611010900abcd")

      expect(result).to eq(exit_code: 1)
      expect(output.string).not_to include("\e")
      expect(output.string).to include("CHANGED", "recorded aaaaaaaaaaaa, now bbbbbbbbbbbb; checkout copy differs", "No evidence recorded (the attempt predates it): x 2", "Evidence kept in /e/wr_2611010900abcd/")
    end

    it "says when the evidence was pruned and which key sets it, and keeps the exit code 0" do
      pruned_row = row.merge("status" => "pruned", "reason" => "evidence_pruned", "now_sha256" => nil, "source_status" => nil)
      allow(audit_reader).to receive(:read).and_return("files" => [pruned_row], "without_evidence" => [], "counts" => {"pruned" => 1}, "clean" => true, "directory" => "/e/wr_2611010900abcd", "evidence_pruned_at" => "2026-12-01T00:00:00Z")
      allow(real_store).to receive(:evidence_pruned_at).with("wr_2611010900abcd").and_return("2026-12-01T00:00:00Z")

      expect(audit_command.audit(run: "wr_2611010900abcd")).to eq(exit_code: 0)

      expect(output.string).to include("PRUNED", "No copy that is left differs from its record.", "The evidence was pruned at 2026-12-01T00:00:00Z; workflows.archive.keep_evidence sets how many runs keep theirs.")
      expect(output.string).not_to include("Evidence kept in")
      expect(audit_reader).to have_received(:read).with(anything, step: nil, evidence_pruned_at: "2026-12-01T00:00:00Z")
    end

    it "puts evidence_pruned_at in the json document, null when not pruned" do
      allow(audit_reader).to receive(:read).and_return("files" => [], "without_evidence" => [], "counts" => {}, "clean" => true, "directory" => nil, "evidence_pruned_at" => nil)

      audit_command.audit(run: "wr_2611010900abcd", json: true)

      expect(JSON.parse(output.string)).to include("evidence_pruned_at" => nil)
    end

    it "shows the reason, not a question mark, for a copy it could not hash" do
      allow(audit_reader).to receive(:read).and_return("files" => [row.merge("now_sha256" => nil, "reason" => "too_large", "source_status" => nil)], "without_evidence" => [], "counts" => {"changed" => 1}, "clean" => false, "directory" => nil)

      audit_command.audit(run: "wr_2611010900abcd")

      expect(output.string).to include("too_large")
      expect(output.string).not_to include("now ?")
    end

    it "prints a clean json document and exit 0" do
      allow(audit_reader).to receive(:read).and_return("files" => [], "without_evidence" => [], "counts" => {}, "clean" => true, "directory" => nil)

      expect(audit_command.audit(run: "wr_2611010900abcd", json: true)).to eq(exit_code: 0)
      expect(JSON.parse(output.string)).to include("ok" => true, "clean" => true, "files" => [])
    end

    it "offers no next actions when clean" do
      allow(audit_reader).to receive(:read).and_return("files" => [], "without_evidence" => [], "counts" => {}, "clean" => true, "directory" => nil)

      audit_command.audit(run: "wr_2611010900abcd", json: true)

      expect(JSON.parse(output.string)["next_actions"]).to eq([])
    end

    it "offers the files and one attempts command per mismatched step, and a hint line in text" do
      rows = [row, row.merge("status" => "missing"), row.merge("step" => "build", "status" => "replaced"), row.merge("status" => "ok")]
      allow(audit_reader).to receive(:read).and_return("files" => rows, "without_evidence" => [], "counts" => {"changed" => 1, "missing" => 1, "replaced" => 1, "ok" => 1}, "clean" => false, "directory" => nil)

      expect(audit_command.audit(run: "wr_2611010900abcd", json: true)).to eq(exit_code: 1)

      expect(JSON.parse(output.string)["next_actions"]).to eq([
        {"action" => "workflow files", "args" => ["wr_2611010900abcd"], "needs" => [], "why" => "1 changed, 1 missing, 1 replaced; shows where the copies are"},
        {"action" => "workflow attempts", "args" => ["wr_2611010900abcd", "--attempt-of", "plan"], "needs" => [], "why" => "step plan: 1 changed, 1 missing"},
        {"action" => "workflow attempts", "args" => ["wr_2611010900abcd", "--attempt-of", "build"], "needs" => [], "why" => "step build: 1 replaced"}
      ])
      output.truncate(0)
      output.rewind
      audit_command.audit(run: "wr_2611010900abcd")
      expect(output.string).to include("See where the copies are: workspace workflow files wr_2611010900abcd")
    end

    it "says so for a run with no attempts, and refuses an unknown run" do
      allow(audit_reader).to receive(:read).and_return("files" => [], "without_evidence" => [], "counts" => {}, "clean" => true, "directory" => nil)

      audit_command.audit(run: "wr_2611010900abcd")

      expect(output.string).to include("No attempts recorded for wr_2611010900abcd.")
      expect { audit_command.audit(run: "wr_nope") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("unknown_run") }
    end
  end
  describe "#audit event errors" do
    around do |example|
      Dir.mktmpdir("wf-audit-ee") do |dir|
        @log = File.join(dir, "event-errors.log")
        @runs = File.join(dir, "runs")
        @archive = File.join(dir, "archive")
        example.run
      end
    end

    let(:real_store) { Workspace::WorkflowRunStore.new(dir: @runs, archive_dir: @archive, id_generator: -> { "wr_2611010900abcd" }, event_errors_path: @log) }
    let(:audit_reader) { instance_double(Workspace::WorkflowAudit) }
    let(:audit_command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: real_store, panes: panes, files: nil, run_files: nil, audit: audit_reader, process_tree: process_tree, lock_holder: lock_holder, output: output)
    end

    before do
      real_store.create("workflow" => "rpiv", "workspace" => "app", "state" => "running", "current" => "plan", "definition" => {"steps" => [{"id" => "plan"}]}, "steps" => {"plan" => {"attempts" => []}})
      allow(audit_reader).to receive(:read).and_return("files" => [], "without_evidence" => [], "counts" => {}, "clean" => true, "directory" => nil)
    end

    it "gives an empty event_errors and no text line when nothing was lost" do
      audit_command.audit(run: "wr_2611010900abcd", json: true)
      expect(JSON.parse(output.string)["event_errors"]).to eq("count" => 0, "entries" => [])
      output.truncate(0)
      output.rewind
      audit_command.audit(run: "wr_2611010900abcd")
      expect(output.string).not_to include("could not be written")
    end

    it "reports the run's lost lines in json and text, leaving clean and the exit code alone" do
      entry = {"ts" => "2026-11-01T09:00:00.000Z", "run_id" => "wr_2611010900abcd", "type" => "step_dispatched", "errno" => "ENOSPC", "message" => "No space left"}
      File.write(@log, [entry, entry.merge("run_id" => "wr_other")].map { |each| JSON.generate(each) + "\n" }.join)

      expect(audit_command.audit(run: "wr_2611010900abcd", json: true)).to eq(exit_code: 0)
      doc = JSON.parse(output.string)
      expect(doc).to include("clean" => true, "event_errors" => {"count" => 1, "entries" => [entry]})
      output.truncate(0)
      output.rewind
      expect(audit_command.audit(run: "wr_2611010900abcd")).to eq(exit_code: 0)
      expect(output.string).to include("1 history line could not be written")
    end
  end

  describe "#status --needs-me" do
    around do |example|
      Dir.mktmpdir("wf-needs-me") do |dir|
        @dir = dir
        example.run
      end
    end

    let(:now) { Time.utc(2026, 10, 4, 13, 0, 0) }
    let(:ids) { %w[wr_1 wr_2 wr_3 wr_4] }
    let(:store) do
      Workspace::WorkflowRunStore.new(dir: File.join(@dir, "runs"), archive_dir: File.join(@dir, "archive"), clock: -> { now }, id_generator: -> { ids.shift })
    end
    let(:status) do
      Workspace::WorkflowStatus.new(store: store, panes: instance_double(Workspace::WorkflowPanes, pane_of: "%5", alive?: true, daemon_running?: true),
        snapshot_client: instance_double(Workspace::AgentSnapshotClient, fetch: {"panes" => [{"pane_id" => "%5", "kind" => "claude", "state" => "working"}]}),
        ask_store_for: ->(_workspace) { instance_double(Workspace::AskStore, list: []) },
        gate_note: instance_double(Workspace::WorkflowGateNote, find: gate_file), clock: -> { now })
    end
    let(:gate_file) { nil }
    subject(:command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, needs_me: Workspace::WorkflowNeedsMe.new(clock: -> { now }),
        process_tree: process_tree, lock_holder: lock_holder, pid: 4242, clock: -> { now }, output: output)
    end
    let(:scope) { Workspace::StatusScope::Scope.new(kind: :needs_me) }

    def create(workspace: "app", reason: nil, state: "waiting", gate: nil, **rest)
      store.create({
        "workflow" => "flow", "title" => "Flow", "workspace" => workspace, "project" => "app", "worktree" => @dir, "task" => "t",
        "inputs" => {}, "state" => state, "created_at" => "2026-10-04T11:00:00Z", "started_at" => "2026-10-04T11:00:00Z", "ended_at" => nil,
        "current" => "plan", "pane" => "%5", "loops" => {}, "reason" => reason, "artifacts_dir" => "#{@dir}/wr",
        "definition" => {"steps" => [{"id" => "plan", "title" => "Plan", "timeout" => nil}]},
        "steps" => {"plan" => {"state" => "passed", "gate" => gate, "attempts" => [{"n" => 1, "started_at" => "2026-10-04T11:00:00Z"}]}}
      }.merge(rest))
    end

    def failed(code, since) = {"code" => "failed_check", "since" => since, "details" => {"step" => "plan", "code" => code, "attempt" => 1}}

    def lines = output.string.lines.map(&:chomp)

    it "prints a table of the runs waiting for you in every workspace, longest wait first, and skips the rest" do
      create(workspace: "web", reason: failed("test", "2026-10-04T12:22:00Z"))
      create(workspace: "api", reason: {"code" => "waiting_you", "since" => "2026-10-04T10:46:00Z", "details" => {"kind" => "dispatch", "step" => "plan", "error" => "x", "message" => "m"}})
      create(workspace: "lock", reason: {"code" => "waiting_lock", "since" => "2026-10-04T12:45:00Z", "details" => {"resource" => "r", "holder" => {"run_id" => "wr_9"}, "position" => 1, "total" => 1}})
      create(workspace: "busy", state: "running")

      command.status(scope: scope)

      expect(lines.first).to match(/\ARUN +WORKSPACE +STEP +WAITING +WHY +DO\z/)
      expect(lines[1]).to match(/\Awr_2 +api +plan +2h 14m +dispatch +workflow resume wr_2\z/)
      expect(lines[2]).to match(/\Awr_1 +web +plan +38m +failed_check \(test\) +workflow resume wr_1\z/)
      expect(lines.size).to eq(3)
    end

    it "shows - for a wait with no start, and the placeholder for a value the caller supplies" do
      create(reason: {"code" => "waiting_you", "since" => nil, "details" => {"kind" => "dispatch", "step" => "plan", "error" => "x", "message" => "m"}})
      command.status(scope: scope)
      expect(lines.last).to match(/\Awr_1 +app +plan +- +dispatch +workflow resume wr_1\z/)
    end

    it "says plainly that nothing needs you, and exits normally" do
      create(state: "running")
      command.status(scope: scope)
      expect(lines).to eq(["No workflow runs need you."])
    end

    it "prints the rows as a JSON document" do
      create(reason: failed("test", "2026-10-04T12:22:00Z"))
      command.status(scope: scope, json: true)

      body = JSON.parse(output.string)
      expect(body).to include("schema_version" => 1, "ok" => true, "generated_at" => "2026-10-04T13:00:00Z", "status" => "ok", "unreadable" => 0, "warnings" => [])
      expect(body["runs"].size).to eq(1)
      expect(body["runs"].first).to include("run" => "wr_1", "workspace" => "app", "step" => "plan", "code" => "failed_check", "detail" => "test",
        "waiting_seconds" => 2280, "next_action" => {"action" => "workflow resume", "args" => ["wr_1"], "needs" => []})
      expect(body["runs"].first.keys).to eq(%w[run workflow workspace step attempt code kind gate_file detail since waiting_seconds next_action actions])
    end

    it "prints an empty JSON list" do
      command.status(scope: scope, json: true)
      expect(JSON.parse(output.string)).to include("ok" => true, "runs" => [])
    end

    it "escapes control characters in agent-written fields" do
      create(workspace: "api", reason: failed("te\e[31mst", "2026-10-04T12:22:00Z"))
      command.status(scope: scope)
      expect(output.string).not_to include("\e")
      expect(output.string).to include('\e[31m')
    end

    it "narrows to one workspace" do
      create(workspace: "web", reason: failed("a", "2026-10-04T12:22:00Z"))
      create(workspace: "api", reason: failed("b", "2026-10-04T12:22:00Z"))
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :needs_me, workspace: "api"), json: true)
      expect(JSON.parse(output.string)["runs"].map { |row| row["workspace"] }).to eq(["api"])
    end

    it "leaves a finished run of a project out, without reading the archive" do
      create(workspace: "app", reason: failed("a", "2026-10-04T12:22:00Z"))
      create(workspace: "app", state: "completed", reason: failed("old", "2026-10-04T12:00:00Z"))
      project = Struct.new(:name, :members).new("app", [Struct.new(:workspace).new("app")])
      expect(store).not_to receive(:finished)
      command.status(scope: Workspace::StatusScope::Scope.new(kind: :needs_me, project: project), json: true)
      expect(JSON.parse(output.string)["runs"].map { |row| row["run"] }).to eq(["wr_1"])
    end

    it "names an unreadable run file in a warning and still lists the others" do
      create(reason: failed("a", "2026-10-04T12:22:00Z"))
      File.write(File.join(@dir, "runs", "wr_bad.json"), "{not json")
      command.status(scope: scope)
      expect(lines.first).to match(/\ARUN/)
      expect(lines.last).to match(/\AWarning: .*wr_bad/)
    end

    it "words the wait in seconds, minutes, hours and days" do
      {"2026-10-04T12:59:15Z" => "45s", "2026-10-04T12:57:55Z" => "2m", "2026-10-04T11:58:20Z" => "1h 1m", "2026-10-03T12:00:00Z" => "1d 1h"}.each do |since, text|
        output.truncate(0)
        output.rewind
        ids.replace(%w[wr_1])
        create(reason: failed("a", since))
        command.status(scope: scope)
        expect(lines.last).to match(/\Awr_1 +app +plan +#{text} +failed_check/)
        FileUtils.rm_rf(File.join(@dir, "runs"))
      end
    end

    it "writes a value the caller supplies as an upper-case placeholder" do
      create(reason: {"code" => "retry_backoff", "since" => "2026-10-04T12:59:00Z", "details" => {"step" => "plan"}}, backoff: {"blocked" => "pane_gone", "to" => "plan"})
      command.status(scope: scope)
      expect(lines.last).to match(/\Awr_1 +app +plan +1m +retry_backoff +workflow resume wr_1 --pane PANE\z/)
    end

    context "with a gate whose note was found" do
      let(:gate_file) { {"name" => "plan.md"} }

      it "shows a gate's note in WHY" do
        create(reason: {"code" => "waiting_you", "since" => "2026-10-04T12:59:00Z", "details" => {"kind" => "gate", "step" => "plan"}},
          gate: {"state" => "waiting"})
        command.status(scope: scope)
        expect(lines.last).to match(/\Awr_1 +app +plan +1m +gate \(plan\.md\) +workflow approve wr_1 --step plan --attempt 1\z/)
      end
    end

    it "words a repeat in WHY" do
      create(reason: {"code" => "failed_check", "since" => "2026-10-04T12:59:00Z",
                      "details" => {"step" => "plan", "cause" => "check", "code" => "check_failed", "repeated" => true,
                                    "repeated_attempts" => [{"attempt" => 1}, {"attempt" => 2}]}})
      command.status(scope: scope)
      expect(lines.last).to include("failed_check (check_failed): the same failure twice")
    end

    it "does not claim nothing is waiting when a run file could not be read, and exits 3" do
      FileUtils.mkdir_p(File.join(@dir, "runs"))
      File.write(File.join(@dir, "runs", "wr_bad.json"), "{not json")
      expect(command.status(scope: scope)).to eq(exit_code: 3)
      expect(lines.first).to eq("No readable workflow run needs you; 1 could not be read.")
    end

    it "counts a run file that is valid JSON of the wrong shape, text and JSON" do
      create(reason: failed("a", "2026-10-04T12:22:00Z"))
      File.write(File.join(@dir, "runs", "wr_odd.json"), JSON.generate("id" => "wr_odd", "state" => "running", "current" => "plan", "steps" => {}))

      expect(command.status(scope: scope)).to eq(exit_code: 3)
      expect(lines.first).to match(/\ARUN/)
      expect(lines.grep(/\AWarning: .*wr_odd/)).not_to be_empty

      output.truncate(0)
      output.rewind
      expect(command.status(scope: scope, json: true)).to eq(exit_code: 3)
      expect(JSON.parse(output.string)).to include("status" => "partial", "unreadable" => 1)
      expect(JSON.parse(output.string)["runs"].size).to eq(1)
    end

    it "prints - for a lock wait that offers only cancel" do
      create(reason: {"code" => "waiting_lock", "since" => "2026-10-04T12:00:00Z", "details" => {"resource" => nil, "holder" => {}, "position" => 1, "total" => 1}})
      command.status(scope: scope)
      expect(lines.last).to match(/\Awr_1 +app +plan +1h 0m +waiting_lock +-\z/)
    end

    it "says status partial in the JSON of an incomplete list" do
      FileUtils.mkdir_p(File.join(@dir, "runs"))
      File.write(File.join(@dir, "runs", "wr_bad.json"), "{not json")
      expect(command.status(scope: scope, json: true)).to eq(exit_code: 3)
      expect(JSON.parse(output.string)).to include("status" => "partial", "unreadable" => 1, "runs" => [])
    end

    it "exits 0 for a complete list" do
      expect(command.status(scope: scope)).to eq(exit_code: 0)
    end

    it "reads a run stored without reasons history or sweep marks" do
      create(reason: failed("a", "2026-10-04T12:22:00Z"))
      edit_run(store, "wr_1") { |run| run.delete("sweep") && run.delete("reasons") }
      command.status(scope: scope)
      expect(lines.size).to eq(2)
    end
  end

  describe "#uninstall" do
    let(:uninstall_output) { StringIO.new }
    let(:source_installer) { instance_double(Workspace::WorkflowSourceInstaller) }
    subject(:command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, workspace_facts: nil, store: store, panes: panes, files: nil, run_files: nil,
        process_tree: process_tree, lock_holder: lock_holder, pid: 4242,
        clock: -> { Time.utc(2026, 10, 4, 13, 0, 0) }, output: uninstall_output, source_installer: source_installer)
    end

    def row(index, source, kind, outcome)
      {"index" => index, "source" => source, "kind" => kind, "path" => "/cache/#{index}", "outcome" => outcome}
    end

    def stub_uninstall(rows, unreadable: false)
      allow(source_installer).to receive(:uninstall).with(dry_run: false)
        .and_return({"sources" => rows, "removed" => rows.count { |r| r["outcome"] == "removed" }, "unreadable" => unreadable})
    end

    it "asks first and returns nil, with Cancelled. printed, when declined" do
      allow(Workspace::Prompt).to receive(:ask).and_return("n")

      expect(command.uninstall).to be_nil
      expect(uninstall_output.string).to include("Cancelled.")
    end

    it "reports an unreadable workflows.sources as outcome failed, with the reason naming it" do
      stub_uninstall([], unreadable: true)

      row = command.uninstall(yes: true)
      expect(row["outcome"]).to eq("failed")
      expect(row["reason"]).to eq("workflows_sources_unreadable")
      expect(uninstall_output.string).to include("can't be read")
    end

    it "counts only GitHub sources as the source caches in the report" do
      stub_uninstall([row(1, "acme/widgets/wf", "github", "removed"), row(2, "/tmp/defs", "local", "local"), row(3, "no/owner", "invalid", "invalid")])

      row = command.uninstall(yes: true)

      expect(row["outcome"]).to eq("uninstalled")
      expect(uninstall_output.string).to include("Removed 1 of 1 source caches")
    end

    it "reports a cache that could not be deleted as outcome failed" do
      stub_uninstall([row(1, "acme/widgets/wf", "github", "failed")])

      row = command.uninstall(yes: true)

      expect(row["outcome"]).to eq("failed")
      expect(row["reason"]).to eq("cache_not_removed")
      expect(uninstall_output.string).to include("could not be removed")
    end
  end

  describe "#trace" do
    let(:run_hash) do
      {"id" => "wr_t", "workflow" => "flow", "workspace" => "app", "state" => "passed", "started_at" => "2026-11-01T09:00:00Z", "ended_at" => "2026-11-01T09:30:00Z",
       "definition" => {"steps" => [{"id" => "plan"}]},
       "steps" => {"plan" => {"state" => "passed", "attempts" => [{"n" => 1, "started_at" => "2026-11-01T09:00:00Z", "ended_at" => "2026-11-01T09:10:00Z", "outcome" => "passed", "usage" => {"input_tokens" => 20000, "output_tokens" => 0}}]}}}
    end
    let(:events) do
      [{"n" => 1, "ts" => "2026-11-01T09:00:00Z", "type" => "run_started", "from_state" => "pending", "to_state" => "running"},
        {"n" => 2, "ts" => "2026-11-01T09:10:00Z", "type" => "step_passed", "step" => "plan", "attempt" => 1, "from_state" => "running", "to_state" => "passed", "actor" => "engine"}]
    end
    let(:page) { {"events" => events, "truncated" => false, "next_since" => 2, "warnings" => []} }
    let(:downtime) { instance_double(Workspace::WorkflowDowntime, spans: []) }
    let(:trace_command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
        trace: Workspace::WorkflowTrace.new, downtime: downtime, process_tree: process_tree, lock_holder: lock_holder,
        clock: -> { Time.utc(2026, 11, 1, 10, 0, 0) }, output: output)
    end

    before do
      allow(store).to receive(:run).with("wr_t").and_return(Workspace::WorkflowRun.from_h(run_hash))
      allow(store).to receive(:events).and_return(page)
      allow(store).to receive(:event_errors).with("wr_t").and_return([])
      allow(store).to receive(:evidence_pruned_at).with("wr_t").and_return(nil)
    end

    it "warns that the evidence was pruned, in text and json, and changes nothing else" do
      trace_command.trace(run: "wr_t", json: true)
      plain = JSON.parse(output.string)
      output.truncate(0)
      output.rewind
      allow(store).to receive(:evidence_pruned_at).with("wr_t").and_return("2026-12-01T00:00:00Z")

      trace_command.trace(run: "wr_t", json: true)
      pruned = JSON.parse(output.string)
      output.truncate(0)
      output.rewind
      trace_command.trace(run: "wr_t")

      expect(plain["warnings"].map { |each| each["code"] }).not_to include("evidence_pruned")
      expect(pruned["warnings"].map { |each| each["code"] }).to include("evidence_pruned")
      expect(pruned.slice("transitions", "spans", "totals")).to eq(plain.slice("transitions", "spans", "totals"))
      expect(output.string).to include("Warning: The run's evidence was pruned at 2026-12-01T00:00:00Z; workflows.archive.keep_evidence sets how many runs keep theirs.")
    end

    it "prints a line per row, then the totals" do
      trace_command.trace(run: "wr_t")
      expect(output.string).to include("09:10:00  plan#1 running -> passed  actor=engine  20k tok").and include("Totals").and include("attempts: 1")
    end

    it "starts with a header naming the run, its workflow and state, and saying times are UTC" do
      trace_command.trace(run: "wr_t")
      expect(output.string.lines.first.chomp).to eq("Run wr_t  workflow flow  state passed  (times are UTC)")
    end

    context "with a long gate, a lost event and a control character in the actor" do
      let(:events) do
        [{"n" => 1, "ts" => "2026-11-01T09:00:00Z", "type" => "run_started", "from_state" => "pending", "to_state" => "running"},
          {"n" => 2, "ts" => "2026-11-01T09:12:00Z", "type" => "gate_waiting", "step" => "plan", "attempt" => 1, "from_state" => "running", "to_state" => "waiting"},
          {"n" => 3, "ts" => "2026-11-01T09:20:00Z", "type" => "gate_approved", "step" => "plan", "attempt" => 1, "from_state" => "waiting", "to_state" => "running", "actor" => "bad\e[31mname"}]
      end
      let(:page) { {"events" => events, "truncated" => false, "next_since" => 3, "warnings" => ["bad line"]} }

      it "prints a waited line for the gate in text mode" do
        trace_command.trace(run: "wr_t")
        expect(output.string).to include("waited 480s (gate)")
      end

      it "escapes the control character in text mode" do
        trace_command.trace(run: "wr_t")
        expect(output.string).not_to include("\e")
        expect(output.string).to include("bad")
      end

      it "prints the warning lines in text mode" do
        trace_command.trace(run: "wr_t")
        expect(output.string).to include("Warning: bad line")
      end

      it "prints the warning lines in table mode" do
        trace_command.trace(run: "wr_t", table: true)
        expect(output.string).to include("Warning: bad line")
      end
    end

    it "prints a grid with --table" do
      trace_command.trace(run: "wr_t", table: true)
      lines = output.string.lines.map(&:split)
      expect(lines[0]).to eq(%w[N TS KIND STEP#ATTEMPT FROM TO ACTOR VIA CAUSE REASON DURATION TOKENS])
      expect(lines[2]).to eq(%w[2 2026-11-01T09:10:00Z transition plan#1 running passed engine - - - - 20k])
    end

    it "prints the document with --json" do
      trace_command.trace(run: "wr_t", json: true)
      doc = JSON.parse(output.string)
      expect(doc).to include("ok" => true, "run" => "wr_t", "warnings" => [])
      expect(doc.keys).to include("schema_version", "trace_id", "transitions", "spans", "totals")
      expect(doc["trace_id"]).to eq(Workspace::WorkflowTrace.new.read(run_hash, events, now: Time.utc(2026, 11, 1, 10))[:trace_id])
      expect(output.string.lines.size).to eq(1)
      expect(doc["transitions"].map { |row| row["n"] }).to eq([1, 2])
    end

    it "pages events while the history is truncated" do
      allow(store).to receive(:events).with("wr_t", since: 0).and_return({"events" => [events[0]], "truncated" => true, "next_since" => 1, "warnings" => ["bad line"]})
      allow(store).to receive(:events).with("wr_t", since: 1).and_return({"events" => [events[1]], "truncated" => false, "next_since" => 2, "warnings" => []})
      trace_command.trace(run: "wr_t", json: true)
      doc = JSON.parse(output.string)
      expect(doc["transitions"].size).to eq(2)
      expect(doc["warnings"].map { |warning| warning["code"] }).to eq(["event_line_skipped"])
    end

    it "stops when the cursor does not advance" do
      allow(store).to receive(:events).and_return({"events" => [events[0]], "truncated" => true, "next_since" => 0, "warnings" => []})
      trace_command.trace(run: "wr_t", json: true)
      expect(store).to have_received(:events).once
    end

    it "passes the downtime spans and event errors on" do
      allow(downtime).to receive(:spans).and_return([{"since" => "2026-11-01T09:12:00Z", "until" => "2026-11-01T09:20:00Z"}])
      allow(store).to receive(:event_errors).with("wr_t").and_return([{"type" => "step_passed"}])
      trace_command.trace(run: "wr_t", json: true)
      doc = JSON.parse(output.string)
      expect(doc["spans"].map { |span| span["kind"] }).to include("downtime")
      expect(doc["warnings"].map { |warning| warning["code"] }).to eq(["events_lost"])
    end

    it "raises unknown_run for a run that is not there" do
      allow(store).to receive(:run).with("nope").and_raise(Workspace::Error.new("no run", code: "unknown_run"))
      expect { trace_command.trace(run: "nope") }.to raise_error(Workspace::Error) { |error| expect(error.code).to eq("unknown_run") }
    end

    it "reads the clock once" do
      calls = 0
      tick = lambda do
        calls += 1
        Time.utc(2026, 11, 1, 10, 0, 0)
      end
      counted = described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
        trace: Workspace::WorkflowTrace.new, downtime: downtime, process_tree: process_tree, lock_holder: lock_holder,
        clock: tick, output: output)
      counted.trace(run: "wr_t")
      expect(calls).to eq(1)
    end

    it "refuses when no trace reader was wired" do
      expect { command.trace(run: "wr_t") }.to raise_error(Workspace::Error, /no trace reader/)
    end
  end

  describe "#insights" do
    let(:effects) do
      {"definition" => {"by" => "definition", "warning" => "Compare shows a direction, it proves nothing.",
                        "groups" => [{"key" => "abcdef1234", "sha" => "abcdef1234", "pass_first_percent" => 50, "resumes_per_run" => 1.0, "run_ids" => %w[wr_2 wr_1]}]}}
    end
    let(:result) do
      {"runs" => 4, "stored" => 9, "unreadable" => 0, "undated" => 0, "enough" => true,
       "hot_steps" => [{"step" => "pl\e[31man", "attempts" => 6, "median_seconds" => 90, "tokens" => {"mean" => 1500, "runs_counted" => 2, "runs_uncounted" => 0},
                        "retry_run_ids" => %w[wr_4 wr_2], "resume_run_ids" => ["wr_3"], "token_run_ids" => %w[wr_4 wr_2]},
         {"step" => "quiet", "attempts" => 1, "median_seconds" => nil, "tokens" => {"mean" => nil}, "retry_run_ids" => [], "resume_run_ids" => [], "token_run_ids" => []}],
       "themes" => [{"step" => "plan", "reviewer" => "rev\e[2Jiewer", "verdict" => "reject", "problem" => nil, "count" => 4, "run_ids" => %w[wr_4 wr_3 wr_2]}],
       "observations" => [{"step" => "plan", "reviewer" => "other", "verdict" => nil, "problem" => "wrong_revision", "count" => 1, "run_ids" => ["wr_1"]}],
       "failures" => [{"step" => "verify", "code" => "bad\ecode", "count" => 2, "run_ids" => %w[wr_4 wr_1]}],
       "holds" => [{"step" => "verify", "code" => "budget_spent", "count" => 1, "run_ids" => ["wr_3"]}],
       "effects" => effects}
    end
    let(:reader) { instance_double(Workspace::WorkflowInsights) }
    let(:insights_command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil,
        process_tree: process_tree, lock_holder: lock_holder, insights: reader, clock: -> { Time.utc(2026, 10, 4, 13, 0, 0) }, output: output)
    end

    before { allow(reader).to receive(:read).and_return(result) }

    it "prints the header with runs read, runs stored and the store note" do
      insights_command.insights(workflow: "flow", runs: 20)
      expect(output.string.lines.first).to eq("Insights for flow: 4 runs read, of 9 matching runs stored. The store as a whole keeps only the newest finished runs (`workflows.archive.keep_runs`), so older ones are gone.\n")
    end

    it "prints one line when runs had their evidence pruned, and none otherwise" do
      insights_command.insights(workflow: "flow", runs: 20)
      expect(output.string).not_to include("evidence pruned")
      output.truncate(0)
      output.rewind

      allow(reader).to receive(:read).and_return(result.merge("evidence_pruned" => 2))
      insights_command.insights(workflow: "flow", runs: 20)

      expect(output.string).to include("2 of these runs had their evidence pruned; workflows.archive.keep_evidence sets how many runs keep theirs.")
    end

    it "passes the run count, window and scope filter to the reader" do
      insights_command.insights(workflow: "flow", runs: 7, last: 3600, last_text: "1h")
      expect(reader).to have_received(:read).with(workflow: "flow", runs: 7, last: 3600, include: nil)
      expect(output.string).to include("(in the last 1h)")
    end

    it "lists run ids for every figure and prints the compare warning verbatim" do
      insights_command.insights(workflow: "flow", runs: 20)
      text = output.string
      expect(text).to include("retried in 2 runs: wr_4, wr_2", "resumed in 1 run: wr_3", "recorded in 2 runs: wr_4, wr_2")
      expect(text).to include("4 times in 3 runs: wr_4, wr_3, wr_2", "Single observations:", "problem wrong_revision, 1 time in 1 run: wr_1")
      expect(text).to include("2 times in 2 runs: wr_4, wr_1", "budget_spent: 1 time in 1 run: wr_3", "abcdef12: 50% first try, 1.0 resumes/run (2 runs: wr_2, wr_1)")
      expect(text).to include("Compare shows a direction, it proves nothing.\n")
      expect(text).not_to include("quiet")
    end

    it "escapes step ids, reviewer names and codes" do
      insights_command.insights(workflow: "flow", runs: 20)
      expect(output.string).not_to include("\e")
      expect(output.string).to include(Workspace::TerminalText.escape("pl\e[31man"), Workspace::TerminalText.escape("rev\e[2Jiewer"), Workspace::TerminalText.escape("bad\ecode"))
    end

    it "prints not enough runs in place of the ranked sections, keeping header and warning" do
      allow(reader).to receive(:read).and_return(result.merge("runs" => 2, "enough" => false))
      insights_command.insights(workflow: "flow", runs: 20)
      text = output.string
      expect(text).to include("Insights for flow: 2 runs read", "Not enough runs (2; insights needs 3).", "Compare shows a direction")
      expect(text).not_to include("Hot steps", "Recurring rejections", "Failures")
      expect(text).to include("More runs are stored (9); raise --limit to read them.")
    end

    it "gives no more-runs hint when every stored run was read" do
      allow(reader).to receive(:read).and_return(result.merge("runs" => 2, "stored" => 2, "enough" => false))
      insights_command.insights(workflow: "flow", runs: 20)
      expect(output.string).to include("Not enough runs (2; insights needs 3).")
      expect(output.string).not_to include("More runs are stored")
    end

    it "says the read count reflects the window when --last is given" do
      insights_command.insights(workflow: "flow", runs: 20, last: 3600, last_text: "1h")
      expect(output.string.lines.first).to start_with("Insights for flow: 4 runs read (in the last 1h), of 9 matching runs stored.")
    end

    it "prints resumes by actor, one line each, reboot recovery spelled out" do
      rows = [{"actor" => "person", "count" => 2, "run_ids" => %w[wr_2 wr_1]}, {"actor" => "agent", "count" => 1, "run_ids" => %w[wr_2]},
        {"actor" => "reboot_recovery", "count" => 3, "run_ids" => %w[wr_1]}, {"actor" => "da\e[2Jemon", "count" => 1, "run_ids" => %w[wr_3]}]
      allow(reader).to receive(:read).and_return(result.merge("resumes_by_actor" => rows))
      insights_command.insights(workflow: "flow", runs: 20)
      text = output.string
      expect(text).to include("Resumes by actor:\n  person: 2 resumes in 2 runs: wr_2, wr_1\n  agent: 1 resume in 1 run: wr_2\n  reboot recovery: 3 resumes in 1 run: wr_1\n")
      expect(text).not_to include("\e")
    end

    it "prints no resumes section when nothing was resumed" do
      insights_command.insights(workflow: "flow", runs: 20)
      expect(output.string).not_to include("Resumes by actor")
    end

    it "names the effects section by what it shows" do
      insights_command.insights(workflow: "flow", runs: 20)
      expect(output.string).to include("Effects of definition and pack changes:")
    end

    it "says 1 run read, not 1 runs" do
      allow(reader).to receive(:read).and_return(result.merge("runs" => 1, "enough" => false))
      insights_command.insights(workflow: "flow", runs: 20)
      expect(output.string.lines.first).to include("1 run read")
    end

    it "says there are no runs when none are stored" do
      allow(reader).to receive(:read).and_return(result.merge("runs" => 0, "stored" => 0, "enough" => false, "effects" => {}))
      expect(insights_command.insights(workflow: "flow", runs: 20)).to eq(exit_code: 0)
      expect(output.string).to include("No runs of flow.")
    end

    it "warns that unreadable files count the whole store and exits 3" do
      allow(reader).to receive(:read).and_return(result.merge("unreadable" => 2))
      expect(insights_command.insights(workflow: "flow", runs: 20)).to eq(exit_code: 3)
      expect(output.string).to include("2 run files in the store (the whole store, not only these runs) could not be read")
    end

    it "prints a JSON document with the sections and next actions" do
      expect(insights_command.insights(workflow: "flow", runs: 20, json: true)).to eq(exit_code: 0)
      expect(json).to include("ok" => true, "workflow" => "flow", "status" => "ok", "runs" => 4, "stored" => 9, "enough" => true)
      expect(json.keys).to include("last", "since", "workspace", "project", "hot_steps", "themes", "observations", "failures", "holds", "effects", "next_actions")
      expect(json["next_actions"].map { |each| [each["action"], each["args"]] }).to eq(
        [["workflow stats", ["flow"]], ["workflow compare", ["flow", "--by", "definition"]], ["workflow trace", ["wr_4"]]]
      )
    end

    it "carries --last and workspace scope into the stats and compare actions" do
      scope = Workspace::StatusScope::Scope.new(kind: :workspace, workspace: "ws1")
      allow(status).to receive(:in_project)
      insights_command.insights(workflow: "flow", runs: 20, last: 3600, last_text: "1h", scope: scope, json: true)
      expect(json["next_actions"].first(2).map { |each| each["args"] }).to eq(
        [%w[flow --last 1h --name ws1], %w[flow --by definition --last 1h --name ws1]]
      )
      expect(json["next_actions"].first(2).map { |each| each["why"] }).to all(include("every matching run, not only the --limit newest"))
    end

    it "carries project scope into the actions" do
      project = Struct.new(:name).new("proj")
      scope = Workspace::StatusScope::Scope.new(kind: :project, project: project)
      allow(status).to receive(:in_project?).and_return(true)
      insights_command.insights(workflow: "flow", runs: 20, scope: scope, json: true)
      expect(json["next_actions"].first["args"]).to eq(%w[flow --project proj])
    end

    it "traces a resumed-only hot step, then falls back to the first theme" do
      hot = result["hot_steps"].first.merge("retry_run_ids" => [])
      allow(reader).to receive(:read).and_return(result.merge("hot_steps" => [hot]))
      insights_command.insights(workflow: "flow", runs: 20, json: true)
      expect(json["next_actions"].last["args"]).to eq(["wr_3"])
    end

    it "traces the first theme when no hot step retried or resumed" do
      allow(reader).to receive(:read).and_return(result.merge("hot_steps" => []))
      insights_command.insights(workflow: "flow", runs: 20, json: true)
      expect(json["next_actions"].last["args"]).to eq(["wr_4"])
    end

    it "reports partial status in JSON" do
      allow(reader).to receive(:read).and_return(result.merge("unreadable" => 1))
      expect(insights_command.insights(workflow: "flow", runs: 20, json: true)).to eq(exit_code: 3)
      expect(json["status"]).to eq("partial")
    end

    it "offers no trace action when there are not enough runs" do
      allow(reader).to receive(:read).and_return(result.merge("enough" => false))
      insights_command.insights(workflow: "flow", runs: 20, json: true)
      expect(json["next_actions"].map { |each| each["action"] }).to eq(["workflow stats", "workflow compare"])
    end

    it "refuses when no insights reader was wired" do
      expect { command.insights(workflow: "flow", runs: 20) }.to raise_error(Workspace::Error, /no insights reader/)
    end
  end

  describe "#default_run" do
    def run(id, workspace, created_at, state: "running")
      Workspace::WorkflowRun.from_h({"id" => id, "workflow" => "flow", "workspace" => workspace, "state" => state, "created_at" => created_at})
    end

    let(:going) { [] }

    before do
      allow(panes).to receive(:bound_on).and_return(nil)
      allow(store).to receive(:going).and_return(going)
    end

    it "returns the author-bound run's id whatever author_only asks" do
      allow(panes).to receive(:bound_on).with("%5").and_return({run_id: "wr_1", role: "author"})

      expect(command.default_run(caller_pane: "%5", workspace: "app", author_only: true)).to eq("wr_1")
      expect(command.default_run(caller_pane: "%5", workspace: "app", author_only: false)).to eq("wr_1")
    end

    it "returns a reviewer-bound run's id for a read verb" do
      allow(panes).to receive(:bound_on).with("%9").and_return({run_id: "wr_1", role: "reviewer"})
      going << run("wr_2", "app", "2026-11-17T10:00:00Z")

      expect(command.default_run(caller_pane: "%9", workspace: "app", author_only: false)).to eq("wr_1")
      expect(store).not_to have_received(:going)
    end

    it "resolves nothing for a mutating verb on a review pane, not even the going-run fallback" do
      allow(panes).to receive(:bound_on).with("%9").and_return({run_id: "wr_1", role: "reviewer"})
      going << run("wr_1", "app", "2026-11-17T10:00:00Z")

      expect(command.default_run(caller_pane: "%9", workspace: "app", author_only: true)).to be_nil
      expect(store).not_to have_received(:going)
    end

    it "returns the single going run on the workspace for an unbound pane" do
      going << run("wr_1", "app", "2026-11-17T10:00:00Z")

      expect(command.default_run(caller_pane: nil, workspace: "app", author_only: true)).to eq("wr_1")
    end

    it "ignores going runs on other workspaces" do
      going << run("wr_2", "other", "2026-11-17T10:00:00Z")

      expect(command.default_run(caller_pane: nil, workspace: "app", author_only: true)).to be_nil
    end

    it "returns nil when no pane is bound, no run is going, or no workspace resolves" do
      expect(command.default_run(caller_pane: "", workspace: "app", author_only: true)).to be_nil
      expect(command.default_run(caller_pane: nil, workspace: "app", author_only: true)).to be_nil
      going << run("wr_1", "app", "2026-11-17T10:00:00Z")
      expect(command.default_run(caller_pane: nil, workspace: nil, author_only: true)).to be_nil
    end

    it "refuses to pick between several going runs with ambiguous_run, newest first" do
      going << run("wr_old", "app", "2026-11-17T09:00:00Z") << run("wr_new", "app", "2026-11-17T10:00:00Z")

      expect { command.default_run(caller_pane: nil, workspace: "app", author_only: true) }
        .to raise_error(Workspace::Error, /Several workflow runs are going in workspace app: wr_new, wr_old/) do |error|
        expect(error.code).to eq("ambiguous_run")
        expect(error.details["runs"].map { |each| each["id"] }).to eq(%w[wr_new wr_old])
        expect(error.details["runs"].first).to include("workflow" => "flow", "state" => "running", "created_at" => "2026-11-17T10:00:00Z")
        expect(error.details["workspace"]).to eq("app")
      end
    end

    it "returns a bound run's id even when it has finished" do
      allow(panes).to receive(:bound_on).with("%5").and_return({run_id: "wr_done", role: "author"})

      expect(command.default_run(caller_pane: "%5", workspace: "app", author_only: true)).to eq("wr_done")
    end
  end

  describe "#default_workflow" do
    it "gives the resolved run's workflow id" do
      allow(panes).to receive(:bound_on).and_return(nil)
      allow(store).to receive(:going).and_return([Workspace::WorkflowRun.from_h({"id" => "wr_1", "workflow" => "flow", "workspace" => "app", "state" => "running"})])
      allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h({"id" => "wr_1", "workflow" => "flow"}))

      expect(command.default_workflow(caller_pane: nil, workspace: "app")).to eq("flow")
    end

    it "is nil when no run resolves" do
      allow(panes).to receive(:bound_on).and_return(nil)
      allow(store).to receive(:going).and_return([])

      expect(command.default_workflow(caller_pane: nil, workspace: "app")).to be_nil
    end

    it "raises ambiguous_run when several going runs sit on the workspace" do
      allow(panes).to receive(:bound_on).and_return(nil)
      allow(store).to receive(:going).and_return([
        Workspace::WorkflowRun.from_h({"id" => "wr_old", "workflow" => "flow", "workspace" => "app", "created_at" => "2026-11-17T09:00:00Z"}),
        Workspace::WorkflowRun.from_h({"id" => "wr_new", "workflow" => "flow", "workspace" => "app", "created_at" => "2026-11-17T10:00:00Z"})
      ])

      expect { command.default_workflow(caller_pane: nil, workspace: "app") }.to raise_error(Workspace::Error) { |error|
        expect(error.code).to eq("ambiguous_run")
      }
    end

    it "raises unknown_run when the bound run is no longer stored" do
      allow(panes).to receive(:bound_on).with("%5").and_return({run_id: "wr_gone", role: "author"})
      allow(store).to receive(:run).with("wr_gone").and_raise(Workspace::Error.new("No workflow run has that id.", code: "unknown_run"))

      expect { command.default_workflow(caller_pane: "%5", workspace: "app") }.to raise_error(Workspace::Error) { |error|
        expect(error.code).to eq("unknown_run")
      }
    end
  end

  describe "#workflow_of_run" do
    it "gives the run's workflow field" do
      allow(store).to receive(:run).with("wr_1").and_return(Workspace::WorkflowRun.from_h({"id" => "wr_1", "workflow" => "flow"}))

      expect(command.workflow_of_run("wr_1")).to eq("flow")
    end

    it "raises unknown_run when no run is stored under the id" do
      allow(store).to receive(:run).with("wr_gone").and_raise(Workspace::Error.new("No workflow run has that id.", code: "unknown_run"))

      expect { command.workflow_of_run("wr_gone") }.to raise_error(Workspace::Error) { |error|
        expect(error.code).to eq("unknown_run")
      }
    end
  end

  describe "a workflow that imports a library step" do
    let(:input) { StringIO.new }
    let(:error_output) { StringIO.new }
    let(:dir) { Dir.mktmpdir }
    let(:global_dir) { File.join(dir, "home", ".config", "workspace", "workflows") }
    let(:builtin_dir) { File.join(dir, "lib", "workflows") }
    let(:config) { instance_double(Workspace::Config, workflows_dir: global_dir, builtin_workflows_dir: builtin_dir, workspace_projects_dir: File.join(File.dirname(global_dir), "no-projects"), project_workflows_dir: nil) }
    let(:real_catalog) { Workspace::WorkflowCatalog.new(config: config) }
    let(:files) { Workspace::WorkflowFiles.new(config: config, catalog: real_catalog) }
    let(:lint) { instance_double(Workspace::WorkflowLint, call: {"warnings" => [], "not_checked" => []}) }
    let(:draft) { "title: Flow\nsteps:\n  look:\n    import: research\n" }
    let(:target) { File.join(global_dir, "flow.yml") }
    subject(:command) do
      described_class.new(lint: lint, catalog: real_catalog, files: files, engine: engine, status: status, store: store, panes: panes, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output, input: input, error_output: error_output)
    end

    before do
      FileUtils.mkdir_p([File.join(global_dir, "steps"), builtin_dir])
      File.write(File.join(global_dir, "steps", "research.yml"), "steps:\n  research:\n    prompt: Research it.\n    gate: approve\n")
    end

    after { FileUtils.remove_entry(dir) }

    def draft_file
      File.join(dir, "draft.yml").tap { |path| File.write(path, draft) }
    end

    it "validates from stdin, resolving the import through the catalog" do
      input.string = draft

      command.validate(path: "-", json: true)

      expect(json["workflow"]["steps"].map { |step| [step["id"], step["prompt"]] }).to eq([["look", "Research it."]])
    end

    it "validates from stdin, resolving a PATH#NAME import relative to the current directory" do
      FileUtils.mkdir_p(File.join(dir, "here", "lib"))
      File.write(File.join(dir, "here", "lib", "mine.yml"), "steps:\n  mine:\n    prompt: From here.\n")
      input.string = "title: Flow\nsteps:\n  look:\n    import: ./lib/mine.yml#mine\n"

      Dir.chdir(File.join(dir, "here")) { command.validate(path: "-", json: true) }

      expect(json["workflow"]["steps"].map { |step| [step["id"], step["prompt"]] }).to eq([["look", "From here."]])
    end

    it "validates a file by path" do
      command.validate(path: draft_file, json: true)

      expect(json["workflow"]["steps"].map { |step| [step["id"], step["prompt"]] }).to eq([["look", "Research it."]])
    end

    it "is refused by add when the library has no such step" do
      File.write(File.join(dir, "draft.yml"), draft.sub("research", "missing"))

      expect { command.add(id: "flow", path: File.join(dir, "draft.yml")) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
    end

    it "is refused by update when the library has no such step" do
      old = "title: Old\nsteps:\n  plan:\n    prompt: Old.\n"
      File.write(target, old)
      File.write(File.join(dir, "draft.yml"), draft.sub("research", "missing"))

      expect { command.update(id: "flow", path: File.join(dir, "draft.yml"), if_sha256: Digest::SHA256.hexdigest(old)) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("invalid_workflow") }
    end

    it "is shown with its source" do
      File.write(target, draft)

      command.show(id: "flow", json: true, source: true)

      expect(json["workflow"]).to include("problems" => [])
      expect(json["workflow"]["steps"].map { |step| [step["id"], step["prompt"]] }).to eq([["look", "Research it."]])
    end

    context "naming where each import came from" do
      let(:library) { File.join(global_dir, "steps", "research.yml") }
      let(:shadowed) { File.join(builtin_dir, "steps", "research.yml") }
      let(:host) { "title: Flow\nsteps:\n  look:\n    import: research\n    prompt: Look.\n    produces: [notes.md]\n" }
      let(:entry) do
        {"step" => "look", "import" => "research", "layer" => "global", "path" => library,
         "overrides" => ["prompt", "produces"], "removes" => ["prompt_file"], "shadows" => [shadowed], "sha256" => a_string_matching(/\A\h{64}\z/), "reviewers" => [], "reviewer_overrides" => []}
      end

      before do
        FileUtils.mkdir_p(File.dirname(shadowed))
        File.write(shadowed, "steps:\n  research:\n    prompt: Builtin research.\n")
        File.write(library, "steps:\n  research:\n    prompt_file: research.md\n    produces: [notes.md, sources.md]\n    gate: approve\n")
        File.write(target, host)
      end

      it "show --json carries an imports array and leaves the rest of the document as it was" do
        command.show(id: "flow", json: true)

        expect(json["workflow"]["imports"]).to match([entry])
        expect(json["workflow"]).to include("id" => "flow", "source" => "global", "path" => target)
      end

      it "show prints an Imports block with the overrides, the removed prompt_file and the shadowed file" do
        command.show(id: "flow")

        expect(output.string).to include("Imports:\n  look: research (global, #{library})\n    overrides: prompt, produces\n    removes: prompt_file\n    shadows: #{shadowed}\n")
      end

      it "validate --json carries the imports and the dropped-value note among the warnings" do
        command.validate(path: target, json: true)

        expect(json["workflow"]["imports"]).to match([entry])
        expect(json["warnings"]).to include(include("code" => "import_dropped", "step" => "look", "message" => include("drops sources.md")))
      end

      it "validate prints the Imports block and the dropped-value warning, and still succeeds" do
        expect { command.validate(path: target) }.not_to raise_error

        expect(output.string).to start_with("flow: valid (1 steps), in the global definitions\nImports:\n  look: research (global, #{library})\n")
        expect(output.string).to include("warning: step look: produces replaces the produces of imported step research whole and drops sources.md")
      end

      context "when the imported step names reviewers" do
        let(:library) { File.join(global_dir, "steps", "verify.yml") }

        before do
          File.write(library, "reviewers:\n  skeptic:\n    prompt: Doubt it.\n  tidy:\n    prompt: Tidy.\nsteps:\n  verify:\n    prompt: Run.\n    produces: [v.md]\n    review: [skeptic, tidy]\n")
          File.write(target, "title: Flow\nreviewers:\n  tidy:\n    prompt: Mine.\nsteps:\n  check:\n    import: verify\n")
        end

        it "show prints the reviewers brought in and the ones the host overrides" do
          command.show(id: "flow")

          expect(output.string).to include("  check: verify (global, #{library})\n    reviewers: skeptic\n    reviewer overrides: tidy\n")
        end

        it "validate prints the reviewers brought in and the ones the host overrides" do
          command.validate(path: target)

          expect(output.string).to include("  check: verify (global, #{library})\n    reviewers: skeptic\n    reviewer overrides: tidy\n")
        end

        it "show --json carries both lists" do
          command.show(id: "flow", json: true)

          expect(json["workflow"]["imports"][0]).to include("reviewers" => ["skeptic"], "reviewer_overrides" => ["tidy"])
        end
      end

      it "prints no reviewer lines for an import with none" do
        command.show(id: "flow")

        expect(output.string).not_to include("reviewers:")
        expect(output.string).not_to include("reviewer overrides:")
      end

      it "a definition with no import has no imports field and no Imports block" do
        File.write(target, "title: Flow\nsteps:\n  look:\n    prompt: Look.\n    gate: approve\n")

        command.show(id: "flow", json: true)
        expect(json["workflow"]).not_to have_key("imports")

        output.truncate(0)
        output.rewind
        command.show(id: "flow")
        expect(output.string).not_to include("Imports:")
      end
    end
  end

  describe "#validate of a step library" do
    let(:input) { StringIO.new }
    let(:dir) { Dir.mktmpdir }
    let(:global_dir) { File.join(dir, "home", ".config", "workspace", "workflows") }
    let(:builtin_dir) { File.join(dir, "lib", "workflows") }
    let(:projects_dir) { File.join(dir, "home", ".config", "workspace", "projects") }
    let(:config) do
      instance_double(Workspace::Config, workflows_dir: global_dir, builtin_workflows_dir: builtin_dir, workspace_projects_dir: projects_dir).tap do |config|
        allow(config).to receive(:project_workflows_dir) { |name| name && File.join(projects_dir, name, "workflows") }
      end
    end
    let(:real_catalog) { Workspace::WorkflowCatalog.new(config: config) }
    let(:lint) { instance_double(Workspace::WorkflowLint, call: {"warnings" => [], "not_checked" => []}) }
    let(:library) { File.join(global_dir, "steps", "research.yml") }
    let(:good) { File.join(global_dir, "flow.yml") }
    let(:broken) { File.join(projects_dir, "app", "workflows", "broken.yml") }
    subject(:command) do
      described_class.new(lint: lint, catalog: real_catalog, files: nil, engine: engine, status: status, store: store, panes: panes, run_files: nil, process_tree: process_tree, lock_holder: lock_holder, output: output, input: input)
    end

    before do
      FileUtils.mkdir_p([File.dirname(library), File.dirname(broken), builtin_dir])
      File.write(library, "steps:\n  research:\n    prompt: Research it.\n    gate: approve\n")
    end

    after { FileUtils.remove_entry(dir) }

    def importers
      File.write(good, "title: Flow\nsteps:\n  look:\n    import: research\n")
      File.write(broken, "title: Broken\nsteps:\n  look:\n    import: research\n    on_fail: {goto: nowhere, max: 1}\n")
    end

    it "checks the library, then each importer, and exits non-zero when one importer fails, printing both" do
      importers

      expect { command.validate(path: library) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("invalid_step_library")
        expect(e.message).to eq("Step library #{library}: 1 of 2 workflows that import it are not valid (broken (project app)).")
      }
      expect(output.string).to start_with("#{library}: valid step library (1 steps: research), in the global definitions\nImported by:\n")
      expect(output.string).to include("  broken (project app, #{broken}): not valid\n    - step look: on_fail goto must name an earlier step")
      expect(output.string).to include("  flow (global, #{good}): valid\n")
    end

    it "carries the library and one result per importer in the error's details for --json, printing no document" do
      importers

      expect { command.validate(path: library, json: true) }.to raise_error(Workspace::Error) { |e|
        expect(e.details["library"]).to eq("path" => library, "scope" => "global", "valid" => true, "steps" => ["research"], "problems" => [])
        expect(e.details["importers"]).to contain_exactly(
          {"id" => "flow", "source" => "global", "project" => nil, "path" => good, "valid" => true, "problems" => []},
          {"id" => "broken", "source" => "project", "project" => "app", "path" => broken, "valid" => false, "problems" => [include("on_fail goto must name an earlier step")]}
        )
      }
      expect(output.string).to eq("")
    end

    it "answers one document when the library and every importer pass" do
      File.write(good, "title: Flow\nsteps:\n  look:\n    import: research\n")

      command.validate(path: library, json: true)

      expect(json).to eq("schema_version" => 1, "ok" => true,
        "library" => {"path" => library, "scope" => "global", "valid" => true, "steps" => ["research"], "problems" => []},
        "importers" => [{"id" => "flow", "source" => "global", "project" => nil, "path" => good, "valid" => true, "problems" => []}])
    end

    it "refuses a broken library alone, naming its problems" do
      File.write(library, "title: Not a library\nsteps:\n  research:\n    import: other\n")

      expect { command.validate(path: library) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("invalid_step_library")
        expect(e.message).to eq("Step library #{library}: the library is not valid.")
        expect(e.details["library"]).to include("valid" => false, "problems" => [include("unknown key(s) title"), include("step research:")])
      }
      expect(output.string).to start_with("#{library}: not a valid step library, in the global definitions\n  - a step library has unknown key(s) title")
      expect(output.string).to end_with("No workflow imports it.\n")
    end

    it "refuses a library whose reviewer is bad, reading a prompt_file against the library's directory" do
      File.write(library, "reviewers:\n  sec:\n    prompt_file: missing.md\nsteps:\n  research:\n    prompt: p\n")

      expect { command.validate(path: library) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("invalid_step_library")
        expect(e.details["library"]["problems"]).to match([a_string_starting_with("reviewer sec: prompt_file #{File.join(File.dirname(library), "missing.md")} can't be read")])
      }
    end

    it "passes a good library that nothing imports" do
      command.validate(path: library)

      expect(output.string).to eq("#{library}: valid step library (1 steps: research), in the global definitions\nNo workflow imports it.\n")
    end

    it "reads a library-shaped file outside steps/ as a workflow, and its error names the steps/ rule" do
      path = File.join(dir, "research.yml")
      File.write(path, "steps:\n  research:\n    prompt: Research {{inputs.task}}.\n    gate: approve\n")

      expect { command.validate(path: path) }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("invalid_workflow")
        expect(e.details["problems"]).to include(include("{{inputs.task}}"), include("only inside a layer's steps/ directory"))
        expect(e.message).to include("  - this file has only a step library's keys")
      }
    end

    it "names the steps/ rule for a library-shaped file whose reviewer prompt_file is missing, as the rule is about its keys" do
      path = File.join(dir, "research.yml")
      File.write(path, "reviewers:\n  fan:\n    prompt_file: missing.md\nsteps:\n  research:\n    prompt: Research.\n    review: [fan]\n")

      expect { command.validate(path: path) }.to raise_error(Workspace::Error) { |e|
        expect(e.details["problems"]).to include(include("only inside a layer's steps/ directory"))
      }
    end

    it "does not name the steps/ rule for a workflow that fails" do
      path = File.join(dir, "flow.yml")
      File.write(path, "title: Flow\nsteps:\n  research:\n    prompt: Research {{inputs.task}}.\n")

      expect { command.validate(path: path) }.to raise_error(Workspace::Error) { |e|
        expect(e.details["problems"].join).not_to include("steps/ directory")
      }
    end
  end
  describe "#backfill_summaries" do
    let(:keeper) { instance_double(Workspace::WorkflowArchiveKeeper, summary_path: "/state/.workflows/runs-summary.jsonl") }
    let(:backfill_command) do
      described_class.new(lint: nil, catalog: catalog, engine: engine, status: status, store: store, panes: panes, files: nil, run_files: nil, archive_keeper: keeper, process_tree: process_tree, lock_holder: lock_holder, output: output)
    end

    it "prints the counts and the path, and exits 0 when every run has a line" do
      allow(keeper).to receive(:backfill).and_return(added: 3, present: 5, unreadable: 0, failed: 0, unsummarised: [])

      result = backfill_command.backfill_summaries

      expect(output.string).to eq("Run summaries: 3 added, 5 already there. File: /state/.workflows/runs-summary.jsonl\n")
      expect(result).to include(exit_code: 0, status: "ok", added: 3, present: 5)
    end

    it "says in plain words what could not be summarised, and exits 3" do
      allow(keeper).to receive(:backfill).and_return(added: 0, present: 1, unreadable: 2, failed: 1, unsummarised: %w[wr_1 wr_2 wr_3])

      result = backfill_command.backfill_summaries

      expect(output.string).to include("2 finished runs could not be read, so they have no summary line. Delete or repair their files in archive/ next to that file.")
      expect(output.string).to include("1 finished run could not be summarised: the line could not be built, or only a damaged line is in the file (delete that line, then run this again).")
      expect(output.string).to include("Not summarised: wr_1, wr_2, wr_3\n")
      expect(result).to include(exit_code: 3, status: "partial")
    end

    it "names the first five runs that could not be summarised and counts the rest" do
      allow(keeper).to receive(:backfill).and_return(added: 0, present: 0, unreadable: 7, failed: 0, unsummarised: (1..7).map { |n| "wr_#{n}" })

      backfill_command.backfill_summaries

      expect(output.string).to include("Not summarised: wr_1, wr_2, wr_3, wr_4, wr_5 and 2 more (--json lists them all)\n")
    end

    it "prints one document with the counts, the status and the path under --json" do
      allow(keeper).to receive(:backfill).and_return(added: 0, present: 1, unreadable: 0, failed: 1, unsummarised: ["wr_1"])

      backfill_command.backfill_summaries(json: true)

      expect(JSON.parse(output.string)).to eq("schema_version" => 1, "ok" => true, "status" => "partial", "added" => 0, "present" => 1,
        "unreadable" => 0, "failed" => 1, "unsummarised" => ["wr_1"], "path" => "/state/.workflows/runs-summary.jsonl")
    end

    it "lets the error of an unwritable file through, and prints nothing" do
      allow(keeper).to receive(:backfill).and_raise(Workspace::Error, "could not write /x (denied)")

      expect { backfill_command.backfill_summaries }.to raise_error(Workspace::Error, "could not write /x (denied)")
      expect(output.string).to eq("")
    end

    it "says so when no keeper was wired" do
      expect { command.backfill_summaries }.to raise_error(Workspace::Error, /no archive keeper was wired/)
    end
  end
end
