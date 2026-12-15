require "digest"
require "time"

module Workspace
  # The digest's reducer: folds one event line, plus the facts re-read for it, into the situations of a
  # {DigestStore} state, and says what changed. It does no I/O and reads no clock of its own, so a spec feeds
  # it hashes and a time.
  #
  # The state is the hash {DigestStore} holds, with string keys; the fold changes `state["situations"]` (key to
  # situation) in place and never touches `revision` or `events_cursor`. A situation is
  # `{"id", "class", "key", "workspace", "refs", "reason", "count", "first_seen", "last_seen", "state",
  # "notified_at", "rev"}`:
  #
  # - `id` is `s_` and 12 hex digits of the SHA1 of the key and the time it opened; a handled situation that
  #   opens again is a new situation with a new id.
  # - `class` is stuck, need, default, fyi, progress or done. `state` is open, deferred or handled; the fold
  #   only sets open and handled.
  # - `refs` is `{"run", "pane", "ask", "inbox" (ids), "request_seq", "boot_id", "agent_id"}`; keys that do not
  #   apply are nil (`inbox` is `[]`). `agent_id` is how a permission is resolved.
  # - `rev` is the revision the store reaches when this transaction saves (`state["revision"] + 1`), which
  #   is what `digest --since` compares. `notified_at` is nil: nothing notifies yet.
  # - Times are the event's own `at` when it has one, else `now`; `last_seen` never goes back.
  #
  # Keys, classes and what resolves each:
  #
  # - `perm:<pane>:<seq>` (need): `permission_requested`; resolved by `permission_resolved` for the same
  #   pane and agent, `agent_state` that is not waiting, `session_ended`, or a request from a new `boot_id`.
  # - `run-stuck:<run>:<reason>` (stuck): a run whose stored reason {WorkflowNeedsMe.stopped?} counts, except
  #   `waiting_lock` (`lock-wait:` covers it) and a `waiting_you` gate (`gate:` covers it); resolved when the
  #   reason differs or the run ends.
  # - `run-paused:<run>` (need, reason `paused`): a going run whose view has `paused`; while it is open the run
  #   has no `run-stuck:` (resume refuses a paused run), and unpausing resolves it so the stop shows again.
  #   A pause writes no `workflow_changed` when the fingerprint does not move, so the reconcile may be what sees it.
  # - `gate:<run>:<step>` (need): a run whose re-read shows a gate waiting.
  # - `ask:<ws>:<id>` (default), `waiting:<pane>` (need), `queue-held:<ws>:<item or "paused">` (stuck).
  # - `lock-wait:<repo>:<lock>` (fyi, stuck after {LOCK_WAIT_LIMIT}).
  # - `inbox-group:<scope>:<type>:<dedupe key or title>`: alert is need, review_request is default, todo and
  #   note are fyi. A review_request whose run has ended, or is unknown, is left out.
  # - `worktree_finished` resolves that workspace's `perm:` and `waiting:` situations; asks, inbox groups and
  #   queue holds stay open while their stores still hold them.
  # - `progress:<run>`, `progress:plan:<ws>` and `progress:queue:<ws>` (progress) and `done:<run or ws>` (done): one per subject, replaced in place; both
  #   are handled after {AGE_OUT}.
  #
  # == Facts
  #
  # Facts are plain hashes with string keys, built by the code that reads the stores ({DigestReads}). A fact
  # that is absent means "not read": the fold then trusts the event, or does nothing when the event alone
  # says too little. The hash {#fold} takes holds the re-read of the one thing a line names:
  #
  #   run:   {"id", "workspace", "state", "step", "reason" (a code or nil), "reason_kind", "reason_since" (ISO 8601),
  #           "paused" (a hash or nil), "gate_waiting" (true or false),
  #           "terminal" (true for a run that ended, is unknown or was pruned)}
  #   asks:  [{"id", "question", "pane_id"}]       # that workspace's open asks
  #   inbox: {"scope", "workspace", "items" => [{"id", "type", "title", "dedupe_key", "state", "run_id",
  #           "run_terminal" (false for a review_request whose run is going, else true or nil)}]}
  #   queue: {"workspace", "paused", "held" => [{"id", "reason"}]}
  #   pane:  {"pane_id", "workspace", "state", "waiting_reason" ("permission", another reason or nil)}
  #
  # {#reconcile} takes the full read: `runs` (the going runs, each shaped as `run` above), `asks` (each also
  # with `workspace`), `inbox` (one entry per scope, empty scopes too), `queues` and `panes` (one per pane),
  # every key optional. A key that is present replaces what the fold holds for it: situations with no match
  # in it are resolved.
  class DigestFold
    # Event types the digest reads; everything else, tool events first, is dropped.
    ALLOWED_TYPES = %w[
      permission_requested permission_resolved notification agent_state agent_alert session_ended
      workflow_changed workflow_run_skipped workflow_process_exited
      ask_created ask_answered ask_withdrawn inbox_changed
      work_queue_item_started work_queue_item_finished work_queue_item_held work_queue_paused
      lock_wait_started lock_acquired lock_released lock_takeover dev_stopped
      worktree_finished plan_progress
      gap lock_wait_gave_up lock_wait_cleared lock_wait_abandoned
    ].freeze

    # Notification types that mean the agent waits on a person. With no pane fact to say so, any other type
    # (`idle_prompt`, `auth_success`) opens no wait.
    WAITING_NOTIFICATIONS = %w[permission_prompt permission_request elicitation_dialog].freeze

    # Seconds a lock wait stays fyi before it counts as stuck, as {WorkflowNeedsMe} does.
    LOCK_WAIT_LIMIT = 30 * 60

    # Seconds a progress or done situation stays open.
    AGE_OUT = 24 * 60 * 60

    # Class of each inbox type; any other type is fyi.
    INBOX_CLASSES = {"alert" => "need", "review_request" => "default"}.freeze

    TERMINAL_STATES = %w[completed failed cancelled].freeze
    POLICY_RESOLVERS = %w[policy hang_guard].freeze
    TEXT_LIMIT = 200
    # `Time.new` reads a full ISO 8601 stamp without the clock; Ruby 3.4's `Time.iso8601` calls `Time.now`,
    # and the fold never reads the clock. The pattern keeps `Time.new` from taking a bare year or a date.
    ISO_STAMP = /\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:\d\d)?\z/
    private_constant :TERMINAL_STATES, :POLICY_RESOLVERS, :TEXT_LIMIT, :ISO_STAMP

    # One call's working set: the state, the time stamped on what changes, the revision and the changes so far.
    Pass = Struct.new(:state, :at, :rev, :changes)
    private_constant :Pass

    # @param line [Hash] an event line
    # @return [Boolean] whether the digest reads this type
    def allowed?(line)
      ALLOWED_TYPES.include?(line["type"])
    end

    # Folds one line into the state.
    #
    # @param state [Hash] a {DigestStore} state; changed in place
    # @param line [Hash] an event line as {EventStream} reads it
    # @param facts [Hash] the re-read for this line (see the class docs); `{}` when none was read
    # @param now [Time] stands in for a line with no `at`
    # @return [Array<Hash>] `{kind: :opened | :updated | :resolved, situation:}` in order, each situation a copy
    #   as it stood after that change; a line the digest does not read, or a resolve with no match, gives `[]`
    def fold(state, line, facts: {}, now: Time.now)
      return [] unless allowed?(line)
      pass = new_pass(state, stamp(line["at"], now))
      apply(pass, line["type"], fields(line), facts || {})
      pass.changes
    end

    # Folds a batch, then ages situations ({#tick}). A policy decision (`permission_resolved` with `wait_ms: 0`
    # by `policy` or `hang_guard`) closes a request that no person ever saw: when its request came in the same
    # batch, both vanish from the state and from the changes.
    #
    # @param state [Hash] a {DigestStore} state; changed in place
    # @param lines [Array<Hash>] event lines, oldest first
    # @param now [Time]
    # @yieldparam line [Hash] each line, to get the facts re-read for it
    # @yieldreturn [Hash] those facts; a missing block means none
    # @return [Array<Hash>] the changes, as {#fold} returns them
    def fold_batch(state, lines, now: Time.now)
      opened = []
      changes = []
      lines.each do |line|
        keys = policy_decided?(line) ? open_perm_keys(state, line) : []
        if keys.any? && (keys - opened).empty?
          keys.each { |key| state["situations"].delete(key) }
          changes.reject! { |change| keys.include?(change[:situation]["key"]) }
          next
        end
        found = fold(state, line, facts: block_given? ? yield(line) : {}, now: now)
        opened.concat(found.select { |change| change[:kind] == :opened }.map { |change| change[:situation]["key"] })
        changes.concat(found)
      end
      changes.concat(tick(state, now: now))
    end

    # Ages situations: a lock wait over {LOCK_WAIT_LIMIT} old becomes stuck, and progress and done
    # situations unseen for {AGE_OUT} are resolved.
    #
    # @param state [Hash] a {DigestStore} state; changed in place
    # @param now [Time]
    # @return [Array<Hash>] the changes, as {#fold} returns them
    def tick(state, now: Time.now)
      pass = new_pass(state, stamp(nil, now))
      state["situations"].each_value do |situation|
        next if situation["state"] == "handled"
        age = now - (parse_time(situation["first_seen"]) || now)
        if situation["key"].start_with?("lock-wait:") && situation["class"] == "fyi" && age > LOCK_WAIT_LIMIT
          situation["class"] = "stuck"
          situation["rev"] = pass.rev
          record(pass, :updated, situation)
        elsif %w[progress done].include?(situation["class"]) && now - (parse_time(situation["last_seen"]) || now) > AGE_OUT
          resolve_situation(pass, situation)
        end
      end
      pass.changes
    end

    # Replaces what the stores back with a full read, then ages ({#tick}).
    #
    # @param state [Hash] a {DigestStore} state; changed in place
    # @param facts [Hash] the full read (see the class docs)
    # @param now [Time]
    # @return [Array<Hash>] the changes, as {#fold} returns them
    def reconcile(state, facts, now: Time.now)
      pass = new_pass(state, stamp(nil, now))
      reconcile_runs(pass, facts["runs"]) if facts["runs"]
      sync(pass, "ask:", Array(facts["asks"]).map { |ask| ask_spec(ask, ask["workspace"]) }) if facts["asks"]
      reconcile_inbox(pass, facts["inbox"]) if facts["inbox"]
      reconcile_queues(pass, facts["queues"]) if facts["queues"]
      reconcile_panes(pass, facts["panes"]) if facts["panes"]
      pass.changes + tick(state, now: now)
    end

    private

    def apply(pass, type, f, facts)
      case type
      when "permission_requested" then open_permission(pass, f)
      when "permission_resolved" then resolve_permission(pass, f)
      when "notification", "agent_alert" then note_waiting(pass, f, facts["pane"]) if type == "notification" || f["kind"] == "waiting"
      when "agent_state" then agent_state(pass, f, facts["pane"])
      when "session_ended" then pane_gone(pass, f["pane_id"])
      when "workflow_changed" then workflow_changed(pass, f, facts["run"])
      when "workflow_process_exited" then process_exited(pass, f, facts["run"])
      when "ask_created", "ask_answered", "ask_withdrawn" then ask_event(pass, type, f, facts["asks"])
      when "inbox_changed" then inbox_changed(pass, facts["inbox"])
      when "work_queue_item_started" then upsert(pass, "progress:queue:#{f["workspace"]}", "progress", f["workspace"], reason: "queue item #{f["id"]}")
      when "work_queue_item_finished" then queue_finished(pass, f, facts["queue"])
      when "work_queue_item_held", "work_queue_paused" then queue_held(pass, type, f, facts["queue"])
      when "lock_wait_started" then lock_wait_started(pass, f)
      when "lock_acquired", "lock_released", "lock_takeover", "dev_stopped",
        "lock_wait_gave_up", "lock_wait_cleared", "lock_wait_abandoned" then lock_wait_ended(pass, f)
      when "worktree_finished" then worktree_finished(pass, f)
      when "plan_progress" then upsert(pass, "progress:plan:#{f["workspace"]}", "progress", f["workspace"], reason: clean(f["current"]) || "plan progress")
      end
    end

    # --- permissions and waits

    def open_permission(pass, f)
      pane = f["pane_id"]
      return unless pane && f["seq"]
      resolve_perms(pass, pane) { |s| s["refs"]["boot_id"] && f["boot_id"] && s["refs"]["boot_id"] != f["boot_id"] }
      resolve(pass, "waiting:#{pane}")
      upsert(pass, "perm:#{pane}:#{f["seq"]}", "need", f["workspace"], reason: "permission for #{clean(f["tool"]) || "a tool"}",
        refs: {"pane" => pane, "request_seq" => f["seq"], "boot_id" => f["boot_id"], "agent_id" => blank_to_nil(f["agent_id"])})
    end

    def resolve_permission(pass, f)
      agent = blank_to_nil(f["agent_id"])
      resolve_perms(pass, f["pane_id"]) { |s| s["refs"]["agent_id"] == agent }
    end

    def note_waiting(pass, f, pane_fact)
      pane = f["pane_id"]
      return unless pane
      return resolve(pass, "waiting:#{pane}") if pane_fact && pane_fact["state"] != "waiting"
      return if pane_fact && pane_fact["waiting_reason"] == "permission"
      return if open_perms(pass.state, pane).any?
      return if pane_fact.nil? && f["type"] == "notification" && !WAITING_NOTIFICATIONS.include?(f["notification_type"])
      reason = (pane_fact && pane_fact["waiting_reason"]) || f["notification_type"] || "waiting"
      upsert(pass, "waiting:#{pane}", "need", f["workspace"], reason: clean(reason), refs: {"pane" => pane})
    end

    def agent_state(pass, f, pane_fact)
      return note_waiting(pass, f, pane_fact) if f["state"] == "waiting"
      pane_gone(pass, f["pane_id"])
    end

    def pane_gone(pass, pane)
      return unless pane
      resolve(pass, "waiting:#{pane}")
      resolve_perms(pass, pane) { true }
    end

    def resolve_perms(pass, pane, &block)
      return unless pane
      open_perms(pass.state, pane).select(&block).each { |s| resolve_situation(pass, s) }
    end

    def open_perms(state, pane)
      state["situations"].values.select do |s|
        s["state"] != "handled" && s["key"].start_with?("perm:#{pane}:")
      end
    end

    def policy_decided?(line)
      line["type"] == "permission_resolved" && line["wait_ms"] == 0 && POLICY_RESOLVERS.include?(line["by"])
    end

    def open_perm_keys(state, line)
      agent = blank_to_nil(line["agent_id"])
      open_perms(state, line["pane_id"]).select { |s| s["refs"]["agent_id"] == agent }.map { |s| s["key"] }
    end

    # --- runs

    def workflow_changed(pass, f, run_fact)
      run_id = f["run_id"]
      return unless run_id
      view = {"state" => f["state"], "step" => f["step"], "reason" => f["reason"]}.merge(run_fact || {})
      view["gate_waiting"] = nil unless run_fact&.key?("gate_waiting")
      apply_run(pass, run_id, f["workspace"] || view["workspace"], view, progress: true, bump: true)
    end

    def process_exited(pass, f, run_fact)
      return unless f["run_id"] && run_fact
      failed = (f["exit_code"] && f["exit_code"] != 0) || f["signal"]
      apply_run(pass, f["run_id"], f["workspace"] || run_fact["workspace"], run_fact, progress: false, bump: true) if failed
    end

    def apply_run(pass, run_id, workspace, view, progress:, bump:)
      refs = {"run" => run_id}
      if view["terminal"] || TERMINAL_STATES.include?(view["state"])
        %W[run-stuck:#{run_id}: gate:#{run_id}:].each { |prefix| sync(pass, prefix, []) }
        resolve(pass, "run-paused:#{run_id}")
        resolve(pass, "progress:#{run_id}")
        upsert(pass, "done:#{run_id}", "done", workspace, reason: "completed", refs: refs, bump: false) if view["state"] == "completed"
        return
      end
      view = apply_park(view, pass)
      paused = view["paused"] ? "run-paused:#{run_id}" : nil
      stuck = (!paused && stuck_run?(view, pass)) ? "run-stuck:#{run_id}:#{view["reason"]}" : nil
      resolve_prefix(pass, "run-stuck:#{run_id}:", except: stuck)
      resolve(pass, "run-paused:#{run_id}") unless paused
      upsert(pass, stuck, "stuck", workspace, reason: view["reason"], refs: refs, bump: bump) if stuck
      upsert(pass, paused, "need", workspace, reason: "paused", refs: refs, bump: bump) if paused
      gate(pass, run_id, workspace, view, bump: bump)
      run_progress(pass, run_id, workspace, view) if progress
    end

    # A parked resume hides the stored reason while it waits, as `workflow status` does (the one rule is
    # {WorkflowEngine.parked}); past its limit, or with an unreadable one, the run reads `waiting_you`
    # (dispatch), unless a gate is what waits. With no pass time (the fold never reads the clock) a park counts as waiting.
    def apply_park(view, pass)
      return view unless view["parked"]
      now = parse_time(pass.at)
      return view.merge("reason" => nil, "reason_kind" => nil, "reason_since" => nil) if now.nil? || WorkflowEngine.parked({"parked" => view["parked"]}, now) == :waiting
      return view if view["gate_waiting"]
      view.merge("reason" => "waiting_you", "reason_kind" => "dispatch", "reason_since" => view["parked"].is_a?(Hash) ? view["parked"]["expires_at"] : nil)
    end

    def stuck_run?(view, pass)
      code = view["reason"]
      return false if code.nil? || code == "waiting_lock" || (code == "waiting_you" && view["reason_kind"] == "gate")
      since = parse_time(view["reason_since"])
      # Known gaps: the digest's run facts carry no reason actions, so a `retry_backoff` that needs another
      # pane is never stuck here, while `workflow status --needs-me` lists it. `turn_ended_incomplete` opens
      # at once: the digest has no pane read, so it lacks WorkflowStatus's 10 s grace and its "pane working
      # again" hide. `waiting_lock` returned above, so `since` and `now` do not change the answer here;
      # `stopped?` needs them only for its own lock rule.
      WorkflowNeedsMe.stopped?(code, since: since, now: parse_time(pass.at) || since)
    end

    def gate(pass, run_id, workspace, view, bump: true)
      prefix = "gate:#{run_id}:"
      step = view["step"]
      case view["gate_waiting"]
      when true
        resolve_prefix(pass, prefix, except: "#{prefix}#{step}")
        upsert(pass, "#{prefix}#{step}", "need", workspace, reason: "gate", refs: {"run" => run_id}, bump: bump)
      when false
        resolve_prefix(pass, prefix)
      else
        keep = (view["reason"] == "waiting_you") ? "#{prefix}#{step}" : nil
        resolve_prefix(pass, prefix, except: keep)
      end
    end

    def run_progress(pass, run_id, workspace, view)
      key = "progress:#{run_id}"
      reason = "step #{view["step"]}"
      existing = pass.state["situations"][key]
      return if existing && existing["state"] != "handled" && existing["reason"] == reason
      upsert(pass, key, "progress", workspace, reason: reason, refs: {"run" => run_id})
    end

    def reconcile_runs(pass, runs)
      runs.each { |run| apply_run(pass, run["id"], run["workspace"], run, progress: false, bump: false) }
      going = runs.map { |run| run["id"] }
      pass.state["situations"].values.each do |s|
        next unless s["key"].start_with?("run-stuck:", "run-paused:", "gate:")
        resolve_situation(pass, s) unless going.include?(s["refs"]["run"])
      end
    end

    # --- asks, inbox, queue

    def ask_spec(ask, workspace)
      {key: "ask:#{workspace}:#{ask["id"]}", cls: "default", workspace: workspace,
       reason: clean(ask["question"]) || "question", refs: {"ask" => ask["id"], "pane" => ask["pane_id"]},
       first_seen: parse_time(ask["asked_at"])&.utc&.iso8601(3)}
    end

    def ask_event(pass, type, f, asks)
      workspace = f["workspace"]
      if asks
        return sync(pass, "ask:#{workspace}:", asks.map { |ask| ask_spec(ask, workspace) })
      end
      key = "ask:#{workspace}:#{f["id"]}"
      return resolve(pass, key) unless type == "ask_created"
      spec = ask_spec({"id" => f["id"], "pane_id" => f["pane_id"]}, workspace)
      upsert(pass, key, spec[:cls], workspace, reason: spec[:reason], refs: spec[:refs], first_seen: spec[:first_seen])
    end

    def inbox_changed(pass, scope_fact)
      return unless scope_fact
      sync(pass, "inbox-group:#{scope_fact["scope"]}:", inbox_specs(scope_fact))
    end

    def inbox_specs(scope_fact)
      items = Array(scope_fact["items"]).select { |item| item["state"].nil? || item["state"] == "open" }
      items = items.reject { |item| item["type"] == "review_request" && item["run_terminal"] != false }
      items.group_by { |item| [item["type"], item["dedupe_key"] || item["title"]] }.map do |(type, label), group|
        {key: "inbox-group:#{scope_fact["scope"]}:#{type}:#{label}", cls: INBOX_CLASSES.fetch(type, "fyi"),
         workspace: scope_fact["workspace"], reason: clean(group.first["title"]), count: group.size,
         refs: {"inbox" => group.map { |item| item["id"] }, "run" => group.first["run_id"]}}
      end
    end

    def reconcile_inbox(pass, scopes)
      sync(pass, "inbox-group:", scopes.flat_map { |scope| inbox_specs(scope) })
    end

    def queue_specs(queue)
      workspace = queue["workspace"]
      specs = Array(queue["held"]).map do |item|
        {key: "queue-held:#{workspace}:#{item["id"]}", cls: "stuck", workspace: workspace, reason: clean(item["reason"]) || "held"}
      end
      specs << {key: "queue-held:#{workspace}:paused", cls: "stuck", workspace: workspace, reason: "paused"} if queue["paused"]
      specs
    end

    def reconcile_queues(pass, queues)
      sync(pass, "queue-held:", queues.flat_map { |queue| queue_specs(queue) })
    end

    def queue_held(pass, type, f, queue)
      return sync(pass, "queue-held:#{f["workspace"]}:", queue_specs(queue)) if queue
      item = (type == "work_queue_paused") ? "paused" : f["id"]
      upsert(pass, "queue-held:#{f["workspace"]}:#{item}", "stuck", f["workspace"], reason: clean(f["reason"]) || "held")
    end

    def queue_finished(pass, f, queue)
      resolve(pass, "progress:queue:#{f["workspace"]}")
      return sync(pass, "queue-held:#{f["workspace"]}:", queue_specs(queue)) if queue
      resolve(pass, "queue-held:#{f["workspace"]}:#{f["id"]}")
    end

    def worktree_finished(pass, f)
      workspace = f["workspace"] || f["project"]
      return unless workspace
      workspace_ended(pass, workspace)
      upsert(pass, "done:#{workspace}", "done", workspace, reason: "finished: #{f["outcome"] || "done"}")
    end

    # A workspace that was finished, killed or pruned has nobody to wait on: its permissions and waits end.
    # Asks, inbox groups and queue holds are left alone: their stores outlive the workspace and the next full
    # re-read still reads them, so resolving them here would reopen them under a new id.
    def workspace_ended(pass, workspace)
      pass.state["situations"].values.each do |s|
        next unless s["workspace"] == workspace && s["key"].start_with?("perm:", "waiting:")
        resolve_situation(pass, s)
      end
    end

    # --- locks and panes

    def lock_wait_started(pass, f)
      return unless f["lock"]
      upsert(pass, "lock-wait:#{f["project"] || f["workspace"]}:#{f["lock"]}", "fyi", f["workspace"],
        reason: "waiting for the #{f["lock"]} lock", refs: {"run" => f["run_id"]})
    end

    def lock_wait_ended(pass, f)
      lock = f["lock"]
      return unless lock
      repos = [f["project"], f["workspace"]].compact
      pass.state["situations"].values.each do |s|
        next unless repos.any? { |repo| s["key"] == "lock-wait:#{repo}:#{lock}" }
        resolve_situation(pass, s) unless s["state"] == "handled"
      end
    end

    def reconcile_panes(pass, panes)
      waiting = panes.select { |pane| pane["state"] == "waiting" }
      waiting.each do |pane|
        next if pane["waiting_reason"] == "permission" || open_perms(pass.state, pane["pane_id"]).any?
        upsert(pass, "waiting:#{pane["pane_id"]}", "need", pane["workspace"], reason: clean(pane["waiting_reason"]) || "waiting",
          refs: {"pane" => pane["pane_id"]}, bump: false)
      end
      ids = waiting.map { |pane| pane["pane_id"] }
      pass.state["situations"].values.each do |s|
        next unless s["key"].start_with?("waiting:", "perm:")
        resolve_situation(pass, s) unless s["state"] == "handled" || ids.include?(s["refs"]["pane"])
      end
    end

    # --- situations

    def new_pass(state, at)
      Pass.new(state, at, state["revision"].to_i + 1, [])
    end

    # Opens the situation, or, when it is open already, updates it: with +bump+ as a repeat of its event
    # (count and last_seen only, plus what the event now says), without it to what +count+ and the rest say.
    def upsert(pass, key, cls, workspace, reason: nil, refs: {}, count: nil, bump: true, first_seen: nil)
      existing = pass.state["situations"][key]
      if existing.nil? || existing["state"] == "handled"
        situation = {"id" => "s_" + Digest::SHA1.hexdigest("#{key}#{pass.at}")[0, 12], "class" => cls, "key" => key,
                     "workspace" => workspace, "refs" => blank_refs.merge(refs), "reason" => reason, "count" => count || 1,
                     "first_seen" => first_seen || pass.at, "last_seen" => pass.at, "state" => "open", "notified_at" => nil, "rev" => pass.rev}
        pass.state["situations"][key] = situation
        record(pass, :opened, situation)
      elsif bump
        existing.merge!("workspace" => workspace || existing["workspace"], "reason" => reason || existing["reason"],
          "refs" => existing["refs"].merge(refs.compact), "count" => existing["count"].to_i + 1,
          "last_seen" => [existing["last_seen"].to_s, pass.at].max, "rev" => pass.rev)
        record(pass, :updated, existing)
      else
        wanted = {"class" => cls, "workspace" => workspace || existing["workspace"], "reason" => reason || existing["reason"], "refs" => existing["refs"].merge(refs),
                  "count" => count || existing["count"]}
        return if wanted.all? { |name, value| existing[name] == value }
        existing.merge!(wanted).merge!("last_seen" => [existing["last_seen"].to_s, pass.at].max, "rev" => pass.rev)
        record(pass, :updated, existing)
      end
    end

    # Makes the open situations under +prefix+ exactly +specs+: upserts each, resolves the rest.
    def sync(pass, prefix, specs)
      specs.each do |spec|
        upsert(pass, spec[:key], spec[:cls], spec[:workspace], reason: spec[:reason], refs: spec.fetch(:refs, {}),
          count: spec[:count], bump: false, first_seen: spec[:first_seen])
      end
      resolve_prefix(pass, prefix, except: specs.map { |spec| spec[:key] })
    end

    def resolve(pass, key)
      situation = pass.state["situations"][key]
      resolve_situation(pass, situation) if situation
    end

    def resolve_prefix(pass, prefix, except: nil)
      kept = Array(except)
      pass.state["situations"].values.each do |s|
        resolve_situation(pass, s) if s["key"].start_with?(prefix) && !kept.include?(s["key"])
      end
    end

    def resolve_situation(pass, situation)
      return if situation["state"] == "handled"
      situation.merge!("state" => "handled", "last_seen" => [situation["last_seen"].to_s, pass.at].max, "rev" => pass.rev)
      record(pass, :resolved, situation)
    end

    def record(pass, kind, situation)
      pass.changes << {kind: kind, situation: Marshal.load(Marshal.dump(situation))}
    end

    def blank_refs
      {"run" => nil, "pane" => nil, "ask" => nil, "inbox" => [], "request_seq" => nil, "boot_id" => nil, "agent_id" => nil}
    end

    # A lifecycle line carries its fields under `data`, a hook line flat; both read the same.
    def fields(line)
      data = line["data"]
      data.is_a?(Hash) ? line.except("data").merge(data) : line
    end

    def stamp(text, now)
      (parse_time(text) || now).utc.iso8601(3)
    end

    def parse_time(text)
      text = text.to_s
      return nil unless ISO_STAMP.match?(text)
      Time.new(text)
    rescue ArgumentError
      nil
    end

    def clean(text)
      cleaned = text.to_s.gsub(/[[:cntrl:]]+/, " ").strip[0, TEXT_LIMIT]
      cleaned unless cleaned.nil? || cleaned.empty?
    end

    def blank_to_nil(value)
      (value.nil? || value.to_s.empty?) ? nil : value
    end
  end
end
