require "fileutils"
require "json"

module Workspace
  # Gets the files of one `workflows.sources` entry. A local entry is checked and
  # answered in place: nothing is copied. A GitHub entry is read with `gh api`
  # (one directory listing per directory in the tree, then one raw fetch per file) and
  # written, with a `manifest.json`, into the directory the caller gives (`into:`; the
  # installer stages there and owns the swap into the cache directory
  # `<state_dir>/.workflows-sources/<sha256-of-entry>/`). The whole source tree is
  # carried, every extension: hidden files and directories are skipped, and a link, a
  # submodule or a source-owned `manifest.json` anywhere the walk looks refuses the
  # source. Credentials stay with `gh`; none is read here. The `gh` mechanics are
  # {GithubSourceClient}'s.
  class WorkflowSourceFetcher
    # Seconds one `gh` call may take.
    DEFAULT_TIMEOUT = GithubSourceClient::DEFAULT_TIMEOUT

    # The manifest's file name; it is not `.yml`, so the catalog skips it.
    MANIFEST = GithubSourceClient::MANIFEST

    # What a fetch answers.
    #
    # @!attribute dir [String] the directory holding the `.yml` files
    # @!attribute local [Boolean] true when +dir+ is the local source itself
    # @!attribute manifest [Hash, nil] what was written to `manifest.json`; nil for a local source
    Result = Struct.new(:dir, :local, :manifest, keyword_init: true)

    # Runs a command without a prompt, stopped when +timeout+ passes.
    #
    # @return [Array(String, String, Boolean)] stdout, stderr, success
    # @raise [Errno::ENOENT] if the command is not installed
    # @raise [Timeout::Error] if it ran past +timeout+
    def self.run(argv, chdir:, timeout:)
      GithubSourceClient.run(argv, chdir: chdir, timeout: timeout)
    end

    # @param runner [#call] `(argv, chdir:, timeout:)` returning `[stdout, stderr, success]`
    # @param home [String, nil] what a leading `~` stands for
    # @param timeout [Numeric] seconds one `gh` call may take
    # @param clock [#call] returns the time `installed_at` records
    # @param client [GithubSourceClient, nil] the `gh` mechanics; built from +runner+, +timeout+ and +clock+ when nil
    def initialize(runner: self.class.method(:run), home: ENV["HOME"], timeout: DEFAULT_TIMEOUT, clock: -> { Time.now }, client: nil)
      @home = home
      @client = client || GithubSourceClient.new(kind: "workflow", runner: runner, timeout: timeout, clock: clock)
    end

    # @param entry [String] one `workflows.sources` entry
    # @param into [String] a directory to write a remote source into (the caller owns it,
    #   for staging); a local source ignores it and answers its own directory
    # @return [Result]
    # @raise [Workspace::Error] `workflow_source_invalid`, `workflow_source_local_missing`,
    #   `workflow_source_gh_missing` or `workflow_source_failed`
    def fetch(entry, into:)
      parsed = parse(entry)
      return local(parsed) if parsed.kind == :local

      remote(entry, parsed, into)
    end

    private

    def parse(entry)
      WorkflowSource.parse(entry, home: @home)
    rescue Workspace::UsageError => e
      raise Workspace::Error.new(e.message, code: "workflow_source_invalid", details: {"source" => entry})
    end

    def local(parsed)
      unless File.directory?(parsed.path) && File.readable?(parsed.path) && File.executable?(parsed.path)
        raise Workspace::Error.new("Workflow source #{parsed.path} is not a readable directory.",
          code: "workflow_source_local_missing", details: {"source" => parsed.path})
      end
      Result.new(dir: parsed.path, local: true, manifest: nil)
    end

    def remote(entry, parsed, dir)
      FileUtils.mkdir_p(dir)
      parsed, files = @client.resolve(entry, parsed) { |candidate| walk(entry, candidate, candidate.path, dir, "") }
      manifest = @client.manifest(entry, parsed, files)
      AtomicFile.write(File.join(dir, MANIFEST), JSON.pretty_generate(manifest) + "\n", perm: 0o644)
      Result.new(dir: dir, local: false, manifest: manifest)
    end

    # Mirrors one directory of the source into +stage_dir+, under +prefix+ (its path
    # relative to the source's root), and answers the files it carried as
    # `{relative path => sha}`. Hidden files and directories are skipped silently and
    # hidden directories are not recursed into; a link, a submodule or a source-owned
    # `manifest.json` anywhere the walk looks refuses the source.
    def walk(entry, parsed, dir, stage_dir, prefix)
      doc = @client.directory(entry, parsed, dir)
      if prefix.empty?
        steps = doc.find { |item| item.is_a?(Hash) && item["name"] == "steps" }
        if steps && steps["type"] != "dir"
          raise @client.failed(entry, "#{parsed.path}/steps is a #{(steps["type"] == "symlink") ? "link" : steps["type"]}; a source's steps/ must be a real directory", nil)
        end
      end
      doc.select { |item| item.is_a?(Hash) }.sort_by { |item| item["name"].to_s }.each_with_object({}) do |item, files|
        name = item["name"].to_s
        next if name.start_with?(".")
        rel = prefix.empty? ? name : "#{prefix}/#{name}"
        case item["type"]
        when "dir"
          files.merge!(walk(entry, parsed, item["path"], stage_dir, rel))
        when "file"
          raise @client.failed(entry, "#{rel} is a manifest.json; workspace writes its own, so a source may not carry one", nil) if name == MANIFEST

          target = File.join(stage_dir, rel)
          FileUtils.mkdir_p(File.dirname(target))
          AtomicFile.write(target, @client.raw(entry, parsed, item["path"]), perm: 0o644)
          files[rel] = item["sha"]
        when "symlink"
          raise @client.failed(entry, "#{rel} is a link; a source's files must be real files", nil)
        when "commit"
          raise @client.failed(entry, "#{rel} is a submodule; a source's files must be real files", nil)
        end
      end
    end
  end
end
