require "digest"
require "fileutils"
require "time"

module Workspace
  # The files of one library scope: a directory holding `<kind>/<name>.md`
  # entries and `skill/<name>/` directories, each a copy or a symlink to its
  # source. There is no index; the directory is the store. Writes go through
  # a temp file or directory and a rename, so a reader never sees a
  # half-written entry.
  class LibraryStore
    # The kinds an entry can have. An agent is a Claude Code subagent file; a
    # play is a document an agent reads and follows; a prompt is short text
    # sent as typed; a recipe is the YAML fields `start --recipe` applies (see
    # {RecipeFile}); a skill is a directory holding `SKILL.md`; a spine is a
    # template directory of plan-spine stage files; a template is a tmuxinator
    # template set, a directory holding `project.yml` and `worktree.yml`.
    KINDS = %w[agent play prompt recipe skill spine template].freeze

    # Kinds stored as a directory, and the file inside it that holds the body.
    DIRECTORY_KINDS = {"skill" => "SKILL.md", "spine" => "README.md", "template" => "README.md"}.freeze

    # Directory kinds whose body file may be missing: a spine or tmuxinator template needs no
    # `README.md`, which only describes it.
    OPTIONAL_BODY = %w[spine template].freeze

    # @param dir [String] the scope's directory
    # @param scope [String] "global" or "project"
    # @param project [String, nil] the project name for a project scope
    # @param renamer [#call] moves a finished temp entry into place, given the temp path and the entry path
    def initialize(dir:, scope:, project: nil, renamer: File.method(:rename))
      @dir = dir
      @renamer = renamer
      @scope = scope
      @project = project
    end

    # @return [String] the scope's directory
    attr_reader :dir

    # @return [String] "global" or "project"
    attr_reader :scope

    # @return [String, nil]
    attr_reader :project

    # @param kind [String]
    # @param name [String]
    # @return [String] where the entry lives, whether or not it exists: the
    #   file, or a skill's directory
    def path_for(kind, name)
      DIRECTORY_KINDS.key?(kind) ? File.join(@dir, kind, name) : File.join(@dir, kind, "#{name}.md")
    end

    # @param kind [String]
    # @param name [String]
    # @return [String] the file holding the entry's body: the entry itself, or a skill's `SKILL.md`
    def body_path(kind, name)
      DIRECTORY_KINDS.key?(kind) ? File.join(path_for(kind, name), DIRECTORY_KINDS[kind]) : path_for(kind, name)
    end

    # @param kind [String, nil] only this kind
    # @return [Array<Hash>] the entries, sorted by kind then name
    def entries(kind: nil)
      kinds = kind ? [kind] : KINDS
      kinds.flat_map do |k|
        ext = DIRECTORY_KINDS.key?(k) ? "" : ".md"
        Dir.glob(File.join(@dir, k, "*#{ext}")).map { |path| File.basename(path, ext) }
          .select { |name| name.match?(IdPatterns::LIBRARY_NAME) }.sort
          .map { |name| entry(k, name) }
      end
    end

    # @param kind [String]
    # @param name [String]
    # @return [Hash, nil] the entry, or nil when the store has none
    def find(kind, name)
      path = path_for(kind, name)
      (File.exist?(path) || File.symlink?(path)) ? entry(kind, name) : nil
    end

    # @param kind [String]
    # @param name [String]
    # @return [String] the entry's body (a skill's `SKILL.md`)
    # @raise [Workspace::Error] code `library_source_missing` when the file (or a link's target) can't be read
    def read(kind, name)
      File.read(body_path(kind, name))
    rescue SystemCallError => e
      raise Error.new("Can't read #{kind}/#{name}: #{e.message}", code: "library_source_missing",
        details: {"ref" => "#{kind}/#{name}", "path" => path_for(kind, name)})
    end

    # Stores `body` as the entry, replacing a copy or a link. A skill becomes
    # a directory holding only `SKILL.md`.
    #
    # @param kind [String]
    # @param name [String]
    # @param body [String]
    # @return [void]
    def write(kind, name, body)
      replace(kind, name) do |tmp|
        if DIRECTORY_KINDS.key?(kind)
          FileUtils.mkdir_p(tmp)
          File.write(File.join(tmp, DIRECTORY_KINDS[kind]), body)
        else
          File.write(tmp, body)
        end
      end
    end

    # Stores a copy of the directory `source`, replacing a copy or a link.
    #
    # @param kind [String] a directory kind
    # @param name [String]
    # @param source [String] a directory; a link to one is followed
    # @return [void]
    def copy_tree(kind, name, source)
      replace(kind, name) { |tmp| FileUtils.cp_r(File.realpath(source), tmp) }
    end

    # Stores a symlink to `target` as the entry, replacing a copy or a link.
    #
    # @param kind [String]
    # @param name [String]
    # @param target [String] an absolute path: a file, or a skill's directory
    # @return [void]
    def link(kind, name, target)
      replace(kind, name) { |tmp| File.symlink(target, tmp) }
    end

    # Deletes the entry, or the symlink; a link's target is never touched.
    #
    # @param kind [String]
    # @param name [String]
    # @return [void]
    def delete(kind, name)
      self.class.remove(path_for(kind, name))
    end

    # What a file or a directory holds, to tell whether two are the same: a
    # file's bytes, or a directory's files by relative path. Links are followed.
    #
    # @param path [String]
    # @return [String, Hash{String=>String}]
    def self.snapshot(path)
      return File.binread(path) unless File.directory?(path)
      root = File.realpath(path)
      Dir.glob("**/*", File::FNM_DOTMATCH, base: root).sort
        .select { |rel| File.file?(File.join(root, rel)) }
        .to_h { |rel| [rel, File.binread(File.join(root, rel))] }
    end

    # The regular files of a template folder by relative path, sorted; a link and any name starting with a dot
    # (`.DS_Store`, `.git`) are left out, so what is exported, imported and compared is the same set of files.
    #
    # @param path [String]
    # @return [Array<String>]
    def self.files_of(path)
      root = File.realpath(path)
      Dir.glob("**/*", base: root).sort.select do |rel|
        full = File.join(root, rel)
        File.file?(full) && !File.symlink?(full)
      end
    end

    # A digest of {.files_of} and what each holds, to tell whether two template folders are the same.
    #
    # @param path [String]
    # @return [String] sha256
    def self.tree_sha(path)
      root = File.realpath(path)
      Digest::SHA256.hexdigest(files_of(path).map { |rel| "#{rel}\0#{Digest::SHA256.file(File.join(root, rel)).hexdigest}\n" }.join)
    end

    # A digest of an entry, to tell whether it is still what was installed: a file's
    # bytes, or every file of a directory by relative path, dot files included and
    # `.DS_Store` left out. In a directory, a file its owner can execute is marked, so
    # losing or gaining that bit changes the digest; a single file's is not, since {#write}
    # doesn't keep it. Other mode bits and empty directories don't count. A link inside a
    # directory counts as a link and is never followed, so the directory differs from one
    # that holds a real file there.
    #
    # @param path [String]
    # @return [String, nil] sha256; nil when there is nothing at +path+, or it is a link
    # @raise [SystemCallError] when a file or directory can't be read
    def self.digest(path)
      stat = begin
        File.lstat(path)
      rescue Errno::ENOENT, Errno::ENOTDIR
        nil
      end
      return nil if stat.nil? || stat.symlink?
      return Digest::SHA256.file(path).hexdigest unless stat.directory?
      Digest::SHA256.hexdigest(digest_lines(path.b).sort.join)
    end

    # One line per file and link under `root`. Reads each directory itself, since `Dir.glob`
    # leaves out one it can't read without saying so.
    def self.digest_lines(root, prefix = "".b)
      Dir.children(root).map(&:b).flat_map do |name|
        next [] if name == ".DS_Store"
        full = File.join(root, name)
        rel = prefix + name
        stat = File.lstat(full)
        next digest_lines(full, "#{rel}/") if stat.directory?
        next ["#{rel}\0link #{Digest::SHA256.hexdigest(File.readlink(full))}\n"] if stat.symlink?
        mark = (stat.mode & 0o100).zero? ? "" : "executable "
        ["#{rel}\0#{mark}#{Digest::SHA256.file(full).hexdigest}\n"]
      end
    end
    private_class_method :digest_lines

    # Removes a file, a symlink (never its target) or a directory tree.
    #
    # @param path [String]
    # @return [void]
    def self.remove(path)
      if File.directory?(path) && !File.symlink?(path)
        FileUtils.rm_rf(path)
      else
        File.unlink(path)
      end
    end

    private

    # Builds the new entry at a temp path, then renames it into place. A
    # directory can't be renamed over a link or a directory, so whatever is there
    # is moved aside first, and put back if the rename fails.
    def replace(kind, name)
      path = path_for(kind, name)
      FileUtils.mkdir_p(File.dirname(path))
      tmp = "#{path}.tmp-#{Process.pid}"
      yield tmp
      if File.exist?(path) || File.symlink?(path)
        old = "#{path}.old-#{Process.pid}"
        File.rename(path, old)
      end
      begin
        @renamer.call(tmp, path)
      rescue SystemCallError
        File.rename(old, path) if old
        old = nil
        raise
      end
      self.class.remove(old) if old
    ensure
      self.class.remove(tmp) if tmp && (File.symlink?(tmp) || File.exist?(tmp))
    end

    def entry(kind, name)
      path = path_for(kind, name)
      link = File.symlink?(path) ? File.readlink(path) : nil
      body = body_path(kind, name)
      has_body = File.file?(body) && File.readable?(body)
      readable = OPTIONAL_BODY.include?(kind) ? File.directory?(path) && File.readable?(path) : has_body
      stat = begin
        File.stat(path)
      rescue SystemCallError
        File.lstat(path)
      end
      result = {
        "kind" => kind, "name" => name, "ref" => "#{kind}/#{name}",
        "scope" => @scope, "project" => @project,
        "path" => path, "link" => link, "readable" => readable,
        "description" => has_body ? description(File.read(body)) : nil,
        "updated_at" => stat.mtime.utc.iso8601
      }
      result["files"] = readable ? template_files(path) : [] if %w[spine template].include?(kind)
      result
    end

    # The regular files of a template directory by relative path, sorted; a link
    # inside it and a name starting with a dot are left out.
    def template_files(path)
      root = File.realpath(path)
      Dir.glob("**/*", base: root).sort.select do |rel|
        full = File.join(root, rel)
        File.file?(full) && !File.symlink?(full)
      end
    rescue SystemCallError
      []
    end

    # The `description:` frontmatter key when the file has one, else its first heading.
    def description(body)
      if body.start_with?("---\n") && (front = body.split(/^---\s*$\n?/, 3)[1])
        if (m = front.match(/^description:\s*(.+?)\s*$/))
          return m[1].sub(/\A(["'])(.*)\1\z/, '\2')
        end
      end
      body.lines.find { |line| line.start_with?("#") }&.sub(/\A#+\s*/, "")&.strip
    end
  end
end
