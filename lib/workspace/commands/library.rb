require "json"

module Workspace
  module Commands
    # The `workspace library` verbs over named plays, prompts, recipes, agents and skills, in
    # the global store or one project's. Reads print their own document;
    # writes return a {Result} for `CLI#run_action`.
    class Library
      # The schema version of the `list`, `show` and `info` JSON documents.
      JSON_SCHEMA_VERSION = 1

      # What a write did. `outcome` is "added", "unchanged", "replaced",
      # "updated" or "removed"; `workspace` is the project, or nil for global.
      Result = Struct.new(:outcome, :workspace, :entry, :message, :warnings)

      # The message verb for each write outcome: done, and what --dry-run would do.
      VERBS = {
        "added" => %w[Added add], "replaced" => %w[Replaced replace],
        "updated" => %w[Updated update], "unchanged" => %w[Unchanged unchanged]
      }.freeze

      # @param library [Workspace::Library] the resolver
      # @param output [IO]
      # @param input [IO] where `remove` reads its confirmation
      # @param event_log [Workspace::EventLog, nil] records `library_changed` after a write that changed the store
      # @param installer [Workspace::LibraryInstaller, nil] copies into and removes from a worktree, for `install` and `uninstall`
      # @param checkout [Workspace::WorkspaceCheckout, nil] finds the worktree `install` and `uninstall` act on
      # @param template_in_use [Workspace::TemplateInUse, nil] `remove` refuses a tmuxinator template a key selects; nil checks nothing
      # @param source_installer [Workspace::LibrarySourceInstaller, nil] installs the `library.sources` entries, for the REF-less `install`; nil makes it raise
      def initialize(library:, output: $stdout, input: $stdin, event_log: nil, installer: nil, checkout: nil, template_validator: nil, template_in_use: nil, source_installer: nil)
        @source_installer = source_installer
        @template_validator = template_validator
        @template_in_use = template_in_use
        @installer = installer
        @checkout = checkout
        @library = library
        @event_log = event_log
        @output = output
        @input = input
      end

      # Prints every entry visible from here.
      #
      # @param kind [String, nil] only this kind
      # @param scope [String, nil] "global", "project" or nil for both
      # @param project [String, nil]
      # @param cwd [String]
      # @param json [Boolean]
      # @return [void]
      def list(kind: nil, scope: nil, project: nil, cwd: Dir.pwd, json: false)
        @library.validate_kind!(kind) if kind
        entries = @library.entries(@library.stores(scope: scope, project: project, cwd: cwd), kind: kind)
        if json
          @output.puts JSON.generate({"schema_version" => JSON_SCHEMA_VERSION, "ok" => true, "entries" => entries})
        elsif entries.empty?
          @output.puts "No library entries. Add one with: workspace library add PATH --kind play"
        else
          print_table(entries)
        end
      end

      # Prints an entry's body, as it is, so it can feed `--prompt "$(...)"`.
      #
      # @param ref [String] `kind/name` or `name`
      # @param scope [String, nil]
      # @param project [String, nil]
      # @param cwd [String]
      # @param json [Boolean]
      # @return [void]
      # @raise [Workspace::Error] see {Workspace::Library#resolve} and {Workspace::LibraryStore#read}
      def show(ref, scope: nil, project: nil, cwd: Dir.pwd, json: false)
        entry, store = find(ref, scope, project, cwd)
        body = store.read(entry["kind"], entry["name"])
        if json
          @output.puts JSON.generate({"schema_version" => JSON_SCHEMA_VERSION, "ok" => true, "entry" => entry, "body" => body})
        else
          @output.write(body)
        end
      end

      # Prints an entry's metadata.
      #
      # @param ref [String]
      # @param scope [String, nil]
      # @param project [String, nil]
      # @param cwd [String]
      # @param json [Boolean]
      # @return [void]
      # @raise [Workspace::Error] see {Workspace::Library#resolve}
      def info(ref, scope: nil, project: nil, cwd: Dir.pwd, json: false)
        entry, _store = find(ref, scope, project, cwd)
        if json
          @output.puts JSON.generate({"schema_version" => JSON_SCHEMA_VERSION, "ok" => true, "entry" => entry})
        else
          entry.each { |key, value| @output.puts "#{key.ljust(12)}#{value.nil? ? "-" : value}" }
        end
      end

      # Copies a file (or a body read from stdin) into the store, or links it.
      # A skill is copied or linked from a directory holding `SKILL.md`.
      #
      # @param kind [String]
      # @param path [String, nil] the source file, or a skill's directory; nil with `body`
      # @param body [String, nil] the content, when read from stdin
      # @param name [String, nil] the entry name; defaults to the file name in kebab case
      # @param link [Boolean] store a symlink to `path` instead of a copy
      # @param force [Boolean] replace different content under the same name
      # @param scope [String, nil] "project" stores it for `project`; anything else is global
      # @param project [String, nil]
      # @param cwd [String]
      # @param dry_run [Boolean] report the outcome and write nothing
      # @return [Result]
      # @raise [Workspace::UsageError] for a bad kind or name, or stdin without a name
      # @raise [Workspace::Error] code `library_source_missing` or `library_entry_exists`
      def add(kind:, path: nil, body: nil, name: nil, link: false, force: false, scope: nil, project: nil, cwd: Dir.pwd, dry_run: false)
        @library.validate_kind!(kind)
        raise UsageError, "library add - (stdin) needs --as NAME." if path.nil? && name.nil?
        name ||= self.class.name_from_path(path)
        @library.validate_name!(name)
        store = @library.write_store(scope: scope, project: project, cwd: cwd)
        source = path && File.expand_path(path, cwd)
        content = source_for(kind, source, body, link, "#{kind}/#{name}")
        check_recipe(kind, content, "#{kind}/#{name}")

        outcome = if (existing = store.find(kind, name))
          if same?(existing, content)
            "unchanged"
          elsif force
            "replaced"
          else
            raise Error.new("Library entry #{kind}/#{name} exists in #{scope_label(store)} with different content; pass --force to replace it.",
              code: "library_entry_exists", details: {"ref" => "#{kind}/#{name}", "scope" => store.scope},
              retry_with: {"flags" => ["--force"], "destructive" => true})
          end
        else
          "added"
        end
        put(store, kind, name, content) unless dry_run || outcome == "unchanged"
        record_change(store, kind, name, (outcome == "added") ? "add" : "update") unless dry_run || outcome == "unchanged"
        finish(outcome, store, kind, name, dry_run)
      end

      # Installs the `library.sources` entries into the global library and prints a row per
      # source. A source with an invalid or conflicting entry is refused whole; the others still
      # install. Nothing is written with +dry_run+.
      #
      # @param source [Integer, nil] the 1-based position of the one source to install; nil installs every one
      # @param force [Boolean] replace a global entry that has different content
      # @param dry_run [Boolean]
      # @return [Hash{String=>Object}] the installer's report: "sources", "dry_run" and "failed"
      # @raise [Workspace::Error] when no source installer was wired
      # @raise [Workspace::UsageError] when +source+ is not a position in the list
      def install_sources(source: nil, force: false, dry_run: false)
        raise Error, "library install is not available: no source installer was wired" unless @source_installer
        report = @source_installer.install(only: source, force: force, dry_run: dry_run)
        rows = report["sources"]
        if rows.empty?
          @output.puts "No library.sources are set; add one with `workspace config add library.sources ENTRY`."
        else
          rows.each { |row| print_install_row(row) }
          cached = rows.reject { |row| row["kind"] == "local" }.map { |row| row["path"] }
          @output.puts "To stop using a source, remove it from library.sources (`workspace config remove library.sources ENTRY`) and delete #{cached.map { |each| TerminalText.escape(each) }.join(", ")}." if cached.any?
          @output.puts "#{rows.count { |row| row["outcome"] != "refused" }} of #{rows.size} library sources #{dry_run ? "checked" : "installed"}."
        end
        report
      end

      # Replaces an existing entry's content, or repoints a link.
      #
      # @param ref [String]
      # @param path [String, nil]
      # @param body [String, nil]
      # @param link [Boolean]
      # @param scope [String, nil]
      # @param project [String, nil]
      # @param cwd [String]
      # @param dry_run [Boolean]
      # @return [Result]
      # @raise [Workspace::Error] code `unknown_library_entry`, `ambiguous_library_entry` or `library_source_missing`
      def update(ref, path: nil, body: nil, link: false, scope: nil, project: nil, cwd: Dir.pwd, dry_run: false)
        store = @library.write_store(scope: scope, project: project, cwd: cwd)
        entry = @library.resolve(ref, [store])
        kind, name = entry.values_at("kind", "name")
        source = path && File.expand_path(path, cwd)
        content = source_for(kind, source, body, link, entry["ref"])
        check_recipe(kind, content, entry["ref"])

        outcome = same?(entry, content) ? "unchanged" : "updated"
        put(store, kind, name, content) unless dry_run || outcome == "unchanged"
        record_change(store, kind, name, "update") unless dry_run || outcome == "unchanged"
        finish(outcome, store, kind, name, dry_run)
      end

      # Deletes an entry, or its symlink, after asking unless `yes`.
      #
      # @param ref [String]
      # @param yes [Boolean] skip the question
      # @param scope [String, nil]
      # @param project [String, nil]
      # @param cwd [String]
      # @param dry_run [Boolean]
      # @param force [Boolean] remove a tmuxinator template a `tmuxinator.template` key still selects
      # @return [Result, nil] nil when the person declined
      # @raise [Workspace::Error] code `unknown_library_entry`, `ambiguous_library_entry`, `confirmation_required` or `template_in_use`
      def remove(ref, yes: false, scope: nil, project: nil, cwd: Dir.pwd, dry_run: false, force: false)
        store = @library.write_store(scope: scope, project: project, cwd: cwd)
        entry = @library.resolve(ref, [store])
        kind, name = entry.values_at("kind", "name")
        warning = nil
        if kind == "template" && @template_in_use
          if force
            warning = @template_in_use.warning(name, store)
          else
            @template_in_use.check!(name, store, verb: "remove")
          end
        end
        unless yes || dry_run
          answer = Prompt.ask(@input, @output, "Remove #{entry["ref"]} from #{scope_label(store)}? [y/N] ", retry_flags: ["--yes"], destructive: true)
          unless answer.to_s.strip.casecmp?("y")
            @output.puts "Cancelled."
            return nil
          end
        end
        unless dry_run
          store.delete(kind, name)
          record_change(store, kind, name, "remove")
        end
        message = "#{dry_run ? "Would remove" : "Removed"} #{entry["ref"]} from #{scope_label(store)}."
        message += " Warning: #{warning["message"]}" if warning
        @output.puts message
        Result.new("removed", store.project, entry, message, [warning].compact)
      end

      # What `install` and `uninstall` did, as the document `--json` prints.
      # `entry` is the library entry `install` copied ("ref", "kind", "name", "scope", "path"), nil for `uninstall`.
      InstallResult = Struct.new(:ref, :workspace, :result, :path, :dry_run, :user, :entry) do
        def to_h
          {"schema_version" => JSON_SCHEMA_VERSION, "ok" => true, "ref" => ref, "workspace" => workspace,
           "result" => result, "path" => path, "dry_run" => dry_run, "user" => user == true, "entry" => entry}
        end
      end

      # Copies a library agent or skill into an existing workspace's checkout,
      # the way `start --agent/--skill` does for a new one.
      #
      # @param ref [String] `skill/name`, `agent/name`, or a bare name one kind has
      # @param name [String, nil] the workspace; nil means the one the working directory is in
      # @param force [Boolean] replace a copy with different content
      # @param dry_run [Boolean] report and write nothing
      # @param user [Boolean] copy into the user-level directory (`library.install.user_*_dir`) instead of a workspace; `name` must be nil
      # @param from [String, nil] "global" or "project": copy that store's entry, not the project's over the global one
      # @param cwd [String]
      # @return [InstallResult] result "installed", "unchanged", or "would_install" on a dry run
      # @raise [Workspace::UsageError] for a `from` that is not global or project
      # @raise [Workspace::Error] `unknown_workspace`, `unknown_library_entry`, `library_kind_not_copyable`,
      #   `library_source_missing`, `library_install_exists`, `library_path_outside`, `path_linked`, `path_tracked`
      def install(ref, name: nil, force: false, dry_run: false, user: false, from: nil, cwd: Dir.pwd)
        raise Error, "library install is not available: no installer was wired." unless @installer && @checkout
        return install_user(ref, force: force, dry_run: dry_run, from: from, cwd: cwd) if user
        target = @checkout.resolve(name, working_dir: cwd, allow_detached: true)
        entry = copyable_entry(ref, target["path"], from: from)
        found = @installer.install(entry, worktree: target["path"], project: target["workspace"], force: force, dry_run: dry_run)
        finish_install(entry["ref"], target, found, dry_run, {"installed" => "Installed", "unchanged" => "Unchanged", "would_install" => "Would install"}, entry: entry)
      end

      # Removes the workspace's copy of a library agent or skill. The library
      # entry is never touched, and may no longer exist.
      #
      # @param ref [String] as for {#install}
      # @param name [String, nil]
      # @param force [Boolean] remove a copy that differs from the library entry
      # @param dry_run [Boolean]
      # @param user [Boolean] remove the user-level copy (`library.install.user_*_dir`); `name` must be nil
      # @param cwd [String]
      # @return [InstallResult] result "removed", "absent", or "would_remove" on a dry run
      # @raise [Workspace::Error] `unknown_workspace`, `unknown_library_entry`, `ambiguous_library_entry`,
      #   `library_kind_not_copyable`, `library_uninstall_modified`, `library_path_outside`, `path_linked`, `path_tracked`,
      #   `invalid_library_install_dir`
      def uninstall(ref, name: nil, force: false, dry_run: false, user: false, cwd: Dir.pwd)
        raise Error, "library uninstall is not available: no installer was wired." unless @installer && @checkout
        return uninstall_user(ref, force: force, dry_run: dry_run, cwd: cwd) if user
        target = @checkout.resolve(name, working_dir: cwd, allow_detached: true)
        kind, entry_name = installed_kind(ref, target["path"], target["workspace"])
        library_entry = force ? nil : library_entries_for(kind, entry_name, target["path"])
        found = @installer.uninstall(kind, entry_name, worktree: target["path"], project: target["workspace"], dry_run: dry_run, entry: library_entry, force: force)
        finish_install("#{kind}/#{entry_name}", target, found, dry_run, {"removed" => "Removed", "absent" => "Absent", "would_remove" => "Would remove"})
      end

      # Prints the copies `install` made in a workspace's checkout, or at user level.
      # A copy counts when its name is a library entry's, or (in a workspace) when
      # the repo's `info/exclude` lists it; see {Workspace::LibraryInstaller#installed}.
      #
      # @param name [String, nil] the workspace; nil means the one the working directory is in
      # @param user [Boolean] list the user-level directories instead; `name` must be nil
      # @param kind [String, nil] "skill" or "agent"; nil lists both
      # @param cwd [String]
      # @param json [Boolean]
      # @return [void]
      # @raise [Workspace::UsageError] for `user` with `name`, or a kind that is not a library kind
      # @raise [Workspace::Error] `unknown_workspace`, `library_kind_not_copyable`, `invalid_library_install_dir`
      def installed(name: nil, user: false, kind: nil, cwd: Dir.pwd, json: false)
        raise Error, "library installed is not available: no installer was wired." unless @installer && @checkout
        raise UsageError, "--user lists the user-level directories, so it takes no --name." if user && name
        if kind
          @library.validate_kind!(kind)
          raise not_copyable(kind, kind) unless Workspace::Library::COPY_KINDS.key?(kind)
        end
        target = user ? nil : @checkout.resolve(name, working_dir: cwd, allow_detached: true)
        root = target ? target["path"] : cwd
        entries = @library.entries(@library.stores(cwd: root))
        copies = (kind ? [kind] : Workspace::Library::COPY_KINDS.keys).flat_map do |k|
          of_kind = entries.select { |e| e["kind"] == k }
          effective = of_kind.select { |e| e["effective"] }.to_h { |e| [e["name"], e] }
          found = if target
            @installer.installed(k, worktree: root, project: target["workspace"], known: effective.keys)
          else
            @installer.installed_user(k, known: effective.keys)
          end
          found.map { |c| installed_row(k, c, of_kind.select { |e| e["name"] == c["name"] }) }
        end
        workspace = target && target["workspace"]
        if json
          @output.puts JSON.generate({"schema_version" => JSON_SCHEMA_VERSION, "ok" => true, "workspace" => workspace, "user" => user, "copies" => copies})
        elsif copies.empty?
          @output.puts "No installed copies #{user ? "at user level" : "in workspace #{workspace}"}."
        else
          width = copies.map { |c| c["ref"].length }.max
          copies.each do |c|
            state = if c["entry"].nil?
              "entry gone"
            else
              c["modified"] ? "modified" : "matches #{c["entry"]}"
            end
            @output.puts "#{c["ref"].ljust(width)}  #{state.ljust(16)}  #{c["path"]}"
          end
        end
      end

      # The default entry name for a file: its name without extension, in kebab case.
      #
      # @param path [String]
      # @return [String]
      def self.name_from_path(path)
        base = File.basename(path.to_s).sub(/\.[^.]+\z/, "")
        base.downcase.gsub(/[^a-z0-9]+/, "-").gsub(/\A-+|-+\z/, "")
      end

      private

      def print_install_row(row)
        @output.puts "source:#{row["index"]} #{TerminalText.escape(row["source"])}: #{row["outcome"]}#{" at #{row["commit"][0, 12]}" if row["commit"]}"
        row["problems"].each { |problem| @output.puts "  #{TerminalText.escape(problem["file"])}: #{TerminalText.escape(problem["message"])} (#{problem["code"]})" }
        @output.puts "  nothing from this source was installed." if row["outcome"] == "refused"
        row["entries"].each { |entry| @output.puts "  #{entry["outcome"]}: #{TerminalText.escape(entry["ref"])}" }
        row["removed"].each { |ref| @output.puts "  removed: #{TerminalText.escape(ref)}" }
      end

      # `install --user`: the entry is looked up from the working directory's project.
      def install_user(ref, force:, dry_run:, from:, cwd:)
        entry = copyable_entry(ref, cwd, from: from)
        found = @installer.install_user(entry, force: force, dry_run: dry_run)
        verb = {"installed" => "Installed", "unchanged" => "Unchanged", "would_install" => "Would install"}.fetch(found["result"])
        @output.puts "#{verb} #{entry["ref"]} at #{found["path"]} (user level)."
        InstallResult.new(entry["ref"], nil, found["result"], found["path"], dry_run, true, entry)
      end

      # `uninstall --user`: the copy is compared with the entries the working directory's project and global see.
      def uninstall_user(ref, force:, dry_run:, cwd:)
        kind, entry_name = installed_kind(ref, cwd, nil, user: true)
        library_entry = force ? nil : library_entries_for(kind, entry_name, cwd)
        found = @installer.uninstall_user(kind, entry_name, dry_run: dry_run, entry: library_entry, force: force)
        verb = {"removed" => "Removed", "absent" => "Absent", "would_remove" => "Would remove"}.fetch(found["result"])
        @output.puts "#{verb} #{kind}/#{entry_name} #{(found["result"] == "absent") ? "at" : "from"} #{found["path"]} (user level)."
        InstallResult.new("#{kind}/#{entry_name}", nil, found["result"], found["path"], dry_run, true)
      end

      # The library entries an installed copy may have come from: the entry of that
      # kind and name in every store (project, global), the one a lookup would use
      # first. nil when the entry is gone. The copy counts as unmodified when it
      # matches any of them. Raises `library_source_missing` when entries exist but none can be read.
      def library_entries_for(kind, name, root)
        found = @library.entries(@library.stores(cwd: root), kind: kind).select { |e| e["name"] == name }
        readable = found.select { |e| e["readable"] }
        @library.copyable(kind, "#{kind}/#{name}", cwd: root) if found.any? && readable.empty?
        readable.empty? ? nil : readable.map { |e| e.slice("ref", "kind", "name", "scope", "path") }
      end

      # +entries+ are every entry of the copy's kind and name, effective first. `entry` is the
      # scope of the one the copy matches, else of the first (with `modified` true).
      def installed_row(kind, copy, entries)
        match = entries.select { |e| e["readable"] }.find { |e| !@installer.modified?(copy["path"], e) }
        shown = match || entries.first
        {"kind" => kind, "name" => copy["name"], "ref" => "#{kind}/#{copy["name"]}", "path" => copy["path"],
         "entry" => shown && shown["scope"],
         "modified" => entries.any? && match.nil?}
      end

      def not_copyable(ref, kind)
        Error.new("#{ref} is not an agent or skill (its kind is #{kind}); only those are copied into a worktree.",
          code: "library_kind_not_copyable", details: {"ref" => ref, "kind" => kind})
      end

      # The entry `install` copies: a bare name is resolved first, then must be an agent or skill.
      def copyable_entry(ref, root, from: nil)
        given, name = ref.to_s.include?("/") ? ref.split("/", 2) : [nil, ref.to_s]
        stores = from ? @library.user_stores(root, from: from) : @library.stores(cwd: root)
        if stores.empty?
          raise Error.new("No library entry '#{ref}' in #{from}.", code: "unknown_library_entry", details: {"ref" => ref, "scopes" => [from]})
        end
        kind = given || @library.resolve(name, stores)["kind"]
        raise not_copyable(ref, kind) unless Workspace::Library::COPY_KINDS.key?(kind)
        @library.copyable(kind, "#{kind}/#{name}", cwd: root, from: from)
      end

      # The kind and name `uninstall` removes. The library entry need not exist,
      # so a bare name is settled by the library, then by what is on disk.
      def installed_kind(ref, root, project, user: false)
        given, name = ref.to_s.include?("/") ? ref.split("/", 2) : [nil, ref.to_s]
        @library.validate_name!(name)
        if given
          raise not_copyable(ref, given) unless Workspace::Library::COPY_KINDS.key?(given)
          return [given, name]
        end
        kinds = Workspace::Library::COPY_KINDS.keys.select do |kind|
          copy = user ? @installer.user_path(kind, name) : File.join(root, @installer.relative_path(kind, name, project: project))
          @library.entries(@library.stores(cwd: root), kind: kind).any? { |e| e["name"] == name } || File.exist?(copy)
        end
        if kinds.empty?
          other = @library.entries(@library.stores(cwd: root)).find { |e| e["name"] == name }
          raise not_copyable(ref, other["kind"]) if other
          raise Error.new("No library entry or installed copy '#{ref}'.", code: "unknown_library_entry", details: {"ref" => ref})
        elsif kinds.size > 1
          candidates = kinds.map { |k| "#{k}/#{name}" }
          raise Error.new("'#{ref}' matches more than one kind: #{candidates.join(", ")}. Name one of them.",
            code: "ambiguous_library_entry", details: {"ref" => ref, "candidates" => candidates})
        end
        [kinds.first, name]
      end

      def finish_install(ref, target, found, dry_run, verbs, entry: nil)
        verb = verbs.fetch(found["result"])
        @output.puts "#{verb} #{ref} #{%w[removed would_remove].include?(found["result"]) ? "from" : "at"} #{found["path"]} (workspace #{target["workspace"]})."
        InstallResult.new(ref, target["workspace"], found["result"], found["path"], dry_run, false, entry)
      end

      def find(ref, scope, project, cwd)
        stores = @library.stores(scope: scope, project: project, cwd: cwd)
        entry = @library.resolve(ref, stores)
        [entry, stores.find { |s| s.scope == entry["scope"] && s.project == entry["project"] }]
      end

      # A recipe or a tmuxinator template set is checked before it is stored, so `start --recipe` and a new
      # config never meet a bad one. A template's warnings are left to `template validate`.
      def check_recipe(kind, content, ref)
        return check_template(content, ref) if kind == "template"
        return unless kind == "recipe"
        text = content[:target] ? File.read(content[:target]) : content[:body]
        Workspace::RecipeFile.parse(text, ref: ref)
      end

      def check_template(content, ref)
        return unless @template_validator
        dir = content[:target] || content[:tree]
        result = @template_validator.call_set(dir)
        return if result.valid?
        raise Error.new("The tmuxinator template #{ref} is not valid: #{result.errors.map(&:to_s).join("; ")}",
          code: "invalid_template", details: {"ref" => ref, "problems" => result.errors.map(&:to_h)})
      end

      # What to store: `{target:}` to link, `{tree:}` to copy a skill's
      # directory, or `{body:}` to write a file (a skill's `SKILL.md`).
      def source_for(kind, source, body, link, ref)
        raise UsageError, "A spine template is a folder of stage files: give its path, not stdin (-)." if kind == "spine" && body
        raise UsageError, "A tmuxinator template is a folder holding project.yml and worktree.yml: give its path, not stdin (-)." if kind == "template" && body
        return {body: body} if body && !link
        raise UsageError, "--link needs a file path, not stdin (-)." unless source
        if kind == "template"
          raise Errno::ENOENT, source unless File.exist?(source)
          raise UsageError, "#{source} is a file, and a tmuxinator template is a folder holding project.yml and worktree.yml." unless File.directory?(source)
          %w[project.yml worktree.yml].each do |file|
            inside = File.join(source, file)
            next if File.file?(inside) && File.readable?(inside)
            raise Error.new("A tmuxinator template set needs project.yml and worktree.yml; #{source} has no #{file}.",
              code: "library_source_missing", details: {"ref" => ref, "path" => inside})
          end
          link ? {target: source} : {tree: source}
        elsif Workspace::LibraryStore::OPTIONAL_BODY.include?(kind)
          raise Errno::ENOENT, source unless File.exist?(source)
          raise UsageError, "#{source} is a file, and a #{kind} is a folder of stage files." unless File.directory?(source)
          raise Errno::ENOENT, "#{source}/*.md" if Dir.glob("**/*.md", base: File.realpath(source)).empty?
          link ? {target: source} : {tree: source}
        elsif (body_file = Workspace::LibraryStore::DIRECTORY_KINDS[kind])
          raise Errno::ENOENT, source unless File.exist?(source)
          raise UsageError, "#{source} is a file, and a #{kind} is a directory holding #{body_file}." unless File.directory?(source)
          inside = File.join(source, body_file)
          raise Errno::ENOENT, inside unless File.file?(inside) && File.readable?(inside)
          link ? {target: source} : {tree: source}
        elsif link
          raise Errno::ENOENT, source unless File.file?(source) && File.readable?(source)
          {target: source}
        else
          {body: File.read(source)}
        end
      rescue SystemCallError => e
        raise Error.new("Can't read #{source}: #{e.message}", code: "library_source_missing", details: {"ref" => ref, "path" => source})
      end

      # Whether the stored entry already is what this write would store: the
      # same link target, or the same files in a copy.
      def same?(existing, content)
        if content[:target]
          existing["link"] && File.expand_path(existing["link"]) == File.expand_path(content[:target])
        else
          existing["link"].nil? && existing["readable"] && Workspace::LibraryStore.snapshot(existing["path"]) == expected(existing, content)
        end
      end

      def expected(existing, content)
        return Workspace::LibraryStore.snapshot(content[:tree]) if content[:tree]
        body_file = Workspace::LibraryStore::DIRECTORY_KINDS[existing["kind"]]
        body_file ? {body_file => content[:body].b} : content[:body].b
      end

      def put(store, kind, name, content)
        if content[:target]
          store.link(kind, name, content[:target])
        elsif content[:tree]
          store.copy_tree(kind, name, content[:tree])
        else
          store.write(kind, name, content[:body])
        end
      end

      def finish(outcome, store, kind, name, dry_run)
        entry = store.find(kind, name) || {
          "kind" => kind, "name" => name, "ref" => "#{kind}/#{name}", "scope" => store.scope,
          "project" => store.project, "path" => store.path_for(kind, name),
          "link" => nil, "readable" => nil, "description" => nil, "updated_at" => nil
        }
        done, would = VERBS.fetch(outcome)
        verb = (dry_run && outcome != "unchanged") ? "Would #{would}" : done
        message = "#{verb} #{kind}/#{name} in #{scope_label(store)}."
        @output.puts message
        Result.new(outcome, store.project, entry, message)
      end

      # Writes `library_changed`: the project name for a project store, "" for the global one.
      # EventLog#record never raises.
      def record_change(store, kind, name, action)
        @event_log&.record(type: "library_changed", project: store.project || "",
          data: {"ref" => "#{kind}/#{name}", "scope" => store.scope, "action" => action})
      end

      def scope_label(store)
        store.project ? "project #{store.project}" : "the global library"
      end

      def print_table(entries)
        rows = entries.map do |e|
          scope = e["project"] ? "project:#{e["project"]}" : e["scope"]
          scope += " (hidden)" unless e["effective"]
          [e["kind"], e["name"], scope, e["readable"] ? e["description"].to_s : "(unreadable)"]
        end
        widths = (0..2).map { |i| rows.map { |r| r[i].length }.max }
        rows.each { |r| @output.puts(r.each_with_index.map { |c, i| (i < 3) ? c.ljust(widths[i]) : c }.join("  ").rstrip) }
      end
    end
  end
end
