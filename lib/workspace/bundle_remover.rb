require "fileutils"

module Workspace
  # Takes an installed bundle back out: its settings in every recorded project, its snapshot, the library
  # entries it wrote, and last its record. What the person changed since stays, and so does what was there
  # before the bundle.
  #
  # The record is marked `removing` before anything goes, so nothing but an install the person runs brings the
  # bundle back. It goes last, so a removal that stopped partway is finished by running it again: what is gone
  # already is `absent`. An interrupted install is removed the same way, since its record lists the old and
  # the new contents.
  class BundleRemover
    REMOVED = "removed".freeze
    KEPT = "kept".freeze
    SHARED = "shared".freeze
    ABSENT = "absent".freeze

    IN_USE_CODE = "bundle_part_in_use".freeze

    # What to do about one project's settings. `existing` is the name its settings file has, nil when there is none;
    # `file` is one of the `file` outcomes of {BundleRemover#remove}.
    ProjectUndo = Data.define(:name, :entry, :existing, :path, :current, :result, :file)

    # The sections `ProjectSettings#ensure_exists` writes empty.
    STUB_KEYS = %w[hooks layouts].freeze
    private_constant :ProjectUndo, :STUB_KEYS

    # @param store [Workspace::BundleStore]
    # @param library_installer [Workspace::LibrarySourceInstaller] deletes the library entries
    # @param project_settings [Workspace::ProjectSettings]
    # @param settings_file [Workspace::BundleSettingsFile]
    # @param catalog [Workspace::WorkflowCatalog] finds the workflows that extend the bundle's
    def initialize(store:, library_installer:, project_settings:, settings_file:, catalog:)
      @store = store
      @library_installer = library_installer
      @project_settings = project_settings
      @settings_file = settings_file
      @catalog = catalog
    end

    # Holds the install lock throughout. Every file is read before the first one is changed.
    #
    # An `outcome` is `removed`, `kept` (it was changed since, or can't be read), `shared` (it was there before the
    # bundle, and stays) or `absent` (it was gone already).
    #
    # @param id [String]
    # @param dry_run [Boolean] answer the same rows and change nothing
    # @return [Hash{String=>Object}] "id", "version", "dry_run", "workflows" and "steps" (rows of "name" and "outcome"; the
    #   step libraries are those of the snapshot, so there are none when it is gone), "library"
    #   (rows of "ref" and "outcome"), "projects" (rows of "project", "path" of the settings file, "file" and
    #   "settings", itself rows of "key", "outcome", "old" and "new"), "warnings" ("code" and "message", one for each workflow
    #   that others extend and each step library that others import) and "backups" (paths, none in a dry run). A project's "file"
    #   is `deleted`, `written`, `unchanged` or `absent`.
    # @raise [Workspace::Error] `bundle_not_found`; `bundle_record_unreadable`; `bundle_settings_changed` when a
    #   settings file was edited at the same moment; `bundle_remove_failed` when a file can't be read, written or deleted.
    #   The record stays after the last two, and the same removal, run again, finishes it. Both have the backups made
    #   until then in `details.backups`.
    # @raise [Workspace::ConfigParseError] when a project's settings file can't be read
    def remove(id, dry_run: false)
      backups = []
      @store.with_lock do
        record = @store.find(id) || raise(not_found(id))
        projects = record["projects"].sort.map { |name, entry| undo(name, entry) }
        workflows = workflow_rows(record)
        steps = step_rows(id)
        warnings = extended_warnings(id, workflows) + imported_warnings(id, steps)
        # The null device holds no entries, so every recorded one counts as dropped.
        library = @library_installer.check_directory(File::NULL, owned: record["library"]).rows
        unless dry_run
          @store.save(record.merge("state" => BundleStore::REMOVING))
          FileUtils.rm_rf(@store.staging_dir)
          projects.each { |project| backups.concat([apply(project)].compact) }
          @store.delete_snapshot(id)
          library = library.map { |row| row.change? ? delete_entry(row) : row }
          @store.delete(id)
        end
        {"id" => id, "version" => record["version"], "dry_run" => dry_run, "workflows" => workflows, "steps" => steps,
         "library" => library.map { |row| {"ref" => row.ref, "outcome" => outcome(row)} },
         "projects" => projects.map { |project| project_row(project) }, "warnings" => warnings, "backups" => backups}
      end
    rescue Error => e
      raise BundleSettingsFile.with_backups(e, backups)
    rescue SystemCallError => e
      raise Error.new("The removal of the bundle #{id} stopped: #{e.message}. Parts of it may be gone. Run the same removal again to finish it.",
        code: "bundle_remove_failed", details: {"bundle" => id, "reason" => e.message, "backups" => backups})
    end

    private

    def not_found(id)
      installed = @store.all.map { |record| record["id"] }
      Error.new("No installed bundle has the id #{id}. #{installed.empty? ? "None is installed." : "Installed: #{installed.join(", ")}."}",
        code: "bundle_not_found", details: {"bundle" => id, "installed" => installed})
    end

    def workflow_rows(record)
      dir = @store.current_snapshot_dir(record["id"])
      record["workflows"].keys.sort.map do |id|
        {"name" => id, "outcome" => (dir && File.file?(File.join(dir, "workflows", "#{id}.yml"))) ? REMOVED : ABSENT}
      end
    end

    # Those of the bundle itself go with it. One of the person's that is found before the bundle's stays in effect,
    # unless it builds on the bundle's.
    def extended_warnings(id, workflows)
      names = workflows.select { |row| row["outcome"] == REMOVED }.map { |row| row["name"] }
      layer = WorkflowCatalog.bundle_layer(id)
      names.filter_map do |name|
        own = (@catalog.locate(name)&.first == layer) ? [] : [name]
        next if own.any? && !@catalog.extends_own_id_in?(name, layer)
        children = own + (@catalog.extended_by(name) - names)
        next if children.empty?
        {"code" => IN_USE_CODE, "message" => "#{children.join(", ")} #{(children.size == 1) ? "extends" : "extend"} the workflow #{name}, directly or through another, which this bundle holds."}
      end
    end

    def imported_warnings(id, steps)
      steps.filter_map do |step|
        path = File.join(@store.current_snapshot_dir(id), "workflows", "steps", "#{step["name"]}.yml")
        users = @catalog.importers_of(path).reject { |each| each["source"] == WorkflowCatalog.bundle_layer(id) }
          .map { |each| each["project"] ? "#{each["id"]} (project #{each["project"]})" : each["id"] }
        next if users.empty?
        {"code" => IN_USE_CODE, "message" => "#{users.join(", ")} #{(users.size == 1) ? "imports" : "import"} the step library #{step["name"]}, which this bundle holds."}
      end
    end

    # The record doesn't name the step libraries, so the snapshot does.
    def step_rows(id)
      dir = @store.current_snapshot_dir(id)
      return [] unless dir
      Dir.glob("*.yml", base: File.join(dir, "workflows", "steps")).sort.map { |file| {"name" => File.basename(file, ".yml"), "outcome" => REMOVED} }
    end

    def undo(name, entry)
      existing = @project_settings.existing_name(name)
      # A link to nothing has a name and no settings.
      existing = nil unless existing && File.exist?(@project_settings.project_config_path(existing))
      current = existing ? @project_settings.load(existing) : {}
      result = BundleSettings.undo(current: current, recorded: entry["settings"])
      path = @project_settings.project_config_path(existing || name)
      ProjectUndo.new(name: name, entry: entry, existing: existing, path: path, current: current, result: result,
        file: file_outcome(entry, existing, path, result))
    end

    def file_outcome(entry, existing, path, result)
      return "absent" unless existing
      return "deleted" if entry["created_file"] && stub?(result.settings) && !File.symlink?(path)
      result.change? ? "written" : "unchanged"
    end

    def stub?(settings) = settings.all? { |key, value| STUB_KEYS.include?(key) && (value.nil? || value == {}) }

    # @return [String, nil] the backup of the settings file
    def apply(project)
      case project.file
      when "deleted" then @settings_file.delete(project.existing, expected: project.current)
      when "written" then @settings_file.write(project.existing, expected: project.current, settings: project.result.settings)
      end
    end

    # One at a time, so an entry edited since it was checked is kept and the others still go.
    def delete_entry(row)
      @library_installer.apply_directory(LibrarySourceInstaller::DirectoryCheck.new(rows: [row], problems: []))
      row
    rescue Error => e
      raise unless e.code == LibrarySourceInstaller::EXISTS_CODE
      row.with(outcome: :kept)
    end

    def project_row(project)
      {"project" => project.name, "path" => project.path, "file" => project.file,
       "settings" => project.result.rows.map { |row| {"key" => row.key, "outcome" => outcome(row), "old" => row.old, "new" => row.new} }}
    end

    # @param row [LibrarySourceInstaller::DirectoryRow, BundleSettings::Row]
    def outcome(row)
      case row.outcome
      when :removed, :unset then REMOVED
      when :absent then ABSENT
      else (row.ownership == BundleStore::SHARED) ? SHARED : KEPT
      end
    end
  end
end
