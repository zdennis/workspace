require "fileutils"
require "json"

module Workspace
  # Gets the files of one `library.sources` entry. A local entry is checked and answered in
  # place: nothing is copied. A GitHub entry is read with `gh api` and written, with a
  # `manifest.json`, into the directory the caller gives (`into:`; the installer stages there
  # and owns the swap). The source's directory is laid out like a library scope: one directory
  # per kind in {LibraryStore::KINDS}. A file kind (`play/NAME.md`) keeps each `.md` file. A
  # directory kind ({LibraryStore::DIRECTORY_KINDS}) keeps one body file per entry, such as
  # `skill/NAME/SKILL.md`, never the whole tree. Other files are left behind. Credentials stay
  # with `gh`; none is read here. The `gh` mechanics are {GithubSourceClient}'s; an entry is
  # parsed by {WorkflowSource}, which is not specific to workflows.
  class LibrarySourceFetcher
    # Seconds one `gh` call may take.
    DEFAULT_TIMEOUT = GithubSourceClient::DEFAULT_TIMEOUT

    # The manifest's file name.
    MANIFEST = GithubSourceClient::MANIFEST

    # What a fetch answers.
    #
    # @!attribute dir [String] the directory holding the kind directories
    # @!attribute local [Boolean] true when +dir+ is the local source itself
    # @!attribute manifest [Hash, nil] what was written to `manifest.json`; nil for a local source
    Result = Struct.new(:dir, :local, :manifest, keyword_init: true)

    # @param runner [#call] `(argv, chdir:, timeout:)` returning `[stdout, stderr, success]`
    # @param home [String, nil] what a leading `~` stands for
    # @param timeout [Numeric] seconds one `gh` call may take
    # @param clock [#call] returns the time `installed_at` records
    # @param client [GithubSourceClient, nil] the `gh` mechanics; built from +runner+, +timeout+ and +clock+ when nil
    def initialize(runner: GithubSourceClient.method(:run), home: ENV["HOME"], timeout: DEFAULT_TIMEOUT, clock: -> { Time.now }, client: nil)
      @home = home
      @client = client || GithubSourceClient.new(kind: "library", runner: runner, timeout: timeout, clock: clock)
    end

    # @param entry [String] one `library.sources` entry
    # @param into [String] a directory to write a remote source into (the caller owns it,
    #   for staging); a local source ignores it and answers its own directory
    # @return [Result]
    # @raise [Workspace::Error] `library_source_invalid`, `library_source_local_missing`,
    #   `library_source_gh_missing` or `library_source_failed`
    def fetch(entry, into:)
      parsed = parse(entry)
      return local(parsed) if parsed.kind == :local

      remote(entry, parsed, into)
    end

    private

    def parse(entry)
      WorkflowSource.parse(entry, home: @home)
    rescue Workspace::UsageError => e
      raise Workspace::Error.new(e.message, code: "library_source_invalid", details: {"source" => entry})
    end

    def local(parsed)
      unless File.directory?(parsed.path) && File.readable?(parsed.path) && File.executable?(parsed.path)
        raise Workspace::Error.new("Library source #{parsed.path} is not a readable directory.",
          code: "library_source_local_missing", details: {"source" => parsed.path})
      end
      Result.new(dir: parsed.path, local: true, manifest: nil)
    end

    def remote(entry, parsed, dir)
      FileUtils.mkdir_p(dir)
      parsed, root = @client.resolve(entry, parsed) { |candidate| @client.directory(entry, candidate) }
      files = {}
      LibraryStore::KINDS.each do |kind|
        next unless dir_item?(root, kind)

        kind_items = @client.directory(entry, parsed, "#{parsed.path}/#{kind}")
        wanted(entry, parsed, kind, kind_items).each do |relative, item|
          write(dir, relative, @client.raw(entry, parsed, item["path"]))
          files[relative] = item["sha"]
        end
      end
      manifest = @client.manifest(entry, parsed, files)
      write(dir, MANIFEST, JSON.pretty_generate(manifest) + "\n")
      Result.new(dir: dir, local: false, manifest: manifest)
    end

    # @return [Array<Array(String, Hash)>] `[relative path, listing item]` for each file to fetch, by name
    def wanted(entry, parsed, kind, items)
      body = LibraryStore::DIRECTORY_KINDS[kind]
      items.select { |item| usable_name?(item, body ? nil : ".md", body ? "dir" : "file") }
        .sort_by { |item| item["name"] }
        .filter_map do |item|
          next [File.join(kind, item["name"]), item] unless body

          body_item = @client.directory(entry, parsed, item["path"]).find { |sub| body_file?(sub, body) }
          [File.join(kind, item["name"], body), body_item] if body_item
        end
    end

    def dir_item?(items, name)
      items.any? { |item| item.is_a?(Hash) && item["type"] == "dir" && item["name"] == name }
    end

    def body_file?(item, body)
      item.is_a?(Hash) && item["type"] == "file" && item["name"] == body && item["path"].is_a?(String)
    end

    # A file kind's item is a `.md` file whose stem is a library name; a directory kind's, a directory with one.
    def usable_name?(item, extension, type)
      return false unless item.is_a?(Hash) && item["type"] == type && item["path"].is_a?(String)

      name = item["name"].to_s
      name = name.delete_suffix(extension) if extension
      return false if extension && !item["name"].to_s.end_with?(extension)

      name.match?(IdPatterns::LIBRARY_NAME)
    end

    def write(dir, relative, text)
      path = File.join(dir, relative)
      FileUtils.mkdir_p(File.dirname(path))
      AtomicFile.write(path, text, perm: 0o644)
    end
  end
end
