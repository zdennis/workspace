require "fileutils"
require "yaml"

module Workspace
  # Writes or deletes a project's settings file for a bundle's install or remove. Each call holds the
  # `<settings path>.lock` that `config set` and `project defaults install` take, and changes nothing
  # when the file no longer holds what the caller worked its change out from.
  class BundleSettingsFile
    CHANGED_CODE = "bundle_settings_changed".freeze

    # @param error [Workspace::Error]
    # @param backups [Array<String>] the backups the caller made before the error
    # @return [Workspace::Error] a `bundle_settings_changed` with the paths in `details.backups`; any other error as it is
    def self.with_backups(error, backups)
      return error unless error.code == CHANGED_CODE
      Error.new(error.message, code: CHANGED_CODE, details: error.details.merge("backups" => backups))
    end

    # @param project_settings [Workspace::ProjectSettings]
    # @param file_backup [Workspace::FileBackup]
    def initialize(project_settings:, file_backup:)
      @project_settings = project_settings
      @file_backup = file_backup
    end

    # Replaces the project's whole settings, after a backup of the file when there is one. A link is replaced by a
    # real file, as `config set` does, and what it leads to stays.
    #
    # @param name [String] the name {ProjectSettings} loads and saves the settings by
    # @param expected [Hash] the settings the change was worked out from; empty for a file that wasn't there
    # @param settings [Hash] the whole new settings
    # @return [String, nil] the path of the backup, nil when there was no file
    # @raise [Workspace::Error] `bundle_settings_changed` when the file holds something else than +expected+
    # @raise [Workspace::ConfigParseError] when the file can't be read
    # @raise [SystemCallError] when the backup or the file can't be written; the file is as it was,
    #   and no backup stays
    def write(name, expected:, settings:)
      locked(name, expected) do |path|
        backing_up(path) { @project_settings.save(name, settings) }
      end
    end

    # Deletes the project's settings file. It is backed up first unless it is, to the byte, what {ProjectSettings}
    # writes for +expected+: a comment or a second YAML document isn't in the settings that are compared.
    #
    # @param name [String] as {#write} takes it
    # @param expected [Hash] as {#write} takes it
    # @return [String, nil] the path of the backup, nil when none was needed
    # @raise as {#write} does; `bundle_settings_changed` also for a link, which is never deleted
    def delete(name, expected:)
      locked(name, expected) do |path|
        raise changed(name, path) if File.symlink?(path)
        next backing_up(path) { @project_settings.remove(name) } if File.exist?(path) && File.binread(path) != YAML.dump(expected).b
        @project_settings.remove(name)
        nil
      end
    end

    private

    def locked(name, expected)
      path = @project_settings.project_config_path(name)
      FileLock.new("#{path}.lock", dir_mode: nil).hold do
        raise changed(name, path) unless @project_settings.load(name) == expected
        yield path
      end
    end

    def changed(name, path)
      Error.new("The settings of #{name} in #{path} were changed meanwhile, so they were left alone. Run the command again.",
        code: CHANGED_CODE, details: {"project" => name, "path" => path})
    end

    # @return [String, nil] the backup; it goes again when the block fails, since the file is as it was then
    def backing_up(path)
      backup = @file_backup.backup(path, quiet: true)
      yield
      backup
    rescue SystemCallError
      FileUtils.rm_f(backup) if backup
      raise
    end
  end
end
