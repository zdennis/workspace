module Workspace
  # Reads the version of the stable install straight from its `version.rb`
  # text, so a running daemon can tell it was started from older code.
  class InstalledVersion
    # Matches the `VERSION = "x.y.z"` line of `version.rb`; the text is read, not loaded, so the install's code never runs here.
    PATTERN = /^\s*VERSION\s*=\s*["']([^"']+)["']/

    # @param root [String] the stable install directory (`SkillSource.stable_dir`)
    def initialize(root:)
      @root = root
    end

    # Reads the file on every call; never loads it.
    # @return [String, nil] the installed version, or nil when unreadable
    def call
      File.read(File.join(@root, "lib", "workspace", "version.rb"))[PATTERN, 1]
    rescue SystemCallError, IOError, ArgumentError
      nil
    end

    # @param version [String, nil] the version a process runs
    # @return [Boolean] true when the install is known and differs; false when it is unknown
    def stale?(version)
      installed = call
      return false if installed.nil?

      version.nil? || installed != version
    end
  end
end
