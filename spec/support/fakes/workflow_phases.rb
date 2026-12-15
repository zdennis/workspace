# frozen_string_literal: true

# Recording fakes of the collaborators the workflow engine's phase classes take. Each records its calls in
# +calls+ as `[method, *arguments]` and answers what it was given; nothing touches a file, a pane or git.
# `fake_contract_spec` checks that each accepts every call its real class accepts.

# Fake of Workspace::InstructionComposer#compose: answers +text+ and +packs+ as given.
class RecordingComposer
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param text [String]
  # @param packs [Array<String>] the refs of the packs the answer names
  # @param answer [Hash, nil] answered as it is in place of the text and packs, as a composer that hashes its packs does
  def initialize(text: "composed", packs: [], answer: nil)
    @text = text
    @packs = packs
    @answer = answer
    @calls = []
  end

  def compose(packs:, cwd:, binding: nil, workflow: nil, step: nil, attempt: nil, skip: [])
    @calls << [:compose, {packs: packs, cwd: cwd, binding: binding, workflow: workflow, step: step, attempt: attempt, skip: skip}]
    @answer || {"text" => @text, "packs" => @packs.map { |ref| {"ref" => ref} }}
  end
end

# Fake of Workspace::GitExclude: records each pattern added, and says it is listed once added.
class RecordingGitExclude
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  def initialize
    @calls = []
  end

  def add(worktree, pattern)
    @calls << [:add, worktree, pattern]
    true
  end

  def listed?(worktree, pattern)
    @calls.include?([:add, worktree, pattern])
  end
end

# Fake of Workspace::WorkflowRunChange over the run Hashes a RecordingRunStore holds: +call+ yields the stored run
# as a frozen WorkflowRun and a real Context, writes the run the block returns (the one read for nil) back into the Hash,
# keeps the line a block registered in +deliveries+ (it types nothing), the review round in +reviews+, the ended round whose
# revision is computed again in +review_ends+, the window to close in +closes+, the follow-ups owed with Context#owe in
# +owes+ (it sends none) and the lines queued with Context#event in
# +events+ (as +event+ does, with no from_state or to_state), and returns the run;
# a +nonblocking+ call on a run it was told is busy answers nil without yielding.
class RecordingRunChange
  CONTROL_METHODS = %i[calls events deliveries reviews review_ends closes owes nonblocking_settles].freeze

  attr_reader :calls, :events, :deliveries, :reviews, :review_ends, :closes, :owes, :nonblocking_settles

  # @param runs [Hash{String=>Hash}] the stored runs by id
  # @param finished [Array<String>] ids whose change raises `run_not_active`, as for a run cancelled meanwhile
  # @param busy [Array<String>] ids another process is changing, so a +nonblocking+ call answers nil
  # @param raises [Hash{Integer=>Exception}] the error the Nth +call+ (from 1) raises before reading, as for a run
  #   file that can't be read or written
  # @param raises_after [Hash{Integer=>Exception}] the error the Nth +call+ raises once its run is stored, as for a
  #   signal that comes just after a change commits
  # A block that raises leaves the stored run as it was, as the real store writes only when the block returns.
  # @param settled [Hash{String=>Array<Hash>}] the rows {#settle_owed} answers for each run id
  def initialize(runs, finished: [], busy: [], raises: {}, raises_after: {}, settled: {})
    @settled = settled
    @runs = runs
    @finished = finished
    @busy = busy
    @raises = raises
    @raises_after = raises_after
    @calls = []
    @events = []
    @deliveries = []
    @reviews = []
    @review_ends = []
    @closes = []
    @owes = []
    @nonblocking_settles = []
  end

  def call(run_id, actor:, cause:, via: Workspace::WorkflowRunChange::UNSET, nonblocking: false)
    raise ArgumentError, "unknown actor #{actor.inspect}" unless Workspace::WorkflowRunChange::ACTORS.include?(actor)
    @calls << [:call, run_id, {nonblocking: nonblocking, actor: actor, cause: cause}.merge(via.equal?(Workspace::WorkflowRunChange::UNSET) ? {} : {via: via})]
    raise @raises[@calls.size] if @raises.key?(@calls.size)
    raise Workspace::Error.new("run #{run_id} has ended", code: "run_not_active") if @finished.include?(run_id)
    return nil if nonblocking && @busy.include?(run_id)
    stored = @runs.fetch(run_id)
    ctx = Workspace::WorkflowRunChange::Context.new(actor, cause, via)
    read = Workspace::WorkflowRun.from_h(stored)
    changed = yield(read, ctx) || read
    raise TypeError, "a run change's block returned #{changed.class}, not a WorkflowRun" unless changed.is_a?(Workspace::WorkflowRun)
    stored.replace(changed.thawed)
    ctx.events.each { |type, data| @events << [run_id, type, data] }
    @deliveries.concat(ctx.deliveries)
    @reviews << ctx.review if ctx.review
    @review_ends << ctx.review_end if ctx.review_end
    @closes << ctx.close_review if ctx.close_review
    @owes.concat(ctx.owes)
    raise @raises_after[@calls.size] if @raises_after.key?(@calls.size)
    changed
  end

  def event(run, type, data = {})
    @events << [Workspace::WorkflowRun.from_h(run).id, type, data]
  end

  # Records the settle and answers the rows scripted for the run in +settled+ (none by default); a run whose rows are
  # given loses its `owed` key, as the real settle clears what it settles.
  def settle_owed(run_id, dry_run: false, nonblocking: false)
    @calls << [:settle_owed, run_id, {dry_run: dry_run}]
    @nonblocking_settles << run_id if nonblocking
    return [] if nonblocking && @busy.include?(run_id)
    rows = @settled.fetch(run_id, [])
    @runs[run_id]&.delete("owed") unless dry_run || rows.empty?
    rows
  end
end

# Fake of the Workspace::WorkflowRunStore calls the phases make: +create+ runs the check, gives the next id and keeps
# the run in +runs+; +on_checkout+, +parked_on+ and +backoff_on+ answer the run Hash scripted for the path or pane, as
# a WorkflowRun (+backoff_on+ only while its +same_pane+ says so); +going?+ is true for the ids given; +going+ answers every
# run it holds that has not finished; +record_event+ keeps each history line in +events+, which, given a run id, reads
# that run's lines back as the real store's history page does.
class RecordingRunStore
  CONTROL_METHODS = %i[calls runs events].freeze

  attr_reader :calls, :runs

  # @param on_checkout [Hash{String=>Hash}] the run going on each checkout path
  # @param ids [Array<String>] the ids +create+ hands out, in order
  # @param going [Array<String>] the ids of the runs still going
  # @param parked_on [Hash{String=>Hash}] the run whose park waits for each pane
  # @param backoff_on [Hash{String=>Hash}] the run whose retry or budget hold waits for each pane
  def initialize(on_checkout: {}, ids: %w[wr_1 wr_2], going: [], parked_on: {}, backoff_on: {})
    @on_checkout = on_checkout
    @ids = ids.dup
    @going = going
    @parked_on = parked_on
    @backoff_on = backoff_on
    @runs = {}
    @calls = []
    @events = []
  end

  def run(id)
    @calls << [:run, id]
    Workspace::WorkflowRun.from_h(@runs.fetch(id))
  end

  # A fixed stamp, as the real store's digest of its directory.
  def stamp = "st0re"

  def stamps = [stamp]

  def going?(id)
    @calls << [:going?, id]
    @going.include?(id)
  end

  def going
    @calls << [:going]
    @runs.values.reject { |run| Workspace::WorkflowRunStore::TERMINAL_STATES.include?(run["state"]) }.map { |run| Workspace::WorkflowRun.from_h(run) }
  end

  def parked_on(pane, except:, now:)
    @calls << [:parked_on, pane, {except: except, now: now}]
    found = @parked_on[pane]
    (found && found["id"] != except) ? Workspace::WorkflowRun.from_h(found) : nil
  end

  def backoff_on(pane, except:, same_pane:)
    @calls << [:backoff_on, pane, {except: except}]
    found = @backoff_on[pane]
    return nil unless found && found["id"] != except
    same_pane.call(pane, (found["backoff"] || found["budget_hold"] || found["timeout_hold"] || {})["identity"]) ? Workspace::WorkflowRun.from_h(found) : nil
  end

  def record_event(id, type, data = {})
    @events << [id, type, data]
  end

  # With no id, every line recorded as `[id, type, data]`; with one, that run's lines as one whole page.
  def events(id = nil, since: 0, limit: nil)
    return @events if id.nil?
    lines = @events.select { |each| each[0] == id }.map { |_, type, data| {"type" => type}.merge(data) }
    {"events" => lines.drop(since), "truncated" => false, "next_since" => lines.size, "warnings" => [], "last_n" => lines.size}
  end

  def create(run, check = nil)
    @calls << [:create, run]
    check&.call
    run = {"id" => @ids.shift}.merge(run)
    yield run if block_given?
    @runs[run["id"]] = run
  end

  def on_checkout(path)
    @calls << [:on_checkout, path]
    found = @on_checkout[path]
    found && Workspace::WorkflowRun.from_h(found)
  end
end

# Fake of Workspace::WorkflowPrompt: answers fixed text and packs, and the paths the real one would give.
class RecordingWorkflowPrompt
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param text [String]
  # @param packs [Array<String>] the refs of the packs the answer names
  def initialize(text: "composed", packs: [])
    @text = text
    @packs = packs
    @calls = []
  end

  def artifacts_dir(worktree, run_id) = File.join(worktree, ".workflow", run_id)

  def compose(run, step, context, binding: nil)
    @calls << [:compose, Workspace::WorkflowRun.from_h(run), step["id"], context, binding]
    {"text" => @text, "packs" => @packs.map { |ref| {"ref" => ref} }}
  end

  def prompt_path(run, step, attempt_number)
    File.join(Workspace::WorkflowRun.from_h(run).artifacts_dir, "steps", "#{step["id"]}.#{attempt_number}.prompt.md")
  end

  def review_path(run, step, attempt_number, round, rerun: nil)
    tag = rerun ? ".rerun#{rerun}" : ""
    File.join(Workspace::WorkflowRun.from_h(run).artifacts_dir, "steps", "#{step["id"]}.#{attempt_number}.r#{round}#{tag}.review.md")
  end

  def review_text(run, step, attempt_number, round, revision, only: nil, rerun: nil)
    @calls << [:review_text, Workspace::WorkflowRun.from_h(run), step["id"], attempt_number, round, revision, {only: only, rerun: rerun}]
    {"path" => review_path(run, step, attempt_number, round, rerun: only ? rerun : nil), "text" => "review prompt", "packs" => []}
  end

  def step_binding(run, step, attempt_number, path)
    {"kind" => "run", "id" => Workspace::WorkflowRun.from_h(run).id, "step" => step["id"], "attempt" => attempt_number, "instructions" => path}
  end

  def write(run, step, attempt_number, context)
    path = prompt_path(run, step, attempt_number)
    @calls << [:write, path, context]
    [path, compose(run, step, context, binding: step_binding(run, step, attempt_number, path))]
  end
end

# Fake of Workspace::WorkflowDispatch for the phases above it: +dispatch+ registers a line naming the run's step on
# +ctx+ and returns the run as it was given (with +appends+, with a new attempt on the current step and no reason);
# +check_pane+ refuses the panes it was told are busy; +release+ records
# the run's id; +drop_park+ returns the run without its park; +hold_round+ and +hold_round_lock+ hold a round as told;
# +hold_paused+ (and +hold_round+ before it) holds a paused run as the real one does: `pause_hold`, `waiting`, no reason; a first hold is kept.
# +entered+ lists the steps of each +dispatch+ called with `entering: true`, in order.
class RecordingDispatch
  CONTROL_METHODS = %i[calls entered].freeze

  attr_reader :calls, :entered

  # @param busy [Array<String>] the panes +check_pane+ refuses with `pane_has_run`
  # @param appends [Boolean] whether +dispatch+ starts a new attempt, as a delivered line does
  # @param holds [String, nil] the reason +hold_round+ holds a round with (`budget_spent` or `run_timed_out`); nil lets it start
  # @param lock_waits [String, nil] the lock +hold_round_lock+ makes a round wait for (`waiting_lock`); nil: the round holds its locks
  # @param continue_kick [Hash] what +type_continue+ answers
  # @param before_failures [Array<Hash, nil>] for each +dispatch+ call in order, a `before:` failure it leaves in the
  #   current step's `before_failure` slot, starting nothing, as the real one does; nil (and once they run out) starts as usual
  def initialize(busy: [], appends: false, holds: nil, lock_waits: nil, continue_kick: {ok: true}, before_failures: [])
    @continue_kick = continue_kick
    @before_failures = before_failures.dup
    @busy = busy
    @appends = appends
    @holds = holds
    @lock_waits = lock_waits
    @calls = []
    @entered = []
  end

  def hold_round_lock(run, round:, step_state:)
    run = Workspace::WorkflowRun.from_h(run)
    @calls << [:hold_round_lock, run.id, {round: round, step_state: step_state}]
    return nil unless @lock_waits
    Workspace::WorkflowRun.from_h(run.thawed.merge("state" => "waiting",
      "reason" => {"code" => "waiting_lock", "since" => "2026-11-10T12:00:00Z", "details" => {"resource" => @lock_waits, "step" => run.current, "review_round" => round}}))
  end

  def hold_round(run, round:)
    run = Workspace::WorkflowRun.from_h(run)
    @calls << [:hold_round, run.id, {round: round}]
    return paused_hold(run, {"kind" => "round", "review_round" => round}) if run.paused
    return nil unless @holds
    hold = (@holds == "run_timed_out") ? "timeout_hold" : "budget_hold"
    Workspace::WorkflowRun.from_h(run.thawed.merge("state" => "waiting", hold => {"review_round" => round},
      "reason" => {"code" => @holds, "since" => "2026-11-10T12:00:00Z", "details" => {"step" => run.current, "review_round" => round}}))
  end

  # +skips+, when given, is recorded with the call and each named sibling is marked `skipped` (no line for a cursor
  # that skips), as the real dispatch does at a group's entry.
  # +before+ false is recorded with the call; true, the default, is not.
  def dispatch(run, ctx:, cause:, context: nil, budgeted: true, retry_of: nil, entering: false, skips: {}, before: true)
    run = Workspace::WorkflowRun.from_h(run)
    @entered << run.current if entering
    options = {cause: cause, context: context, budgeted: budgeted, retry_of: retry_of}
    options[:before] = false unless before
    @calls << [:dispatch, run.id, skips.empty? ? options : options.merge(skips: skips)]
    unless skips.empty?
      hash = run.thawed
      skips.each { |id, match| Workspace::WorkflowRun.mark_skipped(hash, id, match, since: "2026-11-10T12:00:00Z") }
      return Workspace::WorkflowRun.from_h(hash) if skips.key?(hash["current"])
      run = Workspace::WorkflowRun.from_h(hash)
    end
    failure = @before_failures.shift
    if failure && before
      hash = run.thawed
      Workspace::WorkflowRun.slots(hash, hash["current"])["before_failure"] = failure
      return Workspace::WorkflowRun.from_h(hash)
    end
    ctx.deliver("step" => run.current)
    return run unless @appends
    hash = run.thawed
    attempts = hash["steps"][hash["current"]]["attempts"]
    attempts << {"n" => attempts.size + 1}
    Workspace::WorkflowRun.from_h(hash.merge("reason" => nil))
  end

  def hold_paused(run, hold, release: true)
    run = Workspace::WorkflowRun.from_h(run)
    @calls << [:hold_paused, run.id, hold, {release: release}]
    run.paused ? paused_hold(run, hold) : nil
  end

  def type_continue(run_id, mark, workspace:, text:, actor:, cause:)
    @calls << [:type_continue, run_id, mark["pane"], {workspace: workspace, text: text, actor: actor, cause: cause}]
    @continue_kick
  end

  def type_reminder(run_id, target, at:, actor:, cause:)
    @calls << [:type_reminder, run_id, target, {at: at, actor: actor, cause: cause}]
    {ok: true}
  end

  # Ends the step's last attempt `not_delivered` with the event's code and takes the line's entry off, as the real
  # settle does for a line whose entry holds its claim.
  def settle_refused(run, delivery, event)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    @calls << [:settle_refused, hash["id"], delivery, event]
    attempt = hash["steps"][delivery["step"]]["attempts"].last
    attempt.delete("delivery")
    attempt.merge!("outcome" => "not_delivered", "code" => event["code"], "ended_at" => event["ts"])
    entry = Workspace::WorkflowOwed.line_entry(hash, delivery)
    Workspace::WorkflowRun.from_h(entry ? Workspace::WorkflowOwed.remove(hash, [entry.slice("kind", "key", "since")]) : hash)
  end

  def check_pane(pane, run_id: nil)
    @calls << [:check_pane, pane, {run_id: run_id}]
    raise Workspace::Error.new("Pane #{pane} is busy.", code: "pane_has_run", details: {"pane" => pane}) if @busy.include?(pane)
  end

  def release(run)
    @calls << [:release, Workspace::WorkflowRun.from_h(run).id]
  end

  def drop_park(run, how, extra = {})
    run = Workspace::WorkflowRun.from_h(run)
    @calls << [:drop_park, run.id, how, extra]
    run.drop_park
  end

  private

  def paused_hold(run, hold)
    return run if run.to_h["pause_hold"]
    Workspace::WorkflowRun.from_h(run.thawed.merge("pause_hold" => hold, "state" => "waiting", "reason" => nil))
  end
end

# Fake of Workspace::RunResources: +acquire+ answers the result it was given (everything taken by default),
# +release+ the names it was given.
class RecordingRunResources
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param acquired [Hash] what +acquire+ answers, merged over a result that took nothing and waits for nothing
  # @param released [Array<String>] the lock names +release+ gives up
  # @param error [Exception, nil] raised by +acquire+, as for a lock store that can't be read
  def initialize(acquired: {}, released: [], error: nil)
    @acquired = {status: :ok, acquired: [], released: [], handed_over: [], waiting: nil}.merge(acquired)
    @released = released
    @error = error
    @calls = []
  end

  def acquire(run_id:, step:, uses:, worktree:, workflow: nil, workspace: nil, pane: nil)
    @calls << [:acquire, {run_id: run_id, step: step, uses: uses, worktree: worktree, workflow: workflow, workspace: workspace, pane: pane}]
    raise @error if @error
    @acquired
  end

  def release(run_id:, worktree:, names: nil)
    @calls << [:release, {run_id: run_id, worktree: worktree, names: names}]
    @released
  end
end

# Fake of the Workspace::WorkflowPanes calls the phases make: bindings, pane runs and gone panes as scripted, a +kick+
# that answers what it was given, and the calls that change or ask about a pane kept in +calls+.
class RecordingWorkflowPanes
  CONTROL_METHODS = %i[calls gone_checks typing].freeze

  attr_reader :calls

  # @return [#call, nil] the +typing:+ the last +kick+ was given
  attr_reader :typing

  # @return [Array<Array>] each +pane_gone?+ asked: the pane and the workspace it named
  attr_reader :gone_checks

  # @param bound [Hash{String=>String, Hash}] the pane each run id is bound to; a Hash of step id => pane for a run with
  #   a pane bound per step
  # @param runs_on [Hash{String=>String}] the run id each pane is bound to as its author
  # @param reviewing [Hash{String=>String}] the run id each review pane is bound to
  # @param dead [Array<String>] run ids whose binding was made for another pane
  # @param kick [Hash] what +kick+ answers
  # @param same [Boolean] what +same_pane?+ answers
  # @param gone [Array<String>] the panes tmux no longer has
  # @param restarted [Array<String>] the review panes whose tmux server was restarted since the round recorded it
  # @param no_daemon [Boolean] +require_daemon+ refuses with `no_daemon`
  # @param on_kick [#call, nil] called with +kick+'s keywords before it answers, as when something else happens while
  #   the line is typed
  # @param idle [Array<String>] the panes whose agent the daemon says has ended its turn
  # @param pids [Hash{String=>Integer}] the process tmux started in each pane; nil for one it does not list
  # @param spawned [Array<Hash>] what each +spawn_author+ answers, in order
  # @param typed [Hash] what +type_if_idle+ answers
  # @param mark [Boolean] +kick+ asks its +typing:+ before it answers, as the real kick does before its first key, and
  #   answers `not_typed` when it says no or raises
  def initialize(bound: {}, runs_on: {}, dead: [], kick: {ok: true}, typed: {ok: true}, same: true, gone: [], restarted: [], reviewing: {}, no_daemon: false, on_kick: nil, turn_over: [], rows: {}, idle: [], pids: {}, spawned: [], mark: false)
    @mark = mark
    @typed = typed
    @spawned = spawned.dup
    @pids = pids
    @idle = idle
    @restarted = restarted
    @no_daemon = no_daemon
    @on_kick = on_kick
    @turn_over = turn_over
    @rows = rows
    @reviewing = reviewing
    @bound = bound
    @runs_on = runs_on
    @dead = dead
    @gone = gone
    @kick = kick
    @same = same
    @calls = []
    @gone_checks = []
  end

  def pane_of(run_id, step: nil)
    bound = @bound[run_id]
    return bound unless bound.is_a?(Hash)
    step ? bound[step] : bound.values.first
  end

  def run_on(pane) = @runs_on[pane]

  def bound_on(pane)
    return {run_id: @runs_on[pane], role: "author"} if @runs_on[pane]
    {run_id: @reviewing[pane], role: "reviewer"} if @reviewing[pane]
  end

  # The step of a grouped run's +bound+ hash (step => pane) the pane is bound for; nil for a run bound to one pane.
  def step_on(pane)
    bound = @bound[@runs_on[pane]]
    bound.is_a?(Hash) ? bound.key(pane) : nil
  end

  # A run id in +dead+ makes every binding of the run dead; a [run id, step] pair, only that step's.
  def alive?(run_id, step: nil) = !@dead.include?(run_id) && !(step && @dead.include?([run_id, step]))

  def pane_gone?(pane, workspace: nil)
    @gone_checks << [pane, workspace]
    @gone.include?(pane)
  end

  # Whether the daemon says +pane+'s agent ended its turn: listed in +idle+.
  def idle?(_workspace, pane) = @idle.include?(pane)

  # Whether +pane+'s turn is proven over: listed in +turn_over+.
  def main_turn_over?(_workspace, pane) = @turn_over.include?(pane)

  def daemon_running?(_workspace) = !@no_daemon

  # The daemon's row of +pane+, from +rows+; nil for one it does not list.
  def pane_row(_workspace, pane) = @rows[pane]

  # The process tmux started in +pane+, from +pids+.
  def pane_pid(_workspace, pane) = @pids[pane]

  # The run's identity; for a step of a run bound per step, its own pane's.
  def identity(run_id, step: nil) = (step && @bound[run_id].is_a?(Hash)) ? "identity-of-#{pane_of(run_id, step: step)}" : "identity-of-#{run_id}"

  # A new pane from +spawned+, in order, recorded in +calls+; `{error: "spawn_failed"}` once they run out.
  def spawn_author(workspace)
    @calls << [:spawn_author, workspace]
    @spawned.shift || {error: "spawn_failed", message: "no pane"}
  end

  def same_pane?(pane, identity)
    @calls << [:same_pane?, pane, identity]
    @same
  end

  def bind(workspace:, pane:, run_id:, step:, attempt:, instructions:, artifacts:, role: nil, round: nil, relative_to: nil, direct: false)
    fields = {workspace: workspace, pane: pane, run_id: run_id, step: step, attempt: attempt, instructions: instructions, artifacts: artifacts}
    fields.merge!(role: role, round: round, relative_to: relative_to) if role
    fields[:direct] = true if direct
    @calls << [:bind, fields]
    true
  end

  # Raises `no_daemon` when it was told the daemon can't be started.
  def require_daemon(workspace)
    @calls << [:require_daemon, workspace]
    raise Workspace::Error.new("Could not start the agent daemon for '#{workspace}'.", code: "no_daemon", details: {"workspace" => workspace}) if @no_daemon
  end

  def close_review(workspace, run_id, step: nil, round: nil)
    @calls << [:close_review, workspace, run_id, round ? {step: step, round: round} : {step: step}]
    []
  end

  # :gone for a pane in +gone+, :server_restarted for one in +restarted+, else :live.
  def review_pane_state(workspace, pane, server_pid)
    @calls << [:review_pane_state, workspace, pane, server_pid]
    return :gone if @gone.include?(pane)
    @restarted.include?(pane) ? :server_restarted : :live
  end

  def unbind(run_id, role: nil, pane: nil, step: nil)
    given = {role: role, pane: pane, step: step}.compact
    @calls << (given.empty? ? [:unbind, run_id] : [:unbind, run_id, given])
    true
  end

  # +typing+ is kept as the last one given (+typing+), not recorded in +calls+; it is asked only with +mark:+.
  def kick(workspace:, pane:, text:, fresh:, run_id: nil, opened: false, typing: nil)
    @typing = typing
    @calls << [:kick, {workspace: workspace, pane: pane, text: text, fresh: fresh, run_id: run_id, opened: opened}]
    @on_kick&.call(workspace: workspace, pane: pane, text: text, fresh: fresh, run_id: run_id)
    return Workspace::WorkflowPanes::NOT_TYPED.dup if @mark && typing && !may_type?(typing)
    @kick
  end

  private def may_type?(typing)
    typing.call == true
  rescue
    false
  end

  def type_if_idle(workspace:, pane:, text:)
    @calls << [:type_if_idle, {workspace: workspace, pane: pane, text: text}]
    @typed
  end
end

# Fake of Workspace::WorkflowAttemptRecord#start, #finish, #abandon and #finish_round: the attempt as given, with a stand-in hash of the
# composed text at its start and an empty +outputs+ at its end; +abandon+ marks the current step's last attempt
# `cancelled` when it is still open (no `ended_at`); +finish_round+ answers the round's number, pane and times with
# the usage it was given and, for a round that read verdicts, its rows with `isolation` and the evidence it was given.
class RecordingAttemptRecord
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param round_usage [Hash, nil] the usage +finish_round+ records
  # @param round_evidence [Array<Hash>] the verdict copies +finish_round+ answers for a round that read verdicts
  def initialize(round_usage: nil, round_evidence: [])
    @round_usage = round_usage
    @round_evidence = round_evidence
    @calls = []
  end

  def start(run:, attempt:, composed:, step_id: nil)
    @calls << [:start, Workspace::WorkflowRun.from_h(run).id, attempt["n"]]
    Workspace::WorkflowRun::Attempt.from_h(attempt.merge("prompt_sha256" => "sha256-of-#{composed["text"]}"))
  end

  def finish(run:, step:, attempt:)
    @calls << [:finish, Workspace::WorkflowRun.from_h(run).id, step["id"], attempt["n"]]
    Workspace::WorkflowRun::Attempt.from_h(attempt.merge("outputs" => []))
  end

  def abandon(run, outcome: "cancelled", step_id: nil)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    @calls << [:abandon, hash["id"]]
    last = hash["steps"][step_id || hash["current"]]["attempts"].last
    if last && !last["ended_at"]
      last["outcome"] = outcome
      last["ended_at"] = "2026-11-10T12:00:00Z"
    end
    Workspace::WorkflowRun.from_h(hash)
  end

  def finish_round(run:, round:, step_id: nil)
    @calls << [:finish_round, Workspace::WorkflowRun.from_h(run).id, round["round"]]
    {"round" => round["round"], "pane" => round["pane"], "started_at" => round["started_at"], "ended_at" => round["ended_at"] || "2026-11-10T12:00:00.000Z",
     "session" => nil, "agent" => nil, "usage" => @round_usage}.tap do |record|
      next unless round["reviews"].is_a?(Array)
      record["reviews"] = round["reviews"].map { |row| row.merge("isolation" => "review_pane") }
      record["evidence"] = @round_evidence
    end
  end
end

# Fake of Workspace::WorkflowLogTail: a block naming the log and the line count it was asked for.
class RecordingLogTail
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  def initialize
    @calls = []
  end

  def block(path, lines:)
    @calls << [:block, path, {lines: lines}]
    "the last #{lines} lines of #{path}"
  end

  def writeup(path)
    @calls << [:writeup, path]
    "the write-up at #{path}"
  end
end

# Fake of Workspace::WorkflowProgress for the evaluation and decision phases: +pass_step+ and +fail_step+ mark the
# current step passed or failed, +decide_review+ marks it with the tally's outcome, +advance+ answers the run as given, +finish+ sets the run's end state,
# +restart_review+ marks the step's round restarted, +end_round+ takes the step's round off (registering the window to
# close on +ctx+ when +close+), +start_retry+ moves the run to the wait's step, +hold_retry+ marks the wait blocked with the problem's message as
# the reason, and +retry_pane_problem+ answers the problem it was given. Each records its call; +finish+ registers the
# close of every review window on +ctx+ for a run that had a review round, as the real one does; +finished+ keeps
# each run +finish+ was given, as a WorkflowRun.
class RecordingProgress
  CONTROL_METHODS = %i[calls finished].freeze

  attr_reader :calls, :finished

  # @param pane_problem [Hash{Symbol=>String}, nil] what +retry_pane_problem+ answers
  # @param review [Hash, nil] the review round +pass_step+ registers on its context
  # @param dispatch [RecordingDispatch, nil] what +dispatch+ hands each start to, as the real one does for a step
  #   that does not skip; nil raises on +dispatch+
  def initialize(pane_problem: nil, review: nil, dispatch: nil)
    @pane_problem = pane_problem
    @review = review
    @dispatch = dispatch
    @calls = []
    @finished = []
  end

  # Hands the start to the dispatch fake it was given, unrecorded here, so a spec reads the start on that fake.
  def dispatch(run, ctx:, cause:, context: nil, budgeted: true, retry_of: nil, entering: false, before: true)
    raise ArgumentError, "RecordingProgress was given no dispatch fake" unless @dispatch
    @dispatch.dispatch(run, ctx: ctx, cause: cause, context: context, budgeted: budgeted, retry_of: retry_of, entering: entering, before: before)
  end

  def pass_step(run, ctx:)
    @calls << [:pass_step, Workspace::WorkflowRun.from_h(run).current]
    ctx.review(@review) if @review
    marked(run, "passed")
  end

  # Marks the last attempt `overridden` and the step passed, as the real one does before its gate or next step.
  def pass_overridden(run, ctx:)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    @calls << [:pass_overridden, hash["current"]]
    hash["steps"][hash["current"]]["attempts"].last["outcome"] = "overridden"
    marked(hash.merge("reason" => nil), "passed")
  end

  def fail_step(run, failure, ctx:)
    @calls << [:fail_step, Workspace::WorkflowRun.from_h(run).current, failure]
    marked(run, "failed")
  end

  def decide_review(run, tally, ctx:)
    @calls << [:decide_review, Workspace::WorkflowRun.from_h(run).current, tally]
    marked(run, {approved: "passed", rejected: "failed"}.fetch(tally[:outcome], "reviewing"))
  end

  # Records the group joined (nil for every group with a deferred move) and changes nothing.
  def join(run, ctx:, group: nil)
    @calls << [:join, group]
    Workspace::WorkflowRun.from_h(run)
  end

  def advance(run, ctx:)
    @calls << [:advance, Workspace::WorkflowRun.from_h(run).current]
    Workspace::WorkflowRun.from_h(run)
  end

  def restart_review(run, ctx:)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    @calls << [:restart_review, hash["current"]]
    ctx.review({"step" => hash["current"]})
    hash["steps"][hash["current"]]["review"] = {"restarted" => true}
    Workspace::WorkflowRun.from_h(hash.merge("reason" => nil))
  end

  # Registers the round on +ctx+ and counts one more of its `redeliveries`, as the real one does.
  def redeliver_round(run, ctx:, new_server: false)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    @calls << (new_server ? [:redeliver_round, hash["current"], {new_server: true}] : [:redeliver_round, hash["current"]])
    round = hash["steps"][hash["current"]]["review"]
    round.reject! { |key, _| %w[pane window server_pid].include?(key) } if new_server
    round.merge!("delivery" => "delivering", "redeliveries" => round["redeliveries"].to_i + 1).delete("failure")
    ctx.review({"step" => hash["current"], "round" => round["round"]})
    Workspace::WorkflowRun.from_h(hash)
  end

  def end_round(run, how:, ctx:, close: true)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    @calls << [:end_round, hash["current"], {how: how, close: close}]
    round = hash["steps"][hash["current"]].delete("review")
    ctx.close_review({"step" => hash["current"], "round" => round&.fetch("round", nil)}) if close
    Workspace::WorkflowRun.from_h(hash)
  end

  def finish(run, state, ctx: nil)
    @finished << Workspace::WorkflowRun.from_h(run)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    @calls << [:finish, hash["id"], state]
    reviewed = hash["steps"].values.any? { |each| each["review_rounds"].to_i.positive? }
    ctx.close_review({"workspace" => hash["workspace"], "step" => nil, "round" => nil, "pane" => nil}) if ctx && reviewed
    Workspace::WorkflowRun.from_h(hash.merge("state" => state))
  end

  def start_retry(run, waiting = nil, ctx:, cause:, proven: false, budgeted: true)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    waiting ||= hash.delete("backoff")
    @calls << [:start_retry, hash["current"], waiting, {cause: cause, proven: proven, budgeted: budgeted}]
    Workspace::WorkflowRun.from_h(hash.merge("current" => waiting["to"], "reason" => nil))
  end

  def hold_retry(run, waiting, problem, pane: nil)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    @calls << [:hold_retry, hash["current"], problem, {pane: pane}]
    Workspace::WorkflowRun.from_h(hash.merge("backoff" => waiting.merge("blocked" => problem[:code]),
      "reason" => {"code" => "waiting_you", "details" => {"message" => "#{problem[:message]}."}}))
  end

  def retry_pane_problem(run, waiting, proven: false, pane: nil)
    @calls << [:retry_pane_problem, Workspace::WorkflowRun.from_h(run).current, {proven: proven, pane: pane}]
    @pane_problem
  end

  private

  def marked(run, state)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    hash["steps"][hash["current"]]["state"] = state
    Workspace::WorkflowRun.from_h(hash)
  end
end

# Fake of Workspace::WorkflowReviewTally#call, #open_round and #ensure_round: answers the outcome it was given and records the step
# and round it was asked about; +open_round+ answers +opened+ (nil: the directory was made), +ensure_round+ +ensured+.
class RecordingReviewTally
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param outcome [Symbol] :approved, :rejected or :incomplete
  # @param reviews [Array<Hash>] the review rows it answers
  # @param problem [String, nil] why an incomplete round is incomplete
  # @param opened [Hash, nil] what +open_round+ answers (:code and :problem when the directory could not be made for the round)
  # @param ensured [Hash, nil] what +ensure_round+ answers (nil: the directory is there)
  # @param on_ensure [#call, nil] called before +ensure_round+ answers, as when another process acts meanwhile
  def initialize(outcome: :approved, reviews: [], problem: nil, opened: nil, ensured: nil, on_ensure: nil)
    @on_ensure = on_ensure
    @answer = {outcome: outcome, reviews: reviews, problem: problem}.compact
    @opened = opened
    @ensured = ensured
    @calls = []
  end

  def open_round(run:, round:)
    @calls << [:open_round, Workspace::WorkflowRun.from_h(run).id, round]
    @opened
  end

  def ensure_round(run:, round:)
    @calls << [:ensure_round, Workspace::WorkflowRun.from_h(run).id, round]
    @on_ensure&.call
    @ensured
  end

  def call(run:, step:, round:)
    @calls << [:call, Workspace::WorkflowRun.from_h(run).id, step["id"], round]
    @answer
  end
end

# Fake of Workspace::WorkflowReviewRevision#call: answers each scripted answer in turn (the last again once they run out),
# after asking +stop_when+ once (kept in +stop_answers+), and records the step it was asked about.
class RecordingReviewRevision
  CONTROL_METHODS = %i[calls stop_answers].freeze

  attr_reader :calls, :stop_answers

  # @param answers [Array<Hash>] what each +call+ answers (`revision:` and `problem:`)
  def initialize(*answers)
    @answers = answers.empty? ? [{revision: "rev1", problem: nil}] : answers
    @calls = []
    @stop_answers = []
  end

  def call(run:, step:, stop_when: nil)
    @calls << [:call, Workspace::WorkflowRun.from_h(run).id, step["id"]]
    @stop_answers << stop_when&.call
    (@answers.size > 1) ? @answers.shift : @answers.first
  end
end

# Fake of Workspace::WorkflowReviewSummary: answers the summary it was given for each +write+, and records each
# +write+, +notify+ and +post_owed+ with the run's reason code as it was when posted.
class RecordingReviewSummary
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param written [Hash{String=>String}] what each +write+ answers ("path" and "sha256", or "problem")
  def initialize(written = {"path" => "/runs/wr_1/reviews/plan.1.r1/summary.md", "sha256" => "s" * 64})
    @written = written
    @calls = []
  end

  def write(run, round:, outcome:, decided:, reviews:, problem: nil, branch: nil)
    @calls << [:write, run["current"], {round: round, outcome: outcome, decided: decided, reviews: reviews, problem: problem, branch: branch}]
    @written
  end

  def notify(run, step:, attempt:, round:, outcome:, summary:, branch: nil)
    @calls << [:notify, step, {attempt: attempt, round: round, outcome: outcome, summary: summary, branch: branch, reason: run.dig("reason", "code")}]
    "created"
  end

  def post_owed(run, payload)
    @calls << [:post_owed, payload["step"], {payload: payload, reason: run.dig("reason", "code")}]
    true
  end
end

# Fake of Workspace::WorkflowRoundRerun#check_revision: records each round it is asked about and answers what it was
# given (`{}` delivers the round as registered, `{revision:}` with that revision, `{run:}` stops it).
class RecordingRoundRerun
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param answer [Hash{Symbol=>Object}] what each +check_revision+ answers
  def initialize(answer = {})
    @answer = answer
    @calls = []
  end

  def check_revision(run_id, review)
    @calls << [:check_revision, run_id, review]
    @answer
  end
end

# Fake of Workspace::WorkflowCheck#call: answers the result it was given, after asking +stop_when+ once (kept in
# +stop_answers+), and records the command it was asked to run.
class RecordingChecker
  CONTROL_METHODS = %i[calls stop_answers].freeze

  attr_reader :calls, :stop_answers

  # @param result [Hash] what +call+ answers (`exit_code:`, `timed_out:`, `error:`)
  def initialize(result: {exit_code: 0, timed_out: false, error: nil})
    @result = result
    @calls = []
    @stop_answers = []
  end

  def call(cwd:, timeout:, log:, command: nil, argv: nil, stop_when: nil, env: {}, err_log: nil)
    @calls << [:call, {command: command, cwd: cwd, timeout: timeout, log: log, env: env}.merge(err_log ? {err_log: err_log} : {})]
    @stop_answers << stop_when&.call
    @result
  end
end

# Fake of Workspace::WorkflowRequire#check, #run_outside and #run_before: +check+ answers the scripted results in order
# (nil once they run out), +run_outside+ the one it was given, +run_before+ its scripted exit codes in order (0 once
# they run out).
class RecordingRequire
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param checks [Array<Hash, nil>] what each +check+ call answers
  # @param outside [Hash] what +run_outside+ answers ("record" and "unmet")
  # @param before [Array<Integer, nil>] the exit code each +run_before+ call answers; nil answers a timeout
  def initialize(checks: [], outside: {"record" => {}, "unmet" => nil}, before: [])
    @checks = checks.dup
    @outside = outside
    @before = before.dup
    @calls = []
  end

  def run_before(run:, entry:, index:)
    run = Workspace::WorkflowRun.from_h(run)
    @calls << [:run_before, run.current, index, {argv: entry["exec"], timeout: entry["timeout"]}]
    code = @before.empty? ? 0 : @before.shift
    log = "#{run.artifacts_dir}/steps/#{run.current}.before-#{index + 1}.log"
    {"entry" => index + 1, "program" => entry["exec"].first, "log" => log, "timed_out" => code.nil?}.merge(code.nil? ? {} : {"exit_code" => code})
  end

  def check(run:, step:, attempt:, from: 0)
    @calls << [:check, step["id"], attempt["n"], {from: from}]
    @checks.shift
  end

  def run_outside(pending, cwd:, env: {}, stop_when: nil)
    @calls << [:run_outside, pending, {cwd: cwd}]
    @outside
  end
end

# Fake of Workspace::WorkflowGuard#check, #config_change, #head, #tree_digest, #round_snapshot and #round_check: answers what it was given
# (+head+ and +tree_digest+ answer the current value of +heads+ and +trees+, which a spec may change).
class RecordingGuard
  CONTROL_METHODS = %i[calls heads trees].freeze

  attr_reader :calls, :heads, :trees

  # @param found [Hash, nil] what +check+ answers
  # @param config [Hash, nil] what +config_change+ answers
  # @param head [String, nil] what +head+ answers
  # @param tree [String, nil] what +tree_digest+ answers
  # @param unread [Array<String>] the parts +base+ could not read ("head", "hooks_sha256", "hidden_sha256")
  # @param round_found [Hash, nil] what +round_check+ answers
  def initialize(found: nil, config: nil, head: "a" * 40, tree: "t" * 64, unread: [], round_found: nil)
    @found = found
    @round_found = round_found
    @unread = unread
    @config = config
    @heads = [head]
    @trees = [tree]
    @calls = []
  end

  def head(worktree)
    @calls << [:head, worktree]
    @heads.last
  end

  def tree_digest(worktree, base: nil)
    @calls << [:tree_digest, worktree]
    @trees.last
  end

  def check(worktree, base, scope)
    @calls << [:check, worktree, scope]
    @found
  end

  def round_snapshot(worktree, base: nil)
    @calls << [:round_snapshot, worktree]
    {"head" => @heads.last, "tree_sha256" => @trees.last}
  end

  def round_check(worktree, snapshot, base: nil)
    @calls << [:round_check, worktree, snapshot]
    @round_found
  end

  # The last of +heads+ as the base commit, with a fixed snapshot (+unread+ names the parts given as unreadable, as
  # nil); with +accept_tree+, the last of +trees+ as `accepted_tree_sha256`, listed as unread when nil (neither on an unborn branch, +head+ nil).
  def base(worktree, accept_tree: false)
    @calls << [:base, worktree, {accept_tree: accept_tree}]
    guard = {"config_sha256" => "c", "hooks_sha256" => "h", "hidden_sha256" => "x"}
    @unread.each { |key| guard[key] = nil if guard.key?(key) }
    unborn = @heads.last.nil? && !@unread.include?("head")
    guard["accepted_tree_sha256"] = @trees.last if accept_tree && @trees.last && !unborn
    unread = @unread.dup
    unread << "accepted_tree_sha256" if accept_tree && !@trees.last && !unborn
    {"base_sha" => @unread.include?("head") ? nil : @heads.last, "base_guard" => guard, "unread" => unread}
  end

  def config_change(worktree, base, seen: nil)
    @calls << [:config_change, worktree, {seen: seen}]
    @config
  end
end

# Fake of Workspace::CommandsConfig#for_project: the project's commands as given.
class RecordingCommandsConfig
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param commands [Hash{Symbol=>String}] e.g. `{test: "rake"}`
  def initialize(commands = {})
    @commands = commands
    @calls = []
  end

  def for_project(workspace)
    @calls << [:for_project, workspace]
    @commands
  end
end

# Fake of Workspace::InboxStore#upsert: keeps each record and its +reopen+ in +calls+.
class RecordingInbox
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  def initialize
    @calls = []
  end

  def upsert(record, reopen: false)
    @calls << [:upsert, record, {reopen: reopen}]
    Workspace::InboxStore::Upsert.new(record, "created")
  end
end

# Fake of Workspace::AskStore for the evaluation phase: keeps each +add+ in +calls+.
class RecordingAskStore
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # +records+ are the asks {#list} answers, as an agent's own `workspace ask` leaves them.
  def initialize(records: [])
    @calls = []
    @records = records
  end

  def list(open_only: false)
    open_only ? @records.select { |record| record["status"] == "open" } : @records
  end

  def add(question:, default:, context: nil, pane: nil, worktree: nil, tmux_server: nil)
    record = {"question" => question, "default" => default, "context" => context, "pane" => pane, "worktree" => worktree}
    @calls << record
    record
  end
end

# Fake of Workspace::WorkflowEvaluation#evaluate, #review_ended, #finish_check and #finish_follow_ups for the decision and recovery
# phases: +evaluate+ registers the check it was given on +ctx+ and answers the run as given (with the reason it was given, when one
# was); +review_ended+ registers the round's end on +ctx+ and answers the run as given; +finish_check+ answers the stored run;
# +finish_follow_ups+ runs the check registered on a context through +finish_check+ and keeps a registered window close, round
# end and review in the calls as +:close_review+, +:review_end+ and +:review_round+.
class RecordingEvaluation
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param runs [Hash{String=>Hash}] the stored runs by id
  # @param check [Hash, nil] what +evaluate+ registers on its context
  # @param reason [Hash, nil] the reason +evaluate+ leaves on the run
  # @param review [Hash, nil] the review round +evaluate+ registers on its context
  # @param review_reason [Hash, nil] the reason +review_ended+ leaves on the run (a round it stops for a person)
  # @param protected_changed [Hash, nil] the `protected_changed` failure +protected_failure+ puts in a failure's place
  def initialize(runs, check: nil, reason: nil, review: nil, review_reason: nil, protected_changed: nil)
    @runs = runs
    @protected_changed = protected_changed
    @check = check
    @review = review
    @reason = reason
    @review_reason = review_reason
    @calls = []
  end

  def evaluate(run, ctx:, turn_started: nil, background: [], status_report: nil)
    run = Workspace::WorkflowRun.from_h(run)
    @calls << [:evaluate, run.current]
    ctx.check(@check) if @check
    ctx.review(@review) if @review
    @reason ? Workspace::WorkflowRun.from_h(run.thawed.merge("reason" => @reason)) : run
  end

  # Marks the last attempt `guard_accepted`, then answers as +evaluate+ does.
  def evaluate_accepted(run, ctx:)
    hash = Workspace::WorkflowRun.from_h(run).thawed
    @calls << [:evaluate_accepted, hash["current"]]
    hash["steps"][hash["current"]]["attempts"].last["guard_accepted"] = hash.dig("reason", "details", "guard")
    ctx.check(@check) if @check
    ctx.review(@review) if @review
    Workspace::WorkflowRun.from_h(hash.merge("reason" => @reason))
  end

  def review_ended(run, ctx:)
    run = Workspace::WorkflowRun.from_h(run)
    @calls << [:review_ended, run.current]
    return Workspace::WorkflowRun.from_h(run.thawed.merge("reason" => @review_reason)) if @review_reason
    ctx.review_end({"step" => run.current})
    run
  end

  # The failure as given, or the configured `protected_changed` failure with it under "replaced".
  def protected_failure(_run, failure)
    @protected_changed ? @protected_changed.merge("replaced" => failure) : failure
  end

  def finish_check(run_id, check, _actor, _cause)
    @calls << [:finish_check, run_id, check]
    Workspace::WorkflowRun.from_h(@runs.fetch(run_id))
  end

  def finish_follow_ups(run_id, ctx, run)
    return run unless ctx
    @calls << [:close_review, run_id, ctx.close_review] if ctx.close_review
    run = finish_check(run_id, ctx.check, ctx.actor, ctx.cause) if ctx.check
    @calls << [:review_end, run_id, ctx.review_end] if ctx.review_end
    @calls << [:review_round, run_id, ctx.review] if ctx.review
    run
  end
end

# Fake of Workspace::WorkflowGateNote#find and #missing: the note it was given, and the error the real one builds
# for a gate that names none.
class RecordingGateNote
  CONTROL_METHODS = %i[calls].freeze

  attr_reader :calls

  # @param found [Hash, nil] what +find+ answers ("name", "path", "sha256")
  def initialize(found: nil)
    @found = found
    @calls = []
  end

  def find(run, step_id = nil)
    @calls << [:find, Workspace::WorkflowRun.from_h(run).id]
    @found
  end

  def missing(run, step_id = nil)
    Workspace::Error.new("The gate names no note.", code: "gate_note_unreadable", details: {"run_id" => Workspace::WorkflowRun.from_h(run).id})
  end
end
