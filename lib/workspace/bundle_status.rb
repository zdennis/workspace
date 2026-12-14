module Workspace
  # What `bundle list` and `doctor` say about the installed bundles: the record against the disk. It reads
  # the record, the snapshot, the library and the projects' settings files, and writes nothing. It needs
  # no network.
  #
  # A project whose settings file is gone is left out, since `kill` removes it. A listed digest or value
  # is a match, so an interrupted install's old and new contents both count as there.
  class BundleStatus
    # One bundle's record against the disk.
    #
    # - `id`, `version`, `source`, `ref`, `commit`: as the record has them
    # - `state`: `installed`, `incomplete` (installed, with something missing), `interrupted` (its install
    #   was never finished) or `removing` (its removal was never finished)
    # - `missing`: what is not there: `snapshot`, `workflow ID`, `library KIND/NAME`, `setting PROJECT KEY`
    # - `changed`: what no longer matches the record, named the same way; a snapshot that differs without a workflow
    #   that does is `workflows`
    # - `unreadable`: what could not be read, named the same way; it is neither missing nor changed
    # - `projects`: the recorded projects, also those whose settings file is gone; empty for a bundle without settings
    Row = Data.define(:id, :version, :source, :ref, :commit, :state, :missing, :changed, :unreadable, :projects) do
      # @return [Boolean] whether nothing is missing, changed or unreadable
      def clean? = missing.empty? && changed.empty? && unreadable.empty?
    end

    INCOMPLETE = "incomplete".freeze
    INTERRUPTED = "interrupted".freeze

    # @param store [Workspace::BundleStore]
    # @param library_store [Workspace::LibraryStore] the global library, where a bundle's entries are installed
    # @param project_settings [Workspace::ProjectSettings]
    def initialize(store:, library_store:, project_settings:)
      @store = store
      @library_store = library_store
      @project_settings = project_settings
    end

    # @return [Array<Row>] one row per recorded bundle, sorted by id; empty when there are none
    # @raise [Workspace::Error] `bundle_record_unreadable`
    def call
      @store.all.map { |record| row(record) }
    end

    private

    def row(record)
      missing = []
      changed = []
      unreadable = []
      check_workflows(record, missing, changed, unreadable)
      check_library(record, missing, changed, unreadable)
      check_projects(record, missing, changed, unreadable)
      Row.new(id: record["id"], version: record["version"], source: record["source"], ref: record["ref"], commit: record["commit"],
        state: state_of(record, missing), missing: missing, changed: changed, unreadable: unreadable, projects: record["projects"].keys.sort)
    end

    def state_of(record, missing)
      return INTERRUPTED if record["state"] == BundleStore::INSTALLING
      return BundleStore::REMOVING if record["state"] == BundleStore::REMOVING
      missing.empty? ? BundleStore::INSTALLED : INCOMPLETE
    end

    def check_workflows(record, missing, changed, unreadable)
      dir = @store.current_snapshot_dir(record["id"])
      return missing << "snapshot" if dir.nil?
      differs = record["workflows"].map do |id, entry|
        compare("workflow #{id}", File.join(dir, "workflows", "#{id}.yml"), entry["digests"], missing, changed, unreadable)
      end
      return unless record["state"] == BundleStore::INSTALLED && differs.none?
      whole = digest(dir)
      changed << "workflows" if whole && whole != record["digest"]
    rescue SystemCallError
      unreadable << "snapshot"
    end

    def check_library(record, missing, changed, unreadable)
      record["library"].each do |ref, entry|
        compare("library #{ref}", @library_store.path_for(*ref.split("/", 2)), entry["digests"], missing, changed, unreadable)
      end
    end

    # @return [Boolean] whether the entry is there and differs from every listed digest
    def compare(name, path, digests, missing, changed, unreadable)
      found = digest(path)
      if found.nil? then missing << name
      elsif digests.include?(found) then false
      else
        changed << name
      end
    rescue SystemCallError
      unreadable << name
      false
    end

    def digest(path) = LibraryStore.digest(path)

    def check_projects(record, missing, changed, unreadable)
      record["projects"].each do |name, entry|
        existing = @project_settings.existing_name(name)
        next if existing.nil? || entry["settings"].empty?
        begin
          current = ProjectDefaults.leaves(@project_settings.load(existing))
        rescue Error, SystemCallError
          unreadable << "settings #{name}"
          next
        end
        entry["settings"].each do |key, setting|
          label = "setting #{name} #{key}"
          if current[key].nil? then missing << label
          elsif !setting["values"].include?(current[key]) then changed << label
          end
        end
      end
    rescue SystemCallError
      unreadable << "settings"
    end
  end
end
