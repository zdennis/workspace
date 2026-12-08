module Workspace
  # The narrow part of the work queue that `start` needs: a queue store per workspace and the agent daemon ensurer.
  # It stands in for {Commands::WorkQueue}, which `start` must not hold (that would close the cycle
  # `start -> work_queue -> starters -> workflow_start/go -> start`).
  class StartQueueAdapter
    # @return [Commands::EnsureAgent] the daemon ensurer `build_cli` shares
    attr_reader :agent_ensurer

    # @param store_factory [#call] `(workspace_name) -> WorkQueueStore`
    # @param agent_ensurer [Commands::EnsureAgent] makes sure a workspace's agent daemon answers on its socket
    def initialize(store_factory:, agent_ensurer:)
      @store_factory = store_factory
      @agent_ensurer = agent_ensurer
      freeze
    end

    # @param workspace_name [String]
    # @return [WorkQueueStore] the queue store of that workspace
    def store_for(workspace_name)
      @store_factory.call(workspace_name)
    end
  end
end
