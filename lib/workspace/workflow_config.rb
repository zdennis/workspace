module Workspace
  # Reads the `workflows:` block, as written by `workspace config set`.
  class WorkflowConfig
    DEFAULT_STALL = 600
    DEFAULT_TURN_FAILED_AFTER = 1800
    DEFAULT_TURN_STUCK_AFTER = 1800
    DEFAULT_TURN_STUCK = "ask"
    DEFAULT_PERMISSION_WAIT_LIMIT = 3600
    DEFAULT_DOWNTIME_AFTER = 120
    DEFAULT_INFRA_RETRY_MAX = 2
    DEFAULT_RECOVER_MAX_PER_RUN = 2
    ARCHIVE_KEYS = {runs: "workflows.archive.keep_runs", evidence: "workflows.archive.keep_evidence"}.freeze
    private_constant :ARCHIVE_KEYS

    # @param config_resolver [Workspace::ConfigResolver]
    def initialize(config_resolver:)
      @config_resolver = config_resolver
    end

    # The packs every composed set of instructions starts with:
    # `workflows.defaults.include`, or `binding`, `orchestrator` and
    # `commits` when it is unset or holds a value `config set` would refuse.
    # Read from the worktree, project and global files, the first that sets
    # it winning; with no workspace, from the global file alone. A project or
    # worktree file that can't be parsed is skipped: the global value is used
    # instead.
    #
    # @param workspace [String, nil] the workspace the packs are composed for
    # @return [Array<String>] pack names
    # @raise [Workspace::ConfigParseError] if the global config file can't be parsed
    def default_packs(workspace: nil)
      value = workspace.nil? ? read("", upto: "global") : read(workspace)
      value.nil? ? ConfigSchema::DEFAULT_PACKS : ConfigSchema.parse("workflows.defaults.include", value)
    rescue ArgumentError
      ConfigSchema::DEFAULT_PACKS
    end

    # The idle time after which a step of a definition with no `stall:` counts
    # as stalled: `workflows.default_stall` from the global file, `600` when it
    # is unset, holds a value `config set` would refuse or the file can't be
    # parsed. `off` and `0` give nil.
    #
    # @return [Numeric, nil] seconds, or nil when the default is turned off
    def default_stall
      value = read("", upto: "global", key: "workflows.default_stall")
      value.nil? ? DEFAULT_STALL : ConfigSchema.parse("workflows.default_stall", value)
    rescue ArgumentError, Workspace::ConfigParseError
      DEFAULT_STALL
    end

    # How long a pane whose agent turn ended on an API error may sit before
    # the sweep records its step as stalled with cause `turn_failed`:
    # `workflows.turn_failed_after` from the global file, `1800` when it is
    # unset, when it holds a value `config set` would refuse, or when the file
    # can not be parsed. `off` and `0` give nil.
    #
    # @return [Numeric, nil] seconds, or nil when the time threshold is turned off
    def turn_failed_after
      value = read("", upto: "global", key: "workflows.turn_failed_after")
      value.nil? ? DEFAULT_TURN_FAILED_AFTER : ConfigSchema.parse("workflows.turn_failed_after", value)
    rescue ArgumentError, Workspace::ConfigParseError
      DEFAULT_TURN_FAILED_AFTER
    end

    # How long a pane's screen may show a busy spinner with no hook event
    # before the daemon marks its turn `turn_stuck`:
    # `workflows.turn_stuck_after` from the global file, `1800` when it is
    # unset, when it holds a value `config set` would refuse, or when the file
    # can not be parsed. `off` and `0` give nil.
    #
    # @return [Numeric, nil] seconds, or nil when detection is turned off
    def turn_stuck_after
      value = read("", upto: "global", key: "workflows.turn_stuck_after")
      value.nil? ? DEFAULT_TURN_STUCK_AFTER : ConfigSchema.parse("workflows.turn_stuck_after", value)
    rescue ArgumentError, Workspace::ConfigParseError
      DEFAULT_TURN_STUCK_AFTER
    end

    # What the sweep does for a step whose agent turn is hung:
    # `workflows.turn_stuck` from the global file. `ask` (record it and press
    # nothing) when it is unset, when it holds a value `config set` would
    # refuse, or when the file can not be parsed.
    #
    # @return [String] `ask` or `interrupt`
    def turn_stuck
      value = read("", upto: "global", key: "workflows.turn_stuck")
      value.nil? ? DEFAULT_TURN_STUCK : ConfigSchema.parse("workflows.turn_stuck", value)
    rescue ArgumentError, Workspace::ConfigParseError
      DEFAULT_TURN_STUCK
    end

    # How long a step may wait at an agent permission dialog before the sweep
    # fails it with `permission_wait_timeout` and stops the run:
    # `workflows.permission_wait_limit` from the global file, `3600` when it is
    # unset, when it holds a value `config set` would refuse, or when the file
    # can not be parsed. `off` and `0` give nil.
    #
    # @return [Numeric, nil] seconds, or nil when the limit is turned off
    def permission_wait_limit
      value = read("", upto: "global", key: "workflows.permission_wait_limit")
      value.nil? ? DEFAULT_PERMISSION_WAIT_LIMIT : ConfigSchema.parse("workflows.permission_wait_limit", value)
    rescue ArgumentError, Workspace::ConfigParseError
      DEFAULT_PERMISSION_WAIT_LIMIT
    end

    # How long the daemon's heartbeat may go unbeaten before the gap counts as
    # machine downtime: `workflows.downtime_after` from the global file, `120`
    # when it is unset, when it holds a value `config set` would refuse, or when
    # the file can not be parsed. Keep it well above the 15s daemon tick.
    #
    # @return [Numeric] seconds
    def downtime_after
      value = read("", upto: "global", key: "workflows.downtime_after")
      value.nil? ? DEFAULT_DOWNTIME_AFTER : ConfigSchema.parse("workflows.downtime_after", value)
    rescue ArgumentError, Workspace::ConfigParseError
      DEFAULT_DOWNTIME_AFTER
    end

    # How many times a step is restarted on its own after `agent_gone` or
    # `pane_gone`: `workflows.infra_retry.max` from the global file, `2` when it
    # is unset, when it holds a value `config set` would refuse, or when the
    # file can not be parsed. `0` turns automatic restarts off.
    #
    # @return [Integer]
    def infra_retry_max
      value = read("", upto: "global", key: "workflows.infra_retry.max")
      value.nil? ? DEFAULT_INFRA_RETRY_MAX : ConfigSchema.parse("workflows.infra_retry.max", value)
    rescue ArgumentError, Workspace::ConfigParseError
      DEFAULT_INFRA_RETRY_MAX
    end

    # How many automatic reboot recoveries (`workflow recover` step restarts) a
    # run gets: `workflows.recover.max_per_run` from the global file, `2` when
    # it is unset, when it holds a value `config set` would refuse, or when the
    # file can not be parsed. `0` turns them off.
    #
    # @return [Integer]
    def recover_max_per_run
      value = read("", upto: "global", key: "workflows.recover.max_per_run")
      value.nil? ? DEFAULT_RECOVER_MAX_PER_RUN : ConfigSchema.parse("workflows.recover.max_per_run", value)
    rescue ArgumentError, Workspace::ConfigParseError
      DEFAULT_RECOVER_MAX_PER_RUN
    end

    # How many finished runs and how many runs' evidence the archive keeps:
    # `workflows.archive.keep_runs` and `.keep_evidence` from the global file,
    # each at its default when unset. Unlike the readers above it never falls
    # back on bad input, because a value read as a default could delete runs:
    # it raises for a global file that can't be read or parsed, for `workflows`
    # or `workflows.archive` set to something that is not a mapping, and for a
    # value `config set` would refuse.
    #
    # @return [Hash{Symbol => Integer}] frozen `{runs:, evidence:}`
    # @raise [Workspace::Error] when the limits can't be trusted
    def archive_limits
      data = @config_resolver.view(workspace: "", upto: "global", strict_global: true).data_by_layer(ARCHIVE_KEYS.fetch(:runs)).fetch("global")
      workflows = data["workflows"]
      unless workflows.nil? || workflows.is_a?(Hash)
        raise Workspace::Error.new("workflows must be a mapping in the global config, so the archive limits can't be read. Fix it, then retry")
      end
      archive = workflows && workflows["archive"]
      unless archive.nil? || archive.is_a?(Hash)
        raise Workspace::Error.new("workflows.archive must be a mapping in the global config, so the archive limits can't be read. Fix it, then retry")
      end
      ARCHIVE_KEYS.transform_values do |name|
        value = archive && archive[name.split(".").last]
        next ConfigSchema.default(name) if value.nil?
        begin
          ConfigSchema.parse(name, value)
        rescue ArgumentError
          raise Workspace::Error.new("#{name} is #{value.inspect}, which must be an integer of 1 or more. Fix it, then retry")
        end
      end.freeze
    rescue SystemCallError => e
      raise Workspace::Error.new("The global config can't be read: #{e.message}")
    end

    private

    def read(workspace, upto: nil, key: "workflows.defaults.include")
      @config_resolver.view(workspace: workspace, upto: upto).raw(key)
    rescue Workspace::ConfigParseError
      raise if upto
      read(workspace, upto: "global", key: key)
    end
  end
end
