require "find"

module Workspace
  # Lists every command a bundle holds, for a person to accept before it is installed.
  #
  # It reads the bundle's own files as written, not resolved definitions: a resolved one also holds the
  # commands of the presets it builds on, so a new workspace version would look like a changed bundle.
  # It is for a directory {BundleContents} passed. Something it can't read for certain is an error,
  # never left out, since a command missing from the list would be installed without being seen.
  class BundleCommands
    # Settings that choose what runs: a template, which holds commands of its own, or the agent's program.
    CHOICE_SETTINGS = %w[agent.kind tmuxinator.template tmuxinator.worktree_template].freeze

    # The parts of a definition or step library that hold steps.
    STEP_MAPPINGS = %w[steps replace].freeze

    # The `require:` proofs that run a command.
    COMMAND_PROOFS = %w[exec command].freeze

    # What a {.changes} row says in "change".
    NEW = "new".freeze
    CHANGED = "changed".freeze
    REMOVED = "removed".freeze

    # @return [Array<String>] the settings whose values are listed: each command key of {ConfigSchema} and {CHOICE_SETTINGS}
    def self.settings
      ConfigSchema.all.select { |key| key.type == :command }.map(&:name) + CHOICE_SETTINGS
    end

    # What differs between the accepted commands and those of a new version. A person accepts the `new` and
    # `changed` ones; a `removed` one needs no answer.
    #
    # @param before [Hash{String=>String}] place to text, as {#call} answers it
    # @param after [Hash{String=>String}]
    # @return [Array<Hash{String=>String, nil}>] "place", "change", "old" (nil when new) and "new" (nil when
    #   removed), sorted by place
    def self.changes(before, after)
      (before.keys | after.keys).sort.filter_map do |place|
        old, new = before[place], after[place]
        next if old == new
        change = if old.nil? then NEW
        elsif new.nil? then REMOVED
        else CHANGED
        end
        {"place" => place, "change" => change, "old" => old, "new" => new}
      end
    end

    # @param dir [String] a staged bundle that {BundleContents} passed
    # @return [Hash{String=>String}] place (`workflows/ship.yml steps.test.status`) to text, sorted by place. The
    #   text is the command as written, the value of a `guard:` or of one of {CHOICE_SETTINGS}, or a template's digest
    # @raise [Workspace::Error] `bundle_invalid` for a file or value that can't be listed for certain
    def call(dir)
      found = {}
      workflow_files(dir).each { |file| definition(found, file, read(dir, file)) }
      defaults = BundleContents::DEFAULTS_FILE
      settings(found, defaults, read(dir, defaults) || {}) if File.exist?(File.join(dir, defaults))
      templates(found, dir)
      found.sort.to_h
    rescue SystemCallError => e
      raise invalid(nil, nil, "can't be read (#{e.class})")
    end

    private

    # `Find` raises for a directory it can't read, where `Dir.glob` answers nothing.
    def workflow_files(dir)
      return [] unless Dir.children(dir).include?("workflows")
      root = File.join(dir, "workflows")
      Find.find(root, ignore_error: false).filter_map do |path|
        file = "workflows#{path.delete_prefix(root)}"
        raise invalid(file, nil, "is a link") if File.symlink?(path)
        file if file.match?(/\.ya?ml\z/i) && !File.directory?(path)
      end
    end

    def read(dir, file)
      result = BundleYaml.read(File.binread(File.join(dir, file)))
      fault = result.problems.first
      raise invalid(file, fault["key"], fault["message"]) if fault
      result.data
    end

    def definition(found, file, data)
      data = mapping(file, nil, data)
      # Top-level proofs apply to every step, so their commands run in each.
      proofs(found, file, "require", data["require"]) unless data["require"].nil?
      STEP_MAPPINGS.each do |part|
        steps(found, file, part, data[part]) unless data[part].nil?
      end
    end

    def steps(found, file, prefix, value)
      mapping(file, prefix, value).each do |id, body|
        key = "#{prefix}.#{id}"
        # Any other id could hold a dot or a space and read as another place.
        raise invalid(file, key, "a step id must be #{IdPatterns::WORKFLOW_ID_RULE}") unless IdPatterns::WORKFLOW_ID.match?(id.to_s)
        step(found, file, key, mapping(file, key, body))
      end
    end

    # A null is no command: in a step that imports another it takes the imported value away.
    def step(found, file, key, body)
      status(found, file, "#{key}.status", body["status"]) unless body["status"].nil?
      add(found, file, "#{key}.guard", body["guard"]) unless body["guard"].nil?
      proofs(found, file, "#{key}.require", body["require"]) unless body["require"].nil?
      checks(found, file, "#{key}.before", body["before"]) unless body["before"].nil?
      review(found, file, "#{key}.review", body["review"]) unless body["review"].nil?
      steps(found, file, "#{key}.fan_out", body["fan_out"]) unless body["fan_out"].nil?
    end

    # `status: CMD` and `status: {run: CMD}` run the same, so they share a place. `{command: test}` runs the
    # project's own command and has another, or a change to the shell command `test` would not show.
    def status(found, file, key, value)
      return add(found, file, key, value) unless value.is_a?(Hash)
      raise invalid(file, key, "needs run or command") unless value.key?("run") || value.key?("command")
      add(found, file, key, value["run"]) if value.key?("run")
      add(found, file, "#{key}.command", value["command"]) if value.key?("command")
    end

    # Entries have no name, so the second of a kind is numbered among its own kind: another proof beside it moves nothing.
    def proofs(found, file, key, value)
      raise invalid(file, key, "must be a list") unless value.is_a?(Array)
      counts = Hash.new(0)
      value.each do |entry|
        mapping(file, key, entry).slice(*COMMAND_PROOFS).each do |name, text|
          count = counts[name] += 1
          add(found, file, [key, name, (count if count > 1)].compact.join("."), text)
        end
      end
    end

    # A `before:` list holds only `exec:` checks, run before the step starts. Numbered like {#proofs}.
    def checks(found, file, key, value)
      raise invalid(file, key, "must be a list") unless value.is_a?(Array)
      count = 0
      value.each do |entry|
        text = mapping(file, key, entry)["exec"]
        next if text.nil?
        count += 1
        add(found, file, [key, "exec", (count if count > 1)].compact.join("."), text)
      end
    end

    def review(found, file, key, value)
      return if value.is_a?(Array)
      revision = mapping(file, key, value)["revision"]
      add(found, file, "#{key}.revision", revision) unless revision.nil?
    end

    def settings(found, file, data)
      names = self.class.settings
      leaves(mapping(file, nil, data)).each do |name, value|
        next if value.nil?
        if names.include?(name)
          add(found, file, name, value)
        elsif names.any? { |each| name.start_with?("#{each}.") }
          raise invalid(file, name, "is inside a setting that must be text")
        end
      end
    end

    # Pairs, so a dotted key and a nested one of the same name are both seen.
    def leaves(node, prefix = nil)
      return [[prefix, node]] if !node.is_a?(Hash) || (node.empty? && prefix)
      node.flat_map { |key, value| leaves(value, [prefix, key].compact.join(".")) }
    end

    def templates(found, dir)
      root = File.join(dir, "library/template")
      return unless File.exist?(root)
      (Dir.children(root) - [".DS_Store"]).each do |name|
        place = "library/template/#{name}"
        found[shown(place)] = LibraryStore.digest(File.join(root, name)) || raise(invalid(place, nil, "is a link"))
      end
    end

    def add(found, file, key, value)
      # A list or a mapping is no command anywhere, though some readers would run its printed form.
      raise invalid(file, key, "must be text") if value.nil? || value.is_a?(Enumerable)
      text = value.to_s.dup.force_encoding(Encoding::UTF_8)
      raise invalid(file, key, "is not valid UTF-8 text") unless text.valid_encoding?
      place = "#{shown(file)} #{key}"
      raise invalid(file, key, "is written more than once") if found.key?(place)
      found[place] = text
    end

    # Quoted when it holds a space, so a file's name can't pass for a file and a key.
    def shown(file) = file.match?(/\s/) ? file.inspect : file

    def mapping(file, key, value)
      return value if value.is_a?(Hash)
      raise invalid(file, key, "must be a mapping")
    end

    def invalid(file, key, message)
      problem = {"file" => file, "key" => key, "code" => BundleContents::INVALID_CODE, "message" => message}
      where = [file || "The bundle", key].compact.join(" ")
      Error.new("The commands of the bundle can't be listed. #{where}: #{message}", code: BundleContents::INVALID_CODE, details: {"problems" => [problem]})
    end
  end
end
