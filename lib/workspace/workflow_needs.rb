require "shellwords"

module Workspace
  # Checks what a workflow's `needs:` asks of the project and this machine, and lists every need that is
  # not met: files, programs, remotes, library packs and workspace features. It never stops at the first.
  class WorkflowNeeds
    # The order the kinds are checked and listed in.
    KINDS = %w[file program remote pack workspace].freeze

    # Where files are judged: a directory, or a commit of a repository (with a label for messages such as
    # `origin/main`), plus the paths `start` will copy in from the main checkout (matched by exact path),
    # or the reason the place can't be read.
    Place = Data.define(:directory, :repo, :commit, :label, :copied, :unreadable) do
      # @param directory [String] a checkout that exists
      # @param copied [Array<String>] checkout-relative paths `start` copies in
      def self.in_directory(directory, copied: [])
        new(directory: directory, repo: nil, commit: nil, label: nil, copied: copied, unreadable: nil)
      end

      # @param repo [String] any checkout of the repository
      # @param commit [String] a resolved commit id
      # @param label [String] how messages name the commit, such as `origin/main`
      def self.in_commit(repo:, commit:, label:, copied: [])
        new(directory: nil, repo: repo, commit: commit, label: label, copied: copied, unreadable: nil)
      end

      # @param reason [String] why the place can't be read
      def self.unreadable(reason, label: nil, copied: [])
        new(directory: nil, repo: nil, commit: nil, label: label, copied: copied, unreadable: reason)
      end

      def initialize(directory: nil, repo: nil, commit: nil, label: nil, copied: [], unreadable: nil)
        super(directory: directory, repo: repo, commit: commit, label: label, copied: copied.dup.freeze, unreadable: unreadable)
      end
    end

    # @!attribute unmet
    #   @return [Array<Hash>] items with `kind`, `name`, `problem`, `fix`; a file adds `where` (left out when the place has no name), a feature `wanted` and `found`
    # @!attribute not_checked
    #   @return [Array<String>] the kinds that could not be judged because `cwd` or `place` was nil
    Result = Data.define(:unmet, :not_checked)

    # @param git [Git]
    # @param library [Library]
    # @param features [Hash{String=>Integer}] feature name to the revision this workspace has
    # @param exec_program [#problem] judges a program name
    def initialize(git:, library:, features:, exec_program: WorkflowExecProgram)
      @git = git
      @library = library
      @features = features
      @exec_program = exec_program
    end

    # @param needs [Hash] a definition's `needs` ({WorkflowDefinition.needs})
    # @param cwd [String, nil] where remotes and project packs are read; nil leaves remotes unjudged
    # @param place [Place, nil] where files are judged; nil leaves files unjudged
    # @param leaving [Array<String>] refs (`play/NAME`) of global library entries about to be deleted; a pack only one of them supplies is not met
    # @return [Result]
    def call(needs, cwd:, place:, leaving: [])
      unmet = []
      not_checked = []
      files(needs["files"], place, unmet, not_checked)
      programs(needs["programs"], cwd, unmet)
      remotes(needs["remotes"], cwd, unmet, not_checked)
      packs(needs["packs"], cwd, leaving, unmet, not_checked)
      features(needs["workspace"], unmet)
      Result.new(unmet: unmet, not_checked: not_checked)
    end

    # @param unmet [Array<Hash>] items from {#call}
    # @return [Array<String>] one line for each item and one for its fix, safe to print
    def self.lines(unmet)
      unmet.flat_map do |item|
        ["#{item["kind"]} #{item["name"]}: #{item["problem"]}", "  #{item["fix"]}"].map { |line| TerminalText.escape(line) }
      end
    end

    private

    def files(list, place, unmet, not_checked)
      return if list.to_a.empty?
      return not_checked << "file" if place.nil?
      list.each do |file|
        next if place.copied.include?(file)
        item = file_item(file, place)
        unmet << item if item
      end
    end

    def file_item(file, place)
      where = place.directory || place.label
      if place.unreadable
        return {"kind" => "file", "name" => file, "where" => where, "problem" => "could not be checked: #{place.unreadable}",
                "fix" => "Fix that, then start again."}.compact
      end
      if place.directory
        return nil if File.exist?(File.join(place.directory, file))
        return {"kind" => "file", "name" => file, "where" => where, "problem" => "is not in #{where}",
                "fix" => "Create it in #{where}, or commit it there."}
      end
      case @git.path_in_commit?(place.repo, place.commit, file)
      when true then nil
      when false
        {"kind" => "file", "name" => file, "where" => where, "problem" => "is not in #{where}",
         "fix" => "Commit it to #{where}, or start from another --base. If it was pushed lately, run `git fetch` first."}
      else
        {"kind" => "file", "name" => file, "where" => where, "problem" => "could not be read from #{where}: git gave no answer",
         "fix" => "Check that the repository is readable, then start again."}
      end
    end

    def programs(list, cwd, unmet)
      list.to_a.each do |name|
        problem = @exec_program.problem(name, checkout: cwd)
        next unless problem
        unmet << {"kind" => "program", "name" => name, "problem" => problem,
                  "fix" => "Install #{name} and put it on PATH."}
      end
    end

    def remotes(list, cwd, unmet, not_checked)
      return if list.to_a.empty?
      return not_checked << "remote" if cwd.nil?
      names = @git.remote_names(cwd)
      list.each do |name|
        if names.nil?
          unmet << {"kind" => "remote", "name" => name, "problem" => "could not be read: git gave no answer for #{cwd}",
                    "fix" => "Check that #{cwd} is a git checkout, then start again."}
        elsif !names.include?(name)
          unmet << {"kind" => "remote", "name" => name, "problem" => "is not a remote of this repository",
                    "fix" => "Add it with `git remote add #{name.shellescape} URL`."}
        end
      end
    end

    def packs(list, cwd, leaving, unmet, not_checked)
      list.to_a.each do |name|
        entry, = @library.pack(name, cwd: cwd)
        next unless leaving.any? && entry["scope"] == "global" && leaving.include?(entry["ref"])
        unmet << pack_item(name, "is only in the global library, and is about to be deleted from it", "Take it out of needs, or put it back in the bundle. If another bundle ships it now, remove this bundle, install that one, then install this one again.")
      rescue Workspace::UsageError => e
        unmet << pack_item(name, "is not a valid pack name: #{e.message.lines.first.strip}", "Correct the name in needs.")
      rescue Workspace::Error => e
        raise unless %w[unknown_library_entry library_source_missing].include?(e.code)
        if e.code == "library_source_missing"
          unmet << pack_item(name, e.message.lines.first.strip.delete_suffix("."), "Restore the file or the link's target, or add the pack to the library again.")
        elsif cwd.nil?
          not_checked << "pack" unless not_checked.include?("pack")
        else
          unmet << pack_item(name, e.message.lines.first.strip.delete_suffix("."), "Add the pack to the library, or take it out of needs.")
        end
      end
    end

    def pack_item(name, problem, fix) = {"kind" => "pack", "name" => name, "problem" => problem, "fix" => fix}

    def features(wanted, unmet)
      (wanted || {}).each do |name, revision|
        found = @features.fetch(name, 0)
        next if found >= revision
        problem, fix = if found == 0
          ["is not a feature of this workspace (revision #{revision} wanted)",
            "Check the name against `workspace capabilities`. If a newer workspace has it, upgrade (`brew upgrade workspace`, or pull its checkout)."]
        else
          ["is at revision #{found}, and #{revision} is wanted",
            "Upgrade workspace (`brew upgrade workspace`, or pull its checkout), or lower the revision in needs."]
        end
        unmet << {"kind" => "workspace", "name" => name, "wanted" => revision, "found" => found, "problem" => problem, "fix" => fix}
      end
    end
  end
end
