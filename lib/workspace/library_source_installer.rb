require "fileutils"
require "json"
require "yaml"

module Workspace
  # Installs the `library.sources` entries into the global library. Each source is fetched
  # into a staging directory (a local one is read in place, never copied), and every entry in
  # it is checked before anything is written: the name, the recipe's fields, a `SKILL.md`, no
  # `prompt_file:`, no link. A source with any invalid entry, or an entry that would replace a
  # different one already in the global library, is refused whole; the other sources still
  # install. Then the entries are written to the global {LibraryStore} (never the built-in or
  # a project store) and a GitHub source's staging directory is swapped into its cache
  # directory, which keeps the manifest of what was installed. An entry the same source's
  # previous manifest recorded and the source no longer holds is removed from the global
  # library; nothing a source never installed is ever removed.
  #
  # An entry an installed bundle holds is off limits to a listed source, with or without
  # `force`. A bundle's own `library/` directory is installed with {#check_directory} and
  # {#apply_directory}, which know from the bundle's record which entries it wrote.
  class LibrarySourceInstaller
    # Code of a problem entry for a prompt or recipe that sets `prompt_file:`.
    PROMPT_FILE_CODE = "library_source_prompt_file".freeze

    # Code of a problem entry for an entry that is not shaped like a library entry.
    INVALID_CODE = "library_source_invalid".freeze

    # Code of a problem entry for an entry that would replace a different one.
    EXISTS_CODE = "library_entry_exists".freeze

    # What a bundle's install does to one library entry.
    #
    # - `ref`: `KIND/NAME`
    # - `outcome`:
    #   - `:installed`: nothing is there, and the bundle's entry is written
    #   - `:updated`: the bundle's entry replaces one it wrote before
    #   - `:unchanged`: the same entry is there already, written by the bundle (`owned`) or not (`shared`)
    #   - `:removed`: the bundle no longer holds the entry it wrote, and it is deleted
    #   - `:kept`: the bundle no longer holds the entry, and it stays: it was edited, or the bundle didn't write it
    #   - `:absent`: the bundle no longer holds the entry, and it is gone already
    # - `old`: the {LibraryStore.digest} of what is there now, nil for nothing, a link or what can't be read
    # - `wanted`: the digest of the bundle's entry, nil when the bundle no longer holds it
    # - `ownership`: `owned` or `shared`, as the record is to say it
    # - `digests`: the digests to list in an `installing` record, newest first
    # - `source`: the path of the bundle's entry, nil when the bundle no longer holds it
    DirectoryRow = Data.define(:ref, :outcome, :old, :wanted, :ownership, :digests, :source) do
      # @return [Boolean] whether the global library changes for this entry
      def change? = %i[installed updated removed].include?(outcome)
    end

    # - `rows`: one {DirectoryRow} for each entry of the directory or the record, sorted by ref; none when there is a problem
    # - `problems`: rows of "file" (relative to the directory), "code" and "message"
    DirectoryCheck = Data.define(:rows, :problems) do
      # @return [Boolean] whether the global library has to be written
      def change? = rows.any?(&:change?)

      # @return [Hash] the bundle's `library` mapping for the record saved before the first write
      def installing_record
        rows.to_h { |row| [row.ref, {"digests" => row.digests, "ownership" => row.ownership}] }
      end

      # @return [Hash] the bundle's `library` mapping for the record saved at the end: one digest for each entry, and
      #   none for an entry the bundle no longer holds
      def installed_record
        rows.select(&:wanted).to_h { |row| [row.ref, {"digests" => [row.wanted], "ownership" => row.ownership}] }
      end
    end

    # Stands for a link in the global library, which has no digest and is never a bundle's.
    LINK = :link
    private_constant :LINK

    # @param source_dirs [Workspace::LibrarySourceDirs] lists the entries
    # @param fetcher [Workspace::LibrarySourceFetcher]
    # @param store [Workspace::LibraryStore] the global library store entries are written to; any other scope is refused
    # @param state_dir [String] the state root the cache lives under
    # @param owners [#call] answers which bundle holds each entry (ref to bundle id), as {BundleStore#library_owners};
    #   what it raises stops {#install} before anything is written
    # @param lock [#call] runs the block it is given while no bundle is installed or removed, as {BundleStore#with_lock};
    #   held from the check to the last write of {#install}, not over the fetches and not for a dry run
    # @raise [ArgumentError] when +store+ is not the global scope
    def initialize(source_dirs:, fetcher:, store:, state_dir:, owners: -> { {} }, lock: ->(&block) { block.call })
      raise ArgumentError, "LibrarySourceInstaller writes only to the global library (got a #{store.scope} store)" unless store.scope == "global"
      @source_dirs = source_dirs
      @fetcher = fetcher
      @store = store
      @state_dir = state_dir
      @owners = owners
      @lock = lock
    end

    # @param only [Integer, nil] the 1-based position of the one source to install; nil installs every one
    # @param force [Boolean] replace an entry that exists in the global library with different content
    # @param dry_run [Boolean] fetch and check, report the outcomes, write nothing
    # @return [Hash{String=>Object}] "sources" (a row per source: "index", "source", "kind" `local` or `github`, "ref" and "commit" (nil for a local source),
    #   "outcome" `installed`, `unchanged` or `refused`, "path", "entries" (rows of "kind", "name", "ref" and
    #   "outcome" `installed`, `updated`, `unchanged` or `refused`), "removed" (refs), "problems" (rows of "file",
    #   "code", "message")), "dry_run" and "failed" (true when a source was refused)
    # @raise [Workspace::UsageError] when +only+ is not a position in the list
    # A fetch that fails (`library_source_invalid`, `library_source_local_missing`, `library_source_gh_missing` or
    # `library_source_failed`) refuses that source alone, with the error as its problem.
    # @raise [Workspace::Error] `bundle_record_unreadable` when it can't be told which entries the installed bundles hold
    def install(only: nil, force: false, dry_run: false)
      entries = @source_dirs.entries
      targets = targets_for(entries, only)
      staged = {}
      begin
        failures = {}
        targets.each do |n|
          staged[n] = stage(entries[n - 1])
        rescue Workspace::Error => e
          failures[n] = e
        end
        settle = -> { check_and_apply(entries, targets, staged, failures, force, dry_run) }
        works = (targets.empty? || dry_run) ? settle.call : @lock.call(&settle)
        rows = works.map { |work| row(work) }
        {"sources" => rows, "dry_run" => dry_run, "failed" => rows.any? { |each| each["outcome"] == "refused" }}
      ensure
        staged.each_value { |each| FileUtils.rm_rf(each.staging) }
      end
    end

    # Works out what installing a bundle's library directory does to the global library. Writes
    # nothing. The bundle's entry goes where nothing is, or over one the record says the bundle
    # wrote; any other entry with different content is a problem. Other bundles are not looked at.
    #
    # @param dir [String] laid out as a source is, `KIND/...`; one that isn't there holds no entries,
    #   so every recorded one counts as dropped
    # @param owned [Hash{String=>Hash}] the bundle's `library` mapping in the record as it is (ref to `digests` and
    #   `ownership`), an `installing` one included; empty when there is none
    # @return [DirectoryCheck]
    def check_directory(dir, owned:)
      items, problems = scan(dir)
      rows = items.filter_map { |item| held_row(item, owned[ref(item)], problems) }
      return DirectoryCheck.new(rows: [], problems: problems) unless problems.empty?
      dropped = owned.except(*items.map { |item| ref(item) }).map { |each, entry| dropped_row(each, entry) }
      DirectoryCheck.new(rows: (rows + dropped).sort_by(&:ref), problems: problems)
    end

    # Makes the changes {#check_directory} worked out. The directory it read must still be as it
    # was. Every entry to replace or delete is looked at again, all of them before the first write
    # and each one just before its own, so one that was edited since is left alone.
    #
    # @param checked [DirectoryCheck] one without problems
    # @return [void]
    # @raise [ArgumentError] when +checked+ has problems
    # @raise [Workspace::Error] `library_entry_exists` when an entry is not as it was; entries before it may be written
    # @raise [SystemCallError] when an entry can't be written or deleted; entries before it may be written
    def apply_directory(checked)
      raise ArgumentError, "the directory has problems" unless checked.problems.empty?
      rows = checked.rows.select(&:change?)
      rows.each { |row| recheck(row) }
      rows.each do |row|
        there = recheck(row)
        kind, name = row.ref.split("/", 2)
        if row.outcome == :removed
          take_out(@store.path_for(kind, name), row.ref, there) if there
        else
          put(kind, name, row.source)
        end
      end
      nil
    end

    private

    Staged = Struct.new(:dir, :local, :manifest, :staging, :target, keyword_init: true)
    Item = Struct.new(:kind, :name, :path, :outcome, :snapshot, keyword_init: true)
    Work = Struct.new(:index, :entry, :staged, :items, :problems, :previous, :removed, keyword_init: true)

    def check_and_apply(entries, targets, staged, failures, force, dry_run)
      claims = {}
      # Read after the fetches, which can take long enough for a bundle to be installed meanwhile.
      owners = targets.empty? ? {} : @owners.call
      works = targets.map { |n| failures[n] ? failed_work(n, entries[n - 1], failures[n]) : check(n, entries[n - 1], staged[n], claims, owners, force) }
      settle_removals(works, claims, owners, entries - targets.map { |n| entries[n - 1] })
      works.each { |work| apply(work) } unless dry_run
      works
    end

    def targets_for(entries, only)
      unless only.nil?
        unless only.is_a?(Integer) && (1..entries.size).cover?(only)
          listed = entries.empty? ? "none is listed" : "#{entries.size} listed"
          raise Workspace::UsageError, "--source #{only} is not a position in library.sources (#{listed})."
        end
      end
      targets = only ? [only] : (1..entries.size).to_a
      # Duplicate entries share one cache directory; the first position installs it.
      seen = {}
      targets.select { |n| seen.key?(entries[n - 1]) ? false : (seen[entries[n - 1]] = true) }
    end

    def stage(entry)
      target = LibrarySourceDirs.cache_dir(@state_dir, entry)
      staging = "#{target}.staging-#{Process.pid}"
      FileUtils.rm_rf(staging)
      fetched = false
      begin
        result = @fetcher.fetch(entry, into: staging)
        fetched = true
      ensure
        FileUtils.rm_rf(staging) unless fetched
      end
      Staged.new(dir: result.dir, local: result.local, manifest: result.manifest, staging: staging, target: target)
    end

    def check(index, entry, staged, claims, owners, force)
      items, problems = scan(staged.dir)
      previous = staged.local ? [] : previous_refs(staged.target)
      items.each do |item|
        item.snapshot = LibraryStore.snapshot(item.path)
      rescue SystemCallError => e
        problems << problem(ref(item), INVALID_CODE, "can't be read (#{e.class})")
      end
      items.each do |item|
        next if item.snapshot.nil?
        snapshot = item.snapshot
        existing = @store.find(item.kind, item.name)
        clash = claims[ref(item)]
        holder = owners[ref(item)]
        if holder && !(existing && same_content?(item, snapshot))
          problems << problem(ref(item), EXISTS_CODE, existing ? "the bundle #{holder} holds a different #{ref(item)}, which no library source may replace, with or without force; take it out of the source, or remove the bundle" : "the bundle #{holder} holds #{ref(item)}, which is missing from the global library; install the bundle again first")
        elsif clash && clash != snapshot && !force
          problems << problem(ref(item), EXISTS_CODE, "another library source holds a different #{ref(item)}; pass force to let the later one replace it")
        elsif existing.nil?
          item.outcome = "installed"
        elsif same_content?(item, snapshot)
          item.outcome = "unchanged"
        elsif force || previous.include?(ref(item))
          item.outcome = "updated"
        else
          problems << problem(ref(item), EXISTS_CODE, "#{ref(item)} already exists in the global library with different content; pass force to replace it")
        end
      end
      if problems.empty?
        items.each { |item| claims[ref(item)] = item.snapshot }
      else
        items.each { |item| item.outcome = "refused" }
      end
      Work.new(index: index, entry: entry, staged: staged, items: items, problems: problems, previous: previous, removed: [])
    end

    def same_content?(item, snapshot)
      LibraryStore.snapshot(@store.path_for(item.kind, item.name)) == snapshot
    rescue SystemCallError
      false
    end

    def failed_work(index, entry, error)
      Work.new(index: index, entry: entry, staged: nil, items: [], previous: [], removed: [],
        problems: [problem(entry, error.code, error.message)])
    end

    # What a source's previous manifest recorded and the source no longer holds, if the global
    # library still has it, no bundle holds it and no other source does: not one in this run, and
    # not one left out of this run, as its cache manifest shows.
    def settle_removals(works, claims, owners, outside)
      elsewhere = outside.flat_map { |entry| previous_refs(LibrarySourceDirs.cache_dir(@state_dir, entry)) }
      works.each do |work|
        next unless work.problems.empty?
        held = work.items.map { |item| ref(item) }
        work.removed = (work.previous - held).reject { |each| claims.key?(each) || owners.key?(each) || elsewhere.include?(each) }.select do |each|
          kind, name = each.split("/", 2)
          @store.find(kind, name)
        end
      end
    end

    def apply(work)
      return unless work.problems.empty?
      work.items.each do |item|
        put(item.kind, item.name, item.path) unless item.outcome == "unchanged"
      end
      work.removed.each { |each| @store.delete(*each.split("/", 2)) }
      swap(work.staged)
    end

    def put(kind, name, path)
      if LibraryStore::DIRECTORY_KINDS.key?(kind)
        @store.copy_tree(kind, name, path)
      else
        @store.write(kind, name, File.binread(path))
      end
    end

    # Renamed aside first, so that a delete killed halfway doesn't leave part of a directory
    # that looks like an edited entry. Unlike the store's #delete, it raises when a file stays.
    # The entry is put back when nothing in it was deleted yet.
    def take_out(path, ref, digest)
      aside = "#{path}.old-#{Process.pid}"
      File.rename(path, aside)
      FileUtils.remove_entry(aside)
    rescue SystemCallError => e
      raise unless File.exist?(aside)
      raise e.class, "part of #{ref} could not be deleted and is left in #{aside}, which you can delete by hand" unless whole?(aside, digest)
      File.rename(aside, path)
      raise
    end

    def whole?(path, digest)
      LibraryStore.digest(path) == digest
    rescue SystemCallError
      false
    end

    # @return [DirectoryRow, nil] nil when the entry can't be installed, with the reason added to +problems+
    def held_row(item, entry, problems)
      wanted = begin
        LibraryStore.digest(item.path)
      rescue SystemCallError => e
        problems << problem(ref(item), INVALID_CODE, "can't be read (#{e.class})")
        return nil
      end
      there = found_at(ref(item))
      recorded = (entry && entry["ownership"] == BundleStore::OWNED) ? entry["digests"] : []
      ours = there.nil? || recorded.include?(there)
      unless ours || there == wanted
        problems << problem(ref(item), EXISTS_CODE, "#{taken(there, recorded)}; to use the bundle's, run `workspace library remove #{ref(item)}` and install again")
        return nil
      end
      outcome = if there == wanted
        :unchanged
      else
        there ? :updated : :installed
      end
      DirectoryRow.new(ref: ref(item), outcome: outcome, old: there, wanted: wanted, source: item.path,
        ownership: ours ? BundleStore::OWNED : BundleStore::SHARED, digests: ours ? [wanted, *recorded].uniq : [wanted])
    rescue SystemCallError => e
      problems << problem(ref(item), EXISTS_CODE, "can't be read in the global library (#{e.class})")
      nil
    end

    def taken(there, recorded)
      return "is a link in the global library, which a bundle never replaces" if there == LINK
      return "was changed in the global library since this bundle wrote it" if recorded.any?
      "is already in the global library with different content"
    end

    def dropped_row(ref, entry)
      there = begin
        found_at(ref)
      rescue SystemCallError
        LINK
      end
      outcome = if there.nil?
        :absent
      else
        (entry["ownership"] == BundleStore::OWNED && entry["digests"].include?(there)) ? :removed : :kept
      end
      DirectoryRow.new(ref: ref, outcome: outcome, old: (there unless there == LINK), wanted: nil, source: nil,
        ownership: entry["ownership"], digests: entry["digests"])
    end

    # @return [String, Symbol, nil] the digest of the entry in the global library, LINK for a link, nil for nothing
    def found_at(ref)
      path = @store.path_for(*ref.split("/", 2))
      LibraryStore.digest(path) || (LINK if File.symlink?(path))
    end

    # @return [String, nil] the digest of what is there, the one the check found; nil for nothing
    def recheck(row)
      there = found_at(row.ref)
      return there if there.nil? || there == row.old
      raise Workspace::Error.new("#{row.ref} in the global library changed while the bundle was being installed, so it was left alone. Install the bundle again.",
        code: EXISTS_CODE, details: {"ref" => row.ref, "scope" => @store.scope})
    end

    def row(work)
      refused = !work.problems.empty?
      unchanged = work.items.all? { |item| item.outcome == "unchanged" } && work.removed.empty?
      manifest = work.staged&.manifest
      {"index" => work.index, "source" => work.entry, "kind" => kind_of(work.staged),
       "ref" => manifest&.fetch("ref", nil), "commit" => manifest&.fetch("commit", nil),
       "outcome" => if refused
                      "refused"
                    else
                      (unchanged ? "unchanged" : "installed")
                    end,
       "path" => work.staged && (work.staged.local ? work.staged.dir : work.staged.target),
       "entries" => work.items.map { |item| {"kind" => item.kind, "name" => item.name, "ref" => ref(item), "outcome" => item.outcome} },
       "removed" => work.removed, "problems" => work.problems}
    end

    def kind_of(staged)
      return "unknown" unless staged

      staged.local ? "local" : "github"
    end

    # Finds the entries of a source directory and what is wrong with them.
    def scan(dir)
      items = []
      problems = []
      LibraryStore::KINDS.each do |kind|
        kind_dir = File.join(dir, kind)
        next unless File.exist?(kind_dir) || File.symlink?(kind_dir)
        if File.symlink?(kind_dir) || !File.directory?(kind_dir)
          problems << problem(kind, INVALID_CODE, "must be a real directory")
          next
        end
        body = LibraryStore::DIRECTORY_KINDS[kind]
        Dir.children(kind_dir).sort.each do |child|
          path = File.join(kind_dir, child)
          if body
            scan_directory(kind, child, path, body, items, problems) if File.directory?(path) || File.symlink?(path)
          elsif child.end_with?(".md")
            scan_file(kind, child.delete_suffix(".md"), path, items, problems)
          end
        end
      end
      [items, problems]
    end

    def scan_file(kind, name, path, items, problems)
      file = "#{kind}/#{name}.md"
      found = problems.size
      problems << problem(file, INVALID_CODE, "the name must be a library name: lowercase letters, digits and single hyphens") unless IdPatterns::LIBRARY_NAME.match?(name)
      problems << problem(file, INVALID_CODE, "is a link; a source's entries must be real files") if File.symlink?(path)
      problems << problem(file, INVALID_CODE, "is not a file") if !File.symlink?(path) && !File.file?(path)
      problems.concat(content_problems(kind, name, file, path)) if problems.size == found
      items << Item.new(kind: kind, name: name, path: path) if problems.size == found
    end

    def scan_directory(kind, name, path, body, items, problems)
      file = "#{kind}/#{name}"
      found = problems.size
      problems << problem(file, INVALID_CODE, "the name must be a library name: lowercase letters, digits and single hyphens") unless IdPatterns::LIBRARY_NAME.match?(name)
      if File.symlink?(path)
        problems << problem(file, INVALID_CODE, "is a link; a source's entries must be real directories")
      else
        body_path = File.join(path, body)
        needs_body = !LibraryStore::OPTIONAL_BODY.include?(kind)
        problems << problem("#{file}/#{body}", INVALID_CODE, "is missing; a #{kind} holds a #{body}") if needs_body && !(File.file?(body_path) && !File.symlink?(body_path))
        linked = Dir.glob("**/*", File::FNM_DOTMATCH, base: path).find { |rel| File.symlink?(File.join(path, rel)) }
        problems << problem("#{file}/#{linked}", INVALID_CODE, "is a link; a source's entries must hold real files") if linked
      end
      items << Item.new(kind: kind, name: name, path: path) if problems.size == found
    end

    def content_problems(kind, name, file, path)
      return [] unless %w[prompt recipe].include?(kind)
      text = File.read(path, encoding: Encoding::UTF_8)
      return [problem(file, INVALID_CODE, "is not valid UTF-8 text")] unless text.valid_encoding?
      return [problem(file, PROMPT_FILE_CODE, "sets prompt_file:, which a library source may not (use prompt:)")] if prompt_file?(kind, text)
      return [] unless kind == "recipe"
      RecipeFile.parse(text, ref: "#{kind}/#{name}")
      []
    rescue Workspace::Error => e
      (e.details["problems"] || [e.message]).map { |message| problem(file, e.code, message) }
    rescue SystemCallError => e
      [problem(file, INVALID_CODE, "can't be read (#{e.class})")]
    end

    # Any `prompt_file:` in a recipe, or in a prompt's frontmatter.
    def prompt_file?(kind, text)
      body = text
      if text.start_with?("---\n", "---\r\n")
        body = text.split(/^---\s*$\r?\n?/, 3)[1].to_s
      elsif kind == "prompt"
        return false
      end
      found = ->(node) do
        case node
        when Hash then node.any? { |key, value| key == "prompt_file" || found.call(value) }
        when Array then node.any? { |each| found.call(each) }
        else false
        end
      end
      found.call(YAML.safe_load(body))
    rescue Psych::Exception, ArgumentError
      false
    end

    def problem(file, code, message)
      {"file" => file, "code" => code, "message" => message}
    end

    def ref(item)
      "#{item.kind}/#{item.name}"
    end

    # The `kind/name` refs the cache directory's manifest recorded, or none when it has no readable one.
    def previous_refs(target)
      doc = JSON.parse(File.read(File.join(target, LibrarySourceFetcher::MANIFEST)))
      files = doc.is_a?(Hash) ? doc["files"] : nil
      return [] unless files.is_a?(Hash)
      files.keys.filter_map { |key| ref_of(key) }.uniq
    rescue SystemCallError, JSON::ParserError
      []
    end

    def ref_of(file)
      kind, name, rest = file.to_s.split("/", 3)
      return nil unless LibraryStore::KINDS.include?(kind) && name
      body = LibraryStore::DIRECTORY_KINDS[kind]
      if body
        name = nil unless rest == body
      else
        name = (rest.nil? && name.end_with?(".md")) ? name.delete_suffix(".md") : nil
      end
      (name && IdPatterns::LIBRARY_NAME.match?(name)) ? "#{kind}/#{name}" : nil
    end

    # The old cache is renamed aside first and the staging directory takes its place in one
    # rename, so a source is never without a cache; a failed rename puts the old one back.
    def swap(staged)
      return if staged.local
      FileUtils.mkdir_p(File.dirname(staged.target))
      return File.rename(staged.staging, staged.target) unless File.directory?(staged.target)

      aside = "#{staged.target}.replaced-#{Process.pid}"
      FileUtils.rm_rf(aside)
      File.rename(staged.target, aside)
      begin
        File.rename(staged.staging, staged.target)
      rescue SystemCallError
        File.rename(aside, staged.target)
        raise
      end
      FileUtils.rm_rf(aside)
    end
  end
end
