require "delegate"
require "fileutils"
require "time"
require "tmpdir"

module Workspace
  # Plays a workflow through the real {WorkflowEngine} with a scripted fake agent ({WorkflowSimScript}),
  # to see how its loops, gates, retries and token budget behave without spending a run.
  #
  # The engine is the real one. Everything it touches outside itself is replaced: a run store, a checkout
  # and the artifacts in a temporary directory (removed afterwards), a pane that is only a name, locks that are
  # always free, a clock that only moves when a retry's wait is over, and the checks and proofs, which are never
  # run: the script says how each one comes out. No tmux, daemon, inbox, notifier, event log, task or lock
  # file is read or written, and nothing of the real run store.
  #
  # The fake agent acts when the engine says a step is waiting for it: it writes the step's files, reports if the
  # script says so, and ends its turn. The simulation ends when the run is finished, when it waits for a person
  # (a failed check, a spent budget, a missing file, a refusal), or after {MAX_ACTIONS} actions.
  #
  # A `fan_out` group plays as the engine runs it: every sibling starts at once, the first in {PANE} and each after it
  # in a new pane ({SimPanes#spawn_author}); the fake agent ends the siblings' turns one at a time in the group's step
  # order, and the engine's join decides what follows.
  class WorkflowSimulator
    # The most actions (agent turns, gate decisions, ended waits) one simulation takes.
    MAX_ACTIONS = 200

    # The pane the run is bound to; it exists only here.
    PANE = "%sim".freeze

    # The workspace the run is in.
    WORKSPACE = "simulation".freeze

    # The pane a round's reviewers write in; like {PANE} it exists only here.
    REVIEW_PANE = "%simreview".freeze

    # The revision a round is delivered with, and the one {SimRevision} answers when the script says the work moved.
    REVISION = "simulated-revision".freeze
    CHANGED_REVISION = "simulated-revision-changed".freeze

    RUN_ID = "wr_simulated".freeze
    # Where the simulated time starts; it is the same every time so a transcript can be compared.
    START = Time.utc(2026, 1, 1)

    # @param engine_factory [#call] given the engine's collaborators as keywords, returns a {WorkflowEngine}
    # @param tmpdir [#call] as `Dir.mktmpdir`: given a prefix, yields a directory and removes it after
    # @param max_actions [Integer] the most actions played before the run is capped
    def initialize(engine_factory:, tmpdir: Dir.method(:mktmpdir), max_actions: MAX_ACTIONS)
      @max_actions = max_actions
      @engine_factory = engine_factory
      @tmpdir = tmpdir
    end

    # @param definition [Workspace::WorkflowDefinition]
    # @param script [Workspace::WorkflowSimScript]
    # @param inputs [Hash{String=>String}] the input values; they win over the script's
    # @return [Hash{String=>Object}] "workflow", "inputs" (as the run used them), "outcome" (`completed`, `failed`, `cancelled`, `stopped`
    #   or `capped`), "stopped" (the step, attempt and reason code when the run waits for a person),
    #   "capped", "max_actions", "actions", "run" (state, current step, reason code, loops), "steps"
    #   (each step's attempts: n, outcome, code), "budget" (the token reading, or nil) and "transitions" (the
    #   run's history: n, at (seconds into the simulation), type and the event's own keys)
    # @raise [Workspace::Error] the engine's refusals of a start (`input_required`, `invalid_input`, ...)
    def call(definition:, script:, inputs: {})
      @tmpdir.call("workspace-simulate") do |dir|
        play(definition, script, script.inputs.merge(inputs), dir)
      end
    rescue SystemCallError => e
      raise Workspace::Error.new("Workflow #{definition.to_h["id"]} can't be simulated: a file or directory it needs could not be made (#{e.class.name.split("::").last}), " \
        "for instance two `produces:` entries where one is a directory of the other.",
        code: "invalid_workflow", details: {"workflow" => definition.to_h["id"], "error" => e.class.name.split("::").last})
    end

    # The revision an attempt's work has: the first attempt's {REVISION}, and a later one's its own, unless the script
    # says the attempt changed nothing (`unchanged: true`), when it is the attempt before's.
    #
    # @param script [WorkflowSimScript]
    # @param step [String]
    # @param number [Integer] the attempt
    # @return [String]
    def self.revision_of(script, step, number)
      number -= 1 while number > 1 && script.attempt(step, number)["unchanged"] == true
      (number <= 1) ? REVISION : "#{REVISION}-#{number}"
    end

    private

    def play(definition, script, inputs, dir)
      clock = SimClock.new
      store = WorkflowRunStore.new(dir: File.join(dir, "state", "runs"), archive_dir: File.join(dir, "state", "archive"),
        clock: clock, id_generator: -> { RUN_ID })
      panes = SimPanes.new
      guard = SimGuard.new(script)
      records = SimRecords.new(WorkflowAttemptRecord.new(guard: guard, clock: clock))
      checkout = File.join(dir, "checkout")
      FileUtils.mkdir_p(checkout)
      engine = @engine_factory.call(store: store, resources: SimResources.new, composer: SimComposer.new, panes: panes, checker: SimChecker.new(script),
        commands_config: SimCommands.new, lineage: SimLineage.new, git: SimGit.new, guard: guard, excludes: SimExcludes.new, gate_note: SimGateNote.new,
        attempt_record: records, require_check: SimRequire.new(script, guard), exec_program: SimExecProgram.new, review_round: round_runner(store, script), review_closer: ->(_run_id, _round) {},
        review_tally: WorkflowReviewTally.new(proof: SimVerdictProof.new), review_revision: SimRevision.new(script), clock: clock)
      run = WorkflowRun.from_h(engine.start(definition: definition, workspace: WORKSPACE, worktree: checkout, inputs: inputs, pane: PANE, actor: "person"))
      actions, capped = drive(engine, store, run.id, definition.to_h, script, clock, records, guard)
      report(store, run.id, definition.to_h, clock, actions, capped, panes)
    end

    # Stands in for a round's delivery ({WorkflowReviewRound}): the review window is a pane that is only a name, and the
    # round is delivered at once, recording what the real one records (no window id, prompt file or packs: there are
    # none) and its `review_delivered` line, judging the revision the engine handed it (a rerun's, or one compared with
    # a rejected round's) or else the attempt's ({.revision_of}). When the runner records more, this stub must copy it.
    def round_runner(store, script)
      lambda do |run_id, review|
        run = store.change(run_id) do |read|
          hash = read.thawed
          revision = review["revision"] || self.class.revision_of(script, review["step"], review["attempt"])
          round = hash["steps"][hash["current"]]["review"]
          round.merge!("pane" => REVIEW_PANE, "delivery" => nil, "revision" => revision, "packs" => [], "panes" => (Array(round["panes"]) | [REVIEW_PANE]))
          round.delete("uncleared")
          WorkflowRun.from_h(hash)
        end
        store.record_event(run_id, "review_delivered", review.slice("step", "attempt", "round").merge("pane" => REVIEW_PANE, "window" => nil, "reused" => false))
        run
      end
    end

    # The fake agent and the fake person, one move at a time, until the run is finished or waits for a real person.
    def drive(engine, store, id, data, script, clock, records, guard)
      actions = 0
      marks = []
      loop do
        run = store.run(id)
        return [actions, false] if WorkflowRunStore::TERMINAL_STATES.include?(run.state)
        return [actions, true] if actions >= @max_actions
        move, step = next_move(run, script, marks)
        return [actions, false] unless move
        actions += 1
        begin
          act(move, step, engine, store, run, data, script, clock, records, guard)
          marks << [move, step, run.step(step).last_attempt&.n] if %i[pause turn].include?(move)
        rescue Workspace::Error => e
          store.record_event(id, "simulated_refused", "code" => e.code, "message" => e.message.lines.first.to_s.strip)
          return [actions, false]
        end
      end
    end

    # The next move and the step it is for. Outside a group that is the run's current step. While a fan_out group is
    # under way every sibling is looked at, in the group's step order: first each running sibling's agent ends its turn,
    # then each sibling's gate is decided, then a sibling's backoff is waited out, so siblings at work finish before the
    # clock jumps.
    def next_move(run, script, marks)
      state = run.steps.fetch(run.current)
      here = [run.current, state.last_attempt&.n]
      return [:unpause, run.current] if run.paused && unpause?(script, marks)
      return [:pause, run.current] if !run.paused && state.state == "running" && here.last && script.attempt(*here).key?("pause") && !marks.include?([:pause, *here])
      siblings = siblings_of(run, run.current)
      return group_move(run, siblings) if siblings
      return [:backoff, run.current] if waiting_out?(run, run.current)
      return [:gate, run.current] if state.gate_waiting?
      return [:review, run.current] if state.state == "reviewing" && run.reason_for(run.current).nil? && !run.parked && state.review.is_a?(Hash) && state.review["pane"] == REVIEW_PANE
      [:turn, run.current] if at_work?(run, run.current)
    end

    # No review move: a fan_out sibling can't take `review:` (the definition refuses it).
    def group_move(run, siblings)
      step = siblings.find { |id| at_work?(run, id) }
      return [:turn, step] if step
      step = siblings.find { |id| run.step(id).gate_waiting? }
      return [:gate, step] if step
      step = siblings.find { |id| waiting_out?(run, id) }
      [:backoff, step] if step
    end

    def at_work?(run, step)
      run.step(step).state == "running" && run.reason_for(step).nil? && !run.parked
    end

    def waiting_out?(run, step)
      backoff = run.backoff_for(step)
      backoff.is_a?(Hash) && backoff["to"].is_a?(String) && !backoff["blocked"]
    end

    # The ids of +step+'s fan_out group in step order; nil for a step in no group.
    def siblings_of(run, step)
      WorkflowDefinition.siblings_of(run.definition, step)
    end

    # The step keyword the engine's calls take for a fan_out sibling, which names the one it is about; empty otherwise.
    def step_kw(run, step)
      WorkflowRun.step_scoped?(run.to_h, step) ? {step: step} : {}
    end

    # Whether the attempt that paused the run says to unpause, once its agent's turn has ended.
    def unpause?(script, marks)
      paused = marks.reverse.find { |each| each.first == :pause }
      paused && marks.include?([:turn, *paused.drop(1)]) && script.attempt(*paused.drop(1))["unpause"] == true
    end

    def act(move, step, engine, store, run, data, script, clock, records, guard)
      id = run.id
      case move
      when :backoff
        clock.advance_to(Time.iso8601(run.backoff_for(step)["until"]))
        store.record_event(id, "simulated_wait", "step" => step, "until" => run.backoff_for(step)["until"])
        engine.tick(id, actor: "daemon")
      when :gate
        number = run.step(step).last_attempt.n
        said = script.attempt(step, number)
        if said["gate"] == "reject"
          note = said["note"] || "rejected by the script"
          store.record_event(id, "simulated_person", "action" => "reject", "step" => step, "attempt" => number)
          engine.reject(id, actor: "person", note: note, **step_kw(run, step))
        else
          store.record_event(id, "simulated_person", "action" => "approve", "step" => step, "attempt" => number)
          engine.approve(id, actor: "person", note: said["note"], **step_kw(run, step))
        end
      when :pause
        text = said_text(script, run)
        store.record_event(id, "simulated_person", "action" => "pause", "step" => step)
        engine.pause(id, actor: "person", text: text)
      when :unpause
        store.record_event(id, "simulated_person", "action" => "unpause", "step" => step)
        engine.unpause(id, actor: "person")
      when :turn
        turn(engine, store, run, step, data, script, records, clock, guard)
      when :review
        review(engine, store, run, script, clock)
      end
    end

    def said_text(script, run)
      text = script.attempt(run.current, run.step(run.current).last_attempt.n)["pause"]
      text.is_a?(String) ? text : nil
    end

    # The round's reviewers write their verdicts, each as its own sub-agent would, and the review pane's turn ends. A reviewer
    # the script's `reviews:` map leaves out writes nothing; a rerun of the round's missing reviewers writes what the
    # attempt's `reruns:` list gives for it (its first entry for the first rerun), nothing when it gives none.
    def review(engine, store, run, script, clock)
      id = run.id
      step = run.current
      number = run.step(step).last_attempt.n
      round = run.step(step).review
      rerun = round["reruns"].to_i
      said = rerun.zero? ? script.attempt(step, number).fetch("reviews", {}) : (Array(script.attempt(step, number)["reruns"])[rerun - 1] || {})
      dir = ReviewRoundPath.round_dir(run.artifacts_dir, step, number, round["round"])
      said.each do |reviewer, verdict|
        FileUtils.mkdir_p(dir)
        # A comment verdict blocks only through a Blocking section the gate keeps (ReviewOutputGate), so a scripted
        # blocking round writes one.
        body = (verdict == "approve") ? "Written by workflow simulate." : "## Blocking\n\n- Ask: written by workflow simulate."
        text = (WorkflowReviewTally.header_lines(reviewer: reviewer, verdict: verdict, revision: round["revision"]) + ["", body]).join("\n")
        File.write(File.join(dir, "#{reviewer}.md"), text)
      end
      store.record_event(id, "simulated_reviewers", {"step" => step, "attempt" => number, "round" => round["round"], "reviews" => said}.merge(rerun.zero? ? {} : {"rerun" => rerun}))
      clock.advance(1)
      engine.turn_ended(id, actor: "daemon", pane: REVIEW_PANE)
    end

    # The agent in +step+'s pane does the attempt and ends its turn; a fan_out sibling's in the pane it was started in.
    def turn(engine, store, run, step, data, script, records, clock, guard)
      id = run.id
      number = run.step(step).last_attempt.n
      said = script.attempt(step, number)
      definition = data["steps"].find { |each| each["id"] == step }
      files = said.key?("writes") ? said["writes"] : definition["produces"]
      files.each { |file| write(run, file, clock) }
      changes = change_files(run, step, number, said, clock, guard)
      store.record_event(id, "simulated_agent", {"action" => "turn", "step" => step, "attempt" => number, "wrote" => files}.merge(said.slice("report", "summary", "code"), changes))
      records.tokens[[step, number]] = said["tokens"].to_i
      engine.report(id, actor: "agent", status: said["report"], summary: said["summary"], code: said["code"], **step_kw(run, step)) if said["report"]
      # The turn takes a second, so the next attempt starts after this one's files and an old file reads as stale.
      clock.advance(1)
      engine.turn_ended(id, actor: "daemon", pane: run.pane_for(step) || PANE, **step_kw(run, step))
    end

    # What an attempt does to files other steps protect: `edits` rewrites produced files (under the artifacts directory),
    # `commits` writes new files into the checkout and commits them for the {SimGuard}, `edits_committed` rewrites files
    # in the checkout. Each gets content that names the step and attempt, so its hash differs from what was hashed before.
    # @return [Hash{String=>Array<String>}] the event keys for what was done; empty when nothing was
    def change_files(run, step, number, said, clock, guard)
      text = "changed by workflow simulate, #{step} attempt #{number}\n"
      done = {}
      {"edits" => ["edited", run.artifacts_dir], "commits" => ["committed", run.worktree], "edits_committed" => ["edited_committed", run.worktree]}.each do |key, (name, root)|
        files = Array(said[key])
        next if files.empty?
        files.each { |file| write_under(root, file, text, clock) }
        guard.commit!(files) if key == "commits"
        done[name] = files
      end
      done
    end

    def write_under(root, file, text, clock)
      path = File.join(root, file)
      return unless File.expand_path(path).start_with?(File.expand_path(root) + File::SEPARATOR)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, text)
      File.utime(clock.call, clock.call, path)
    end

    def write(run, file, clock)
      path = File.join(run.artifacts_dir, file)
      return unless File.expand_path(path).start_with?(File.expand_path(run.artifacts_dir) + File::SEPARATOR)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "written by workflow simulate\n")
      File.utime(clock.call, clock.call, path)
    end

    def report(store, id, data, clock, actions, capped, panes)
      run = store.run(id)
      events = store.events(id, limit: WorkflowRunStore::EVENTS_LIMIT)["events"]
      outcome = if capped then "capped"
      elsif WorkflowRunStore::TERMINAL_STATES.include?(run.state) then run.state
      else "stopped"
      end
      stopped = (outcome == "stopped") ? {"step" => run.current, "attempt" => run.step(run.current).last_attempt&.n, "reason" => run.reason_for(run.current)&.dig("code")} : nil
      {"workflow" => data["id"], "inputs" => run.inputs, "outcome" => outcome, "stopped" => stopped, "capped" => capped, "max_actions" => @max_actions, "actions" => actions,
       "run" => {"state" => run.state, "current" => run.current, "reason" => run.reason_for(run.current)&.dig("code"), "loops" => run.loops},
       "steps" => data["steps"].map { |step| {"id" => step["id"], "state" => run.step(step["id"]).state, "attempts" => run.step(step["id"]).attempts.map { |each| attempt_row(each, panes, data["reviewers"]) }} },
       "budget" => WorkflowBudget.reading(run),
       "transitions" => events.map { |event| {"n" => event["n"], "at" => (Time.iso8601(event["ts"]) - START).round}.merge(event.except("n", "ts")) }}
    end

    # An attempt as the report shows it; a reviewed one lists what each reviewer's verdict came to, and the first line of the
    # prompt the definition gives that reviewer (its own or an imported library step's), so a person sees which one judged.
    def attempt_row(attempt, panes, reviewers = {})
      row = attempt.to_h.slice("n", "outcome", "code")
      fresh = panes.fresh_for(attempt.to_h["prompt_file"])
      row["fresh"] = fresh unless fresh.nil?
      reviews = attempt.to_h["reviews"] || Array(attempt.to_h["rounds"]).last&.dig("reviews")
      row["reviews"] = reviews.map { |each| each.slice("reviewer", "verdict", "counted", "problem").merge("prompt" => prompt_line(reviewers, each["reviewer"])) } if reviews.is_a?(Array)
      row
    end

    PROMPT_LINE_LIMIT = 80

    def prompt_line(reviewers, name)
      line = reviewers.to_h.dig(name, "prompt").to_s.lines.map(&:strip).find { |each| !each.empty? }.to_s
      (line.length > PROMPT_LINE_LIMIT) ? "#{line[0, PROMPT_LINE_LIMIT - 3]}..." : line
    end

    # Simulated time: whole seconds, moving a second per agent turn and when a retry's wait is over.
    class SimClock
      def initialize
        @now = START
      end

      def call
        @now
      end

      def advance(seconds)
        @now += seconds
      end

      def advance_to(time)
        @now = time if time > @now
      end
    end

    # Locks that are always free and held by nobody.
    class SimResources
      def acquire(**)
        {status: :ok, released: [], acquired: [], handed_over: [], waiting: nil}
      end

      def release(**)
        []
      end
    end

    # The instructions without packs: what the engine writes to the prompt file is the workflow's and the step's own text.
    class SimComposer
      def compose(workflow:, step:, attempt:, **)
        text = [workflow["text"], step["text"], *attempt].compact.join("\n\n")
        {"text" => text, "packs" => []}
      end
    end

    # Panes that are only names: always there, and they take every line. The run's own pane is {PANE}; each fan_out
    # sibling after the first gets a new one ({#spawn_author}), `%sim-2`, `%sim-3`, ... in the order they are made.
    class SimPanes
      def initialize
        @bound = {}
        @spawned = 0
      end

      def bind(run_id:, pane:, step: nil, **)
        @bound[pane] = {run_id: run_id, step: step}
      end

      # A `subagents` group's one binding: the run pane works on the group whole, with no sibling's step id on it
      # ({WorkflowPanes#bind_group}); the pane's next normal step binds over it.
      def bind_group(run_id:, pane:, group:, **)
        @bound[pane] = {run_id: run_id, group: group}
      end

      # Only authors are ever bound here: the review pane is a name nobody binds.
      def unbind(run_id, role: nil, pane: nil, step: nil)
        return if role == "reviewer"
        @bound.delete_if { |bound, entry| entry[:run_id] == run_id && (pane.nil? || bound == pane) && (step.nil? || entry[:step] == step) }
      end

      def run_on(pane)
        @bound[pane]&.fetch(:run_id)
      end

      def bound_on(pane)
        run_id = run_on(pane)
        run_id && {run_id: run_id, role: "author"}
      end

      def step_on(pane)
        @bound[pane]&.fetch(:step)
      end

      def pane_of(run_id, step: nil)
        @bound.find { |_, entry| entry[:run_id] == run_id && (step.nil? || entry[:step] == step) }&.first
      end

      def spawn_author(_workspace)
        @spawned += 1
        {pane: "#{PANE}-#{@spawned + 1}"}
      end

      def alive?(_run_id, step: nil)
        true
      end

      def same_pane?(*)
        true
      end

      def pane_gone?(_pane, workspace: nil)
        false
      end

      # A review pane is never lost with a tmux server.
      def review_pane_state(_workspace, _pane, _server_pid)
        nil
      end

      # The review pane is only a name: its turn is always over, and it has no row.
      def main_turn_over?(_workspace, _pane)
        true
      end

      def pane_row(_workspace, _pane)
        nil
      end

      # The fake agent acts only between its turns, so the pane is idle whenever the run is looked at.
      def idle?(_workspace, _pane)
        true
      end

      def daemon_running?(_workspace)
        true
      end

      def identity(_run_id, step: nil)
        nil
      end

      # A pane of the simulation runs no process tmux could name, which proves nothing about a continue mark.
      def pane_pid(_workspace, _pane)
        nil
      end

      # Every line typed into the author pane, in order, with the run, the text and whether it started a new conversation.
      def kicks
        @kicks ||= []
      end

      # Whether the last kick that delivered the prompt file started a new conversation; nil when none did.
      def fresh_for(prompt_file)
        kicks.reverse_each.find { |each| each[:text] == format(WorkflowDispatch::KICK, prompt_file) }&.fetch(:fresh)
      end

      # Types only once +typing+ (the line's claim) says yes, as the real kick does; answers `not_typed` when it says no.
      def kick(run_id: nil, text: nil, fresh: false, typing: nil, **)
        return WorkflowPanes::NOT_TYPED.dup unless may_type?(typing)
        kicks << {run_id: run_id, text: text, fresh: fresh}
        {ok: true}
      end

      private

      def may_type?(typing)
        return true unless typing
        typing.call == true
      rescue
        false
      end
    end

    # Reads and checks nothing of a repository: there is none. Once a step's `commits:` proof has passed
    # ({SimRequire}), a commit stands in the checkout, so a `guard: unchanged` step finds `head_moved`, in the shape
    # {WorkflowGuard#check} gives it; `config` finds nothing, as the real one does with no hook or hidden-file change.
    class SimGuard
      BASE_SHA = "simulated-base"
      HEAD_SHA = "simulated-commit"

      # @param script [WorkflowSimScript, nil] when it scripts commits, {#head} answers commit ids; else it answers nil
      def initialize(script = nil)
        @scripted = script&.commits? || false
        @commits = []
      end

      def committed!
        @committed = true
      end

      # Stands for a commit that holds +paths+, made by the fake agent (`commits:` in the script).
      def commit!(paths)
        @commits << paths.map(&:b)
      end

      # The paths committed after commit +from+ up to commit +to+, as {WorkflowGuard#committed_paths} answers them.
      def committed_paths(_worktree, from:, to:)
        first, last = [from, to].map { |id| id.to_s.match?(/\A\h{40}\z/) ? id.to_i(16) : nil }
        return nil unless first && last
        @commits[first...last].to_a.flatten.uniq.sort
      end

      def base(_worktree, accept_tree: false)
        {"base_sha" => nil, "base_guard" => nil}
      end

      # A full-length id counting the scripted commits; nil when the script commits nothing.
      def head(_worktree)
        @scripted ? @commits.size.to_s(16).rjust(40, "0") : nil
      end

      def check(_worktree, _base, scope)
        return nil unless @committed && scope == "unchanged"
        {"code" => "head_moved", "paths" => [], "base_sha" => BASE_SHA, "head" => HEAD_SHA}
      end

      def config_change(*, **)
        nil
      end

      def remote_head(_worktree)
        {"unread" => "simulated"}
      end

      def round_snapshot(_worktree, base: nil)
        {"head" => "none", "tree_sha256" => "none"}
      end

      def round_check(_worktree, _snapshot, base: nil)
        nil
      end
    end

    # Proves every verdict, as the daemon's hook log would for a sub-agent's write: one agent per reviewer, the file's own hash.
    class SimVerdictProof
      def proven?(round_dir:, path:, review_pane:, workspace:, direct: false)
        {ok: true, agent_id: "simulated-#{File.basename(path, ".md")}", sha256: Digest::SHA256.file(path).hexdigest, problem: nil}
      end
    end

    # Answers the reviewed attempt's revision ({WorkflowSimulator.revision_of}), unless the script says the attempt's work
    # moved while its round ran: then a round already delivered reads {CHANGED_REVISION}.
    class SimRevision
      def initialize(script)
        @script = script
      end

      def call(run:, step:, stop_when: nil)
        state = WorkflowRun.from_h(run).step(step["id"])
        number = state.last_attempt.n
        delivered = state.review.is_a?(Hash) && state.review["revision"]
        moved = delivered && @script.attempt(step["id"], number)["revision_changes"]
        {revision: moved ? CHANGED_REVISION : WorkflowSimulator.revision_of(@script, step["id"], number), problem: nil}
      end
    end

    class SimGit
      def worktree_branch(_path)
        "simulation"
      end
    end

    SimProject = Struct.new(:name, :git_common_dir)

    class SimLineage
      def resolve(cwd:)
        SimProject.new("simulation", nil)
      end
    end

    # Every project command is set, so a step that names `test` or `lint` has one to "run".
    class SimCommands
      def for_project(_name)
        {test: "simulated test", lint: "simulated lint"}
      end

      # `{{changed.tests}}` has a glob to expand, so a proof that uses it can start.
      def test_files(_name)
        ["spec/**/*_spec.rb"]
      end
    end

    # Programs are not looked up: no proof runs here, so whether one is installed is not the simulation's question.
    class SimExecProgram
      def problem(_argv0, **)
        nil
      end
    end

    class SimExcludes
      def add(*)
      end
    end

    class SimGateNote
      def notes_dir_of(_workspace)
        nil
      end

      def find(*)
        nil
      end
    end

    # Hands the real attempt record's work through, then sets the tokens the script gave the attempt.
    class SimRecords < SimpleDelegator
      attr_reader :tokens

      def initialize(record)
        super
        @tokens = {}
      end

      def finish(run:, step:, attempt:)
        finished = __getobj__.finish(run: run, step: step, attempt: attempt).thawed
        finished["usage"] = {"input_tokens" => 0, "output_tokens" => @tokens.fetch([step["id"], finished["n"]], 0)}
        WorkflowRun::Attempt.from_h(finished)
      end
    end

    # A `status:` check that does not run: the script says how each run of it ended. The attempt's `check` is the answer
    # of the first run, or a list with one answer per run (a `retry: check` route runs the check again under a numbered
    # log, {WorkflowCheck.log_name}); a run the script does not answer passes. `check_code` ends a failing run's log
    # with `code: X`, which the engine reads on a step whose check has `report_code: true`.
    class SimChecker
      LOG = /\A(?<step>.+)\.(?<n>\d+)\.check(?:\.(?<run>\d+))?\.log\z/

      def initialize(script)
        @script = script
      end

      def call(log:, **)
        found = LOG.match(File.basename(log))
        said = found ? @script.attempt(found[:step], found[:n].to_i) : {}
        run = (found && found[:run]) ? found[:run].to_i : 1
        outcome = Array(said.fetch("check", "pass"))[run - 1] || "pass"
        FileUtils.mkdir_p(File.dirname(log))
        text = said.fetch("log") { found ? "simulated check, attempt #{found[:n]} of #{found[:step]}#{", run #{run}" if run > 1}\n" : "simulated check\n" }
        code = said["check_code"].is_a?(Array) ? said["check_code"][run - 1] : said["check_code"]
        text = "#{text.chomp}\ncode: #{code}\n" if code && outcome != "pass"
        File.write(log, text)
        case outcome
        when "pass" then {exit_code: 0, timed_out: false}
        when "fail" then {exit_code: 1, timed_out: false}
        when "timeout" then {exit_code: nil, timed_out: true}
        else {exit_code: nil, timed_out: false, error: "the script says the check could not be run"}
        end
      end
    end

    # `require:` proofs that do not run: the script says which fail. A `commits:` proof that passes tells the
    # {SimGuard} a commit now exists.
    class SimRequire
      def initialize(script, guard)
        @script = script
        @guard = guard
      end

      def check(step:, attempt:, from: 0, **)
        said = @script.attempt(step["id"], attempt["n"]).fetch("require", {})
        execs = 0
        total = Array(step["require"]).count { |entry| entry.keys.first == "exec" }
        Array(step["require"]).each_with_index do |entry, index|
          name = entry.keys.first
          result = said[name]
          if name == "exec"
            result = result[execs] if result.is_a?(Array)
            execs += 1
          end
          next if index < from
          if result != "fail"
            @guard.committed! if name == "commits"
            next
          end
          detail = (name == "exec") ? "the script says exec entry #{execs} of #{total} fails" : "the script says the #{name} proof fails"
          return {"proof" => name, "index" => index, "code" => "require_#{name}", "detail" => detail, "unproven" => false}
        end
        nil
      end

      # A step's `before:` entry runs nothing: the script's `before:` list for the step's next attempt says which entries
      # fail (exit 1); an attempt that says nothing passes them all. A failed start spends no attempt, so a route that
      # sends the step back meets the same answers again.
      def run_before(run:, entry:, index:)
        run = WorkflowRun.from_h(run)
        number = run.step(run.current).attempts.size + 1
        failed = Array(@script.attempt(run.current, number)["before"])[index] == "fail"
        log = File.join(run.artifacts_dir.to_s, "steps", "#{run.current}.before-#{index + 1}.sim.log")
        FileUtils.mkdir_p(File.dirname(log))
        File.write(log, "simulated before check #{index + 1}, #{failed ? "fails" : "passes"}\n")
        {"entry" => index + 1, "program" => entry["exec"].first, "log" => log, "timed_out" => false, "exit_code" => failed ? 1 : 0}
      end
    end
  end
end
