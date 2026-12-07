require "fileutils"
require "yaml"

module Workspace
  module Commands
    # `project defaults show|install|export`: a repository's project defaults file
    # ({Workspace::ProjectDefaults}) against the settings of the project a workspace belongs to.
    # `install` copies the file into the project's settings; `export` writes the project's settings
    # out as the file. It takes parsed values only; the rules for the file live in ProjectDefaults.
    class ProjectDefaults
      # Top-level keys `install --force` keeps from the settings it replaces.
      KEPT_KEYS = %w[hooks layouts worktree_hooks].freeze

      # @param project_defaults [Workspace::ProjectDefaults] finds, checks and compares the file
      # @param project_settings [Workspace::ProjectSettings] the project files
      # @param workspace_checkout [Workspace::WorkspaceCheckout] resolves the workspace to a checkout
      # @param file_backup [Workspace::FileBackup] copies settings aside before `install --force`
      # @param output [IO] receives the YAML of `export --stdout`
      # @param error_output [IO] receives warnings
      def initialize(project_defaults:, project_settings:, workspace_checkout:, file_backup:, output: $stdout, error_output: $stderr)
        @project_defaults = project_defaults
        @project_settings = project_settings
        @workspace_checkout = workspace_checkout
        @file_backup = file_backup
        @output = output
        @error_output = error_output
      end

      # @param name [String, nil] the workspace; nil means the one +working_dir+ is in
      # @param working_dir [String]
      # @return [Hash] `{"path", "key", "values", "settings"}`; settings is `absent`, `matches` or `differs`
      # @raise [Workspace::Error] when the key is unset, the remote is unknown, or the file is missing or invalid
      def show(name, working_dir:)
        workspace, found = locate(name, working_dir)
        values = @project_defaults.validate(@project_defaults.load(found[:path]))
        {"path" => found[:path], "key" => "#{found[:owner]}/#{found[:repo]}", "values" => values,
         "settings" => @project_defaults.compare(workspace, values).to_s}
      end

      # Replaces the settable keys of the project's settings with the defaults file's, after a backup;
      # `hooks`, `layouts` and `worktree_hooks` stay.
      #
      # @param name [String, nil]
      # @param working_dir [String]
      # @param force [Boolean] replace settings that already exist
      # @param dry_run [Boolean] write and back up nothing
      # @return [Hash] `{"path", "settings_path", "values", "replaced", "backup", "dry_run"}`
      # @raise [Workspace::Error] `project_settings_exist` unless +force+, or any error {#show} raises
      def install(name, working_dir:, force: false, dry_run: false)
        workspace, found = locate(name, working_dir)
        values = @project_defaults.validate(@project_defaults.load(found[:path]))
        project = WorkspaceName.project_of(workspace)
        existing = @project_settings.existing_name(project)
        settings_path = @project_settings.project_config_path(existing || WorkspaceName.normalize(project))
        if @project_defaults.settings_name(project) && !force
          raise Error.new("#{project} already has settings at #{settings_path}. Pass --force to replace its settable keys.",
            code: "project_settings_exist", details: {"path" => settings_path})
        end

        backup = nil
        unless dry_run
          FileUtils.mkdir_p(File.dirname(settings_path))
          FileLock.new("#{settings_path}.lock", dir_mode: nil).hold do
            kept = existing ? @project_settings.load(existing).slice(*KEPT_KEYS) : {}
            backup = @file_backup.backup(settings_path, quiet: true)
            @project_settings.save(existing || WorkspaceName.normalize(project), kept.merge(values))
          end
        end
        {"path" => found[:path], "settings_path" => settings_path, "values" => values,
         "replaced" => !existing.nil?, "backup" => backup, "dry_run" => dry_run}
      end

      # Writes the project's default-able settings to the repository's defaults file.
      #
      # @param name [String, nil]
      # @param working_dir [String]
      # @param force [Boolean] replace a defaults file that exists
      # @param stdout [Boolean] print the YAML and write nothing
      # @return [Hash] `{"path", "values", "written", "warning_entries"}`, where `warning_entries` are
      #   `{"code", "message"}` hashes the CLI moves into the action's `warnings`
      # @raise [Workspace::Error] `project_defaults_exist` unless +force+ or +stdout+; `project_settings_not_found` when the project has no settings
      def export(name, working_dir:, force: false, stdout: false)
        workspace, found = locate(name, working_dir)
        project = WorkspaceName.project_of(workspace)
        existing = @project_settings.existing_name(project)
        raise Error.new("#{project} has no settings file to export.", code: "project_settings_not_found", details: {"project" => project}) unless existing

        values = @project_defaults.project_keys(@project_settings.load(existing))
        warnings = values.dig("notes", "dir") ? [{"code" => "notes_dir_checkout_path", "message" => "notes.dir is one checkout's own path; review it before sharing the file."}] : []
        yaml = YAML.dump(values)
        if stdout
          warnings.each { |warning| @error_output.puts "Warning: #{warning["message"]}" }
          @output.print yaml
          return {"path" => found[:path], "values" => values, "written" => false, "warning_entries" => warnings}
        end

        path = found[:path]
        raise Error.new("#{path} already exists. Pass --force to replace it.", code: "project_defaults_exist", details: {"path" => path}) if File.exist?(path) && !force
        warnings.each { |warning| @error_output.puts "Warning: #{warning["message"]}" }
        FileUtils.mkdir_p(File.dirname(path))
        AtomicFile.write(path, yaml, perm: nil, fsync: false, temp_name: ->(target) { "#{target}.tmp#{Process.pid}" })
        {"path" => path, "values" => values, "written" => true, "warning_entries" => warnings}
      end

      private

      def locate(name, working_dir)
        @project_defaults.require_dir
        checkout = @workspace_checkout.resolve(name, working_dir: working_dir, allow_detached: true)
        [checkout["workspace"], @project_defaults.locate(checkout["path"])]
      end
    end
  end
end
