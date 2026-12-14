module Workspace
  module Commands
    # The `bundle` verbs. It takes parsed values, hands them to the class that does the work and prints
    # what came of it. Everything from a bundle is escaped before it is printed.
    class Bundle
      DONE = {"installed" => "Installed bundle %s", "updated" => "Updated bundle %s"}.freeze
      PLANNED = {"installed" => "Would install bundle %s", "updated" => "Would update bundle %s"}.freeze
      STAYS = {"kept" => "since you changed it", "shared" => "since it was there before the bundle"}.freeze
      private_constant :DONE, :PLANNED, :STAYS

      # @param installer [Workspace::BundleInstaller]
      # @param status [Workspace::BundleStatus]
      # @param remover [Workspace::BundleRemover]
      # @param output [IO] receives what was installed, listed or removed
      # @param error_output [IO] receives warnings, and the commands of a refused install beside its error
      def initialize(installer:, status:, remover:, output: $stdout, error_output: $stderr)
        @installer = installer
        @status = status
        @remover = remover
        @output = output
        @error_output = error_output
      end

      # Installs a bundle, or brings an installed one up to date. It never asks: new or changed commands without
      # +yes+ are printed and refused.
      #
      # @param source [String] as {BundleFetcher#fetch} takes it
      # @param working_dir [String] the directory whose project gets the bundle's settings
      # @param yes [Boolean] accept the new and changed commands
      # @param dry_run [Boolean] say what would happen and install nothing
      # @param json [Boolean] print nothing; the caller prints the row or the error, which have it all
      # @return [Hash{String=>Object}] as {BundleInstaller#install} answers it
      # @raise [Workspace::Error] what {BundleInstaller#install} raises
      def install(source, working_dir:, yes: false, dry_run: false, json: false)
        row = @installer.install(source, working_dir: working_dir, yes: yes, dry_run: dry_run)
        print_install(row) unless json
        row
      rescue Error => e
        print_refusal(e.details || {}) unless json
        raise
      end

      # Lists the installed bundles, each with what is missing, changed or can't be read. It needs no network.
      #
      # @param json [Boolean] print nothing; the caller prints the rows
      # @return [Array<Hash{String=>Object}>] every field of each {BundleStatus::Row}
      # @raise [Workspace::Error] `bundle_record_unreadable`
      def list(json: false)
        rows = @status.call.map { |row| row.to_h.transform_keys(&:to_s) }
        return rows if json
        @output.puts "No bundles are installed. Install one with: workspace bundle install SOURCE" if rows.empty?
        rows.each { |row| print_listed(row) }
        rows
      end

      # Takes an installed bundle back out. It never asks.
      #
      # @param id [String]
      # @param dry_run [Boolean] say what would happen and remove nothing
      # @param json [Boolean] print nothing; the caller prints the row or the error, which have it all
      # @return [Hash{String=>Object}] as {BundleRemover#remove} answers it
      # @raise [Workspace::Error] what {BundleRemover#remove} raises
      def remove(id, dry_run: false, json: false)
        row = @remover.remove(id, dry_run: dry_run)
        print_removal(row) unless json
        row
      rescue Error => e
        print_backups(@error_output, (e.details || {})["backups"] || []) unless json
        raise
      end

      private

      def print_listed(row)
        @output.puts "#{row["id"]} #{safe(row["version"])} from #{origin(row.merge("commit" => row["commit"]&.slice(0, 12)))}: #{row["state"]}"
        {"missing" => "missing", "changed" => "changed", "unreadable" => "can't be read"}.each do |key, text|
          row[key].each { |item| @output.puts "  #{text}: #{safe(item)}" }
        end
      end

      def print_removal(row)
        @output.puts "#{row["dry_run"] ? "Would remove" : "Removed"} bundle #{safe(row["id"])} #{safe(row["version"])}."
        part_rows(row).each { |name, outcome| @output.puts "  #{safe(name)}: #{removal_text(outcome, row["dry_run"])}" }
        row["projects"].each { |project| print_project_removal(project, row["dry_run"]) }
        print_backups(@output, row["backups"])
        @output.puts "This was a dry run. Nothing was removed." if row["dry_run"]
      end

      def removal_text(outcome, dry_run)
        case outcome
        when "removed" then dry_run ? "would be removed" : "removed"
        when "absent" then "gone already"
        else "stays, #{STAYS.fetch(outcome)}"
        end
      end

      def print_project_removal(project, dry_run)
        return @output.puts("  project #{safe(project["project"])}: its settings file is gone already") if project["file"] == "absent"
        return if project["settings"].empty? && project["file"] != "deleted"
        @output.puts "  settings of the project #{safe(project["project"])} (#{safe(project["path"])}):"
        project["settings"].each { |row| @output.puts "    #{safe(setting_removal_text(row, dry_run))}" }
        @output.puts "    #{dry_run ? "the file would be" : "the file was"} deleted, since the bundle made it and nothing else is in it" if project["file"] == "deleted"
      end

      def setting_removal_text(row, dry_run)
        case row["outcome"]
        when "removed" then "#{row["key"]}: #{"would be " if dry_run}taken out (was #{row["old"].inspect})"
        when "absent" then "#{row["key"]}: gone already"
        else "#{row["key"]}: stays #{row["old"].inspect}, #{STAYS.fetch(row["outcome"])}"
        end
      end

      def print_install(row)
        @output.puts "#{headline(row)}."
        print_parts(row)
        row["projects"].each { |project| print_project(project, row["dry_run"]) }
        row["skipped_projects"].each { |name| @output.puts "  project #{safe(name)}: left alone, since its settings file is gone" }
        if row["commands"].any?
          @output.puts "Commands:"
          print_commands(@output, row["commands"])
        end
        print_backups(@output, row["backups"])
        row["warnings"].each { |warning| Warn.puts(@error_output, "Warning: #{safe(warning["message"])}") }
        @output.puts dry_run_note(row["commands"]) if row["dry_run"]
      end

      def headline(row)
        bundle = "#{row["id"]} #{safe(row["version"])} from #{origin(row)}"
        return "Bundle #{bundle} is installed already. Nothing #{row["dry_run"] ? "would change" : "changed"}" if row["outcome"] == "unchanged"
        format((row["dry_run"] ? PLANNED : DONE).fetch(row["outcome"]), bundle)
      end

      def origin(row)
        [safe(row["source"]), ("at #{safe(row["ref"])}" if row["ref"]), ("(commit #{safe(row["commit"])})" if row["commit"])].compact.join(" ")
      end

      def print_parts(row)
        part_rows(row).each do |name, outcome|
          text = part_text(outcome, row["dry_run"])
          @output.puts "  #{safe(name)}: #{text}" if text
        end
      end

      # @return [Array<Array(String, String)>] name and outcome of each workflow, step library and library entry
      def part_rows(row)
        row["workflows"].map { |each| ["workflow #{each["name"]}", each["outcome"]] } +
          row["steps"].map { |each| ["step library #{each["name"]}", each["outcome"]] } +
          row["library"].map { |each| [each["ref"], each["outcome"]] }
      end

      def part_text(outcome, dry_run)
        case outcome
        when "installed", "updated", "removed" then dry_run ? "would be #{outcome}" : outcome
        when "kept" then "stays, though the bundle no longer has it"
        end
      end

      def print_project(project, dry_run)
        lines = project["settings"].filter_map { |row| setting_text(row, dry_run) }
        return if lines.empty?
        @output.puts "  settings of the project #{safe(project["project"])} (#{safe(project["path"])}):"
        lines.each { |line| @output.puts "    #{safe(line)}" }
      end

      # A value kept in place of the bundle's is a warning, so it has no line here.
      def setting_text(row, dry_run)
        was = row["old"].nil? ? "not set before" : "was #{row["old"].inspect}"
        case row["outcome"]
        when "set" then "#{row["key"]}: #{"would be " if dry_run}set to #{row["new"].inspect} (#{was})"
        when "unset" then "#{row["key"]}: #{"would be " if dry_run}taken out (#{was})"
        when "shared" then "#{row["key"]}: had the same value already"
        when "kept" then "#{row["key"]}: stays #{row["old"].inspect}, though the bundle no longer has it" if row["wanted"].nil?
        end
      end

      def print_refusal(details)
        if details["commands"]
          @error_output.puts "Bundle #{safe(details["bundle"])} from #{origin(details)} has these new or changed commands:"
          print_commands(@error_output, details["commands"])
        end
        print_backups(@error_output, details["backups"] || [])
      end

      # Each line of a command gets a bar in front, so none can pass for the place of another command.
      def print_commands(io, rows)
        rows.each do |row|
          io.puts "  #{row["change"]}: #{safe(row["place"])}#{" (a template, shown as the digest of its files)" if row["place"].match?(%r{\A"?library/template/})}"
          texts = row.slice("old", "new").compact
          texts.each do |age, text|
            io.puts "    #{(age == "old") ? "before:" : "now:"}" if texts.size > 1
            lines = text.empty? ? [""] : text.split("\n", -1)
            lines.each { |line| io.puts "    | #{TerminalText.escape(line, keep_tabs: true)}" }
          end
        end
      end

      def print_backups(io, paths)
        paths.each { |path| io.puts "Backed up the old settings to #{safe(path)}" }
      end

      def dry_run_note(commands)
        count = commands.count { |row| row["change"] != BundleCommands::REMOVED }
        needs = " An install needs --yes to accept the #{count} new or changed #{(count == 1) ? "command" : "commands"}." if count.positive?
        "This was a dry run. Nothing was installed.#{needs}"
      end

      def safe(text) = TerminalText.escape(text)
    end
  end
end
