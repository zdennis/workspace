module Workspace
  # Maps every worktree directory the known projects have to each workspace name it could carry,
  # so a name with no config can be tied to a directory that still exists.
  #
  # It goes from directories to names, because a name such as `<repo>-<dir>` or a bare directory
  # name doesn't say which project it belongs to. A read that fails is never taken for "no such
  # directory": the names it could have hidden get an +unread+ reason.
  #
  # Read only. Every project is read once, on the first lookup; build a new one for fresh answers.
  class WorktreeNames
    WORKTREES_DIR = ".worktrees"

    # @!attribute present [Array<String>] real paths of the directories that exist and could have the name
    # @!attribute missing [Array<String>] recorded paths that could have the name and don't exist
    # @!attribute unread [String, nil] why a directory of this name could have been missed, nil when none could
    Lookup = Data.define(:present, :missing, :unread)

    # +path+ is in +state+ :present, :missing or :unread (with the +reason+).
    Directory = Data.define(:path, :names, :state, :reason)

    # A failed read that could hide a directory of any of the project +names+, and, by +also+,
    # of any :plain name (one with no project part), of :every name, or of no other (nil).
    Failure = Data.define(:reason, :names, :also) do
      def reaches?(name)
        return true if also == :every
        return true if names.any? { |own| WorkspaceName.same?(own, WorkspaceName.project_of(name)) }
        return false if WorkspaceName.worktree?(name)

        also == :plain || names.any? { |own| name.downcase.start_with?("#{own.downcase}-") }
      end
    end

    private_constant :Directory, :Failure

    # @param catalog [Workspace::ProjectCatalog] the known projects
    # @param git [Workspace::Git] lists a repository's worktrees and sanitizes directory names
    def initialize(catalog:, git:)
      @catalog = catalog
      @git = git
    end

    # @param name [String] a workspace name, in any case
    # @return [Lookup] frozen
    def lookup(name)
      read
      return Lookup.new(present: [].freeze, missing: [].freeze, unread: @catalog_failure) if @catalog_failure

      named = @directories.select { |directory| directory.names.any? { |other| WorkspaceName.same?(other, name) } }
      by_state = named.group_by(&:state)
      Lookup.new(
        present: paths(by_state[:present]),
        missing: paths(by_state[:missing]),
        unread: by_state[:unread]&.first&.reason || @failures.find { |failure| failure.reaches?(name) }&.reason
      )
    end

    private

    def paths(directories)
      directories.to_a.map(&:path).uniq.freeze
    end

    def read
      return if @directories

      directories = []
      @failures = []
      begin
        projects = @catalog.all
      rescue Workspace::Error, SystemCallError => error
        @catalog_failure = "the projects can't be read: #{error.message}"
        projects = []
      end
      @git_checkouts = projects.select { |project| project.vcs == "git" }.map(&:path)
      projects.each { |project| directories.concat(read_project(project)) }
      @directories = directories
    end

    def read_project(project)
      recorded = [project.path, *project.members.map(&:path)].reject { |path| path.to_s.empty? }.uniq
      fail_gone(project, recorded) if %w[broken unknown].include?(project.vcs)

      found = recorded + listed(project, recorded)
      checkouts = with_enclosing(found)
      names = project_names(project, checkouts)
      checkouts.each do |checkout|
        found.concat(worktrees_in(checkout))
      rescue SystemCallError => error
        fail_read(project, names, unreadable(File.join(checkout, WORKTREES_DIR), error))
      end
      found.uniq.map { |path| directory_at(path, project, names) }
    end

    # The names worktrees of the project may start with: `start` uses the config's name, or, where a
    # checkout has no config, the checkout's own (a linked one's in a bare repository).
    def project_names(project, checkouts)
      names = [project.name, *project.members.filter_map { |member| WorkspaceName.project_of(member.workspace) }]
      names.concat(checkouts.map { |path| WorkspaceLineage.name_from_path(path) })
      names.compact.reject(&:empty?).uniq
    end

    # Leaves out the name of a surrounding repository that is read as a project of its own, so that
    # one stale config doesn't reach every worktree name of a repository that reads well.
    def fail_gone(project, recorded)
      checkouts = with_enclosing(recorded).reject { |path| !recorded.include?(path) && @git_checkouts.include?(real(path)) }
      fail_read(project, project_names(project, checkouts), "the checkout of project #{project.name} is #{(project.vcs == "broken") ? "broken" : "gone"}")
    end

    def fail_read(project, names, reason, also: (project.vcs == "git") ? :plain : nil)
      @failures << Failure.new(reason: reason, names: names, also: also)
    end

    def listed(project, recorded)
      return [] unless project.vcs == "git"

      @git.list_worktrees(repo: project.path, strict: true)
    rescue Workspace::Error, SystemCallError => error
      # Without a `.git` main checkout, a worktree may be named after any linked one, which only the list tells.
      also = (File.basename(project.id) == ".git") ? :plain : :every
      fail_read(project, project_names(project, with_enclosing(recorded)), "the worktrees of #{project.path} can't be listed: #{detail(error)}", also: also)
      []
    end

    def with_enclosing(paths)
      (paths + paths.filter_map { |path| enclosing_checkout(path) }).uniq
    end

    def real(path)
      File.realpath(path)
    rescue SystemCallError
      path
    end

    # The checkout whose `.worktrees/` holds +path+. Its other worktrees are found this way
    # when the checkout itself has no config and +path+ is gone or broken.
    def enclosing_checkout(path)
      path[%r{\A(.+)/\.worktrees/[^/]+\z}, 1]
    end

    # @raise [SystemCallError] when there may be directories that can't be seen, a dangling link included
    def worktrees_in(checkout)
      dir = File.join(checkout, WORKTREES_DIR)
      Dir.children(dir).sort.map { |child| File.join(dir, child) }.reject { |path| File.file?(path) }
    rescue Errno::ENOENT, Errno::ENOTDIR
      raise if File.symlink?(dir)
      []
    end

    def directory_at(path, project, project_names)
      names = names_from_path(path, project_names)
      return Directory.new(path: path, names: names, state: :missing, reason: nil) unless File.stat(path).directory?

      marker = read_marker(path, project, project_names)
      names << marker if marker
      Directory.new(path: File.realpath(path), names: names, state: :present, reason: nil)
    rescue SystemCallError => error
      absent = [Errno::ENOENT, Errno::ENOTDIR].include?(error.class) && !File.symlink?(path)
      Directory.new(path: path, names: names, state: absent ? :missing : :unread, reason: absent ? nil : unreadable(path, error))
    end

    def names_from_path(path, project_names)
      dir = File.basename(path)
      suffix = @git.sanitize_for_filesystem(dir)
      names = project_names.map { |project| WorkspaceName.join(project, suffix) }
      names << WorkspaceLineage.name_from_path(path)
      names.concat(project_names.map { |project| "#{project}-#{dir.sub(/^\.+/, "")}" }) if enclosing_checkout(path)
      names
    end

    def read_marker(path, project, project_names)
      file = File.join(path, WorkspaceLineage::MARKER_FILE)
      File.read(file).scrub.strip
    rescue Errno::ENOENT
      nil
    rescue SystemCallError => error
      fail_read(project, project_names, unreadable(file, error))
      nil
    end

    def unreadable(path, error)
      "#{path} can't be read: #{detail(error)}"
    end

    # A system error's message without Ruby's ` @ function - path` tail.
    def detail(error)
      error.message.split(" @ ").first
    end
  end
end
