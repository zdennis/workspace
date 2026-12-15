require "spec_helper"

RSpec.describe Workspace::WorkflowLint do
  let(:library) { instance_double(Workspace::Library) }
  let(:commands_config) { instance_double(Workspace::CommandsConfig) }
  let(:lineage) { instance_double(Workspace::WorkspaceLineage) }
  let(:workflow_config) { instance_double(Workspace::WorkflowConfig, default_packs: %w[commits]) }
  let(:project_config) { instance_double(Workspace::ProjectConfig, existing_name: "proj") }
  let(:git_common_dir) { "/repo/.git" }
  let(:main_agent) { instance_double(Workspace::MainAgent, kind: "claude") }
  subject(:lint) { described_class.new(library: library, commands_config: commands_config, lineage: lineage, workflow_config: workflow_config, project_config: project_config, main_agent: main_agent) }

  before do
    allow(lineage).to receive(:resolve).and_return(Workspace::WorkspaceLineage::Lineage.new(name: "proj", path: "/repo", git_common_dir: git_common_dir, is_worktree: false))
    allow(library).to receive(:pack) do |ref, cwd:|
      raise Workspace::UsageError, "bad pack name #{ref}" if ref.match?(/[\/{ ]/)
      (ref == "commits") ? [{}, ""] : raise(Workspace::Error.new("No library entry 'play/#{ref}'", code: "unknown_library_entry"))
    end
    allow(commands_config).to receive(:for_project).with("proj").and_return({test: nil, lint: "rubocop"})
  end

  def definition(yaml) = Workspace::WorkflowDefinition.parse(yaml, id: "demo", source: "file", path: "/d/demo.yml")

  let(:yaml) do
    <<~YAML
      include: [wide]
      steps:
        a:
          prompt: P
          include: [commits, nope]
          status: {command: test}
        b:
          prompt: Q
          include: [later]
          require: [{command: lint}]
        c:
          prompt: R
          require: [{command: test, optional: true}]
    YAML
  end

  it "warns of unknown packs and an unset command inside a project, naming each step" do
    found = lint.call(definition(yaml), cwd: "/repo")
    expect(found["warnings"].map { |w| [w["code"], w["step"]] }).to eq([["unknown_pack", nil], ["unknown_pack", "a"], ["unknown_pack", "b"], ["command_unset", "a"]])
    expect(found["warnings"][1]["message"]).to match(/step a includes pack nope.*proj.*`start` would refuse it/)
    expect(found["not_checked"]).to eq([])
    expect(library).to have_received(:pack).with("commits", cwd: "/repo").at_least(:once)
  end

  it "says a pack missing on a later step stops the run there, since start reads only the first step" do
    message = lint.call(definition(yaml), cwd: "/repo")["warnings"].find { |w| w["step"] == "b" }["message"]
    expect(message).to match(/`start` passes.*stop when it reaches step b \(step 2 of 3\)/)
  end

  it "warns once for a pack the first step also names, with no contradicting later-step text" do
    text = "steps:\n  a:\n    prompt: P\n    gate: approve\n    include: [nope]\n  b:\n    prompt: Q\n    gate: approve\n    include: [nope]\n"
    found = lint.call(definition(text), cwd: "/repo")["warnings"]
    expect(found).to match([include("step" => "a", "message" => /`start` would refuse it/)])
  end

  it "checks the default packs every step gets" do
    allow(workflow_config).to receive(:default_packs).with(workspace: "proj").and_return(%w[commits gone])
    found = lint.call(definition("steps:\n  a:\n    prompt: P\n    gate: approve\n"), cwd: "/repo")
    expect(found["warnings"]).to match([include("code" => "unknown_pack", "step" => nil, "message" => /workflows.defaults.include.*every step.*gone.*`start` would refuse it/)])
  end

  it "gives a hint that works when the project is not a workspace" do
    allow(project_config).to receive(:existing_name).and_return(nil)
    message = lint.call(definition(yaml), cwd: "/repo")["warnings"].find { |w| w["code"] == "command_unset" }["message"]
    expect(message).to include("not a workspace yet", "run `workspace add .`", "`workspace config set commands.test \"COMMAND\"`").and(satisfy { |m| !m.include?("--scope") })
  end

  it "names the workspace in the hint when the project is one" do
    message = lint.call(definition(yaml), cwd: "/repo")["warnings"].find { |w| w["code"] == "command_unset" }["message"]
    expect(message).to include("config set commands.test \"COMMAND\" --name proj")
  end

  context "in a worktree" do
    before do
      allow(lineage).to receive(:resolve).and_return(Workspace::WorkspaceLineage::Lineage.new(name: "proj", path: "/repo", git_common_dir: git_common_dir, is_worktree: true, worktree: "proj.wt"))
      allow(workflow_config).to receive(:default_packs).and_return(%w[commits])
      allow(project_config).to receive(:existing_name).with("proj.wt").and_return("proj.wt")
      allow(project_config).to receive(:existing_name).with("proj").and_return("proj")
    end

    it "warns nothing about commands set only at the worktree's workspace scope" do
      allow(commands_config).to receive(:for_project).with("proj.wt").and_return({test: "rake wt", lint: "rubocop"})
      found = lint.call(definition("steps:\n  a:\n    prompt: P\n    status: {command: test}\n"), cwd: "/repo/.worktrees/wt")
      expect(found["warnings"]).to eq([])
    end

    it "names the worktree's workspace in the warning and the --name hint when it has none" do
      allow(commands_config).to receive(:for_project).with("proj.wt").and_return({test: nil, lint: nil})
      message = lint.call(definition("steps:\n  a:\n    prompt: P\n    status: {command: test}\n"), cwd: "/repo/.worktrees/wt")["warnings"].find { |w| w["code"] == "command_unset" }["message"]
      expect(message).to include("proj.wt has none", "--name proj.wt", "once for the whole project", "--name proj")
    end
  end

  it "raises nothing for a definition that uses no pack and no command" do
    found = lint.call(definition("steps:\n  a:\n    prompt: P\n    gate: approve\n"), cwd: "/repo")
    expect(found).to eq({"warnings" => [], "not_checked" => []})
  end

  context "outside a git checkout" do
    let(:git_common_dir) { nil }

    it "searches only the built-in and global library and lists what it could not check" do
      found = lint.call(definition(yaml), cwd: "/tmp/x")
      expect(found["warnings"]).to eq([])
      expect(found["not_checked"].map { |n| [n["code"], n["step"]] }).to eq([["pack_not_checked", nil], ["pack_not_checked", "a"], ["pack_not_checked", "b"], ["commands_not_checked", nil], ["agent_not_checked", nil]])
      expect(library).to have_received(:pack).with("wide", cwd: nil)
      expect(commands_config).not_to have_received(:for_project)
    end

    it "still warns of a pack name that is invalid everywhere" do
      found = lint.call(definition("include: [\"{{task}}\"]\nsteps:\n  a:\n    prompt: P\n    gate: approve\n"), cwd: "/tmp/x")
      expect(found["warnings"]).to match([include("code" => "unknown_pack", "message" => /not a valid pack name/)])
      expect(found["not_checked"].map { |n| n["code"] }).to eq(["agent_not_checked"])
    end

    it "lists no commands_not_checked for a definition that uses no command" do
      found = lint.call(definition("steps:\n  a:\n    prompt: P\n    gate: approve\n"), cwd: "/tmp/x")
      expect(found["not_checked"].map { |n| n["code"] }).to eq(["agent_not_checked"])
    end

    it "names a command once however many steps use it" do
      found = lint.call(definition("steps:\n  a:\n    prompt: P\n    status: {command: test}\n  b:\n    prompt: Q\n    status: {command: test}\n"), cwd: "/tmp/x")
      expect(found["not_checked"]).to match([include("code" => "commands_not_checked", "message" => /project's test command, which/), include("code" => "agent_not_checked")])
    end
  end

  describe "before:" do
    it "warns of a before program not on PATH, naming the step" do
      yaml = "steps:\n  a:\n    prompt: P\n    before:\n      - exec: \"no-such-program-xyz --flag\"\n"
      found = lint.call(definition(yaml), cwd: "/repo")
      expect(found["warnings"]).to match([include("code" => "exec_program_missing", "step" => "a", "message" => /no-such-program-xyz.*is not on PATH/)])
    end
  end

  describe "require: exec" do
    def exec_def(*lines)
      body = lines.map { |l| "          - exec: #{l.inspect}\n" }.join
      definition("steps:\n  a:\n    prompt: P\n    require:\n#{body}")
    end

    before { allow(commands_config).to receive(:test_files).with("proj").and_return(["spec/**/*_spec.rb"]) }

    it "warns of a bare program not on PATH and clears for one that is" do
      found = lint.call(exec_def("no-such-program-xyz --flag"), cwd: "/repo")
      expect(found["warnings"]).to match([include("code" => "exec_program_missing", "step" => "a", "message" => /no-such-program-xyz.*is not on PATH.*daemon's PATH/)])
      expect(lint.call(exec_def("ls -l"), cwd: "/repo")["warnings"]).to eq([])
    end

    it "resolves a relative program against the checkout" do
      Dir.mktmpdir do |dir|
        allow(lineage).to receive(:resolve).and_return(Workspace::WorkspaceLineage::Lineage.new(name: "proj", path: dir, git_common_dir: "#{dir}/.git", is_worktree: false))
        expect(lint.call(exec_def("script/check"), cwd: dir)["warnings"]).to match([include("code" => "exec_program_missing", "message" => /does not exist/)])
        FileUtils.mkdir_p("#{dir}/script")
        File.write("#{dir}/script/check", "#!/bin/sh\n")
        File.chmod(0o755, "#{dir}/script/check")
        expect(lint.call(exec_def("script/check"), cwd: dir)["warnings"]).to eq([])
      end
    end

    it "warns of a list with no -- before it and clears with one" do
      found = lint.call(exec_def("ls {{changed.files}}"), cwd: "/repo")
      expect(found["warnings"]).to match([include("code" => "exec_list_without_dashes", "step" => "a", "message" => /step a exec ls: .*changed.files.*Put `--`/)])
      expect(lint.call(exec_def("ls -- {{changed.files}}"), cwd: "/repo")["warnings"]).to eq([])
    end

    it "warns when {{changed.tests}} is used and test_files is unset, naming the workspace, and clears when set" do
      allow(commands_config).to receive(:test_files).with("proj").and_return([])
      found = lint.call(exec_def("ls -- {{changed.tests}}"), cwd: "/repo")
      expect(found["warnings"]).to match([include("code" => "test_files_unset", "message" => /--name proj/)])
      allow(commands_config).to receive(:test_files).with("proj").and_return(["a"])
      expect(lint.call(exec_def("ls -- {{changed.tests}}"), cwd: "/repo")["warnings"]).to eq([])
    end

    context "in a worktree" do
      before do
        allow(lineage).to receive(:resolve).and_return(Workspace::WorkspaceLineage::Lineage.new(name: "proj", path: "/repo", git_common_dir: git_common_dir, is_worktree: true, worktree: "proj.wt"))
        allow(project_config).to receive(:existing_name).with("proj.wt").and_return("proj.wt")
        allow(commands_config).to receive(:test_files).with("proj").and_return([])
      end

      it "reads test_files for the worktree's workspace, so a value set only there (or inherited from the parent) clears the warning" do
        allow(commands_config).to receive(:test_files).with("proj.wt").and_return(["spec/**/*_spec.rb"])
        expect(lint.call(exec_def("ls -- {{changed.tests}}"), cwd: "/repo/.worktrees/wt")["warnings"]).to eq([])
      end

      it "names the worktree's workspace when neither it nor its parent sets test_files" do
        allow(commands_config).to receive(:test_files).with("proj.wt").and_return([])
        found = lint.call(exec_def("ls -- {{changed.tests}}"), cwd: "/repo/.worktrees/wt")
        expect(found["warnings"]).to match([include("code" => "test_files_unset", "message" => /proj\.wt has no commands\.test_files.*--name proj\.wt/)])
      end
    end

    it "does not read test_files when no step uses {{changed.tests}}" do
      lint.call(exec_def("ls -- {{changed.files}}"), cwd: "/repo")
      expect(commands_config).not_to have_received(:test_files)
    end

    it "lists test_files as not checked when commands.test_files cannot be parsed" do
      allow(commands_config).to receive(:test_files).and_raise(Workspace::ConfigParseError.new("/c.yml", "bad yaml"))
      found = lint.call(exec_def("ls -- {{changed.tests}}"), cwd: "/repo")
      expect(found["not_checked"]).to match([include("code" => "test_files_not_checked", "step" => nil, "message" => /commands.test_files could not be read.*bad yaml/)])
    end

    context "outside a git checkout" do
      let(:git_common_dir) { nil }

      it "lists a relative program and test_files as not checked, and still judges bare programs and lists" do
        found = lint.call(exec_def("script/check -- {{changed.tests}}", "no-such-program-xyz", "ls {{changed.files}}"), cwd: "/tmp/x")
        expect(found["not_checked"].map { |n| n["code"] }).to eq(%w[exec_program_not_checked test_files_not_checked agent_not_checked])
        expect(found["warnings"].map { |w| w["code"] }).to eq(%w[exec_program_missing exec_list_without_dashes])
        expect(commands_config).not_to have_received(:test_files)
      end
    end
  end

  describe "protect: committed: [tests]" do
    let(:text) { "steps:\n  a:\n    prompt: P\n    require:\n      - commits: 1\n    protect:\n      committed: [tests]\n" }

    before { allow(commands_config).to receive(:test_files).with("proj").and_return([]) }

    it "warns when commands.test_files is unset, naming the step and the workspace" do
      found = lint.call(definition(text), cwd: "/repo")
      expect(found["warnings"]).to match([include("code" => "protect_test_files_unset", "step" => "a", "message" => /protects committed tests.*proj has no commands\.test_files.*protects none.*--name proj/)])
    end

    it "is silent when commands.test_files is set" do
      allow(commands_config).to receive(:test_files).with("proj").and_return(["spec/**/*_spec.rb"])
      expect(lint.call(definition(text), cwd: "/repo")["warnings"]).to eq([])
    end

    it "does not read test_files for a step that protects no tests" do
      lint.call(definition(text.sub("[tests]", "[\"lib/**/*.rb\"]")), cwd: "/repo")
      expect(commands_config).not_to have_received(:test_files)
    end

    it "lists test_files as not checked when commands.test_files cannot be parsed" do
      allow(commands_config).to receive(:test_files).and_raise(Workspace::ConfigParseError.new("/c.yml", "bad yaml"))
      found = lint.call(definition(text), cwd: "/repo")
      expect(found["not_checked"]).to match([include("code" => "test_files_not_checked", "step" => nil, "message" => /bad yaml/)])
    end

    context "outside a git checkout" do
      let(:git_common_dir) { nil }

      it "lists the step as not checked" do
        found = lint.call(definition(text), cwd: "/tmp/x")
        expect(found["not_checked"]).to include(include("code" => "test_files_not_checked", "step" => "a"))
        expect(commands_config).not_to have_received(:test_files)
      end
    end
  end

  it "lists an unreadable config as not checked" do
    allow(commands_config).to receive(:for_project).and_raise(Workspace::ConfigParseError.new("/c.yml", "bad yaml"))
    found = lint.call(definition(yaml), cwd: "/repo")
    expect(found["not_checked"]).to match([include("code" => "commands_not_checked", "message" => /bad yaml/)])
  end
  it "checks the packs of each reviewer, naming the reviewer" do
    text = "reviewers:\n  skeptic:\n    prompt: Doubt\n    include: [commits, missing]\nsteps:\n  a:\n    prompt: P\n    gate: approve\n    review: [skeptic]\n"
    found = lint.call(definition(text), cwd: "/repo")["warnings"]
    expect(found).to match([include("code" => "unknown_pack", "step" => nil, "message" => /reviewer skeptic includes pack missing.*stop when a review round starts/)])
  end

  it "warns of a missing pack included by an imported step, naming the host step" do
    Dir.mktmpdir do |dir|
      File.write(File.join(dir, "research.yml"), "steps:\n  research:\n    prompt: R\n    gate: approve\n    include: [nope]\n")
      lookup = ->(name, layer:) { {"path" => File.join(dir, "#{name}.yml"), "layer" => "global", "searched" => [], "shadows" => []} }
      imported = Workspace::WorkflowDefinition.parse("steps:\n  look:\n    import: research\n", id: "demo", source: "global", path: "/d/demo.yml", import_lookup: lookup)

      found = lint.call(imported, cwd: "/repo")["warnings"]

      expect(found).to match([include("code" => "unknown_pack", "step" => "look", "message" => /step look includes pack nope.*`start` would refuse it/)])
    end
  end

  describe "the project's main agent" do
    let(:plain) { "steps:\n  a:\n    prompt: P\n    gate: approve\n" }
    let(:budgeted) { "budget: {tokens: 1000}\n#{plain}" }

    def agent_warnings(text) = lint.call(definition(text), cwd: "/repo")["warnings"].select { |w| w["code"] == "agent_not_claude" }

    it "does not warn for Claude Code" do
      expect(agent_warnings(budgeted)).to eq([])
      expect(main_agent).to have_received(:kind).with("proj")
    end

    it "does not warn when the agent is unknown" do
      allow(main_agent).to receive(:kind).and_return("none")
      expect(agent_warnings(budgeted)).to eq([])
    end

    it "warns once for another agent, leaving out the budget when the definition sets none" do
      allow(main_agent).to receive(:kind).and_return("codex")
      found = agent_warnings(plain)
      expect(found.size).to eq(1)
      expect(found.first["step"]).to be_nil
      expect(found.first["message"]).to include("main agent of proj is codex", "WORKFLOW_STATUS:", "workspace step done --status", "restore, recover and infra retry")
      expect(found.first["message"]).not_to include("budget")
    end

    it "mentions the budget when the definition sets one" do
      allow(main_agent).to receive(:kind).and_return("codex")
      expect(agent_warnings(budgeted).first["message"]).to include("token use is not measured", "`budget:` never stops it")
    end

    it "skips the check when no main agent reader is given" do
      bare = described_class.new(library: library, commands_config: commands_config, lineage: lineage, workflow_config: workflow_config, project_config: project_config)
      found = bare.call(definition(budgeted), cwd: "/repo")
      expect(found["warnings"].map { |w| w["code"] }).not_to include("agent_not_claude")
      expect(found["not_checked"].map { |n| n["code"] }).not_to include("agent_not_checked")
    end

    it "lists it as not checked outside a git checkout" do
      allow(lineage).to receive(:resolve).and_return(Workspace::WorkspaceLineage::Lineage.new(name: "x", path: "/tmp", git_common_dir: nil, is_worktree: false))
      found = lint.call(definition(plain), cwd: "/tmp")
      expect(found["not_checked"]).to include(a_hash_including("code" => "agent_not_checked", "step" => nil, "message" => /not in a git checkout/))
      expect(found["warnings"].map { |w| w["code"] }).not_to include("agent_not_claude")
      expect(main_agent).not_to have_received(:kind)
    end
  end

  describe "needs" do
    let(:git) { instance_double(Workspace::Git, path_of: "/repo/wt") }
    let(:checker) { instance_double(Workspace::WorkflowNeeds) }
    let(:with_needs) { described_class.new(library: library, commands_config: commands_config, lineage: lineage, workflow_config: workflow_config, project_config: project_config, needs: checker, git: git) }
    let(:text) { "needs:\n  files: [Gemfile]\n  packs: [nope]\nsteps:\n  a:\n    prompt: P\n    include: [nope]\n" }
    let(:file_item) { {"kind" => "file", "name" => "Gemfile", "where" => "/repo/wt", "problem" => "is not in /repo/wt", "fix" => "Create it."} }
    let(:pack_item) { {"kind" => "pack", "name" => "nope", "problem" => "No library entry", "fix" => "Add the pack."} }

    before do
      allow(commands_config).to receive(:for_project).and_return({test: "t", lint: "l"})
      allow(checker).to receive(:call).and_return(Workspace::WorkflowNeeds::Result.new(unmet: [file_item, pack_item], not_checked: []))
    end

    it "warns once per unmet item with the item attached, judging files in the checkout validate runs in" do
      found = with_needs.call(definition(text), cwd: "/repo/wt")
      expect(checker).to have_received(:call).with(anything, cwd: "/repo/wt", place: Workspace::WorkflowNeeds::Place.in_directory("/repo/wt"))
      warning = found["warnings"].find { |w| w["code"] == "need_unmet" }
      expect(warning).to include("step" => nil, "need" => file_item, "message" => "needs file Gemfile: is not in /repo/wt. Create it.")
    end

    it "skips a pack unknown_pack already named" do
      found = with_needs.call(definition(text), cwd: "/repo/wt")
      expect(found["warnings"].map { |w| w["code"] }).to eq(%w[unknown_pack need_unmet])
    end

    it "judges nothing for a definition with no needs, and skips the check without a checker" do
      with_needs.call(definition("steps:\n  a:\n    prompt: P\n"), cwd: "/repo")
      expect(checker).not_to have_received(:call)
      expect(lint.call(definition(text), cwd: "/repo")["warnings"].map { |w| w["code"] }).not_to include("need_unmet")
    end

    it "says git could not read the checkout when it gives no top level" do
      allow(git).to receive(:path_of).and_return(nil)
      allow(checker).to receive(:call).and_return(Workspace::WorkflowNeeds::Result.new(unmet: [], not_checked: %w[file]))
      found = with_needs.call(definition(text), cwd: "/repo/wt")
      expect(found["not_checked"]).to include(include("code" => "needs_not_checked", "message" => /git could not read this checkout/))
    end

    it "lists the kinds it could not judge outside a git checkout, once" do
      allow(lineage).to receive(:resolve).and_return(Workspace::WorkspaceLineage::Lineage.new(name: "x", path: "/tmp", git_common_dir: nil, is_worktree: false))
      allow(checker).to receive(:call).and_return(Workspace::WorkflowNeeds::Result.new(unmet: [], not_checked: %w[file remote]))
      found = with_needs.call(definition(text), cwd: "/tmp")
      expect(checker).to have_received(:call).with(anything, cwd: nil, place: nil)
      expect(found["not_checked"].select { |n| n["code"] == "needs_not_checked" }).to match([include("step" => nil, "message" => /file, remote.*not in a git checkout/)])
    end
  end
end
