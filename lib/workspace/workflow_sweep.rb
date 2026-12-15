require "json"
require "time"

module Workspace
  # One pass over the runs still going, acting on the ones that have stopped
  # without anything noticing. It needs no agent daemon: it reads the run files
  # and the panes, asks the daemon only for what a pane shows, and starts a
  # daemon that is not running. A person can run it, the opt-in launchd entry
  # runs it every five minutes, and a workspace's agent daemon runs it for its
  # own workspace about every five minutes while a run is going
  # ({WorkflowNudger}).
  #
  # A scheduled pass (`workflow sweep --scheduled`, the launchd entry) leaves every going run of a workspace whose
  # agent daemon is running to that daemon, which sweeps its own workspace from tmux: a `nothing` row with reason
  # `daemon_owns`, and no act. launchd runs without access to iCloud Drive (`~/Library/Mobile Documents`), so a
  # step or review command that reads notes there would hang, and a redelivery it makes would be spent for nothing.
  # A workspace whose daemon is down is swept as by any pass, starting the daemon.
  #
  # A paused run ({WorkflowEngine#pause}) is left alone ahead of everything but its end: a `paused` row (outcome
  # `nothing`), no daemon started, no pane read and its file not written. A step's `timeout` and a review round's
  # clock leave out the time the run was paused on that step ({WorkflowTransitions.pause_spans}).
  #
  # For a run whose step reads `running`, in this order:
  #
  # - the run's pane is gone: records `step_stalled` (cause `pane_gone`); the
  #   run keeps its checkout until someone resumes or cancels it
  # - a stall this attempt noted (`pane_gone`, `agent_gone`, `turn_failed`) whose cause has cleared on the step's
  #   own pane: records `step_recovered` (action `pane_back`, `agent_back`, `turn_recovered`) and ends the stall's
  #   span, so the step and run clocks run again; the pass then goes on as below and can time the step out. A
  #   pane row the daemon does not give ends no `agent_gone` or `turn_failed` stall
  # - the workspace's daemon is not running: starts it (`step_stalled` cause
  #   `daemon_down`, then `step_recovered` action `daemon_respawned`, written
  #   whenever a start succeeds and the recovery is not yet written) and goes no
  #   further for that run in this pass, since a new daemon's reading is not
  #   evidence; a start that fails is tried again on the next pass and recorded
  #   once. A workspace with no tmux session gets no daemon (`workspace_stopped`)
  # - the step is held (it has a reason), is still being delivered, or its pane
  #   waits on a question for a person: left alone. The one exception is a step past its
  #   `timeout` with `on_timeout: fail` that is held on `turn_ended_incomplete`:
  #   it is failed (`step_timed_out`). A `turn_ended_background` hold has its own
  #   90-minute limit and is never touched. A step held on either reason waits for its agent's next turn
  #   ({WorkflowTurnStuck::TURN_HOLDS}), so a hang of that turn is looked at, behind that timeout: it is recorded, and
  #   pressed for with `workflows.turn_stuck` `interrupt`, as below, and the hold stays. No limit acts on such a step
  # - the pane waits at something nobody in a workflow answers: a permission dialog (a wait in the row's `waits`
  #   with `permission`) or an agent's waiting screen (the wait keyed `screen`: a sign-in or trust screen). A
  #   question to the person (any other wait) is left alone however long it waits. The age runs from the oldest
  #   such wait's `since`, less downtime. A daemon restart restores a wait with its first `since` when the old
  #   daemon had alerted on it ({PaneAlerts.restore_waits}), so the age usually carries on; otherwise the wait opens again and the
  #   age starts over. A wait with no readable `since` has no age (the row says so) and only the step's timeout can
  #   stop it. Once the age reaches `workflows.permission_wait_limit`, or the step is past its `timeout` with
  #   `on_timeout: fail`, and the pane has shown no output for {WorkflowSweepRows::QUIET_WINDOW} (10 minutes, or the limit, the timeout
  #   or the age when shorter: a real dialog prints nothing, a wait left by a sub-agent that is gone sits beside an
  #   agent at work; a redraw or a daemon restart starts that count again), the row is read again (`pane_changed`
  #   when that wait closed or another opened, or output came) and the step is failed with `permission_wait_timeout`
  #   and the run stopped whatever its `on_fail` says (cause `permission_wait`, outcome `timed_out`). Nothing is
  #   pressed and the dialog stays up. Before that, a `waiting_permission` row whose message gives the age and the limit
  # - the pane shows a shell where the agent was: records cause `agent_gone`
  # - the agent's turn ended on an API error (the pane row's `turn_failed`): once the failure is older than
  #   `workflows.turn_failed_after`, or the pane's recovery ({AgentRecoveryDesk}) has given up, records cause
  #   `turn_failed` and presses nothing; a step past its `timeout` with `on_timeout: fail` is failed instead
  #   (`step_timed_out`). Before either, a `turn_failed` row and no event. A recovery entry counts only when its
  #   `session_id` is the pane's, a give-up only when its `gave_up_at` is no earlier than the failure, and the
  #   age is from the row's `turn_failed_since` (else the entry's `failed_at`)
  # - the agent's turn is hung ({WorkflowTurnStuck}: the daemon marks the pane `turn_stuck`, or the run recorded a hang
  #   there that nothing has proven over, as after a daemon restart): records it on the run by pane, with cause
  #   `turn_stuck` once for each attempt while the daemon marks it. It presses nothing for it, unless
  #   `workflows.turn_stuck` is `interrupt`: then, with no limit below due that presses or fails the step, the daemon is
  #   asked to press the interrupt keys, once for the attempt ({WorkflowStuckSweep#interrupt}). The step is not decided,
  #   even when the row reads `done` or `idle` (a hung `/clear` follows a turn's end). Its limits still apply: a
  #   `working` row past one is pressed as below; any other row past its `timeout` with `on_timeout: fail` is failed with
  #   no press, and else the row only says the pane is hung. A record the daemon has proof against is removed before any
  #   of this (`step_recovered` action `unstuck`)
  # - the agent's turn is over (the daemon says so, read again just before the
  #   change, and idle for a few seconds) and the pane has been idle for the
  #   definition's `stall`, or the step is past its `timeout` and has
  #   `on_timeout` `interrupt` or `fail`, or the run has used its `timeout:` (either
  #   `timeout_action`, since the hold only comes at the next attempt's start), or
  #   the run's `budget` with `action: interrupt` is used counting the running attempt's live figure, or
  #   the sweep interrupted it earlier (any of {WorkflowTransitions::INTERRUPT_MARK_KEYS} sent):
  #   decides the step as {WorkflowEngine#resume} does when given the same proof
  #   (`step_stalled` cause `idle_turn_over`, `step_recovered` action
  #   `evaluated`); with `on_timeout: fail`, a decision that is a
  #   `turn_ended_incomplete` stop fails the step instead
  # - the agent is working and the step is past its `timeout`: `interrupt`
  #   claims the interrupt under the run's lock, presses the agent's interrupt
  #   keys with the lock given up, and confirms under the lock (action
  #   `interrupted`); `fail` does the same and then fails the step (action
  #   `failed`, `details.code` `step_timed_out`); `warn` does nothing, and writes
  #   nothing, as before
  # - the agent is working and the run has used its definition's `timeout:` with
  #   `timeout_action: interrupt` (and no step timeout is due with an action of
  #   its own, which presses once for both): the same claim, press and confirm
  #   under the cause `run_timed_out` and its own mark, never failing the step;
  #   the turn then ends and the next attempt's start holds the run as
  #   `run_timed_out`
  # - the agent is working and the run's `budget` has `action: interrupt`, and the ended attempts' tokens plus the
  #   running attempt's live figure ({WorkflowLiveUsage}; nil reads as not due) reach the allowance, with neither
  #   timeout due with an action of its own: the same claim, press and confirm under the cause `budget_spent` and its
  #   own mark (`step_stalled` carries `used`, `allowance` and `live`), which also writes the attempt's
  #   `budget_interrupt` record ({WorkflowBudget.reading}). `action: stop` never presses; the next attempt's start
  #   holds the run as `budget_spent`. A dry run reads the live figure too, which may refresh that reader's own cache
  #   (derived data, not run state)
  #
  # A step `pane_gone` or `agent_gone` stall, the first time it is recorded for an attempt, in a workspace whose tmux
  # session is up (asked once for each workspace in a pass) and with `workflows.infra_retry.max` above 0: while the
  # step's restarts ({WorkflowTransitions.infra_retries}) are under the max, the same change schedules the step's
  # automatic restart (action `infra_retry_scheduled`, due after {WorkflowTransitions.infra_retry_wait}); once they
  # reach it, the same change records `infra_retries_exhausted` (reason `retries_spent`, action
  # `infra_retries_exhausted`). With the max at 0 or no session, the stall is only recorded (action `record`). A
  # `turn_failed` stall, a review round's and the `pane_gone` of a line never delivered schedule nothing.
  #
  # One press serves every interrupt cause of an attempt, whichever came due first: a press of the step timeout,
  # the run timeout, the budget or a hung turn whose mark stands for this attempt ({WorkflowTransitions.attempt_interrupt_held?})
  # makes any other's row `already_interrupted`, and an `on_timeout: fail` step after any sent press is failed
  # without pressing again
  #
  # For a run whose step waits on a line that was never typed (`not_delivered`, a failure a later try can
  # get past), see {WorkflowEngine.redelivery}: once the backoff (15 seconds for `pane_busy`, else 1 minute, then
  # 5, then 15 minutes after the failed attempt ended) is over, the daemon is running and the pane shows an idle
  # agent, the line is typed again (`step_stalled` cause `undelivered`, `step_recovered` action `redelivered`,
  # `redeliver` times at most, the definition's key). A retried attempt does not count against `max_attempts`. When the retries run out the
  # run stays as it was, waiting for a person, and the sweep records `redelivery_exhausted` once.
  #
  # A step that waits on a pane in any other way (a line that was not typed, whatever its error and wherever its retry
  # stands, or a parked resume: {WorkflowTurnStuck.waiting_pane}) is looked at for a hang first: while the pane is hung
  # the hang is recorded as for a running step, nothing is typed and no retry is used up. A pane whose row can't be
  # read goes on as above, so a stopped daemon is still started and a gone pane still noted.
  #
  # For a run whose failed step waits out an `on_fail` `backoff` ({WorkflowEngine.backoff}): before the time, nothing
  # (reason `backoff`, no stall is recorded); after it, the retry starts as a tick or a resume would start it
  # (outcome `retried`).
  #
  # For a run whose step reads `reviewing` (a review round): a round stopped for a person (any stored reason but
  # `waiting_lock`) is left alone and gets no daemon; a missing daemon is started; the rest, the round's review pane
  # read, its time limits pressed through the same claim, press and confirm, and the review windows no round uses
  # closed, is {WorkflowReviewSweep}'s.
  #
  # A run with a live park, a step that is checking, or no step being worked
  # on is left alone, except that a missing daemon is started for it. Every
  # change goes through {WorkflowEngine} under the run's own lock, and only
  # when the run is still on the step and attempt the sweep read, so a resume
  # or a turn's end that got there first stands. A cause is recorded once for
  # each attempt, and a second pass finds the marks the first left.
  #
  # A small window remains: the pane is read, then the lock is taken, and an
  # agent that starts a new turn in between is not seen. The attempt check, the
  # idle floor and the second reading just before the change keep it to a
  # moment; a turn that begins after the check is decided as if it had ended.
  class WorkflowSweep
    # @param store [Workspace::WorkflowRunStore]
    # @param engine [Workspace::WorkflowEngine] makes every change to a run
    # @param panes [Workspace::WorkflowPanes] says whether a run's pane and daemon are there and what the pane shows
    # @param interrupter [#call] presses keys in a pane (`workspace`, `pane`, `keys`); raises {Workspace::Error} when it can't
    # @param reviews [Workspace::WorkflowReviewSweep] the rows of a run being reviewed and of left-over review windows
    # @param stuck [Workspace::WorkflowStuckSweep, nil] the rows of a step whose pane has a hung turn (nil: hangs are not looked at)
    # @param default_stall [#call] returns the idle seconds that decide a step whose definition sets no `stall:`, or nil
    #   for none; called once for each pass
    # @param turn_failed_after [#call] returns the seconds a failed turn may sit before its step counts as stalled, or
    #   nil for no time limit (a recovery that gave up still counts); called once for each pass
    # @param recovery_entry [#call] given a workspace and a pane id, returns the pane's {AgentRecoveryStore} entry or nil
    # @param downtime [Workspace::WorkflowDowntime, nil] beaten at the start of every pass, a `--dry-run` pass too: the heartbeat is a machine fact, not run state;
    #   then its spans are read once for the pass and cut from every step, round and run clock it reads (nil: none)
    # @param log_path [String, nil] the launchd entry's `sweep.log`; cut to its last `log_keep` bytes at the start of a pass
    #   when over `log_limit` (nil: left alone)
    # @param last_path [String, nil] `sweep-last.json`, which every pass but a dry run writes at its end (nil: none)
    # @param alerts [Workspace::WorkflowAlerts, nil] sends `unreadable_run` once for each file, on a full pass that is not a dry run (nil: none)
    # @param log_limit [Integer] bytes the log may reach before it is cut
    # @param log_keep [Integer] bytes of the log's end kept when it is cut
    # @param live_usage [Workspace::WorkflowLiveUsage, nil] the tokens a run's running attempt has used so far, read only
    #   for a run whose `budget` has `action: interrupt`; pruned to the going runs on every pass that lists them (nil: none)
    # @param infra_retry_max [#call] returns `workflows.infra_retry.max`, how many automatic restarts a step whose
    #   pane or agent is gone may get ({WorkflowConfig#infra_retry_max}); called once for each pass. The default, 0,
    #   schedules none, so a sweep built without it acts as it did before infra retries
    # @param permission_wait_limit [#call] returns `workflows.permission_wait_limit`, the seconds a running step may wait at a
    #   permission dialog before it is failed and the run stopped ({WorkflowConfig#permission_wait_limit}), or nil for no
    #   limit; called once for each full pass. The default is no limit
    # @param run_inbox [Workspace::WorkflowRunInbox, nil] resolves the review requests and alerts of ended runs, once, on the
    #   first full pass (no run, workspace or `budget_only`) that finds no `inbox_backfill_at` in `sweep-last.json` (nil: none)
    # @param error_output [IO] where a failed inbox backfill is reported
    # @param clock [#call] returns the current Time
    def initialize(store:, engine:, panes:, interrupter:, reviews:, stuck: nil, default_stall: -> {}, turn_failed_after: -> {},
      recovery_entry: ->(*) {}, clock: -> { Time.now }, downtime: nil, live_usage: nil, infra_retry_max: -> { 0 },
      permission_wait_limit: -> {}, run_inbox: nil, error_output: $stderr, log_path: nil, last_path: nil, alerts: nil, log_limit: 1024 * 1024, log_keep: 256 * 1024)
      @run_inbox = run_inbox
      @error_output = error_output
      @infra_retry_max = infra_retry_max
      @permission_wait_limit = permission_wait_limit
      @live_usage = live_usage
      @log_path = log_path
      @last_path = last_path
      @alerts = alerts
      @log_limit = log_limit
      @log_keep = log_keep
      @downtime = downtime
      @store = store
      @engine = engine
      @panes = panes
      @interrupter = interrupter
      @reviews = reviews
      @stuck = stuck
      @default_stall = default_stall
      @turn_failed_after = turn_failed_after
      @recovery_entry = recovery_entry
      @clock = clock
    end

    # @param run [String, nil] only this run (a finished one is reported as such)
    # @param workspace [String, nil] only this workspace's runs
    # @param dry_run [Boolean] decide and report; change and press nothing
    # @param allow [#call, nil] given a stored run before the sweep changes it or presses keys in its pane;
    #   returns nil to go on or a sentence to leave the run alone
    # @return [Array<Hash>] one row per run looked at, and one `failed` row (`unreadable_run`) for each run file
    #   that can't be read when no run or workspace is named, and one row for each review window it closes:
    #   "workspace", "outcome" (`nothing`, `recorded`,
    #   `evaluated`, `interrupted`, `timed_out`, `respawned`, `redelivered`, `retried`, `settled` (a step line owed and never
    #   typed: typed again, reason `owed_line`, or its lost refusal settled, reason `owed_refusal`; one row per owed
    #   entry of a going or ended run settled: an alert sent, reason `owed_alert`, a review inbox item posted, reason
    #   `owed_inbox`, an entry past {WorkflowOwed::OWED_MAX_AGE} cleared unsent, reason `owed_expired`, an ended run's
    #   line or inbox item cleared, reason `owed_dropped`), `stopped` (a review round stopped
    #   for a person), `closed` (an orphan review window), `inbox_resolved` (an ended run's inbox item, resolved by the one-time
    #   backfill), `failed`, `dry_run`), "reason" (for a retry also `backoff`, `pane_busy`,
    #   `not_delivered`, `waiting_lock`), "message", "run_id",
    #   "step", "attempt", "cause", "action" (for a recorded stall `record`, `infra_retry_scheduled` or `infra_retries_exhausted`)
    #   A dry run still trims the log, like the heartbeat; a pass that raises records nothing, so a reader sees it as stale.
    # @param budget_only [Boolean] only the token budget with `action: interrupt` is looked at: a run whose running step
    #   has no such budget, or whose spent plus live tokens are under the allowance and that holds no `sent` budget
    #   interrupt gets no row at all and no pane read, so a row means the run was acted on or evaluated; no
    #   unreadable-run or orphan rows, and no record of the pass, so the full sweep's own record stays the last one
    # @param scheduled [Boolean] the pass the launchd entry runs: a run whose workspace's daemon is running gets a
    #   `daemon_owns` row and nothing else
    # @raise [Workspace::Error] code `unknown_run` for a +run+ that does not exist
    def call(run: nil, workspace: nil, dry_run: false, allow: nil, budget_only: false, scheduled: false)
      beat
      trim_log
      going = run ? nil : @store.going
      prune_live(going)
      runs = run ? [@store.run(run)] : going
      runs = runs.select { |each| each.workspace == workspace } if workspace
      # Downtime is read once for the pass, after the beat has recorded any gap since the last one.
      pass = {dry_run: dry_run, allow: allow, down: {}, daemons: {}, sessions: {}, default_stall: @default_stall.call, turn_failed_after: @turn_failed_after.call,
              stops: downtime_stops, budget_only: budget_only, scheduled: scheduled, infra_retry_max: budget_only ? 0 : @infra_retry_max.call.to_i,
              permission_wait_limit: budget_only ? nil : @permission_wait_limit.call}
      rows = runs.flat_map { |each| [sweep_run(each, pass)].flatten(1).compact }
      rows += owed_rows(runs, run, workspace, pass) unless budget_only
      rows += unreadable_rows unless run || workspace || budget_only
      # Every session of the default tmux server unless a workspace or a run narrows the pass.
      rows += @reviews.orphan_rows(run, workspace || (run && runs.first&.workspace), pass) unless budget_only
      backfill = backfill_inbox(run, workspace, dry_run, budget_only)
      rows += backfill[:rows]
      record_pass(rows, run, workspace, backfilled: backfill[:done]) unless dry_run || budget_only
      rows
    end

    private

    def beat
      @downtime&.beat(grace: SweepSchedule::INTERVAL)
    rescue
      nil
    end

    # Rewrites the log in place (same inode), so the launchd entry's append-mode descriptor keeps working. The kept
    # tail is written at offset 0 before the file is cut to its size, so a crash leaves duplicated text, never an
    # empty log. A sidecar lock keeps two sweeps from interleaving. Lines launchd appends during the rewrite can be
    # lost; that is accepted.
    def trim_log
      return unless @log_path && File.size?(@log_path).to_i > @log_limit
      FileLock.new("#{@log_path}.lock").hold do
        size = File.size(@log_path)
        next if size <= @log_limit || @log_keep >= size
        File.open(@log_path, "r+b") do |file|
          offset = size - @log_keep
          file.seek(offset - 1)
          boundary = file.read(1) == "\n"
          tail = file.read
          unless boundary
            cut = tail.index("\n")
            tail = tail[(cut + 1)..] if cut
          end
          file.rewind
          file.write(tail)
          file.truncate(tail.bytesize)
        end
      end
    rescue
      nil
    end

    def parse_record(text)
      text = text.to_s
      return {} unless text.valid_encoding?
      data = JSON.parse(text)
      data.is_a?(Hash) ? data : {}
    rescue
      {}
    end

    def record_pass(rows, run, workspace, backfilled: false)
      return unless @last_path
      scope = if run
        {"run" => run}
      elsif workspace
        {"workspace" => workspace}
      else
        "all"
      end
      entry = {"at" => @clock.call.utc.iso8601, "scope" => scope,
               "acted" => rows.count { |row| row["outcome"] != "nothing" },
               "errors" => rows.select { |row| row["outcome"] == "failed" }.map do |row|
                 {"run_id" => row["run_id"], "reason" => row["reason"], "message" => row["message"].to_s[0, 200]}
               end}
      parse = ->(text) { parse_record(text) }
      LockedJsonFile.new(@last_path, parse: parse).exclusive do |data|
        data["last"] = entry
        data["last_full"] = entry if scope == "all"
        data["inbox_backfill_at"] = entry["at"] if backfilled
        data["unreadable_notified"] = alert_unreadable(data["unreadable_notified"]) if scope == "all" && @alerts
      end
    rescue
      nil
    end

    # Once, on a full pass, resolves the inbox items of every ended run ({WorkflowRunInbox#backfill}); later ended runs are
    # resolved by the engine as they end. A dry run, or a pass that could not read every scope, marks nothing, so a
    # later full pass tries again.
    # @return [Hash] `:rows` and `:done` (true when it read every scope without raising and is to be marked)
    def backfill_inbox(run, workspace, dry_run, budget_only)
      none = {rows: [], done: false}
      return none if run || workspace || budget_only || @run_inbox.nil? || @last_path.nil?
      return none if backfilled?
      seen = {}
      ended = ->(id) { seen.fetch(id) { seen[id] = run_ended?(id) } }
      found = @run_inbox.backfill(ended: ended, dry_run: dry_run)
      rows = found[:resolved].map { |each| inbox_row(each[:record], each[:scope_label], dry_run) }
      {rows: rows, done: !dry_run && found[:skipped].empty?}
    rescue => e
      @error_output.puts "workspace: could not resolve the inbox items of ended runs (#{e.class})"
      none
    end

    def backfilled?
      !!parse_record(File.read(@last_path))["inbox_backfill_at"]
    rescue SystemCallError
      false
    end

    # A run whose file is gone has ended; one whose file exists but can't be read (`unknown_run` with a `path`) may still be
    # going, so it has not.
    def run_ended?(id)
      RunLiveness::TERMINAL_STATES.include?(@store.run(id).state)
    rescue Workspace::Error => e
      e.code == "unknown_run" && !(e.details.is_a?(Hash) && e.details["path"])
    end

    def inbox_row(record, label, dry_run)
      links = record["links"].is_a?(Hash) ? record["links"] : {}
      scope = record["scope"].is_a?(Hash) ? record["scope"] : {}
      verb = dry_run ? "would resolve" : "resolved"
      {"workspace" => scope["name"] || label, "outcome" => dry_run ? "dry_run" : "inbox_resolved", "reason" => "inbox_resolved",
       "message" => "#{verb} inbox item #{record["id"]} (#{record["type"]}): run #{links["run_id"]} has ended",
       "run_id" => links["run_id"], "step" => nil, "attempt" => nil, "cause" => nil, "action" => nil,
       "item_id" => record["id"], "item_type" => record["type"], "scope" => label}
    end

    # The rows of the owed entries the pass settles ({WorkflowEngine#settle_owed}): those of the runs looked at, and of
    # runs that ended within {WorkflowOwed::OWED_MAX_AGE} (the archive's newest, read only when no run is named), so an
    # alert a crash left on an ended run is still sent. Only a run with something to settle now ({WorkflowOwed.settling})
    # is asked. A run +allow+ refuses is left alone; it has its own row.
    def owed_rows(runs, run, workspace, pass)
      ended = run ? [] : @store.finished_since(@clock.call - WorkflowOwed::OWED_MAX_AGE)
      ended = ended.select { |each| each.workspace == workspace } if workspace
      now = @clock.call
      due = (runs + ended).select { |each| each.owed.any? }.uniq(&:id).select do |each|
        WorkflowOwed.settling(each.owed, ended: WorkflowRunStore::TERMINAL_STATES.include?(each.state), now: now).any?
      end
      due.flat_map do |each|
        next [] if pass[:allow]&.call(each)
        @engine.settle_owed(each.id, dry_run: pass[:dry_run]).map { |settled| owed_row(each, settled, pass[:dry_run]) }
      rescue Workspace::Error => e
        [WorkflowSweepRows.row(each, "failed", reason: e.code || "error", message: "could not settle what the run owes: #{e.message.lines.first.to_s.strip}")]
      end
    end

    OWED_REASONS = {"expired" => "owed_expired", "dropped" => "owed_dropped"}.freeze
    private_constant :OWED_REASONS

    # A sent entry's reason names its kind: `owed_alert`, `owed_inbox`.
    OWED_SENT_REASONS = {"alert" => "owed_alert", "inbox" => "owed_inbox"}.freeze
    private_constant :OWED_SENT_REASONS

    def owed_row(run, settled, dry_run)
      what = "#{settled["kind"]} #{settled["key"]}"
      message = case settled["outcome"]
      when "sent" then "the #{what} was owed and never sent; #{dry_run ? "would send" : "sent"} it"
      when "expired" then "the #{what} was owed longer than #{WorkflowOwed::OWED_MAX_AGE / 3600} hours; #{dry_run ? "would clear" : "cleared"} it unsent"
      else "the #{what} was owed, but the run has ended; #{dry_run ? "would clear" : "cleared"} it"
      end
      reason = (settled["outcome"] == "sent") ? OWED_SENT_REASONS.fetch(settled["kind"]) : OWED_REASONS.fetch(settled["outcome"])
      WorkflowSweepRows.row(run, dry_run ? "dry_run" : "settled", reason: reason, cause: reason, message: message, action: dry_run ? "settle" : nil)
    end

    # The live readings' caches of runs that are no longer going; a pass naming one run lists no others, so it prunes none.
    def prune_live(going)
      @live_usage&.prune(going.map(&:id)) if going
    rescue SystemCallError
      nil
    end

    def downtime_stops
      @downtime&.spans(@clock.call) || []
    end

    # Called inside the `sweep-last.json` lock of a full pass, so two passes at once don't both alert. Alerts each
    # unreadable file not in +told+ and returns the files told of: a fixed file drops out, and a file the alert wasn't
    # sent for (event off, no notify command) is tried again.
    def alert_unreadable(told)
      @store.unreadable.select { |path| Array(told).include?(path) || @alerts.unreadable(path) }
    end

    def unreadable_rows
      @store.unreadable.map do |path|
        {"workspace" => nil, "outcome" => "failed", "reason" => "unreadable_run", "run_id" => File.basename(path, ".json"), "step" => nil, "attempt" => nil,
         "cause" => nil, "action" => nil,
         "message" => "The run file #{path} can't be read, so its run is not looked at. What it held stays held: free a lock with `workspace lock clear NAME`, or delete the file."}
      end
    end

    # Asked once for each workspace in a pass, so every run of one that was down hears of it, though
    # the first run's pass has started the daemon by the time the next is looked at.
    def daemon_down?(workspace, pass)
      pass[:down].fetch(workspace) { pass[:down][workspace] = !@panes.daemon_running?(workspace) }
    end

    # Whether the workspace has a tmux session, asked once for each workspace in a pass.
    def session_live?(workspace, pass)
      pass[:sessions].fetch(workspace) { pass[:sessions][workspace] = @panes.session_live?(workspace) }
    end

    # The run read on each step the pass looks at: the run itself (its cursor's step), then, while a fan_out group is
    # under way, the run read on each other sibling under way ({WorkflowTransitions.step_views}), so each sibling is a
    # row of its own and is acted on through its own step, pane and slots.
    def live_views(run)
      hash = run.to_h
      WorkflowTransitions.step_views(hash).map { |view| view.equal?(hash) ? run : WorkflowRun.from_h(view) }
    rescue KeyError, TypeError, NoMethodError
      [run]
    end

    # Whether the step the run is read on belongs to a fan_out group, so its pane is its own ({WorkflowRun#pane_for}).
    def scoped?(run) = WorkflowRun.step_scoped?(run.to_h, run.current)

    # Whether the step the run is read on is a fan_out sibling that runs as a sub-agent of the run's own pane: it has no
    # pane of its own, so its row reads the run's.
    def pane_free?(run) = WorkflowRun.pane_free?(run.to_h, run.current)

    # The pane binding's step argument for the step the run is read on: none outside a group, and none for a sibling
    # that shares the run's pane.
    def step_kw(run) = (scoped?(run) && !pane_free?(run)) ? {step: run.current} : {}

    # How a pane reads in a row's message: a pane-free sibling's is the run's, shared with the group's other subagent steps.
    def pane_text(run, pane) = pane_free?(run) ? "pane #{pane} (the run's own, shared by the group's subagent steps)" : "pane #{pane}"

    # The pane the step the run is read on was bound in, as the run's bindings have it.
    def bound_pane(run) = @panes.pane_of(run.id, **step_kw(run))

    # The pane the step the run is read on recorded at dispatch: a fan_out sibling's own, else the run's.
    def own_pane(run) = scoped?(run) ? run.pane_for(run.current) : run.pane

    # The run read again from its file, on the step +run+ is read on.
    def reread(run)
      fresh = @store.run(run.id)
      return fresh unless scoped?(run)
      WorkflowRun.from_h(WorkflowTransitions.at_step(fresh.to_h, run.current))
    end

    def sweep_run(run, pass)
      # A budget-only pass skips the cursor's step on its own, but not a fan_out sibling under way beside it.
      if pass[:budget_only] && budget_only_skip?(run)
        return nil if WorkflowRunStore::TERMINAL_STATES.include?(run.state) || run.paused || live_views(run).size == 1
      end
      return WorkflowSweepRows.row(run, "nothing", reason: "finished", message: "the run has ended") if WorkflowRunStore::TERMINAL_STATES.include?(run.state)
      held = WorkflowTransitions.held_reason(run.to_h)
      return paused_row(run) if held == "paused"
      return daemon_owns_row(run) if pass[:scheduled] && !daemon_down?(run.workspace, pass)
      views = live_views(run)
      return sweep_step(run, pass, held) if views.size == 1
      # A fan_out group under way: a row for each sibling under way, the cursor's first (a finished or paused run has one).
      views.filter_map do |view|
        next if pass[:budget_only] && budget_only_skip?(view)
        sweep_step(view, pass, WorkflowTransitions.held_reason(view.to_h))
      end
    rescue Workspace::Error, KeyError, TypeError, SystemCallError => e
      failed_row(run, e)
    end

    # The pass over the step +run+ is read on (the cursor's, or a fan_out sibling's), +held+ its {WorkflowTransitions.held_reason}.
    def sweep_step(run, pass, held)
      state = run.steps.fetch(run.current)
      running = state.state == "running"
      backoff = WorkflowEngine.backoff(run.to_h, @clock.call)
      return sweep_backoff(run, backoff, pass) if backoff
      return blocked_row(run) if held == "retry_blocked"
      return budget_row(run) if %w[budget_hold timeout_hold].include?(held)
      reviewing = state.state == "reviewing"
      # A round stopped for a person waits for that person: no daemon is started for it, and nothing reads its pane.
      return @reviews.held_row(run) if held == "round_held"
      daemon_needed = running || reviewing || state.state == "checking" || run.parked || run.reason_for(run.current)&.dig("code") == "waiting_lock"
      if running && !@panes.alive?(run.id, **step_kw(run))
        pane = own_pane(run)
        return note(run, pass, "pane_gone", "#{pane_text(run, pane)} is gone, so nothing will end this step. The run keeps its checkout until it is resumed (`workspace workflow resume #{run.id}`) or cancelled.", {"pane" => pane}, infra: true)
      end
      seen = {}
      if running
        fresh = close_stalls(run, pass, seen)
        # The run read again after a close: a step that moved on in between is the next pass's to look at.
        return moved_on_row(fresh) unless same_attempt?(run, fresh)
        run = fresh
      end
      run, hung = look_for_hang(run, pass, seen)
      return hung if hung
      state = run.steps.fetch(run.current)
      redelivery = WorkflowEngine.redelivery(run.to_h, @clock.call)
      return sweep_undelivered(run, redelivery, pass, seen) if redelivery
      return respawn(run, pass) if daemon_needed && daemon_down?(run.workspace, pass)
      return WorkflowSweepRows.row(run, "nothing", reason: "parked", message: "a resume is parked; it is carried out when the pane's turn ends") if run.parked
      return WorkflowSweepRows.row(run, "nothing", reason: "checking", message: "the step's check is running") if state.state == "checking"
      return @reviews.lost_round(run, pass) if reviewing && WorkflowEngine.lost_round?(run.to_h, @clock.call, stops: pass[:stops])
      return @reviews.call(run, state, pass) if reviewing
      # A `skipped` step (a fan_out cursor at rest) is at rest and holds no agent: it reads as not running, and nothing recovers it.
      return WorkflowSweepRows.row(run, "nothing", reason: "not_running", message: "no agent is working on step #{run.current} (#{state.state})") unless running
      sweep_running(run, state, pass, seen)
    rescue Workspace::Error, KeyError, TypeError, SystemCallError => e
      failed_row(run, e)
    end

    def moved_on_row(run)
      WorkflowSweepRows.row(run, "nothing", reason: "moved_on", message: "the run moved on while it was being looked at; nothing more was changed")
    end

    # Looks at the pane the step waits on for a hung turn, before anything is typed or decided. A hang that is over is
    # taken off the run, which is then read again. For a step that waits on its agent's turn ({WorkflowTurnStuck.own_turn?})
    # a hang that stands is left to {#sweep_running}, whose earlier rows (a held step's timeout, a gone agent, a dialog, a
    # failed turn) come first; for any other step its row ends the look. Nothing is looked at while the daemon is down, its
    # pane row can't be read, or the pane of a line to be typed again is gone: the rows for those come next. A pane that
    # waits on a person gets no hang row either, since Escape there would answer the question; nothing is typed into it.
    # @return [Array(WorkflowRun, Hash)] the run to go on with, and the row that ends the look or nil
    def look_for_hang(run, pass, seen)
      pane = @stuck && WorkflowTurnStuck.waiting_pane(run)
      return [run, nil] if pane.nil? || daemon_down?(run.workspace, pass)
      turn = WorkflowTurnStuck.own_turn?(run)
      return [run, nil] if turn && WorkflowTurnStuck.record(run, pane).nil?
      return [run, nil] if !turn && WorkflowEngine.redelivery(run.to_h, @clock.call) && !@panes.alive?(run.id, **step_kw(run))
      shown = turn ? shown_row(run, seen) : (seen[:waiting] = @panes.pane_row(run.workspace, pane))
      return [run, nil] unless shown
      if @stuck.state(run, shown) == :cleared
        return [run, nil] if pass[:dry_run]
        @stuck.clear(run, shown)
        fresh = reread(run)
        return [fresh, (moved_on_row(fresh) unless same_attempt?(run, fresh))]
      end
      return [run, nil] if turn || shown["state"] == "waiting" || !@stuck.hung?(run, shown)
      [run, @stuck.interrupt(run, shown, pass, @stuck.row(run, shown, pass))]
    end

    # The row of a run whose look raised.
    def failed_row(run, e)
      case e
      when Workspace::Error
        return WorkflowSweepRows.row(run, "nothing", reason: "finished", message: "the run ended while it was being looked at") if e.code == "run_not_active"
        WorkflowSweepRows.row(run, "failed", reason: e.code || "error", message: e.message.lines.first.to_s.strip)
      when KeyError, TypeError
        WorkflowSweepRows.row(run, "failed", reason: "unreadable_run", message: "the run file is not shaped as a run is (#{e.class}: #{e.message.lines.first.to_s.strip})")
      else
        program = e.message[/ - (\S+)/, 1]
        WorkflowSweepRows.row(run, "failed", reason: "tool_unavailable", message: "could not run #{program || "a program the sweep needs"}: #{e.message.lines.first.to_s.strip}. Put it on PATH.")
      end
    end

    # Whether a budget-only pass leaves the run out (no row). It is looked at only when it is going, not paused, and its
    # running step has a budget with `action: interrupt` that holds a `sent` budget interrupt (its turn-over is decided)
    # or whose spent plus live tokens have reached the allowance. Reads no pane.
    def budget_only_skip?(run)
      return true if WorkflowRunStore::TERMINAL_STATES.include?(run.state) || run.paused
      return true unless run.steps.fetch(run.current).state == "running"
      budget = WorkflowBudget.reading(run)
      return true unless budget && budget["action"] == "interrupt"
      return false if WorkflowEngine.sweep_marks(run.to_h).dig(WorkflowTransitions::INTERRUPT_MARK_KEYS["budget_spent"], "state") == "sent"
      live = @live_usage&.reading(run, now: @clock.call)
      !(live.is_a?(Integer) && budget["used"] + live >= budget["allowance"])
    end

    # A scheduled pass leaves the run to its workspace's running daemon, whose own sweep can read what launchd cannot.
    def daemon_owns_row(run)
      WorkflowSweepRows.row(run, "nothing", reason: "daemon_owns",
        message: "the agent daemon of #{run.workspace} is running and sweeps this run itself; the scheduled sweep leaves it alone")
    end

    # A person paused the run: nothing of it is looked at or changed until it is unpaused.
    def paused_row(run)
      pause = run.paused
      round = (run.step(run.current)&.state == "reviewing") ? run.step(run.current).review : nil
      what = (round.is_a?(Hash) && round["round"]) ? "review round #{round["round"]} of step #{run.current}" : "step #{run.current}"
      by = [(" by #{pause["by"]}" if pause["by"]), (" since #{pause["since"]}" if pause["since"])].join
      text = pause["text"] ? " (#{pause["text"]})" : ""
      WorkflowSweepRows.row(run, "nothing", reason: "paused",
        message: "the run is paused#{by}#{text}; #{what} waits until it is unpaused (`workspace workflow unpause #{run.id}`)")
    end

    # The step failed and its `on_fail` retry waits out a `backoff`: not a stall. Once the time has come the retry
    # starts, as a tick or a resume would start it.
    def sweep_backoff(run, info, pass)
      what = "step #{run.current} failed; step #{info[:to]} starts again at #{info[:until]}"
      return WorkflowSweepRows.row(run, "nothing", reason: "backoff", cause: "retry_backoff", message: "#{what} (in #{info[:wait]} seconds)") if info[:state] == :waiting
      message = "#{what}, and that time has passed"
      # A retry types a line, which only a running daemon's turn end follows up; the next pass retries after a respawn.
      return respawn(run, pass, notes: false) if daemon_down?(run.workspace, pass)
      return WorkflowSweepRows.row(run, "dry_run", message: message, cause: "retry_backoff", action: "retry") if pass[:dry_run]
      refusal = pass[:allow]&.call(run)
      return WorkflowSweepRows.row(run, "nothing", reason: "refused", message: refusal, cause: "retry_backoff") if refusal
      outcome = @engine.retry_backoff(run.id, actor: "sweep", step: run.current, attempt: WorkflowSweepRows.attempt_of(run))
      return blocked_row(run) if outcome == :blocked
      return budget_row(run, cause: "retry_backoff", action: "retry") if outcome == :held
      WorkflowSweepRows.engine_row(run, outcome, "retried", cause: "retry_backoff", message: message, action: "retry")
    end

    # The retry's wait is over but the token budget is used: not a failure, and the sweep cannot raise the budget.
    def budget_row(run, **rest)
      round = (run.budget_hold_for(run.current) || run.timeout_hold_for(run.current))&.dig("review_round")
      held = round ? "review round #{round} of step #{run.current}" : "step #{run.current}"
      if run.reason_for(run.current)&.dig("code") == "run_timed_out"
        return WorkflowSweepRows.row(run, "nothing", reason: "run_timed_out", message: "#{held} was not started: the run's time limit is used. Resume it with --extra-time DURATION (see `workspace workflow status #{run.id}`) or cancel it", **rest)
      end
      WorkflowSweepRows.row(run, "nothing", reason: "budget_spent", message: "#{held} was not started: the run's token budget is used. Resume it with --extra-tokens N#{" and --extra-time DURATION" if run.reason_for(run.current)&.dig("details", "run_timed_out")} (see `workspace workflow status #{run.id}`) or cancel it", **rest)
    end

    # The pane the retry would type into is no longer the run's. Not a failure: the sweep cannot fix it, and a person can.
    def blocked_row(run)
      WorkflowSweepRows.row(run, "nothing", reason: "retry_blocked", cause: "retry_backoff", action: "retry",
        message: "the retry of step #{run.backoff_for(run.current)&.dig("to")} is held: its pane is no longer the run's. Resume the run with --pane for another agent pane, or cancel it")
    end

    # The step waits on a line that was not delivered, and {WorkflowEngine.redelivery} says where a retry stands. The pane
    # row is the one {#look_for_hang} read, so a line is only typed on a reading that was found not hung.
    def sweep_undelivered(run, info, pass, seen)
      pane = own_pane(run)
      what = "step #{run.current}'s line was not delivered to #{pane_text(run, pane)} (#{info[:code]})"
      case info[:state]
      when :exhausted
        return note(run, pass, "redelivery_exhausted", "#{what}, and it was retried #{info[:retries]} time#{"s" unless info[:retries] == 1}; resume the run (`workspace workflow resume #{run.id}`) once the pane is ready", {"code" => info[:code], "retries" => info[:retries]})
      when :waiting
        return WorkflowSweepRows.row(run, "nothing", reason: "backoff", cause: "undelivered", message: "#{what}; retry #{info[:retries] + 1} of #{info[:limit]} in #{info[:wait]} seconds")
      end
      unless @panes.alive?(run.id, **step_kw(run))
        return note(run, pass, "pane_gone", "#{pane_text(run, pane)} is gone, so #{what} cannot be retried. The run keeps its checkout until it is resumed (`workspace workflow resume #{run.id}`) or cancelled.", {"pane" => pane})
      end
      return respawn(run, pass) if daemon_down?(run.workspace, pass)
      shown = seen.fetch(:waiting) { pane && @panes.pane_row(run.workspace, pane) }
      return WorkflowSweepRows.row(run, "nothing", reason: "unknown", cause: "undelivered", message: "#{what}; the agent daemon did not say what pane #{pane} shows") unless shown
      unless WorkflowPanes.settled?(shown, @clock.call)
        return WorkflowSweepRows.row(run, "nothing", reason: "pane_busy", cause: "undelivered", message: "#{what}; pane #{pane} is not idle, so nothing is typed. The next pass looks again")
      end
      message = "#{what}; typing it again (retry #{info[:retries] + 1} of #{info[:limit]})"
      return WorkflowSweepRows.row(run, "dry_run", message: message, cause: "undelivered", action: "redeliver") if pass[:dry_run]
      refusal = pass[:allow]&.call(run)
      return WorkflowSweepRows.row(run, "nothing", reason: "refused", message: refusal, cause: "undelivered") if refusal
      outcome = @engine.redeliver(run.id, actor: "sweep", step: run.current, attempt: WorkflowSweepRows.attempt_of(run))
      case outcome
      when :not_delivered
        WorkflowSweepRows.row(run, "nothing", reason: "not_delivered", cause: "undelivered", action: "redeliver", message: "#{message}, but it was not delivered again; the next retry waits out a longer backoff")
      when :waiting_lock
        WorkflowSweepRows.row(run, "nothing", reason: "waiting_lock", cause: "undelivered", action: "redeliver", message: "#{message}, but the step is waiting for a lock it uses; it is typed when the lock is free")
      else WorkflowSweepRows.engine_row(run, outcome, "redelivered", cause: "undelivered", message: message, action: "redeliver")
      end
    end

    # What the idle row says about the stall that decides the step: the definition's, the default or none.
    def idle_message(defined, default)
      if defined
        "the agent's turn is over; the step is decided once it has been idle for the definition's stall (#{Duration.humanize(defined)})"
      elsif default
        "the agent's turn is over; the definition sets no stall, so the step is decided once it has been idle for the default stall (#{Duration.humanize(default)})"
      else
        "the agent's turn is over; the definition sets no stall and no default stall is set, so only a timeout decides the step"
      end
    end

    # The step reads `running` and its pane is there.
    def sweep_running(run, state, pass, seen)
      attempt = state.last_attempt
      return WorkflowSweepRows.row(run, "nothing", reason: "no_attempt", message: "step #{run.current} reads running and has no attempt; resume the run") unless attempt
      elapsed = WorkflowTransitions.step_elapsed(run.to_h, attempt.to_h, @clock.call, stops: pass[:stops])
      return WorkflowSweepRows.row(run, "failed", reason: "unreadable_run", message: "the attempt has no readable start time") unless elapsed
      step = run.definition["steps"].find { |each| each["id"] == run.current }
      timeout = step["timeout"]
      timed_out = timeout.is_a?(Numeric) && elapsed > timeout
      on_timeout = WorkflowDefinition.on_timeout(step)

      if run.reason_for(run.current)
        return time_out(run, attempt, pass, elapsed, timeout, nil) if timed_out && on_timeout == "fail" && run.reason_for(run.current)&.dig("code") == "turn_ended_incomplete"
        return held_hang(run, pass, seen) || WorkflowSweepRows.row(run, "nothing", reason: "held", message: "step #{run.current} is held (#{run.reason_for(run.current)&.dig("code")}); a person decides it")
      end
      return WorkflowSweepRows.row(run, "nothing", reason: "delivering", message: "the step's line is still on its way to the pane") if WorkflowEngine.delivery(attempt.to_h, @clock.call) == :delivering
      pane = bound_pane(run)
      shown = shown_row(run, seen)
      return WorkflowSweepRows.row(run, "nothing", reason: "unknown", message: "the agent daemon did not say what pane #{pane} shows") unless shown
      if WorkflowPanes.agent_gone_row?(shown)
        return note(run, pass, "agent_gone", "pane #{pane} shows a shell: the agent has exited, so nothing will end this step. Resume the run to start it again.", {"pane" => pane}, infra: true)
      end
      # A line whose typing never began is not a turn that ended: it is settled, never decided as idle.
      owed = owed_line_row(run, pass, pane, shown)
      return owed if owed
      if shown["state"] == "waiting"
        dialog = WorkflowSweepRows.dialog(shown, @clock.call, pass[:stops])
        return permission_wait(run, attempt, pass, pane, shown, dialog, elapsed, timeout, timed_out && on_timeout == "fail") if dialog
        return WorkflowSweepRows.row(run, "nothing", reason: "prompt", message: "pane #{pane} waits for an answer")
      end
      return turn_failed(run, attempt, pass, pane, shown, elapsed, timeout, timed_out && on_timeout == "fail") if shown["turn_failed"]

      hung = @stuck.row(run, shown, pass) if @stuck&.hung?(run, shown)
      return hung if hung && %w[moved_on busy].include?(hung["reason"])
      defined_stall = WorkflowDefinition.stall(run.definition)
      stall = defined_stall || pass[:default_stall]
      idle_for = shown["idle_seconds"].to_i
      deadline = WorkflowDeadline.reading(run, @clock.call, stops: pass[:stops])
      run_spent = deadline && deadline["spent"]
      run_due = run_spent && deadline["action"] == "interrupt"
      budget = WorkflowBudget.reading(run)
      live = (budget && budget["action"] == "interrupt") ? @live_usage&.reading(run, now: @clock.call) : nil
      budget_due = live.is_a?(Integer) && budget["used"] + live >= budget["allowance"]
      # A hung turn's row may read `done` or `idle`: it is never taken for a turn that is over.
      # The grace runs from the line's last start: a line typed again on the same attempt ({#owed_line_row}) or on an unpause starts it again.
      if hung.nil? && WorkflowPanes.turn_over?(shown, @clock.call) && line_elapsed(run, attempt, elapsed, pass) >= WorkflowSweepRows::IDLE_GRACE && idle_for >= WorkflowSweepRows::IDLE_FLOOR
        marks = WorkflowEngine.sweep_marks(run.to_h)
        cause = if WorkflowTransitions::INTERRUPT_MARK_KEYS.each_value.any? { |key| marks.dig(key, "state") == "sent" } then "interrupted"
        elsif (stall && idle_for >= stall) || (timed_out && on_timeout != "warn") || run_spent || budget_due then "idle_turn_over"
        end
        return WorkflowSweepRows.row(run, "nothing", reason: "idle", message: idle_message(defined_stall, pass[:default_stall])) unless cause
        return evaluate(run, attempt, pass, pane, shown, cause, idle_for, (timed_out && on_timeout == "fail") ? {"elapsed" => elapsed, "timeout" => timeout} : nil)
      end
      # With no limit due that acts on the step, a hung turn may be interrupted for itself.
      limit_due = (timed_out && on_timeout != "warn") || run_due || budget_due
      unless limit_due
        return @stuck.interrupt(run, shown, pass, hung) if hung
        return WorkflowSweepRows.row(run, "nothing", reason: "healthy", message: nil) unless timed_out
        return WorkflowSweepRows.row(run, "nothing", reason: "timed_out", message: "step #{run.current} is past its #{timeout} second timeout (on_timeout: warn)")
      end
      # Only a working agent is pressed for a limit, so a hung one that reads otherwise is failed or pressed as hung.
      if hung && shown["state"] != "working"
        return (timed_out && on_timeout == "fail") ? time_out(run, attempt, pass, elapsed, timeout, "the agent's turn looks hung") : @stuck.interrupt(run, shown, pass, hung)
      end
      # A step timeout with an action of its own presses first, then the run's timeout, then the budget: one press serves all.
      unless timed_out && on_timeout != "warn"
        return press_for_run_deadline(run, attempt, pass, shown, pane, deadline) if run_due
        return press_for_budget(run, attempt, pass, shown, pane, elapsed, budget, live)
      end
      return WorkflowSweepRows.row(run, "nothing", reason: "not_working", message: "step #{run.current} is past its timeout, but pane #{pane} does not show the agent working") unless shown["state"] == "working"
      press_and_confirm(run, attempt, pass, shown, pane, elapsed, timeout, then_fail: on_timeout == "fail",
        message: "step #{run.current} is #{elapsed.round} seconds in, past its #{timeout} second timeout")
    end

    # Seconds since the attempt's line last went out: its `delivering_since` when it has one, else +elapsed+.
    def line_elapsed(run, attempt, elapsed, pass)
      since = attempt.to_h["delivering_since"]
      return elapsed unless since
      WorkflowTransitions.step_elapsed(run.to_h, attempt.to_h.merge("started_at" => since), @clock.call, stops: pass[:stops]) || elapsed
    end

    # The step's line was owed past the delivery window and its typing never began ({WorkflowEngine.retype}): settled
    # through {WorkflowEngine#settle_line} (outcome `settled`): a refusal recorded and not settled is finished (reason
    # `owed_refusal`), else the line is typed again on the same attempt once the pane reads settled (reason
    # `owed_line`). Nil when no line is owed that way, so a line that may have been typed is decided as before, and nil
    # while the pane is not settled or its turn is hung and no refusal was recorded, so the step's dialog, limits and
    # hang are handled as before (a pane that is not settled is never taken for a turn that ended).
    def owed_line_row(run, pass, pane, shown)
      return nil unless WorkflowEngine.retype(run.to_h, @clock.call)
      ready = WorkflowPanes.settled?(shown, @clock.call) && !@stuck&.hung?(run, shown)
      what = "step #{run.current}'s line was owed to #{pane_text(run, pane)} and its typing never began"
      if pass[:dry_run]
        return ready ? WorkflowSweepRows.row(run, "dry_run", reason: "owed_line", message: "#{what}; settling it", cause: "owed_line", action: "settle") : nil
      end
      refusal = pass[:allow]&.call(run)
      return WorkflowSweepRows.row(run, "nothing", reason: "refused", message: refusal, cause: "owed_line") if refusal
      outcome = @engine.settle_line(run.id, actor: "sweep", step: run.current, attempt: WorkflowSweepRows.attempt_of(run), ready: ready)
      case outcome
      when :retyped
        WorkflowSweepRows.row(run, "settled", reason: "owed_line", cause: "owed_line", message: "#{what}; typed it again on the same attempt")
      when :not_delivered
        WorkflowSweepRows.row(run, "settled", reason: "owed_line", cause: "owed_line", message: "#{what}; it was typed again but refused, so the step waits for the line's retry")
      when :refusal_settled
        WorkflowSweepRows.row(run, "settled", reason: "owed_refusal", cause: "owed_line",
          message: "#{what}; its refusal was recorded but never settled, so the step now waits for the line's retry")
      when :not_ready then nil
      else WorkflowSweepRows.engine_row(run, outcome, "settled", cause: "owed_line", message: what)
      end
    end

    # The row of a step held until its agent's next turn ends ({WorkflowTurnStuck::TURN_HOLDS}) whose pane has a hung turn;
    # nil for any other held step, and for a pane with no hang, a shell, a question or a failed turn.
    def held_hang(run, pass, seen)
      return nil unless @stuck && WorkflowTurnStuck.own_turn?(run)
      shown = shown_row(run, seen)
      return nil if shown.nil? || WorkflowPanes.agent_gone_row?(shown) || shown["state"] == "waiting" || shown["turn_failed"] || !@stuck.hung?(run, shown)
      @stuck.interrupt(run, shown, pass, @stuck.row(run, shown, pass))
    end

    # What clears each stall cause on the step's own pane, and the `step_recovered` action that records it.
    STALL_CLEARED = WorkflowTransitions::STALL_CAUSES.zip(%w[pane_back agent_back turn_recovered]).to_h.freeze

    # Ends the open stalls of the running step's attempt whose cause has cleared, so its clocks run again: the
    # pane is alive again (`pane_gone`; the caller has seen it), the pane shows an agent where a shell was
    # (`agent_gone`), or its row no longer carries `turn_failed`. A row that can't be read, or a daemon that is
    # down, ends neither of the last two. Writes nothing on a dry run.
    # @return [WorkflowRun] the run, read again when a stall was ended
    def close_stalls(run, pass, seen)
      cleared = WorkflowTransitions.open_stalls(run.to_h).select do |cause|
        next true if cause == "pane_gone"
        next false if daemon_down?(run.workspace, pass)
        shown = shown_row(run, seen)
        next false unless shown
        (cause == "agent_gone") ? shown["kind"] != "shell" : !shown["turn_failed"]
      end
      return run if cleared.empty? || pass[:dry_run]
      cleared.each do |cause|
        @engine.note_recovery(run.id, actor: "sweep", step: run.current, attempt: WorkflowSweepRows.attempt_of(run), cause: cause, action: STALL_CLEARED.fetch(cause))
      end
      reread(run)
    end

    # Whether +fresh+ is still on the step and attempt +run+ was read on, and that step still reads as it did.
    def same_attempt?(run, fresh)
      return false if WorkflowRunStore::TERMINAL_STATES.include?(fresh.state) || fresh.current != run.current
      step = fresh.step(fresh.current)
      before = run.step(run.current)
      !step.nil? && step.state == before.state && step.last_attempt&.n == before.last_attempt&.n
    end

    # The step's pane row, asked of the daemon at most once in a run's pass.
    def shown_row(run, seen)
      seen.fetch(:row) { seen[:row] = @panes.pane_row(run.workspace, bound_pane(run)) }
    end

    # Records a stall once for each attempt and cause. With +infra+ (a step `pane_gone` or `agent_gone`), the first
    # record also schedules the step's automatic restart ({#infra_plan}), or records that its restarts are spent.
    def note(run, pass, cause, message, data = {}, infra: false)
      return WorkflowSweepRows.row(run, "nothing", reason: "already_recorded", message: message, cause: cause) if WorkflowEngine.sweep_marks(run.to_h).dig("stalled", cause)
      plan = infra ? infra_plan(run, pass) : nil
      return WorkflowSweepRows.row(run, "dry_run", message: infra_message(message, plan, cause), cause: cause, action: plan ? plan[:action] : "record") if pass[:dry_run]
      step_ref = {step: run.current, attempt: WorkflowSweepRows.attempt_of(run)}
      # The plan only words the dry run and the message; the engine's answer under the run's lock decides.
      outcome = @engine.note_stall(run.id, actor: "sweep", **step_ref, cause: cause, data: data, infra_retry: plan && {max: plan[:max]})
      case outcome
      when :scheduled, :exhausted
        done = (outcome == :scheduled) ? "infra_retry_scheduled" : "infra_retries_exhausted"
        n = WorkflowTransitions.infra_retries(run.to_h, run.current) + 1
        said = (done == plan[:action]) ? plan : infra_plan_for(done, plan[:max], n)
        WorkflowSweepRows.row(run, "recorded", cause: cause, message: infra_message(message, said, cause), action: done)
      else WorkflowSweepRows.engine_row(run, outcome, "recorded", cause: cause, message: message, action: "record")
      end
    end

    # What a newly found `pane_gone` or `agent_gone` stall does about restarting the step: nil when infra retries are
    # off (`max` 0) or the workspace has no tmux session (bringing a session back is not a restart's to do); else
    # `:action` `infra_retry_scheduled` while the step's restarts (since it last passed or a person resumed it) are
    # under `max`, `infra_retries_exhausted` once they reach it, with `:max`, `:n` (the restart's number) and `:wait`.
    def infra_plan(run, pass)
      max = pass[:infra_retry_max]
      return nil unless max.positive? && session_live?(run.workspace, pass)
      n = WorkflowTransitions.infra_retries(run.to_h, run.current) + 1
      infra_plan_for((n > max) ? "infra_retries_exhausted" : "infra_retry_scheduled", max, n)
    end

    def infra_plan_for(action, max, n)
      return {action: action, max: max, n: n - 1} if action == "infra_retries_exhausted"
      {action: action, max: max, n: n, wait: WorkflowTransitions.infra_retry_wait(n)}
    end

    # +message+ with what +plan+ ({#infra_plan}) does about it; +message+ alone for none.
    def infra_message(message, plan, cause)
      return message unless plan
      if plan[:action] == "infra_retry_scheduled"
        "#{message} The step restarts on its own in #{Duration.humanize(plan[:wait])} (#{WorkflowStatus.infra_cause_words(cause)}; restart #{plan[:n]} of #{plan[:max]})."
      else
        "#{message} Its #{plan[:max]} automatic restart#{(plan[:max] == 1) ? " is" : "s are"} used up (#{WorkflowStatus.infra_cause_words(cause)}); resume or cancel the run (limit: workflows.infra_retry.max)."
      end
    end

    # The agent's turn ended on an API error. Recovery may still bring it back, so the step counts as stalled only
    # once the failure is older than the threshold or the recovery gave up; a step past its `timeout` with
    # `on_timeout: fail` is failed at once, the timeout being a hard limit. Nothing is pressed either way.
    # A second failure in the same attempt is not recorded again: the stall mark is per attempt and cause.
    def turn_failed(run, attempt, pass, pane, shown, elapsed, timeout, fail_on_timeout)
      return time_out(run, attempt, pass, elapsed, timeout, "the agent's turn failed") if fail_on_timeout
      entry = @recovery_entry.call(run.workspace, shown["pane_id"] || pane)
      failed = RecoveryEntry.failed_turn(entry, shown)
      since, at, entry, gave_up = failed.values_at(:since, :at, :entry, :gave_up)
      age = at && [@clock.call - at, 0].max
      threshold = pass[:turn_failed_after]
      progress = if gave_up then "recovery gave up after #{entry["attempts"].to_i} of #{AgentRecoveryStore::MAX_ATTEMPTS} attempts"
      elsif entry then "recovery attempt #{entry["attempts"].to_i} of #{AgentRecoveryStore::MAX_ATTEMPTS} (#{entry["phase"] || "waiting"})"
      else "no recovery under way"
      end
      what = "pane #{pane}'s agent turn ended on an API error#{" #{Duration.humanize(age)} ago" if age}; #{progress}"
      if !gave_up && !(threshold && age && age >= threshold)
        wait = threshold ? "the step counts as stalled after #{Duration.humanize(threshold)}" : "no time limit is set (workflows.turn_failed_after)"
        return WorkflowSweepRows.row(run, "nothing", reason: "turn_failed", message: "#{what}; #{wait}")
      end
      note(run, pass, "turn_failed", "#{what}, so nothing will end step #{run.current}. Resume the run once the agent can work again (`workspace workflow resume #{run.id}`).",
        {"pane" => pane, "since" => since, "recovery_phase" => entry&.dig("phase"), "recovery_attempts" => entry&.dig("attempts")})
    end

    # The step's pane waits at a permission dialog or a waiting screen (+dialog+, from {WorkflowSweepRows.dialog}). Once
    # its age reaches `workflows.permission_wait_limit`, or the step is past its `timeout` with `on_timeout: fail`, and
    # the pane has been quiet for {WorkflowSweepRows.quiet_window}, the row is read again and the step is failed with
    # `permission_wait_timeout` and the run stopped, whatever its `on_fail` says ({WorkflowEngine#permission_wait_out}).
    # Nothing is pressed: the dialog stays up for a person.
    def permission_wait(run, attempt, pass, pane, shown, dialog, elapsed, timeout, fail_on_timeout)
      age, what, waited = dialog.values_at(:age, :what, :waited)
      limit = pass[:permission_wait_limit]
      due = fail_on_timeout || (limit && age && age >= limit)
      unless due
        stop = if age.nil? then "; only the step's own timeout can stop it"
        elsif limit then "; the step fails and the run stops once it has waited #{Duration.humanize(limit)} (workflows.permission_wait_limit)"
        else "; no limit is set (workflows.permission_wait_limit)"
        end
        return WorkflowSweepRows.row(run, "nothing", reason: "waiting_permission", message: "pane #{pane} #{waited} at #{what}#{stop}")
      end
      window = WorkflowSweepRows.quiet_window(limit, (timeout if fail_on_timeout), age)
      message = "pane #{pane} #{age ? "waited #{Duration.humanize(age.round)}" : "waited"} at #{what} (#{fail_on_timeout ? "past the step's #{Duration.humanize(timeout)} timeout" : "limit #{Duration.humanize(limit)}"}); " \
        "the step failed and the run stopped with it still open. " \
        "Deny or close it (or stop the agent) before `workspace workflow resume #{run.id}`: allowed, the old attempt carries on without the run's locks and its work is ignored"
      unless WorkflowSweepRows.quiet?(shown, window)
        return WorkflowSweepRows.row(run, "nothing", reason: "waiting_permission", cause: "permission_wait",
          message: "pane #{pane} #{waited} at #{what}, but it showed output #{shown["idle_seconds"].inspect} seconds ago (it must be quiet for #{Duration.humanize(window.round)}), so the wait may be left by a sub-agent that is gone; nothing is changed")
      end
      return WorkflowSweepRows.row(run, "dry_run", message: message, cause: "permission_wait", action: "fail") if pass[:dry_run]
      refusal = pass[:allow]&.call(run)
      return WorkflowSweepRows.row(run, "nothing", reason: "refused", message: refusal, cause: "permission_wait") if refusal
      unless WorkflowSweepRows.same_dialog?(@panes.pane_row(run.workspace, pane), dialog, window)
        return WorkflowSweepRows.row(run, "nothing", reason: "pane_changed", cause: "permission_wait",
          message: "pane #{pane} no longer shows the same wait, quiet; the next pass looks again")
      end
      data = {"pane" => pane, "since" => dialog[:since], "waited" => age&.round, "limit" => limit, "screen" => (true if dialog[:screen])}
      data = data.merge("elapsed" => elapsed.round, "timeout" => timeout) if fail_on_timeout
      outcome = @engine.permission_wait_out(run.id, actor: "sweep", step: run.current, attempt: attempt.n, data: data.compact)
      WorkflowSweepRows.engine_row(run, outcome, "timed_out", cause: "permission_wait", message: message, action: "fail")
    end

    # Starts the workspace's daemon. The run is not acted on again in this pass.
    def respawn(run, pass, notes: true)
      workspace = run.workspace
      message = "the agent daemon of '#{workspace}' is not running, so no turn's end is seen"
      unless session_live?(workspace, pass)
        return WorkflowSweepRows.row(run, "nothing", reason: "workspace_stopped", cause: "daemon_down", message: "#{message}, and the workspace has no tmux session, so none is started")
      end
      return WorkflowSweepRows.row(run, "dry_run", message: message, cause: "daemon_down", action: "respawn_daemon") if pass[:dry_run]
      started = (pass[:daemons][workspace] ||= @panes.respawn_daemon(workspace))
      attempt = WorkflowSweepRows.attempt_of(run)
      @engine.note_stall(run.id, actor: "sweep", step: run.current, attempt: attempt, cause: "daemon_down", data: {"workspace" => workspace}) if notes
      unless started[:ok]
        return WorkflowSweepRows.row(run, "failed", reason: "daemon_not_started", cause: "daemon_down", action: "respawn_daemon",
          message: "#{message}, and it could not be started#{": #{started[:detail]}" if started[:detail]}")
      end
      @engine.note_recovery(run.id, actor: "sweep", step: run.current, attempt: attempt, cause: "daemon_down", action: "daemon_respawned") if notes
      WorkflowSweepRows.row(run, "respawned", cause: "daemon_down", action: "respawn_daemon", message: "#{message}; it is running again, and the pane is read on the next pass")
    end

    def evaluate(run, attempt, pass, pane, shown, cause, idle_for, fail_if_incomplete)
      message = "the agent's turn ended and nothing decided step #{run.current} (idle for #{idle_for} seconds)"
      return WorkflowSweepRows.row(run, "dry_run", message: message, cause: cause, action: "evaluate") if pass[:dry_run]
      refusal = pass[:allow]&.call(run)
      return WorkflowSweepRows.row(run, "nothing", reason: "refused", message: refusal, cause: cause) if refusal
      # The proof is read again just before the change, so it is as fresh as the lock allows.
      fresh = @panes.pane_row(run.workspace, pane)
      unless fresh && fresh["kind"] == shown["kind"] && WorkflowPanes.settled?(fresh, @clock.call)
        return WorkflowSweepRows.row(run, "nothing", reason: "pane_changed", message: "pane #{pane} no longer shows the agent's turn over; the next pass looks again", cause: cause)
      end
      outcome = @engine.recover(run.id, actor: "sweep", turn_over: {"step" => run.current, "attempt" => attempt.n}, cause: cause,
        data: {"idle_for" => idle_for}, fail_if_incomplete: fail_if_incomplete)
      WorkflowSweepRows.engine_row(run, outcome, (outcome == :timed_out) ? "timed_out" : "evaluated", cause: cause, message: message, action: "evaluate")
    end

    # Claims under the run's lock, presses with it given up, confirms under it. For `fail` the confirmation is the failure itself.
    # With +cause+ `run_timed_out` it is the run's `timeout_action: interrupt`, and with `budget_spent` the run's
    # `budget` `action: interrupt`: each has its own mark and cause, so a step's `on_timeout: interrupt` on the same
    # attempt does not collide. Neither fails the step, and the run is held by the next attempt's start, as for
    # `hold`. +message+ says why on every row; +details+ and +budget+ go to {WorkflowEngine#claim_interrupt}.
    def press_and_confirm(run, attempt, pass, shown, pane, elapsed, timeout, then_fail:, message:, cause: "timed_out", details: nil, budget: nil)
      action = then_fail ? "fail" : "interrupt"
      # One press serves every cause due on the attempt, whichever came due first.
      marks = WorkflowEngine.sweep_marks(run.to_h)
      sent = WorkflowTransitions::INTERRUPT_MARK_KEYS.each_value.any? { |key| marks.dig(key, "state") == "sent" }
      return time_out(run, attempt, pass, elapsed, timeout, nil) if then_fail && sent
      if WorkflowTransitions.attempt_interrupt_held?(run.to_h, @clock.call)
        return WorkflowSweepRows.row(run, "nothing", reason: "already_interrupted", message: message, cause: cause)
      end
      keys = AgentProvider.find(shown["kind"].to_s)&.interrupt_keys.to_a
      if keys.empty?
        return WorkflowSweepRows.row(run, "nothing", reason: "no_interrupt_key", cause: cause, message: "#{message}, and workspace knows no interrupt key for #{shown["kind"] || "this agent"}")
      end
      return WorkflowSweepRows.row(run, "dry_run", message: message, cause: cause, action: action) if pass[:dry_run]
      refusal = pass[:allow]&.call(run)
      return WorkflowSweepRows.row(run, "nothing", reason: "refused", message: refusal, cause: cause) if refusal
      step_ref = {step: run.current, attempt: attempt.n}
      claim, claim_at = @engine.claim_interrupt(run.id, actor: "sweep", **step_ref, elapsed: elapsed, timeout: timeout, cause: cause,
        details: details, budget: budget)
      unless claim == :claimed
        return WorkflowSweepRows.row(run, "nothing", reason: "already_interrupted", message: message, cause: cause) if claim == :repeat
        return WorkflowSweepRows.engine_row(run, claim, "interrupted", cause: cause, message: message, action: action)
      end
      unless still_working?(run, pane, shown)
        @engine.interrupt_sent(run.id, actor: "sweep", **step_ref, claim_at: claim_at, sent: false, cause: cause)
        return WorkflowSweepRows.row(run, "nothing", reason: "pane_changed", message: "pane #{pane} no longer shows the agent working in this run; nothing was pressed", cause: cause)
      end
      failure = press(run, pane, keys)
      @engine.interrupt_sent(run.id, actor: "sweep", **step_ref, claim_at: claim_at, sent: failure.nil?, record: !then_fail, cause: cause)
      return WorkflowSweepRows.row(run, "failed", reason: "interrupt_failed", message: "could not interrupt pane #{pane}: #{failure}", cause: cause, action: action) if failure
      return WorkflowSweepRows.row(run, "interrupted", message: message, cause: cause, action: action) unless then_fail
      time_out(run, attempt, pass, elapsed, timeout, "the agent was interrupted")
    end

    def press_for_run_deadline(run, attempt, pass, shown, pane, deadline)
      unless shown["state"] == "working"
        return WorkflowSweepRows.row(run, "nothing", reason: "not_working", cause: "run_timed_out", message: "the run's time limit is used, but pane #{pane} does not show the agent working")
      end
      press_and_confirm(run, attempt, pass, shown, pane, deadline["used"], deadline["limit"], then_fail: false, cause: "run_timed_out",
        message: "the run has used #{deadline["used"].round} seconds of its #{deadline["limit"]} second time limit")
    end

    # The ended attempts' tokens and the running attempt's live figure have reached the budget's allowance. The turn
    # the press ends is decided, and the next attempt's start holds the run as `budget_spent`.
    def press_for_budget(run, attempt, pass, shown, pane, elapsed, budget, live)
      used, allowance = budget.values_at("used", "allowance")
      message = "the run has used #{used + live} of its #{allowance} token budget"
      unless shown["state"] == "working"
        return WorkflowSweepRows.row(run, "nothing", reason: "not_working", cause: "budget_spent", message: "#{message}, but pane #{pane} does not show the agent working")
      end
      press_and_confirm(run, attempt, pass, shown, pane, elapsed, nil, then_fail: false, cause: "budget_spent", message: message,
        details: {"used" => used, "allowance" => allowance, "live" => live}, budget: {tokens: live, used: used, allowance: allowance})
    end

    # Read just before the press: the same agent still works in the pane, and the pane is still this run's.
    def still_working?(run, pane, shown)
      fresh = @panes.pane_row(run.workspace, pane)
      !fresh.nil? && fresh["state"] == "working" && fresh["kind"] == shown["kind"] && @panes.run_on(pane) == run.id
    end

    def time_out(run, attempt, pass, elapsed, timeout, note)
      message = "step #{run.current} is #{elapsed.round} seconds in, past its #{timeout} second timeout#{" (#{note})" if note}"
      return WorkflowSweepRows.row(run, "dry_run", message: message, cause: "timed_out", action: "fail") if pass[:dry_run]
      refusal = pass[:allow]&.call(run)
      return WorkflowSweepRows.row(run, "nothing", reason: "refused", message: refusal, cause: "timed_out") if refusal
      outcome = @engine.time_out(run.id, actor: "sweep", step: run.current, attempt: attempt.n, elapsed: elapsed, timeout: timeout)
      WorkflowSweepRows.engine_row(run, outcome, "timed_out", cause: "timed_out", message: message, action: "fail")
    end

    # nil once the keys are pressed; otherwise why they were not.
    def press(run, pane, keys)
      @interrupter.call(run.workspace, pane, keys)
      nil
    rescue Workspace::Error => e
      e.message.lines.first.to_s.strip
    end
  end
end
