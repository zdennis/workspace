require "rbconfig"
require "fileutils"

module Workspace
  # Tells a person about a workflow run through the project's `alerts.notify`
  # command, for the events named in `alerts.workflow` (`gate`, `failed`,
  # `stalled`, `finished`). With `alerts.workflow` unset nothing runs.
  #
  # {WorkflowRunChange#call} calls {#marks} on the run inside its lock
  # before a change and {#episodes} on the changed run, still inside it, and owes each
  # episode in the run file; once the lock is given up it sends each with {#send_episode}.
  # An event is the difference between the two marks, so it is owed once, by the change
  # that started it, however often the run is read or swept afterwards; a crash before
  # the send leaves the owed episode for the tick or the sweep ({WorkflowRunChange#settle_owed}),
  # so an alert may come twice but is not lost. Nothing here needs the agent daemon.
  #
  # A stall whose attempt has an automatic restart under way (see {WorkflowTransitions.infra_retry}) is left out of
  # {#marks}, so `stalled` does not fire for it; once the restarts give up the stall shows and the alert fires once.
  #
  # A step whose line could not be typed, and that nothing will type again ({WorkflowTransitions.undelivered}), is a
  # `stalled` event too, once for each attempt, with the delivery's error code as its reason and cause.
  #
  # A hung turn (`turn_stuck`) is a new stall for each pane it is found in: a second hang in the same pane of one attempt
  # sends nothing more, one in another pane does.
  #
  # Each episode also writes one `workflow_alert` line to the lifecycle event log when one is given (one per new stall
  # cause), whether or not a notify command is set, so a reader sees the alert without the command.
  #
  # An agent that stopped for input (`waiting_agent_input`) is a `failed` event too, once for each question. When the
  # agent ran `workspace ask` itself in that turn (`details.agent_asked`), the ask already ran the notify command, so
  # only the line is written. A review that stopped the run ({WorkflowTransitions::REVIEW_STOPS}) is a `failed` event
  # as well, once for each stop; a rejected round that is tried again is not. So is a step its `before:` check kept
  # from starting, once for each stop, a resume that fails the check again included.
  #
  # The command gets the alert only as `WORKSPACE_ALERT_*` environment
  # variables. Their values come from the run file, so they are escaped for a
  # terminal and cut short. The run's suggested next action is never passed on.
  # The caller never waits on the command and never outlives its time limit:
  # {#deliver} starts a detached supervisor process (`ruby -e`, loading
  # {Notifier}) in its own process group, which runs the command with the
  # notifier's time limit and group kill and then exits. The command line
  # carries only the notify command (the user's own) and the limit; the alert
  # reaches it as environment variables. Each supervisor is bounded by its own
  # limit, so no cap on how many run is needed. A failure to start one is a
  # line on the error stream, never an error; the supervisor's own reports go
  # to +log_path+.
  class WorkflowAlerts
    # The type of the line {#fire} writes to the lifecycle event log for each alert episode.
    EVENT_TYPE = "workflow_alert"

    # The names `alerts.workflow` accepts.
    EVENTS = %w[gate failed stalled finished unreadable_run].freeze

    # The {WorkflowTransitions.infra_retry} states in which a stall's `stalled` alert is held back.
    HELD_STATES = %i[waiting due claimed stale_claim].freeze

    # The step reason codes that count as a `failed` alert and share one mark, so a step that goes from one to another is told of once.
    FAILED_CODES = %w[failed_check budget_spent run_timed_out turn_ended_incomplete].freeze

    # The reason code of a step whose agent stopped for input. Also a `failed` alert, with a mark of its own for each question.
    AGENT_INPUT_CODE = "waiting_agent_input"

    # The longest an environment value is, in characters.
    MAX_VALUE = 200

    # Seconds a notify command may run before the supervisor stops it.
    TIMEOUT = Notifier::DEFAULT_TIMEOUT

    # The log is renamed to `<log>.1` (replacing an older one) once it passes this many bytes, so two files at most are kept.
    MAX_LOG_BYTES = 1024 * 1024

    # The supervisor's program: runs ARGV's command under the limit with the alert's variables, then waits for it.
    SUPERVISOR = <<~RUBY.freeze
      require ARGV.shift
      timeout = Float(ARGV.shift)
      notifier = Workspace::Notifier.new(command: ARGV.shift, timeout: timeout, label: "workspace workflow")
      notifier.notify(ENV.select { |name, _| name.start_with?("WORKSPACE_ALERT") })
      notifier.wait
    RUBY

    # The sweep's mark for a line it begins to type again. Left out of the stalls: the retry is under way, and one
    # that then waits for a lock would otherwise alert.
    RETRIED_CAUSE = "undelivered"

    # One event a change started: +step+ is nil for an event of the run's current step, and +causes+ are the new stall
    # causes it tells of (empty for any other event). +undelivered+ marks the `stalled` episode of a line nothing will
    # type again, whose one cause is the delivery's error code; the sweep's stalls are not.
    Episode = Data.define(:event, :step, :causes, :undelivered) do
      def initialize(event:, step: nil, causes: [], undelivered: false) = super

      alias_method :undelivered?, :undelivered
    end
    private_constant :Episode

    # @param alert_config [Workspace::AlertConfig] reads `alerts.notify` and `alerts.workflow`
    # @param log_path [String, nil] where the supervisor's reports go (nil discards them)
    # @param timeout [Numeric] seconds a notify command may run
    # @param spawner [#call] starts a detached process: `(argv, env, log_path)`; injected for tests
    # @param clock [#call] returns the current Time, which a restart's claim age is judged at
    # @param error_output [IO] where a problem starting the alert is reported
    # @param event_log [Workspace::EventLog, nil] gets one `workflow_alert` line per episode
    def initialize(alert_config:, log_path: nil, timeout: TIMEOUT, spawner: nil, error_output: $stderr, clock: -> { Time.now }, event_log: nil)
      @alert_config = alert_config
      @log_path = log_path
      @timeout = timeout
      @spawner = spawner || method(:spawn_detached)
      @error_output = error_output
      @clock = clock
      @event_log = event_log
    end

    # What a run stands in now, for {#fire} to compare with a later reading.
    # Reads only the stored run.
    #
    # @param run [WorkflowRun, Hash{String=>Object}] a stored run
    # @return [Hash{Symbol=>Object}]
    def marks(run)
      run = WorkflowRun.from_h(run)
      step = run.current
      swept = WorkflowEngine.sweep_marks(run.to_h)
      marked = {
        gate: (step if run.step(step)&.gate_waiting?),
        failed: cursor_mark(run, step),
        stalled: stalled_marks(run, swept),
        finished: run.state == "completed"
      }
      groups = WorkflowDefinition.group_steps(run.definition).values.flatten
      undelivered = undelivered_marks(run, [step, *groups].compact.uniq)
      marked[:undelivered] = undelivered if undelivered.any?
      groups.empty? ? marked : marked.merge(siblings: groups.to_h { |id| [id, sibling_mark(run, id)] })
    rescue
      {gate: nil, failed: nil, stalled: [], finished: false}
    end

    # Runs the notify command for each event the change from +before+ to the
    # run's stored state started, when `alerts.workflow` names it: {#episodes}, then {#send_episode} for each. For a
    # caller outside a change; {WorkflowRunChange} owes each episode in the change's write and sends it after the lock.
    #
    # @param before [Hash] {#marks} taken before the change
    # @param run [WorkflowRun, Hash{String=>Object}] the run as stored after it
    # @return [void]
    def fire(before, run)
      episodes(before, run).each { |episode| send_episode(episode, run) }
    end

    # The episodes the change from +before+ to the run's stored state started, as plain Hashes a run file can keep:
    # "event", "step" (the step it tells of, the cursor's when the event is the run's), "causes" (the new stall causes,
    # empty for any other event), "undelivered" and "key", the dedupe key of its `workflow_alert` line
    # (`run/step/stalled:CAUSE`, `run/step/REASON` or `run/step/EVENT`; a stall's causes joined with a comma). An error
    # is reported and gives none.
    #
    # @param before [Hash] {#marks} taken before the change
    # @param run [WorkflowRun, Hash{String=>Object}] the run as stored after it
    # @return [Array<Hash{String=>Object}>]
    def episodes(before, run)
      run = WorkflowRun.from_h(run)
      new_episodes(before, marks(run)).map do |episode|
        step = episode.step || run.current
        {"event" => episode.event, "step" => step, "causes" => episode.causes, "undelivered" => episode.undelivered?,
         "key" => episode_key(episode, run, step)}
      end
    rescue => e
      report "workspace workflow: could not send alerts for #{clean(run.to_h["id"])}: #{clean(e.message)}"
      []
    end

    # Tells a person of one episode ({#episodes}): its `workflow_alert` lines, then the notify command when
    # `alerts.workflow` names its event. What it says is read from +run+ as stored now. An error is reported, never raised.
    #
    # @param episode [Hash{String=>Object}] one of {#episodes}, as stored or read back from a run file
    # @param run [WorkflowRun, Hash{String=>Object}] the run as stored
    # @return [Boolean] true when it finished, the deliberate no-ops included (no notify command, event not named,
    #   agent asked); false when an error was reported, so a caller keeps the episode owed for a retry
    def send_episode(episode, run)
      run = WorkflowRun.from_h(run)
      episode = Episode.new(event: episode["event"].to_s, step: episode["step"], causes: Array(episode["causes"]).map(&:to_s),
        undelivered: episode["undelivered"] == true)
      begin
        record_lines([episode], run)
      rescue => e
        report "workspace workflow: could not record the alert line for #{clean(run.id)}: #{clean(e.message)}"
      end
      alerts = @alert_config.for_workspace(run.workspace.to_s)
      command = alerts[:notify]
      return true unless command
      return true unless Array(alerts[:workflow]).include?(episode.event)
      return true if agent_asked?(episode.event, run, episode.step || run.current)
      deliver(command, env(episode, run))
      true
    rescue => e
      report "workspace workflow: could not send alerts for #{clean(run.id)}: #{clean(e.message)}"
      false
    end

    # Starts the supervisor for one alert and returns at once.
    #
    # @param command [String] the notify command, run through the shell by the supervisor
    # @param env [Hash{String=>String}] the `WORKSPACE_ALERT_*` variables
    # @return [void]
    def deliver(command, env)
      @spawner.call([RbConfig.ruby, "-e", SUPERVISOR, File.expand_path("../workspace.rb", __dir__), @timeout.to_s, command], env, @log_path)
    end

    # Sends `unreadable_run` for a run file that can't be read, so it has no workspace: the global layer is read.
    #
    # @param path [String] the run file
    # @return [Boolean] whether a `workflow_alert` line was written or an alert delivered, so a sweep tells of the file once
    def unreadable(path)
      recorded = record_unreadable(path)
      alerts = @alert_config.for_workspace("")
      return recorded unless alerts[:notify] && Array(alerts[:workflow]).include?("unreadable_run")
      id = clean(File.basename(path, ".json"))
      deliver(alerts[:notify], {"WORKSPACE_ALERT" => "workflow", "WORKSPACE_ALERT_EVENT" => "unreadable_run", "WORKSPACE_ALERT_RUN_ID" => id,
        "WORKSPACE_ALERT_TEXT" => "workflow run file #{clean(path)} can't be read; its locks stay held: `workspace lock clear NAME`"})
      true
    rescue => e
      report "workspace workflow: could not send alerts for #{clean(path)}: #{clean(e.message)}"
      recorded || false
    end

    private

    # Writes the `workflow_alert` line for an unreadable run file; false when there is no event log or the write fails.
    def record_unreadable(path)
      return false unless @event_log
      run = File.basename(path, ".json")
      @event_log.record(type: EVENT_TYPE, project: "",
        data: {"kind" => "unreadable_run", "run" => run, "workspace" => nil, "step" => nil, "reason" => nil, "attempt" => nil,
               "max" => nil, "since" => nil, "detected_at" => @clock.call.utc.iso8601, "dedupe_key" => "#{run}/unreadable_run"})
      true
    rescue => e
      report "workspace workflow: could not record the alert line for #{clean(path)}: #{clean(e.message)}"
      false
    end

    # Writes one `workflow_alert` line per episode, one per new cause for a stall.
    def record_lines(episodes, run)
      return unless @event_log
      detected = @clock.call.utc.iso8601
      episodes.each do |episode|
        event = episode.event
        step = episode.step || run.current
        (episode.causes.empty? ? [nil] : episode.causes).each do |cause|
          reason = (event == "finished") ? nil : reason_code(episode, run, step)
          key = line_key(run, step, cause, reason, event)
          @event_log.record(type: EVENT_TYPE, project: run.workspace.to_s,
            data: {"kind" => event, "run" => run.id, "workspace" => run.workspace, "step" => step, "reason" => reason,
                   "attempt" => run.step(step)&.last_attempt&.to_h&.dig("n"), "max" => alert_max(run, step),
                   "since" => alert_since(episode, run, step, cause), "detected_at" => detected, "dedupe_key" => key})
        end
      end
    end

    # The dedupe key of a `workflow_alert` line: one stall cause, else the step's reason, else the event.
    def line_key(run, step, cause, reason, event) = [run.id, step, cause ? "stalled:#{cause}" : (reason || event)].join("/")

    # The key an owed episode is stored under: its line's dedupe key, a stall's causes joined with a comma.
    def episode_key(episode, run, step)
      reason = (episode.event == "finished") ? nil : reason_code(episode, run, step)
      line_key(run, step, episode.causes.empty? ? nil : episode.causes.join(","), reason, episode.event)
    end

    def alert_max(run, step)
      hash = run.to_h
      WorkflowTransitions.step_allowance(hash, step) || (WorkflowTransitions.attempt_allowance(hash) if hash.dig("definition", "max_attempts").is_a?(Integer))
    end

    def alert_since(episode, run, step, cause)
      since = case episode.undelivered? ? "undelivered" : episode.event
      when "failed", "undelivered" then run.reason_for(step)&.dig("since")
      when "gate" then run.step(step)&.gate&.dig("since")
      when "stalled" then WorkflowEngine.sweep_marks(run.to_h).dig("stalled", cause)
      when "finished" then run.ended_at
      end
      iso8601?(since) ? since : nil
    end

    def iso8601?(value)
      value.is_a?(String) && Time.iso8601(value) && true
    rescue ArgumentError
      false
    end

    # The reason an alert names: the delivery's error code for an undelivered line, else the step's own.
    def reason_code(episode, run, step) = episode.undelivered? ? episode.causes.first : run.reason_for(step)&.dig("code")

    # The stall causes of the current attempt an alert tells of, each with the attempt it stands in, and for a hung turn
    # the pane, one entry for each pane.
    def stalled_marks(run, swept)
      return [] unless swept["stalled"].is_a?(Hash)
      attempt = "#{swept["step"]}:#{swept["attempt"]}"
      (swept["stalled"].keys.map(&:to_s) - held_causes(run) - [RETRIED_CAUSE]).flat_map do |cause|
        panes = (cause == WorkflowTurnStuck::CAUSE) ? swept["stuck_panes"].to_h.keys : []
        panes.empty? ? [[attempt, cause]] : panes.map { |pane| ["#{attempt}:#{pane}", cause] }
      end
    end

    # Each of +ids+ whose line nothing will type again, by `STEP:ATTEMPT` (0 with no attempt). The key has no code, so
    # an attempt whose failure changes its code is told of once.
    def undelivered_marks(run, ids)
      now = @clock.call
      ids.each_with_object({}) do |id, marks|
        code = WorkflowTransitions.undelivered(run.to_h, now, step: id)
        marks["#{id}:#{run.step(id)&.last_attempt&.n || 0}"] = {step: id, code: code} if code
      end
    end

    # What one fan_out sibling stands in, so two siblings that gate or fail at once each alert once.
    def sibling_mark(run, id)
      {gate: run.step(id)&.gate_waiting? || nil, failed: stop_mark(run, id)}
    end

    # The `failed` mark of the cursor's step: its id for a failed run or any of {FAILED_CODES}, `[step, code, since]` for
    # a stop that is told of each time it begins, nil when it is not stopped.
    def cursor_mark(run, step)
      stopped = stop_mark(run, step)
      return step if run.state == "failed" || stopped == true
      [step, *stopped] if stopped
    end

    # What a step is stopped for, compared by value: true for any of {FAILED_CODES}, `[code, since]` for a stop that
    # is told of each time it begins (a question, or a review's stop), nil for a step that is not stopped. A review's
    # codes are not in {FAILED_CODES}, since one stop can replace another in one change: a resumed `review_incomplete`
    # whose new round is refused at once as `review_tampered`, or whose run's time limit passes as the round starts.
    # A `failed_check` by the step's `before:` check is told of each time too: a resume runs the check again in the
    # same change, so one that fails again would otherwise leave the mark as it was.
    def stop_mark(run, id)
      reason = run.reason_for(id) || {}
      code = reason["code"]
      details = reason["details"]
      return [code, reason["since"]] if code == "failed_check" && details.is_a?(Hash) && details["cause"] == "before"
      return true if FAILED_CODES.include?(code)
      [code, reason["since"]] if code == AGENT_INPUT_CODE || review_stop?(code)
    end

    # Read when called: this file is loaded before {WorkflowTransitions}.
    def review_stop?(code) = WorkflowTransitions::REVIEW_STOPS.include?(code)

    # Whether the `workspace ask` the agent ran itself already told the person of this stop.
    def agent_asked?(event, run, step)
      return false unless event == "failed"
      reason = run.reason_for(step) || {}
      reason["code"] == AGENT_INPUT_CODE && reason.dig("details", "agent_asked") == true
    end

    # The episodes a change started; a step is nil for an event of the run (and for every event of a run with no
    # fan_out group). A sibling's gate or failure is its own event, so it is left out when the
    # run's own mark already names that sibling as its step.
    def new_episodes(before, after)
      episodes = new_events(before, after)
      Array(after[:siblings]).each do |id, mark|
        {"gate" => :gate, "failed" => :failed}.each do |event, key|
          started = mark[key] && mark[key] != (before[:siblings] || {}).dig(id, key)
          episodes << Episode.new(event: event, step: id) if started && Array(after[key]).first != id
        end
      end
      told = before[:undelivered] || {}
      (after[:undelivered] || {}).except(*told.keys).each_value do |line|
        episodes << Episode.new(event: "stalled", step: line[:step], causes: [line[:code]], undelivered: true)
      end
      episodes
    end

    # The stall cause an automatic restart holds: its mark is waiting, due or claimed (a pause holds it too), or it
    # ended with its stall closed, so a stall that recovered while its restart was pending never alerts. A restart that
    # gave up, or ended with its stall still open, holds nothing, so its stall alerts.
    def held_causes(run)
      info = WorkflowEngine.infra_retry(run.to_h, @clock.call)
      return [] unless info
      cause = info[:cause].to_s
      held = HELD_STATES.include?(info[:state]) || (info[:state] == :ended && !WorkflowTransitions.open_stalls(run.to_h).include?(cause))
      held ? [cause] : []
    end

    def spawn_detached(argv, env, log)
      sink = log ? (rotate(log) && [log, "a"]) : File::NULL
      Process.detach(Process.spawn(env, *argv, pgroup: true, in: File::NULL, out: sink, err: sink))
    end

    def rotate(log)
      FileUtils.mkdir_p(File.dirname(log))
      File.rename(log, "#{log}.1") if File.size?(log).to_i > MAX_LOG_BYTES
      true
    rescue SystemCallError
      true
    end

    def new_events(before, after)
      events = []
      events << "gate" if after[:gate] && after[:gate] != before[:gate]
      events << "failed" if after[:failed] && after[:failed] != before[:failed] && !told_as_sibling?(before, after[:failed])
      causes = (after[:stalled] - Array(before[:stalled])).map(&:last)
      events << "stalled" if causes.any?
      events << "finished" if after[:finished] && !before[:finished]
      events.map { |event| Episode.new(event: event, causes: (event == "stalled") ? causes : []) }
    end

    # Whether the cursor only moved onto a sibling whose question was told of before. A mark that is a plain step id
    # is never held back.
    def told_as_sibling?(before, mark)
      return false unless mark.is_a?(Array)
      step, *stopped = mark
      (before[:siblings] || {}).dig(step, :failed) == stopped
    end

    def env(episode, run)
      event = episode.event
      at = episode.step || run.current
      id, workspace, step = clean(run.id), clean(run.workspace), clean(at)
      reason = clean(reason_code(episode, run, at))
      env = {
        "WORKSPACE_ALERT" => "workflow",
        "WORKSPACE_ALERT_EVENT" => event,
        "WORKSPACE_ALERT_RUN_ID" => id,
        "WORKSPACE_ALERT_WORKSPACE" => workspace,
        "WORKSPACE_ALERT_STEP" => step,
        "WORKSPACE_ALERT_TEXT" => text_for(episode, run, at)
      }
      env["WORKSPACE_ALERT_REASON"] = reason unless reason.empty?
      env["WORKSPACE_ALERT_CAUSE"] = episode.causes.map { |cause| clean(cause) }.join(",") if event == "stalled"
      env
    end

    def text_for(episode, run, step)
      event = episode.event
      words = stop_phrase(run, step) if event == "failed"
      words = "could not be given its next instructions (#{clean(episode.causes.first)})" if episode.undelivered?
      # A hung turn stalls a step that may still hold the reason of the turn before it.
      words ||= reason_phrase(run.reason_for(step)&.dig("code")) unless episode.causes.include?(WorkflowTurnStuck::CAUSE)
      words ||= phrase(event)
      "#{clean(run.workspace)}: workflow run #{clean(run.id)} #{words}#{" at #{clean(step)}" unless event == "finished"}"
    end

    # The words of a stop only a `failed` alert tells of, so a stall noted on the same step keeps its own.
    def stop_phrase(run, step)
      reason = run.reason_for(step) || {}
      return "was stopped by its review (#{reason["code"]})" if review_stop?(reason["code"])
      return "was stopped by a before check" if reason["code"] == "failed_check" && reason["details"].is_a?(Hash) && reason["details"]["cause"] == "before"
      if reason["code"] == "failed_check" && reason.dig("details", "repeated") == true
        again = WorkflowTransitions.repeat_words(reason.dig("details", "repeated_attempts"))
        return "stopped on #{again}" if again
      end
      return unless reason["code"] == AGENT_INPUT_CODE
      (reason.dig("details", "state") == "stuck") ? "is stuck" : "needs an answer from you"
    end

    def reason_phrase(reason)
      {"budget_spent" => "has used its token budget", "run_timed_out" => "has used its time limit",
       "turn_ended_incomplete" => "ended its turn with the step unfinished"}[reason]
    end

    def phrase(event)
      {"gate" => "is waiting for you", "failed" => "failed", "stalled" => "has stalled", "finished" => "finished"}.fetch(event)
    end

    def clean(value)
      TerminalText.escape(value.to_s[0, MAX_VALUE])
    end

    def report(message)
      @error_output.puts message
    rescue
      nil
    end
  end
end
