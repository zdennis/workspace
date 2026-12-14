require "fileutils"

module Workspace
  # Copies one bundle into a directory the caller gives: `bundle.yml`, `workflows/`, `library/` and
  # `project-defaults/`, every file of them, and nothing else the source holds. A GitHub bundle is
  # read with `gh` at one commit. A local one is copied too, so editing it changes nothing until the
  # next install.
  #
  # It refuses what can't be copied faithfully, before it writes anything: links, submodules, paths
  # that leave the bundle, and names a Mac disk can't tell apart. What the files may hold is
  # {BundleContents}' answer.
  class BundleFetcher
    # What a fetch answers.
    #
    # @!attribute dir [String] the directory the bundle was copied into
    # @!attribute source [String] the source as given; the absolute path for a local one
    # @!attribute ref [String, nil] the ref as typed; nil for none and for a local source
    # @!attribute commit [String, nil] the commit every file was read at; nil for a local source
    Result = Struct.new(:dir, :source, :ref, :commit, keyword_init: true)

    # One thing a source holds. "type" is `:file`, `:link`, `:submodule` or `:other`; "size" is nil when there is no limit.
    Item = Struct.new(:path, :type, :executable, :size, keyword_init: true)

    # The top-level names that belong to a bundle.
    WANTED = [BundleManifest::FILE, *BundleContents::PARTS].freeze

    RELATIVE = %r{\A\.\.?(/|\z)}
    private_constant :Item, :WANTED, :RELATIVE

    # @param runner [#call] `(argv, chdir:, timeout:)` returning `[stdout, stderr, success]`
    # @param home [String, nil] what a leading `~` stands for
    # @param timeout [Numeric] seconds one `gh` call may take
    def initialize(runner: GithubSourceClient.method(:run), home: ENV["HOME"], timeout: GithubSourceClient::DEFAULT_TIMEOUT)
      @home = home
      @client = GithubSourceClient.new(kind: "bundle", runner: runner, timeout: timeout)
    end

    # @param source [String] a GitHub directory, as `workflows.sources` takes it, or a local one:
    #   absolute, from `~`, or relative when it starts with `.` or `..`
    # @param into [String] an empty or missing directory to copy into; the caller owns it, also after an error
    # @param working_dir [String] what a relative source starts from
    # @yieldparam dir [String] +into+, when it holds `bundle.yml` and nothing else has been read yet.
    #   An error raised here stops the fetch. The file is missing when the bundle has none.
    # @yieldparam files [Array<String>] the path of every file the fetch copies, `bundle.yml` included, sorted
    # @return [Result]
    # @raise [Workspace::Error] `bundle_source_invalid`, `bundle_source_local_missing`,
    #   `bundle_source_gh_missing` or `bundle_source_failed`; `bundle_forbidden` or `bundle_invalid`
    #   with every file that can't be copied in `details.problems`, as {BundleContents} gives them
    def fetch(source, into:, working_dir:, &block)
      parsed = parse(source, working_dir)
      (parsed.kind == :local) ? local(parsed.path, into, &block) : remote(source.strip, parsed, into, &block)
    end

    private

    def parse(source, working_dir)
      source = File.expand_path(source.strip, working_dir) if source.is_a?(String) && source.strip.match?(RELATIVE)
      WorkflowSource.parse(source, home: @home)
    rescue UsageError => e
      raise Error.new(e.message, code: "bundle_source_invalid", details: {"source" => source})
    end

    def remote(source, parsed, into, &block)
      parsed, listing = @client.resolve(source, parsed) { |candidate| @client.tree(source, candidate) }
      items = listing.reject { |entry| entry["type"] == "tree" }.map { |entry| listed_item(entry) }
      copy(source, items, into, ->(path) { @client.raw(source, parsed, "#{parsed.path}/#{path}") }, &block)
      Result.new(dir: into, source: source, ref: parsed.ref, commit: parsed.commit)
    end

    def listed_item(entry)
      type = case [entry["type"], entry["mode"]]
      in ["commit", _] then :submodule
      in ["blob", "120000"] then :link
      in ["blob", /\A100/] then :file
      else :other
      end
      Item.new(path: entry["path"], type: type, executable: entry["mode"] == "100755", size: entry["size"])
    end

    def local(path, into, &block)
      root = File.expand_path(path)
      unless File.directory?(root) && File.readable?(root) && File.executable?(root)
        raise Error.new("Bundle source #{root} is not a readable directory.", code: "bundle_source_local_missing", details: {"source" => root})
      end
      copy(root, local_items(root), into, ->(file) { read_local(File.join(root, file)) }, &block)
      Result.new(dir: into, source: root, ref: nil, commit: nil)
    end

    def local_items(root)
      names(root).select { |name| wanted?(name) }.flat_map { |name| walk(root, name) }
    rescue SystemCallError => e
      raise @client.failed(root, "the bundle can't be read: #{e.message}", nil)
    end

    def walk(root, path)
      full = File.join(root, path)
      stat = File.lstat(full)
      return names(full).flat_map { |name| walk(root, "#{path}/#{name}") } if stat.directory?
      type = if stat.symlink? then :link
      else
        stat.file? ? :file : :other
      end
      [Item.new(path: path, type: type, executable: stat.mode.anybits?(0o100))]
    end

    def names(dir) = Dir.children(dir, encoding: Encoding::UTF_8)

    # Doesn't follow a link put there since the walk.
    def read_local(path)
      File.open(path, File::RDONLY | File::NOFOLLOW | File::BINARY, &:read)
    end

    def copy(source, items, into, read)
      refuse(source, items.filter_map { |item| path_problem(item.path) })
      items = items.select { |item| wanted?(item.path.split("/").first) }.sort_by(&:path)
      items = items.reject { |item| item.type == :file && File.basename(item.path) == ".DS_Store" }
      refuse(source, items.filter_map { |item| item_problem(item) } + name_clashes(items.map(&:path)))

      manifest, rest = items.partition { |item| item.path == BundleManifest::FILE }
      write(source, manifest, into, read)
      yield into, items.map(&:path) if block_given?
      write(source, rest, into, read)
    end

    def wanted?(name) = WANTED.include?(fold(name))

    def path_problem(path)
      parts = path.split("/", -1)
      return unless parts.empty? || parts.any? { |part| ["", ".", ".."].include?(part) || part.include?("\0") }
      problem(path, BundleContents::INVALID_CODE, "is not a plain path inside the bundle")
    end

    def item_problem(item)
      case item.type
      when :link then problem(item.path, BundleContents::FORBIDDEN_CODE, "is a link; a bundle holds only real files")
      when :submodule then problem(item.path, BundleContents::FORBIDDEN_CODE, "is a git submodule; a bundle holds only its own files")
      when :other then problem(item.path, BundleContents::INVALID_CODE, "is not a regular file")
      else
        limit = GithubSourceClient::RAW_MAX_BYTES
        problem(item.path, BundleContents::INVALID_CODE, "is larger than #{limit / 1024 / 1024} MB, the most GitHub gives for one file") if item.size.to_i > limit
      end
    end

    # Directories count too: on a Mac disk the files of `skill/Deploy` and `skill/deploy` would be mixed.
    def name_clashes(paths)
      names = paths.flat_map { |path| path.split("/").each_with_object([]) { |part, all| all << [all.last, part].compact.join("/") } }
      names.uniq.group_by { |name| fold(name) }.values.select { |same| same.size > 1 }.map do |first, *others|
        problem(others.first, BundleContents::INVALID_CODE, "has the same name as #{first} on a Mac disk, which ignores letter case and how an accent is stored")
      end
    end

    # A name as a Mac disk compares it.
    def fold(name)
      return name unless name.valid_encoding?
      name.unicode_normalize(:nfd).downcase(:fold).unicode_normalize(:nfd)
    end

    def problem(path, code, message)
      {"file" => path.scrub, "key" => nil, "code" => code, "message" => message}
    end

    def refuse(source, problems)
      return if problems.empty?
      codes = problems.map { |each| each["code"] }
      code = codes.include?(BundleContents::FORBIDDEN_CODE) ? BundleContents::FORBIDDEN_CODE : BundleContents::INVALID_CODE
      summary = problems.map { |each| "#{each["file"]}: #{each["message"]}" }.join("; ")
      raise Error.new("The bundle can't be installed. #{summary}", code: code, details: {"source" => source, "problems" => problems})
    end

    # EXCL: a file that is already there is an error, never written over.
    def write(source, items, into, read)
      FileUtils.mkdir_p(into)
      items.each do |item|
        path = File.join(into, item.path)
        bytes = read.call(item.path)
        FileUtils.mkdir_p(File.dirname(path))
        File.open(path, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, item.executable ? 0o755 : 0o644) { |file| file.write(bytes) }
      end
    rescue SystemCallError => e
      raise @client.failed(source, "the bundle can't be copied: #{e.message}", nil)
    end
  end
end
