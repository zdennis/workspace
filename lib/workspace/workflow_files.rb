require "digest"
require "fileutils"
require "securerandom"

module Workspace
  # The one writer of a user's workflow definitions, `config.workflows_dir/ID.yml`.
  # Every change to an id's file holds an exclusive flock on `.ID.yml.lock` beside
  # it from the check (does the file exist, does its sha match) to the write, so two
  # saves of one id can't both pass the check. A write goes to a temp file in the
  # same directory and is renamed over `ID.yml`. A preset is never written: a
  # user's file of the same id shadows it.
  class WorkflowFiles
    # @param config [Workspace::Config] names the directory
    # @param catalog [Workspace::WorkflowCatalog] checks an id and names its file
    # @param random_hex [#call] `() -> String` the random part of a temp file's name
    def initialize(config:, catalog:, random_hex: -> { SecureRandom.hex(8) })
      @config = config
      @catalog = catalog
      @random_hex = random_hex
    end

    # The directory the files are written to; a relative `prompt_file:` in one is read from here.
    #
    # @return [String]
    def dir
      @config.workflows_dir
    end

    # Where a user's file of this id is (or would be) written.
    #
    # @param id [String]
    # @return [String]
    # @raise [Workspace::Error] code `invalid_workflow` when the id could not be a file name
    def path(id)
      @catalog.global_path(id)
    end

    # Writes a new user's file for +id+, refused when one is already there (a link to
    # a file that is gone counts). The text is written as given; check it first.
    #
    # @param id [String]
    # @param text [String] the definition's text
    # @param dry_run [Boolean] check, under the lock, and write no definition (the directory and lock file may be created)
    # @return [Hash{String=>Object}] "path" and "sha256" (of the text's bytes)
    # @raise [Workspace::Error] code `invalid_workflow` for a bad id, `workflow_exists`
    def add(id, text, dry_run: false)
      target = path(id)
      with_lock(id) do
        if File.exist?(target) || File.symlink?(target)
          raise Workspace::Error.new("A workflow file for #{id} already exists at #{target}; change it with `workflow update` instead.",
            code: "workflow_exists", details: {"workflow" => id, "path" => target})
        end
        write(id, target, text) unless dry_run
        {"path" => target, "sha256" => Digest::SHA256.hexdigest(text.b)}
      end
    end

    # Replaces the user's file of this id when its raw bytes still hash to +if_sha256+. The
    # current file is read as bytes and never parsed, so a broken file can be replaced. The
    # text is written as given; check it first.
    #
    # @param id [String]
    # @param text [String] the new definition's text
    # @param if_sha256 [String] the sha256 of the raw bytes the caller last read
    # @param dry_run [Boolean] check, under the lock, and write no definition
    # @param project [String, nil] the project the caller is in, to name a project definition of the id
    # @return [Hash{String=>Object}] "path" and "sha256" (of the new text's bytes)
    # @raise [Workspace::Error] code `invalid_workflow` for a bad id, `builtin_workflow` (only a preset has the id),
    #   `unknown_workflow` (none, or only a project's: details "scope" is "project"), `stale_workflow` (details "sha256"
    #   is the current file's; "project_path" and "project_sha256" are a project definition's that hides it)
    def update(id, text, if_sha256:, dry_run: false, project: nil)
      target = path(id)
      with_lock(id) do
        raise_missing(id, "update", project) unless File.exist?(target) || File.symlink?(target)
        current = current_sha256(target)
        unless current && current == if_sha256.to_s.strip.downcase
          hint = if current
            ""
          elsif File.directory?(target) && !File.symlink?(target)
            " #{target} is a directory, not a workflow file; nothing was changed. Remove it by hand."
          else
            " The file can't be read; `workflow remove #{id}` or fixing the file by hand is the way out."
          end
          hidden = hiding_project_file(id, project)
          other = hidden ? " The project's own file #{hidden["path"]} (sha256 #{hidden["sha256"] || "unreadable"}) hides this one in #{project}, and `workflow show #{id} --source` reads that file; this command edits only #{target}." : ""
          raise Workspace::Error.new("The workflow file #{target} changed: its sha256 is #{current || "unreadable"}, not #{if_sha256}. Nothing was changed.#{hint}#{other}",
            code: "stale_workflow", details: {"workflow" => id, "path" => target, "sha256" => current}.merge(hidden ? {"project_path" => hidden["path"], "project_sha256" => hidden["sha256"]} : {}))
        end
        write(id, target, text) unless dry_run
        {"path" => target, "sha256" => Digest::SHA256.hexdigest(text.b)}
      end
    end

    # Deletes the user's file of this id: the file or link itself, never what a link points to
    # (a link to a file that is gone counts). The file is not read, so a broken one can be removed.
    # The lock file stays.
    #
    # @param id [String]
    # @param dry_run [Boolean] check, under the lock, and delete nothing
    # @param project [String, nil] the project the caller is in
    # @return [Hash{String=>Object}] "path", "project_path" (the project definition of the id that stays in effect in +project+,
    #   else nil) and "preset" (true when a preset of the id is in effect in +project+ once the file is gone)
    # @raise [Workspace::Error] code `invalid_workflow` for a bad id or a directory at the path, `builtin_workflow`
    #   (only a preset has the id), `unknown_workflow`
    def remove(id, dry_run: false, project: nil)
      target = path(id)
      with_lock(id) do
        raise_missing(id, "remove", project) unless File.exist?(target) || File.symlink?(target)
        if File.directory?(target) && !File.symlink?(target)
          raise Workspace::Error.new("#{target} is a directory, not a workflow file; nothing was removed. Remove it by hand.",
            code: "invalid_workflow", details: {"workflow" => id, "path" => target})
        end
        File.unlink(target) unless dry_run
        hidden = project_file(id, project)
        {"path" => target, "project_path" => hidden, "preset" => hidden.nil? && File.file?(File.join(@config.builtin_workflows_dir, "#{id}.yml"))}
      end
    end

    # Without the lock, refuses an id that has no file of the user's, so a caller can say so
    # before asking a person anything. `remove` still decides under the lock.
    #
    # @param id [String]
    # @param project [String, nil] the project the caller is in
    # @return [void]
    # @raise [Workspace::Error] code `invalid_workflow`, `builtin_workflow`, `unknown_workflow`
    def ensure_present(id, project: nil)
      target = path(id)
      raise_missing(id, "remove", project) unless File.exist?(target) || File.symlink?(target)
    end

    private

    # The path of the project's own definition of the id, when +project+ has one.
    def project_file(id, project)
      found = project && @catalog.locate(id, project: project)
      found.last if found&.first == "project"
    end

    def hiding_project_file(id, project)
      file = project_file(id, project)
      file && {"path" => file, "sha256" => current_sha256(file)}
    end

    def raise_missing(id, verb = "update", project = nil)
      if (file = project_file(id, project))
        raise Workspace::Error.new("#{id} is a definition of the project #{project} at #{file}, not a file in #{dir}; `workflow #{verb}` edits only #{dir}, so change the project's file by hand.",
          code: "unknown_workflow", details: {"workflow" => id, "scope" => "project", "project" => project, "path" => file})
      end
      if @catalog.locate(id)&.first == "builtin"
        advice = (verb == "update") ? "save a copy with `workflow add #{id} PATH` instead" : "a preset can't be removed"
        raise Workspace::Error.new("#{id} is a preset and has no file of yours to #{verb}; #{advice}.",
          code: "builtin_workflow", details: {"workflow" => id})
      end
      if (found = @catalog.locate(id, project: project)) && found.first.start_with?("bundle:")
        raise Workspace::Error.new("#{id} is a definition of #{found.first} at #{found.last}, not a file in #{dir}; `workflow #{verb}` edits only #{dir}, and a bundle's files change only when the bundle is installed again.",
          code: "unknown_workflow", details: {"workflow" => id, "scope" => found.first, "path" => found.last})
      end
      @catalog.find(id, project: project) # raises unknown_workflow, naming the known ids
      raise Workspace::Error.new("No workflow file for #{id}.", code: "unknown_workflow", details: {"workflow" => id})
    end

    # The digest of the file's raw bytes, nil when it can't be read (a dangling link, a directory).
    def current_sha256(target)
      Digest::SHA256.hexdigest(File.binread(target))
    rescue SystemCallError
      nil
    end

    # Holds the id's lock for the whole check-and-write. The lock file stays.
    def with_lock(id)
      FileLock.new(File.join(dir, ".#{id}.yml.lock"), dir_mode: nil).hold { yield }
    end

    def write(id, target, text)
      # A new name each time, created exclusively: a link or leftover file there is never followed or reused.
      AtomicFile.write(target, text,
        temp_name: ->(_) { File.join(dir, ".#{id}.yml.#{@random_hex.call}.tmp") },
        writer: ->(temp, content) {
          File.open(temp, File::WRONLY | File::CREAT | File::EXCL | File::BINARY, 0o644) { |file| file.write(content) }
        })
    end
  end
end
