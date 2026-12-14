require "workspace"
require "tmpdir"
require "yaml"
require "fileutils"

RSpec.describe Workspace::ProjectSettings do
  let(:tmpdir) { Dir.mktmpdir }
  let(:config) do
    instance_double(Workspace::Config, workspace_config_dir: tmpdir)
  end
  let(:settings) { described_class.new(config: config) }

  after { FileUtils.rm_rf(tmpdir) }

  describe "#load" do
    it "returns empty hash when no config file exists" do
      expect(settings.load("nonexistent")).to eq({})
    end

    it "returns parsed YAML data" do
      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      File.write(File.join(projects_dir, "myproject.yml"), YAML.dump({"hooks" => {"post_launch" => "echo hi"}}))

      data = settings.load("myproject")
      expect(data).to eq({"hooks" => {"post_launch" => "echo hi"}})
    end

    it "raises ConfigParseError naming the file for corrupt YAML" do
      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      path = File.join(projects_dir, "bad.yml")
      File.write(path, "---\n\t\tinvalid: yaml: broken")

      expect { settings.load("bad") }.to raise_error(Workspace::ConfigParseError) { |e|
        expect(e.path).to eq(path)
        expect(e.message).to include("Cannot parse #{path}")
      }
    end

    it "raises ConfigParseError when the file is not a mapping" do
      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      File.write(File.join(projects_dir, "list.yml"), "- a\n- b\n")

      expect { settings.load("list") }.to raise_error(Workspace::ConfigParseError, /expected a mapping/)
    end

    it "raises ConfigParseError for YAML with disallowed tags or aliases" do
      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      File.write(File.join(projects_dir, "tag.yml"), "a: !ruby/object:Object {}\n")
      File.write(File.join(projects_dir, "alias.yml"), "a: &x 1\nb: *x\n")

      expect { settings.load("tag") }.to raise_error(Workspace::ConfigParseError)
      expect { settings.load("alias") }.to raise_error(Workspace::ConfigParseError)
    end

    it "keeps the Psych reason without its '(<unknown>)' prefix" do
      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      File.write(File.join(projects_dir, "bad.yml"), "a: [\n")

      expect { settings.load("bad") }.to raise_error(Workspace::ConfigParseError) { |e|
        expect(e.reason).not_to include("(<unknown>)")
      }
    end

    it "names the file once in the error message" do
      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      path = File.join(projects_dir, "bad.yml")
      File.write(path, "a: [\n")

      expect { settings.load("bad") }.to raise_error(Workspace::ConfigParseError) { |e|
        expect(e.reason).not_to include(path)
        expect(e.message.scan(path).size).to eq(1)
      }
    end

    it "returns empty hash for an empty file" do
      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      File.write(File.join(projects_dir, "empty.yml"), "")

      expect(settings.load("empty")).to eq({})
    end
  end

  describe "#save" do
    it "writes YAML to the project config path" do
      data = {"hooks" => {"post_launch" => "bin/setup"}}
      settings.save("myproject", data)

      path = File.join(tmpdir, "projects", "myproject.yml")
      expect(File.exist?(path)).to be true
      expect(YAML.safe_load_file(path)).to eq(data)
    end

    it "creates the projects directory if it does not exist" do
      settings.save("newproject", {"key" => "value"})

      path = File.join(tmpdir, "projects", "newproject.yml")
      expect(File.exist?(path)).to be true
    end
  end

  describe "#load_global" do
    it "returns empty hash when no global config exists" do
      expect(settings.load_global).to eq({})
    end

    it "returns parsed global config" do
      File.write(File.join(tmpdir, "config.yml"), YAML.dump({"layouts" => {"coding" => "layout-string"}}))

      expect(settings.load_global).to eq({"layouts" => {"coding" => "layout-string"}})
    end

    it "returns empty hash for corrupt global YAML" do
      File.write(File.join(tmpdir, "config.yml"), "---\n\t\tinvalid")

      expect(settings.load_global).to eq({})
    end

    it "returns empty hash for YAML safe_load refuses (a date)" do
      File.write(File.join(tmpdir, "config.yml"), "when: 2026-01-01\n")

      expect(settings.load_global).to eq({})
    end
  end

  describe "#load_global_strict" do
    let(:path) { File.join(tmpdir, "config.yml") }

    it "returns empty hash when no global config exists" do
      expect(settings.load_global_strict).to eq({})
    end

    it "returns parsed global config" do
      File.write(path, YAML.dump({"layouts" => {"a" => "b"}}))

      expect(settings.load_global_strict).to eq({"layouts" => {"a" => "b"}})
    end

    {"corrupt YAML" => "---\n\t\tinvalid", "a date" => "when: 2026-01-01\n", "symbol keys" => ":agent: 1\n",
     "an alias" => "a: &x 1\nb: *x\n", "a list at the top level" => "- a\n"}.each do |name, text|
      it "raises ConfigParseError naming the file for #{name}" do
        File.write(path, text)

        expect { settings.load_global_strict }.to raise_error(Workspace::ConfigParseError, /config\.yml/)
      end
    end
  end

  describe "#load_global_strict for a config out of reach" do
    let(:path) { File.join(tmpdir, "config.yml") }

    it "raises for a link to a file that isn't there, which #load_global reads as empty" do
      File.symlink(File.join(tmpdir, "dotfiles", "config.yml"), path)

      expect { settings.load_global_strict }.to raise_error(Workspace::ConfigParseError, /isn't there/)
      expect(settings.load_global).to eq({})
    end

    it "raises when the config directory is a link to one that isn't there" do
      linked = File.join(tmpdir, "linked")
      File.symlink(File.join(tmpdir, "unmounted"), linked)
      allow(config).to receive(:workspace_config_dir).and_return(linked)

      expect { settings.load_global_strict }.to raise_error(Workspace::ConfigParseError, /isn't there/)
    end

    it "raises when a directory further up is a link to one that isn't there" do
      linked = File.join(tmpdir, "dot-config")
      File.symlink(File.join(tmpdir, "unmounted"), linked)
      allow(config).to receive(:workspace_config_dir).and_return(File.join(linked, "workspace"))

      expect { settings.load_global_strict }.to raise_error(Workspace::ConfigParseError, /isn't there/)
    end

    it "raises when the directory can't be searched" do
      allow(File).to receive(:lstat).and_call_original
      allow(File).to receive(:lstat).with(path).and_raise(Errno::EACCES, path)

      expect { settings.load_global_strict }.to raise_error(Workspace::ConfigParseError, /can't be reached/)
    end

    it "reads through a link to a file that is there" do
      File.write(File.join(tmpdir, "real.yml"), YAML.dump({"a" => 1}))
      File.symlink(File.join(tmpdir, "real.yml"), path)

      expect(settings.load_global_strict).to eq({"a" => 1})
    end
  end

  describe "#with_global_lock" do
    it "refuses a global config it cannot parse and leaves the file untouched" do
      path = File.join(tmpdir, "config.yml")
      File.write(path, "---\n\t\tinvalid")

      expect { settings.with_global_lock { |d| d } }.to raise_error(Workspace::ConfigParseError, /Cannot parse #{Regexp.escape(path)}/)
      expect(File.read(path)).to eq("---\n\t\tinvalid")
    end
  end

  describe "#hook_for" do
    it "returns nil when no hooks are configured" do
      expect(settings.hook_for("myproject", "post_launch")).to be_nil
    end

    it "returns the hook script for the given event" do
      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      File.write(
        File.join(projects_dir, "myproject.yml"),
        YAML.dump({"hooks" => {"post_launch" => "echo launched"}})
      )

      expect(settings.hook_for("myproject", "post_launch")).to eq("echo launched")
    end

    it "returns nil for unconfigured events" do
      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      File.write(
        File.join(projects_dir, "myproject.yml"),
        YAML.dump({"hooks" => {"post_launch" => "echo hi"}})
      )

      expect(settings.hook_for("myproject", "post_kill")).to be_nil
    end
  end

  describe "#ensure_exists" do
    it "creates a default config when none exists" do
      settings.ensure_exists("newproject")

      path = File.join(tmpdir, "projects", "newproject.yml")
      expect(File.exist?(path)).to be true
      data = YAML.safe_load_file(path)
      expect(data).to eq({"hooks" => {}, "layouts" => {}})
    end

    it "does not overwrite an existing config" do
      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      File.write(
        File.join(projects_dir, "existing.yml"),
        YAML.dump({"hooks" => {"post_launch" => "echo hi"}})
      )

      settings.ensure_exists("existing")

      data = YAML.safe_load_file(File.join(projects_dir, "existing.yml"))
      expect(data).to eq({"hooks" => {"post_launch" => "echo hi"}})
    end
  end

  describe "#ensure_exists case" do
    let(:projects_dir) { File.join(tmpdir, "projects") }

    it "writes a new file under a lowercase name" do
      settings.ensure_exists("NewProject")

      expect(Dir.children(projects_dir)).to eq(["newproject.yml"])
    end

    it "leaves a mixed-case file already there alone" do
      FileUtils.mkdir_p(projects_dir)
      File.write(File.join(projects_dir, "Existing.yml"), YAML.dump({"hooks" => {}}))

      settings.ensure_exists("existing")

      expect(Dir.children(projects_dir)).to eq(["Existing.yml"])
    end
  end

  describe "#existing_name" do
    let(:projects_dir) { File.join(tmpdir, "projects") }

    before do
      FileUtils.mkdir_p(projects_dir)
      File.write(File.join(projects_dir, "Existing.yml"), YAML.dump({}))
    end

    it "answers the exact name" do
      expect(settings.existing_name("Existing")).to eq("Existing")
    end

    it "answers a name that differs only in case" do
      expect(Workspace::WorkspaceName.same?(settings.existing_name("existing"), "Existing")).to be(true)
    end

    it "is nil when no file matches" do
      expect(settings.existing_name("other")).to be_nil
    end
  end

  describe "#layouts_for" do
    it "returns empty hash when no layouts exist" do
      expect(settings.layouts_for("myproject")).to eq({})
    end

    it "returns global layouts when no project layouts exist" do
      File.write(File.join(tmpdir, "config.yml"), YAML.dump({"layouts" => {"coding" => "global-layout"}}))

      expect(settings.layouts_for("myproject")).to eq({"coding" => "global-layout"})
    end

    it "merges project layouts over global layouts" do
      File.write(File.join(tmpdir, "config.yml"), YAML.dump({"layouts" => {"coding" => "global", "equal" => "global-equal"}}))

      projects_dir = File.join(tmpdir, "projects")
      FileUtils.mkdir_p(projects_dir)
      File.write(
        File.join(projects_dir, "myproject.yml"),
        YAML.dump({"layouts" => {"coding" => "project-override"}})
      )

      layouts = settings.layouts_for("myproject")
      expect(layouts["coding"]).to eq("project-override")
      expect(layouts["equal"]).to eq("global-equal")
    end
  end

  describe "#project_config_path" do
    it "returns the path to the project config file" do
      expect(settings.project_config_path("myproject")).to eq(File.join(tmpdir, "projects", "myproject.yml"))
    end
  end

  describe "#global_config_path" do
    it "returns the path to the global config file" do
      expect(settings.global_config_path).to eq(File.join(tmpdir, "config.yml"))
    end
  end
end
