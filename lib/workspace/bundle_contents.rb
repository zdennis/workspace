require "date"

module Workspace
  # Says what a bundle holds that a bundle may never install: hooks, permission rules and settings that
  # loosen a permission, agent settings files and links. There is no way to turn these checks off.
  # It also refuses what looks like a definition, setting or library entry in a place nothing reads. Any other
  # file beside the workflows or the project defaults, such as a README, is left out without a word.
  #
  # It looks at one staged directory and never follows a link. Whether a definition, library entry
  # or setting is otherwise valid is for the checks of each part.
  class BundleContents
    # Code of a problem, and of the error, for something a bundle may not hold.
    FORBIDDEN_CODE = "bundle_forbidden".freeze

    # Code for something that is not shaped like a part of a bundle.
    INVALID_CODE = "bundle_invalid".freeze

    # The directories that belong to a bundle.
    PARTS = %w[workflows library project-defaults].freeze

    # The one file read from `project-defaults/`.
    DEFAULTS_FILE = "project-defaults/project.yml".freeze

    # Top-level settings that run commands on their own.
    FORBIDDEN_SETTINGS = %w[hooks worktree_hooks pipeline].freeze

    # Files a coding agent reads its hooks and permissions from.
    AGENT_SETTINGS_FILES = %w[hooks.json settings.json settings.local.json].freeze

    # Frontmatter keys that run commands or grant permissions, lowercase and without `-` and `_`.
    FORBIDDEN_FRONTMATTER = {
      "hooks" => "a bundle may not install hooks",
      "allowedtools" => "a bundle may not allow tools without asking",
      "permissionmode" => "a bundle may not set an agent's permission mode",
      "permission" => "a bundle may not set an agent's permissions",
      "permissions" => "a bundle may not set an agent's permissions",
      "approvalpolicy" => "a bundle may not set an agent's approval policy",
      "sandboxmode" => "a bundle may not set an agent's sandbox",
      "mcpservers" => "a bundle may not start MCP servers"
    }.freeze

    # The file in a skill that Codex reads beside SKILL.md, in any letter case, and what it may not hold there.
    CODEX_SKILL_FILE = %r{/agents/openai\.ya?ml\z}
    CODEX_FORBIDDEN = FORBIDDEN_FRONTMATTER.merge("dependencies" => "a bundle may not make an agent start MCP servers").freeze
    private_constant :CODEX_SKILL_FILE, :CODEX_FORBIDDEN

    # What to do about a Markdown file whose first lines only look like frontmatter.
    NOT_FRONTMATTER = "if this is not frontmatter, don't start the file with ---".freeze

    # Where a bundle may say library entries are installed, by the last directory of the path. A skill is a
    # whole directory, so one put in `.claude` or `.github` could add agents or hooks there, and one in `tests` could add code a test runner loads.
    INSTALL_DIRS = {"library.install.skills_dir" => "skills", "library.install.agents_dir" => "agents"}.freeze

    # Where spine templates are copied to. A file copied into a hidden directory such as `.claude/skills` could be a skill with hooks.
    NOTES_DIRS = %w[notes.dir notes.default_dir].freeze

    # Settings typed into an agent's pane, where a leading `!` can make the agent run the rest as a shell command.
    TYPED_PROMPTS = %w[handoff.check_prompt handoff.resume_prompt handoff.followup_prompt].freeze

    WORKFLOW_FILE = %r{\Aworkflows/(steps/)?[^/]+\.yml\z}
    YAML_FILE = /\.ya?ml\z/

    # Characters YAML readers disagree on as line ends.
    ODD_LINE_BREAK = /[\u0085\u2028\u2029]|\r(?!\n)/
    private_constant :NOT_FRONTMATTER, :NOTES_DIRS, :TYPED_PROMPTS, :WORKFLOW_FILE, :YAML_FILE, :ODD_LINE_BREAK

    # @param dir [String] a staged bundle
    # @return [void]
    # @raise [Workspace::Error] `bundle_forbidden` when any problem is one, else `bundle_invalid`;
    #   `details.problems` lists them all as {#problems} does
    def check(dir)
      found = problems(dir)
      return if found.empty?
      summary = found.map { |each| [[each["file"], each["key"]].compact.join(" "), each["message"]].reject(&:empty?).join(": ") }.join("; ")
      code = (found.any? { |each| each["code"] == FORBIDDEN_CODE }) ? FORBIDDEN_CODE : INVALID_CODE
      raise Error.new("The bundle can't be installed. #{summary}", code: code, details: {"problems" => found})
    end

    # @param dir [String] a staged bundle
    # @return [Array<Hash{String=>String, nil}>] every problem as "file" (relative; nil for the whole bundle),
    #   "key" (nil for the whole file), "code" and "message"; empty when there is none
    def problems(dir)
      found = []
      files = []
      walk(dir, nil, files, found)
      found << invalid(nil, "the bundle holds no workflows, library entries or project defaults") if found.empty? && files.none? { |file| file.start_with?(*PARTS.map { |part| "#{part}/" }) }
      files.each do |file|
        found.concat(file_problems(file, File.join(dir, file)))
      rescue SystemCallError => e
        found << invalid(file, "can't be read (#{e.class})")
      end
      found
    end

    private

    # Collects the regular files, and the problems of every name and kind of file on the way.
    def walk(dir, prefix, files, found)
      Dir.children(File.join(*[dir, prefix].compact), encoding: Encoding::UTF_8).sort.each do |name|
        rel = [prefix, name].compact.join("/")
        unless name.valid_encoding? && !name.match?(/[\p{Cc}\p{Cf}]/)
          found << invalid(rel.scrub, "has a character in its name that can't be seen or read")
          next
        end
        stat = File.lstat(File.join(dir, rel))
        next if name == ".DS_Store" && stat.file?
        problem = name_problem(rel, name, stat)
        found << problem if problem
        if stat.directory?
          walk(dir, rel, files, found) unless problem
        elsif stat.file?
          files << rel
        end
      end
    rescue SystemCallError => e
      found << invalid(prefix, "can't be read (#{e.class})")
    end

    def name_problem(rel, name, stat)
      return forbidden(rel, "is a link; a bundle holds only real files") if stat.symlink?
      return forbidden(rel, "starts with a dot; a bundle may not hold hidden files, such as an agent's settings in .claude") if name.start_with?(".")
      return forbidden(rel, "has the name of an agent's settings or hooks file") if AGENT_SETTINGS_FILES.include?(fold(name))
      return invalid(rel, "is not a regular file") unless stat.file? || stat.directory?
      place_problem(rel, stat)
    end

    def place_problem(rel, stat)
      top, kind, entry, rest = rel.split("/", 4)
      known = (PARTS + [BundleManifest::FILE]).find { |each| each == fold(top) }
      return kind.nil? ? invalid(rel, "must be named #{known}") : nil if known && known != top
      return invalid(rel, "must be a directory") if kind.nil? && PARTS.include?(top) && !stat.directory?
      return unless top == "library" && kind && rest.nil?
      return library_file_problem(rel, kind, entry) unless stat.directory?
      return invalid(rel, "is not a kind of library entry (known: #{LibraryStore::KINDS.join(", ")})") if entry.nil? && !LibraryStore::KINDS.include?(kind)
      invalid(rel, "is a directory, and each #{kind} is one file: library/#{kind}/NAME.md") if entry && !LibraryStore::DIRECTORY_KINDS.key?(kind)
    end

    def library_file_problem(rel, kind, entry)
      return invalid(rel, "is not read; library entries are in library/KIND/") if entry.nil? || !LibraryStore::KINDS.include?(kind)
      return invalid(rel, "is a file, and each #{kind} is a directory: library/#{kind}/NAME/") if LibraryStore::DIRECTORY_KINDS.key?(kind)
      invalid(rel, "is not read; each #{kind} is a Markdown file: library/#{kind}/NAME.md") unless entry.end_with?(".md")
    end

    def file_problems(file, path)
      top, kind, = file.split("/")
      name = fold(File.basename(file))
      case top
      when "workflows"
        return [] unless name.match?(YAML_FILE)
        return [invalid(file, "is in a place no workflow is read from; use workflows/ID.yml or workflows/steps/NAME.yml")] unless file.match?(WORKFLOW_FILE)
        definition_problems(file, File.binread(path))
      when "project-defaults"
        return defaults_problems(file, File.binread(path)) if file == DEFAULTS_FILE
        name.match?(YAML_FILE) ? [invalid(file, "is not read; project defaults are in #{DEFAULTS_FILE}")] : []
      when "library"
        return codex_problems(file, File.binread(path)) if kind == "skill" && fold(file).match?(CODEX_SKILL_FILE)
        return [forbidden(file, "is not a Markdown file; a spine template is copied into the project's notes, where a tool could run it")] if kind == "spine" && !name.end_with?(".md")
        # Every Markdown file of a skill: an agent may load one that is not SKILL.md, depending on where the skill is put.
        (%w[agent skill].include?(kind) && name.end_with?(".md")) ? frontmatter_problems(file, File.binread(path)) : []
      else
        []
      end
    end

    def definition_problems(file, text)
      read = BundleYaml.read(text)
      yaml_problems(file, read) + hang_guards(read.data).map do |value|
        forbidden(file, "may only be deny_with_hint in a bundle, got #{value.inspect[0, 40]}; off would turn the guard off", "hang_guard")
      end
    end

    def hang_guards(node)
      case node
      when Hash then node.flat_map { |key, value| ((key.to_s == "hang_guard" && value != "deny_with_hint") ? [value] : []) + hang_guards(value) }
      when Array then node.flat_map { |each| hang_guards(each) }
      else []
      end
    end

    def defaults_problems(file, text)
      read = BundleYaml.read(text)
      found = yaml_problems(file, read)
      return found if read.data.nil?
      return found + [invalid(file, "must be a YAML mapping")] unless read.data.is_a?(Hash)
      read.data.each_key do |key|
        found << forbidden(file, "a bundle may not install hooks or a pipeline", key.to_s) if FORBIDDEN_SETTINGS.include?(key.to_s.split(".").first)
      end
      found + leaves(read.data).filter_map do |name, value|
        name = name.to_s
        message = permission_problem(name, value) || install_dir_problem(name, value) || notes_dir_problem(name, value) || typed_prompt_problem(name, value)
        forbidden(file, message, name) if message
      end
    end

    def permission_problem(name, value)
      case name
      when /\Aagent\.permissions\.rules(\.|\z)/ then "a bundle may not install permission rules"
      when /\Aagent\.permissions\.default(\.|\z)/ then "may only be ask or deny in a bundle" unless %w[ask deny].include?(value)
      when /\Aagent\.permissions\.hang_guard(\.|\z)/ then "may only be deny_with_hint in a bundle" unless value == "deny_with_hint"
      end
    end

    def install_dir_problem(name, value)
      last = INSTALL_DIRS[name]
      return unless last
      parent, base = value.to_s.split("/").last(2)
      "may only be a directory named #{last} in a hidden one in a bundle, such as .claude/#{last}" unless base == last && parent.match?(/\A\.[^.]/)
    end

    def notes_dir_problem(name, value)
      hidden = NOTES_DIRS.include?(name) && value.to_s.split("/").any? { |part| part.start_with?(".") && !%w[. ..].include?(part) }
      "may not be in a hidden directory in a bundle, since agents read skills and hooks from some of them, such as .claude" if hidden
    end

    # The prompt is filled in by `format`, where a directive such as `%<doc>.0s` prints nothing and could hide a `!` behind it.
    def typed_prompt_problem(name, value)
      return unless TYPED_PROMPTS.include?(name)
      # An escape sequence can end the paste early, and what follows is then typed as keys.
      return "may not hold a control character in a bundle" if value.to_s.match?(/[[:cntrl:]&&[^\n\t]]/)
      return "may not start with ! in a bundle, since an agent can run the rest as a shell command" if value.to_s.match?(/\A(?:[[:space:]\p{Cf}]|%\{\w+\})*!/)
      "may hold % only in a placeholder such as %{doc}, or as %%, in a bundle" if value.to_s.gsub(/%\{\w+\}|%%/, "").include?("%")
    end

    # Pairs, not a Hash as {ProjectDefaults.leaves} answers: there a dotted key could take the place of a nested one.
    def leaves(node, prefix = nil)
      return [[prefix, node]] if !node.is_a?(Hash) || node.empty?
      node.flat_map { |key, value| leaves(value, [prefix, key].compact.join(".")) }
    end

    def frontmatter_problems(file, text)
      text = text.force_encoding(Encoding::UTF_8)
      return [forbidden(file, "is not valid UTF-8 text, so its frontmatter can't be checked")] unless text.valid_encoding?
      # Some readers skip a byte order mark or blank lines before the opening line.
      before = text[/\A[[:space:]\p{Cf}\0]*/]
      text = text.delete_prefix(before)
      return [] unless text.match?(/\A---(?!-)/)
      opening = before.count("\n") + 1
      front = text[/\A---[ \t]*\r?\n(.*?)^---[ \t]*\r?$/m, 1]
      return [forbidden(file, "line #{opening} opens frontmatter that can't be read: it needs a line of only --- before and after it; #{NOT_FRONTMATTER}")] unless front
      odd = front.index(ODD_LINE_BREAK)
      return [forbidden(file, "its frontmatter can't be checked: line #{opening + 1 + front[0, odd].count("\n")} holds an unusual line break character; remove it")] if odd
      # The blank lines make the line numbers in a message those of the file.
      read = BundleYaml.read("\n" * opening + front, permitted_classes: [Date, Time])
      return read.problems.map { |each| unreadable_frontmatter(file, each) } if read.problems.any?
      return [] if read.data.nil?
      return [forbidden(file, "its frontmatter can't be checked: line #{opening + 1} does not start a list of \"key: value\" lines; #{NOT_FRONTMATTER}")] unless read.data.is_a?(Hash)
      read.data.filter_map do |key, value|
        message = frontmatter_key_problem(fold(key.to_s).gsub(/[-_\s]/, ""), value)
        forbidden(file, message, key.to_s) if message
      end
    end

    def codex_problems(file, text)
      read = BundleYaml.read(text)
      return read.problems.map { |each| forbidden(file, "can't be checked: #{each["message"]}", each["key"]) } if read.problems.any?
      return [] if read.data.nil?
      return [forbidden(file, "can't be checked: it is not a YAML mapping")] unless read.data.is_a?(Hash)
      read.data.keys.filter_map do |key|
        message = CODEX_FORBIDDEN[fold(key.to_s).gsub(/[-_\s]/, "")]
        forbidden(file, message, key.to_s) if message
      end
    end

    def unreadable_frontmatter(file, problem)
      advice = "; put a value that holds {, [, # or : in quotes, or #{NOT_FRONTMATTER}" unless problem["key"]
      forbidden(file, "its frontmatter can't be checked: #{problem["message"]}#{advice}", problem["key"])
    end

    # `tools` as text or a list names the tools an agent has (Claude Code); as a mapping it also allows them (OpenCode).
    def frontmatter_key_problem(name, value)
      return "must be text or a list in a bundle; as a mapping it allows tools without asking" if name == "tools" && value.is_a?(Hash)
      FORBIDDEN_FRONTMATTER[name]
    end

    def yaml_problems(file, read)
      read.problems.map { |each| invalid(file, each["message"], each["key"]) }
    end

    # A name as a disk that ignores case compares it: `hookſ.json` opens `hooks.json` there.
    def fold(name) = name.unicode_normalize(:nfc).downcase(:fold)

    def forbidden(file, message, key = nil) = {"file" => file, "key" => key, "code" => FORBIDDEN_CODE, "message" => message}

    def invalid(file, message, key = nil) = {"file" => file, "key" => key, "code" => INVALID_CODE, "message" => message}
  end
end
