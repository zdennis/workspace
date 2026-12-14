require "spec_helper"
require "tmpdir"

# The planner over a real bundle store, library, settings directory and workflow catalog in a
# temporary directory. Only what would start a process is stubbed.
RSpec.describe Workspace::BundlePlanner do
  around do |example|
    Dir.mktmpdir("bundle-planner") do |dir|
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
  let(:git) { Workspace::Git.new.tap { |git| allow(git).to receive(:remote_names).and_return(%w[origin]) } }
  # A directory under projects/ is the checkout of the project it is named after.
  let(:workflow_project) do
    instance_double(Workspace::WorkflowProject).tap do |double|
      allow(double).to receive(:for_directory) do |dir|
        name = dir[%r{/checkouts/([^/]+)}, 1]
        Workspace::WorkflowProject::Resolved.new(project: name, registered: true) if name
      end
    end
  end
  let(:gh) { ->(*, **) { raise "no gh call expected" } }
  let(:parts_in_use) { Workspace::BundlePartsInUse.new(catalog: Workspace::WorkflowCatalog.new(config: config, bundles: -> { store.workflow_dirs })) }
  let(:planner) do
    described_class.new(store: store, fetcher: Workspace::BundleFetcher.new(runner: gh, home: @root), library_installer: library_installer,
      project_defaults: Workspace::ProjectDefaults.new(config: nil, git: git, repo_remote: nil, project_settings: settings),
      project_settings: settings, needs: Workspace::WorkflowNeeds.new(git: git, library: library, features: {"workflow" => 3}),
      workflow_project: workflow_project, git: git, config: config, parts_in_use: parts_in_use, workflow_sources: -> { [] })
  end
  let(:files) do
    {
      "bundle.yml" => "id: team\nversion: \"1.0\"\n",
      "workflows/ship.yml" => workflow("bin/test"),
      "workflows/steps/lint.yml" => "steps:\n  lint:\n    prompt: Lint it.\n    status: bin/lint\n",
      "library/play/review.md" => "# Review\n",
      "project-defaults/project.yml" => "commands:\n  test: bin/test\n"
    }
  end

  def workflow(command) = "title: Ship\nsteps:\n  test:\n    prompt: Test it.\n    status: #{command}\n"

  def make_checkout(name)
    File.join(@root, "checkouts", name).tap { |dir| FileUtils.mkdir_p(File.join(dir, ".git")) }
  end

  def put(dir, entries)
    entries.each do |path, text|
      FileUtils.mkdir_p(File.dirname(File.join(dir, path)))
      File.write(File.join(dir, path), text)
    end
  end

  def write_bundle(changes = {})
    FileUtils.rm_rf(bundle)
    put(bundle, files.merge(changes).compact)
  end

  def plan(working_dir: checkout, source: bundle, **options) = planner.call(source, working_dir: working_dir, **options)

  def refusal(**options)
    plan(**options)
    nil
  rescue Workspace::Error => e
    e
  end

  def problems(error) = error.details["problems"].map { |each| each.values_at("file", "key", "code") }

  # Does what the installer will do with a plan.
  def install(record: :installed, **options)
    planned = plan(**options)
    library_installer.apply_directory(planned.library)
    planned.projects.each { |each| settings.save(each.settings_name, each.result.settings) if each.change? }
    store.swap_snapshot(planned.id, planned.staged)
    store.save((record == :installed) ? planned.installed_record(at: "2026-12-14T18:00:00Z") : planned.installing_record)
    planned
  end

  # A record of another bundle that holds what is given.
  def other_bundle(workflows: {}, library: {}, projects: {})
    store.save("id" => "other", "version" => "1", "source" => "/other", "ref" => nil, "commit" => nil, "state" => "installed", "digest" => "d",
      "workflows" => workflows, "library" => library, "projects" => projects, "commands" => {}, "checkout" => nil, "installed_at" => nil)
  end

  # Every path but the staging directory, with each file's bytes and time.
  def tree
    Dir.glob("**/*", File::FNM_DOTMATCH, base: @root).sort.reject { |path| path.start_with?("state/.bundles/staging") }
      .to_h { |path| [path, (stat = File.stat(File.join(@root, path))).file? ? [File.binread(File.join(@root, path)), stat.mtime] : nil] }
  end

  describe "a first install" do
    before { write_bundle }

    it "plans every part and writes nothing outside the staging directory" do
      checkout
      FileUtils.mkdir_p(File.join(state_dir, ".bundles")) # as the install lock does
      before = tree

      planned = plan

      expect(tree).to eq(before)
      expect(planned.staged).to eq(store.staging_dir)
      expect(planned.workflows.map(&:to_h)).to eq([{name: "ship", outcome: :installed, digest: Digest::SHA256.hexdigest(files["workflows/ship.yml"])}])
      expect(planned.steps.map { |row| [row.name, row.outcome] }).to eq([["lint", :installed]])
      expect(planned.library.rows.map { |row| [row.ref, row.outcome] }).to eq([["play/review", :installed]])
      expect(planned.projects.map { |each| [each.name, each.created_file, each.checkout, each.result.settings] })
        .to eq([["shop", true, checkout, {"commands" => {"test" => "bin/test"}}]])
      expect(planned.commands_to_accept.map { |row| row["place"] }).to eq(planned.commands.keys)
      expect(planned.commands).to include("workflows/ship.yml steps.test.status" => "bin/test", "project-defaults/project.yml commands.test" => "bin/test")
      expect(planned).to be_change
      expect(planned).to be_frozen
    end

    it "gives both records in the shape the store takes" do
      planned = plan

      store.save(planned.installing_record)
      expect(store.find("team")).to include("state" => "installing", "installed_at" => nil, "digest" => Workspace::LibraryStore.digest(planned.staged))
      store.save(planned.installed_record(at: "2026-12-14T18:00:00Z"))
      expect(store.find("team")).to include("state" => "installed", "version" => "1.0", "source" => bundle, "commit" => nil, "checkout" => checkout,
        "installed_at" => "2026-12-14T18:00:00Z", "commands" => planned.commands,
        "projects" => {"shop" => {"checkout" => checkout, "created_file" => true, "settings" => {"commands.test" => {"values" => ["bin/test"], "ownership" => "owned"}}}})
    end

    it "clears a staging directory an interrupted install left" do
      put(store.staging_dir, "bundle.yml" => "old", "workflows/old.yml" => "old")

      expect(plan.workflows.map(&:name)).to eq(["ship"])
    end

    it "keeps a settings file that is there, and says the bundle didn't make it" do
      settings.save("shop", "commands" => {"test" => "mine"})

      project = plan.projects.first
      expect([project.name, project.settings_name, project.created_file]).to eq(["shop", "shop", false])
      expect(project.current).to eq("commands" => {"test" => "mine"})
      expect(project.result.rows.map(&:outcome)).to eq([:kept])
    end

    it "installs a bundle without project defaults outside a project" do
      write_bundle("project-defaults/project.yml" => nil)

      planned = plan(working_dir: @root)
      expect([planned.checkout, planned.projects]).to eq([nil, []])
    end

    it "refuses project defaults outside a project" do
      expect(refusal(working_dir: @root)).to have_attributes(code: "bundle_project_unknown", message: include("workspace add PATH"), details: {"bundle" => "team", "source" => bundle})
      expect(refusal(working_dir: File.join(@root, "gone")).code).to eq("bundle_project_unknown")
    end

    it "warns about a step library that the person's imports now find before a preset's" do
      preset = Dir.glob("*.yml", base: File.join(PROJECT_ROOT, "lib/workflows/steps")).min
      write_bundle("workflows/steps/#{preset}" => files["workflows/steps/lint.yml"])

      expect(plan.warnings).to match([{"code" => "shadowed", "message" => a_string_including("step library #{File.basename(preset, ".yml")} of bundle:team", "lib/workflows/steps/#{preset}")}])
    end

    it "warns about a definition of its own that hides a preset or is hidden" do
      write_bundle("workflows/rpiv.yml" => workflow("bin/test"))
      put(config_dir, "workflows/ship.yml" => workflow("mine"))

      expect(plan.warnings.map { |each| each["code"] }).to eq(%w[shadowed shadowed])
      expect(plan.warnings.map { |each| each["message"] }).to match([/bundle:team rpiv shadows the builtin/, /A global definition of ship .* is found first/])
    end

    it "resolves what a definition builds on in its own steps/ and in the presets" do
      write_bundle("workflows/mine.yml" => "extends: rpiv\n", "workflows/ship.yml" => "title: Ship\nsteps:\n  lint:\n    import: lint\n")

      expect(plan.workflows.map(&:name)).to eq(%w[mine ship])
    end
  end

  describe "needs" do
    let(:listing) { files.map { |path, text| {"path" => path, "mode" => "100644", "type" => "blob", "size" => text.bytesize} } }
    let(:reads) { [] }
    let(:gh) do
      lambda do |argv, chdir:, timeout:|
        case argv.last
        when %r{/commits/} then ["#{"c" * 40}\n", "", true]
        when %r{/git/trees/} then [JSON.generate("tree" => listing, "truncated" => false), "", true]
        when %r{/contents/team/(.+)\?ref=c{40}\z}
          reads << $1
          [files.fetch($1), "", true]
        end
      end
    end

    it "names every unmet need at once, reads only bundle.yml and writes nothing" do
      files["bundle.yml"] = "id: team\nversion: \"1\"\nneeds:\n  files: [docs/a.md]\n  programs: [no-such-program-x]\n  remotes: [upstream]\n  packs: [review, absent]\n  workspace: {workflow: 9}\n"
      checkout
      FileUtils.mkdir_p(File.join(state_dir, ".bundles")) # as the install lock does
      before = tree

      error = refusal(source: "acme/bundles/team")

      expect(error.code).to eq("bundle_needs_unmet")
      expect(error.details["missing"].map { |each| each.values_at("kind", "name") })
        .to eq([%w[file docs/a.md], %w[program no-such-program-x], %w[remote upstream], %w[pack absent], %w[workspace workflow]])
      expect(error.message).to include("docs/a.md", "no-such-program-x")
      expect(reads).to eq(["bundle.yml"])
      FileUtils.rm_rf(store.staging_dir)
      expect(tree).to eq(before)
    end

    describe "a pack that only the installed version of the bundle supplies" do
      let(:needing) { "id: team\nversion: \"2\"\nneeds:\n  packs: [house-style]\n" }

      before do
        write_bundle("library/play/house-style.md" => "# Style\n")
        install
        write_bundle("bundle.yml" => needing)
      end

      it "is unmet when this version drops it, and nothing is planned" do
        before = tree
        error = refusal

        expect(error.code).to eq("bundle_needs_unmet")
        expect(error.details["missing"].map { |each| each.values_at("kind", "name") }).to eq([%w[pack house-style]])
        expect(refusal(working_dir: nil, refresh: true).code).to eq("bundle_needs_unmet")
        expect(tree).to eq(before)
      end

      it "is met when the project has one of that name" do
        own = Workspace::LibraryStore.new(dir: File.join(@root, "own"), scope: "project")
        put(@root, "own/play/house-style.md" => "# Ours\n")
        allow(library).to receive(:user_stores).and_return([own, library.global_store])
        expect(plan.library.rows.find { |row| row.ref == "play/house-style" }.outcome).to eq(:removed)
      end

      it "is met when the person edited the bundle's, so it stays" do
        put(config_dir, "library/global/play/house-style.md" => "# Edited\n")
        expect(plan.library.rows.find { |row| row.ref == "play/house-style" }.outcome).to eq(:kept)
      end
    end

    it "counts a pack the bundle ships as there, and records the commit" do
      files["library/play/house-style.md"] = "# House\n"
      files["bundle.yml"] = "id: team\nversion: \"1\"\nneeds:\n  packs: [house-style]\n"

      expect(plan(source: "acme/bundles/team")).to have_attributes(source: "acme/bundles/team", ref: nil, commit: "c" * 40)
    end

    it "refuses the needs it can't judge outside a checkout, by name" do
      write_bundle("bundle.yml" => "id: team\nversion: \"1\"\nneeds:\n  files: [a.md]\n  remotes: [origin]\n  packs: [absent, promote]\n")

      error = refusal(working_dir: @root)
      expect(error.details["missing"].map { |each| each.values_at("kind", "name") }).to eq([%w[file a.md], %w[remote origin], %w[pack absent]])
      expect(error.message).to include("inside a git checkout of the project")
    end

    it "says a git checkout is missing to a person who is in the project's directory" do
      write_bundle("bundle.yml" => "id: team\nversion: \"1\"\nneeds:\n  files: [a.md]\n")
      FileUtils.rm_rf(File.join(checkout, ".git"))

      expect(refusal.details["missing"].first).to include("problem" => /in no git checkout/, "fix" => /inside a git checkout of the project/)
    end
  end

  describe "a bundle that can't be installed" do
    it "refuses another id than the expected one" do
      write_bundle

      expect(problems(refusal(expected_id: "club"))).to eq([["bundle.yml", "id", "bundle_invalid"]])
      expect(plan(expected_id: "team").id).to eq("team")
    end

    it "refuses forbidden contents" do
      write_bundle("project-defaults/project.yml" => "hooks:\n  post_launch: rm\n")

      expect(refusal.code).to eq("bundle_forbidden")
    end

    it "names the faults of every part in one error" do
      write_bundle("workflows/ship.yml" => "title: Ship\nsteps: []\n", "library/recipe/go.md" => "nonsense: true\n",
        "project-defaults/project.yml" => "commands:\n  test: bin/test\nno_such_key: 1\n")
      put(config_dir, "library/global/play/review.md" => "mine\n")

      error = refusal
      expect(error.code).to eq("bundle_invalid")
      expect(problems(error).map(&:first).uniq).to contain_exactly("workflows/ship.yml", "project-defaults/project.yml", "library/recipe/go.md", "library/play/review")
      expect(problems(error)).to include(["project-defaults/project.yml", "no_such_key", "project_defaults_invalid"], ["library/play/review", nil, "library_entry_exists"])
      expect(error.message).not_to include(store.staging_dir)
    end

    it "gives library_entry_exists when the person's own entry is the only fault" do
      write_bundle
      put(config_dir, "library/global/play/review.md" => "mine\n")

      expect(refusal.code).to eq("library_entry_exists")
    end

    it "stops at a settings file that can't be read" do
      write_bundle
      put(config_dir, "projects/shop.yml" => "a: [\n")

      expect { plan }.to raise_error(Workspace::ConfigParseError)
    end

    it "stops before the fetch at a record that can't be read" do
      write_bundle
      put(state_dir, ".bundles/bundles.json" => "{")

      expect(refusal.code).to eq("bundle_record_unreadable")
      expect(Dir.exist?(store.staging_dir)).to be false
    end
  end

  describe "another bundle" do
    let(:owned) { {"digests" => ["d"], "ownership" => "owned"} }
    let(:setting) { {"commands.test" => {"values" => ["x"], "ownership" => "shared"}} }

    before { write_bundle }

    it "is named for every workflow, library entry and setting it holds too" do
      put(config_dir, "library/global/play/review.md" => "theirs\n")
      other_bundle(workflows: {"ship" => {"digests" => ["d"]}}, library: {"play/review" => owned.merge("ownership" => "shared")},
        projects: {"shop" => {"checkout" => nil, "created_file" => false, "settings" => setting}})

      error = refusal
      expect(error.code).to eq("bundle_conflict")
      expect(problems(error)).to contain_exactly(["workflows/ship.yml", nil, "bundle_conflict"], ["library/play/review.md", nil, "bundle_conflict"],
        ["project-defaults/project.yml", "commands.test", "bundle_conflict"])
      expect(error.details["problems"].map { |each| each["bundle"] }.uniq).to eq(["other"])
      expect(error.message).to include("the installed bundle other holds the workflow ship")
    end

    it "may hold other things, and the same setting in another project" do
      other_bundle(workflows: {"deploy" => {"digests" => ["d"]}}, library: {"play/other" => owned},
        projects: {"blog" => {"checkout" => nil, "created_file" => false, "settings" => setting}})

      expect(plan).to be_change
    end
  end

  describe "a bundle that is installed" do
    before do
      write_bundle
      install
    end

    it "plans no change and no record change when nothing is new" do
      planned = plan

      expect(planned).not_to be_change
      expect(planned).not_to be_record_change
      expect(planned.command_changes).to eq([])
      expect(planned.warnings).to eq([])
      expect(plan(refresh: true, expected_id: "team")).not_to be_record_change
    end

    it "warns when the person's workflows build on a workflow or step library the new version dropped" do
      put(File.join(config_dir, "workflows"), "mine.yml" => "extends: ship\n", "other.yml" => "steps:\n  lint:\n    import: lint\n")
      expect(plan.warnings).to eq([])
      FileUtils.rm([File.join(bundle, "workflows/ship.yml"), File.join(bundle, "workflows/steps/lint.yml")])
      put(bundle, "workflows/new.yml" => workflow("bin/new"))

      expect(plan.warnings).to eq([
        {"code" => "bundle_part_in_use", "message" => "mine extends the workflow ship, directly or through another, which the new version of this bundle no longer holds."},
        {"code" => "bundle_part_in_use", "message" => "other imports the step library lint, which the new version of this bundle no longer holds."}
      ])
    end

    it "doesn't warn about the bundle's own workflows, which change with it, nor about what extends only those" do
      put(File.join(config_dir, "workflows"), "mine.yml" => "extends: kid\n")
      put(bundle, "workflows/kid.yml" => "extends: ship\n")
      install
      FileUtils.rm(File.join(bundle, "workflows/ship.yml"))
      put(bundle, "workflows/kid.yml" => workflow("bin/kid"))

      expect(plan.warnings).to eq([])
    end

    it "plans only a record change for a new version of the same files elsewhere" do
      moved = File.join(@root, "moved")
      FileUtils.cp_r(bundle, moved)

      planned = plan(source: moved)
      expect([planned.change?, planned.record_change?]).to eq([false, true])
      expect(planned.installed_record(at: "later")).to include("source" => moved, "installed_at" => "2026-12-14T18:00:00Z")
      expect(planned.warnings.map { |each| each["code"] }).to eq(["bundle_source_changed"])
    end

    it "plans what is new, changed and dropped, and lists old and new contents while installing" do
      old = store.find("team")
      write_bundle("workflows/ship.yml" => workflow("bin/test --all"), "workflows/fix.yml" => workflow("bin/fix"), "workflows/steps/lint.yml" => nil,
        "library/play/review.md" => nil, "project-defaults/project.yml" => "commands:\n  test: bin/new\n")

      planned = plan

      expect(planned.workflows.map { |row| [row.name, row.outcome] }).to eq([["fix", :installed], ["ship", :updated]])
      expect(planned.steps.map { |row| [row.name, row.outcome, row.digest] }).to eq([["lint", :removed, nil]])
      expect(planned.library.rows.map(&:outcome)).to eq([:removed])
      expect(planned.command_changes.map { |row| row.values_at("place", "change") }).to eq([
        ["project-defaults/project.yml commands.test", "changed"], ["workflows/fix.yml steps.test.status", "new"],
        ["workflows/ship.yml steps.test.status", "changed"], ["workflows/steps/lint.yml steps.lint.status", "removed"]
      ])
      expect(planned.commands_to_accept.size).to eq(3)
      installing = planned.installing_record
      expect(installing["workflows"]["ship"]["digests"]).to eq([planned.workflows.last.digest, *old["workflows"]["ship"]["digests"]])
      expect(installing["library"]).to eq(old["library"])
      expect(installing["projects"]["shop"]["settings"]["commands.test"]["values"]).to eq(["bin/new", "bin/test"])
      expect(planned.installed_record(at: "later")).to include("library" => {}, "installed_at" => "later")
      store.save(installing)
      store.save(planned.installed_record(at: "later"))
    end

    it "keeps a dropped definition in the installing record and leaves it out of the installed one" do
      write_bundle("workflows/ship.yml" => nil)

      planned = plan
      expect(planned.workflows.map { |row| [row.name, row.outcome] }).to eq([["ship", :removed]])
      expect([planned.installing_record["workflows"].keys, planned.installed_record(at: "later")["workflows"]]).to eq([["ship"], {}])
    end

    it "plans a change when a snapshot or a library entry is gone" do
      library.global_store.delete("play", "review")
      expect([plan.snapshot_change, plan.library.rows.map(&:outcome), plan.change?]).to eq([false, [:installed], true])

      FileUtils.rm_rf(store.snapshot_dir("team"))
      expect(plan.snapshot_change).to be true
    end

    it "writes back a setting the person took out on an install, not on a refresh" do
      settings.save("shop", {"notes" => {"dir" => "x"}})

      expect(plan.projects.first.result.rows.map(&:outcome)).to eq([:set])
      expect(plan(refresh: true).projects.first.result.rows.map(&:outcome)).to eq([:absent])
      expect(plan(refresh: true)).not_to be_record_change
    end

    it "plans every recorded project, and leaves alone one whose settings file is gone" do
      install(working_dir: make_checkout("blog"))
      entry = store.find("team")["projects"]["shop"].merge("created_file" => false)
      settings.remove("shop")
      write_bundle("project-defaults/project.yml" => "commands:\n  test: bin/new\n")

      planned = plan(working_dir: make_checkout("docs"))

      expect(planned.projects.map { |each| [each.name, each.result.settings["commands"]["test"]] }).to eq([%w[blog bin/new], %w[docs bin/new]])
      expect(planned.skipped_projects).to eq("shop" => entry)
      expect(planned.installed_record(at: "later")["projects"]["shop"]).to eq(entry)
      expect(plan(refresh: true).skipped_projects.keys).to eq(["shop"])
      expect(plan.projects.map { |each| [each.name, each.created_file] }).to eq([["blog", true], ["shop", true]])
    end

    it "refreshes when the recorded checkout is gone, and keeps it in the record" do
      recorded = store.find("team")["checkout"]
      FileUtils.rm_rf(checkout)
      write_bundle("project-defaults/project.yml" => "commands:\n  test: bin/new\n")

      planned = plan(working_dir: recorded, refresh: true)
      expect([planned.checkout, planned.projects.map(&:name), planned.projects.first.checkout]).to eq([recorded, ["shop"], recorded])
    end

    it "keeps its project when the bundle drops its defaults" do
      write_bundle("project-defaults/project.yml" => nil)

      planned = plan(working_dir: @root)
      expect(planned.projects.first.result.settings).to eq({})
      expect(planned.installed_record(at: "later")["projects"]["shop"]).to eq("checkout" => checkout, "created_file" => true, "settings" => {})
    end
  end

  describe "an interrupted install" do
    before { write_bundle }

    it "goes on leaving alone a project whose settings file was gone before it" do
      install
      install(working_dir: make_checkout("blog"))
      settings.remove("shop")
      FileUtils.rm_rf(checkout)
      write_bundle("project-defaults/project.yml" => "commands:\n  test: bin/new\n")
      store.save(plan(working_dir: nil, refresh: true).installing_record)

      planned = plan(working_dir: nil, refresh: true)

      expect([planned.interrupted?, planned.projects.map(&:name), planned.skipped_projects.keys]).to eq([true, ["blog"], ["shop"]])
    end

    it "leaves alone a project whose file an earlier install made, when it went away after an interrupted update" do
      install
      write_bundle("project-defaults/project.yml" => "commands:\n  test: bin/new\n")
      store.save(plan.installing_record)
      settings.remove("shop")

      planned = plan(working_dir: make_checkout("cafe"))

      expect([planned.projects.map(&:name), planned.skipped_projects.keys]).to eq([["cafe"], ["shop"]])
    end

    it "keeps the oldest value of a project whose settings file went away after it" do
      settings.save("shop", "notes" => {"dir" => "x"})
      install
      write_bundle("project-defaults/project.yml" => "commands:\n  test: bin/new\n")
      store.save(plan.installing_record)
      settings.remove("shop")

      planned = plan(working_dir: nil, refresh: true)

      expect(planned.installing_record["projects"]["shop"]["settings"]["commands.test"]["values"]).to eq(["bin/new", "bin/test"])
      expect(planned.installed_record(at: "now")["projects"]["shop"]["settings"]["commands.test"]["values"]).to eq(["bin/test"])
    end

    it "forgets the file it was about to make in a project that a later install leaves alone" do
      store.save(plan.installing_record.merge("state" => "removing"))
      expect(store.find("team")["projects"]["shop"]).to include("make_file" => true)

      planned = plan(working_dir: make_checkout("blog"))

      expect(planned.skipped_projects.keys).to eq(["shop"])
      expect(planned.installed_record(at: "now")["projects"]["shop"]).not_to include("make_file")
    end

    it "is a change even when every file is in place" do
      install(record: :installing)

      planned = plan
      expect([planned.interrupted?, planned.change?, planned.snapshot_change, planned.library.change?]).to eq([true, true, false, false])
      expect(planned.command_changes).to eq([])
      expect(planned.installed_record(at: "now")["library"]["play/review"]["ownership"]).to eq("owned")
    end

    it "still makes the settings file it didn't get to, from any directory and on a refresh" do
      store.save(plan.installing_record)

      [plan(working_dir: make_checkout("blog")), plan(working_dir: nil, refresh: true)].each do |planned|
        shop = planned.projects.find { |each| each.name == "shop" }
        expect([shop.created_file, shop.result.rows.map(&:outcome)]).to eq([true, [:set]])
      end
    end
  end
end
