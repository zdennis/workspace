require "digest"

module Workspace
  # Answers the directories library entries are read from: one slot per entry of the
  # global `library.sources`, in list order. A local entry is its own directory; a
  # remote one is its cache directory (`<state_dir>/.library-sources/<sha256-of-entry>/`,
  # a cache root apart from the workflows one). A slot is nil when its directory is not
  # there, so the `--source N` numbers stay the 1-based positions in the list. Reads
  # only; it never fetches.
  class LibrarySourceDirs
    CACHE_DIR = ".library-sources".freeze

    # @param config_resolver [Workspace::ConfigResolver]
    # @param state_dir [String] the state root the cache lives under
    # @param home [String, nil] what a leading `~` stands for
    def initialize(config_resolver:, state_dir:, home: ENV["HOME"])
      @config_resolver = config_resolver
      @state_dir = state_dir
      @home = home
    end

    # The cache directory of one source entry, existing or not.
    #
    # @param state_dir [String] the state root the cache lives under
    # @param entry [String] the entry as listed in `library.sources`
    # @return [String]
    def self.cache_dir(state_dir, entry)
      File.join(state_dir, CACHE_DIR, Digest::SHA256.hexdigest(entry))
    end

    # @return [Array<String, nil>] a directory per listed source, nil where it does not exist or the entry can't be read
    def call
      entries.map { |entry| existing(entry) }
    rescue Workspace::ConfigParseError, ArgumentError
      []
    end

    # The listed `library.sources` entries, in list order. Unlike {#call}, a config that can't be read raises.
    #
    # @return [Array<String>]
    # @raise [Workspace::ConfigParseError, ArgumentError]
    def entries
      value = @config_resolver.view(workspace: "", upto: "global").raw("library.sources")
      value.nil? ? [] : ConfigSchema.parse("library.sources", value)
    end

    private

    def existing(entry)
      parsed = WorkflowSource.parse(entry, home: @home)
      dir = (parsed.kind == :local) ? parsed.path : self.class.cache_dir(@state_dir, entry)
      File.directory?(dir) ? dir : nil
    rescue Workspace::UsageError
      nil
    end
  end
end
