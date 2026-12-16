require "shellwords"

module Workspace
  # Builds the shell line that resumes a coding-agent session in its directory:
  # the one place `restore`, the API-error recovery and `ai restart` get that
  # line from. Kind-aware: Claude Code takes `--resume <session-id>` or
  # `--continue`; Codex takes `resume <session-id>` or `resume --last`.
  class AgentResumeCommand
    # A Claude Code session id. Anything else is never put on a command line:
    # `claude --resume` reads a value that is not an id as a search term.
    SESSION_ID = /\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

    # Flags a resumed session is started with too. Claude Code does not restore
    # the permission mode of a session that ran with it.
    CARRIED_FLAGS = %w[--dangerously-skip-permissions].freeze

    # Common Claude Code options that take one value, so the bare word after
    # them isn't the prompt. Free-text ones (`--append-system-prompt`, `--name`)
    # stay out: a prompt-like word after them can't be told from their value.
    VALUE_OPTIONS = %w[--resume -r --session-id --model --fallback-model --settings --permission-mode --agent --effort
      --mcp-config --add-dir --allowedTools --allowed-tools].freeze

    # The carried flags a running agent was started with, from its `ps` args.
    #
    # `ps` joins argv with spaces, so a prompt on the command line can't be told
    # from flags by quoting, and Shellwords would raise on an apostrophe in one.
    # A word counts only among the options, which end at `--` or at a bare word
    # that isn't the value of a {VALUE_OPTIONS} option. So a second value of a
    # multi-value option ends them too. Reading a flag as absent costs a
    # permission prompt, where reading it as present would bypass them all.
    #
    # @param args [String, nil] the process's `args` from {ProcessTree}
    # @return [Array<String>, nil] the flags (empty when it has none); nil when
    #   `ps` gave no arguments for the process, which says nothing either way
    def self.carried_flags(args)
      program, *words = args.to_s.split
      return nil if program.nil? || program.start_with?("(")

      takes_value = false
      options = words.take_while do |word|
        next false if word == "--"
        option = word.start_with?("-")
        keep = option || takes_value
        takes_value = option && VALUE_OPTIONS.include?(word)
        keep
      end
      options & CARRIED_FLAGS
    end

    # @param tmuxinator_report [Workspace::TmuxinatorReport] reads the panes a workspace's config defines
    # @param agent_commands [Workspace::AgentCommands, nil] the command that starts Claude Code per
    #   workspace; nil means `claude` alone
    # @param prompt_suggestion [#enabled?, nil] reads `agent.claude.prompt_suggestion` for a workspace;
    #   nil resumes with the variable set to `false`
    def initialize(tmuxinator_report:, agent_commands: nil, prompt_suggestion: nil)
      @tmuxinator_report = tmuxinator_report
      @agent_commands = agent_commands
      @prompt_suggestion = prompt_suggestion
    end

    # @param workspace [String] a workspace name
    # @return [Array<String>, nil] the flags of the config's `claude` pane that a resumed session
    #   carries (empty when it has none); nil when the tmuxinator config can't be read
    def flags_for(workspace)
      windows = @tmuxinator_report.show(workspace)["windows"]
      claude = windows.flat_map { |window| window["panes"] }.find { |pane| pane["kind"] == "claude" }
      Array(claude && claude["flags"]) & CARRIED_FLAGS
    rescue Workspace::Error
      nil
    end

    # @param workspace [String] a workspace name
    # @param cwd [String] the directory the session ran in
    # @param session_id [String, nil] the session id, for resume mode
    # @param flags [Array<String>, nil] the flags to carry: {#flags_for}'s or {.carried_flags}' answer
    #   (Claude only; Codex carries none in v1)
    # @param kind [String] the agent kind: `"claude"` (the default, the historic
    #   caller's shape) or `"codex"`
    # @param mode [Symbol, nil] `:resume` or `:continue`; nil infers it — a
    #   session id that is one resumes, anything else continues
    # @return [String, nil] the line to type, or nil for a session id that isn't one or nil +flags+
    def call(workspace:, cwd:, session_id: nil, flags: nil, kind: "claude", mode: nil)
      mode ||= session_id.to_s.match?(SESSION_ID) ? :resume : :continue
      case kind
      when "claude" then claude_line(workspace: workspace, cwd: cwd, session_id: session_id, flags: flags, mode: mode)
      when "codex" then codex_line(workspace: workspace, cwd: cwd, session_id: session_id, mode: mode)
      end
    end

    private

    # Claude Code's forms: `--resume <session-id>` (a session id is checked,
    # since `--resume` reads a value that is not an id as a search term), or
    # `--continue` for the latest session in the directory. Carried flags go
    # before the resume option.
    def claude_line(workspace:, cwd:, session_id:, flags:, mode:)
      return nil if flags.nil?
      return nil if mode == :resume && !session_id.to_s.match?(SESSION_ID)

      option = (mode == :resume) ? ["--resume", session_id] : ["--continue"]
      program = @agent_commands ? @agent_commands.command_for(workspace, "claude") : "claude"
      value = @prompt_suggestion&.enabled?(workspace) ? "true" : "false"
      "cd -- #{Shellwords.escape(cwd)} && #{["CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=#{value}", program, *flags, *option].join(" ")}"
    end

    # Codex's forms: `resume <session-id>` when the snapshot has one, else
    # `resume --last`, which picks the most recent recorded session for the
    # directory. Codex carries no flags in v1 (its option names differ and its
    # carried-flag rule is unverified).
    def codex_line(workspace:, cwd:, session_id:, mode:)
      id = (mode == :resume && session_id.to_s.match?(SESSION_ID)) ? session_id : nil
      option = id ? ["resume", id] : ["resume", "--last"]
      program = @agent_commands ? @agent_commands.command_for(workspace, "codex") : "codex"
      "cd -- #{Shellwords.escape(cwd)} && #{[program, *option].join(" ")}"
    end
  end
end
