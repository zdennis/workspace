module Workspace
  # Reads the global `project.defaults_dir` key, as written by `workspace config set`:
  # the directory that holds one project-defaults file per repository.
  #
  # A bad stored value never stops a command: it reads as unset with a warning,
  # since `config set` already rejects bad input.
  class ProjectDefaultsConfig
    KEY = "project.defaults_dir".freeze

    # @param config_resolver [Workspace::ConfigResolver]
    # @param home [String] what `~/` expands to
    # @param error_output [IO] where a warning about an unusable value goes
    def initialize(config_resolver:, home: Dir.home, error_output: $stderr)
      @config_resolver = config_resolver
      @home = home
      @error_output = error_output
    end

    # @return [String, nil] the absolute defaults directory, or nil when the key is unset, invalid or unreadable
    def dir
      value = @config_resolver.view(workspace: "", upto: "global").raw(KEY)
      return nil if value.nil?
      path = ConfigSchema.parse(KEY, value)
      path.start_with?("~/") ? File.expand_path(path.delete_prefix("~/"), @home) : path
    rescue Workspace::ConfigParseError, ArgumentError => e
      @error_output.puts "Warning: #{KEY}: #{e.message} Ignoring it."
      nil
    end
  end
end
