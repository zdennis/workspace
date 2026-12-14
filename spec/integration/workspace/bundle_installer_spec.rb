require "spec_helper"
require "tmpdir"

# The installer over a real planner, bundle store, library and settings directory in a temporary
# directory. Only what would start a process is stubbed.
RSpec.describe Workspace::BundleInstaller do
  around do |example|
    Dir.mktmpdir("bundle-installer") do |dir|
      @root = File.realpath(dir)
      example.run
    end
  end

  let(:state_dir) { File.join(@root, "state") }
  let(:config_dir) { File.join(@root, "config") }
  let(:checkout) { make_checkout("shop") }
  let(:bundle) { File.join(@root, "bundle") }
  let(:config) do
    instance_double(Workspace::Config, workspace_config_dir: config_dir, workspace_projects_dir: File.join(config_dir, "projects"),
      workflows_dir: File.join(config_dir, "workflows"), project_workflows_dir: nil, library_dir: File.join(config_dir, "library"),
      builtin_workflows_dir: File.join(PROJECT_ROOT, "lib/workflows"), builtin_library_dir: File.join(PROJECT_ROOT, "lib/library"))
  end
  let(:store) { Workspace::BundleStore.new(state_dir: state_dir) }
  let(:settings) { Workspace::ProjectSettings.new(config: config) }
  let(:library) do
    Workspace::Library.new(config: config, lineage: Workspace::WorkspaceLineage.new(rev_parse: ->(*) {}),
      project_config: instance_double(Workspace::ProjectConfig, exists?: false))
  end
  let(:library_installer) do
    Workspace::LibrarySourceInstaller.new(source_dirs: nil, fetcher: nil, store: library.global_store, state_dir: state_dir)
  end
  let(:settings_file) { Workspace::BundleSettingsFile.new(project_settings: settings, file_backup: Workspace::FileBackup.new(output: StringIO.new)) }
  let(:git) { Workspace::Git.new }
  let(:workflow_project) do
    instance_double(Workspace::WorkflowProject).tap do |double|
      allow(double).to receive(:for_directory) do |dir|
        name = dir[%r{/checkouts/([^/]+)}, 1]
        Workspace::WorkflowProject::Resolved.new(project: name, registered: true) if name
      end
    end
  end
  let(:commit) { +("a" * 40) }
  let(:gh) { ->(*, **) { raise "no gh call expected" } }
  let(:fetcher) { Workspace::BundleFetcher.new(runner: gh, home: @root) }
  let(:planner) do
    Workspace::BundlePlanner.new(store: store, fetcher: fetcher, library_installer: library_installer,
      project_defaults: Workspace::ProjectDefaults.new(config: nil, git: git, repo_remote: nil, project_settings: settings),
      project_settings: settings, needs: Workspace::WorkflowNeeds.new(git: git, library: library, features: {"workflow" => 3}),
      workflow_project: workflow_project, git: git, config: config, workflow_sources: -> { [] })
  end
  let(:times) { [Time.utc(2026, 12, 14, 18), Time.utc(2026, 12, 15, 18), Time.utc(2026, 12, 16, 18)] }
  let(:installer) do
    described_class.new(store: watched(store, :save, :swap_snapshot), planner: watched(planner, :call),
      library_installer: watched(library_installer, :apply_directory), settings_file: watched(settings_file, :write), clock: -> { times.shift })
  end
  # Each is called with the name of a step the installer took, after it.
  let(:after_step) { [] }
  let(:files) do
    {
      "bundle.yml" => "id: team\nversion: \"1.0\"\n",
      "workflows/ship.yml" => workflow("bin/test"),
      "workflows/old.yml" => workflow("bin/old"),
      "workflows/steps/lint.yml" => "steps:\n  lint:\n    prompt: Lint it.\n    status: bin/lint\n",
      "library/play/review.md" => "# Review\n",
      "library/play/gone.md" => "# Gone\n",
      "library/skill/deploy/SKILL.md" => "# Deploy\n",
      "project-defaults/project.yml" => "commands:\n  test: bin/test\nlocks:\n  idle_grace: 5m\n"
    }
  end
  # A new version: changed, added and dropped parts of every kind.
  let(:changes) do
    {
      "bundle.yml" => "id: team\nversion: \"2.0\"\n",
      "workflows/ship.yml" => workflow("bin/test --all"),
      "workflows/old.yml" => nil,
      "workflows/fresh.yml" => workflow("bin/fresh"),
      "library/play/review.md" => "# Review 2\n",
      "library/play/gone.md" => nil,
      "library/play/fresh.md" => "# Fresh\n",
      "project-defaults/project.yml" => "commands:\n  test: bin/test --all\n  lint: bin/lint\n"
    }
  end

  # The object itself, with the hooks called after each of the methods.
  def watched(object, *methods)
    hooks = after_step
    Class.new(SimpleDelegator) {
      methods.each do |name|
        define_method(name) { |*args, **options| super(*args, **options).tap { hooks.each { |hook| hook.call(name) } } }
      end
    }.new(object)
  end

  def workflow(command) = "title: Ship\nsteps:\n  test:\n    prompt: Test it.\n    status: #{command}\n"

  def make_checkout(name)
    File.join(@root, "checkouts", name).tap { |dir| FileUtils.mkdir_p(File.join(dir, ".git")) }
  end

  def write_bundle(changes = {})
    FileUtils.rm_rf(bundle)
    files.merge(changes).compact.each do |path, text|
      FileUtils.mkdir_p(File.dirname(File.join(bundle, path)))
      File.write(File.join(bundle, path), text)
    end
  end

  def install(source: bundle, working_dir: checkout, **options) = installer.install(source, working_dir: working_dir, **options)

  def refusal(**options)
    install(**options)
    nil
  rescue Workspace::Error => e
    e
  end

  # Every path, with each file's bytes, time and inode.
  def tree(base = @root)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: base).sort
      .to_h { |path| [path, (stat = File.stat(File.join(base, path))).file? ? [File.binread(File.join(base, path)), stat.mtime, stat.ino] : nil] }
  end

  # What an install leaves, without the times, the backups and the lock files.
  def result
    {
      record: store.find("team").except("installed_at"),
      snapshot: tree(store.snapshot_dir("team")).transform_values { |each| each&.first },
      library: tree(library.global_store.dir).transform_values { |each| each&.first },
      settings: settings.load("shop")
    }
  end

  def outcomes(rows, name = "name") = rows.to_h { |row| [row[name], row["outcome"]] }

  def backups = Dir.glob(File.join(config_dir, "projects/*.workspace-backup-*"))

  describe "a first install" do
    before { write_bundle }

    it "writes every part and the record, and says so" do
      report = install(yes: true)

      expect(report).to include("id" => "team", "version" => "1.0", "source" => bundle, "ref" => nil, "commit" => nil, "outcome" => "installed",
        "dry_run" => false, "skipped_projects" => [], "warnings" => [], "backups" => [])
      expect(outcomes(report["workflows"])).to eq("old" => "installed", "ship" => "installed")
      expect(outcomes(report["steps"])).to eq("lint" => "installed")
      expect(outcomes(report["library"], "ref")).to eq("play/gone" => "installed", "play/review" => "installed", "skill/deploy" => "installed")
      expect(report["projects"]).to eq([{"project" => "shop", "path" => settings.project_config_path("shop"), "settings" => [
        {"key" => "commands.test", "outcome" => "set", "old" => nil, "new" => "bin/test", "wanted" => "bin/test"},
        {"key" => "locks.idle_grace", "outcome" => "set", "old" => nil, "new" => "5m", "wanted" => "5m"}
      ]}])
      expect(report["commands"]).to include("place" => "workflows/ship.yml steps.test.status", "change" => "new", "old" => nil, "new" => "bin/test")

      expect(result[:snapshot].compact).to eq(files)
      expect(File.read(library.global_store.path_for("play", "review"))).to eq("# Review\n")
      expect(settings.load("shop")).to eq("commands" => {"test" => "bin/test"}, "locks" => {"idle_grace" => "5m"})
      expect(store.find("team")).to include("state" => "installed", "installed_at" => "2026-12-14T18:00:00Z")
      expect(File.exist?(store.staging_dir)).to be false
    end

    it "can be printed as JSON as it is" do
      report = install(yes: true)
      expect(JSON.parse(JSON.generate(report))).to eq(report)
    end

    it "writes nothing the second time, not even the record" do
      install(yes: true)
      before = tree

      report = install

      expect(tree).to eq(before)
      expect(report).to include("outcome" => "unchanged", "commands" => [], "backups" => [])
      expect(outcomes(report["workflows"]).values.uniq).to eq(["unchanged"])
    end

    it "backs up settings that were there, and keeps and names another value" do
      settings.save("shop", "commands" => {"test" => "mine"})

      report = install(yes: true)

      expect(settings.load("shop")).to eq("commands" => {"test" => "mine"}, "locks" => {"idle_grace" => "5m"})
      expect(report["backups"]).to eq(backups)
      expect(YAML.load_file(backups.first)).to eq("commands" => {"test" => "mine"})
      expect(report["warnings"]).to eq([{"code" => "bundle_setting_kept",
                                         "message" => 'commands.test in the project shop stays "mine"; the bundle has "bin/test".'}])
      expect(store.find("team")["projects"]["shop"]["settings"].keys).to eq(["locks.idle_grace"])
    end
  end

  describe "the command gate" do
    before { write_bundle }

    it "refuses new commands, naming every one and --yes, and installs nothing" do
      error = refusal

      expect(error).to have_attributes(code: "confirmation_required", retry: {"flags" => ["--yes"], "destructive" => false})
      expect(error.details).to include("bundle" => "team", "source" => bundle, "prompt" => "Accept 4 new or changed commands of the bundle team?")
      expect(error.details).to include("ref" => nil, "commit" => nil)
      expect(error.details["commands"].map { |row| row.values_at("place", "change", "new") }).to include(
        ["workflows/ship.yml steps.test.status", "new", "bin/test"], ["workflows/steps/lint.yml steps.lint.status", "new", "bin/lint"],
        ["project-defaults/project.yml commands.test", "new", "bin/test"]
      )
      expect(Dir.children(File.join(state_dir, ".bundles"))).to eq(["install.lock"])
      expect(Dir.exist?(config_dir)).to be false
    end

    it "keeps the installed version when a command changed, and shows the old text" do
      install(yes: true)
      before = tree(config_dir).merge(tree(state_dir))
      write_bundle("workflows/ship.yml" => workflow("bin/test --all"))

      error = refusal

      expect(error.details["commands"]).to eq([{"place" => "workflows/ship.yml steps.test.status", "change" => "changed", "old" => "bin/test", "new" => "bin/test --all"}])
      expect(tree(config_dir).merge(tree(state_dir))).to eq(before)
    end

    it "asks nothing for a removed command" do
      install(yes: true)
      write_bundle("workflows/old.yml" => nil)
      expect(install).to include("outcome" => "updated", "commands" => [hash_including("change" => "removed", "old" => "bin/old")])
    end

    it "lists the commands in a dry run, and installs nothing" do
      report = install(dry_run: true)

      expect(report).to include("outcome" => "installed", "dry_run" => true, "backups" => [])
      expect(report["commands"].size).to eq(4)
      expect(Dir.children(File.join(state_dir, ".bundles"))).to eq(["install.lock"])
      expect(Dir.exist?(config_dir)).to be false
    end
  end

  describe "a new version" do
    before do
      write_bundle
      install(yes: true)
      write_bundle(changes)
    end

    it "replaces what changed and takes out what was dropped" do
      report = install(yes: true)

      expect(report).to include("outcome" => "updated", "version" => "2.0", "backups" => backups)
      expect(outcomes(report["workflows"])).to eq("fresh" => "installed", "old" => "removed", "ship" => "updated")
      expect(outcomes(report["library"], "ref")).to eq("play/fresh" => "installed", "play/gone" => "removed", "play/review" => "updated", "skill/deploy" => "unchanged")
      expect(outcomes(report["projects"].first["settings"], "key")).to eq("commands.lint" => "set", "commands.test" => "set", "locks.idle_grace" => "unset")
      expect(library.global_store.find("play", "gone")).to be_nil
      expect(settings.load("shop")).to eq("commands" => {"test" => "bin/test --all", "lint" => "bin/lint"})
      expect(store.workflow_dirs.transform_values { |dir| Dir.children(dir).sort }).to eq("team" => %w[fresh.yml ship.yml steps])
      expect(store.find("team")).to include("version" => "2.0", "installed_at" => "2026-12-15T18:00:00Z")
      expect(backups.size).to eq(1)
    end

    it "reaches every project that has the bundle" do
      write_bundle
      install(working_dir: make_checkout("blog"), yes: true)
      write_bundle(changes)

      report = install(yes: true)

      expect(report["projects"].map { |row| row["project"] }).to eq(%w[blog shop])
      expect(%w[blog shop].map { |name| settings.load(name).dig("commands", "test") }).to eq(["bin/test --all"] * 2)
      expect(report["backups"].size).to eq(2)
    end
  end

  # Each write step of an install, in order, as the method that does it and how many times it was called.
  steps = {
    "the installing record" => [:save, 1],
    "the library" => [:apply_directory, 1],
    "the snapshot" => [:swap_snapshot, 1],
    "the settings" => [:write, 1],
    "the installed record" => [:save, 2]
  }

  def stop_after(method, count, with: Interrupt)
    calls = 0
    after_step << lambda do |name|
      calls += 1 if name == method
      raise with if name == method && calls == count
    end
  end

  describe "an install that was interrupted" do
    # What the same install leaves when nothing stops it.
    def uninterrupted
      install(yes: true)
      result.tap { yield }
    end

    steps.each do |name, step|
      it "is finished by running a first install again without --yes, after #{name}" do
        write_bundle
        wanted = uninterrupted { [state_dir, config_dir].each { |dir| FileUtils.rm_rf(dir) } }
        stop_after(*step)
        expect { install(yes: true) }.to raise_error(Interrupt)
        expect(File.exist?(store.staging_dir)).to be false

        install

        expect(result).to eq(wanted)
        expect(store.find("team")["state"]).to eq("installed")
      end

      it "is finished by running an update again without --yes, after #{name}" do
        write_bundle
        install(yes: true)
        saved = File.join(@root, "saved")
        FileUtils.mkdir_p(saved)
        FileUtils.cp_r([state_dir, config_dir], saved)
        write_bundle(changes)
        wanted = uninterrupted do
          [state_dir, config_dir].each { |dir| FileUtils.rm_rf(dir) }
          FileUtils.cp_r(Dir.children(saved).map { |each| File.join(saved, each) }, @root)
        end
        stop_after(*step)
        expect { install(yes: true) }.to raise_error(Interrupt)

        install

        expect(result).to eq(wanted)
      end
    end

    it "asks again only for what changed since the commands were accepted" do
      write_bundle
      stop_after(:save, 1)
      expect { install(yes: true) }.to raise_error(Interrupt)
      write_bundle("workflows/ship.yml" => workflow("bin/other"))

      expect(refusal.details["commands"].map { |row| row.values_at("old", "new") }).to eq([["bin/test", "bin/other"]])
    end

    it "still counts as a first install" do
      write_bundle
      stop_after(:apply_directory, 1)
      expect { install(yes: true) }.to raise_error(Interrupt)
      expect(install).to include("outcome" => "installed")
    end
  end

  it "reports a file that can't be written as an error that a second run recovers from" do
    write_bundle
    stop_after(:apply_directory, 1, with: Errno::ENOSPC)

    error = refusal(yes: true)

    expect(error).to have_attributes(code: "bundle_install_failed", details: {"source" => bundle, "reason" => "No space left on device", "backups" => []})
    expect(File.exist?(store.staging_dir)).to be false
    expect(install).to include("outcome" => "installed")
  end

  it "leaves settings alone that changed after the plan was made, and finishes with a second run" do
    write_bundle
    edit = ->(name) { settings.save("shop", "commands" => {"test" => "mine"}) if name == :swap_snapshot }
    after_step << edit

    expect(refusal(yes: true)).to have_attributes(code: "bundle_settings_changed")
    expect(settings.load("shop")).to eq("commands" => {"test" => "mine"})
    expect(store.find("team")["state"]).to eq("installing")

    after_step.clear
    install

    expect(settings.load("shop")).to eq("commands" => {"test" => "mine"}, "locks" => {"idle_grace" => "5m"})
    expect(store.find("team")["state"]).to eq("installed")
  end

  it "names the backups made before a settings file that changed" do
    write_bundle
    install(working_dir: make_checkout("blog"), yes: true)
    settings.save("shop", "commands" => {"lint" => "mine"})
    write_bundle(changes)
    after_step << ->(name) { settings.save("shop", "commands" => {"lint" => "other"}) if name == :write }

    error = refusal(yes: true)

    expect(error.code).to eq("bundle_settings_changed")
    expect(error.details["backups"]).to match([start_with(settings.project_config_path("blog"))])
  end

  it "holds the install lock from the plan to the last write" do
    write_bundle
    held = []
    lock = File.join(state_dir, ".bundles/install.lock")
    after_step << ->(name) { File.open(lock) { |file| held << [name, !file.flock(File::LOCK_EX | File::LOCK_NB)] } }

    install(yes: true)

    expect(held).to eq(%i[call save apply_directory swap_snapshot write save].map { |name| [name, true] })
  end

  it "removes the staging directory when the bundle is refused" do
    write_bundle("project-defaults/project.yml" => "hooks:\n  post_launch: x\n")
    expect(refusal(yes: true).code).to eq("bundle_forbidden")
    expect(Dir.children(File.join(state_dir, ".bundles"))).to eq(["install.lock"])
  end

  it "accepts only the expected id, and leaves out a key the person deleted in a refresh" do
    write_bundle
    install(yes: true)
    settings.save("shop", "commands" => {"test" => "bin/test"})

    expect(refusal(expected_id: "other").code).to eq("bundle_invalid")
    report = install(expected_id: "team", refresh: true)

    expect(report["outcome"]).to eq("unchanged")
    expect(settings.load("shop")).to eq("commands" => {"test" => "bin/test"})
  end

  context "with a source that has a commit" do
    # A local source, answered as a GitHub one is.
    let(:fetcher) do
      commit = self.commit
      Class.new(SimpleDelegator) {
        define_method(:fetch) do |*args, **options, &block|
          super(*args, **options, &block).tap { |result| result.ref, result.commit = "main", commit.dup }
        end
      }.new(Workspace::BundleFetcher.new(runner: gh, home: @root))
    end

    it "records a newer commit of the same files and keeps the time of the install" do
      write_bundle
      install(yes: true)
      commit.replace("b" * 40)
      before = [tree(config_dir), tree(store.snapshot_dir("team"))]

      expect(install).to include("outcome" => "unchanged", "commit" => "b" * 40)

      expect([tree(config_dir), tree(store.snapshot_dir("team"))]).to eq(before)
      expect(store.find("team")).to include("commit" => "b" * 40, "installed_at" => "2026-12-14T18:00:00Z")
    end
  end
end
