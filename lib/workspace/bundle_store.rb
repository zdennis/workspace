require "fileutils"
require "json"

module Workspace
  # What `workspace bundle` keeps under `<state_dir>/.bundles/`: the record of every
  # installed bundle (`bundles.json`), one snapshot of each bundle's files
  # (`snapshots/ID/`) and the lock an install, refresh or remove holds (`install.lock`).
  # The record says what a bundle wrote outside its snapshot, so a remove takes back only
  # that. It is written as `installing` before the first of those writes, naming the old
  # and the new contents, so an interrupted install can be run again or removed, and as
  # `removing` before a removal takes anything out. Its exact
  # shape is in `docs/architecture/bundle.md`.
  class BundleStore
    # The store's directory under the state root.
    DIR = ".bundles".freeze

    # The `version` of `bundles.json` this class reads and writes.
    VERSION = 1

    # A bundle's `state`: its install has started, or has finished, or its removal has started.
    INSTALLING = "installing".freeze
    INSTALLED = "installed".freeze
    REMOVING = "removing".freeze

    # The `ownership` of a library entry or setting: the bundle wrote it, or it was already there and the same.
    OWNED = "owned".freeze
    SHARED = "shared".freeze

    # @param state_dir [String] the state root
    # @param renamer [#call] `(from, to)` moves a directory, the seam for a failed swap
    def initialize(state_dir:, renamer: File.method(:rename))
      @dir = File.join(state_dir, DIR)
      @renamer = renamer
      @path = File.join(@dir, "bundles.json")
      @file = LockedJsonFile.new(@path, parse: method(:parse),
        access_error: ->(e) { unreadable("#{e.class}: errno #{e.errno}") })
    end

    # Holds the install lock for the block, waiting for another holder to finish. Not
    # reentrant: a second call inside the block waits for ever.
    #
    # @return [Object] the block's result
    def with_lock
      FileLock.new(File.join(@dir, "install.lock")).hold { yield }
    end

    # @return [Array<Hash>] every bundle's record, sorted by id; empty when none was ever saved
    # @raise [Workspace::Error] `bundle_record_unreadable`
    def all
      @file.peek { |doc| doc["bundles"].sort.map(&:last) }
    end

    # @param id [String]
    # @return [Hash, nil] the bundle's record
    # @raise [Workspace::Error] `bundle_record_unreadable`
    def find(id)
      @file.peek { |doc| doc["bundles"][id] }
    end

    # Writes one bundle's record whole, replacing the one it had.
    #
    # @param record [Hash] in the shape `docs/architecture/bundle.md` gives
    # @return [void]
    # @raise [ArgumentError] when the record doesn't have that shape
    # @raise [Workspace::Error] `bundle_record_unreadable`; the file is left as it was
    def save(record)
      fault = fault_of(record)
      raise ArgumentError, "bad bundle record: #{fault}" if fault
      @file.exclusive(write: :if_changed) { |doc| doc["bundles"][record["id"]] = record }
      nil
    end

    # Deletes one bundle's record; its snapshot stays.
    #
    # @param id [String]
    # @return [Boolean] false when there was none
    # @raise [Workspace::Error] `bundle_record_unreadable`; the file is left as it was
    def delete(id)
      @file.exclusive(write: :if_true) { |doc| !doc["bundles"].delete(id).nil? }
    end

    # @param id [String]
    # @return [String] where the bundle's snapshot lives, whether or not it exists
    # @raise [ArgumentError] when +id+ is not a bundle id
    def snapshot_dir(id)
      raise ArgumentError, "not a bundle id: #{id.inspect}" unless id.is_a?(String) && id.match?(IdPatterns::BUNDLE_ID)
      File.join(@dir, "snapshots", id)
    end

    # The directory that holds the bundle's snapshot now, for every reader of its files. That is
    # {#snapshot_dir}, or the copy set aside when a swap was killed between its two renames.
    # Moves nothing.
    #
    # @param id [String]
    # @return [String, nil] nil when there is no snapshot
    # @raise [ArgumentError] when +id+ is not a bundle id
    def current_snapshot_dir(id)
      target = snapshot_dir(id)
      [target, aside_of(target)].find { |dir| File.directory?(dir) }
    end

    # Where to stage a bundle's files: on the same disk as the snapshots, so {#swap_snapshot}
    # can rename it. The holder of the install lock makes it, and removes it when it is done.
    #
    # @return [String]
    def staging_dir
      File.join(@dir, "staging")
    end

    # Moves a staged directory into place as the bundle's snapshot. The old snapshot is
    # renamed aside first and put back when the move fails.
    #
    # @param id [String]
    # @param staged [String] a directory on the same disk; gone afterwards
    # @return [void]
    # @raise [SystemCallError] when a rename fails; the old snapshot is in place then
    def swap_snapshot(id, staged)
      target = snapshot_dir(id)
      aside = aside_of(target)
      FileUtils.mkdir_p(File.dirname(target))
      settle_aside(target, aside)
      had_one = File.directory?(target)
      File.rename(target, aside) if had_one
      begin
        @renamer.call(staged, target)
      rescue SystemCallError
        File.rename(aside, target) if had_one
        raise
      end
      FileUtils.rm_rf(aside)
      nil
    end

    # Deletes the bundle's snapshot. A copy a killed swap set aside goes first, so that a
    # delete killed in between leaves the snapshot itself.
    #
    # @param id [String]
    # @return [Boolean] false when there was no snapshot
    # @raise [SystemCallError] when a file can't be deleted
    def delete_snapshot(id)
      target = snapshot_dir(id)
      found = [aside_of(target), target].select { |dir| File.exist?(dir) }
      found.each { |dir| FileUtils.remove_entry(dir) }
      found.any?
    end

    # The directories the workflow catalog reads bundle definitions from. A bundle with no
    # `workflows/` in its snapshot is left out, and a record that can't be read gives none,
    # so a damaged record never stops the person's own workflows.
    #
    # @return [Hash{String=>String}] bundle id to directory, sorted by id
    def workflow_dirs
      all.filter_map { |record|
        snapshot = current_snapshot_dir(record["id"])
        dir = File.join(snapshot, "workflows") if snapshot
        [record["id"], dir] if dir && File.directory?(dir)
      }.to_h
    rescue Workspace::Error
      {}
    end

    # Which bundle holds each library entry, owned and shared ones alike.
    #
    # @return [Hash{String=>String}] library ref (`play/review`) to bundle id
    # @raise [Workspace::Error] `bundle_record_unreadable`
    def library_owners
      all.flat_map { |record| record["library"].keys.map { |ref| [ref, record["id"]] } }.to_h
    end

    private

    # A bundle id has no dot, so this is never another bundle's snapshot.
    def aside_of(target)
      "#{target}.replaced"
    end

    # A swap that was killed between its two renames left only the old snapshot, aside.
    def settle_aside(target, aside)
      return unless File.directory?(aside)
      File.exist?(target) ? FileUtils.remove_entry(aside) : File.rename(aside, target)
    end

    def parse(text)
      return {"version" => VERSION, "bundles" => {}} if text.nil?
      doc = JSON.parse(text)
      raise unreadable("it is not a bundle record") unless doc.is_a?(Hash) && doc["bundles"].is_a?(Hash)
      raise unreadable("its version is #{doc["version"].inspect}, and this workspace reads #{VERSION}") unless doc["version"] == VERSION
      doc["bundles"].each do |id, record|
        fault = fault_of(record)
        fault ||= "its id is not #{id.inspect}" unless record.is_a?(Hash) && record["id"] == id
        raise unreadable("bundle #{id.inspect}: #{fault}") if fault
      end
      doc
    rescue JSON::ParserError
      raise unreadable("it is not JSON")
    end

    def unreadable(reason)
      Workspace::Error.new("Can't use the bundle record #{@path}: #{reason}. Restore the file, or move it away and install each bundle again.",
        code: "bundle_record_unreadable", details: {"path" => @path})
    end

    # @return [String, nil] the first thing wrong with a record's shape
    def fault_of(record)
      return "it is not a mapping" unless record.is_a?(Hash)
      return "id" unless record["id"].is_a?(String) && record["id"].match?(IdPatterns::BUNDLE_ID)
      return "state" unless [INSTALLING, INSTALLED, REMOVING].include?(record["state"])
      %w[version source digest].each { |key| return key unless record[key].is_a?(String) }
      %w[ref commit checkout installed_at].each { |key| return key unless record[key].nil? || record[key].is_a?(String) }
      one = record["state"] == INSTALLED
      return "workflows" unless mapping_of?(record["workflows"]) { |row, id| id.match?(IdPatterns::WORKFLOW_ID) && digests?(row, one) }
      return "library" unless mapping_of?(record["library"]) { |row, ref| library_ref?(ref) && digests?(row, one) && ownership?(row) }
      return "projects" unless mapping_of?(record["projects"]) { |row| project?(row, one) }
      "commands" unless mapping_of?(record["commands"]) { |text| text.is_a?(String) }
    end

    def mapping_of?(value, &block)
      value.is_a?(Hash) && value.all? { |key, each| key.is_a?(String) && block.call(each, key) }
    end

    # Workflow ids and library refs become paths that a remove deletes.
    def library_ref?(ref)
      kind, name = ref.split("/", 2)
      LibraryStore::KINDS.include?(kind) && name.to_s.match?(IdPatterns::LIBRARY_NAME)
    end

    def digests?(row, one)
      row.is_a?(Hash) && contents?(row["digests"], one) && row["digests"].all?(String)
    end

    def ownership?(row)
      [OWNED, SHARED].include?(row["ownership"])
    end

    def project?(row, one)
      row.is_a?(Hash) && (row["checkout"].nil? || row["checkout"].is_a?(String)) && [true, false].include?(row["created_file"]) &&
        mapping_of?(row["settings"]) { |each| each.is_a?(Hash) && contents?(each["values"], one) && ownership?(each) && [nil, true].include?(each["absent"]) }
    end

    # A list of old and new contents; an installed bundle has only the one it installed.
    def contents?(list, one)
      list.is_a?(Array) && (one ? list.size == 1 : !list.empty?)
    end
  end
end
