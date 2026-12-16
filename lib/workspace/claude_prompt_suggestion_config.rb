module Workspace
  # Reads `agent.claude.prompt_suggestion` from the config layers, as written by
  # `workspace config set agent.claude.prompt_suggestion <true|false>`. The key is
  # layered global, project and worktree, so the most specific layer that sets it
  # wins.
  #
  # A bad stored value never stops a launch: it falls back to the default
  # (false) with a warning, since `config set` already rejects bad input.
  class ClaudePromptSuggestionConfig
    # @param config_resolver [Workspace::ConfigResolver]
    # @param error_output [IO] where a warning about an invalid value goes
    def initialize(config_resolver:, error_output: $stderr)
      @config_resolver = config_resolver
      @error_output = error_output
    end

    # @param workspace [String] the workspace name
    # @return [Boolean] whether the Claude Code main agent pane starts with
    #   `CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=true`; the schema default (false)
    #   when unset, invalid or the config can't be parsed
    def enabled?(workspace)
      key = "agent.claude.prompt_suggestion"
      default = ConfigSchema.default(key)
      value = @config_resolver.view(workspace: workspace).raw(key)
      return default if value.nil?
      ConfigSchema.parse(key, value) == "true"
    rescue ArgumentError => e
      @error_output.puts "Warning: invalid #{key} for '#{workspace}' (#{e.message}); using #{default}."
      default
    rescue Workspace::ConfigParseError => e
      @error_output.puts "Warning: #{e.message} Using the default for #{key}."
      default
    end
  end
end
