# frozen_string_literal: true

module Workspace
  # The daemon worker behind `ai restart`: stops the coding agent in one pane
  # (SIGINT via {AgentStopper}, only when a shell wrapper above it makes the
  # stop safe) and types the kind's resume line, so the conversation picks up
  # where it left off. Modeled on the API-error recovery's stop-then-relaunch
  # ({RecoveryAttemptRunner#restart}), but standalone: it keeps no store, only
  # the {RestartRegistry} claim its desk took.
  #
  # Nothing is signalled before the safety pre-checks pass: a pane waiting on
  # a person (a permission prompt or question) refuses whatever the flags say;
  # an unsubmitted draft in the input box and a mid-turn pane refuse unless
  # "force". Codex has no ready pattern, so its screen can't be checked for a
  # draft: that check surfaces as an `unsupported_agent` warning and the
  # restart goes on.
  #
  # When the stop succeeded but the relaunch did not take (typing, readiness
  # or the SessionStart confirmation), the outcome is `relaunch_failed`: the
  # agent is down and the reply carries the line to type by hand. There is no
  # undo step.
  class AiRestartWorker
    # Seconds a stopped agent has to leave the pane, read once a second.
    STOP_WAIT = 15

    # Reads in a row that must find the pane clear: on one, the wrapper may
    # have only just exited.
    CLEAR_READS = 2

    # Seconds a relaunched agent has to show its prompt.
    READY_WAIT = 60

    # Seconds to wait for a SessionStart that names the relaunched session.
    SESSION_WAIT = 10

    # Seconds between polls.
    POLL_INTERVAL = 1

    # Longest relaunch wait a caller may ask for, in seconds.
    MAX_TIMEOUT = 600

    # @param panes [Workspace::PaneFactory] builds the pane to read, press a key in and type into
    # @param workspace [String] the workspace the daemon serves; events go under it
    # @param session_name [String] the workspace's tmux session
    # @param monitor [Workspace::SessionMonitor, nil] the pane facts the pre-checks read; nil refuses every restart
    # @param pane_details [#call] answers the details of every pane of the session (+:id+, +:window+, +:index+,
    #   +:pid+, +:command+, +:cwd+)
    # @param detector [Workspace::AgentDetector] names the agent in a pane, for the stop and the readiness wait
    # @param stopper [Workspace::AgentStopper] finds the agent's process and sends the SIGINT
    # @param process_tree [Workspace::ProcessTree] the fresh snapshots the process checks read
    # @param readiness [Workspace::AgentReadiness] waits for the relaunched agent
    # @param resume_command [Workspace::AgentResumeCommand] builds the relaunch line
    # @param delivery_lock [Mutex] held while the line is typed, shared with the daemon's other deliveries
    # @param registry [Workspace::RestartRegistry] releases the pane's claim when the run ends
    # @param event_log [Workspace::EventLog, nil] where every attempt is recorded; nil records nothing
    # @param idle_prompt_check [Workspace::IdlePromptCheck] the draft and busy-row check
    # @param clock [#now] time source
    # @param sleeper [#call] sleeps the given seconds
    # @param logger [Workspace::Logger] debug logger
    # @param error_output [IO] where a failed run is reported for a caller that didn't wait
    def initialize(panes:, workspace:, session_name:, monitor:, pane_details:, detector:, stopper:, process_tree:,
      readiness:, resume_command:, delivery_lock:, registry:, event_log: nil, idle_prompt_check: IdlePromptCheck.new,
      clock: Time, sleeper: ->(seconds) { sleep(seconds) }, logger: Workspace::Logger.new, error_output: $stderr)
      @panes = panes
      @workspace = workspace
      @session_name = session_name
      @monitor = monitor
      @pane_details = pane_details
      @detector = detector
      @stopper = stopper
      @process_tree = process_tree
      @readiness = readiness
      @resume_command = resume_command
      @delivery_lock = delivery_lock
      @registry = registry
      @event_log = event_log
      @idle_prompt_check = idle_prompt_check
      @clock = clock
      @sleeper = sleeper
      @logger = logger
      @error_output = error_output
    end

    # Runs one restart on the worker thread, the way {RestartRunner#run} does:
    # answers on the caller's connection when it waited, reports a failure on
    # the daemon's stderr, and releases the claim before the caller hears the
    # outcome.
    #
    # @param started [Hash] the desk's "started" reply (+"pane"+, +"pane_id"+)
    # @param message [Hash] the +ai_restart+ message (+"force"+, +"resume"+, +"timeout"+)
    # @param client [#puts, #close, nil] the connection of a caller that waits
    def run(started, message, client)
      result = begin
        call(pane_id: started["pane_id"], force: message["force"] == true, resume: message["resume"],
          timeout: message["timeout"])
      rescue => e
        # The attempt still happened, so it still leaves its one line. Where
        # it stopped is unknown: a raise after the SIGINT would be misreported
        # as a stop, so neither is claimed.
        record(started["pane_id"], kind: nil, mode: nil, session_before: nil, session_after: nil,
          force: message["force"] == true, outcome: "internal_error", stopped: nil, relaunched: nil,
          message: e.message, typed: nil, warning: nil)
        {"ok" => false, "error" => "internal_error", "message" => e.message}
      end
      result = {"pane" => started["pane"]}.merge(result)
      @error_output.puts "workspace agent: ai_restart for pane #{started["pane"]}: #{result["message"]}" unless result["ok"]
      # Released before the caller hears the outcome, so a follow-up restart
      # the moment it does isn't refused as already running.
      @registry.release(started["pane_id"])
      reply_to(client, result)
    ensure
      begin
        client&.close
      rescue IOError, SystemCallError
        nil
      end
      @registry.release(started["pane_id"])
    end

    # Stops the pane's agent and types its resume line.
    #
    # @param pane_id [String] tmux pane id (e.g. "%18")
    # @param force [Boolean] restart a pane that holds a draft or is mid-turn
    # @param resume [String, nil] a session id the caller named with `--resume`;
    #   nil lets the snapshot's session id decide, and none continues
    # @param timeout [Numeric, nil] longest wait for the relaunched agent, in seconds
    # @return [Hash] "ok" and "status"/"error", with "pane" and "pane_id"; a
    #   "warning" message and "warning_code" when the restart went on although
    #   the draft check couldn't run (codex has no ready pattern)
    def call(pane_id:, force: false, resume: nil, timeout: nil)
      facts = precheck_facts(pane_id)
      refusal, warning = precheck_refusal(facts, pane_id, force: force)
      return refusal if refusal

      kind = facts[:kind]
      target = pane_target(pane_id)

      agent, tree, refusal = find_live_agent(pane_id, kind, pane_pid: facts[:pane_pid])
      return refusal if refusal

      unless @stopper.restartable?(pid: agent[:pid], pane_pid: facts[:pane_pid], tree: tree)
        return refuse(pane_id, kind: kind, target: target, code: "unsupported_agent", force: force,
          message: "the agent in pane #{target} can't be stopped safely: no shell wrapper above it to fall back to")
      end

      line, refusal = relaunch_line(facts, pane_id, kind, agent, resume: resume)
      return refusal if refusal

      stopped = @stopper.stop(pid: agent[:pid], started: agent[:started], pane_pid: facts[:pane_pid])
      unless stopped == :signalled
        return refuse(pane_id, kind: kind, target: target, code: "agent_stopped", force: force, stopped: false,
          message: "the agent in pane #{target} #{(stopped == :stale) ? "changed since it was found" : "is not running"}")
      end

      session_before = facts[:session_id]
      outcome = relaunch(pane_id, line, kind: kind, session_before: session_before, timeout: timeout, force: force,
        target: target, pane_pid: facts[:pane_pid])
      result = outcome || succeed(pane_id, kind: kind, mode: line[:mode], session_before: session_before,
        session_after: session_id_now(pane_id), force: force, warning: warning&.dig(:code))
      if warning
        result["warning"] = warning[:message]
        result["warning_code"] = warning[:code]
      end
      result
    end

    private

    # The pane's facts, rescanning once when the monitor hasn't classified it.
    #
    # @return [Hash, nil] {SessionMonitor#delivery_facts}
    def precheck_facts(pane_id)
      facts = @monitor&.delivery_facts(pane_id)
      return facts if facts && facts[:kind]

      @monitor&.rescan_pane(pane_id)
      @monitor&.delivery_facts(pane_id) || facts
    end

    # The safety pre-checks, before any signal. Every refusal is recorded here.
    #
    # @return [Array(Hash, Hash, nil)] a refusal Hash (nil when none was found) and
    #   the warning to carry on the reply when the restart goes on, +{code:, message:}+
    #   (nil for most)
    def precheck_refusal(facts, pane_id, force:)
      unless facts
        return [refuse(pane_id, kind: nil, target: pane_id, code: "pane_not_ready", force: force,
          message: "the session monitor hasn't seen pane #{pane_id} yet; try again in a few seconds",
          details: {reason: "unknown"}), nil]
      end

      target = pane_target(pane_id)
      if facts[:kind] == "shell"
        return [refuse(pane_id, kind: "shell", target: target, code: "not_an_agent", force: false,
          message: "pane #{target} is running a shell, not a coding agent"), nil]
      end
      if facts[:state] == "waiting"
        return [refuse(pane_id, kind: facts[:kind], target: target, code: "pane_waiting", force: force,
          message: "pane #{target}'s agent waits on a person (a permission prompt or a question); answer it first"), nil]
      end

      check = @idle_prompt_check.refusal(@monitor.typing_facts(pane_id), styled_screen(pane_id))
      return [nil, nil] unless check

      case check[:reason]
      when "input_not_empty"
        return [nil, nil] if force
        [refuse(pane_id, kind: facts[:kind], target: target, code: "pane_has_draft", force: force,
          message: "pane #{target}'s input box holds a draft the restart would destroy; pass --force to discard it"), nil]
      when "turn_started", "no_input_prompt"
        return [nil, nil] if force
        [refuse(pane_id, kind: facts[:kind], target: target, code: "pane_busy", force: force,
          message: "pane #{target} is mid-turn; wait for the turn to end or pass --force to stop the agent anyway"), nil]
      when "unsupported_agent"
        # Codex: no ready pattern, so no dialog or draft can be ruled out. The
        # restart goes on; the reply warns that the check couldn't run.
        [nil, {code: check[:reason], message: check[:message]}]
      when "question_open"
        [refuse(pane_id, kind: facts[:kind], target: target, code: "pane_waiting", force: force,
          message: "pane #{target}'s agent shows a question typed text would answer; answer it first"), nil]
      else
        [refuse(pane_id, kind: facts[:kind], target: target, code: "pane_not_ready", force: force,
          message: "pane #{target} can't be checked for typed text safely now (#{check[:reason]})",
          details: {reason: check[:reason]}), nil]
      end
    end

    # @return [Array] the agent found (+:pid+, +:started+, +:flags+), the tree it was read
    #   from, and a refusal Hash (nil when one was found)
    def find_live_agent(pane_id, kind, pane_pid:)
      tree = @process_tree.snapshot
      provider = AgentProvider.find(kind.to_s)
      target = pane_target(pane_id)
      found = @stopper.find_agent(pane_pid: pane_pid, detector: @detector, tree: tree, provider: provider)
      unless found
        return [nil, tree, refuse(pane_id, kind: kind, target: target, code: "not_an_agent", force: false,
          message: "no #{provider.label} process is running in pane #{target}")]
      end

      [found, tree, nil]
    end

    # Builds the relaunch line before anything is signalled. The snapshot's
    # session id prefers `--resume <id>`; none, or a caller's `--resume` with
    # no id usable, continues (the kind's other resume form). Flags come from
    # the live process; flags that can't be read at all are carried as none,
    # with a warning — the safe side, since a missing flag costs permission
    # prompts where an invented one bypasses them.
    #
    # @return [Array(Hash, nil)] +{command:, mode:}+ and no refusal
    # @return [Array(nil, Hash)] nil and a refusal (nothing was built)
    def relaunch_line(facts, pane_id, kind, agent, resume:)
      id = resume || facts[:session_id]
      mode = id&.match?(AgentResumeCommand::SESSION_ID) ? :resume : :continue
      line = @resume_command.call(workspace: @workspace, cwd: pane_cwd(pane_id), kind: kind, session_id: id,
        flags: agent[:flags], mode: mode)
      if line.nil? && mode == :resume
        # The snapshot's id isn't a session id (or the flags couldn't be
        # read): retry continue, whose flags can only fail the same way.
        mode = :continue
        line = @resume_command.call(workspace: @workspace, cwd: pane_cwd(pane_id), kind: kind, session_id: nil,
          flags: agent[:flags], mode: mode)
      end
      if line.nil?
        return [nil, refuse(pane_id, kind: kind, target: pane_target(pane_id), code: "relaunch_failed", force: false,
          stopped: false,
          details: {"stopped" => false, "relaunched" => false},
          message: "no resume line could be built for pane #{pane_target(pane_id)} (no usable session id or flags); nothing was stopped")]
      end

      [{command: line, mode: mode}, nil]
    end

    # The stop-then-relaunch steps after the pre-checks: wait for the agent to
    # leave, type the line, wait for readiness, wait for the new session.
    #
    # @return [Hash, nil] the `relaunch_failed` reply, or nil when the relaunch took
    def relaunch(pane_id, line, kind:, session_before:, timeout:, force:, target:, pane_pid:)
      unless await_exit(pane_id)
        return relaunch_failed(pane_id, kind: kind, mode: line[:mode], session_before: session_before, force: force,
          typed: false, command: line[:command],
          message: "the agent in pane #{target} was stopped but never left the pane; type this to relaunch it: #{line[:command]}")
      end

      typed = @delivery_lock.synchronize do
        pane = @panes.for(pane_id)
        next false if pane.is_a?(Symbol) || !pane.send_key("C-u")
        pane.deliver(line[:command]).landed?
      end
      unless typed
        return relaunch_failed(pane_id, kind: kind, mode: line[:mode], session_before: session_before, force: force,
          typed: false, command: line[:command],
          message: "the agent in pane #{target} was stopped but the relaunch line could not be typed; type this by hand: #{line[:command]}")
      end

      ready = @readiness.wait(@session_name, deadline: @readiness.deadline_in(timeout || READY_WAIT), only_pane: pane_id,
        detector: @detector)
      unless ready.ready?
        return relaunch_failed(pane_id, kind: kind, mode: line[:mode], session_before: session_before, force: force,
          typed: true, command: line[:command],
          message: "the relaunch line was typed into pane #{target} but no ready agent appeared within #{timeout || READY_WAIT}s; " \
            "check the pane, or type this by hand: #{line[:command]}")
      end

      session = confirm_session(pane_id, session_before)
      if session.nil?
        return relaunch_failed(pane_id, kind: kind, mode: line[:mode], session_before: session_before, force: force,
          typed: true, command: line[:command],
          message: "the relaunch line was typed into pane #{target} but no SessionStart confirmed a new session within " \
            "#{SESSION_WAIT}s; check the pane, or type this by hand: #{line[:command]}")
      end
      nil
    end

    # Waits for the stopped agent to leave the pane, read twice in a row.
    #
    # @return [Boolean]
    def await_exit(pane_id)
      deadline = @clock.now + STOP_WAIT
      clear_reads = 0
      loop do
        detail = pane_detail(pane_id)
        if detail && @stopper.pane_clear?(pane_pid: detail[:pid], command: detail[:command], detector: @detector,
          tree: @process_tree.snapshot)
          clear_reads += 1
          return true if clear_reads >= CLEAR_READS
        else
          clear_reads = 0
        end
        return false if @clock.now >= deadline
        @sleeper.call(POLL_INTERVAL)
      end
    end

    # Waits for the SessionStart that names the relaunched session: a session
    # id that differs from the one the pane had, or any when none was known. A
    # pane whose hooks don't reach the daemon can never confirm this way, so
    # the wait is skipped and readiness stands as the confirmation.
    #
    # @return [String, :skipped, nil] the new session id, or :skipped when the
    #   pane's hooks can't confirm one, or nil when the wait ran out
    def confirm_session(pane_id, session_before)
      return :skipped if session_before.nil? || !@monitor&.delivery_facts(pane_id)&.dig(:hooks)
      deadline = @clock.now + SESSION_WAIT
      loop do
        id = session_id_now(pane_id)
        return id if id && id != session_before
        return nil if @clock.now >= deadline
        @sleeper.call(POLL_INTERVAL)
      end
    end

    def session_id_now(pane_id)
      @monitor&.delivery_facts(pane_id)&.dig(:session_id)
    end

    def pane_detail(pane_id)
      @pane_details.call.find { |d| d[:id] == pane_id }
    end

    def pane_cwd(pane_id)
      pane_detail(pane_id)&.dig(:cwd)
    end

    def pane_target(pane_id)
      detail = pane_detail(pane_id)
      detail ? "#{detail[:window]}.#{detail[:index]}" : pane_id
    end

    def styled_screen(pane_id)
      pane = @panes.for(pane_id)
      pane.capture_styled unless pane.is_a?(Symbol)
    end

    def relaunch_failed(pane_id, kind:, mode:, session_before:, force:, typed:, message:, command: nil)
      record(pane_id, kind: kind, mode: mode, session_before: session_before, session_after: nil, force: force,
        outcome: "relaunch_failed", stopped: true, relaunched: false, message: message, typed: typed)
      {"ok" => false, "error" => "relaunch_failed", "message" => message, "stopped" => true, "relaunched" => false,
       "details" => {"stopped" => true, "relaunched" => false, "typed" => typed, "command" => command}.compact}
    end

    def succeed(pane_id, kind:, mode:, session_before:, session_after:, force:, warning: nil)
      record(pane_id, kind: kind, mode: mode, session_before: session_before, session_after: session_after,
        force: force, outcome: "restarted", stopped: true, relaunched: true, message: nil, typed: true,
        warning: warning)
      {"ok" => true, "status" => "restarted", "kind" => kind, "mode" => mode.to_s,
       "session_before" => session_before, "session_after" => session_after}
    end

    # A refusal before any signal: the agent is left exactly as it was.
    def refuse(pane_id, kind:, target:, code:, force:, message:, stopped: false, details: nil)
      record(pane_id, kind: kind, mode: nil, session_before: nil, session_after: nil, force: force,
        outcome: code, stopped: stopped, relaunched: false, message: message, typed: false)
      reply = {"ok" => false, "error" => code, "message" => message, "pane" => target, "pane_id" => pane_id}
      reply["details"] = details if details
      reply
    end

    # The one `ai_restart` line this worker writes for its attempt: its
    # pre-check refusals, its success and its `relaunch_failed` outcome. The
    # desk writes its own refusals, so no path writes twice.
    def record(pane_id, kind:, mode:, session_before:, session_after:, force:, outcome:, stopped:, relaunched:,
      message:, typed:, warning: nil)
      data = {pane: pane_id, workspace: @workspace, kind: kind, mode: mode, outcome: outcome,
              stopped: stopped, relaunched: relaunched, typed: typed, force: force}
      data[:warning] = warning unless warning.nil?
      data[:session_before] = session_before unless session_before.nil?
      data[:session_after] = session_after unless session_after.nil?
      data[:message] = message unless message.nil?
      @event_log&.record(type: "ai_restart", project: @workspace, data: data)
      nil
    end

    def reply_to(client, payload)
      client&.puts(payload.to_json)
      nil
    rescue SystemCallError, IOError => e
      @logger.debug { "no one was listening for the reply: #{e.message}" }
      nil
    end
  end
end
