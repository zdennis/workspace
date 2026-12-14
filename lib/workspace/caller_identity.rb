module Workspace
  # Who runs a CLI command: a coding agent found among the process's ancestors, or a person.
  #
  # An agent is the nearest ancestor {LockHolder#ancestor_agent} finds. Its `via` names the agent
  # kind, the tmux pane the command runs in and the agent's open session in that pane. When the
  # process table can't be read the caller is a person with no `via`: an unknown caller is never
  # taken for an agent. One instance answers from one lookup, so a command resolves once.
  class CallerIdentity
    # @!attribute [r] actor
    #   @return [String] "agent" or "person"
    # @!attribute [r] via
    #   @return [Hash, nil] `{"kind", "pane", "session"}` for an agent, nil for a person
    Caller = Struct.new(:actor, :via, keyword_init: true)

    # The caller of a command object built without one: always a person.
    class Person
      # @return [Caller] a person with no `via`
      def current
        PERSON
      end
    end

    PERSON = Caller.new(actor: "person", via: nil).freeze

    # @param lock_holder [Workspace::LockHolder] finds the agent ancestor (#ancestor_agent)
    # @param session_ledger [Workspace::SessionLedger, nil] names the pane's open session
    # @param tmux [Workspace::Tmux, nil] names the pane's tmux server
    # @param providers [Array<Workspace::AgentProvider>] names an agent's kind from its command
    # @param env [Hash] environment lookup, for `TMUX_PANE`
    def initialize(lock_holder:, session_ledger: nil, tmux: nil, providers: AgentProvider.all, env: ENV)
      @lock_holder = lock_holder
      @session_ledger = session_ledger
      @tmux = tmux
      @providers = providers
      @env = env
    end

    # @return [Caller] frozen; a person with `via: nil` when no agent is found or `ps` fails
    def current
      @current ||= resolve.freeze
    end

    private

    def resolve
      process = @lock_holder.ancestor_agent
      return Caller.new(actor: "person", via: nil) unless process
      pane = @env["TMUX_PANE"].to_s.empty? ? nil : @env["TMUX_PANE"]
      Caller.new(actor: "agent", via: {"kind" => kind_of(process), "pane" => pane, "session" => session_in(pane)}.freeze)
    rescue Workspace::Error, SystemCallError
      Caller.new(actor: "person", via: nil)
    end

    def kind_of(process)
      names = [process[:args].to_s.downcase.split.first.to_s, process[:command].to_s.downcase].reject(&:empty?)
      provider = @providers.find do |candidate|
        names.any? { |name| File.basename(name) == candidate.executable || (candidate.path_segment_matching? && name.include?("/#{candidate.executable}/")) }
      end
      provider ? provider.key : "unknown"
    end

    def session_in(pane)
      return nil if pane.nil? || pane.empty? || @session_ledger.nil? || @tmux.nil?
      @session_ledger.open_session_for(pane_id: pane, tmux_server: @tmux.server_pid_for_pane(pane))
    rescue
      nil
    end
  end
end
