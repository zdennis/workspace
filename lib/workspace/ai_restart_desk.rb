# frozen_string_literal: true

module Workspace
  # The agent daemon's side of an +ai_restart+ message: checks it, claims the
  # named pane ({RestartRegistry}) and starts the worker that stops the agent
  # and types its resume line ({AiRestartWorker}). Modeled on
  # {AgentdRestartDesk}, without the prompt and the /clear confirmation: the
  # resume line needs no prompt, and no conversation is cleared.
  #
  # Nothing here guesses the pane: the caller names it, as +restart_agent+
  # requires. Everything that can be checked at once is checked before
  # replying: the pane exists, runs a restartable agent, and no other restart
  # holds it. The waiting, stopping and typing then happen on a worker thread,
  # so the accept loop keeps serving hook events meanwhile. With "wait", the
  # worker sends the outcome on the caller's connection instead of an
  # immediate "started" reply.
  #
  # Every refusal this desk writes records its one `ai_restart` event line;
  # the worker records its own, so no path writes twice.
  class AiRestartDesk
    # Longest relaunch wait an ai_restart message may ask for, in seconds.
    MAX_TIMEOUT = AiRestartWorker::MAX_TIMEOUT

    # A pane named as "window.pane", optionally prefixed with its session.
    PANE_TARGET = /\A(?:(?<session>[^:]+):)?(?<window>\d+)\.(?<index>\d+)\z/
    private_constant :PANE_TARGET

    # The kinds whose agent can be stopped and relaunched: the providers
    # marked restartable, and a pane not identified yet (let through, as
    # restart_agent does).
    RESTARTABLE_KINDS = AgentProvider.restartable_kinds.freeze
    private_constant :RESTARTABLE_KINDS

    # @param workspace [String] the workspace the daemon serves; a +session:window.pane+ target may name it
    # @param session_name [String] the workspace's tmux session
    # @param pane_details [#call] answers the details of every pane of the session (+:id+, +:window+, +:index+)
    # @param monitor [Workspace::SessionMonitor, nil] says what each pane runs; nil refuses every restart
    # @param registry [Workspace::RestartRegistry] holds the pane's claim and starts the worker thread
    # @param runner [Workspace::AiRestartWorker] runs one restart on the worker thread
    # @param event_log [Workspace::EventLog, nil] where a refusal is recorded; nil records none
    # @param logger [Workspace::Logger] debug logger
    def initialize(workspace:, session_name:, pane_details:, monitor:, registry:, runner:, event_log: nil,
      logger: Workspace::Logger.new)
      @workspace = workspace
      @session_name = session_name
      @pane_details = pane_details
      @monitor = monitor
      @registry = registry
      @runner = runner
      @event_log = event_log
      @logger = logger
    end

    # Answers one +ai_restart+ message: an error reply, or a "started" reply
    # (unless the caller waits) and a worker started on the claimed pane.
    #
    # @param message [Hash] the parsed message: +"pane"+, and optional +"force"+,
    #   +"wait"+, +"resume"+ and +"timeout"+
    # @param client [#puts, #close, nil] the connection to answer on
    # @return [Symbol, nil] +:handed_off+ when the worker owns +client+
    def handle(message, client)
      started, error = start(message)
      return reply_to(client, error) if error

      pane_id = started["pane_id"]
      spawned = false
      begin
        wait = message["wait"] == true
        reply_to(client, started) unless wait
        @registry.start_worker(pane_id) do
          @runner.run(started, message, wait ? client : nil)
        end
        spawned = true
      ensure
        # A pane left claimed with no worker would refuse every later
        # restart on it until the daemon restarts.
        @registry.abandon_pending(pane_id) unless spawned
      end
      wait ? :handed_off : nil
    end

    # @return [Hash, nil] the +internal_error+ reply when the daemon has no worker for
    #   +ai_restart+ yet (its parts builder was given no worker factory)
    def self.unavailable
      AgentProtocol.error("internal_error", "this agent daemon has no ai_restart worker")
    end

    private

    # Validates an ai_restart message and claims its pane.
    #
    # @return [Array(Hash, Hash)] the "started" reply, or nil and the error reply
    def start(message)
      timeout = timeout_for(message["timeout"])
      unless timeout
        return [nil, record_refusal("bad_timeout",
          "\"timeout\" must be a number of seconds from 1 to #{MAX_TIMEOUT}")]
      end

      detail, refusal = resolve_pane(message["pane"])
      return [nil, refusal] if refusal
      pane_id = detail[:id]
      target = "#{detail[:window]}.#{detail[:index]}"

      kind = @monitor&.pane_kind(pane_id)
      if kind.nil?
        # The agent may have started since the last scan; look once more.
        @monitor&.rescan_pane(pane_id)
        kind = @monitor&.pane_kind(pane_id)
      end
      if kind == "shell"
        return [nil, refuse(pane_id, target, "not_an_agent",
          "pane #{target} (#{pane_id}) is running a shell, not a coding agent")]
      end
      if kind && !RESTARTABLE_KINDS.include?(kind)
        label = AgentProvider.find(kind)&.label || kind
        return [nil, refuse(pane_id, target, "unsupported_agent",
          "pane #{target} (#{pane_id}) is running #{label}; ai_restart only restarts Claude Code and Codex")]
      end

      claimed = @registry.claim_pending(pane_id)
      unless claimed
        return [nil, refuse(pane_id, target, "restart_in_progress",
          "a restart is already running on pane #{target}")]
      end

      [AgentProtocol.ok(status: "started", pane: target, pane_id: pane_id), nil]
    end

    def error(code, message)
      AgentProtocol.error(code, message)
    end

    # A desk refusal that named no resolvable pane (a bad timeout, or a pane
    # spec that matches nothing): the error reply, plus the one `ai_restart`
    # event line for the attempt, carrying no pane.
    def record_refusal(code, message)
      @event_log&.record(type: "ai_restart", project: @workspace,
        data: {pane: nil, workspace: @workspace, kind: nil, mode: nil, outcome: code,
               stopped: false, relaunched: false, typed: false, force: nil, message: message})
      error(code, message)
    end

    # A desk refusal: the reply, plus the one `ai_restart` event line for the attempt.
    def refuse(pane_id, target, code, message)
      @event_log&.record(type: "ai_restart", project: @workspace,
        data: {pane: pane_id, workspace: @workspace, kind: nil, mode: nil, outcome: code,
               stopped: false, relaunched: false, typed: false, force: nil, message: message})
      error(code, message).merge("pane" => target, "pane_id" => pane_id)
    end

    # @return [Numeric, nil] the relaunch timeout, the default when absent,
    #   or nil when the value is out of range
    def timeout_for(value)
      return AiRestartWorker::READY_WAIT if value.nil?
      return nil unless value.is_a?(Numeric) && value >= 1 && value <= MAX_TIMEOUT
      value
    end

    # Resolves an explicit pane: a tmux pane id ("%12"), "window.pane"
    # ("0.1"), "session:window.pane", or a bare pane index in window 0.
    #
    # @return [Array(Hash, Hash)] the pane's details, or nil and an error reply
    def resolve_pane(spec)
      spec = spec.to_s.strip
      if spec.empty?
        return [nil, record_refusal("missing_pane",
          "ai_restart needs a \"pane\": a pane id (%12), window.pane (0.1), or a pane index")]
      end

      details = @pane_details.call
      detail =
        if spec.match?(Workspace::TmuxPane::PANE_ID)
          details.find { |d| d[:id] == spec }
        elsif (match = PANE_TARGET.match(spec))
          session = match[:session]
          if session && ![@session_name, @workspace].any? { |own| WorkspaceName.same?(own, session) }
            return [nil, record_refusal("wrong_session",
              "pane #{spec} is not in this workspace's tmux session (#{@session_name})")]
          end
          details.find { |d| d[:window] == match[:window].to_i && d[:index] == match[:index].to_i }
        elsif spec.match?(/\A\d+\z/)
          details.find { |d| d[:window] == 0 && d[:index] == spec.to_i }
        else
          return [nil, record_refusal("bad_pane",
            "#{spec.inspect} is not a pane id (%12), window.pane (0.1), session:window.pane, or a pane index")]
        end
      unless detail
        return [nil, record_refusal("no_such_pane", "no pane #{spec} in tmux session #{@session_name}")]
      end
      [detail, nil]
    end

    # Answers on the connection the message arrived on. A fire-and-forget
    # sender that has already hung up is not an error worth reporting.
    def reply_to(client, payload)
      client&.puts(payload.to_json)
      nil
    rescue SystemCallError, IOError => e
      @logger.debug { "no one was listening for the reply: #{e.message}" }
      nil
    end
  end
end
