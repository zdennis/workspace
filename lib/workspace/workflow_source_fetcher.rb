require "fileutils"
require "json"

module Workspace
  # Gets the files of one `workflows.sources` entry. A local entry is checked and
  # answered in place: nothing is copied. A GitHub entry is read with `gh api`
  # (one directory listing, a second for a `steps/` directory, then one raw fetch per `.yml` file) and written, with
  # a `manifest.json`, into the directory the caller gives (`into:`; the installer
  # stages there and owns the swap into the cache directory
  # `<state_dir>/.workflows-sources/<sha256-of-entry>/`). Credentials stay with
  # `gh`; none is read here. The `gh` mechanics are {GithubSourceClient}'s.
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
      files = {}
      parsed, (items, step_items) = @client.resolve(entry, parsed) { |candidate| listing(entry, candidate) }
      items.each do |item|
        AtomicFile.write(File.join(dir, item["name"]), @client.raw(entry, parsed, item["path"]), perm: 0o644)
        files[item["name"]] = item["sha"]
      end
      FileUtils.mkdir_p(File.join(dir, "steps")) unless step_items.empty?
      step_items.each do |item|
        AtomicFile.write(File.join(dir, "steps", item["name"]), @client.raw(entry, parsed, item["path"]), perm: 0o644)
        files["steps/#{item["name"]}"] = item["sha"]
      end
      manifest = @client.manifest(entry, parsed, files)
      AtomicFile.write(File.join(dir, MANIFEST), JSON.pretty_generate(manifest) + "\n", perm: 0o644)
      Result.new(dir: dir, local: false, manifest: manifest)
    end

    def listing(entry, parsed)
      doc = @client.directory(entry, parsed)
      steps = doc.find { |item| item.is_a?(Hash) && item["name"] == "steps" }
      files = doc.select { |item| usable_file?(item) }.sort_by { |item| item["name"] }
      [files, steps ? step_files(entry, parsed, steps) : []]
    end

    # The `.yml` files of the source's `steps/` directory, listed at the same commit. A `steps` that
    # is a link or a file, or a `.yml` item in it that is a link, refuses the source.
    def step_files(entry, parsed, steps)
      unless steps["type"] == "dir" && steps["path"].is_a?(String)
        raise @client.failed(entry, "#{parsed.path}/steps is a #{(steps["type"] == "symlink") ? "link" : steps["type"]}; a source's steps/ must be a real directory", nil)
      end
      items = @client.directory(entry, parsed, steps["path"]).select { |item| item.is_a?(Hash) && item["name"].to_s.end_with?(".yml") }
      link = items.find { |item| item["type"] == "symlink" }
      raise @client.failed(entry, "steps/#{link["name"]} is a link; a source's step library files must be real files", nil) if link
      items.select { |item| usable_file?(item) }.sort_by { |item| item["name"] }
    end

    def usable_file?(item)
      item.is_a?(Hash) && item["type"] == "file" && item["name"].to_s.end_with?(".yml") &&
        item["name"] !~ %r{[/\\]} && !item["name"].start_with?(".") && item["path"].is_a?(String)
    end
  end
end
