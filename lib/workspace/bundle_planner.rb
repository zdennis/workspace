require "fileutils"

module Workspace
  # Works out everything an install or a refresh of a bundle would do, and refuses a bundle that can't
  # be installed. It stages the bundle's files and writes nothing outside the staging directory.
  #
  # The checks run in this order, and each reports all it finds at once: `bundle.yml`, its needs (before any
  # other file is read), forbidden contents, then every definition, library entry, setting and conflict.
  class BundlePlanner
    # What happens to one workflow definition or step library file.
    #
    # - `name`: the workflow id, or the step library file's name
    # - `outcome`: `:installed`, `:updated`, `:unchanged` or `:removed`, against the snapshot that is there now
    # - `digest`: the {LibraryStore.digest} of the new file, nil when the bundle no longer holds it
    WorkflowRow = Data.define(:name, :outcome, :digest)

    # What happens to the settings of one project.
    #
    # - `name`: the normalized project name, its key in the record
    # - `settings_name`: the name {ProjectSettings} loads and saves the settings by
    # - `settings_path`: the settings file, whether or not it exists
    # - `checkout`: the project's `checkout` for the record
    # - `created_file`: whether the bundle made the settings file, or is about to
    # - `make_file`: whether the settings file isn't there yet and has to be made
    # - `current`: the settings the plan was made from. The file may be edited meanwhile, so compare before a write.
    # - `result`: the {BundleSettings::Result}
    ProjectPlan = Data.define(:name, :settings_name, :settings_path, :checkout, :created_file, :make_file, :current, :result) do
      # @return [Boolean] whether the settings file has to be written
      def change? = result.change?
    end

    # What an install would do, with what the record is to say about it.
    #
    # - `manifest`: the {BundleManifest}
    # - `source`, `ref`, `commit`: as {BundleFetcher::Result} has them
    # - `checkout`: the checkout to record, nil outside one
    # - `staged`: the directory that holds the new files, ready for {BundleStore#swap_snapshot}; `library` reads its
    #   entries there, so write those first
    # - `digest`: the digest of `staged`
    # - `recorded`: the bundle's record as it is now, nil for a first install
    # - `snapshot_change`: whether the snapshot has to be replaced
    # - `workflows`, `steps`: {WorkflowRow}s sorted by name, for the definitions and the `steps/` library
    # - `library`: the {LibrarySourceInstaller::DirectoryCheck}, for {LibrarySourceInstaller#apply_directory}
    # - `projects`: a {ProjectPlan} for each project whose settings were looked at, sorted by name
    # - `skipped_projects`: the recorded entry of each project left alone because its settings file is gone, by name, with
    #   `created_file` false
    # - `commands`: every command, as {BundleCommands#call} gives them
    # - `command_changes`: {BundleCommands.changes} against the accepted ones
    # - `warnings`: "code" and "message"
    Plan = Data.define(:manifest, :source, :ref, :commit, :checkout, :staged, :digest, :recorded, :snapshot_change,
      :workflows, :steps, :library, :projects, :skipped_projects, :commands, :command_changes, :warnings) do
      # @return [String]
      def id = manifest.id

      # @return [Array<Hash>] the new and changed commands, which need the person's yes
      def commands_to_accept = command_changes.reject { |row| row["change"] == BundleCommands::REMOVED }

      # @return [Boolean] whether the last install of this bundle was interrupted
      def interrupted? = !recorded.nil? && recorded["state"] == BundleStore::INSTALLING

      # @return [Boolean] whether a removal of this bundle was started and never finished
      def removing? = !recorded.nil? && recorded["state"] == BundleStore::REMOVING

      # An install that was interrupted is still a first one, and so is one after a removal that had started.
      #
      # @return [Boolean] whether this is a first install
      def first? = installed_before.nil?

      # @return [Boolean] whether there is anything to install: a file to write or delete, an interrupted install to finish, or a
      #   removal to undo
      def change? = recorded.nil? || interrupted? || removing? || snapshot_change || library.change? || projects.any?(&:change?)

      # True for a newer commit of the same files too, when {#change?} is false.
      #
      # @return [Boolean] whether the record has to be written
      def record_change? = change? || installed_record(at: nil) != recorded

      # @return [Hash] the record to save before the first write outside it
      def installing_record
        known = recorded ? recorded["workflows"] : {}
        record(BundleStore::INSTALLING, installed_before,
          workflows: known.merge(new_workflows) { |_, old, new| {"digests" => new["digests"] | old["digests"]} },
          library: library.installing_record,
          projects: installing_projects.merge(skipped_records { |each| each.merge("absent" => true) }))
      end

      # @param at [String, nil] the time of the install, ISO 8601 in UTC; not used when {#change?} is false
      # @return [Hash] the record to save at the end
      def installed_record(at:)
        # The oldest value: an interrupted install may never have written the newer ones.
        skipped = skipped_records { |each| each.merge("values" => each["values"].last(1)).except("absent") }
        record(BundleStore::INSTALLED, change? ? at : installed_before,
          workflows: new_workflows, library: library.installed_record, projects: project_records(&:installed_record).merge(skipped))
      end

      private

      def record(state, installed_at, workflows:, library:, projects:)
        {"id" => id, "version" => manifest.version, "source" => source, "ref" => ref, "commit" => commit, "state" => state,
         "digest" => digest, "workflows" => workflows, "library" => library, "projects" => projects, "commands" => commands,
         "checkout" => checkout, "installed_at" => installed_at}
      end

      # @return [String, nil] the time of the last finished install
      def installed_before = removing? ? nil : recorded && recorded["installed_at"]

      def skipped_records(&block)
        skipped_projects.transform_values { |entry| entry.merge("settings" => entry["settings"].transform_values(&block)) }
      end

      def new_workflows = workflows.select(&:digest).to_h { |row| [row.name, {"digests" => [row.digest]}] }

      # `make_file` tells a run that finishes this install which files it may still have to make.
      def installing_projects
        making = projects.select(&:make_file).to_h { |each| [each.name, {"make_file" => true}] }
        project_records(&:installing_record).to_h { |name, entry| [name, entry.merge(making.fetch(name, {}))] }
      end

      def project_records
        projects.to_h { |each| [each.name, {"checkout" => each.checkout, "created_file" => each.created_file, "settings" => yield(each.result)}] }
      end
    end

    # Where a command runs: its checkout and its project's normalized name, each nil for none.
    Place = Data.define(:checkout, :project)

    # The needs {WorkflowNeeds} can't judge outside a checkout, by the kind it names.
    CHECKOUT_NEEDS = {"file" => "files", "remote" => "remotes"}.freeze

    # The `problem` of a need that could not be looked for.
    NOT_CHECKED = "could not be checked, since this directory is in no git checkout".freeze

    SHIPPED_PLAY = %r{\Alibrary/play/([^/]+)\.md\z}

    EXISTS_CODE = LibrarySourceInstaller::EXISTS_CODE
    CONFLICT_CODE = "bundle_conflict".freeze
    private_constant :Place, :CHECKOUT_NEEDS, :SHIPPED_PLAY, :EXISTS_CODE, :CONFLICT_CODE

    # @param store [Workspace::BundleStore]
    # @param fetcher [Workspace::BundleFetcher]
    # @param library_installer [Workspace::LibrarySourceInstaller] checks the bundle's library entries
    # @param project_defaults [Workspace::ProjectDefaults] reads and checks the bundle's settings
    # @param project_settings [Workspace::ProjectSettings]
    # @param needs [Workspace::WorkflowNeeds]
    # @param workflow_project [Workspace::WorkflowProject] names the project of a directory
    # @param git [Workspace::Git] finds the checkout of a directory
    # @param config [Workspace::Config] names the directories of the person's and the shipped definitions
    # @param parts_in_use [Workspace::BundlePartsInUse] names what outside the bundle builds on a part an update drops
    # @param workflow_sources [#call, nil] the directories of the listed workflow sources, as {WorkflowCatalog} takes them
    # @param contents [Workspace::BundleContents]
    # @param commands [Workspace::BundleCommands]
    def initialize(store:, fetcher:, library_installer:, project_defaults:, project_settings:, needs:, workflow_project:, git:, config:, parts_in_use:,
      workflow_sources: nil, contents: BundleContents.new, commands: BundleCommands.new)
      @store = store
      @fetcher = fetcher
      @library_installer = library_installer
      @project_defaults = project_defaults
      @project_settings = project_settings
      @needs = needs
      @workflow_project = workflow_project
      @git = git
      @config = config
      @parts_in_use = parts_in_use
      @workflow_sources = workflow_sources
      @contents = contents
      @commands = commands
    end

    # The caller holds {BundleStore#with_lock} from before this call until it has used the plan, and removes
    # {BundleStore#staging_dir} at the end, also after an error. One that is left over is cleared first.
    #
    # @param source [String] as {BundleFetcher#fetch} takes it
    # @param working_dir [String, nil] the directory whose checkout and project the bundle is for; one that isn't there
    #   counts as outside any
    # @param expected_id [String, nil] the only id to accept
    # @param refresh [Boolean] true to bring an installed bundle up to date: a setting the person took out stays out, a
    #   project whose settings file is gone is left alone, and the recorded checkout is kept
    # @return [Plan]
    # @raise [Workspace::Error] what {BundleFetcher#fetch}, {BundleManifest.load} and {BundleContents#check} raise;
    #   `bundle_needs_unmet`; `bundle_invalid`, `bundle_conflict` or `library_entry_exists` with every fault in
    #   `details.problems`; `bundle_project_unknown`; `bundle_record_unreadable`; `bundle_not_found` for a refresh of an
    #   +expected_id+ that is not installed, `bundle_removal_unfinished` for one whose removal was started
    # @raise [Workspace::ConfigParseError] when a project's settings file can't be read
    def call(source, working_dir:, expected_id: nil, refresh: false)
      records = @store.all
      check_still_installed(records, expected_id) if refresh && expected_id
      place = place_of(working_dir)
      staged = @store.staging_dir
      FileUtils.rm_rf(staged)
      manifest = nil
      fetched = @fetcher.fetch(source, into: staged, working_dir: working_dir) do |dir, files|
        manifest = BundleManifest.load(dir)
        check_id(manifest, source, expected_id)
        check_needs(manifest, source, files, place)
      end
      @contents.check(staged)
      plan(manifest, fetched, records, place, refresh)
    end

    private

    def place_of(dir)
      return Place.new(checkout: nil, project: nil) unless dir && File.directory?(dir)
      project = @workflow_project.for_directory(dir)&.project
      Place.new(checkout: @git.checkout_layout(dir)&.fetch(:toplevel), project: WorkspaceName.normalize(project))
    end

    # A refresh must not bring a bundle back that the person is removing, or removed since the caller read its id.
    def check_still_installed(records, id)
      if records.any? { |record| record["id"] == id && record["state"] == BundleStore::REMOVING }
        raise Error.new("The removal of the bundle #{id} never finished. Run `workspace bundle remove #{id}` to finish it.",
          code: "bundle_removal_unfinished", details: {"bundle" => id})
      end
      installed = records.map { |record| record["id"] }
      return if installed.include?(id)
      raise Error.new("The bundle #{id} is not installed any more.", code: "bundle_not_found", details: {"bundle" => id, "installed" => installed})
    end

    def check_id(manifest, source, expected)
      return if expected.nil? || manifest.id == expected
      refuse([problem(BundleManifest::FILE, "id", BundleContents::INVALID_CODE, "is #{manifest.id}, and the bundle installed from here is #{expected}")], source)
    end

    # The packs the bundle ships are known from the list of its files, so nothing else is downloaded for one that is refused.
    def check_needs(manifest, source, files, place)
      shipped = files.filter_map { |file| file[SHIPPED_PLAY, 1] }
      needs = manifest.needs.merge("packs" => manifest.needs["packs"].to_a - shipped)
      judged = @needs.call(needs, cwd: place.checkout, place: place.checkout && WorkflowNeeds::Place.in_directory(place.checkout))
      refuse_unmet(manifest, source, judged.unmet + judged.not_checked.flat_map { |kind| unjudged(kind, needs) })
    end

    # {#check_needs} finds a pack the installed version put in the library, which this version may be about to delete.
    def check_dropped_packs(manifest, library, source, place)
      leaving = library.rows.select { |row| row.outcome == :removed }.map(&:ref)
      packs = manifest.needs["packs"].to_a.select { |name| leaving.include?("play/#{name.delete_prefix("play/")}") }
      refuse_unmet(manifest, source, @needs.call({"packs" => packs}, cwd: place.checkout, place: nil, leaving: leaving).unmet)
    end

    def refuse_unmet(manifest, source, missing)
      return if missing.empty?
      raise Error.new("Bundle #{manifest.id} needs things that are not here:\n#{WorkflowNeeds.lines(missing).map { |line| "  #{line}" }.join("\n")}",
        code: "bundle_needs_unmet", details: {"bundle" => manifest.id, "source" => source, "missing" => missing})
    end

    def unjudged(kind, needs)
      names = if CHECKOUT_NEEDS.key?(kind)
        needs[CHECKOUT_NEEDS.fetch(kind)]
      else
        needs["packs"].select { |name| @needs.call({"packs" => [name]}, cwd: nil, place: nil).not_checked.any? }
      end
      names.map do |name|
        {"kind" => kind, "name" => name, "problem" => NOT_CHECKED,
         "fix" => "Run `workspace bundle install` for this bundle inside a git checkout of the project."}
      end
    end

    def plan(manifest, fetched, records, place, refresh)
      staged = fetched.dir
      recorded = records.find { |each| each["id"] == manifest.id }
      others = records - [recorded]
      workflow_dir = File.join(staged, "workflows")
      catalog = staged_catalog(manifest.id, staged)
      check = WorkflowSourceCheck.new(catalog: catalog, layer: WorkflowCatalog.bundle_layer(manifest.id))
      defaults, problems = read_defaults(staged)
      problems += workflow_problems(check, workflow_dir, staged)
      commands = commands_of(staged, problems)
      library = @library_installer.check_directory(File.join(staged, "library"), owned: recorded ? recorded["library"] : {})
      check_dropped_packs(manifest, library, fetched.source, place)
      projects, skipped = plan_projects(defaults, recorded, place, refresh)
      refuse(problems + library_problems(library, staged, others) + workflow_conflicts(staged, others) + setting_conflicts(projects, others), fetched.source)
      check_project(defaults, recorded, place, refresh, manifest.id, fetched.source)

      snapshot = @store.current_snapshot_dir(manifest.id)
      digest = LibraryStore.digest(staged)
      workflows = workflow_rows(workflow_dir, snapshot && File.join(snapshot, "workflows"))
      steps = workflow_rows(File.join(workflow_dir, "steps"), snapshot && File.join(snapshot, "workflows/steps"))
      Plan.new(manifest: manifest, source: fetched.source, ref: fetched.ref, commit: fetched.commit,
        checkout: (refresh && recorded) ? recorded["checkout"] : place.checkout,
        staged: staged, digest: digest, recorded: recorded, snapshot_change: digest != digest_of(snapshot),
        workflows: workflows, steps: steps,
        library: library, projects: projects, skipped_projects: skipped,
        commands: commands, command_changes: BundleCommands.changes(accepted_commands(recorded), commands),
        warnings: source_warnings(recorded, fetched) + check.shadowing(workflow_dir, workflows.select(&:digest).map(&:name)) +
          dropped_warnings(manifest.id, snapshot, catalog, workflows, steps))
    end

    def dropped_warnings(id, snapshot, after, *rows)
      workflows, steps = rows.map { |each| each.select { |row| row.outcome == :removed }.map(&:name) }
      @parts_in_use.warnings(id, dir: snapshot && File.join(snapshot, "workflows"), workflows: workflows, steps: steps,
        after: after, holder: "the new version of this bundle no longer holds")
    end

    # Starting to remove a bundle takes the yes back.
    def accepted_commands(recorded)
      (recorded.nil? || recorded["state"] == BundleStore::REMOVING) ? {} : recorded["commands"]
    end

    # Reads the staged definitions in the place they will have, beside every other layer.
    def staged_catalog(id, staged)
      dirs = @store.workflow_dirs.merge(id => File.join(staged, "workflows")).sort.to_h
      WorkflowCatalog.new(config: @config, sources: @workflow_sources, bundles: -> { dirs })
    end

    def workflow_problems(check, dir, staged)
      # The longer one first: the real path may hold the other one.
      roots = [File.realpath(staged), staged].uniq.sort_by { |root| -root.size }.map { |root| "#{root}/" }
      check.problems(dir).map { |each| problem("workflows/#{each["file"]}", nil, each["code"], roots.reduce(each["message"]) { |text, root| text.gsub(root, "") }) }
    end

    # @return [Array(Hash, Array<Hash>)] the bundle's settings, empty when it has none or they are not valid, and the problems
    def read_defaults(staged)
      path = File.join(staged, BundleContents::DEFAULTS_FILE)
      return [{}, []] unless File.exist?(path)
      [@project_defaults.validate(@project_defaults.load(path)), []]
    rescue Error => e
      [{}, e.details["problems"].map { |each| problem(BundleContents::DEFAULTS_FILE, each["key"], e.code, each["message"]) }]
    end

    # A file whose fault is known already isn't reported again because its commands can't be listed.
    def commands_of(staged, problems)
      @commands.call(staged)
    rescue Error => e
      problems.concat(e.details["problems"].reject { |each| problems.any? { |known| known["file"] == each["file"] } })
      {}
    end

    def plan_projects(defaults, recorded, place, refresh)
      entries = recorded ? recorded["projects"] : {}
      interrupted = !recorded.nil? && recorded["state"] == BundleStore::INSTALLING
      names = entries.keys
      names |= [place.project] if place.project && wanted?(defaults)
      skipped = {}
      projects = names.sort.filter_map do |name|
        entry = entries[name]
        own = name == place.project && !refresh
        existing = @project_settings.existing_name(name)
        # An interrupted install may not have got to a file it was about to make.
        if existing.nil? && entry && !own && !(interrupted && entry["make_file"])
          # The file it made is gone, so one that is there later is the person's.
          skipped[name] = entry.except("make_file").merge("created_file" => false)
          next
        end
        current = existing ? @project_settings.load(existing) : {}
        result = BundleSettings.plan(current: current, wanted: defaults, recorded: entry ? entry["settings"] : {}, repair: own, interrupted: interrupted)
        ProjectPlan.new(name: name, settings_name: existing || name, settings_path: @project_settings.project_config_path(existing || name),
          checkout: (own || entry.nil?) ? place.checkout : entry["checkout"],
          created_file: existing ? !entry.nil? && entry["created_file"] : result.change?,
          make_file: existing.nil? && result.change?, current: current, result: result)
      end
      [projects, skipped]
    end

    def wanted?(defaults) = ProjectDefaults.leaves(defaults).compact.any?

    # A refresh from a checkout that is gone still reaches the recorded projects.
    def check_project(defaults, recorded, place, refresh, id, source)
      return if place.project || !wanted?(defaults) || (refresh && recorded && recorded["projects"].any?)
      raise Error.new("Bundle #{id} has project defaults, and this directory is in no project workspace knows. Run `workspace bundle install #{source}` inside the project's checkout. If that is a checkout workspace doesn't know yet, add it first with `workspace add PATH`.",
        code: "bundle_project_unknown", details: {"bundle" => id, "source" => source})
    end

    # An entry another bundle holds is a conflict, also when it has other content: the advice to remove it would be wrong.
    def library_problems(library, staged, others)
      store = LibraryStore.new(dir: File.join(staged, "library"), scope: "global")
      conflicts = others.flat_map { |record| record["library"].keys.map { |ref| [ref, record["id"], store.path_for(*ref.split("/", 2))] } }
        .select { |_, _, path| File.exist?(path) }
      taken = conflicts.map(&:first)
      library.problems.reject { |each| each["code"] == EXISTS_CODE && taken.include?(each["file"]) }
        .map { |each| problem("library/#{each["file"]}", nil, each["code"], each["message"]) } +
        conflicts.map { |ref, owner, path| conflict(path.delete_prefix("#{staged}/"), nil, owner, ref) }
    end

    def workflow_conflicts(staged, others)
      others.flat_map do |record|
        record["workflows"].keys.map { |id| [id, "workflows/#{id}.yml"] }.select { |_, file| File.exist?(File.join(staged, file)) }
          .map { |id, file| conflict(file, nil, record["id"], "the workflow #{id}") }
      end
    end

    def setting_conflicts(projects, others)
      projects.flat_map do |project|
        wanted = project.result.rows.reject { |row| row.wanted.nil? }.map(&:key)
        others.flat_map do |record|
          held = record["projects"].fetch(project.name, {}).fetch("settings", {}).keys
          (wanted & held).map { |key| conflict(BundleContents::DEFAULTS_FILE, key, record["id"], "#{key} in the project #{project.name}") }
        end
      end
    end

    def conflict(file, key, owner, what)
      problem(file, key, CONFLICT_CODE, "the installed bundle #{owner} holds #{what}").merge("bundle" => owner)
    end

    def problem(file, key, code, message)
      {"file" => file, "key" => key, "code" => code, "message" => message}
    end

    # A conflict or a clash with the person's own entry names the error only when nothing is wrong with the bundle itself.
    def refuse(problems, source)
      return if problems.empty?
      codes = problems.map { |each| each["code"] }
      code = if (codes - [CONFLICT_CODE, EXISTS_CODE]).any? then BundleContents::INVALID_CODE
      else
        codes.include?(CONFLICT_CODE) ? CONFLICT_CODE : EXISTS_CODE
      end
      summary = problems.map { |each| "#{[each["file"], each["key"]].compact.join(" ")}: #{each["message"]}" }.join("; ")
      raise Error.new("The bundle can't be installed. #{summary}", code: code, details: {"source" => source, "problems" => problems})
    end

    def workflow_rows(dir, before_dir)
      now = definitions(dir)
      before = definitions(before_dir)
      (now.keys | before.keys).sort.map do |name|
        outcome = if !now.key?(name) then :removed
        elsif !before.key?(name) then :installed
        else
          (now[name] == before[name]) ? :unchanged : :updated
        end
        WorkflowRow.new(name: name, outcome: outcome, digest: now[name])
      end
    end

    def definitions(dir)
      return {} unless dir
      Dir.glob("*.yml", base: dir).to_h { |file| [File.basename(file, ".yml"), digest_of(File.join(dir, file))] }
    end

    # Nil also for what can't be read, so it counts as changed and is written again.
    def digest_of(path)
      path && LibraryStore.digest(path)
    rescue SystemCallError
      nil
    end

    def source_warnings(recorded, fetched)
      return [] if recorded.nil? || recorded["source"] == fetched.source
      [{"code" => "bundle_source_changed", "message" => "Bundle #{recorded["id"]} was installed from #{recorded["source"]}, and is now read from #{fetched.source}."}]
    end
  end
end
