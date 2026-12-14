require "spec_helper"
require "tmpdir"

RSpec.describe Workspace::ProjectDefaults do
  let(:tmpdir) { Dir.mktmpdir }
  let(:defaults_dir) { File.join(tmpdir, "defaults") }
  let(:settings_dir) { File.join(tmpdir, "cfg") }
  let(:remote) { "git@github.com:Acme/App.git" }
  let(:git) { FakeGit.new(remote_url: remote) }
  let(:dir_config) { instance_double(Workspace::ProjectDefaultsConfig, dir: defaults_dir) }
  let(:settings) { Workspace::ProjectSettings.new(config: instance_double(Workspace::Config, workspace_config_dir: settings_dir)) }
  let(:repo_remote) { Workspace::RepoRemote.new(ssh_hosts: instance_double(Workspace::SshHostResolver, hostname: nil)) }
  subject(:defaults) { described_class.new(config: dir_config, git: git, repo_remote: repo_remote, project_settings: settings) }

  after { FileUtils.rm_rf(tmpdir) }

  def write_defaults(owner, repo, text)
    path = File.join(defaults_dir, owner, repo, "project.yml")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
    path
  end

  def problems_of(&block)
    block.call
    raise "expected an error"
  rescue Workspace::Error => e
    expect(e.code).to eq("project_defaults_invalid")
    e.details["problems"]
  end

  describe ".leaves" do
    it "names each leaf by its dotted key, with lists and empty mappings as values" do
      hash = {"a" => {"b" => {"c" => [1, 2]}, "d" => nil}, "e" => {}, "f" => false}
      expect(described_class.leaves(hash)).to eq("a.b.c" => [1, 2], "a.d" => nil, "e" => {}, "f" => false)
    end
  end

  describe "#locate" do
    it "builds the path from the lowercased owner and repo" do
      expect(defaults.locate("/co")).to eq(dir: defaults_dir, owner: "acme", repo: "app", path: File.join(defaults_dir, "acme", "app", "project.yml"))
    end

    it "maps the same repo name under two owners to different paths" do
      other = described_class.new(config: dir_config, repo_remote: repo_remote, project_settings: settings,
        git: FakeGit.new(remote_url: "https://github.com/other/app"))
      expect(defaults.locate("/co")[:path]).not_to eq(other.locate("/co")[:path])
    end

    it "raises project_defaults_dir_unset when the key is unset" do
      allow(dir_config).to receive(:dir).and_return(nil)
      expect { defaults.locate("/co") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("project_defaults_dir_unset") }
    end

    it "raises repository_unknown without an origin" do
      git = FakeGit.new(remote_url: nil)
      d = described_class.new(config: dir_config, git: git, repo_remote: repo_remote, project_settings: settings)
      expect { d.locate("/co") }.to raise_error(Workspace::Error) { |e|
        expect(e.code).to eq("repository_unknown")
        expect(e.details).to eq("remote" => nil)
      }
    end

    it "raises repository_unknown, naming the remote, when the URL does not parse" do
      d = described_class.new(config: dir_config, git: FakeGit.new(remote_url: "/local/path"), repo_remote: repo_remote, project_settings: settings)
      expect { d.locate("/co") }.to raise_error(Workspace::Error) { |e| expect(e.details).to eq("remote" => "/local/path") }
    end

    it "refuses owner or repo segments of dots, which would leave the defaults directory" do
      d = described_class.new(config: dir_config, git: FakeGit.new(remote_url: "git@h:../.."), repo_remote: repo_remote, project_settings: settings)
      expect { d.locate("/co") }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("repository_unknown") }
    end
  end

  describe "#load" do
    it "reads a mapping" do
      path = write_defaults("acme", "app", "notes:\n  instructions: true\n")
      expect(defaults.load(path)).to eq("notes" => {"instructions" => true})
    end

    it "raises project_defaults_not_found for a missing file" do
      expect { defaults.load(File.join(tmpdir, "none.yml")) }.to raise_error(Workspace::Error) { |e| expect(e.code).to eq("project_defaults_not_found") }
    end

    it "reports bad YAML with its line" do
      path = write_defaults("acme", "app", "a: [1\nb: 2\n")
      problems = problems_of { defaults.load(path) }
      expect(problems.first["line"]).to be_a(Integer)
    end

    it "refuses a file that is not a mapping" do
      path = write_defaults("acme", "app", "- a\n- b\n")
      expect(problems_of { defaults.load(path) }.first["message"]).to match(/mapping/)
    end
  end

  describe "#validate" do
    it "accepts project keys, including a global-scope key a project may override" do
      hash = {"notes" => {"instructions" => true}, "workflows" => {"by_ref" => {"github_pr" => "pr-feedback"}}}
      expect(defaults.validate(hash)).to eq(hash)
    end

    it "reports an unknown key, a global-only key and a bad value together, writing nothing" do
      hash = {"nope" => {"x" => 1}, "events" => {"rotate_size" => "5MB"}, "notes" => {"instructions" => "maybe"}}
      problems = problems_of { defaults.validate(hash) }
      expect(problems.map { |p| p["key"] }).to eq(%w[nope.x events.rotate_size notes.instructions])
      expect(problems.first["message"]).to eq("unknown key")
      expect(problems[1]["message"]).to match(/global-only/)
      expect(Dir.exist?(settings_dir)).to be(false)
    end

    it "reports a top-level non-settable mapping by its own name" do
      problems = problems_of { defaults.validate({"hooks" => {"post_launch" => "x"}, "pipeline" => {"a" => {"b" => 1}}}) }
      expect(problems).to eq([
        {"key" => "hooks", "message" => "hooks is not allowed in project defaults"},
        {"key" => "pipeline", "message" => "pipeline is not allowed in project defaults"}
      ])
    end
  end

  it "refuses a dotted name at the top or nested, which would not compare equal to its nested form" do
    problems = problems_of { defaults.validate({"notes.instructions" => true, "workflows" => {"by_ref.github_pr" => "x"}}) }
    expect(problems.map { |p| p["key"] }).to eq(%w[notes.instructions workflows])
  end

  describe "#project_keys" do
    it "keeps settable keys a project may set, nested, and drops the rest" do
      settings_hash = {"hooks" => {"a" => "b"}, "layouts" => {}, "notes" => {"instructions" => true},
                       "workflows" => {"by_ref" => {"github_pr" => "x"}}, "events" => {"rotate_size" => "5MB"}}
      expect(defaults.project_keys(settings_hash)).to eq("notes" => {"instructions" => true}, "workflows" => {"by_ref" => {"github_pr" => "x"}})
    end
  end

  describe "#compare" do
    let(:hash) { {"notes" => {"instructions" => true}} }

    it "is absent without a settings file" do
      expect(defaults.compare("app", hash)).to eq(:absent)
    end

    it "matches when the project keys equal the defaults, whatever hooks the file holds" do
      settings.save("app", hash.merge("hooks" => {"x" => "y"}))
      expect(defaults.compare("app.worktree-feat", hash)).to eq(:matches)
    end

    it "differs otherwise" do
      settings.save("app", {"notes" => {"instructions" => false}})
      expect(defaults.compare("app", hash)).to eq(:differs)
    end

    it "finds a file whose name differs only in case" do
      settings.save("App", hash)
      expect(defaults.compare("app", hash)).to eq(:matches)
    end

    it "is absent for the empty hooks and layouts stub" do
      settings.ensure_exists("app")
      expect(defaults.compare("app", hash)).to eq(:absent)
    end
  end

  describe "#settings_name" do
    it "is nil without a file, for the stub and for an empty file" do
      expect(defaults.settings_name("app")).to be_nil
      settings.ensure_exists("app")
      expect(defaults.settings_name("app")).to be_nil
      File.write(settings.project_config_path("app"), "")
      expect(defaults.settings_name("app")).to be_nil
    end

    it "is the existing name when the file holds more, even with hooks filled in" do
      settings.save("App", {"hooks" => {"post_launch" => "x"}, "layouts" => {}})
      expect(defaults.settings_name("app")&.downcase).to eq("app")
    end
  end

  describe "#settings_name with a corrupt file" do
    it "returns the existing name instead of raising" do
      FileUtils.mkdir_p(File.dirname(settings.project_config_path("app")))
      File.write(settings.project_config_path("app"), "- not\n- a mapping\n")
      expect(defaults.settings_name("app")).to eq("app")
    end
  end

  describe "#load" do
    it "raises project_defaults_invalid for an unreadable file" do
      path = write_defaults("acme", "app", "a: 1\n")
      allow(YAML).to receive(:safe_load_file).with(path).and_raise(Errno::EACCES)
      problems = problems_of { defaults.load(path) }
      expect(problems).to eq([{"key" => nil, "message" => Errno::EACCES.new.message}])
    end
  end

  describe "#install_if_absent" do
    let!(:path) { write_defaults("acme", "app", "notes:\n  instructions: true\n") }

    it "saves the defaults under the normalized project name and returns a note" do
      outcome = defaults.install_if_absent("App.worktree-x", "/co")
      expect(outcome.kind).to eq(:note)
      expect(outcome.message).to include(path)
      expect(Dir.children(File.join(settings_dir, "projects"))).to eq(["app.yml"])
      expect(settings.load("app")).to eq("notes" => {"instructions" => true})
    end

    it "installs over the empty stub, under its existing name" do
      settings.save("App", {"hooks" => {}, "layouts" => {}})
      outcome = defaults.install_if_absent("app", "/co")
      expect(outcome.kind).to eq(:note)
      expect(Dir.children(File.join(settings_dir, "projects")).map(&:downcase)).to eq(["app.yml"])
      expect(settings.load("App")).to eq("notes" => {"instructions" => true})
    end

    it "leaves a corrupt settings file alone and returns nil" do
      FileUtils.mkdir_p(File.dirname(settings.project_config_path("app")))
      File.write(settings.project_config_path("app"), "- not\n- a mapping\n")
      expect(defaults.install_if_absent("app", "/co")).to be_nil
      expect(File.read(settings.project_config_path("app"))).to eq("- not\n- a mapping\n")
    end

    it "does nothing when the key is unset" do
      allow(dir_config).to receive(:dir).and_return(nil)
      expect(defaults.install_if_absent("app", "/co")).to be_nil
      expect(Dir.exist?(settings_dir)).to be(false)
    end

    it "does nothing without an origin" do
      d = described_class.new(config: dir_config, git: FakeGit.new(remote_url: nil), repo_remote: repo_remote, project_settings: settings)
      expect(d.install_if_absent("app", "/co")).to be_nil
      expect(Dir.exist?(settings_dir)).to be(false)
    end

    it "does nothing without a defaults file" do
      d = described_class.new(config: dir_config, git: FakeGit.new(remote_url: "git@github.com:acme/other"), repo_remote: repo_remote, project_settings: settings)
      expect(d.install_if_absent("app", "/co")).to be_nil
      expect(Dir.exist?(settings_dir)).to be(false)
    end

    it "does nothing when settings already exist, whatever the case of the name" do
      settings.save("App", {"hooks" => {"post_launch" => "x"}})
      expect(defaults.install_if_absent("app", "/co")).to be_nil
      expect(settings.load("App")).to eq("hooks" => {"post_launch" => "x"})
      expect(Dir.children(File.join(settings_dir, "projects"))).to eq(["App.yml"])
    end

    it "does nothing for an empty file" do
      File.write(path, "")
      expect(defaults.install_if_absent("app", "/co")).to be_nil
      expect(Dir.exist?(settings_dir)).to be(false)
    end

    [Errno::EACCES.new("denied"), IOError.new("closed stream")].each do |error|
      it "warns and writes nothing when reading the file raises #{error.class}" do
        allow(YAML).to receive(:safe_load_file).and_raise(error)
        outcome = defaults.install_if_absent("app", "/co")
        expect(outcome.kind).to eq(:warning)
        expect(outcome.message).to include("Skipped project defaults: ", error.message)
        expect(Dir.exist?(settings_dir)).to be(false)
      end
    end

    it "warns and writes nothing for an invalid file" do
      File.write(path, "nope: 1\n")
      outcome = defaults.install_if_absent("app", "/co")
      expect(outcome.kind).to eq(:warning)
      expect(outcome.message).to match(/unknown key/)
      expect(Dir.exist?(settings_dir)).to be(false)
    end
  end
end
