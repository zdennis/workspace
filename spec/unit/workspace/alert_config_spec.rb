require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::AlertConfig do
  let(:dir) { Dir.mktmpdir("ws-alert-config") }
  let(:project_settings) { Workspace::ProjectSettings.new(config: Struct.new(:workspace_config_dir).new(dir)) }
  let(:error_output) { StringIO.new }
  let(:alert_config) { described_class.new(config_resolver: Workspace::ConfigResolver.new(project_settings: project_settings), error_output: error_output) }

  after { FileUtils.remove_entry(dir) }

  describe ".parse_idle_after" do
    it "parses seconds and durations" do
      expect(described_class.parse_idle_after("90")).to eq(90.0)
      expect(described_class.parse_idle_after("15m")).to eq(900.0)
    end

    it "rejects zero, negative and malformed values" do
      ["0", "-1", "later"].each do |bad|
        expect { described_class.parse_idle_after(bad) }.to raise_error(ArgumentError)
      end
    end
  end

  describe ".parse_notify" do
    it "rejects a blank command" do
      expect { described_class.parse_notify("   ") }.to raise_error(ArgumentError, /blank/)
    end
  end

  describe "#for_workspace with an unparseable project config" do
    it "warns and sends no alerts instead of raising" do
      FileUtils.mkdir_p(File.join(dir, "projects"))
      File.write(File.join(dir, "projects", "app.yml"), "a: [\n")

      expect(alert_config.for_workspace("app")).to eq(notify: nil, idle_after: 600, workflow: [])
      expect(error_output.string).to include("Cannot parse", "app.yml", "No alerts will be sent")
    end
  end

  describe "#for_workspace" do
    it "sends no alerts and uses the default idle threshold when unset" do
      expect(alert_config.for_workspace("app")).to eq(notify: nil, idle_after: 600, workflow: [])
    end

    it "reads alerts.notify and alerts.idle_after" do
      project_settings.save("app", {"alerts" => {"notify" => " say hi ", "idle_after" => "15m"}})

      expect(alert_config.for_workspace("app")).to eq(notify: "say hi", idle_after: 900.0, workflow: [])
    end

    it "reads alerts.workflow as a list of event names, from text or a YAML list" do
      project_settings.save("app", {"alerts" => {"workflow" => "gate, failed,gate"}})
      expect(alert_config.for_workspace("app")[:workflow]).to eq(%w[gate failed])

      project_settings.save("app", {"alerts" => {"workflow" => %w[finished]}})
      expect(alert_config.for_workspace("app")[:workflow]).to eq(%w[finished])
    end

    it "accepts unreadable_run in alerts.workflow" do
      project_settings.save("app", {"alerts" => {"workflow" => "gate,unreadable_run"}})
      expect(alert_config.for_workspace("app")[:workflow]).to eq(%w[gate unreadable_run])
    end

    it "warns and sends no workflow alerts when alerts.workflow names an unknown event" do
      project_settings.save("app", {"alerts" => {"workflow" => "gate,exploded"}})

      expect(alert_config.for_workspace("app")[:workflow]).to eq([])
      expect(error_output.string).to include("invalid alerts.workflow for 'app'", "gate, failed, stalled, finished")
    end

    it "warns and falls back when a hand-edited value is invalid" do
      project_settings.save("app", {"alerts" => {"notify" => "", "idle_after" => "soon"}})

      expect(alert_config.for_workspace("app")).to eq(notify: nil, idle_after: 600, workflow: [])
      expect(error_output.string).to include("invalid alerts.notify for 'app'", "no alerts will be sent")
      expect(error_output.string).to include("invalid alerts.idle_after for 'app'", "using 600s")
    end

    it "ignores an alerts block that is not a mapping" do
      project_settings.save("app", {"alerts" => "say hi"})

      expect(alert_config.for_workspace("app")).to eq(notify: nil, idle_after: 600, workflow: [])
    end

    context "for a worktree workspace" do
      let(:root) { Dir.mktmpdir("ws-alert-root") }
      let(:project_config) { instance_double(Workspace::ProjectConfig) }
      let(:lineage) { instance_double(Workspace::WorkspaceLineage) }
      let(:alert_config) do
        described_class.new(config_resolver: Workspace::ConfigResolver.new(project_settings: project_settings), project_config: project_config,
          lineage: lineage, error_output: error_output)
      end

      after { FileUtils.remove_entry(root) }

      it "reads the parent project's settings, where config set stores them" do
        allow(project_config).to receive(:project_root_for).with("app-PROJ-1").and_return(root)
        allow(lineage).to receive(:resolve).with(cwd: root)
          .and_return(Workspace::WorkspaceLineage::Lineage.new(name: "app"))
        project_settings.save("app", {"alerts" => {"notify" => "say hi"}})

        expect(alert_config.for_workspace("app-PROJ-1")[:notify]).to eq("say hi")
      end

      it "reads the workspace's own name when its root can't be found" do
        allow(project_config).to receive(:project_root_for).with("gone").and_return(nil)
        project_settings.save("gone", {"alerts" => {"notify" => "say gone"}})

        expect(alert_config.for_workspace("gone")[:notify]).to eq("say gone")
      end

      it "reads the workspace's own name when its lineage can't be resolved" do
        allow(project_config).to receive(:project_root_for).with("app-PROJ-1").and_return(root)
        allow(lineage).to receive(:resolve).and_raise(Workspace::Error, "no git")
        project_settings.save("app-PROJ-1", {"alerts" => {"notify" => "say own"}})

        expect(alert_config.for_workspace("app-PROJ-1")[:notify]).to eq("say own")
      end
    end
  end

  describe "#unset_keys" do
    it "lists both keys when no layer sets them" do
      expect(alert_config.unset_keys("app")).to eq(%w[alerts.notify alerts.workflow])
    end

    it "counts a key set in the global layer" do
      project_settings.save_global("alerts" => {"notify" => "say hi"})

      expect(alert_config.unset_keys("app")).to eq(%w[alerts.workflow])
    end

    it "counts a key set in the project layer, for the project and for a worktree of it" do
      project_settings.save("app", {"alerts" => {"workflow" => "gate"}})

      expect(alert_config.unset_keys("app")).to eq(%w[alerts.notify])
      expect(alert_config.unset_keys("app.worktree-x")).to eq(%w[alerts.notify])
    end

    it "counts a key set in the worktree's own layer" do
      project_settings.save("app.worktree-x", {"alerts" => {"notify" => "say hi", "workflow" => "gate"}})

      expect(alert_config.unset_keys("app.worktree-x")).to eq([])
      expect(alert_config.unset_keys("app")).to eq(%w[alerts.notify alerts.workflow])
    end

    it "reads the global layer alone for an empty name, even when a project sets the keys" do
      project_settings.save("", {"alerts" => {"notify" => "x"}})
      project_settings.save_global("alerts" => {"workflow" => "gate"})

      expect(alert_config.unset_keys("")).to eq(%w[alerts.notify])
      expect(alert_config.unset_keys(nil)).to eq(%w[alerts.notify])
    end

    it "lets a config file that cannot be parsed through" do
      FileUtils.mkdir_p(File.join(dir, "projects"))
      File.write(File.join(dir, "projects", "app.yml"), "a: [\n")

      expect { alert_config.unset_keys("app") }.to raise_error(Workspace::ConfigParseError)
    end

    it "lets a malformed global file through for a workspace, though for_workspace still reads it as empty" do
      File.write(File.join(dir, "config.yml"), "a: [\n")

      expect { alert_config.unset_keys("app") }.to raise_error(Workspace::ConfigParseError)
      expect { alert_config.unset_keys("") }.to raise_error(Workspace::ConfigParseError)
      expect(alert_config.for_workspace("app")).to eq(notify: nil, idle_after: 600, workflow: [])
    end

    it "resolves a worktree to its parent project through the lineage" do
      root = Dir.mktmpdir("ws-alert-root")
      project_config = instance_double(Workspace::ProjectConfig, project_root_for: root)
      lineage = instance_double(Workspace::WorkspaceLineage, resolve: Workspace::WorkspaceLineage::Lineage.new(name: "app"))
      resolving = described_class.new(config_resolver: Workspace::ConfigResolver.new(project_settings: project_settings), project_config: project_config, lineage: lineage)
      project_settings.save("app", {"alerts" => {"notify" => "say hi"}})

      expect(resolving.unset_keys("app-PROJ-1")).to eq(%w[alerts.workflow])
    ensure
      FileUtils.remove_entry(root)
    end
  end

  describe "a worktree workspace with no lineage wired" do
    it "reads the worktree's own file over the parent project's, key by key" do
      project_settings.save("app", {"alerts" => {"notify" => "notify-project", "idle_after" => "2m"}})
      project_settings.save("app.worktree-x", {"alerts" => {"idle_after" => "9m"}})

      expect(alert_config.for_workspace("app.worktree-x")).to eq(notify: "notify-project", idle_after: 540.0, workflow: [])
    end
  end
end
