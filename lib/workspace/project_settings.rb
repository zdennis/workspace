require "pathname"
require "yaml"
require "fileutils"

module Workspace
  # Reads and writes per-project YAML configuration from ~/.config/workspace/projects/.
  # Also reads global config from ~/.config/workspace/config.yml.
  class ProjectSettings
    # @param config [Workspace::Config] configuration for path lookups
    def initialize(config:)
      @config = config
    end

    # @param project_name [String] project name
    # @return [Hash] parsed project config, or empty hash if none exists
    # @raise [Workspace::ConfigParseError] if the file exists but isn't a valid YAML mapping
    def load(project_name)
      read_strict(project_config_path(project_name))
    end

    # @param project_name [String] project name
    # @param data [Hash] config data to write
    # @return [void]
    def save(project_name, data)
      path = project_config_path(project_name)
      FileUtils.mkdir_p(File.dirname(path))
      AtomicFile.write(path, YAML.dump(data), perm: nil, fsync: false,
        temp_name: ->(target) { "#{target}.tmp#{Process.pid}" })
    end

    # @return [Hash] parsed global config, or empty hash if none exists
    def load_global
      path = global_config_path
      return {} unless File.exist?(path)
      YAML.safe_load_file(path) || {}
    rescue Psych::Exception
      {}
    end

    # Like {#load_global}, but a file that can't be read as a YAML mapping raises instead of
    # reading as empty, for a reader that must not act on a config it could not read. So does one that is out of
    # reach (a link to a file that isn't there, or a directory that can't be searched), which is not the same as unset.
    #
    # @return [Hash] parsed global config, or empty hash if none exists
    # @raise [Workspace::ConfigParseError] if the file exists but isn't a valid YAML mapping, or can't be reached
    def load_global_strict
      path = global_config_path
      Pathname.new(path).ascend { |entry| check_reachable(entry.to_s, path) }
      read_strict(path)
    end

    # Written to a temp file and renamed into place, so readers that don't
    # take the lock (every `statusline` render) never see a truncated file.
    #
    # @param data [Hash] config data to write
    # @return [void]
    def save_global(data)
      path = global_config_path
      FileUtils.mkdir_p(File.dirname(path))
      AtomicFile.write(path, YAML.dump(data), perm: nil, fsync: false,
        temp_name: ->(target) { "#{target}.tmp#{Process.pid}" })
    end

    # Guards a load -> mutate -> write cycle on the global config with an
    # exclusive flock on a sibling lock file, matching {#project_config_path}
    # writers ({Workspace::Commands::Config}) so concurrent `config set`
    # calls serialize instead of clobbering each other.
    #
    # @yield the current global config Hash; the block's return value is saved
    # @raise [Workspace::ConfigParseError] if the existing file can't be parsed,
    #   so a rewrite never discards what the user wrote
    # @return [void]
    def with_global_lock
      path = global_config_path
      FileUtils.mkdir_p(File.dirname(path))
      FileLock.new("#{path}.lock", dir_mode: nil).hold do
        data = yield(read_strict(path))
        save_global(data)
      end
    end

    # Creates a default project config if one does not already exist.
    #
    # @param project_name [String] project name
    # @return [void]
    def ensure_exists(project_name)
      return if existing_name(project_name)
      save(WorkspaceName.normalize(project_name), {"hooks" => {}, "layouts" => {}})
    end

    # @param project_name [String] project name
    # @return [String, nil] the name of the existing settings file that +project_name+ matches
    #   (the exact spelling first, else ignoring case), nil when none does
    def existing_name(project_name)
      return project_name if File.exist?(project_config_path(project_name))
      existing_names.find { |other| WorkspaceName.same?(other, project_name) }
    end

    # @param project_name [String] project name
    # @return [void]
    def remove(project_name)
      path = project_config_path(project_name)
      File.delete(path) if File.exist?(path)
    end

    # @param project_name [String] project name
    # @param event [String] hook event name (e.g. "post_launch")
    # @return [String, nil] hook script or nil
    def hook_for(project_name, event)
      data = load(project_name)
      data.dig("hooks", event)
    end

    # @param project_name [String] project name
    # @return [Hash] merged layouts (project overrides global)
    def layouts_for(project_name)
      global_layouts = load_global.dig("layouts") || {}
      project_layouts = load(project_name).dig("layouts") || {}
      global_layouts.merge(project_layouts)
    end

    # @param project_name [String] project name
    # @return [String] path to the project config file
    def project_config_path(project_name)
      File.join(@config.workspace_config_dir, "projects", "#{project_name}.yml")
    end

    # @return [String] path to the global config file
    def global_config_path
      File.join(@config.workspace_config_dir, "config.yml")
    end

    private

    def existing_names
      Dir.glob(File.join(File.dirname(project_config_path("x")), "*.yml")).map { |f| File.basename(f, ".yml") }
    end

    def check_reachable(entry, path)
      raise ConfigParseError.new(path, "#{entry} is a link to something that isn't there") if File.lstat(entry).symlink? && !File.exist?(entry)
    rescue Errno::ENOENT
      nil
    rescue SystemCallError => e
      raise ConfigParseError.new(path, "it can't be reached (#{e.message})")
    end

    def read_strict(path)
      return {} unless File.exist?(path)
      data = YAML.safe_load_file(path)
      return {} if data.nil?
      raise ConfigParseError.new(path, "expected a mapping at the top level, got #{data.class.name.downcase}") unless data.is_a?(Hash)
      data
    rescue Psych::Exception => e
      raise ConfigParseError.new(path, e.message.delete_prefix("(<unknown>): ").delete_prefix("(#{path}): "))
    end
  end
end
