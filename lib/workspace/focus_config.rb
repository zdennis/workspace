module Workspace
  # Reads the `focus:` block, as written by `workspace config set`: `focus.chain` and
  # `focus.detached_wait`.
  class FocusConfig
    # The steps after the first `focus`, and a sentence when the stored value was not used.
    Reading = Struct.new(:steps, :warning)

    # How long a background chain step is watched, and a sentence when the stored value was not used.
    Wait = Struct.new(:seconds, :warning)

    # @param config_resolver [Workspace::ConfigResolver]
    def initialize(config_resolver:)
      @config_resolver = config_resolver
    end

    # The chain `focus` runs after bringing the window forward: the global
    # `focus.chain`, or the default when it is unset. A value `config set`
    # would refuse, or a global file that can't be read, gives the default's
    # steps and a warning, so a bad config never stops `focus`. Prints nothing.
    #
    # @return [Reading] `steps` is an Array of token Arrays, split on `+`, e.g.
    #   `[["center"], ["dim", "--opacity", "0.5", "--duration", "3"]]`; `warning` is nil or a sentence
    def read
      value = view.raw("focus.chain")
      Reading.new(steps_of(value.nil? ? ConfigSchema::DEFAULT_FOCUS_CHAIN : ConfigSchema.parse("focus.chain", value)), nil)
    rescue ArgumentError => e
      fallback("focus.chain #{e.message}")
    rescue Workspace::ConfigParseError => e
      fallback("The global config can't be read (#{e.message})")
    end

    # How long `focus` watches a `dim` or `highlight` step of the chain before it counts the step as
    # started: the global `focus.detached_wait`, or {WindowManager::DETACHED_WAIT} when unset. A value
    # `config set` would refuse gives the default's seconds and a warning, so a bad value never stops
    # `focus`; a global file that can't be read gives the default's seconds and no warning, since
    # {#read} already warns about that file once. Prints nothing.
    #
    # @return [Wait]
    def detached_wait
      value = view.raw("focus.detached_wait")
      Wait.new(value.nil? ? ConfigSchema::DEFAULT_FOCUS_DETACHED_WAIT : ConfigSchema.parse("focus.detached_wait", value), nil)
    rescue ArgumentError => e
      Wait.new(ConfigSchema::DEFAULT_FOCUS_DETACHED_WAIT, "focus.detached_wait #{e.message}; using #{ConfigSchema::DEFAULT_FOCUS_DETACHED_WAIT}s.")
    rescue Workspace::ConfigParseError
      Wait.new(ConfigSchema::DEFAULT_FOCUS_DETACHED_WAIT, nil)
    end

    private

    # One view of the global layer, shared by {#read} and {#detached_wait}, so the global file is
    # parsed once per reader.
    def view
      @view ||= @config_resolver.view(workspace: "", upto: "global")
    end

    def fallback(reason)
      Reading.new(steps_of(ConfigSchema::DEFAULT_FOCUS_CHAIN), "#{reason}; using the default focus.chain.")
    end

    def steps_of(chain)
      Shellwords.split(chain).chunk_while { |a, b| a != "+" && b != "+" }.reject { |part| part == ["+"] }.drop(1)
    end
  end
end
