require "fileutils"
require "time"

module Workspace
  # Installs a bundle, or brings an installed one up to date, as {BundlePlanner} plans it. The install
  # lock is held from the first read to the last write, and the staging directory never outlives the call.
  #
  # The record is saved as `installing` before the first write outside it, naming what is about to be
  # written and the commands the person accepted. So the same install, run again, finishes one that was
  # interrupted without asking for those commands again.
  class BundleInstaller
    KEPT_CODE = "bundle_setting_kept".freeze

    # @param store [Workspace::BundleStore]
    # @param planner [Workspace::BundlePlanner]
    # @param library_installer [Workspace::LibrarySourceInstaller] writes the bundle's library entries
    # @param settings_file [Workspace::BundleSettingsFile] writes the projects' settings
    # @param clock [#call] answers the current Time, for the record's `installed_at`
    def initialize(store:, planner:, library_installer:, settings_file:, clock: -> { Time.now })
      @store = store
      @planner = planner
      @library_installer = library_installer
      @settings_file = settings_file
      @clock = clock
    end

    # @param source [String] as {BundleFetcher#fetch} takes it
    # @param working_dir [String, nil] as {BundlePlanner#call} takes it
    # @param yes [Boolean] accept the new and changed commands
    # @param dry_run [Boolean] answer what an install would do and install nothing; never refuses for commands
    # @param expected_id [String, nil] as {BundlePlanner#call} takes it
    # @param refresh [Boolean] as {BundlePlanner#call} takes it
    # @return [Hash{String=>Object}] "id", "version", "source", "ref", "commit", "outcome" (`installed`, `updated` or
    #   `unchanged`), "dry_run", "workflows" and "steps" (rows of "name" and "outcome"), "library" (rows of "ref" and
    #   "outcome"), "projects" (rows of "project", "path" and "settings", itself rows of "key", "outcome", "old", "new"
    #   and "wanted"), "skipped_projects" (names), "commands" ({BundleCommands.changes}), "warnings" ("code" and
    #   "message") and "backups" (paths)
    # @raise [Workspace::Error] what {BundlePlanner#call} raises; `confirmation_required` for new or changed commands
    #   without +yes+, with each one in `details.commands`. Nothing is installed after any of these.
    # @raise [Workspace::Error] `library_entry_exists` or `bundle_settings_changed` when an entry or a settings file
    #   changed after the plan was made, `bundle_install_failed` when a file can't be written. Some parts may be
    #   installed then; the same install, run again, finishes it. The last two have the backups made until then in `details.backups`.
    #   All three have the new and changed commands that count as accepted from then on in `details.accepted_commands`, when there are any.
    def install(source, working_dir:, yes: false, dry_run: false, expected_id: nil, refresh: false)
      backups = []
      accepted = []
      @store.with_lock do
        plan = @planner.call(source, working_dir: working_dir, expected_id: expected_id, refresh: refresh)
        check_accepted(plan) unless yes || dry_run
        apply(plan, backups, accepted) unless dry_run
        report(plan, dry_run, backups)
      ensure
        FileUtils.rm_rf(@store.staging_dir)
      end
    rescue Error => e
      raise with_accepted(BundleSettingsFile.with_backups(e, backups), accepted)
    rescue SystemCallError => e
      error = Error.new("The install of the bundle from #{source} stopped: #{e.message}. Parts of it may be installed. Run the same install again to finish it.",
        code: "bundle_install_failed", details: {"source" => source, "reason" => e.message, "backups" => backups})
      raise with_accepted(error, accepted)
    end

    private

    def check_accepted(plan)
      commands = plan.commands_to_accept
      return if commands.empty?
      count = "#{commands.size} new or changed #{(commands.size == 1) ? "command" : "commands"}"
      raise Error.new("Bundle #{plan.id} has #{count} that workspace would run. Nothing was installed. Read them, then pass --yes to accept them.",
        code: "confirmation_required",
        details: {"prompt" => "Accept #{count} of the bundle #{plan.id}?", "bundle" => plan.id, "source" => plan.source, "ref" => plan.ref,
                  "commit" => plan.commit, "commands" => commands},
        retry_with: {"flags" => ["--yes"], "destructive" => false})
    end

    # The next run doesn't ask for these again, so this is the last time they can be named.
    def with_accepted(error, commands)
      return error if commands.empty?
      Error.new(error.message, code: error.code, details: error.details.merge("accepted_commands" => commands), retry_with: error.retry)
    end

    # The library comes before the swap: its rows read the staged files.
    #
    # @param backups [Array<String>] gets the path of each backup as it is made
    # @param accepted [Array<Hash>] gets the new and changed commands once the record has them
    def apply(plan, backups, accepted)
      unless plan.change?
        @store.save(plan.installed_record(at: nil)) if plan.record_change?
        return
      end
      @store.save(plan.installing_record)
      accepted.concat(plan.commands_to_accept)
      @library_installer.apply_directory(plan.library)
      @store.swap_snapshot(plan.id, plan.staged) if plan.snapshot_change
      plan.projects.select(&:change?).each do |project|
        backup = @settings_file.write(project.settings_name, expected: project.current, settings: project.result.settings)
        backups << backup if backup
      end
      @store.save(plan.installed_record(at: @clock.call.utc.iso8601))
    end

    def report(plan, dry_run, backups)
      {"id" => plan.id, "version" => plan.manifest.version, "source" => plan.source, "ref" => plan.ref, "commit" => plan.commit,
       "outcome" => outcome(plan), "dry_run" => dry_run,
       "workflows" => definition_rows(plan.workflows), "steps" => definition_rows(plan.steps),
       "library" => plan.library.rows.map { |row| {"ref" => row.ref, "outcome" => row.outcome.to_s} },
       "projects" => plan.projects.map { |project| project_row(project) }, "skipped_projects" => plan.skipped_projects.keys,
       "commands" => plan.command_changes, "warnings" => plan.warnings + kept_warnings(plan), "backups" => backups}
    end

    def outcome(plan)
      return "unchanged" unless plan.change?
      plan.first? ? "installed" : "updated"
    end

    def definition_rows(rows)
      rows.map { |row| {"name" => row.name, "outcome" => row.outcome.to_s} }
    end

    def project_row(project)
      settings = project.result.rows.map do |row|
        {"key" => row.key, "outcome" => row.outcome.to_s, "old" => row.old, "new" => row.new, "wanted" => row.wanted}
      end
      {"project" => project.name, "path" => project.settings_path, "settings" => settings}
    end

    def kept_warnings(plan)
      plan.projects.flat_map do |project|
        project.result.rows.select { |row| row.outcome == :kept && !row.wanted.nil? }.map do |row|
          {"code" => KEPT_CODE, "message" => "#{row.key} in the project #{project.name} stays #{row.old.inspect}; the bundle has #{row.wanted.inspect}."}
        end
      end
    end
  end
end
