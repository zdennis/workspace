require "shellwords"
require_relative "agent_provider"
require_relative "permission_rules"

module Workspace
  # The one table of config keys: where each lives (project or global file),
  # whether `workspace config set` may write it, its default, how its value is
  # parsed and checked, and the description the docs are generated from.
  #
  # The readers ({DevConfig}, {LockConfig}, {AlertConfig}, {HandoffConfig},
  # {LaunchMode}), `workspace config set/get/unset` and the generated tables in
  # docs/README.config.md (see {ConfigSchemaDocs}) all take their key list,
  # defaults and value checks from here, so they can't disagree. Readers keep
  # their own handling of a bad stored value (warn and use the default, or
  # raise); the schema only says what a valid value is.
  module ConfigSchema
    # Largest accepted `dev.kill_grace`, in seconds.
    MAX_KILL_GRACE = 60

    # Smallest and largest accepted `locks.ps_timeout`, in seconds. Below the
    # minimum, `ps` times out on nearly every call, so liveness checks come
    # back unknown (treated as alive) and a lock queue can stall behind a
    # clearing marker that never gets to show dead.
    MIN_PS_TIMEOUT = 1
    MAX_PS_TIMEOUT = 60

    # Values the `context.source` key accepts.
    CONTEXT_SOURCES = %w[statusline scrape].freeze

    # Values the `agent.permissions.default` key accepts.
    PERMISSION_ACTIONS = %w[ask allow deny].freeze

    # Values the `workflows.turn_stuck` key accepts.
    TURN_STUCK_MODES = %w[ask interrupt].freeze

    # Colors window-tool accepts for `highlight --color`, in the order `focus --color` lists them.
    WINDOW_TOOL_COLORS = %w[red green blue yellow orange purple white cyan magenta random].freeze

    # Values the `launch.headless` key accepts.
    LAUNCH_HEADLESS_VALUES = %w[true false].freeze

    # The layers a key may live in for each `resolve` mode, as the readers consult them today.
    LEGACY_LAYERS = {
      global: [:global].freeze,
      parent: [:project].freeze,
      own_then_parent: [:project, :worktree].freeze,
      own: [:project, :worktree].freeze,
      merge: [:project, :worktree].freeze,
      none: [].freeze
    }.freeze
    private_constant :LEGACY_LAYERS

    # The values a key of that type accepts, when the type is a closed set.
    DEFAULT_CHOICES = {enum: CONTEXT_SOURCES, boolean: %w[true false].freeze}.freeze
    private_constant :DEFAULT_CHOICES

    # One config key.
    #
    # @!attribute name [String] dotted key, e.g. "dev.ready_timeout"
    # @!attribute scope [Symbol] :project or :global, the file the key lives in
    # @!attribute doc [String] one-line description, rendered into the docs
    # @!attribute default [Object, nil] what a reader uses when the key is unset
    # @!attribute restart [Boolean] true when a running session-monitor daemon only reads it at startup
    # @!attribute settable [Boolean] true when `config set/get/unset` accept it
    # @!attribute parser [#call, nil] returns the parsed value or raises ArgumentError/RegexpError
    # @!attribute resolve [Symbol] whose file the readers consult: :parent (the parent project's file, even from a
    #   worktree), :own (the workspace's own file), :own_then_parent (a worktree's own file and never the project's,
    #   where a main checkout reads the project's file), :merge (global, then the workspace's own), :global (the global
    #   file), :layered (the first of the worktree, project and global files, in that order, that holds a value,
    #   limited to the layers in `overridable_in`) or :none (no reader reads it). Defaults to :global for a global
    #   key, else :parent.
    # @!attribute applies [Symbol] when a change takes effect: :next_call, :next_event or :daemon_restart.
    #   Defaults to :daemon_restart for a restart key, else :next_call.
    # @!attribute sensitive [Boolean] true when the value is a command or other text `config show --json` must not print
    # @!attribute type [Symbol] :command, :duration, :percent, :integer, :text, :path, :enum, :regex, :boolean, :rules or :mapping.
    #   A :path value is a file system location a person may have typed with shell escapes, which `config validate` checks for.
    # @!attribute overridable_in [Array<Symbol>] the layers (:global, :project, :worktree) that may hold the key, lowest
    #   precedence first. Defaults from `resolve` to what the readers consult today: :global is [:global], :parent is
    #   [:project], :own_then_parent is [:project, :worktree]; :own and :merge are [:project, :worktree] for information
    #   (their readers are unchanged) and :none is [].
    # @!attribute choices [Array<String>, nil] the accepted values of a closed set; defaults to {CONTEXT_SOURCES} for an
    #   :enum key and "true"/"false" for a :boolean one
    # @!attribute min [Numeric, nil] smallest accepted value, in `unit`
    # @!attribute max [Numeric, nil] largest accepted value, in `unit`
    # @!attribute unit [String, nil] "seconds" for every :duration key
    # @!attribute combine [Symbol, nil] how a :layered key reads when more than one layer sets it: :concat (the lists of
    #   every layer are joined) or :most_restrictive (the strictest value wins, see {PermissionRules.most_restrictive});
    #   nil (the default) means the first layer that sets it wins
    # @!attribute examples [Array<String>] sample values for `config keys` and the docs, for a key whose value format
    #   isn't obvious; empty by default (see {Key#example_values})
    # @!attribute list [Boolean] whether the value is a list of entries, so `config list|add|remove` act on it and
    #   `config set` asks before overwriting it; false by default
    Key = Struct.new(:name, :scope, :doc, :default, :restart, :settable, :parser, :resolve, :applies, :sensitive, :type,
      :overridable_in, :choices, :min, :max, :unit, :examples, :combine, :list, keyword_init: true) do
      def initialize(scope:, restart: nil, resolve: nil, applies: nil, sensitive: false, type: :text,
        overridable_in: nil, choices: nil, unit: nil, examples: nil, list: false, **rest)
        resolve ||= (scope == :global) ? :global : :parent
        applies ||= restart ? :daemon_restart : :next_call
        overridable_in ||= LEGACY_LAYERS.fetch(resolve)
        choices ||= DEFAULT_CHOICES[type]
        unit ||= "seconds" if type == :duration
        examples ||= []
        super
      end

      # @return [Array<String>] sample values: the declared `examples`, else the `choices`, else none
      def example_values = examples.empty? ? Array(choices) : examples

      # @param layer [Symbol, String] :global, :project or :worktree
      # @return [Boolean] whether the key may be set in that layer
      def overridable_in?(layer) = overridable_in.include?(layer.to_sym)

      # @return [Boolean]
      def settable? = settable

      # @return [Boolean] whether the value is a list of entries that `config list|add|remove` act on
      def list? = list

      # @return [Boolean]
      def global? = scope == :global

      # @return [Boolean]
      def restart_required? = restart

      # @param value [Object] a stored or user-supplied value
      # @return [Object] the parsed value; the value itself for a free-text key
      # @raise [ArgumentError, RegexpError] if the value isn't valid for this key
      def parse(value)
        parser ? parser.call(value) : value
      end
    end

    # Counts capturing groups (named and unnamed) in a regex source by
    # walking it character by character, skipping escaped characters and
    # character-class bodies (`[(]` isn't a group), and recognizing named
    # groups (`(?<name>`, `(?'name'`) while excluding lookaround
    # (`(?=`, `(?!`, `(?<=`, `(?<!`) and non-capturing groups (`(?:`).
    # Good enough for validating a config value; not a full regex parser.
    #
    # @param pattern [String] regex source
    # @return [Integer]
    def self.capture_group_count(pattern)
      count = 0
      in_class = false
      i = 0
      chars = pattern.chars
      while i < chars.size
        c = chars[i]
        if c == "\\"
          i += 2
          next
        end
        if in_class
          in_class = false if c == "]"
          i += 1
          next
        end
        case c
        when "["
          in_class = true
        when "("
          if chars[i + 1] == "?"
            nxt = chars[i + 2]
            if nxt == "<" && !["=", "!"].include?(chars[i + 3])
              count += 1 # named group (?<name>...)
            elsif nxt == "'"
              count += 1 # named group (?'name'...)
            end
            # else: non-capturing (?:...) or lookaround (?=/?!/?<=/?<!), not counted
          else
            count += 1 # unnamed capturing group
          end
        end
        i += 1
      end
      count
    end

    DURATION = ->(value) { Duration.parse(value) }
    POSITIVE_DURATION = ->(value) { Duration.parse_positive(value) }
    # A duration where `off` and a zero both mean "none": nil.
    OPTIONAL_DURATION = lambda do |value|
      # An unquoted `off` in a hand-edited YAML file is the boolean false.
      return nil if value == false || value.to_s.strip.casecmp?("off")
      seconds = Duration.parse(value)
      seconds.zero? ? nil : seconds
    end
    # The shortest `workflows.downtime_after`: twice the 15s daemon tick, so a slow tick is not read as downtime.
    MIN_DOWNTIME_AFTER = 30
    # A duration of at least 30 seconds; `off` and a zero are refused.
    DOWNTIME_AFTER = lambda do |value|
      raise ArgumentError, "expected a duration of at least #{MIN_DOWNTIME_AFTER}s; off is not allowed" if value == false || value.to_s.strip.casecmp?("off")
      seconds = Duration.parse(value)
      raise ArgumentError, "expected a duration of at least #{MIN_DOWNTIME_AFTER}s, got #{value.inspect}" if seconds < MIN_DOWNTIME_AFTER
      seconds
    end
    private_constant :DURATION, :POSITIVE_DURATION, :OPTIONAL_DURATION, :DOWNTIME_AFTER

    COMMAND = lambda do |value|
      command = value.to_s.strip
      raise ArgumentError, "must not be blank" if command.empty?
      command
    end
    private_constant :COMMAND

    PROMPT = lambda do |value|
      text = value.to_s
      raise ArgumentError, "must not be blank" if text.strip.empty?
      text
    end
    private_constant :PROMPT

    # The save-state prompt `handoff check` sends when it names a doc. `%{usage}`,
    # `%{doc}` and `%{new_cmd}` are filled in by the command.
    HANDOFF_CHECK_PROMPT = <<~PROMPT.strip.freeze
      %{usage} Update %{doc} now with
      everything needed to continue this work: current state, next steps, and the
      process/workflow for picking it back up in a fresh session (a "Start here" section
      with a single paste-able prompt). Commit it if appropriate. Then run this exact
      command yourself: %{new_cmd}
    PROMPT

    # The prompt `handoff new` resumes a fresh conversation with. `%{doc}` is the doc's path.
    HANDOFF_RESUME_PROMPT = <<~PROMPT.strip.freeze
      Read %{doc} and follow its "Start here" instructions. Act strictly
      as an orchestrator: delegate the actual work to sub-agents rather than doing it
      yourself.
    PROMPT

    # The follow-up `handoff check` sends when the agent has not acted on the save-state prompt.
    # `%{new_cmd}` is the command that starts the fresh conversation.
    HANDOFF_FOLLOWUP_PROMPT = <<~PROMPT.strip.freeze
      Are you handing off to a fresh conversation? If so, once your state is saved, run this
      exact command: %{new_cmd}
      If you have already run it, do nothing. If it was refused or you can't do it, say why
      and stop.
    PROMPT

    ABSOLUTE_PATH = lambda do |value|
      path = value.to_s
      raise ArgumentError, "must not be blank" if path.strip.empty?
      raise ArgumentError, "has leading or trailing whitespace; remove it" unless path == path.strip
      raise ArgumentError, "must not contain a newline or other control character" if path.match?(/[[:cntrl:]]/)
      raise ArgumentError, "must be an absolute path starting with \"/\"; a literal \"~\" is not expanded, so write out the home directory" unless path.start_with?("/")
      path
    end
    private_constant :ABSOLUTE_PATH

    # Placeholders `notes.default_dir` fills in for each workspace.
    NOTES_PLACEHOLDERS = %w[workspace branch].freeze

    NOTES_DEFAULT_DIR = lambda do |value|
      path = value.to_s
      raise ArgumentError, "must not be blank" if path.strip.empty?
      raise ArgumentError, "has leading or trailing whitespace; remove it" unless path == path.strip
      raise ArgumentError, "must not contain a newline or other control character" if path.match?(/[[:cntrl:]]/)
      raise ArgumentError, "has an unbalanced brace; write placeholders as {workspace} or {branch}" if path.count("{") != path.count("}") || path.gsub(/\{[^{}]*\}/, "").match?(/[{}]/)
      raise ArgumentError, "must name a directory for notes, not the worktree root, the home directory or \"/\"" if %w[. ./ ~/ /].include?(path)
      unknown = path.scan(/{([^{}]*)}/).flatten.reject { |name| NOTES_PLACEHOLDERS.include?(name) }
      raise ArgumentError, "has an unknown placeholder {#{unknown.first}}; use {workspace} or {branch}" if unknown.any?
      if path.start_with?("~") && !path.start_with?("~/")
        raise ArgumentError, "must start with \"~/\" to mean the home directory; \"~user\" and a bare \"~\" are not expanded"
      end
      if !path.start_with?("/", "~/") && path.split("/").include?("..")
        raise ArgumentError, "a path relative to the worktree must not contain \"..\"; use an absolute path to leave the worktree"
      end
      path
    end
    private_constant :NOTES_DEFAULT_DIR

    # `library.install.skills_dir` and `agents_dir`: a directory in the checkout.
    INSTALL_DIR = lambda do |value|
      path = value.to_s
      raise ArgumentError, "must not be blank" if path.strip.empty?
      raise ArgumentError, "has leading or trailing whitespace; remove it" unless path == path.strip
      raise ArgumentError, "must not contain a newline or other control character" if path.match?(/[[:cntrl:]]/)
      raise ArgumentError, "must be a path relative to the checkout, such as .agents/skills; use library.install.user_*_dir for a directory outside it" if path.start_with?("/", "~")
      parts = path.split("/").reject { |part| part.empty? || part == "." }
      raise ArgumentError, "must name a directory inside the checkout, not its root" if parts.empty?
      raise ArgumentError, "must not contain \"..\"; it would leave the checkout" if parts.include?("..")
      raise ArgumentError, "must not be inside .git" if parts.any? { |part| part.casecmp?(".git") }
      raise ArgumentError, "must not contain * ? [ ] or \\, which git reads as a pattern in info/exclude" if path.match?(/[*?\[\]\\]/)
      parts.join("/")
    end
    private_constant :INSTALL_DIR

    # `library.install.user_skills_dir` and `user_agents_dir`: an absolute directory or one under `~/`.
    USER_INSTALL_DIR = lambda do |value|
      path = value.to_s
      raise ArgumentError, "must not be blank" if path.strip.empty?
      raise ArgumentError, "has leading or trailing whitespace; remove it" unless path == path.strip
      raise ArgumentError, "must not contain a newline or other control character" if path.match?(/[[:cntrl:]]/)
      raise ArgumentError, "must be absolute or start with \"~/\"; \"~user\" and relative paths are not expanded" unless path.start_with?("/", "~/")
      raise ArgumentError, "must not contain \"..\"" if path.split("/").include?("..")
      parts = path.split("/").reject { |part| part.empty? || part == "." }
      raise ArgumentError, "must name a directory, not the home directory or \"/\"" if parts.empty? || parts == ["~"]
      (path.start_with?("/") ? "/" : "") + parts.join("/")
    end
    private_constant :USER_INSTALL_DIR

    # `project.defaults_dir`: the directory of per-repository project defaults, absolute or under `~/`.
    PROJECT_DEFAULTS_DIR = lambda do |value|
      path = value.to_s
      raise ArgumentError, "must not be blank" if path.strip.empty?
      raise ArgumentError, "has leading or trailing whitespace; remove it" unless path == path.strip
      raise ArgumentError, "must not contain a newline or other control character" if path.match?(/[[:cntrl:]]/)
      raise ArgumentError, "must be absolute or start with \"~/\"; \"~user\" and relative paths are not expanded" unless path.start_with?("/", "~/")
      raise ArgumentError, "must not contain \"..\"" if path.split("/").include?("..")
      parts = path.split("/").reject { |part| part.empty? || part == "." }
      raise ArgumentError, "must name a directory, not the home directory or \"/\"" if parts.empty? || parts == ["~"]
      (path.start_with?("/") ? "/" : "") + parts.join("/")
    end
    private_constant :PROJECT_DEFAULTS_DIR

    # Smallest `events.rotate_size`, in bytes: below it a daemon would rotate away lines a follower has yet to read.
    MIN_EVENTS_ROTATE_SIZE = 64 * 1024

    EVENTS_ROTATE_SIZE = ->(value) { ByteSize.parse_at_least(value, min: MIN_EVENTS_ROTATE_SIZE) }
    private_constant :EVENTS_ROTATE_SIZE

    # Smallest `event_log.compact_threshold`, in bytes: below it the log would compact on almost every burst of events.
    MIN_EVENT_LOG_COMPACT_THRESHOLD = 16 * 1024

    # A size of at least 16KB; `off`, a YAML false and a zero all mean "never compact": nil.
    EVENT_LOG_COMPACT_THRESHOLD = lambda do |value|
      return nil if value == false || value.to_s.strip.casecmp?("off")
      return nil if value.to_s.strip.match?(/\A0+\z/)
      ByteSize.parse_at_least(value, min: MIN_EVENT_LOG_COMPACT_THRESHOLD)
    end
    private_constant :EVENT_LOG_COMPACT_THRESHOLD

    PERCENT = lambda do |value|
      pct = Integer(value)
      raise ArgumentError, "must be between 1 and 100" unless pct.between?(1, 100)
      pct
    rescue ArgumentError, TypeError
      raise ArgumentError, "must be an integer between 1 and 100"
    end
    private_constant :PERCENT

    NON_NEGATIVE_INTEGER = lambda do |value|
      text = value.to_s.strip
      raise ArgumentError, "must be an integer of 0 or more" unless text.match?(/\A[0-9]+\z/)
      number = Integer(text, 10)
      raise ArgumentError, "must be an integer of 0 or more" if number.negative?
      number
    rescue ArgumentError, TypeError
      raise ArgumentError, "must be an integer of 0 or more"
    end
    private_constant :NON_NEGATIVE_INTEGER

    POSITIVE_INTEGER = lambda do |value|
      number = NON_NEGATIVE_INTEGER.call(value)
      raise ArgumentError, "must be an integer of 1 or more" if number.zero?
      number
    rescue ArgumentError
      raise ArgumentError, "must be an integer of 1 or more"
    end
    private_constant :POSITIVE_INTEGER

    AGENT_KIND = lambda do |value|
      choices = AgentProvider.all.map(&:key)
      raise ArgumentError, "must be one of #{choices.join(", ")}" unless choices.include?(value)
      value
    end
    private_constant :AGENT_KIND

    PERMISSION_DEFAULT = lambda do |value|
      raise ArgumentError, "must be ask, allow or deny" unless PERMISSION_ACTIONS.include?(value)
      value
    end
    private_constant :PERMISSION_DEFAULT

    HANG_GUARD = lambda do |value|
      value = "off" if value == false
      raise ArgumentError, "must be one of #{PermissionRules::HANG_GUARD_MODES.join(", ")}" unless PermissionRules::HANG_GUARD_MODES.include?(value)
      value
    end
    private_constant :HANG_GUARD

    TURN_STUCK = lambda do |value|
      raise ArgumentError, "must be one of #{TURN_STUCK_MODES.join(", ")}" unless TURN_STUCK_MODES.include?(value)
      value
    end
    private_constant :TURN_STUCK

    PERMISSION_RULES = lambda do |value|
      PermissionRules.parse(value, label: "agent.permissions.rules")
    end
    private_constant :PERMISSION_RULES

    CONTEXT_SOURCE = lambda do |value|
      raise ArgumentError, "must be \"statusline\" or \"scrape\"" unless CONTEXT_SOURCES.include?(value)
      value
    end
    private_constant :CONTEXT_SOURCE

    ONE_GROUP_REGEX = lambda do |value|
      Regexp.new(value)
      raise ArgumentError, "must have exactly one capture group" unless capture_group_count(value) == 1
      value
    end
    private_constant :ONE_GROUP_REGEX

    HEADLESS = lambda do |value|
      return value if LAUNCH_HEADLESS_VALUES.include?(value.to_s)
      raise ArgumentError, "must be \"true\" or \"false\""
    end
    private_constant :HEADLESS

    BOOLEAN = lambda do |value|
      return value.to_s if %w[true false].include?(value.to_s)
      raise ArgumentError, "must be \"true\" or \"false\""
    end
    private_constant :BOOLEAN

    SPINE_TEMPLATE = lambda do |value|
      return value if value.is_a?(String) && value.match?(IdPatterns::LIBRARY_NAME)
      raise ArgumentError, "must be a spine template name: lowercase letters, digits and hyphens"
    end
    private_constant :SPINE_TEMPLATE

    TMUXINATOR_TEMPLATE = lambda do |value|
      return value if value.is_a?(String) && value.match?(IdPatterns::LIBRARY_NAME)
      raise ArgumentError, "must be a tmuxinator template name: lowercase letters, digits and hyphens"
    end
    private_constant :TMUXINATOR_TEMPLATE

    # The kinds of start reference that `workflows.by_ref.<kind>` can pick a workflow for.
    WORKFLOW_REF_KINDS = %w[jira github_pr github_issue branch prompt].freeze

    WORKFLOW_ID = lambda do |value|
      return value if value.is_a?(String) && IdPatterns::WORKFLOW_ID.match?(value)
      raise ArgumentError, "must be a workflow id: #{IdPatterns::WORKFLOW_ID_RULE}"
    end
    private_constant :WORKFLOW_ID

    WORKFLOW_REF_LABELS = {"jira" => "a Jira ticket", "github_pr" => "a GitHub pull request", "github_issue" => "a GitHub issue", "branch" => "a branch name", "prompt" => "`--prompt` text"}.freeze
    private_constant :WORKFLOW_REF_LABELS

    # The instruction packs every composed set of instructions starts with, unless `workflows.defaults.include` names others.
    DEFAULT_PACKS = %w[binding orchestrator commits].freeze

    PACK_LIST = lambda do |value|
      names = value.is_a?(Array) ? value : value.to_s.split(/[\s,]+/).reject(&:empty?)
      unless names.any? && names.all? { |name| name.is_a?(String) && name.match?(%r{\A(?:play/)?[a-z0-9][a-z0-9-]*\z}) }
        raise ArgumentError, "must be one or more pack names separated by commas, e.g. \"binding, commits\""
      end
      names
    end
    private_constant :PACK_LIST

    # A `*.sources` list: directories of definitions or entries to install from, where `noun` names what
    # an entry is in the error. Checks the shape of each entry only (the meaning of an entry is
    # `WorkflowSource`'s, which the workflow and library source readers share): a `https://github.com/` URL, an `owner/repo/path` shorthand (three or more
    # segments, so a bare `owner/repo` and a relative path such as `sub/dir` are refused), or an
    # absolute or `~/` local path.
    SOURCE_LIST = lambda do |noun|
      lambda do |value|
        entries = value.is_a?(Array) ? value : value.to_s.split(/[\n,]+/)
        entries = entries.map { |entry| entry.is_a?(String) ? entry.strip : entry }.reject { |entry| entry.is_a?(String) && entry.empty? }
        entries.each do |entry|
          ok = entry.is_a?(String) && (
            entry.match?(%r{\Ahttps://github\.com/\S+\z}) ||
            entry.match?(%r{\A(?:/|~/)\S+\z}) ||
            entry.match?(%r{\A[^/~.\s][^/\s]*(?:/[^/\s]+){2,}\z})
          )
          raise ArgumentError, "#{entry.inspect} is not a #{noun} source: use a https://github.com/ URL, owner/repo/path, or an absolute or ~/ path" unless ok
        end
        entries
      end
    end
    private_constant :SOURCE_LIST

    # `workflows.sources`: directories of workflow definitions to install from.
    WORKFLOW_SOURCES = SOURCE_LIST.call("workflow")
    private_constant :WORKFLOW_SOURCES

    # `library.sources`: directories of library entries to install from; same accepted forms.
    LIBRARY_SOURCES = SOURCE_LIST.call("library")
    private_constant :LIBRARY_SOURCES

    # `start.copy_files`: files copied from the main checkout into a new worktree at `start`.
    # Stricter than INSTALL_DIR: a trailing `/` names a directory, not a file, and the copy
    # step needs one unambiguous relative path per entry.
    COPY_FILES = lambda do |value|
      entries = (value.is_a?(Array) ? value : value.to_s.split(",")).map { |entry| entry.to_s.strip }
      raise ArgumentError, "must not be blank" if entries.empty?
      raise ArgumentError, "must not have an empty entry; separate file paths with commas, e.g. \".env,config/database.yml\"" if entries.include?("")
      paths = entries.map { |entry| entry.delete_prefix("./") }
      paths.each do |path|
        raise ArgumentError, "must name files relative to the checkout, such as .env or config/database.yml; #{path.inspect} is not one" if path.empty? || path.start_with?("/", "~")
        raise ArgumentError, "must not contain a newline or other control character" if path.match?(/[[:cntrl:]]/)
        raise ArgumentError, "#{path.inspect} must not contain * ? [ ] or \\; each entry names one file" if path.match?(/[*?\[\]\\]/)
        raise ArgumentError, "#{path.inspect} must not end with \"/\"; each entry names one file, not a directory" if path.end_with?("/")
        parts = path.split("/")
        raise ArgumentError, "#{path.inspect} must not contain \"..\"; it would leave the checkout" if parts.include?("..")
        raise ArgumentError, "#{path.inspect} must not be or be inside .git" if parts.any? { |part| part.casecmp?(".git") }
        raise ArgumentError, "#{path.inspect} must be one plain file path; drop any \".\" or \"//\" part" if parts.include?(".") || parts.include?("")
      end
      paths.uniq
    end
    private_constant :COPY_FILES

    # The steps `focus.chain` may name, which keeps out `close`, `quit`, `pick`, `watch`, `wait`, `pip` and `record`.
    FOCUS_CHAIN_COMMANDS = %w[focus center dim highlight flash shake snap maximize].freeze

    # Steps that run in the background, so nothing can follow them.
    FOCUS_CHAIN_OVERLAYS = %w[dim highlight].freeze

    # Steps that take only `--options`, no positional arguments.
    FOCUS_CHAIN_NO_POSITIONALS = %w[center dim highlight flash maximize].freeze

    # What `focus` sets itself or what makes window-tool do nothing, so a step may not carry it.
    FOCUS_CHAIN_FORBIDDEN = /\A(?:id=|title=|--(?:app|json|exact|first|verbose|keep-going|help)(?:=|\z)|-h\z)/

    # The `focus.chain` default: a bare `focus`, with no extra window-tool steps.
    DEFAULT_FOCUS_CHAIN = "focus"

    # The `focus.detached_wait` default: how long a background chain step is watched.
    DEFAULT_FOCUS_DETACHED_WAIT = 0.25

    FOCUS_CHAIN = lambda do |value|
      unless value.is_a?(String) || value.is_a?(Array)
        raise ArgumentError, "must be window-tool steps joined by +, e.g. \"#{DEFAULT_FOCUS_CHAIN}\""
      end
      if value.is_a?(Array) && !value.all? { |item| item.is_a?(String) || item.is_a?(Numeric) }
        raise ArgumentError, "a list must hold only strings and numbers"
      end
      tokens = value.is_a?(Array) ? value.map(&:to_s) : [value]
      raise ArgumentError, "must not contain a control character" if tokens.any? { |text| text.match?(/[[:cntrl:]]/) }
      tokens = Shellwords.split(value) if value.is_a?(String)
      raise ArgumentError, "must not be blank" if tokens.empty?
      if tokens.first == "+" || tokens.last == "+" || tokens.each_cons(2).any? { |a, b| a == "+" && b == "+" }
        raise ArgumentError, "must not start or end with + or hold two + in a row"
      end
      steps = tokens.chunk_while { |a, b| a != "+" && b != "+" }.reject { |part| part == ["+"] }
      raise ArgumentError, "the first step must be a bare `focus`" unless steps.first == ["focus"]
      steps.each_with_index do |step, index|
        name = step.first
        unless FOCUS_CHAIN_COMMANDS.include?(name)
          raise ArgumentError, "unknown step #{name.inspect}; steps are #{FOCUS_CHAIN_COMMANDS.join(", ")}"
        end
        if FOCUS_CHAIN_OVERLAYS.include?(name) && index != steps.size - 1
          raise ArgumentError, "`#{name}` runs in the background, so nothing can follow it; put it last"
        end
        bad = step.drop(1).find { |token| token.match?(FOCUS_CHAIN_FORBIDDEN) }
        raise ArgumentError, "#{bad.inspect} is set by focus itself or does nothing here; remove it" if bad
        if FOCUS_CHAIN_NO_POSITIONALS.include?(name) && step[1] && !step[1].start_with?("--")
          raise ArgumentError, "`#{name}` takes no positional arguments; got #{step[1].inspect}"
        end
        step.each_with_index do |token, at|
          color = if token == "--color"
            step[at + 1].to_s
          elsif token.start_with?("--color=")
            token.delete_prefix("--color=")
          end
          next if color.nil? || WINDOW_TOOL_COLORS.include?(color.downcase)
          raise ArgumentError, "unknown --color #{color.inspect}; colors are #{WINDOW_TOOL_COLORS.join(", ")}"
        end
      end
      tokens.map { |token| token.match?(%r{\A[A-Za-z0-9_\-.,:+/@=]+\z}) ? token : Shellwords.escape(token) }.join(" ")
    end
    private_constant :FOCUS_CHAIN

    WORKFLOW_ALERT_EVENTS = %w[gate failed stalled finished unreadable_run].freeze

    WORKFLOW_ALERTS = lambda do |value|
      names = value.is_a?(Array) ? value : value.to_s.split(/[\s,]+/).reject(&:empty?)
      unless names.any? && names.all? { |name| name.is_a?(String) && WORKFLOW_ALERT_EVENTS.include?(name) }
        raise ArgumentError, "must be one or more of #{WORKFLOW_ALERT_EVENTS.join(", ")} separated by commas"
      end
      names.uniq
    end
    private_constant :WORKFLOW_ALERTS

    # `commands.test_files`: globs, relative to the checkout, naming the files that count as tests.
    GLOB_LIST = lambda do |value|
      globs = value.is_a?(Array) ? value : value.to_s.split(/\s+/).reject(&:empty?)
      raise ArgumentError, "must be one or more globs separated by spaces, e.g. \"spec/**/*_spec.rb test/*_test.rb\"" if globs.empty?
      globs.map do |glob|
        raise ArgumentError, "each glob must be a string" unless glob.is_a?(String)
        glob = glob.strip.delete_prefix("./")
        raise ArgumentError, "must not have an empty glob" if glob.empty?
        raise ArgumentError, "must not contain a control character" if glob.match?(/[[:cntrl:]]/)
        raise ArgumentError, "#{glob.inspect} must be relative to the checkout, not start with / or ~" if glob.start_with?("/", "~")
        raise ArgumentError, "#{glob.inspect} must not contain \"..\"; it would leave the checkout" if glob.split("/").include?("..")
        glob
      end
    end
    private_constant :GLOB_LIST

    # Every key, settable ones first in the order `config set` lists them,
    # then keys that are documented but edited by hand.
    KEYS = [
      # dev.up/ready and the timeouts run in the caller's checkout: an old branch may need its own start, probe or wait.
      Key.new(name: "dev.up", scope: :project, resolve: :layered, overridable_in: [:project, :worktree], type: :command, sensitive: true, settable: true, examples: ["./bin/dev"], doc: "Command that starts the project's dev environment"),
      Key.new(name: "dev.ready", scope: :project, resolve: :layered, overridable_in: [:project, :worktree], type: :command, sensitive: true, settable: true, examples: ["curl -sf http://localhost:3000/up"], doc: "Readiness probe for the dev environment"),
      # dev.stop_timeout/kill_grace stop the one shared holder from any checkout, so there is one value per lock: project only.
      Key.new(name: "dev.stop_timeout", scope: :project, type: :duration, settable: true, examples: ["20s", "1m"], default: 20, parser: DURATION,
        doc: "Grace period before force-stopping the dev environment, e.g. `20s` or `20`"),
      # How long this caller waits, so a worktree may differ.
      Key.new(name: "dev.startup_timeout", scope: :project, resolve: :layered, overridable_in: [:project, :worktree], type: :duration, settable: true, examples: ["30s", "1m"], default: 30, parser: POSITIVE_DURATION,
        doc: "How long `dev up` waits for the wrapper to take a free lock, e.g. `30s` (default `30s`)"),
      Key.new(name: "dev.ready_timeout", scope: :project, resolve: :layered, overridable_in: [:project, :worktree], type: :duration, settable: true, examples: ["2m", "90s"], default: 120, parser: POSITIVE_DURATION,
        doc: "How long `dev up` waits for the `dev.ready` check to pass, e.g. `2m` (default `120s`)"),
      Key.new(name: "dev.kill_grace", scope: :project, type: :duration, settable: true, examples: ["2s", "10s"], default: 2, max: MAX_KILL_GRACE,
        parser: ->(value) { Duration.parse_capped(value, max: MAX_KILL_GRACE) },
        doc: "How long `lock clear devenv`, `dev down` and `dev up --force` wait for a SIGKILLed dev environment's process group to disappear before keeping its lock (default `2s`, capped at `60s`)"),
      # dev.release_on_session_end/instructions are personal preferences; a global default is useful.
      Key.new(name: "dev.release_on_session_end", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :boolean, settable: true, default: true, parser: BOOLEAN,
        doc: "`true` or `false`: whether the dev environment a coding agent started with `dev up` is stopped when that agent's session ends (default `true`). A `/clear` never stops it. `false` leaves it running until `dev down`"),
      Key.new(name: "dev.instructions", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :boolean, settable: true, default: true, parser: BOOLEAN,
        doc: "`true` or `false`: whether `start` and `launch` send the agent the built-in `dev` pack (queue for the shared dev environment before testing, release it when done) when the project sets `dev.up` (default `true`); `--no-packs` skips it for one run. A workflow step that declares `uses: [devenv]` never gets it"),
      # locks.* are read once per shared lock store (one per git common dir, shared by all worktrees): project only.
      Key.new(name: "locks.idle_grace", scope: :project, type: :duration, settable: true, examples: ["5m", "10m"], default: 300, parser: POSITIVE_DURATION,
        doc: "How long an idle agent keeps a lock before the first waiter may take it over (default `5m`; see [`workspace lock`](README.lock.md))"),
      Key.new(name: "locks.ps_timeout", scope: :project, type: :duration, settable: true, examples: ["5s", "10s"], default: 5, restart: true, min: MIN_PS_TIMEOUT, max: MAX_PS_TIMEOUT,
        parser: ->(value) { Duration.parse_ranged(value, min: MIN_PS_TIMEOUT, max: MAX_PS_TIMEOUT) },
        doc: "How long to wait for `ps` when reading the process table for lock/session checks, before giving up (default `5s`, must be between `1s` and `60s`)"),
      Key.new(name: "locks.reap_interval", scope: :project, type: :duration, settable: true, examples: ["30s", "1m"], default: 30, restart: true, parser: POSITIVE_DURATION,
        doc: "How often the session-monitor daemon sweeps for stale lock holders and waiters (default `30s`)"),
      # alerts, agentd and handoff are per-person habits for a per-workspace daemon; a machine-wide default is the common case.
      Key.new(name: "alerts.notify", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :command, sensitive: true, settable: true, examples: ["say 'agent needs you'"], restart: true, parser: COMMAND,
        doc: "Command the session-monitor daemon runs when an agent pane starts waiting on a person or stays idle past `alerts.idle_after` (unset: no alerts; see [`workspace sessions`](README.sessions.md#alerts)). It also runs for the workflow events named in `alerts.workflow`, with `WORKSPACE_ALERT=workflow` and none of the pane variables (`WORKSPACE_ALERT_PANE`, `_PANE_ID`, `_KIND`, `_SECONDS`, `_MESSAGE`): a script that treats every alert but `waiting` as idle must check for it"),
      Key.new(name: "alerts.workflow", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :text, settable: true, examples: ["gate,failed,stalled,finished", "gate"], parser: WORKFLOW_ALERTS,
        doc: "Workflow events `alerts.notify` also runs for, as names separated by commas: `gate` (a step waits for you), `failed` (a step or its check failed, its token budget held the run, an agent stopped for input, or a review stopped the run), `stalled` (the sweep found a stall, or a step's line could not be typed and will not be retried), `finished` (the run completed) and `unreadable_run` (the sweep found a run file it can't read; this one is read from the global layer only). Unset: none. Read each time, so no restart; see [`workspace workflow`](README.workflow.md#alerts)"),
      Key.new(name: "alerts.idle_after", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :duration, settable: true, examples: ["10m", "30m"], default: 600, restart: true, parser: POSITIVE_DURATION,
        doc: "How long an agent pane may sit idle before `alerts.notify` runs (default `10m`)"),
      Key.new(name: "agentd.poll_interval", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :duration, settable: true, examples: ["10s", "30s"], default: 10, restart: true, parser: POSITIVE_DURATION,
        doc: "How often the session-monitor daemon scans panes for agent state, alerts and stale locks (default `10s`)"),
      Key.new(name: "handoff.threshold", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :percent, settable: true, examples: ["11", "20"], default: 11, min: 1, max: 100, parser: PERCENT,
        doc: "Context-usage percent, 1 to 100, that triggers a handoff in [`workspace handoff check`](README.handoff.md) (default `11`)"),
      Key.new(name: "handoff.check_prompt", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], settable: true, default: HANDOFF_CHECK_PROMPT, parser: PROMPT,
        doc: "Overrides the built-in save-state prompt `handoff check` sends when it names a doc (the default is that text); must not be blank (see [`workspace handoff`](README.handoff.md))"),
      Key.new(name: "handoff.resume_prompt", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], settable: true, default: HANDOFF_RESUME_PROMPT, parser: PROMPT,
        doc: "Overrides the built-in resume prompt `handoff new` sends (the default is that text); must not be blank (see [`workspace handoff`](README.handoff.md))"),
      Key.new(name: "handoff.auto", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :boolean, settable: true, default: false, parser: BOOLEAN,
        doc: "`true` or `false`: whether `start` and `launch` send a Claude Code agent the built-in `handoff` pack, which makes it run [`workspace handoff check`](README.handoff.md) after every task and hand off to a fresh conversation itself (default `false`); `--handoff` and `--no-handoff` override it for one run"),
      Key.new(name: "handoff.followup_interval", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :duration, settable: true, examples: ["30s", "1m"], default: 30, parser: POSITIVE_DURATION,
        doc: "How long a Claude Code pane must stay quiet after [`workspace handoff check`](README.handoff.md) before it sends a follow-up asking whether the agent is handing off, in seconds or with an `s`, `m` or `h` suffix (default `30`)"),
      Key.new(name: "handoff.followup_max", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :integer, settable: true, examples: ["0", "10"], default: 10, min: 0, parser: NON_NEGATIVE_INTEGER,
        doc: "Most follow-ups [`workspace handoff check`](README.handoff.md) sends one pane, an integer of 0 or more; `0` turns follow-ups off (default `10`)"),
      Key.new(name: "handoff.followup_prompt", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], settable: true, default: HANDOFF_FOLLOWUP_PROMPT, parser: PROMPT,
        doc: "Overrides the built-in follow-up prompt, whose only placeholder is `%{new_cmd}`, the handoff command (the default is that text); must not be blank (see [`workspace handoff`](README.handoff.md))"),
      # commands.* are repo-specific (no global value makes sense); a branch may change the command.
      Key.new(name: "commands.test", scope: :project, resolve: :layered, overridable_in: [:project, :worktree], type: :command, sensitive: true, settable: true, examples: ["bundle exec rspec"], parser: COMMAND,
        doc: "Command that runs the project's tests, e.g. `bundle exec rspec`; [`workspace instructions compose`](README.instructions.md) names it in the `commits` pack"),
      Key.new(name: "commands.lint", scope: :project, resolve: :layered, overridable_in: [:project, :worktree], type: :command, sensitive: true, settable: true, examples: ["bundle exec standardrb lib/ spec/"], parser: COMMAND,
        doc: "Command that lints the project, e.g. `bundle exec standardrb lib/ spec/`; named in the `commits` pack beside `commands.test`"),
      Key.new(name: "commands.test_files", scope: :project, resolve: :layered, overridable_in: [:project, :worktree], type: :text, settable: true, list: true, examples: ["spec/**/*_spec.rb test/*_test.rb"], parser: GLOB_LIST,
        doc: "Globs, relative to the checkout and separated by spaces (or a YAML list), naming the files that count as tests, e.g. `spec/**/*_spec.rb test/*_test.rb`; they feed `{{changed.tests}}` in a workflow step's [`require: exec`](README.workflow.md#required-proofs) proof; unset: `{{changed.tests}}` is unproven and no test files are named"),
      # start.copy_files is repo-specific (the gitignored files a worktree needs from the main checkout); read at
      # worktree-creation time only, so a worktree layer is meaningless and not read.
      Key.new(name: "start.copy_files", scope: :project, resolve: :layered, overridable_in: [:global, :project], type: :text, settable: true, list: true, examples: [".env", ".env,config/database.yml"], parser: COPY_FILES,
        doc: "Files `start` copies from the main checkout into a worktree, at the same relative path, as a comma-separated list such as `.env,config/database.yml` (unset: nothing is copied). A file already in the worktree is never overwritten — a re-run of `start` tops up missing files without touching branch-local edits — and the file's mode is kept, so a 0600 `.env` stays 0600. `dev up` copies nothing itself. To refresh a copy, delete the file in the worktree and re-run `start`. `workspace add` does not copy (see [`start`](README.start.md#copy-files))"),
      # notes.dir is one checkout's identity: its own file only, never inherited.
      Key.new(name: "notes.dir", scope: :project, overridable_in: [:project, :worktree], type: :path, settable: true, examples: ["/Users/me/notes/api-fix"], parser: ABSOLUTE_PATH, resolve: :own_then_parent,
        doc: "Directory where one workspace's notes are kept, as an absolute path; other tools read it to know where to store notes. A worktree reads only its own value (set it with `--name`), never the project's; the main checkout reads the project's (unset: the directory `notes.default_dir` gives it). A new worktree is given the main checkout's notes directory plus its branch (unless `notes.default_dir` is set) and keeps that value"),
      # notes.default_dir is a machine-wide rule such as ~/notes/{workspace}; a worktree's own place is notes.dir.
      Key.new(name: "notes.default_dir", scope: :project, resolve: :layered, overridable_in: [:global, :project], type: :path, settable: true, examples: ["~/notes/{workspace}", "tmp/workspace-notes"], parser: NOTES_DEFAULT_DIR,
        doc: "The rule that gives each workspace its notes directory when it has no `notes.dir`: an absolute path, `~/…`, or a path relative to the worktree with no `..`; `{workspace}` and `{branch}` are filled in per workspace, so give an outside-the-repo path one or the other (unset: a worktree gets the main checkout's notes directory plus its branch; the main checkout gets its `notes.dir`, else `tmp/workspace-notes`)"),
      # library.install.* choose where `library install` and `start --skill/--agent` put copies; read when the command runs.
      Key.new(name: "library.install.skills_dir", scope: :project, resolve: :layered, overridable_in: [:global, :project], type: :path, settable: true, default: ".claude/skills", examples: [".claude/skills", ".agents/skills"], parser: INSTALL_DIR,
        doc: "Directory, relative to the checkout, where `library install` and `start --skill` copy a library skill (default `.claude/skills`); no `..` and not inside `.git`. Changing it does not move copies already installed (see [`library`](README.library.md#install-directories))"),
      Key.new(name: "library.install.agents_dir", scope: :project, resolve: :layered, overridable_in: [:global, :project], type: :path, settable: true, default: ".claude/agents", examples: [".claude/agents", ".agents/agents"], parser: INSTALL_DIR,
        doc: "Directory, relative to the checkout, where `library install` and `start --agent` copy a library agent (default `.claude/agents`); same rules as `library.install.skills_dir`"),
      Key.new(name: "library.install.user_skills_dir", scope: :global, type: :path, settable: true, default: "~/.claude/skills", examples: ["~/.claude/skills", "~/.agents/skills"], parser: USER_INSTALL_DIR,
        doc: "Directory, absolute or under `~/`, where `library install --user` copies a library skill (default `~/.claude/skills`)"),
      Key.new(name: "library.install.user_agents_dir", scope: :global, type: :path, settable: true, default: "~/.claude/agents", examples: ["~/.claude/agents"], parser: USER_INSTALL_DIR,
        doc: "Directory, absolute or under `~/`, where `library install --user` copies a library agent (default `~/.claude/agents`)"),
      Key.new(name: "project.defaults_dir", scope: :global, type: :path, settable: true, examples: ["~/project-defaults"], parser: PROJECT_DEFAULTS_DIR,
        doc: "Directory, absolute or under `~/`, that holds one project-defaults file per repository, at `OWNER/REPO/project.yml` (unset: no project defaults are read)"),
      # notes.instructions and plan.stall_seconds are preferences.
      Key.new(name: "notes.instructions", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :boolean, settable: true, default: true, parser: BOOLEAN,
        doc: "`true` or `false`: whether `start` and `launch` send the agent the built-in `notes` pack (where working notes go) with its first prompt (default `true`); `--no-packs` skips it for one run"),
      # spine.template and spine.auto choose how a workspace gets its plan spine (`spine init`, `start`).
      Key.new(name: "spine.template", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :text, settable: true, default: "default", examples: ["default", "team"], parser: SPINE_TEMPLATE,
        doc: "The name of the `spine` library template that `spine init` and `start --spine` use when no `--template` is given (lowercase letters, digits and hyphens; default `default`, the built-in one). A worktree can set its own with `--name`; an unknown name is a `config validate` warning and `spine init` answers `unknown_template`"),
      Key.new(name: "spine.auto", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :boolean, settable: true, default: false, parser: BOOLEAN,
        doc: "`true` or `false`: whether `start` runs [`spine init`](README.spine.md#spine-init) with the resolved `spine.template` once the worktree exists, so the new agent is sent the `spine` pack. `start --spine[=NAME]` and `--no-spine` override it for one start"),
      # tmuxinator.template and tmuxinator.worktree_template choose the `template` library set a new tmuxinator config is rendered from.
      Key.new(name: "tmuxinator.template", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :text, settable: true, default: "default", examples: ["default", "team"], parser: TMUXINATOR_TEMPLATE,
        doc: "The name of the `template` library set that new tmuxinator configs are rendered from (lowercase letters, digits and hyphens; default `default`, the built-in one). It names the set for both project and worktree configs unless `tmuxinator.worktree_template` is set; an unknown name is a `config validate` warning and `unknown_template` when a config is made"),
      Key.new(name: "tmuxinator.worktree_template", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :text, settable: true, examples: ["default", "team"], parser: TMUXINATOR_TEMPLATE,
        doc: "The name of the `template` library set that new worktree tmuxinator configs are rendered from, when it should differ from `tmuxinator.template` (unset: follows `tmuxinator.template`)"),
      Key.new(name: "plan.stall_seconds", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :duration, settable: true, examples: ["300", "10m"], default: 300, parser: POSITIVE_DURATION,
        doc: "How long the agent pane that owns a workspace's plan may sit idle before [`workspace plan status`](README.plan.md) reads the plan as `stalled` (default `5m`)"),
      # go.* is read while a workspace is being created, so a worktree config does not exist yet: global and project layers only.
      Key.new(name: "go.branch_namer.enabled", scope: :project, resolve: :layered, overridable_in: [:global, :project], type: :boolean, settable: true, default: true, parser: BOOLEAN,
        doc: "Whether `workspace go` asks a headless agent to name the branch for free text (default `true`); `false` skips the call and uses the slug of the text"),
      Key.new(name: "go.branch_namer.timeout", scope: :project, resolve: :layered, overridable_in: [:global, :project], type: :duration, settable: true, examples: ["30s", "1m"], default: 30, parser: POSITIVE_DURATION,
        doc: "How long the headless branch namer may run before it is stopped and the slug of the text is used (default `30s`)"),
      Key.new(name: "go.branch_namer.command", scope: :project, resolve: :layered, overridable_in: [:global, :project], type: :command, sensitive: true, settable: true, examples: ["my-namer --short"], parser: COMMAND,
        doc: "Command that names the branch instead of the default agent's headless call (unset: the default agent is used). It is split into arguments with no shell, the description is appended as one last argument, stdin stays closed, and its stdout is the name"),
      Key.new(name: "agent.kind", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :enum, settable: true, default: "claude", choices: AgentProvider.all.map(&:key), parser: AGENT_KIND,
        doc: "Which coding agent a new workspace's main agent pane runs: #{AgentProvider.all.map { |p| "`#{p.key}`" }.join(", ")} (default `claude`)"),
      Key.new(name: "agent.recovery.enabled", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :boolean, settable: true, default: true, restart: true, parser: BOOLEAN,
        doc: "`true` or `false`: whether the agent daemon recovers a Claude Code agent whose turn ended on an API error (`server_error`, `overloaded`, `rate_limit` or `unknown`): it types a message to continue at the live prompt first, then restarts and resumes the conversation if that fails, on a schedule of up to 12 attempts; any other error kind gets one inbox item (default `true`; ignored when `agent.kind` isn't `claude`)"),
      Key.new(name: "agent.claude.prompt_suggestion", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :boolean, settable: true, default: false, parser: BOOLEAN,
        doc: "`true` or `false`: whether the Claude Code main agent pane starts with `CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=true`, which turns its inline prompt suggestions on. When `false` (the default) or unset, the pane starts with the variable set to `false` explicitly, so a value from your shell cannot reach the agent. The variable is set on every rendered pane line and every resume or restart line (default `false`; ignored when `agent.kind` isn't `claude`)"),
      Key.new(name: "agent.permissions.default", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :enum, combine: :most_restrictive, settable: true, default: "ask", choices: PERMISSION_ACTIONS, parser: PERMISSION_DEFAULT,
        doc: "What the permission policy does with a coding agent's tool call that no `agent.permissions.rules` entry matches: `ask` (default, the agent's own dialog), `allow` or `deny`. Of the layers that set it, the most restrictive value wins"),
      Key.new(name: "agent.permissions.hang_guard", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :enum, settable: true, default: "deny_with_hint", choices: PermissionRules::HANG_GUARD_MODES, parser: HANG_GUARD,
        doc: "What the hook does when a coding agent's tool call raises a permission dialog and no rule decided it, in every pane: `deny_with_hint` (default) denies the call with a hint to run simpler commands, so the agent tries again instead of waiting at a dialog nobody answers; the cost is that in an interactive pane the agent loses a turn on a call you would have approved, at most `agent.permissions.hang_guard_max_denies` times per turn. `off` leaves every such call to the agent's own dialog; turn it off with `workspace config set agent.permissions.hang_guard off`. The most specific layer that sets it wins"),
      Key.new(name: "agent.permissions.hang_guard_max_denies", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :integer, settable: true, examples: ["1", "3"], default: 2, min: 1, parser: POSITIVE_INTEGER,
        doc: "How many undecided tool calls `agent.permissions.hang_guard` denies with a hint in one turn of a pane (one attempt of a workflow step) before it lets the agent's own dialog through (default `2`, at least `1`)"),
      Key.new(name: "agent.permissions.rules", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :rules, combine: :concat, settable: false, parser: PERMISSION_RULES,
        doc: "Edited in the file by hand: a list of `{tool, pattern, action}` rules (`tool` a glob over the tool name, optional `pattern`, `action` one of `allow`, `ask`, `deny`) the permission policy matches a tool call against. Unlike other keys, the lists of the global, project and worktree files are joined, not replaced; `deny` beats `ask` beats `allow`"),
      *AgentProvider.all.map do |provider|
        Key.new(name: "agent.commands.#{provider.key}", scope: :project, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :command, sensitive: true, settable: true, restart: true, default: provider.executable, examples: ["#{provider.executable}-dev"], parser: COMMAND,
          doc: "Command to run for #{provider.label}; a wrapper must pass its arguments through (e.g. `#{provider.executable}-dev`, default `#{provider.executable}`). See [Agent commands](README.config.md#agent-commands)")
      end,
      # statusline.command, context.*, launch.headless describe the machine and are read where no workspace is known: global only.
      Key.new(name: "statusline.command", scope: :global, type: :command, sensitive: true, settable: true, examples: ["~/bin/my-statusline"],
        doc: "Delegates [`workspace statusline`](README.statusline.md) rendering to another command instead of the built-in renderer"),
      Key.new(name: "context.source", scope: :global, type: :enum, settable: true, parser: CONTEXT_SOURCE,
        doc: "`statusline` (default) or `scrape` — where `workspace sessions` reads a pane's context usage; see [`workspace statusline`](README.statusline.md)"),
      Key.new(name: "context.pattern", scope: :global, type: :regex, settable: true, examples: ['(\d+)% used'], parser: ONE_GROUP_REGEX,
        doc: "Regex with exactly one capture group, used when `context.source` is `scrape`"),
      Key.new(name: "context.patterns", scope: :global, type: :mapping, settable: false,
        doc: "Edited in the file by hand: a mapping of agent kind (`claude`, `codex`, ...) to a regex with exactly one capture group that reads the percent of the context window used from that agent's pane. A kind listed here is read from its pane whatever `context.source` says; Codex has a built-in reading of its \"Context N% used\" line. `context.pattern` stays the fallback in `scrape` mode for a kind with neither. See [`handoff`](README.handoff.md#codex)"),
      Key.new(name: "launch.headless", scope: :global, type: :boolean, settable: true, parser: HEADLESS,
        doc: "`true` or `false`: whether `launch`, `start` and `doctor` run [headless](README.launch.md#headless) on this machine when no `--headless`/`--no-headless` flag is given. Unset, they pick headless off macOS, without `osascript`, or when `CI` is set"),
      Key.new(name: "agent.claude.trust_checkout", scope: :global, type: :boolean, settable: true, default: true, parser: BOOLEAN,
        doc: "`true` or `false`: whether `launch`, `start` and `add` mark the checkout's real path as trusted in Claude Code's `.claude.json` (`hasTrustDialogAccepted`), so a first launch does not stop on the trust dialog. On by default; trust lets the folder's `.claude/settings.json` permissions and hooks, its MCP servers and its `CLAUDE.md` act without asking. Only the global file is read (default `true`; ignored when `agent.kind` isn't `claude`). See [Trusting a checkout for Claude Code](README.config.md#trusting-a-checkout-for-claude-code)"),
      Key.new(name: "launch.restore_window_position", scope: :global, type: :boolean, settable: true, default: true, parser: BOOLEAN,
        doc: "`true` or `false`: whether `launch` puts a window back where it was when the workspace was stopped, if that spot is still on a connected screen (default `true`). `false` tiles every new window, as `launch --arrange` does; `stop` saves the position either way. See [`launch`](README.launch.md#window-position)"),
      Key.new(name: "launch.window_width_percent", scope: :global, type: :percent, settable: true, examples: ["22", "66"], default: 22, min: 1, max: 100, parser: PERCENT,
        doc: "Width of a window `launch` tiles, as a percent of the active screen's width, 1 to 100 (default `22`). Tiled windows overlap when they don't all fit side by side. A window put back at its saved position keeps its saved size; see [`launch`](README.launch.md#window-position)"),
      Key.new(name: "focus.chain", scope: :global, type: :text, settable: true, examples: ["focus", "focus + center + highlight --color red"], default: DEFAULT_FOCUS_CHAIN, parser: FOCUS_CHAIN,
        doc: "The window-tool steps `focus` runs on the window, joined by `+` (default `focus`, no extra steps). " \
          "The first step is a bare `focus`; the others are `center`, `dim`, `highlight`, `flash`, `shake`, `snap` or `maximize` with their options. " \
          "`dim` and `highlight` run in the background, so they must be last. " \
          "Set `focus + center + dim --opacity 0.5 --duration 3` to also center the window and dim the others for three seconds"),
      Key.new(name: "focus.detached_wait", scope: :global, type: :duration, settable: true, examples: ["1s", "5s"], default: DEFAULT_FOCUS_DETACHED_WAIT, parser: POSITIVE_DURATION,
        doc: "How long `focus` watches a background `dim` or `highlight` step of `focus.chain` before it counts the step as started and stops waiting (default `0.25s`). " \
          "A step still running then is left in the background, and a failure it meets later is not reported; raising this reports more of those failures, " \
          "but makes `focus` wait that long whenever the step keeps running, as `dim --duration 3` always does"),
      # Packs suit projects differently, and compose already knows the cwd.
      Key.new(name: "workflows.defaults.include", scope: :global, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :text, settable: true, list: true, examples: ["binding, commits"], default: DEFAULT_PACKS, parser: PACK_LIST,
        doc: "Instruction packs every workflow step and [`workspace instructions compose`](README.instructions.md) start with, " \
          "as names separated by commas (default `binding, orchestrator, commits`)"),
      Key.new(name: "workflows.sources", scope: :global, resolve: :layered, overridable_in: [:global], type: :text, settable: true, list: true, examples: ["acme/workflows/presets", "https://github.com/acme/workflows/tree/main/presets", "~/workflows"], default: [], restart: false, parser: WORKFLOW_SOURCES,
        doc: "Directories of workflow definitions to install from, separated by commas or newlines: a `https://github.com/` URL, `owner/repo/path` or an absolute or `~/` local path (none by default). A bare `owner/repo` and other relative paths are refused"),
      Key.new(name: "library.sources", scope: :global, resolve: :layered, overridable_in: [:global], type: :text, settable: true, list: true, examples: ["acme/library/entries", "https://github.com/acme/library/tree/main/entries", "~/library"], default: [], restart: false, parser: LIBRARY_SOURCES,
        doc: "Directories of library entries to install from, separated by commas or newlines: a `https://github.com/` URL, `owner/repo/path` or an absolute or `~/` local path (none by default). A bare `owner/repo` and other relative paths are refused"),
      Key.new(name: "workflows.default", scope: :global, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :text, settable: true, examples: ["rpiv"], parser: WORKFLOW_ID,
        doc: "Id of the workflow `workflow start` runs when it is given no id and no `workflows.by_ref.*` key matches the reference (no default)"),
      *WORKFLOW_REF_KINDS.map do |kind|
        Key.new(name: "workflows.by_ref.#{kind}", scope: :global, resolve: :layered, overridable_in: [:global, :project, :worktree], type: :text, settable: true, examples: ["rpiv"], parser: WORKFLOW_ID,
          doc: "Id of the workflow `workflow start` runs when it is given no id and the reference is #{WORKFLOW_REF_LABELS.fetch(kind)}; it wins over `workflows.default` (no default)")
      end,
      Key.new(name: "workflows.default_stall", scope: :global, type: :duration, settable: true, examples: ["10m", "off"], default: 600, parser: OPTIONAL_DURATION,
        doc: "How long a workflow step may sit idle, counted from when the agent's turn is proven over, before `workflow sweep` treats it as stalled, for a definition with no `stall:` of its own (default `10m`). `0` or `off` turns the default off"),
      Key.new(name: "workflows.turn_failed_after", scope: :global, type: :duration, settable: true, examples: ["10m", "off"], default: 1800, parser: OPTIONAL_DURATION,
        doc: "How long a pane whose agent turn ended on an API error (`turn_failed`) may sit before `workflow sweep` records its workflow step as stalled with cause `turn_failed` (default `30m`). `0` or `off` turns the time threshold off; recovery giving up still stalls the step"),
      Key.new(name: "workflows.turn_stuck_after", scope: :global, type: :duration, settable: true, examples: ["30m", "off"], default: 1800, parser: OPTIONAL_DURATION,
        doc: "How long a pane's screen may show a busy, moving spinner with no hook event and no open tool, permission or question before the daemon marks its agent turn `turn_stuck` (default `30m`). The longest silence of a healthy turn measured was 3.6 minutes, so a value under `10m` risks marking a healthy turn. `0` or `off` turns detection off"),
      Key.new(name: "workflows.turn_stuck", scope: :global, type: :enum, settable: true, default: "ask", choices: TURN_STUCK_MODES, parser: TURN_STUCK,
        doc: "What `workflow sweep` does for a workflow step whose agent turn is hung (`turn_stuck`): `ask` (default) records it, sends the `stalled` alert and presses nothing; `interrupt` also has the agent daemon press the agent's interrupt key (Escape) once for each attempt, which may not free a hung agent. A step whose turn the press ends goes straight to its checks, so one with no `produces` and no check can pass with its work unfinished: give such a step one or the other before you set `interrupt`"),
      Key.new(name: "workflows.permission_wait_limit", scope: :global, type: :duration, settable: true, examples: ["30m", "off"], default: 3600, parser: OPTIONAL_DURATION,
        doc: "How long a workflow step may wait at an agent permission dialog (time the machine was off does not count) before `workflow sweep` fails the step with code `permission_wait_timeout` and stops the run, whatever `on_fail` says (default `1h`). Nothing is typed and the dialog is left open for a person to answer or close. A review round whose review pane waits at such a dialog that long is decided on the verdicts already written, running no reviewer again, and stops `review_incomplete` with its window kept when they fall short. `0` or `off` turns the limit off, so the step or round waits at a dialog for as long as it stays"),
      Key.new(name: "workflows.downtime_after", scope: :global, type: :duration, settable: true, examples: ["2m", "5m"], default: 120, min: MIN_DOWNTIME_AFTER, parser: DOWNTIME_AFTER,
        doc: "How long a gap between two heartbeats (every agent daemon tick and `workflow sweep` pass records one) must be before workspace treats the machine as asleep or off for that gap and leaves it out of workflow run, step and review-round `timeout:` clocks (default `2m`, at least `30s`; `off` is refused: set a large value such as `24h` to count nearly every gap). Keep it well above the 15s daemon tick: a tick that blocks longer than this is wrongly left out of the clocks"),
      Key.new(name: "workflows.infra_retry.max", scope: :global, type: :integer, settable: true, examples: ["0", "2"], default: 2, min: 0, parser: NON_NEGATIVE_INTEGER,
        doc: "How many times `workflow advance` restarts a workflow step on its own after its agent or pane is gone (`agent_gone` or `pane_gone`) in a live workspace (default `2`). `0` turns automatic restarts off. The waits follow the redelivery schedule: 60s before the first, then 300s"),
      Key.new(name: "workflows.recover.max_per_run", scope: :global, type: :integer, settable: true, examples: ["0", "2"], default: 2, min: 0, parser: NON_NEGATIVE_INTEGER,
        doc: "How many times `workspace workflow recover` restarts a workflow run's steps on its own after a reboot or tmux restart took their panes (default `2`), counted per run. `0` turns automatic reboot recovery off"),
      Key.new(name: "workflows.archive.keep_runs", scope: :global, type: :integer, settable: true, examples: ["500", "5000"], default: 2000, min: 1, parser: POSITIVE_INTEGER,
        doc: "How many finished workflow runs are kept (default `2000`); the oldest by file time are summarised in `runs-summary.jsonl` and then removed. A config that can't be read stops this pruning until it is fixed"),
      Key.new(name: "workflows.archive.keep_evidence", scope: :global, type: :integer, settable: true, examples: ["100", "1000"], default: 500, min: 1, parser: POSITIVE_INTEGER,
        doc: "How many finished workflow runs keep their evidence directory (default `500`); older runs keep their run file and lose the copies. Evidence never outlives its run, so a value above `workflows.archive.keep_runs` has no extra effect"),
      Key.new(name: "events.rotate_size", scope: :global, type: :size, unit: "bytes", settable: true, examples: ["512KB", "5MB"], default: 5 * 1024 * 1024, restart: true, min: MIN_EVENTS_ROTATE_SIZE, parser: EVENTS_ROTATE_SIZE,
        doc: "Size at which a daemon's hook-event file rotates to `<workspace>.jsonl.1` (default `5MB`, at least `64KB`). A byte count or a number with a `KB`, `MB` or `GB` suffix, where `1KB` is 1024 bytes; see [`workspace events`](README.events.md)"),
      Key.new(name: "event_log.compact_threshold", scope: :global, type: :size, unit: "bytes", settable: true, examples: ["100KB", "1MB", "off"], default: 100 * 1024, restart: true, min: MIN_EVENT_LOG_COMPACT_THRESHOLD, parser: EVENT_LOG_COMPACT_THRESHOLD,
        doc: "Size at which the lifecycle event log `~/.workspace-events.jsonl` (not the hook event files) compacts itself, keeping the old file as `.1` (default `100KB`, at least `16KB`). A byte count or a number with a `KB`, `MB` or `GB` suffix, where `1KB` is 1024 bytes. `off` (or `0`) turns off all automatic compaction, so the log then grows until `workspace event-log compact` is run by hand. Agent daemons read it when they start; see [`workspace event-log`](README.event-log.md)"),
      Key.new(name: "codex.hooks.install", scope: :global, type: :boolean, settable: true, default: true, parser: BOOLEAN,
        doc: "`true` or `false`: whether `start` installs workspace's hooks into Codex's user-level `$CODEX_HOME/hooks.json` (default `true`). `false` leaves that file alone, `doctor` reports the hooks as turned off by config, and Codex panes read as `hook_mode: \"scrape\"`; `init`, `doctor --fix` and `hooks uninstall` are unaffected. See [`start`](README.start.md)"),
      # tmuxinator.backups.* bound the batches of tmuxinator config copies `template apply`, `restore` and `template backup` keep.
      Key.new(name: "tmuxinator.backups.keep", scope: :global, type: :integer, settable: true, examples: ["20", "50"], default: 20, min: 1, parser: POSITIVE_INTEGER,
        doc: "How many tmuxinator config backup batches (made by `template apply`, `template restore`, `template backup` and `template import`) are kept (default `20`); pruning never drops the newest batch holding a workspace or a template set `template import` replaced"),
      Key.new(name: "tmuxinator.backups.max_age", scope: :global, type: :duration, settable: true, examples: ["720h", "48h"], parser: POSITIVE_DURATION,
        doc: "How old a tmuxinator config backup batch may get before pruning removes it (a duration; unset: batches are only limited by `tmuxinator.backups.keep`); pruning never drops the newest batch holding a workspace or a template set `template import` replaced"),
      Key.new(name: "hooks", scope: :global, type: :mapping, sensitive: true, resolve: :none, settable: false, doc: "Global hooks applied to all projects"),
      Key.new(name: "layouts", scope: :global, type: :mapping, resolve: :merge, settable: false, doc: "Default tmux pane layouts"),
      Key.new(name: "dev.configured", scope: :project, type: :boolean, default: false, resolve: :none, settable: false,
        doc: "Read-only, shown by `config show --json` only: `effective` is `true` when the project's `dev.up` is set, which is what makes `start` and `launch` send the `dev` pack. Not a key to write"),
      Key.new(name: "hooks", scope: :project, type: :mapping, sensitive: true, resolve: :own, applies: :next_event, settable: false,
        doc: "Project-specific hooks run around workspace commands (e.g., `post_launch`, `pre_dev_up`, `post_dev_up`)"),
      Key.new(name: "layouts", scope: :project, type: :mapping, resolve: :merge, settable: false, doc: "Project-specific tmux pane layouts"),
      Key.new(name: "worktree_hooks", scope: :project, type: :mapping, sensitive: true, settable: false, doc: "Hooks seeded into new worktrees created from this project"),
      Key.new(name: "pipeline", scope: :project, settable: false, type: :mapping, sensitive: true, resolve: :own, applies: :daemon_restart,
        doc: "Deprecated (use [`workspace workflow`](README.workflow.md)): pipeline stages (`pipeline.panes`: role, timeout) the agent daemon dispatches work through")
    ].each(&:freeze).freeze

    # @return [Array<Key>] every key
    def self.all = KEYS

    # @return [Array<Key>] keys `config set/get/unset` accept
    def self.settable = KEYS.select(&:settable?)

    # @return [Array<Key>] settable keys written to a project's config
    def self.project_keys = settable.reject(&:global?)

    # @return [Array<Key>] settable keys written to the global config
    def self.global_keys = settable.select(&:global?)

    # @return [Array<String>] settable key names, project keys first
    def self.settable_names = settable.map(&:name)

    # @return [Array<String>] settable keys a running daemon only reads at startup
    def self.restart_required_names = settable.select(&:restart_required?).map(&:name)

    # `hooks` and `layouts` are declared under both scopes, so a caller that
    # knows which file it is reading passes the scope.
    #
    # @param name [String] dotted key
    # @param scope [Symbol, nil] :project or :global to pick that scope's key; nil for either
    # @return [Key, nil] the key, preferring a settable one
    def self.key(name, scope: nil)
      candidates = KEYS.select { |key| key.name == name && (scope.nil? || key.scope == scope) }
      candidates.find(&:settable?) || candidates.first
    end

    # @param name [String] dotted key
    # @return [Boolean] true when `config set/get/unset` accept it
    def self.settable?(name) = settable.any? { |key| key.name == name }

    # @param name [String] a declared key
    # @return [Object, nil] its default
    def self.default(name) = fetch(name).default

    # @param name [String] a declared key
    # @param value [Object] a stored or user-supplied value
    # @return [Object] the parsed value
    # @raise [ArgumentError, RegexpError] if the value isn't valid for the key
    def self.parse(name, value) = fetch(name).parse(value)

    def self.fetch(name)
      key(name) or raise KeyError, "undeclared config key #{name.inspect}"
    end
    private_class_method :fetch
  end
end
