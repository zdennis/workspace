require "spec_helper"
require "delegate"
require "tmpdir"
require "yaml"

# The remover over a real bundle store, library and settings directory in a temporary directory.
RSpec.describe Workspace::BundleRemover do
  around do |example|
    Dir.mktmpdir("bundle-remover") do |dir|
      @root = File.realpath(dir)
      example.run
    end
  end

  let(:state_dir) { File.join(@root, "state") }
  let(:config) { instance_double(Workspace::Config, workspace_config_dir: File.join(@root, "config")) }
  let(:store) { Workspace::BundleStore.new(state_dir: state_dir) }
  let(:library) { Workspace::LibraryStore.new(dir: File.join(@root, "config/library"), scope: "global") }
  let(:library_installer) { Workspace::LibrarySourceInstaller.new(source_dirs: nil, fetcher: nil, store: library, state_dir: state_dir) }
  let(:settings) { Workspace::ProjectSettings.new(config: config) }
  let(:catalog) do
    config = instance_double(Workspace::Config, workflows_dir: File.join(@root, "config/workflows"), project_workflows_dir: nil,
      workspace_projects_dir: File.join(@root, "config/projects"), builtin_workflows_dir: File.join(@root, "presets"))
    Workspace::WorkflowCatalog.new(config: config, bundles: -> { store.workflow_dirs })
  end
  let(:settings_file) do
    Workspace::BundleSettingsFile.new(project_settings: settings, file_backup: Workspace::FileBackup.new(output: StringIO.new))
  end
  let(:remover) { remover_with }
  # Passes every call on to the real object, after the block given for that method.
  let(:hooked) do
    Class.new(SimpleDelegator) do
      def initialize(object, hooks)
        super(object)
        @hooks = hooks
      end

      def method_missing(name, ...)
        @hooks[name]&.call
        super
      end

      def respond_to_missing?(...) = super
    end
  end

  let(:defaults) { {"commands" => {"test" => "bin/test"}} }

  def settings_path(project = "shop") = settings.project_config_path(project)

  def remover_with(**changed)
    described_class.new(store: store, library_installer: library_installer, project_settings: settings, settings_file: settings_file,
      parts_in_use: Workspace::BundlePartsInUse.new(catalog: catalog), **changed)
  end

  def put(path, text)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def record_of(id, **changes)
    {"id" => id, "version" => "1.0", "source" => "/src/#{id}", "ref" => nil, "commit" => nil, "state" => "installed", "digest" => "d",
     "workflows" => {}, "library" => {}, "projects" => {}, "commands" => {}, "checkout" => nil,
     "installed_at" => "2026-12-14T18:00:00Z"}.merge(changes.transform_keys(&:to_s))
  end

  # Installs a bundle with a workflow, a play, a skill and one setting in each project, by the installer's rules.
  def install(id = "team", workflow: "ship", play: "review", skill: "deploy", projects: %w[shop], wanted: defaults, state: "installed")
    staged = store.staging_dir
    put(File.join(staged, "workflows/#{workflow}.yml"), "title: Ship\n")
    put(File.join(staged, "workflows/steps/lint.yml"), "steps: {}\n")
    put(File.join(staged, "library/play/#{play}.md"), "# Review\n")
    put(File.join(staged, "library/skill/#{skill}/SKILL.md"), "# Deploy\n")
    put(File.join(staged, "library/skill/#{skill}/scripts/run"), "run\n")
    checked = library_installer.check_directory(File.join(staged, "library"), owned: {})
    library_installer.apply_directory(checked)
    entries = projects.to_h do |name|
      existing = settings.existing_name(name)
      result = Workspace::BundleSettings.plan(current: existing ? settings.load(existing) : {}, wanted: wanted, recorded: {}, repair: true)
      settings.save(existing || name, result.settings) if result.change?
      [name, {"checkout" => nil, "created_file" => existing.nil?, "settings" => result.installed_record}]
    end
    digest = Workspace::LibraryStore.digest(File.join(staged, "workflows/#{workflow}.yml"))
    store.swap_snapshot(id, staged)
    store.save(record_of(id, state: state, workflows: {workflow => {"digests" => [digest]}}, library: checked.installed_record, projects: entries))
  end

  # Every file but the locks and the empty record, with its bytes. Directories left empty don't count.
  def tree
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @root).sort.reject { |path| path.end_with?(".lock") || path == "state/.bundles/bundles.json" }
      .select { |path| File.file?(File.join(@root, path)) }.to_h { |path| [path, File.binread(File.join(@root, path))] }
  end

  # Every file, the record and the locks too, with its bytes, time and inode.
  def exact_tree
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @root).sort.map { |path| [path, File.lstat(File.join(@root, path))] }
      .to_h { |path, stat| [path, stat.file? ? [File.binread(File.join(@root, path)), stat.mtime, stat.ino] : stat.ftype] }
  end

  def backups = Dir.glob("#{@root}/config/projects/*.workspace-backup-*").sort

  def outcomes(rows, key) = rows.to_h { |row| row.values_at(key, "outcome") }

  def setting_outcomes(result, project = "shop")
    outcomes(result["projects"].find { |row| row["project"] == project }["settings"], "key")
  end

  def refusal
    yield
    nil
  rescue Workspace::Error => e
    e
  end

  it "gives back the tree from before the install" do
    library.write("play", "mine", "# Mine\n")
    put(settings_path("blog"), YAML.dump("layouts" => {"wide" => "x"}))
    before = tree
    install(projects: %w[blog shop])
    expect(tree.keys - before.keys).to include("config/library/play/review.md", "config/projects/shop.yml", "state/.bundles/snapshots/team/workflows/ship.yml")

    result = remover.remove("team")

    expect(tree.except(*backups.map { |path| path.delete_prefix("#{@root}/") })).to eq(before)
    expect(store.all).to eq([])
    expect(result).to eq(
      "id" => "team", "version" => "1.0", "dry_run" => false,
      "workflows" => [{"name" => "ship", "outcome" => "removed"}], "steps" => [{"name" => "lint", "outcome" => "removed"}],
      "library" => [{"ref" => "play/review", "outcome" => "removed"}, {"ref" => "skill/deploy", "outcome" => "removed"}],
      "projects" => [
        {"project" => "blog", "path" => settings_path("blog"), "file" => "written", "settings" => [{"key" => "commands.test", "outcome" => "removed", "old" => "bin/test", "new" => nil}]},
        {"project" => "shop", "path" => settings_path, "file" => "deleted", "settings" => [{"key" => "commands.test", "outcome" => "removed", "old" => "bin/test", "new" => nil}]}
      ],
      "warnings" => [], "backups" => backups
    )
    expect(backups.map { |path| YAML.load_file(path) }).to eq([{"layouts" => {"wide" => "x"}}.merge(defaults)])
  end

  it "answers the same rows in a dry run and changes nothing" do
    put(settings_path("blog"), YAML.dump("layouts" => {"wide" => "x"}))
    install(projects: %w[blog shop])
    put(File.join(store.staging_dir, "bundle.yml"), "id: other\n")
    store.with_lock {} # makes the lock file, the one thing a dry run may add
    before = exact_tree

    dry = remover.remove("team", dry_run: true)

    expect(exact_tree).to eq(before)
    expect(dry).to include("dry_run" => true, "backups" => [])
    expect(remover.remove("team").except("dry_run", "backups")).to eq(dry.except("dry_run", "backups"))
  end

  it "refuses an id no installed bundle has, naming the installed ones" do
    install
    before = tree
    ["nope", "../team"].each do |id|
      expect(refusal { remover.remove(id) }).to have_attributes(code: "bundle_not_found", details: {"bundle" => id, "installed" => ["team"]})
    end
    expect(tree).to eq(before)
  end

  it "holds the install lock from the first read to the last write" do
    install
    lock = File.join(state_dir, ".bundles/install.lock")
    free = -> { File.open(lock, File::RDWR | File::CREAT) { |file| file.flock(File::LOCK_EX | File::LOCK_NB) } }
    seen = []
    look = -> { seen << free.call }

    remover_with(store: hooked.new(store, {find: look, delete: look})).remove("team")

    expect(seen).to eq([false, false])
    expect(free.call).to eq(0)
  end

  describe "what is not the bundle's" do
    it "keeps edited library entries and the person's links" do
      install
      put(File.join(library.path_for("skill", "deploy"), "scripts/run"), "mine\n")
      target = File.join(@root, "elsewhere.md")
      File.write(target, "# Review\n")
      File.delete(library.path_for("play", "review"))
      library.link("play", "review", target)

      result = remover.remove("team")

      expect(outcomes(result["library"], "ref")).to eq("play/review" => "kept", "skill/deploy" => "kept")
      expect(File.read(File.join(library.path_for("skill", "deploy"), "scripts/run"))).to eq("mine\n")
      expect(File.readlink(library.path_for("play", "review"))).to eq(target)
      expect(store.find("team")).to be_nil
    end

    it "keeps entries and settings that were there before the bundle, as shared" do
      library.write("play", "review", "# Review\n")
      put(settings_path, YAML.dump(defaults))
      install
      before = File.binread(settings_path)

      result = remover.remove("team")

      expect(outcomes(result["library"], "ref")).to eq("play/review" => "shared", "skill/deploy" => "removed")
      expect(setting_outcomes(result)).to eq("commands.test" => "shared")
      expect(result["projects"].first["file"]).to eq("unchanged")
      expect(result["backups"]).to eq([])
      expect(File.binread(settings_path)).to eq(before)
      expect(library.read("play", "review")).to eq("# Review\n")
    end

    it "keeps a setting the person changed, and the file it is in" do
      install(wanted: {"commands" => {"test" => "bin/test", "lint" => "bin/lint"}})
      settings.save("shop", "commands" => {"test" => "bin/mine", "lint" => "bin/lint"})

      result = remover.remove("team")

      expect(setting_outcomes(result)).to eq("commands.lint" => "removed", "commands.test" => "kept")
      expect(result["projects"].first["file"]).to eq("written")
      expect(settings.load("shop")).to eq("commands" => {"test" => "bin/mine"})
    end

    it "leaves another bundle as it was" do
      install("other", workflow: "fix", play: "other", skill: "other", wanted: {"commands" => {"lint" => "bin/lint"}})
      other = store.find("other")
      files = tree
      install

      remover.remove("team")

      expect(store.all).to eq([other])
      expect(tree.reject { |path, _| path.include?("workspace-backup") }).to eq(files)
    end

    it "leaves an entry of a listed source as it was" do
      library.write("play", "source", "# From a source\n")
      put(File.join(state_dir, ".library-sources/x/play/source.md"), "# From a source\n")
      files = tree
      install

      remover.remove("team")

      expect(tree).to eq(files)
    end
  end

  describe "the settings file the bundle made" do
    before { install }

    it "is deleted when only the empty stub is left" do
      settings.save("shop", {"hooks" => {}, "layouts" => {}}.merge(defaults))
      expect(remover.remove("team")["projects"].first["file"]).to eq("deleted")
      expect(File.exist?(settings_path)).to be false
    end

    it "is deleted when the person took the bundle's keys out already" do
      settings.save("shop", {"hooks" => {}, "layouts" => {}})
      result = remover.remove("team")
      expect(result["projects"].first).to include("file" => "deleted", "settings" => [{"key" => "commands.test", "outcome" => "absent", "old" => nil, "new" => nil}])
      expect(File.exist?(settings_path)).to be false
    end

    it "stays when it holds anything else" do
      settings.save("shop", {"hooks" => {"post_launch" => "x"}}.merge(defaults))
      result = remover.remove("team")
      expect(result["projects"].first["file"]).to eq("written")
      expect(settings.load("shop")).to eq("hooks" => {"post_launch" => "x"})
      expect(result["backups"].size).to eq(1)
    end

    it "is backed up when the person wrote a comment in it" do
      File.write(settings_path, "# ask Ann before changing\ncommands:\n  test: bin/test\n")
      result = remover.remove("team")
      expect(result["projects"].first["file"]).to eq("deleted")
      expect(result["backups"].map { |path| File.read(path) }).to contain_exactly(include("# ask Ann"))
      expect(File.exist?(settings_path)).to be false
    end

    it "is backed up when the comment comes while the removal is going on" do
      commenting = hooked.new(settings_file, {delete: -> { File.write(settings_path, "# ask Ann\n", mode: "a") }})
      result = remover_with(settings_file: commenting).remove("team")
      expect(result["backups"].map { |path| File.read(path) }).to contain_exactly(end_with("# ask Ann\n"))
      expect(File.exist?(settings_path)).to be false
    end

    it "is written and not deleted when it is a link now" do
      target = File.join(@root, "dotfiles.yml")
      File.rename(settings_path, target)
      File.symlink(target, settings_path)
      result = remover.remove("team")
      expect(result["projects"].first["file"]).to eq("written")
      expect(File.symlink?(settings_path)).to be false
      expect(settings.load("shop")).to eq({})
      expect(YAML.load_file(target)).to eq(defaults)
    end

    it "is absent when it is a link to nothing, which stays" do
      File.delete(settings_path)
      File.symlink(File.join(@root, "gone.yml"), settings_path)
      result = remover.remove("team")
      expect(result["projects"].first).to include("file" => "absent", "settings" => [include("outcome" => "absent")])
      expect(File.readlink(settings_path)).to eq(File.join(@root, "gone.yml"))
      expect(store.all).to eq([])
    end
  end

  it "finds a settings file whose name has other letter case" do
    put(settings_path("Shop"), YAML.dump("layouts" => {"wide" => "x"}))
    install
    result = remover.remove("team")
    expect(setting_outcomes(result)).to eq("commands.test" => "removed")
    expect(YAML.load_file(settings_path("Shop"))).to eq("layouts" => {"wide" => "x"})
  end

  it "takes parts that are gone for absent" do
    install
    File.delete(settings_path)
    library.delete("play", "review")
    store.delete_snapshot("team")

    result = remover.remove("team")

    expect(result["workflows"]).to eq([{"name" => "ship", "outcome" => "absent"}])
    expect(result["steps"]).to eq([])
    expect(outcomes(result["library"], "ref")).to eq("play/review" => "absent", "skill/deploy" => "removed")
    expect(result["projects"]).to eq([{"project" => "shop", "path" => settings_path, "file" => "absent", "settings" => [{"key" => "commands.test", "outcome" => "absent", "old" => nil, "new" => nil}]}])
    expect(File.exist?(settings_path)).to be false
    expect(store.all).to eq([])
  end

  describe "an interrupted install" do
    def digest_of(text) = Digest::SHA256.hexdigest(text)

    # A refresh of version 1 to version 2 that was killed: some of it is written, the rest isn't.
    it "takes back the old and the new contents, and what was staged" do
      install(wanted: {"commands" => {"test" => "v1", "lint" => "v1"}})
      library.write("play", "review", "# v2\n")
      settings.save("shop", "commands" => {"test" => "v2", "lint" => "v1"})
      File.rename(store.snapshot_dir("team"), "#{store.snapshot_dir("team")}.replaced")
      put(File.join(store.staging_dir, "library/play/review.md"), "# v2\n")
      owned = ->(*values) { {"values" => values, "ownership" => "owned"} }
      old = store.find("team")
      store.save(old.merge("state" => "installing",
        "library" => old["library"].merge(
          "play/review" => {"digests" => [digest_of("# v2\n"), digest_of("# Review\n")], "ownership" => "owned"},
          "play/new" => {"digests" => [digest_of("# New\n")], "ownership" => "owned"}
        ),
        "projects" => {"shop" => old["projects"]["shop"].merge("settings" => {"commands.test" => owned.call("v2", "v1"), "commands.lint" => owned.call("v2", "v1")})}))

      result = remover.remove("team")

      expect(outcomes(result["library"], "ref")).to eq("play/new" => "absent", "play/review" => "removed", "skill/deploy" => "removed")
      expect(setting_outcomes(result)).to eq("commands.lint" => "removed", "commands.test" => "removed")
      expect(result["workflows"]).to eq([{"name" => "ship", "outcome" => "removed"}])
      expect(tree).to eq({})
      expect(File.exist?(store.staging_dir)).to be false
      expect(store.all).to eq([])
    end

    it "is removed when nothing but its record was written" do
      store.save(record_of("team", state: "installing", installed_at: nil, workflows: {"ship" => {"digests" => ["a"]}},
        library: {"play/review" => {"digests" => ["a"], "ownership" => "owned"}},
        projects: {"shop" => {"checkout" => nil, "created_file" => true, "settings" => {"commands.test" => {"values" => ["bin/test"], "ownership" => "owned"}}}}))

      result = remover.remove("team")

      expect([result["workflows"], result["library"], result["projects"].first["settings"]].flatten.map { |row| row["outcome"] }).to all(eq("absent"))
      expect(tree).to eq({})
      expect(store.all).to eq([])
    end
  end

  describe "a workflow that others extend" do
    let(:mine) { File.join(@root, "config/workflows/mine.yml") }

    before { install }

    it "is named in a warning, in a dry run too, and goes" do
      put(mine, "extends: ship\n")
      warning = {"code" => "bundle_part_in_use", "message" => "mine extends the workflow ship, directly or through another, which this bundle holds."}

      expect(remover.remove("team", dry_run: true)["warnings"]).to eq([warning])
      expect(remover.remove("team")["warnings"]).to eq([warning])
      expect(tree.keys).to eq(["config/workflows/mine.yml"])
    end

    it "is named when the person's own of the same id builds on it" do
      put(File.join(@root, "config/workflows/ship.yml"), "extends: ship\n")
      expect(remover.remove("team", dry_run: true)["warnings"].map { |each| each["message"] }).to eq(["ship extends the workflow ship, directly or through another, which this bundle holds."])
    end

    it "names the person's own one that is in effect, though the bundle holds its id too" do
      put(File.join(store.current_snapshot_dir("team"), "workflows/deploy.yml"), "title: Deploy\n")
      store.save(store.find("team").merge("workflows" => store.find("team")["workflows"].merge("deploy" => {"digests" => ["d"]})))
      put(File.join(@root, "config/workflows/deploy.yml"), "extends: ship\n")

      expect(remover.remove("team", dry_run: true)["warnings"].map { |each| each["message"] }).to eq(["deploy extends the workflow ship, directly or through another, which this bundle holds."])
    end

    it "is joined by a step library that others import" do
      put(mine, "steps:\n  a:\n    import: lint\n")
      put(File.join(store.current_snapshot_dir("team"), "workflows/kid.yml"), "steps:\n  a:\n    import: lint\n")

      expect(remover.remove("team")["warnings"]).to eq([{"code" => "bundle_part_in_use", "message" => "mine imports the step library lint, which this bundle holds."}])
    end

    it "is not, when only the bundle itself extends it or the person's own ship is in effect" do
      put(File.join(store.current_snapshot_dir("team"), "workflows/kid.yml"), "extends: ship\n")
      store.save(store.find("team").merge("workflows" => store.find("team")["workflows"].merge("kid" => {"digests" => ["d"]})))
      expect(remover.remove("team", dry_run: true)["warnings"]).to eq([])

      put(mine, "extends: ship\n")
      put(File.join(@root, "config/workflows/ship.yml"), "title: Mine\n")
      expect(remover.remove("team", dry_run: true)["warnings"]).to eq([])
    end
  end

  # A removal that stops after the settings, after the snapshot, partway through the library, or before the record.
  describe "a removal that fails partway" do
    before { install(projects: %w[blog shop]) }

    # Raises at the call of that number.
    def failing(object, method, on)
      calls = 0
      hooked.new(object, {method => -> { raise Errno::EACCES, "no" if (calls += 1) == on }})
    end

    def expect_finished_by_another_run(**changed)
      error = refusal { remover_with(**changed).remove("team") }
      expect(error).to have_attributes(code: "bundle_remove_failed", details: include("bundle" => "team", "reason" => /no/))
      expect(store.find("team")["state"]).to eq("removing")

      remover.remove("team")
      expect(tree).to eq({})
      expect(store.all).to eq([])
    end

    it "is finished by another run when the second settings file stayed" do
      expect_finished_by_another_run(settings_file: failing(settings_file, :delete, 2))
    end

    it "is finished by another run when the snapshot stayed" do
      expect_finished_by_another_run(store: failing(store, :delete_snapshot, 1))
    end

    it "is finished by another run when the second library entry stayed" do
      expect_finished_by_another_run(library_installer: failing(library_installer, :apply_directory, 2))
    end

    # Makes the delete of the skill fail, after the block had its way with the directory that is being deleted.
    def stop_skill_delete
      allow(FileUtils).to receive(:remove_entry).and_wrap_original do |original, path, *rest|
        next original.call(path, *rest) unless path.include?("/skill/deploy.old-")
        yield path
        raise Errno::EACCES, "no"
      end
    end

    it "puts a library entry back when nothing in it was deleted yet" do
      before = tree.select { |path, _| path.start_with?("config/library/skill/") }
      stop_skill_delete {}

      expect(refusal { remover.remove("team") }.message).not_to include(".old-")
      expect(tree.select { |path, _| path.start_with?("config/library/skill/") }).to eq(before)

      allow(FileUtils).to receive(:remove_entry).and_call_original
      expect(outcomes(remover.remove("team")["library"], "ref")).to include("skill/deploy" => "removed")
      expect(tree).to eq({})
    end

    it "names what is left of a library entry that was deleted in part" do
      stop_skill_delete { |path| File.delete(File.join(path, "SKILL.md")) }

      error = refusal { remover.remove("team") }

      left = "#{library.path_for("skill", "deploy")}.old-#{Process.pid}"
      expect(error).to have_attributes(code: "bundle_remove_failed", message: include("skill/deploy", "left in #{left}, which you can delete by hand"))
      expect(Dir.children(left)).to eq(["scripts"])
      expect(outcomes(remover.remove("team")["library"], "ref")).to include("skill/deploy" => "absent")
    end

    it "names the backups made until then" do
      settings.save("blog", defaults.merge("layouts" => {"wide" => "x"}))
      editing = hooked.new(settings_file, {delete: -> { settings.save("shop", "commands" => {"test" => "mine"}) }})

      failed = refusal { remover_with(settings_file: failing(settings_file, :delete, 1)).remove("team") }
      expect(failed.details["backups"]).to eq(backups)
      expect(backups.size).to eq(1)

      settings.save("blog", defaults.merge("layouts" => {"wide" => "x"}))
      changed = refusal { remover_with(settings_file: editing).remove("team") }
      expect(changed).to have_attributes(code: "bundle_settings_changed", details: include("project" => "shop", "path" => settings_path))
      expect(changed.details["backups"]).to eq(backups.last(1))
      expect(backups.size).to eq(2)
    end

    it "marks the record before the first file goes, and changes nothing else in it" do
      record = store.find("team")
      expect_finished_by_another_run(settings_file: hooked.new(settings_file, {delete: -> {
        expect(store.find("team")).to eq(record.merge("state" => "removing"))
        raise Errno::EACCES, "no"
      }}))
    end

    it "is finished by another run when the record stayed" do
      expect_finished_by_another_run(store: failing(store, :delete, 1))
    end
  end

  it "changes nothing when a project's settings file can't be read" do
    install(projects: %w[blog shop])
    File.write(settings_path, "a: [")
    before = tree
    expect(refusal { remover.remove("team") }).to be_a(Workspace::ConfigParseError)
    expect(tree).to eq(before)
    expect(store.find("team")).not_to be_nil
  end

  describe "an edit made while the removal is going on" do
    it "stops at a settings file that changed, and the next run keeps the edit" do
      install
      edited = {"commands" => {"test" => "bin/test"}, "layouts" => {"wide" => "x"}}
      editing = hooked.new(settings_file, {delete: -> { settings.save("shop", edited) }})

      expect(refusal { remover_with(settings_file: editing).remove("team") }.code).to eq("bundle_settings_changed")
      expect(settings.load("shop")).to eq(edited)
      expect(store.find("team")).not_to be_nil

      remover.remove("team")
      expect(settings.load("shop")).to eq("layouts" => {"wide" => "x"})
      expect(store.find("team")).to be_nil
    end

    it "keeps a library entry that changed, and takes out the others" do
      install
      editing = hooked.new(store, {delete_snapshot: -> { library.write("play", "review", "# Mine\n") }})

      result = remover_with(store: editing).remove("team")

      expect(outcomes(result["library"], "ref")).to eq("play/review" => "kept", "skill/deploy" => "removed")
      expect(library.read("play", "review")).to eq("# Mine\n")
      expect(store.find("team")).to be_nil
    end
  end
end
