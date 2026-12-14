# frozen_string_literal: true

module Workspace
  # The agent daemon's side of an +interrupt_turn+ message: presses the agent's
  # interrupt keys once in a pane whose turn the monitor marked as hung
  # ({SessionMonitor#turn_stuck?}), for the workflow run the pane is bound to.
  #
  # It only presses. It types no text, never presses again and signals no
  # process, and a press says nothing about whether the agent came back.
  #
  # The mark can outlast the hang: it stays while a dialog is open, and Escape
  # would answer that dialog. So under the pane's restart claim and the daemon's
  # delivery lock everything is read again just before the press, the screen
  # included. Every refusal means no key was pressed.
  class TurnInterruptDesk
    # @param panes [Workspace::PaneFactory] looks the pane up
    # @param session_name [String] the workspace's tmux session, for messages
    # @param monitor [Workspace::SessionMonitor] says whether the pane's turn is marked as hung, and its facts
    # @param registry [Workspace::RestartRegistry] holds the pane against a restart meanwhile
    # @param delivery_lock [Mutex] held while checking and pressing, shared with the daemon's deliveries
    # @param run_of [#call] given a pane id, the id of the workflow run whose step that pane works on, or nil
    # @param run_store [Workspace::WorkflowRunStore] says whether that run is paused or over
    # @param idle_prompt_check [Workspace::IdlePromptCheck] reads a running turn off the screen
    # @param providers [Array<Workspace::AgentProvider>] the known agents
    # @param logger [Workspace::Logger] debug logger
    def initialize(panes:, session_name:, monitor:, registry:, delivery_lock:, run_of:, run_store:,
      idle_prompt_check: IdlePromptCheck.new, providers: AgentProvider.all, logger: Workspace::Logger.new)
      @panes = panes
      @session_name = session_name
      @monitor = monitor
      @registry = registry
      @delivery_lock = delivery_lock
      @run_of = run_of
      @run_store = run_store
      @idle_prompt_check = idle_prompt_check
      @providers = providers
      @logger = logger
    end

    # Handles an "interrupt_turn" message. It waits for the delivery lock and
    # reads the screen, so it runs on a worker thread.
    #
    # @param message [Hash] carries "pane_id" and "run_id"
    # @return [Hash] +ok+ with the +keys+ pressed, or the refusal
    def interrupt(message)
      pane_id, run_id = message.values_at("pane_id", "run_id")
      unless [pane_id, run_id].all? { |id| id.is_a?(String) && !id.empty? }
        return AgentProtocol.error("usage", "interrupt_turn needs a pane_id and a run_id; nothing was pressed")
      end
      return not_marked(pane_id) unless @monitor.turn_stuck?(pane_id)

      claim = @registry.claim_for_queue(pane_id)
      unless claim
        return refusal(pane_id, "restart_in_progress",
          "a restart, a recovery or a --clear-first prompt holds pane #{pane_id}")
      end
      begin
        @delivery_lock.synchronize { check_and_press(pane_id, run_id) }
      ensure
        @registry.release(pane_id, claim)
      end
    end

    private

    # The monitor's facts are asked for after the slower tmux reads, so they are
    # the newest thing known when the key goes out.
    def check_and_press(pane_id, run_id)
      pane = @panes.call(pane_id)
      if pane == :unlisted
        return refusal(pane_id, "pane_not_ready", "tmux listed no panes for session #{@session_name}", reason: "unknown")
      end
      return refusal(pane_id, "no_such_pane", "no pane #{pane_id} in tmux session #{@session_name}") if pane == :gone
      unless @run_of.call(pane_id) == run_id
        return refusal(pane_id, "run_unbound", "pane #{pane_id} is not bound to a step of run #{run_id}")
      end

      refused = run_refusal(pane_id, run_id)
      return refused if refused

      screen = pane.capture_styled
      facts = @monitor.typing_facts(pane_id)
      return not_marked(pane_id) unless facts && @monitor.turn_stuck?(pane_id)

      refused = waiting_refusal(pane_id, facts) || screen_refusal(pane_id, facts[:kind], screen)
      return refused if refused

      keys = @providers.find { |provider| provider.key == facts[:kind] }&.interrupt_keys.to_a
      return refusal(pane_id, "no_interrupt_key", "workspace knows no interrupt key for #{facts[:kind]}") if keys.empty?
      press(pane, keys)
    end

    # A person may have paused the run, or ended it, while the message waited for the lock.
    def run_refusal(pane_id, run_id)
      run = @run_store.run(run_id)
      if WorkflowRunStore::TERMINAL_STATES.include?(run.state)
        refusal(pane_id, "run_not_active", "run #{run_id} has ended (#{run.state})")
      elsif run.paused
        refusal(pane_id, "run_paused", "run #{run_id} is paused")
      end
    rescue Workspace::Error, SystemCallError => e
      refusal(pane_id, "unknown_run", "run #{run_id} can't be read (#{e.message.lines.first.to_s.strip})")
    end

    def waiting_refusal(pane_id, facts)
      question = (facts[:open_tools] & TypingSafety::QUESTION_TOOLS).first
      if question
        refusal(pane_id, "pane_waiting", "pane #{pane_id} waits on a person (it shows #{question})", reason: "question_open")
      elsif facts[:state] == "waiting"
        refusal(pane_id, "pane_waiting", "pane #{pane_id} waits on a permission prompt or a question", reason: "waiting")
      end
    end

    def screen_refusal(pane_id, kind, screen)
      case @idle_prompt_check.turn_reading(kind, screen)
      when :running then nil
      when :clear
        refusal(pane_id, "turn_not_stuck", "pane #{pane_id}'s screen shows no running turn now", reason: "no_running_turn")
      else
        refusal(pane_id, "pane_not_ready", "pane #{pane_id}'s input box isn't on screen (a dialog may be open)",
          reason: "no_input_prompt")
      end
    end

    def press(pane, keys)
      keys.each_with_index do |key, sent|
        next if pane.send_key(key)
        return AgentProtocol.error("not_delivered", "tmux could not press #{key} in pane #{pane.id} " \
          "(#{sent} of #{keys.size} keys pressed)", pane_id: pane.id, keys_sent: sent)
      end
      @logger.debug { "interrupt turn: pressed #{keys.join(", ")} in #{@session_name} #{pane.id}" }
      AgentProtocol.ok(status: "interrupted", pane_id: pane.id, keys: keys)
    end

    def not_marked(pane_id)
      refusal(pane_id, "turn_not_stuck", "the turn in pane #{pane_id} is not marked as hung", reason: "not_marked")
    end

    def refusal(pane_id, code, message, **extra)
      AgentProtocol.error(code, "#{message}; nothing was pressed", pane_id: pane_id, **extra)
    end
  end
end
