require "yaml"

module Workspace
  # A repository's project defaults: the file `<defaults_dir>/<owner>/<repo>/project.yml` that
  # seeds a new project's settings. Finds that file from a checkout's `origin` remote, checks its
  # keys against {ConfigSchema}, compares it with a project's settings and installs it into a
  # project that has none.
  #
  # A key is a project default when it is settable and may be set in a project's file
  # (`overridable_in?(:project)`); that includes global-scope keys such as `workflows.by_ref.*`.
  class ProjectDefaults
    # What {#install_if_absent} has to say: a note for stdout or a warning for stderr.
    Outcome = Struct.new(:kind, :message)

    # Flattens a nested mapping. A list is one value, and so is an empty mapping.
    #
    # @param hash [Hash] a defaults or settings mapping
    # @param prefix [String, nil] the dotted key the mapping is found at
    # @return [Hash{String => Object}] dotted leaf key to value
    def self.leaves(hash, prefix = nil)
      hash.each_with_object({}) do |(name, value), result|
        dotted = [prefix, name].compact.join(".")
        if value.is_a?(Hash) && !value.empty?
          result.merge!(leaves(value, dotted))
        else
          result[dotted] = value
        end
      end
    end

    # @param config [Workspace::ProjectDefaultsConfig] says where the defaults directory is
    # @param git [#remote_url] reads a checkout's `origin` URL
    # @param repo_remote [Workspace::RepoRemote] reads owner and repo from that URL
    # @param project_settings [Workspace::ProjectSettings] the project files defaults go into
    def initialize(config:, git:, repo_remote:, project_settings:)
      @config = config
      @git = git
      @repo_remote = repo_remote
      @project_settings = project_settings
    end

    # @return [String] the defaults directory
    # @raise [Workspace::Error] `project_defaults_dir_unset` when the key is unset
    def require_dir
      @config.dir || raise(Error.new("project.defaults_dir is not set. Set it with: workspace config set project.defaults_dir DIR", code: "project_defaults_dir_unset"))
    end

    # @param checkout_path [String] a checkout of the repository
    # @return [Hash] `{dir:, owner:, repo:, path:}`; owner and repo are lowercase
    # @raise [Workspace::Error] `project_defaults_dir_unset`, or `repository_unknown` when there is
    #   no `origin` remote or its URL names no `owner/repo`
    def locate(checkout_path)
      dir = require_dir

      remote = @git.remote_url(checkout_path)
      owner, repo = remote && @repo_remote.owner_repo(remote)
      if owner.nil? || [owner, repo].any? { |part| part.match?(/\A\.+\z/) }
        why = remote ? "origin remote #{remote.inspect} does not name an owner and repository" : "it has no origin remote"
        raise Error.new("Cannot tell which repository #{checkout_path} is: #{why}.", code: "repository_unknown", details: {"remote" => remote})
      end
      {dir: dir, owner: owner, repo: repo, path: File.join(dir, owner, repo, "project.yml")}
    end

    # @param path [String] a defaults file
    # @return [Hash] its YAML mapping; empty for an empty file
    # @raise [Workspace::Error] `project_defaults_not_found`, or `project_defaults_invalid` when it is not YAML or not a mapping
    def load(path)
      raise Error.new("No project defaults file at #{path}.", code: "project_defaults_not_found", details: {"path" => path}) unless File.file?(path)

      data = YAML.safe_load_file(path)
      return {} if data.nil?
      raise_invalid(path, [{"key" => nil, "message" => "expected a mapping at the top level, got #{data.class.name.downcase}"}]) unless data.is_a?(Hash)
      data
    rescue Psych::Exception => e
      line = e.respond_to?(:line) ? e.line : nil
      raise_invalid(path, [{"key" => nil, "line" => line, "message" => e.message.sub(/\A\(.*?\): /, "")}.compact])
    rescue SystemCallError => e
      raise_invalid(path, [{"key" => nil, "message" => e.message}])
    end

    # Checks every leaf of the mapping and writes nothing.
    #
    # @param hash [Hash] a defaults mapping
    # @return [Hash] the same mapping
    # @raise [Workspace::Error] one `project_defaults_invalid` whose `details.problems` lists every
    #   problem as `{"key", "message"}`
    def validate(hash)
      problems = []
      hash.each do |top, value|
        if value.is_a?(Hash) && (key = ConfigSchema.key(top.to_s)) && !key.settable?
          problems << {"key" => top.to_s, "message" => "#{top} is not allowed in project defaults"}
          next
        end
        if dotted_name?(top, value)
          problems << {"key" => top.to_s, "message" => "write #{top} as nested YAML, not as a dotted name"}
          next
        end
        self.class.leaves({top.to_s => value}).each do |name, leaf|
          problem = problem_for(name, leaf)
          problems << {"key" => name, "message" => problem} if problem
        end
      end
      raise_invalid(nil, problems) unless problems.empty?
      hash
    end

    # @param name [String] a workspace name; its project's settings are read
    # @param hash [Hash] a valid defaults mapping
    # @return [Symbol] `:absent` when the project has no settings file, `:matches` when its project
    #   keys equal the defaults, else `:differs`
    def compare(name, hash)
      existing = settings_name(WorkspaceName.project_of(name))
      return :absent unless existing
      (project_keys(@project_settings.load(existing)) == hash) ? :matches : :differs
    end

    # @param project [String] a project name
    # @return [String, nil] the name of the project's settings file, nil when there is none or it
    #   holds nothing but the empty `hooks` and `layouts` that `ProjectSettings#ensure_exists` writes
    def settings_name(project)
      existing = @project_settings.existing_name(project)
      return nil unless existing
      content = @project_settings.load(existing)
      stub = content.nil? || content.all? { |key, value| %w[hooks layouts].include?(key) && (value.nil? || value == {}) }
      stub ? nil : existing
    rescue ConfigParseError
      existing
    end

    # Installs the defaults of the checkout's repository as the project's settings, when the
    # project has none (or only the empty stub). Never raises for a missing key, origin or file.
    #
    # @param name [String] a workspace name
    # @param checkout_path [String] its checkout
    # @return [Outcome, nil] a `:note` after an install, a `:warning` when the file is invalid, else nil
    def install_if_absent(name, checkout_path)
      project = WorkspaceName.project_of(name)
      return nil if settings_name(project)

      path = locate(checkout_path)[:path]
      return nil unless File.file?(path)

      hash = validate(load(path))
      return nil if hash.empty?
      @project_settings.save(@project_settings.existing_name(project) || WorkspaceName.normalize(project), hash)
      Outcome.new(:note, "Installed project defaults from #{path}")
    rescue Error => e
      case e.code
      when "project_defaults_invalid" then Outcome.new(:warning, "Skipped project defaults: #{e.message}")
      when "project_defaults_dir_unset", "repository_unknown", "project_defaults_not_found" then nil
      else raise
      end
    rescue SystemCallError, IOError => e
      Outcome.new(:warning, "Skipped project defaults: #{e.message}; run `workspace project defaults install` once it is fixed")
    end

    # @param settings_hash [Hash] a project's settings
    # @return [Hash] the settings narrowed to the keys that may be project defaults, as a nested mapping
    def project_keys(settings_hash)
      self.class.leaves(settings_hash).each_with_object({}) do |(name, value), result|
        next unless default_key?(ConfigSchema.key(name))
        *parents, last = name.split(".")
        parents.inject(result) { |node, part| node[part] ||= {} }[last] = value
      end
    end

    private

    def dotted_name?(name, value)
      name.to_s.include?(".") || (value.is_a?(Hash) && value.any? { |inner, deeper| dotted_name?(inner, deeper) })
    end

    def default_key?(key) = !key.nil? && key.settable? && key.overridable_in?(:project)

    def problem_for(name, value)
      key = ConfigSchema.key(name)
      return "unknown key" unless key
      return "#{name} cannot be set by `config set`, so it is not allowed in project defaults" unless key.settable?
      return "#{name} is a global-only key and is not allowed in project defaults" unless key.overridable_in?(:project)
      key.parse(value)
      nil
    rescue ArgumentError, RegexpError => e
      e.message
    end

    def raise_invalid(path, problems)
      where = path ? "#{path}: " : ""
      summary = problems.map { |p| [p["key"], p["message"]].compact.join(": ") }.join("; ")
      raise Error.new("Invalid project defaults. #{where}#{summary}", code: "project_defaults_invalid",
        details: {"path" => path, "problems" => problems}.compact)
    end
  end
end
