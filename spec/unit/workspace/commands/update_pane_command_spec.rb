require "tmpdir"
require "fileutils"

RSpec.describe Workspace::Commands::UpdatePaneCommand do
  let(:tmpdir) { Dir.mktmpdir }
  let(:tmuxinator_dir) { File.join(tmpdir, "tmuxinator") }
  let(:config) do
    c = Workspace::Config.new(workspace_dir: tmpdir)
    allow(c).to receive(:tmuxinator_dir).and_return(tmuxinator_dir)
    allow(c).to receive(:render_state_dir).and_return(File.join(tmpdir, "render"))
    allow(c).to receive(:config_path_for) { |name| File.join(tmuxinator_dir, "workspace.#{name}.yml") }
    c
  end
  let(:project_config) do
    pc = instance_double(Workspace::ProjectConfig)
    allow(pc).to receive(:exists?).with("myproject").and_return(true)
    allow(pc).to receive(:exists?).with("missing").and_return(false)
    allow(pc).to receive(:agent_pane_text) { |content, _name| content[/- (claude.*)$/, 1] }
    pc
  end
  let(:reproduces) { false }
  let(:template_status) { instance_double(Workspace::TemplateStatus, reproduces?: reproduces) }
  let(:before_patch) { [] }
  let(:writer_class) do
    hooks = before_patch
    Class.new(Workspace::TmuxinatorConfigWriter) do
      define_method(:patch) do |*args, **kwargs, &block|
        hooks.each(&:call)
        super(*args, **kwargs, &block)
      end
    end
  end
  let(:writer) { writer_class.new(config: config) }
  let(:output) { StringIO.new }
  let(:input) { StringIO.new }

  subject(:command) do
    described_class.new(
      config: config,
      project_config: project_config,
      writer: writer,
      template_status: template_status,
      output: output,
      input: input
    )
  end

  before { FileUtils.mkdir_p(tmuxinator_dir) }
  after { FileUtils.remove_entry(tmpdir) }

  let(:config_path) { File.join(tmuxinator_dir, "workspace.myproject.yml") }

  let(:base_config) do
    <<~YAML
      # /path/to/config

      name: myproject
      root: /some/path
      tmux_options: -CC
      attach: false

      startup_pane: 2

      windows:
        - workspace-myproject:
            layout: even-vertical
            panes:
              - ascii-banner "myproject"
              - claude --continue || claude
              - echo 'Ready'
    YAML
  end

  before { File.write(config_path, base_config) }

  describe "the render record" do
    before do
      writer.write("myproject", base_config, kind: :worktree, template: "default", template_sha: "t",
        inputs: {workspace_name: "myproject", agent_kind: "claude", agent_command: "claude --continue || claude"})
    end

    context "when a render today writes the new text" do
      let(:reproduces) { true }

      it "stays current and takes the new agent pane text" do
        command.call(project: "myproject", command: "claude --model opus", pane_index: 2)

        expect(writer.current?("myproject")).to be(true)
        expect(writer.record("myproject").inputs).to include(agent_kind: "claude", agent_command: "claude --model opus")
      end
    end

    it "leaves the record as it is for an agent command a render does not write" do
      recorded = writer.record("myproject")

      command.call(project: "myproject", command: "claude --model opus", pane_index: 2)

      expect(File.read(config_path)).to include("claude --model opus")
      expect(writer.record("myproject")).to eq(recorded)
      expect(writer.current?("myproject")).to be(false)
    end

    it "edits the text the writer reads when the file changed after the caller's read" do
      allow(template_status).to receive(:reproduces?).and_return(true)
      before_patch << -> { File.write(config_path, base_config.sub("echo 'Ready'", "echo 'Changed'")) }

      command.call(project: "myproject", command: "claude --model opus", pane_index: 2)

      expect(File.read(config_path)).to include("echo 'Changed'").and include("claude --model opus")
      expect(writer.current?("myproject")).to be(false) # the file was edited before the patch, so it stays modified
    end

    it "writes a long agent pane line on one line, as a render does, however long the env prefix makes it" do
      command.call(project: "myproject",
        command: "CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev --dangerously-skip-permissions --continue || CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev --dangerously-skip-permissions",
        pane_index: 2)

      text = File.read(config_path)
      expect(text).to include("- CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev --dangerously-skip-permissions --continue || CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false claude-dev --dangerously-skip-permissions")
      expect(YAML.safe_load(text)&.dig("windows", 0)).to be_a(Hash) # the folded form would still parse, so assert the byte shape above
    end

    it "leaves the record as it is for an edit of another pane, so the file reads as modified" do
      recorded = writer.record("myproject")

      command.call(project: "myproject", command: "vim .", pane_index: 3)

      expect(File.read(config_path)).to include("vim .")
      expect(writer.record("myproject")).to eq(recorded)
      expect(writer.current?("myproject")).to be(false)
    end

    it "leaves the record as it is for a new pane, even an agent command" do
      input.string = "y\n"
      recorded = writer.record("myproject")

      command.call(project: "myproject", command: "claude --model opus", pane_index: 4)

      expect(File.read(config_path)).to include("claude --model opus")
      expect(writer.record("myproject")).to eq(recorded)
    end

    it "leaves the record as it is when the agent pane is replaced by a command that is not an agent" do
      recorded = writer.record("myproject")
      allow(project_config).to receive(:agent_pane_text) { |content, _name| content[/- (claude.*)$/, 1] }

      command.call(project: "myproject", command: "vim .", pane_index: 2)

      expect(File.read(config_path)).to include("vim .")
      expect(File.read(config_path)).not_to include("claude --continue")
      expect(writer.record("myproject")).to eq(recorded)
      expect(writer.current?("myproject")).to be(false)
    end

    it "writes the config alone when it has no render record" do
      File.delete(writer.record_path("myproject"))

      command.call(project: "myproject", command: "vim .", pane_index: 3)

      expect(File.read(config_path)).to include("vim .")
      expect(File.exist?(writer.record_path("myproject"))).to be(false)
    end
  end

  describe "#call" do
    context "when project does not exist" do
      it "raises UsageError" do
        expect {
          command.call(project: "missing", command: "vim", pane_index: 1)
        }.to raise_error(Workspace::UsageError, /not found/)
      end
    end

    context "when tmuxinator config file is missing" do
      before { File.delete(config_path) }

      it "raises Error" do
        expect {
          command.call(project: "myproject", command: "vim", pane_index: 1)
        }.to raise_error(Workspace::Error, /not found/)
      end
    end

    context "when pane_index is negative" do
      it "raises UsageError" do
        expect {
          command.call(project: "myproject", command: "vim", pane_index: -1)
        }.to raise_error(Workspace::UsageError, /1 or greater/)
      end
    end

    context "when pane_index is zero" do
      it "raises UsageError" do
        expect {
          command.call(project: "myproject", command: "vim", pane_index: 0)
        }.to raise_error(Workspace::UsageError, /1 or greater/)
      end
    end

    context "when replacing an existing pane" do
      it "updates pane 2 command" do
        command.call(project: "myproject", command: "vim .", pane_index: 2)

        updated = YAML.safe_load_file(config_path)
        panes = updated.dig("windows", 0, "workspace-myproject", "panes")
        expect(panes[1]).to eq("vim .")
      end

      it "preserves other panes" do
        command.call(project: "myproject", command: "vim .", pane_index: 2)

        updated = YAML.safe_load_file(config_path)
        panes = updated.dig("windows", 0, "workspace-myproject", "panes")
        expect(panes[0]).to include("ascii-banner")
        expect(panes[2]).to include("Ready")
      end

      it "prints project name and pane summary" do
        command.call(project: "myproject", command: "vim .", pane_index: 2)

        expect(output.string).to include("Project: myproject")
        expect(output.string).to include("[1]")
        expect(output.string).to include("[2]")
        expect(output.string).to include("[3]")
      end
    end

    context "when pane_index is beyond the last pane" do
      context "and input is off" do
        let(:input) { Workspace::PromptInput.new(StringIO.new("y\n"), no_input: true) }

        it "refuses with confirmation_required and leaves the config alone" do
          before = File.read(config_path)

          expect { command.call(project: "myproject", command: "htop", pane_index: 10) }.to raise_error(Workspace::Error) { |e|
            expect(e.code).to eq("confirmation_required")
            expect(e.details["prompt"]).to include("Pane 10 does not exist")
            expect(e.retry).to be_nil
          }
          expect(File.read(config_path)).to eq(before)
        end
      end

      context "and user confirms" do
        before do
          input.string = "y\n"
          input.rewind
        end

        it "appends a new pane at the next available index" do
          command.call(project: "myproject", command: "htop", pane_index: 10)

          updated = YAML.safe_load_file(config_path)
          panes = updated.dig("windows", 0, "workspace-myproject", "panes")
          expect(panes.size).to eq(4)
          expect(panes.last).to eq("htop")
        end

        it "prints the updated pane summary with the new pane" do
          command.call(project: "myproject", command: "htop", pane_index: 10)

          expect(output.string).to include("[4]")
          expect(output.string).to include("htop")
        end
      end

      context "and user declines" do
        before do
          input.string = "n\n"
          input.rewind
        end

        it "does not modify the config" do
          original = File.read(config_path)
          command.call(project: "myproject", command: "htop", pane_index: 10)
          expect(File.read(config_path)).to eq(original)
        end

        it "prints Cancelled" do
          command.call(project: "myproject", command: "htop", pane_index: 10)
          expect(output.string).to include("Cancelled")
        end
      end
    end

    context "when replacing a multi-line pane block" do
      let(:base_config) do
        <<~YAML
          name: myproject
          root: /some/path
          tmux_options: -CC
          attach: false
          startup_pane: 2
          windows:
            - workspace-myproject:
                layout: even-vertical
                panes:
                  - |
                    printf 'hello' &&
                    ascii-banner "myproject"
                  - claude --continue || claude
                  - echo 'Ready'
        YAML
      end

      it "replaces the multi-line pane with a single-line command" do
        command.call(project: "myproject", command: "vim .", pane_index: 1)

        updated = YAML.safe_load_file(config_path)
        panes = updated.dig("windows", 0, "workspace-myproject", "panes")
        expect(panes[0]).to eq("vim .")
        expect(panes[1]).to include("claude")
        expect(panes[2]).to include("Ready")
      end
    end
  end
end
