require "shellwords"
require_relative "../work_queue_member_rule"

module Workspace
  module Commands
    # `work-queue`: one method per verb over a workspace's queue of items
    # ({Workspace::WorkQueueStore}) and its history ({Workspace::WorkQueueHistory}).
    #
    # Every method takes parsed values. An action (`add`, `add_list`, `rm`, `move`, `enable`,
    # `disable`, `resume`, `skip`, `cancel`, `advance`, `history_clear`) returns
    # rows of `{"outcome", "id", "position", "kind", ...}` for `run_action`, and
    # {#action_extra} gives the `extra` of its document. A read (`list`, `show`,
    # `active`, `status`, `history_list`, `history_show`) returns a Hash with its
    # payload and `"warnings"`, and prints for a person. The workspace comes from
    # `name`, else the one the working directory is in. `--project` reads never
    # write, not even a pruned history, and gain the project's own queue as one more row
    # beside its members' (`"project" => name`, `"scope" => "project"`; the project history's
    # entries, which carry `project`, join the list); `advance --project` and `add --project`
    # use the project's own queue instead.
    class WorkQueue
      # What a person is told when a queue is off, where it matters.
      OFF_HINT = "The queue is off; run `workspace work-queue enable` and the agent daemon advances it."

      # What a person is told when a project's queue is off; %s is the project name.
      PROJECT_OFF_HINT = "The project queue is off; run `workspace work-queue enable --project %s` and a member's agent daemon advances it."

      # What a person is told when no member daemon of a project answers, on a project add's row
      # and as a project read's `daemon_not_running` warning; both %s are the project name.
      PROJECT_DAEMON_HINT = "No agent daemon of the members of '%s' is answering, so its queue moves only on " \
        "`workspace work-queue advance --project %s`; `workspace agentd --ensure` in a member starts one."

      # Why a member that may run an item can't take it: its agent daemon does not answer.
      NO_DAEMON = "no_daemon"

      # Why no member can take a `go` item in place: the project is not a git repository.
      NO_REPOSITORY = "no_repository"

      # What a person reads for each reason a member can't take an item.
      MEMBER_REASONS = {
        WorkQueueMemberRule::GONE => "its directory is gone",
        WorkQueueMemberRule::MAIN_CHECKOUT => "the main checkout",
        WorkQueueMemberRule::ITEM_WORKTREE => "a worktree made for another item",
        WorkQueueMemberRule::DEFAULT_BRANCH => "on the default branch or the main checkout's",
        WorkQueueMemberRule::NO_BRANCH => "on no branch, or one with no commit yet",
        NO_DAEMON => "its agent daemon does not answer",
        NO_REPOSITORY => "not in a git repository"
      }.freeze

      # The outcomes of a pass's row that take the item out of the queue.
      ENDED_OUTCOMES = %w[succeeded failed cancelled interrupted launch_failed].freeze

      # Characters of an item's summary a list row shows.
      WHAT_LENGTH = 60

      # @param store_factory [#call] workspace name to its {Workspace::WorkQueueStore}
      # @param history_factory [#call] workspace name to its {Workspace::WorkQueueHistory}
      # @param advance [Workspace::WorkQueueAdvance] the pass `advance` and `cancel --and-continue` run
      # @param project_advance [Workspace::WorkQueueProjectAdvance, nil] the pass `advance --project` runs; nil refuses it
      # @param project_store_factory [#call, nil] project name to its {Workspace::WorkQueueStore} (over
      #   `Config#project_work_queue_path`), for `advance --project`'s `extra`
      # @param member_rule [Workspace::WorkQueueMemberRule, nil] which members of a project an item may run in, the rule
      #   +project_advance+ picks by; needed with +project_store_factory+
      # @param task_lists [Workspace::WorkQueueTaskListSource, nil] finds the task list `add_list` queues; nil refuses it
      # @param workflow_catalog [Workspace::WorkflowCatalog] finds a workflow item's definition at add time, to check its
      #   inputs before the item is queued
      # @param workflow_project [Workspace::WorkflowProject] resolves the checkout's project scope for that lookup
      # @param decisions [Workspace::WorkflowDecisions] cancels a run
      # @param run_store [Workspace::WorkflowRunStore] reads a run's state
      # @param checkout [Workspace::WorkspaceCheckout] names a workspace and its checkout
      # @param go [Workspace::Commands::Go] says whether a checkout can run `go` in place
      # @param status_scope [Workspace::StatusScope] picks the workspaces of `--project`, and the project of `advance --project`
      # @param agent_ensurer [Workspace::Commands::EnsureAgent] starts the workspace's agent daemon (which advances an
      #   enabled queue) for `add` and `enable`
      # @param agent_running [#call] given a workspace, whether its agent daemon answers, for `list` and `status`
      # @param clock [#now] time source, for ages
      # @param working_dir [String] where the current workspace is looked for
      # @param output [IO] stream for the human result
      # @param error_output [IO] stream for warnings
      # @param input [IO, Workspace::PromptInput] where `history clear` reads its answer
      # @param watch_loop [Workspace::WatchLoop, nil] redraws the frames of `watch_list` and `watch_active`; nil builds one over +output+ and `sleep`
      def initialize(store_factory:, history_factory:, advance:, decisions:, run_store:, checkout:, go:, status_scope:,
        agent_ensurer:, agent_running:, workflow_catalog:, workflow_project:, clock: Time, working_dir: Dir.pwd, output: $stdout, error_output: $stderr, input: $stdin,
        project_advance: nil, project_store_factory: nil, member_rule: nil, watch_loop: nil, task_lists: nil, caller_identity: CallerIdentity::Person.new)
        @caller_identity = caller_identity
        @store_factory = store_factory
        @history_factory = history_factory
        @advance = advance
        @project_advance = project_advance
        @project_store_factory = project_store_factory
        @member_rule = member_rule
        @task_lists = task_lists
        @workflow_catalog = workflow_catalog
        @workflow_project = workflow_project
        @decisions = decisions
        @run_store = run_store
        @checkout = checkout
        @go = go
        @status_scope = status_scope
        @agent_ensurer = agent_ensurer
        @agent_running = agent_running
        @clock = clock
        @watch_loop = watch_loop || WatchLoop.new(output: output, sleeper: Kernel.method(:sleep))
        @working_dir = working_dir
        @output = output
        @error_output = error_output
        @input = input
        @limits = WorkQueueLimits.new(run_store: run_store)
      end

      # @param name [String, nil] the workspace
      # @param project [nil, true, String] as {Workspace::StatusScope#resolve}; the project's own queue, not a member's
      # @return [Hash] `{"queue" => workspace or project, "revision" => n}`, the `extra` of an action document
      def action_extra(name: nil, project: nil)
        if project
          proj = resolve_project(project)
          return {"queue" => proj.name, "revision" => @project_store_factory.call(proj.name).snapshot["revision"]}
        end
        workspace = workspace_of(name)
        {"queue" => workspace, "revision" => @store_factory.call(workspace).snapshot["revision"]}
      end

      # Appends an item, and makes sure the workspace's agent daemon runs, as {#enable} does. With
      # `project`, the item goes to the project's own queue instead ({Workspace::WorkQueueProjectAdvance}
      # delivers it): `target` defaults to `"any"` and must be `"any"` or a member workspace of the
      # project, and no daemon is started — a warning says when none of the member daemons answers.
      #
      # @param kind [String] `workflow` or `go`
      # @param spec [Hash] what to run, as {Workspace::WorkQueueStarters} reads it
      # @param position [Symbol, Hash] `:bottom`, `:top`, `:after_current`, `{before: ID}` or `{after: ID}`
      # @param project [nil, true, String] as {Workspace::StatusScope#resolve}
      # @param target [String, nil] `"any"` or the member workspace to run the item in; nil means `"any"`
      # @param worktree [Boolean] run the item in a worktree of its own, made when it starts; a `go` item then needs no
      #   checkout it can run in place in
      # @param base [String, nil] the ref that worktree starts from; nil means origin's default branch
      # @param needs [Array<Hash>] `{"item" => id or prefix, "until" => "completed" or "merged"}`, each an item that is
      #   queued or finished; the new item starts only once they are met (see {Workspace::WorkQueueNeeds})
      # @return [Array<Hash>] one row: `added`, or `unchanged` for a repeated `dedupe_key`; with `needs` (the stored
      #   ones) when the item has any, and `warnings` when the daemon could not be started (or, for a project add, none
      #   of the member daemons answers), a need has already failed (`need_failed`, with `id` of the new item and `need`)
      #   or no member of the project can take the item now (`no_queue_member`, as {#list} gives it)
      # @raise [Workspace::Error] `go_here_unavailable` for a `go` item on a checkout that can't run in place; for a
      #   project's queue that code, or `branch_not_allowed` for a `workflow` item, when no member may ever run the item
      #   ({Workspace::WorkQueueMemberRule}) and it has no `worktree`, with each member and its reason in
      #   `details.members`; and the store's `queue_full`, `unknown_queue_item` and `ambiguous_queue_item` (for a need's id too),
      #   `queue_needs_cycle` and `item_active`
      def add(kind:, spec:, name: nil, position: :bottom, headless: false, on_fail: "stop", dedupe_key: nil, added_by: nil,
        project: nil, target: nil, worktree: false, base: nil, needs: [])
        added_by ||= acting[:actor]
        if project
          return project_add(kind: kind, spec: spec, position: position, headless: headless, on_fail: on_fail,
            dedupe_key: dedupe_key, added_by: added_by, project: project, target: target, worktree: worktree, base: base, needs: needs)
        end
        found = @checkout.resolve(name, working_dir: @working_dir, allow_detached: true)
        workspace = found["workspace"]
        if kind == "go" && !worktree && @go.in_place_checkout(found["path"], workspace: workspace).nil?
          raise Workspace::Error.new("go can't run in place in '#{workspace}' (#{found["path"]}): it works only in a linked worktree workspace off the default branch, so this item could only fail. Nothing was queued.",
            code: "go_here_unavailable", details: {"path" => found["path"]})
        end
        check_workflow_inputs(spec, found["path"]) if kind == "workflow"
        store = @store_factory.call(workspace)
        outcome, item, place = store.add(kind: kind, spec: spec, position: position, headless: headless,
          on_fail: on_fail, dedupe_key: dedupe_key, added_by: added_by, added_via: acting[:via], worktree: worktree, base: base, needs: needs)
        @output.puts((outcome == :added) ? "Queued #{item["id"]} (#{kind}) at position #{place} in '#{workspace}'." : "Item #{item["id"]} is already queued for that key.")
        warnings = (outcome == :added) ? report_needs(store, item) : []
        print_off_hint(store.snapshot, queue_flags(workspace, false))
        [with_warnings(with_daemon(with_needs(row(outcome.to_s, item, place), item), workspace), warnings)]
      end

      # Queues the tasks of a task list ({Workspace::WorkQueueTaskList}), all or none, in an order that respects their
      # `needs`, which each new item stores. A task already in the queue, or that succeeded from it, is left alone; one
      # that ended any other way is named and queued again only with `retry_failed`. The queue, `project`, `target` and
      # the daemon are as in {#add}, with the daemon started, or warned about, once for the whole list.
      #
      # @param from [String, nil] the list's path, read from the working directory when relative
      # @param from_run [String, nil] the run whose step wrote the list
      # @param headless [Boolean] for every task
      # @param on_fail [String] `stop` or `continue`, for every task
      # @param worktree [Boolean] as in {#add}, for every task
      # @param base [String, nil] as in {#add}, for every task
      # @param target [String, nil] with `project`, `"any"` (the default) or the member workspace to run every task in
      # @param retry_failed [Boolean] queue the tasks that ended badly again
      # @param dry_run [Boolean] check the list and say what would happen; write nothing and start no daemon
      # @return [Array<Hash>] a row for each task in the order to run them: `added`, `would_add` (a dry run), `unchanged`
      #   or `not_queued`. Beside the four usual keys each has `source` (the task and its list), and `target` with
      #   `project`. `needs_unmet` names the needs of a queued task that are `not_queued`; a task already in the queue
      #   goes by the needs stored on its item. `last_outcome`, `run_id` and `finished_at` are there when the answer
      #   comes from the history, where `id` is then found. A `not_queued` row has a `next_actions` entry that queues it
      #   again. The first row has the `warnings` of the whole call.
      # @raise [Workspace::UsageError] unless exactly one of `from` and `from_run` is given, for a path that can't be
      #   read and for a `target` that is no member
      # @raise [Workspace::Error] `invalid_task_list`, `unknown_run`, `task_list_unavailable`, `queue_full`,
      #   `queue_needs_cycle` or, for a task to add that gets no worktree, {#add}'s `branch_not_allowed`; nothing is queued then
      def add_list(from: nil, from_run: nil, name: nil, project: nil, target: nil, headless: false, on_fail: "stop",
        retry_failed: false, dry_run: false, added_by: nil, worktree: false, base: nil)
        added_by ||= acting[:actor]
        raise UsageError, "Give exactly one of --from PATH and --from-run RUN." unless [from, from_run].compact.size == 1
        raise Workspace::Error, "work-queue add of a task list is not available: no task list source was wired" unless @task_lists
        # Absolute, so the action that repeats this call runs from any directory.
        from &&= File.absolute_path(from, @working_dir)
        if project
          proj, store = project_queue(project, "add")
          target = project_target(proj, target)
          queue, label, dir = proj.name, "project '#{proj.name}'", landing_member(proj, target)&.path || @working_dir
        else
          found = @checkout.resolve(name, working_dir: @working_dir, allow_detached: true)
          target = nil
          queue, label, dir = found["workspace"], "'#{found["workspace"]}'", found["path"]
          store = @store_factory.call(queue)
        end
        list, warnings = from ? @task_lists.from_file(from, checkout: dir) : @task_lists.from_run(from_run, checkout: dir)
        adds = WorkQueueTaskAdds.new(store: store, list: list, headless: headless, on_fail: on_fail, added_by: added_by, added_via: acting[:via], target: target,
          worktree: worktree, base: base)
        refuse_tasks(proj, store, target, adds, retry_failed) if proj && !worktree
        entries = dry_run ? adds.preview(retry_failed: retry_failed) : adds.call(retry_failed: retry_failed)
        again = retry_action(from, from_run, queue_flags(queue, !!project), target: target, headless: headless, on_fail: on_fail, worktree: worktree, base: base)
        print_tasks(entries, label, again)
        warnings.each { |warning| @error_output.puts "Warning: #{warning["message"]}" }
        first, *rest = entries.map { |entry| task_row(entry, again, target) }
        if dry_run
          @output.puts "This was a dry run: nothing was queued."
        else
          print_off_hint(store.snapshot, queue_flags(queue, !!project), project: proj&.name)
          warnings += member_warnings(proj, store, entries.filter_map { |entry| entry.item if entry.outcome == :added }) if proj
          first = proj ? with_project_daemons(first, proj) : with_daemon(first, queue)
        end
        warnings += first["warnings"] || []
        first = first.merge("warnings" => warnings) if warnings.any?
        [first, *rest]
      end

      # Removes queued items, all or none, from a workspace's or a project's own queue.
      #
      # @param ids [Array<String>] ids or unique prefixes
      # @param project [nil, true, String] as {Workspace::StatusScope#resolve}: the project's own queue
      # @return [Array<Hash>] a `removed` row per item, with `checkout` and `worktree_kept` as {#advance} gives them, and
      #   `project` for a project's queue.
      #   The first has a `needed_item_removed` warning (`items`: the queued items that stay and need a removed one,
      #   `removed`: the removed ids they need) when there are any; the items are removed all the same.
      # @raise [Workspace::Error] `item_starting`, `item_active`, `unknown_queue_item` or `ambiguous_queue_item`
      def rm(ids:, name: nil, project: nil)
        if project
          proj, store = project_queue(project, "rm")
          return remove_items(store, ids, "project '#{proj.name}'", queue_flags(proj.name, true)).map { |each| each.merge("project" => proj.name) }
        end
        workspace = workspace_of(name)
        remove_items(@store_factory.call(workspace), ids, "'#{workspace}'", queue_flags(workspace, false))
      end

      # Moves a queued item.
      #
      # @param id [String] an id or unique prefix
      # @param before [String, nil] put it before this item
      # @param after [String, nil] put it after this item
      # @param top [Boolean] put it first among the queued items
      # @param bottom [Boolean] put it last
      # @param if_revision [Integer, nil] refuse unless the queue is at this revision
      # @return [Array<Hash>] one row: `moved` or `unchanged`
      # @raise [Workspace::Error] `stale_revision`, `item_starting`, `item_active`, `unknown_queue_item` or `ambiguous_queue_item`
      def move(id:, name: nil, project: nil, before: nil, after: nil, top: false, bottom: false, if_revision: nil)
        owner, label, store, = queue_of(name, project, "move")
        outcome, item, place = store.move(id, before: before, after: after, top: top, bottom: bottom, if_revision: if_revision)
        @output.puts((outcome == :moved) ? "Moved #{item["id"]} to position #{place} in #{label}." : "Item #{item["id"]} is already there.")
        [row(outcome.to_s, item, place).merge(owner.slice("project"))]
      end

      # Changes what a queued item will run: its prompt (a `workflow` item's prompt, a `go` item's text), inputs
      # (merged by key) and `on_fail`. An item on hold stays on hold. Before a workflow item's edit lands, its
      # inputs are checked the way {#add} checks them, over the spec the edit would store; a definition that
      # can't be resolved only warns, and a project's own queue is not checked.
      #
      # @param id [String] an id or unique prefix
      # @param prompt [String, nil] the new text
      # @param inputs [Hash{String=>String}] inputs to set; the others stay
      # @param on_fail [String, nil] `stop` or `continue`
      # @param if_revision [Integer, nil] refuse unless the queue is at this revision
      # @return [Array<Hash>] one row: `edited` or `unchanged`; with a `task_input_kept` warning when a new prompt leaves
      #   an older `task` input, which the run takes as its task instead
      # @raise [Workspace::Error] `stale_revision`, `item_starting`, `item_active`, `item_not_editable`,
      #   `unknown_queue_item` or `ambiguous_queue_item`
      # @raise [Workspace::UsageError] when the new text of a `go` item is one word, or when the inputs the edit
      #   would leave the item with would not start its workflow; nothing is written then
      def edit(id:, name: nil, project: nil, prompt: nil, inputs: {}, on_fail: nil, if_revision: nil)
        found = project ? nil : checkout_of(name, allow_detached: true)
        owner, label, store, _, flags = queue_of(found&.dig("workspace"), project, "edit")
        check_edit_workflow_inputs(store, id, found, prompt, inputs)
        outcome, item = store.edit(id, prompt: prompt, inputs: inputs, on_fail: on_fail, if_revision: if_revision, **acting)
        place = store.snapshot["items"].index { |i| i["id"] == item["id"] }&.+(1)
        warnings = (outcome == :edited && prompt && !inputs.key?("task")) ? task_input_warnings(item, flags) : []
        edited = "Edited #{item["id"]} in #{label}#{"; it runs with its new values" if warnings.empty?}."
        @output.puts((outcome == :edited) ? edited : "Item #{item["id"]} already has these values.")
        [with_warnings(row(outcome.to_s, item, place).merge(owner.slice("project")), warnings)]
      end

      # Puts a queued item on hold: a pass passes it over, and it keeps its place.
      #
      # @param id [String] an id or unique prefix
      # @return [Array<Hash>] one row: `on_hold` or `unchanged` (already on hold)
      # @raise [Workspace::Error] `item_starting`, `item_active`, `unknown_queue_item` or `ambiguous_queue_item`
      def hold(id:, name: nil, project: nil)
        change_hold(:put_on_hold, id, name, project, "hold")
      end

      # Takes a queued item off hold; it runs in the place it kept.
      #
      # @param id [String] an id or unique prefix
      # @return [Array<Hash>] one row: `released` or `unchanged` (not on hold)
      # @raise [Workspace::Error] `item_starting`, `item_active`, `unknown_queue_item` or `ambiguous_queue_item`
      def release(id:, name: nil, project: nil)
        change_hold(:release, id, name, project, "release")
      end

      # Turns the queue on for a workspace and makes sure its agent daemon runs, which then advances the queue;
      # for a project's own queue it makes sure no daemon is started, but warns when no member's one answers.
      # Either limit replaces both and starts a new count. With neither, a queue that is already on keeps its
      # limits and its count, and one that was off loses any it had.
      #
      # @param max_runs [Integer, nil] stop starting items after this many runs
      # @param max_tokens [Integer, nil] stop starting items once the counted runs have used this many tokens
      # @return [Array<Hash>] one row: `enabled` or `unchanged`; with `limits` ({Workspace::WorkQueueLimits#reading})
      #   while the queue has limits, `limits_removed` (`max_runs`, `max_tokens`) when its earlier ones went,
      #   `next_actions` when a queue with either is still paused, and `warnings` when a daemon could not be started
      def enable(name: nil, project: nil, max_runs: nil, max_tokens: nil)
        if project
          proj, store = project_queue(project, "enabled")
          row = enable_queue(store, "project '#{proj.name}'", queue_flags(proj.name, true), max_runs: max_runs, max_tokens: max_tokens)
          return [with_project_daemons(row.merge("project" => proj.name), proj)]
        end
        workspace = workspace_of(name)
        row = enable_queue(@store_factory.call(workspace), "'#{workspace}'", queue_flags(workspace, false), max_runs: max_runs, max_tokens: max_tokens)
        [with_daemon(row, workspace)]
      end

      # Turns the queue off for a workspace or a project. The current item keeps being read by a pass.
      #
      # @return [Array<Hash>] one row: `disabled` or `unchanged`
      def disable(name: nil, project: nil)
        if project
          proj, store = project_queue(project, "disabled")
          return [disable_queue(store, "project '#{proj.name}'").merge("project" => proj.name)]
        end
        workspace = workspace_of(name)
        [disable_queue(@store_factory.call(workspace), "'#{workspace}'")]
      end

      # Clears the queue's pause and nothing else, for a workspace's own or a project's own queue. A pause at
      # the queue's limit is refused: only a new limit (or none, on purpose) lets the queue spend more.
      #
      # @return [Array<Hash>] one row: `resumed` or `unchanged`
      # @raise [Workspace::Error] `queue_limit_reached` for a queue paused at its limit, with the figures in
      #   `details.limits` and the `work-queue enable` action in `details.next_actions`; nothing is written
      def resume(name: nil, project: nil)
        return project_resume(project) if project
        workspace = workspace_of(name)
        [resume_queue(@store_factory.call(workspace), "'#{workspace}'", queue_flags(workspace, false))]
      end

      # Records the held item as `skipped`, clears the pause and leaves its run alone.
      #
      # @param id [String, nil] the item; nil means the held one
      # @return [Array<Hash>] one row: `skipped`, with `run_id`, a `workflow cancel` next action when the run still goes, and
      #   `checkout` and `worktree_kept` as {#advance} gives them
      # @raise [Workspace::Error] `item_not_held` for none held (or a given item that is not held), `item_starting`,
      #   `unknown_queue_item` or `ambiguous_queue_item`
      def skip(id: nil, name: nil, project: nil)
        owner, label, store, _history, flags = queue_of(name, project, "skip")
        item = store.transaction do |queue|
          held = skippable(queue, id, label, flags)
          queue.finish(held["id"], outcome: "skipped", reason: held["reason"], **acting)
          queue.resume
          JSON.parse(JSON.generate(held))
        end
        run_id = item.dig("result", "run_id")
        @output.puts "Skipped #{item["id"]} in #{label}; the queue is resumed."
        result = with_kept_worktree(row("skipped", item, nil).merge("run_id" => run_id).merge(owner.slice("project")), item)
        if (run = going_run(run_id))
          message = if project
            "Run #{run_id} is still going in '#{run.workspace}'; it keeps that workspace busy until it ends."
          elsif run.workspace == owner["workspace"]
            "Run #{run_id} is still going and blocks the next start until it ends."
          else
            "Run #{run_id} is still going in '#{run.workspace}'; it does not block the next start."
          end
          result["warnings"] = [{"code" => "run_still_going", "message" => message}]
          result["next_actions"] = [NextAction.build("workflow cancel", run_id)]
          @error_output.puts "warning: #{message}"
        end
        [result]
      end

      # Cancels the current item: cancels its run, records it `cancelled` and pauses the queue. Only `and_continue`
      # needs the checkout to be there and on a branch, for its pass.
      #
      # @param id [String, nil] the item; nil means the starting, active or held one
      # @param and_continue [Boolean] clear any pause instead of pausing and run a pass, which starts the next item
      # @return [Array<Hash>] the `cancelled` row, with `checkout` and `worktree_kept` as {#advance} gives them, then the
      #   pass's rows with `and_continue`
      # @raise [Workspace::Error] `item_not_active` for a queued item or none current, `item_starting`,
      #   `unknown_queue_item` or `ambiguous_queue_item`
      def cancel(id: nil, name: nil, project: nil, and_continue: false)
        found = project ? nil : checkout_of(name, allow_detached: !and_continue)
        owner, label, store, _history, flags = queue_of(found&.dig("workspace"), project, "cancel")
        item = store.transaction { |queue| JSON.parse(JSON.generate(cancellable(queue, id, label, flags))) }
        run_id = item.dig("result", "run_id")
        @decisions.cancel(run_id, **acting) if going_run(run_id)
        store.transaction do |queue|
          queue.finish(item["id"], outcome: "cancelled", reason: "cancelled", **acting) if queue.items.any? { |i| i["id"] == item["id"] }
          and_continue ? queue.resume : queue.pause("cancelled")
        end
        @output.puts "Cancelled #{item["id"]} in #{label}#{and_continue ? "." : "; the queue is paused."}"
        rows = [with_kept_worktree(row("cancelled", item, nil).merge("run_id" => run_id).merge(owner.slice("project")), item)]
        rows.concat(project ? project_pass(project) : run_pass(found)) if and_continue
        rows
      end

      # Runs one pass in the workspace's own checkout, or with `project`, one pass of the project's
      # own queue ({Workspace::WorkQueueProjectAdvance}), where a claimed item starts in the first
      # member workspace that can take it. The agent daemon starts this same pass when one is due.
      #
      # @param project [nil, true, String] as {Workspace::StatusScope#resolve}
      # @return [Array<Hash>] the pass's rows; the project pass's name their member in `workspace`. A row of an item with
      #   a worktree of its own has `checkout`, and `worktree_kept` (true) when it takes the item out of the queue and
      #   the worktree is there
      def advance(name: nil, project: nil)
        return project_pass(project) if project
        run_pass(checkout_of(name))
      end

      # The queue as a table with a footer of its state, for one workspace or a project's, read only.
      #
      # @param project [nil, true, String] as {Workspace::StatusScope#resolve}
      # @return [Hash] `"queues"`, one per workspace (`workspace`, `state` of on, off or paused, `enabled`,
      #   `paused_reason`, `daemon_running`, `revision`, `items`, `next_actions`) and, when a project queue was
      #   wired, the project's own (`project`, `scope` of `"project"`, the rest the same shape, its item rows
      #   carrying `target`); and `"warnings"`: one `daemon_not_running` for each enabled queue whose daemon does
      #   not answer (a workspace row by `workspace`, the project row when no member daemon answers, by `project`), and
      #   one `no_queue_member` when the project's own queue is enabled and has queued items, not on hold, that no member
      #   can take until a person acts: `project` and `items`, each with `id`, `target` and `members` (`workspace`, `path`
      #   and `reason`: a refusal of {Workspace::WorkQueueMemberRule}, or `no_daemon` for a member that may run the item but
      #   whose daemon does not answer). All are also printed to the error stream
      def list(name: nil, project: nil)
        queues, warnings = read_queues(name, project)
        queues.each { |queue| print_list(queue, @output) }
        {"queues" => queues, "warnings" => warnings}
      end

      # {#list} redrawn every `interval` seconds until Ctrl-C. A `daemon_not_running` warning is a `Warning:` line
      # in the frame, not on the error stream, so it does not repeat there on every tick. There is no `no_queue_member`
      # warning, which would run git for every frame.
      #
      # @param interval [Numeric] seconds between frames
      # @return [Hash] `{exit_code: 0}`
      def watch_list(name: nil, project: nil, interval: 2)
        watch(interval) do |io|
          queues, warnings = gather_queues(name, project)
          queues.each { |queue| print_list(queue, io) }
          warnings.each { |w| io.puts "Warning: #{w["message"]}" }
        end
      end

      # One pending item in full.
      #
      # @param id [String] an id or unique prefix
      # @param project [nil, true, String] as {Workspace::StatusScope#resolve}: the project's own queue
      # @return [Hash] `"workspace"` or, for a project's queue, `"project"`; `"item"` (`result.log_path` is nil for
      #   workflow and go items) and `"next_actions"`
      # @raise [Workspace::Error] `unknown_queue_item` or `ambiguous_queue_item`
      def show(id:, name: nil, project: nil)
        owner, label, store, history, flags = queue_of(name, project, "show")
        snapshot = store.snapshot
        item = find_pending(store, history, flags, id)
        position = snapshot["items"].index { |i| i["id"] == item["id"] } + 1
        doc = item.merge("position" => position, "what" => what(item), "run_id" => item.dig("result", "run_id"))
        doc = doc.merge(needs_fields(item, need_verdicts(store, snapshot["items"])[snapshot["items"].find { |i| i["id"] == item["id"] }]))
        doc = doc.merge("reason" => "on_hold") if item["on_hold"]
        print_item(label, doc, flags)
        owner.merge("item" => doc, "next_actions" => item_actions(item, flags), "warnings" => [])
      end

      # The queue's items with the needs each has and how each need stands, read only. Prints the drawing. A history
      # that can't be read makes only the needs that depend on it `unknown`, never removed or failed.
      #
      # @param project [nil, true, String] as {Workspace::StatusScope#resolve}: the project's own queue
      # @return [Hash] `"graph"` (`nodes` and `edges` of {WorkQueueGraph}), `"workspace"` or, for a project's queue,
      #   `"project"`, and `"warnings"`
      def graph(name: nil, project: nil)
        if project
          proj, store = project_queue(project, "graph")
          owner = {"project" => proj.name}
        else
          workspace = workspace_of(name)
          store = @store_factory.call(workspace)
          owner = {"workspace" => workspace}
        end
        finished = lambda do
          read_history(store)
        rescue UnreadableHistory
          raise WorkQueueGraph::Unreadable
        end
        drawing = WorkQueueGraph.new(items: store.snapshot["items"], finished: finished)
        drawing.lines.each { |line| @output.puts line }
        owner.merge("graph" => {"nodes" => drawing.nodes, "edges" => drawing.edges}, "warnings" => [])
      end

      # The current item and what it waits on.
      #
      # @return [Hash] `"workspace"`, `"item"` (nil when none), `"waiting_on"` (`on`, `reason`, `run_id`, `run_state`, `step`)
      #   and `"next_actions"`
      def active(name: nil, project: nil)
        render_active(name, project, @output)
      end

      # {#active} redrawn every `interval` seconds until Ctrl-C.
      #
      # @param interval [Numeric] seconds between frames
      # @return [Hash] `{exit_code: 0}`
      def watch_active(name: nil, project: nil, interval: 2)
        watch(interval) { |io| render_active(name, project, io) }
      end

      # One line per queue: on, off or paused, the active item and the queued count.
      #
      # @param project [nil, true, String] as {Workspace::StatusScope#resolve}
      # @return [Hash] `"queues"` (`workspace`, `state`, `paused_reason`, `daemon_running`, `active`, `queued`, `revision`,
      #   `next_actions`, `limits` while the queue has any (a fresh {Workspace::WorkQueueLimits#reading}, read from the
      #   counted runs here and nowhere else), and, for the project's own row, `project` and `scope`) and `"warnings"`,
      #   as {#list} gives them
      def status(name: nil, project: nil)
        queues, warnings = read_queues(name, project)
        rows = queues.map do |queue|
          current = queue["items"].find { |i| WorkQueueStore::CURRENT_STATES.include?(i["state"]) }
          line = queue.slice("workspace", "state", "paused_reason", "daemon_running", "revision", "next_actions", "project", "scope")
          line = line.merge("active" => current, "queued" => queue["items"].count { |i| i["state"] == "queued" }, "on_hold" => queue["items"].count { |i| i["on_hold"] })
          reading = limits_reading(queue)
          reading ? line.merge("limits" => reading) : line
        end
        rows.each do |r|
          @output.puts status_line(r)
          @output.puts limits_line(r["limits"]) if r["limits"]
          note = r["active"] && WorkQueueItem.detail_text(r["active"], flags: queue_flags_of(r))
          @output.puts "  #{note}" if note
        end
        {"queues" => rows, "warnings" => warnings}
      end

      # Finished items, oldest first.
      #
      # @param since [Time, nil] finished at or after
      # @param before [Time, nil] finished before
      # @param state [String, nil] only this outcome
      # @param project [nil, true, String] as {Workspace::StatusScope#resolve}
      # @return [Hash] `"entries"` (each with its `workspace`, and a project read's project entries with their
      #   `project`), `"next_actions"` and `"warnings"`; a `project` read never prunes the files
      def history_list(name: nil, project: nil, since: nil, before: nil, state: nil)
        workspaces = workspaces_for(name, project)
        entries = workspaces.flat_map do |workspace|
          @history_factory.call(workspace).entries(since: since, before: before, state: state, prune: project.nil?).map { |e| e.merge("workspace" => workspace) }
        end
        entries.concat(project_history_entries(project, since: since, before: before, state: state))
        entries.each { |e| @output.puts "#{e["id"]} #{e["outcome"]} #{e["kind"]} #{e["finished_at"]} #{what(e)}" }
        @output.puts "No finished items." if entries.empty?
        # A project entry's id is findable through `history show --project`, so both kinds get a show action.
        actions = entries.filter_map { |e| e["workspace"] }.uniq.map { |w| NextAction.build("work-queue history show", "--name", w, needs: [NextAction.need("id", nil)]) }
        projects = entries.filter_map { |e| e["project"] }.uniq
        actions += projects.map { |p| NextAction.build("work-queue history show", "--project", p, needs: [NextAction.need("id", nil)]) }
        {"entries" => entries, "next_actions" => actions, "warnings" => []}
      end

      # One finished item with its spec, so it can be added again, from a workspace's or a project's own history.
      #
      # @param id [String] an id or unique prefix
      # @return [Hash] `"workspace"` or `"project"`, `"entry"` and `"next_actions"` (the command that adds it again, with a
      #   `why` when it had to differ from the entry; none when `add` would refuse the item, or with an
      #   `add_again_unavailable` warning when the queue can't be read to tell)
      # @raise [Workspace::Error] `unknown_queue_item` or `ambiguous_queue_item`
      def history_show(id:, name: nil, project: nil)
        return project_history_show(id, project) if project
        found = checkout_of(name, allow_detached: true)
        workspace = found["workspace"]
        entry = @history_factory.call(workspace).find(id)
        @output.puts JSON.pretty_generate(entry)
        owner = {"workspace" => workspace}
        owner.merge("entry" => entry).merge(again_or_warning(entry, owner) { add_again(entry, workspace, @store_factory.call(workspace), path: found["path"]) })
      end

      # Removes history.
      #
      # @param before [Time, nil] drop entries finished before this
      # @param all [Boolean] drop every entry
      # @param yes [Boolean] skip the question
      # @param json [Boolean] whether the result goes out as JSON, which can't ask
      # @return [Array<Hash>] one row: `cleared` or `unchanged` with `count`, or `cancelled` when the answer was no
      # @raise [Workspace::UsageError] unless exactly one of `before` and `all` is given
      # @raise [Workspace::Error] `confirmation_required` when the question can't be asked (json, no input, no tty)
      def history_clear(name: nil, before: nil, all: false, yes: false, json: false)
        raise UsageError, "Give exactly one of --before DATE and --all." unless [before, all || nil].compact.size == 1
        workspace = workspace_of(name)
        unless yes
          refuse_to_ask!(json)
          answer = Prompt.ask(@input, @output, "Delete #{all ? "all" : "old"} finished items of '#{workspace}'? [y/N] ", retry_flags: ["--yes"], destructive: true)
          unless answer.to_s.strip.downcase.start_with?("y")
            @output.puts "Nothing deleted."
            return [row("cancelled", nil, nil).merge("count" => 0)]
          end
        end
        count = @history_factory.call(workspace).clear(before: before, all: all)
        @output.puts "Removed #{count} finished item#{"s" unless count == 1} from '#{workspace}'."
        [row(count.zero? ? "unchanged" : "cleared", nil, nil).merge("count" => count)]
      end

      private

      # Checks a workflow item's inputs against the definition its run would start, before it is queued or its
      # edit lands, so an item that could not start is refused here and not left in the queue to fail at start.
      # A definition that can't be resolved is only warned about: the item queues as before. `go` items and a
      # project's queue are not checked.
      #
      # @param spec [Hash] the item's spec, as {Workspace::WorkQueueStarters} reads it
      # @param path [String] the checkout the item would run in
      # @return [void]
      # @raise [Workspace::UsageError] when the inputs would not start the workflow; nothing is queued then
      def check_workflow_inputs(spec, path)
        id = spec["workflow"]
        return unless id.is_a?(String) && !id.empty?
        scope = @workflow_project.for_directory(path)&.project
        begin
          definition = @workflow_catalog.find(id, project: scope).to_h
        rescue Workspace::Error => e
          @error_output.puts "Warning: could not check the inputs of workflow '#{id}': #{e.message}"
          return
        end
        problems = WorkQueueInputs.problems(spec: spec, definition: definition)
        raise UsageError, problems.join("\n") if problems.any?
      end

      # The input check an edit of a workflow item runs before it lands, over the spec the edit would store, for
      # the same reason {#add} checks: an edit should not be able to sneak in values that fail at start. Only a
      # member's queue is checked (`found` is nil for a project's own, which has no checkout to look the
      # definition up from), and a `go` item's spec is never rebuilt, as {WorkQueueItem.edited} can refuse it.
      #
      # @param store [Workspace::WorkQueueStore] the queue the item is in
      # @param id [String] the item's id or unique prefix
      # @param found [Hash, nil] the checkout {Workspace::WorkspaceCheckout#resolve} gave, or nil for a project's queue
      # @param prompt [String, nil] the edit's new text
      # @param inputs [Hash{String=>String}] the edit's inputs to set
      # @return [void]
      # @raise [Workspace::UsageError] when the inputs the edit would leave would not start the workflow
      def check_edit_workflow_inputs(store, id, found, prompt, inputs)
        return unless found
        item = store.find(id)
        return unless item["kind"] == "workflow"
        would_be, = WorkQueueItem.edited(item, prompt: prompt, inputs: inputs)
        check_workflow_inputs(would_be, found["path"])
      end

      # Who runs this command, as the `actor:` and `via:` the store and the engine take.
      def acting
        caller = @caller_identity.current
        {actor: caller.actor, via: caller.via}
      end

      def change_hold(method, id, name, project, word)
        owner, label, store, _history, flags = queue_of(name, project, word)
        outcome, item = store.public_send(method, id, **acting)
        place = store.snapshot["items"].index { |i| i["id"] == item["id"] }&.+(1)
        @output.puts case outcome
        when :on_hold then "Put #{item["id"]} on hold in #{label}; a pass passes it over. `#{queue_command("release #{item["id"]}", flags[1], project)}` lets it run."
        when :released then "Took #{item["id"]} off hold in #{label}; it runs in its place."
        else (method == :put_on_hold) ? "Item #{item["id"]} is already on hold." : "Item #{item["id"]} is not on hold."
        end
        [row(outcome.to_s, item, place).merge(owner.slice("project"))]
      end

      # The state a table, a line or `show` prints for an item: `on_hold` for a queued item on hold.
      def state_text(item) = item["on_hold"] ? "on_hold" : item["state"]

      def workspace_of(name)
        @checkout.resolve(name, working_dir: @working_dir, allow_detached: true)["workspace"]
      end

      def checkout_of(name, allow_detached: false)
        @checkout.resolve(name, working_dir: @working_dir, allow_detached: allow_detached)
      end

      # The queued item, or the error with a pointer to history when the id is a finished item's.
      def find_pending(store, history, flags, id)
        store.find(id)
      rescue Workspace::Error => e
        raise unless e.code == "unknown_queue_item"
        finished = begin
          history.find(id)
        rescue Workspace::Error
          nil
        end
        raise unless finished
        again = NextAction.build("work-queue history show", finished["id"], *flags)
        raise Workspace::Error.new("#{e.message} #{finished["id"]} is a finished item; run `workspace work-queue history show #{finished["id"]} #{flags.join(" ")}`.",
          code: e.code, details: (e.details || {}).merge("next_actions" => [again]))
      end

      def pass_sentence(r, workspace, project: false)
        id = r["id"]
        run = r["run_id"] ? " (run #{r["run_id"]})" : ""
        case r["outcome"]
        when "started" then "Started #{id}#{run}."
        when "active" then "#{id} is running#{run}."
        when "succeeded" then "#{id} finished#{run}."
        when "held"
          note = WorkQueueItem.detail_text(r.merge("detail" => r["detail"] || held_detail(r, workspace, project)), flags: queue_flags(workspace, project))
          look = "`#{queue_command(project ? "status" : "active", workspace, project)}`"
          approve = (r["reason"] == "gate" && r["run_id"] && !note) ? " Approve it with `workspace workflow approve #{r["run_id"]}`." : ""
          "#{id} is held (#{r["reason"]})#{run}; see #{look}.#{approve}#{" #{note}" if note}"
        when "failed", "cancelled" then "#{id} ended #{r["outcome"]}#{run}."
        when "launch_failed" then "#{id} could not start (#{r["reason"]}); see `#{queue_command("history show #{id}", workspace, project)}`."
        when "claim_lost" then "#{id} was taken by another pass#{run}; check `#{queue_command("status", workspace, project)}`."
        when "interrupted" then "#{id} was interrupted (#{r["reason"]}); see `#{queue_command("history show #{id}", workspace, project)}`."
        when "requeued" then "#{id} is back in the queue: its start was interrupted before it made a run."
        when "unchanged" then unchanged_sentence(r, workspace, project: project)
        else "#{r["outcome"]}#{" #{id}" if id}#{" (#{r["reason"]})" if r["reason"]}"
        end
      end

      # What a verb on one queue works with: the document's owner key, the label for a line, the store, its history,
      # and the flags that address the queue in a command.
      def queue_of(name, project, word)
        if project
          proj, store = project_queue(project, word)
          [{"project" => proj.name}, "project '#{proj.name}'", store, store.history, queue_flags(proj.name, true)]
        else
          workspace = workspace_of(name)
          [{"workspace" => workspace}, "'#{workspace}'", @store_factory.call(workspace), @history_factory.call(workspace), queue_flags(workspace, false)]
        end
      end

      # A `workspace work-queue VERB` line that addresses the queue by its flags.
      def queue_command(verb, name, project)
        ["workspace work-queue", verb, *queue_flags(name, project)].join(" ")
      end

      # The flags that address a queue in a command: its project, or its workspace.
      def queue_flags(name, project)
        project ? ["--project", name] : ["--name", name]
      end

      # The same, from a queue document of `list` or a row of `status`.
      def queue_flags_of(queue)
        (queue["scope"] == "project") ? ["--project", queue["project"]] : ["--name", queue["workspace"]]
      end

      # The detail of the held item a pass row names, read from the queue's file; nil when it can't be found.
      def held_detail(r, workspace, project)
        factory = project ? @project_store_factory : @store_factory
        return nil unless factory && r["id"]
        factory.call(workspace).snapshot["items"].find { |i| i["id"] == r["id"] }&.dig("detail")
      end

      def unchanged_sentence(r, workspace, project: false)
        case r["reason"]
        when "disabled" then "Queue is off; nothing started. #{run_enable(r, queue_command("enable", workspace, project))}"
        when "paused"
          why = (project ? @project_store_factory : @store_factory).call(workspace).snapshot.dig("paused", "reason")
          "Queue is paused#{" (#{why})" if why}; run `#{queue_command("resume", workspace, project)}`."
        when WorkQueueStore::LIMIT_REASON then "Queue is #{limit_sentence(r)}"
        when "empty" then "Queue is empty."
        when WorkQueueNeeds::WAITING, WorkQueueNeeds::FAILED then needs_sentence(r)
        when "on_hold" then "Nothing started: every queued item is on hold; `#{queue_command("release #{TerminalText.escape(r["id"])}", workspace, project)}` lets #{TerminalText.escape(r["id"])} run."
        when "run_going" then "A run is going in this workspace (run #{r["run_id"]}); nothing started."
        when "starting" then "#{r["id"]} is being started by another pass; run advance again once it has landed."
        else "Nothing changed#{" (#{r["reason"]})" if r["reason"]}."
        end
      end

      # What a pass that started nothing says of the first item that waits for its needs, and why the default branch
      # could not be looked at, when that is so.
      def needs_sentence(r)
        waiting = r["blocked_by"].to_a.empty? ? "waits for its needs" : needs_line(r["blocked_by"])
        problem = " The default branch could not be checked: #{TerminalText.escape(r["problem"].chomp("."))}." if r["problem"]
        "Nothing started: #{TerminalText.escape(r["id"])} #{waiting}.#{problem}"
      end

      # The one line of an item that waits: each blocker as {WorkQueueNeeds.text} words it.
      def needs_line(blockers)
        blockers.map { |blocker| WorkQueueNeeds.text(blocker) }.join(", and it ")
      end

      # Each queued item with needs of a queue's snapshot, to its {WorkQueueNeeds::Verdict}. The history is read, after
      # the snapshot, only when such an item has a need no pending item answers. An item whose answer needs a history
      # that can't be read is left out, so it is neither shown as failed nor as ready.
      def need_verdicts(store, items)
        queued = items.select { |item| item["state"] == "queued" && item["needs"].to_a.any? }
        return {} if queued.empty?
        resolver = WorkQueueNeeds.new(items: items, finished: -> { read_history(store) })
        queued.each_with_object({}.compare_by_identity) do |item, verdicts|
          verdicts[item] = resolver.verdict(item)
        rescue UnreadableHistory
          next
        end
      end

      UnreadableHistory = Class.new(StandardError)
      private_constant :UnreadableHistory

      def read_history(store)
        store.history.entries(prune: false)
      rescue
        raise UnreadableHistory
      end

      def run_enable(r, plain)
        action = limits_action(r["next_actions"])
        action ? WorkQueueLimits.enable_hint(action) { |command| "Run `#{command}`" } : "Run `#{plain}`."
      end

      def limit_sentence(r)
        "paused at its limit#{limit_figures(r["limits"])}; nothing started. #{go_on(r["next_actions"].first)}"
      end

      def run_pass(found)
        here = WorkflowStart::Here.new(workspace: found["workspace"], path: found["path"], caller_pane: nil)
        @advance.call(workspace: found["workspace"], checkout: here).map { |r| told_pass_row(r, pass_sentence(r, found["workspace"])) }
      end

      # Prints a pass's row and gives it as a result row.
      def told_pass_row(row, sentence)
        @output.puts sentence
        row = row.merge("position" => nil)
        ENDED_OUTCOMES.include?(row["outcome"]) ? with_kept_worktree(row, row) : row
      end

      # The row of an item that left the queue, with the checkout of its own, if it has one. A start that failed may not
      # have made the worktree, so only one that is there is called kept, on the row and to the person.
      def with_kept_worktree(row, item)
        checkout = item["checkout"] or return row
        row = row.merge("checkout" => checkout)
        return row unless File.directory?(checkout["path"])
        name = checkout["workspace"]
        @output.puts "  Its worktree is kept at #{TerminalText.escape(checkout["path"])}; `workspace finish #{name}` or `workspace kill #{name}` removes it."
        row.merge("worktree_kept" => true)
      end

      # One pass of a project's queue, printed as a sentence per row like the workspace's.
      def project_pass(project)
        unless @project_advance
          raise Workspace::Error, "work-queue advance --project is not available: no project pass was wired"
        end
        proj = resolve_project(project)
        @project_advance.call(project: proj, members: proj.members).map { |r| told_pass_row(r, project_pass_sentence(r, proj.name)) }
      end

      # The project of `advance --project` (and the `extra` of its document): a name, member workspace
      # or path through the catalog, else the project of the working directory for a bare one.
      def resolve_project(project)
        @status_scope.resolve(name: nil, project: project, all: nil, working_dir: @working_dir).project
      end

      def project_pass_sentence(r, project)
        case r["reason"]
        when "disabled" then "The project queue is off; nothing started. #{run_enable(r, "workspace work-queue enable --project #{project}")}"
        when "paused" then "The project queue is paused; run `workspace work-queue resume --project #{project}`."
        when WorkQueueStore::LIMIT_REASON then "The project queue is #{limit_sentence(r)}"
        when "empty" then "The project queue is empty."
        when "no_destination" then "#{r["id"]} is queued, but no member of '#{project}' can take it yet. " \
          "`workspace work-queue status --project #{project}` warns when that needs a person, with the reason for each member; " \
          "without a warning, a member is busy with a run or a lock, and the item waits for that to end."
        else pass_sentence(r, project, project: true)
        end
      end

      # One item into a project's own queue, the one {WorkQueueProjectAdvance} delivers. An item without a worktree of
      # its own that no member may ever run is refused, unless its dedupe key is queued already. No daemon is started.
      def project_add(kind:, spec:, position:, headless:, on_fail:, dedupe_key:, added_by:, project:, target:, worktree:, base:, needs:)
        raise Workspace::Error, "work-queue add --project is not available: no project queue was wired" unless @project_store_factory
        proj = resolve_project(project)
        target = project_target(proj, target)
        store = @project_store_factory.call(proj.name)
        queued = dedupe_key && store.snapshot["items"].any? { |item| item["dedupe_key"] == dedupe_key }
        refusal = member_refusal(proj, store, kind, target) unless worktree || queued
        raise refusal if refusal
        outcome, item, place = store.add(kind: kind, spec: spec, position: position, headless: headless, on_fail: on_fail,
          dedupe_key: dedupe_key, added_by: added_by, added_via: acting[:via], target: target, worktree: worktree, base: base, needs: needs)
        @output.puts((outcome == :added) ? "Queued #{item["id"]} (#{kind}) at position #{place} in project '#{proj.name}'." : "Item #{item["id"]} is already queued for that key.")
        warnings = (outcome == :added) ? report_needs(store, item) + member_warnings(proj, store, [item]) : []
        print_off_hint(store.snapshot, queue_flags(proj.name, true), project: proj.name)
        [with_warnings(with_project_daemons(with_needs(row(outcome.to_s, item, place).merge("target" => item["target"]), item), proj), warnings)]
      end

      # `"any"`, also for none given, or the name of a member workspace; a usage error for any other.
      def project_target(proj, target)
        target = target.to_s.strip
        return "any" if target.empty? || target == "any"
        members = proj.members.filter_map(&:workspace)
        return target if members.include?(target)
        list = members.empty? ? "none" : members.join(", ")
        raise UsageError, "--target names a member workspace of '#{proj.name}' (#{list}), or any, not '#{target}'."
      end

      # The member whose checkout a task list's workflows are looked up from: the pinned one, else the project's first.
      # It does not say where an item will run; {WorkQueueMemberRule} and the pass do.
      def landing_member(proj, target)
        (target == "any") ? proj.members.first : proj.members.find { |each| each.workspace == target }
      end

      # The error for an item without a worktree of its own that no member may ever run, or nil. A member with no branch
      # may have one later, and one that is busy or whose daemon is down may take the item later, so neither counts. Nil
      # too when the history, which says whose worktree a member is, can't be read.
      def member_refusal(proj, store, kind, target)
        members = @member_rule.for(proj, proj.members).refusals({"target" => target}, made: made_workspaces(store))
        no_repository = kind == "go" && proj.vcs != "git"
        members = members.map { |member, reason| [member, reason || NO_REPOSITORY] } if no_repository
        return unless members.all? { |_, reason| reason && reason != WorkQueueMemberRule::NO_BRANCH }
        pinned = target != "any"
        ways_out = " Make a worktree workspace with `workspace start BRANCH`#{" and name it with --target" if pinned}, or add the item #{with_worktree(target, members)}." if proj.vcs == "git"
        details = {"project" => proj.name, "members" => member_rows(members)}
        details["path"] = members.first&.first&.path if kind == "go"
        Workspace::Error.new("#{pinned ? "The target" : "No member"} of project '#{TerminalText.escape(proj.name)}' can#{"'t" if pinned} run a `#{kind}` item in its own checkout: " \
          "#{members_text(members)}.#{ways_out} Nothing was queued.",
          code: (kind == "go") ? "go_here_unavailable" : "branch_not_allowed", details: details)
      rescue UnreadableHistory
        nil
      end

      # Refuses a task list when a task it would add runs in a member's checkout and no member may ever run it. The
      # outcomes are worked out only then, so that a list whose tasks are all queued or done can still be added again.
      def refuse_tasks(proj, store, target, adds, retry_failed)
        refusal = member_refusal(proj, store, "workflow", target) or return
        raise refusal if adds.preview(retry_failed: retry_failed).any? { |entry| entry.outcome == :would_add && !entry.task.worktree }
      end

      # One `no_queue_member` warning, also printed, for those of the items that no member can take until a person acts:
      # each member it may use is refused by the rule, or has no daemon that answers. A member that is only busy with a
      # run or a lock takes the item later, so such an item is not named. Nor is one whose answer needs a history that
      # can't be read.
      #
      # @param items [Array<Hash>] startable items, or item rows
      # @param running [#call] workspace to whether its daemon answers
      def member_warnings(proj, store, items, running: method(:daemon_running?))
        return [] if items.empty?
        reading = @member_rule.for(proj, proj.members)
        made = made_workspaces(store)
        stuck = items.filter_map do |item|
          members = reading.refusals(item, made: made).map { |member, reason| [member, reason || (NO_DAEMON unless running.call(member.workspace))] }
          [item, members] if members.all?(&:last)
        rescue UnreadableHistory
          next
        end
        return [] if stuck.empty?
        message = stuck.group_by { |item, members| [item["worktree"], item["target"], members] }
          .map { |(worktree, target, members), each| stuck_sentence(proj, each.map { |item, _| item["id"] }, worktree, target, members) }.join(" ")
        @error_output.puts "Warning: #{message}"
        [{"code" => "no_queue_member", "project" => proj.name,
          "items" => stuck.map { |item, members| {"id" => item["id"], "target" => item["target"], "members" => member_rows(members)} }, "message" => message}]
      end

      def stuck_sentence(proj, ids, worktree, target, members)
        ids = ids.map { |id| TerminalText.escape(id) }
        name = TerminalText.escape(proj.name)
        them = ids.one? ? "it" : "them"
        why = members.empty? ? "'#{TerminalText.escape(target.to_s)}' is not a member any more" : members_text(members)
        down = members.find { |_, reason| reason == NO_DAEMON }&.first
        help = if down
          " `workspace agentd --ensure --name #{down.workspace}` starts a daemon that can take #{them}."
        else
          again = (worktree || proj.vcs != "git") ? "add #{them} again for another member" : "add #{them} again #{with_worktree(target, members)}"
          anywhere = !worktree && proj.vcs == "git" && target.to_s == "any"
          " #{anywhere ? "Make a worktree workspace with `workspace start BRANCH`" : "Change that"}, or remove #{them} (`workspace work-queue rm #{ids.join(" ")} --project #{name}`) and #{again}."
        end
        "No member of '#{name}' can take #{ids.join(", ")} now: #{why}.#{help}"
      end

      # How to add an item no checkout can run. A target that is no member, or whose directory is gone, can't start a
      # worktree either, so then the item needs another one.
      def with_worktree(target, members)
        gone = target.to_s != "any" && members.all? { |_, reason| reason == WorkQueueMemberRule::GONE }
        "with --worktree#{" and another --target or none" if gone}"
      end

      # What {WorkQueueMemberRule} takes as `made`. The queue, then its history, is read when it is first asked, once.
      def made_workspaces(store)
        names = nil
        -> { names ||= WorkQueueItem.made_workspaces(store.snapshot["items"] + read_history(store)) }
      end

      def member_rows(members)
        members.map { |member, reason| {"workspace" => member.workspace, "path" => member.path, "reason" => reason} }
      end

      def members_text(members)
        members.map { |member, reason| "#{TerminalText.escape(member.workspace)} (#{MEMBER_REASONS.fetch(reason)})" }.join(", ")
      end

      # The same add with `--retry-failed`, for a task that was left out.
      def retry_action(from, from_run, flags, target:, headless:, on_fail:, worktree:, base:)
        args = from ? ["--from", from] : ["--from-run", from_run]
        args += ["--retry-failed", *flags]
        args += ["--target", target] if target && target != "any"
        args << "--headless" if headless
        args += ["--on-fail", on_fail] unless on_fail == "stop"
        args += worktree_flags(worktree, base)
        NextAction.build("work-queue add", *args)
      end

      def worktree_flags(worktree, base)
        worktree ? ["--worktree", *(["--base", base] if base)] : []
      end

      # @param target [String, nil] where a task would run, for a project's queue
      def task_row(entry, again, target)
        item = entry.item || entry.finished
        result = row(entry.outcome.to_s, item, entry.position).merge("kind" => "workflow")
        result["target"] = item ? item["target"] : target if target
        result["source"] = entry.task.source
        unmet = unmet_needs(entry)
        result["needs_unmet"] = unmet if unmet.any?
        if entry.finished
          result.merge!("last_outcome" => entry.last_outcome, "run_id" => entry.finished.dig("result", "run_id"),
            "finished_at" => entry.finished["finished_at"])
        end
        result["next_actions"] = [again] if entry.outcome == :not_queued
        result
      end

      # What a task needs that is not queued, only while it can still be held back: one that has started or ended is
      # past its needs.
      def unmet_needs(entry)
        waiting = entry.outcome == :would_add || entry.item&.dig("state") == "queued"
        waiting ? entry.needs_unmet : []
      end

      def print_tasks(entries, label, again)
        entries.each do |entry|
          @output.puts task_sentence(entry, label)
          unmet = unmet_needs(entry)
          next if unmet.empty?
          @output.puts "  #{entry.task.id} needs #{unmet.join(", ")}, which #{unmet.one? ? "is" : "are"} not queued."
        end
        left_out = entries.select { |entry| entry.outcome == :not_queued }.map { |entry| entry.task.id }
        return if left_out.empty?
        command = ["workspace", again["action"], *again["args"].map { |arg| Shellwords.escape(arg) }].join(" ")
        @output.puts "To queue #{left_out.join(", ")} again, run `#{TerminalText.escape(command)}`."
      end

      def task_sentence(entry, label)
        title = entry.task.source["title"]
        task = title ? "#{entry.task.id} (#{shortened(title)})" : entry.task.id
        item = entry.item
        run = entry.finished&.dig("result", "run_id")
        run = run ? " (run #{run})" : ""
        case entry.outcome
        when :added then "Queued #{task} as #{item["id"]} at position #{entry.position} in #{label}."
        when :would_add then "Would queue #{task} in #{label}."
        when :not_queued then "#{task} was not queued: it ended #{entry.last_outcome}#{run}."
        else item ? "#{task} is already #{item["state"]} as #{item["id"]} at position #{entry.position}." : "#{task} already succeeded#{run}."
        end
      end

      # A member's daemon is what runs a project queue's pass; none answering is a warning on the row,
      # never a failure — a project add starts no daemon.
      def with_project_daemons(row, proj)
        return row if proj.members.any? { |member| member.workspace && daemon_running?(member.workspace) }
        message = format(PROJECT_DAEMON_HINT, proj.name, proj.name)
        @error_output.puts "Warning: #{message}"
        row.merge("warnings" => [{"code" => "daemon_not_running", "project" => proj.name, "message" => message}])
      end

      # A project and the store of its own queue.
      def project_queue(project, word)
        raise Workspace::Error, "work-queue #{word} --project is not available: no project queue was wired" unless @project_store_factory
        proj = resolve_project(project)
        [proj, @project_store_factory.call(proj.name)]
      end

      # Clears a project queue's pause and nothing else.
      def project_resume(project)
        raise Workspace::Error, "work-queue resume --project is not available: no project queue was wired" unless @project_store_factory
        proj = resolve_project(project)
        [resume_queue(@project_store_factory.call(proj.name), "project '#{proj.name}'", queue_flags(proj.name, true)).merge("project" => proj.name)]
      end

      def resume_queue(store, label, flags)
        changed = store.transaction do |queue|
          refuse_at_limit(queue, label, flags) if WorkQueueLimits.at_limit?(queue.paused)
          queue.resume
        end
        @output.puts(changed ? "Resumed the queue of #{label}." : "The queue of #{label} is not paused.")
        row(changed ? "resumed" : "unchanged", nil, nil)
      end

      def refuse_at_limit(queue, label, flags)
        reading = @limits.paused_reading(queue.paused, queue.limits)
        action = enable_action_of(queue, flags)
        raise Workspace::Error.new("The queue of #{label} is paused at its limit#{limit_figures(reading)}. Resume does not lift a limit. #{go_on(action)}",
          code: WorkQueueStore::LIMIT_REASON, details: {"limits" => reading, "next_actions" => [action]}.compact)
      end

      # The actions about a queue's pause and toggle, from its snapshot. A pause at its limit has no
      # `work-queue resume`, which refuses it; the enable action answers for both.
      def queue_actions(queue, flags)
        resume = NextAction.build("work-queue resume", *flags) if queue["paused"] && !WorkQueueLimits.at_limit?(queue["paused"])
        [resume, WorkQueueLimits.next_enable(flags, enabled: queue["enabled"], limits: queue["limits"], paused: queue["paused"])].compact
      end

      def enable_action_of(queue, flags)
        WorkQueueLimits.next_enable(flags, enabled: queue.enabled, limits: queue.limits, paused: queue.paused)
      end

      def go_on(action)
        WorkQueueLimits.enable_hint(action) { |command| "To go on, run `#{command}`" }
      end

      def limit_figures(reading)
        ": #{WorkQueueLimits.text(reading)}" if reading
      end

      def print_off_hint(snapshot, flags, project: nil)
        @output.puts off_hint(queue_actions(snapshot, flags), project) unless snapshot["enabled"] == true
      end

      # What a person is told about an off queue, from its next actions.
      def off_hint(actions, project)
        action = limits_action(actions)
        return (project ? format(PROJECT_OFF_HINT, project) : OFF_HINT) unless action
        WorkQueueLimits.enable_hint(action) do |command|
          project ? "The project queue is off; run `#{command}` and a member's agent daemon advances it" : "The queue is off; run `#{command}` and the agent daemon advances it"
        end
      end

      # The enable action that asks for limits; nil when the actions hold the plain one or none.
      def limits_action(actions)
        (actions || []).find { |a| a["action"] == "work-queue enable" && a["needs"].any? }
      end

      def enable_queue(store, label, flags, max_runs:, max_tokens:)
        outcome, extra, notes = store.transaction { |queue| turn_on(queue, flags, max_runs, max_tokens) }
        @output.puts "The queue of #{label} is #{"already " if outcome == "unchanged"}enabled."
        notes.each { |note| @output.puts note }
        row(outcome, nil, nil).merge(extra)
      end

      def disable_queue(store, label)
        changed = store.set_enabled(false)
        @output.puts "The queue of #{label} is #{"already " unless changed}disabled."
        row(changed ? "disabled" : "unchanged", nil, nil)
      end

      # Turns the queue on and settles its limits. The toggle goes first: turning an off queue on drops
      # the limits it has, so new ones are set after it.
      #
      # @return [Array] the outcome, the row's further keys and the sentences that follow the first
      def turn_on(queue, flags, max_runs, max_tokens)
        before = queue.limits
        changed = queue.set_enabled(true)
        if max_runs || max_tokens
          limits = queue.set_limits(max_runs: max_runs, max_tokens: max_tokens)
          with_other_pause(queue, flags, "enabled", {"limits" => @limits.reading(limits)},
            "It is limited to #{limits_text(limits)}, and a new count has started.")
        elsif changed && before
          with_other_pause(queue, flags, "enabled", {"limits_removed" => before.slice("max_runs", "max_tokens")},
            "Its earlier limits were removed: #{limits_text(before)}.")
        elsif changed
          ["enabled", {}, []]
        elsif queue.paused&.dig("reason") == WorkQueueStore::LIMIT_REASON
          still_at_limit(queue, flags)
        elsif before
          reading = @limits.reading(before)
          note = "It keeps its limits and its count: #{WorkQueueLimits.text(reading)}."
          note += " It has reached a limit, so it will pause instead of starting the next item." if reading["reached"]
          with_other_pause(queue, flags, "unchanged", {"limits" => reading}, note)
        else
          ["unchanged", {}, []]
        end
      end

      def still_at_limit(queue, flags)
        extra = @limits.refuse(queue, flags).slice("limits", "next_actions")
        ["unchanged", extra, ["It is still paused at its limit#{limit_figures(extra["limits"])}. #{go_on(extra["next_actions"].first)}"]]
      end

      # Adds what a pause with another cause needs said: it outlives a change of limits.
      def with_other_pause(queue, flags, outcome, extra, note)
        return [outcome, extra, [note]] unless queue.paused
        resume = NextAction.build("work-queue resume", *flags)
        pause = "It is still paused (#{TerminalText.escape(queue.paused["reason"].to_s)}); run `workspace #{[resume["action"], *flags].join(" ")}` to go on."
        [outcome, extra.merge("next_actions" => [resume]), [note, pause]]
      end

      def limits_text(limits)
        {"run" => limits["max_runs"], "token" => limits["max_tokens"]}.compact
          .map { |unit, count| "#{count} #{unit}#{"s" unless count == 1}" }.join(" and ")
      end

      # Prints what a new item needs and gives a warning for each need that has already failed, such as an item that
      # ended badly or was removed. Such an item stays queued and never starts until a person acts.
      def report_needs(store, item)
        return [] unless item["needs"]
        resolver = WorkQueueNeeds.new(items: store.snapshot["items"], finished: -> { store.history.entries(prune: false) })
        id = TerminalText.escape(item["id"])
        resolver.resolve(item).filter_map do |need|
          if need.verdict == WorkQueueNeeds::FAILED
            message = "Item #{id} #{WorkQueueNeeds.text(need.blocker)}."
            @error_output.puts "Warning: #{message}"
            {"code" => "need_failed", "id" => item["id"], "need" => need.id, "message" => message}
          elsif need.met?
            @output.puts "Item #{id} needs #{TerminalText.escape(need.id)}; that is already met."
            nil
          else
            @output.puts "Item #{id} #{WorkQueueNeeds.text(need.blocker)}."
            nil
          end
        end
      end

      def remove_items(store, ids, label, flags)
        removed, warnings = store.transaction do |queue|
          before = WorkQueueNeeds.new(items: queue.items.dup, finished: -> { queue.finished })
          gone = queue.remove(ids)
          after = WorkQueueNeeds.new(items: queue.items, finished: -> { queue.finished })
          [gone, orphan_warnings(before, after, queue.items, gone, flags)]
        end
        rows = removed.map do |item|
          @output.puts "Removed #{item["id"]} from #{label}."
          with_kept_worktree(row("removed", item, nil), item)
        end
        warnings.each { |warning| @error_output.puts "Warning: #{warning["message"]}" }
        rows[0] = with_warnings(rows[0], warnings) if rows.any?
        rows
      end

      # One warning for the queued items that stay but need an item `rm` removed, whose need now fails. A need is
      # followed the way a pass follows it (a task's by its list and task), so a retry of a removed task counts as not
      # removed.
      def orphan_warnings(before, after, items, gone, flags)
        followers = {}
        items.each do |item|
          next unless item["state"] == "queued" && item["needs"]
          before.resolve(item).zip(after.resolve(item)).each do |was, now|
            next unless gone.any? { |each| each.equal?(was.found) } && now.verdict == WorkQueueNeeds::FAILED
            (followers[item["id"]] ||= []) << was.id
          end
        end
        return [] if followers.empty?
        ids = followers.keys
        removed = followers.values.flatten.uniq
        one = ids.size == 1
        message = "#{TerminalText.escape(ids.join(", "))} #{one ? "stays" : "stay"} queued but #{one ? "needs" : "need"} " \
          "#{TerminalText.escape(removed.join(", "))}, now removed, so #{one ? "it" : "they"} will never start; remove " \
          "#{one ? "it" : "them"} too (`work-queue rm #{TerminalText.escape([*ids, *flags].join(" "))}`), or add the task list again if they came from one"
        [{"code" => "needed_item_removed", "items" => ids, "removed" => removed, "message" => message}]
      end

      # The row with its stored needs, when the item has any.
      def with_needs(row, item)
        item["needs"] ? row.merge("needs" => item["needs"]) : row
      end

      # One `task_input_kept` warning, also printed, for an item given a new prompt while it has a `task` input.
      def task_input_warnings(item, flags)
        return [] unless item.dig("spec", "inputs")&.key?("task")
        message = "#{item["id"]} has a `task` input, which its run takes as the task instead of the new prompt. " \
          "Change it with `workspace work-queue edit #{item["id"]} --input task=TEXT #{flags.join(" ")}`."
        @error_output.puts "Warning: #{message}"
        [{"code" => "task_input_kept", "id" => item["id"], "message" => message}]
      end

      # The row with these warnings before its own.
      def with_warnings(row, warnings)
        return row if warnings.empty?
        row.merge("warnings" => warnings + (row["warnings"] || []))
      end

      # The daemon is what advances an enabled queue; one that can't be started is a warning on the row, never a failure.
      def with_daemon(row, workspace)
        result = begin
          @agent_ensurer.call(name: workspace)
        rescue Workspace::Error => e
          EnsureAgent::Result.new(:failed, e.message.lines.first.to_s.strip)
        end
        return row if result.ok?
        detail = (result.status == :invalid_config) ? "its pipeline config can't be used" : result.detail
        message = "Could not start the agent daemon of '#{workspace}' (#{detail}); the queue moves only on " \
          "`workspace work-queue advance` until `workspace agentd --ensure --name #{workspace}` starts it."
        @error_output.puts "Warning: #{message}"
        row.merge("warnings" => [{"code" => "daemon_not_started", "workspace" => workspace, "message" => message}])
      end

      def row(outcome, item, position)
        {"outcome" => outcome, "id" => item&.dig("id"), "position" => position, "kind" => item&.dig("kind")}
      end

      def skippable(queue, id, label, flags)
        at_limit = WorkQueueLimits.at_limit?(queue.paused)
        action = at_limit ? enable_action_of(queue, flags) : NextAction.build("work-queue resume", *flags)
        item = id ? queue.find(id) : queue.items.find { |i| i["state"] == "held" }
        item ||= queue.current
        raise starting(item) if item&.dig("state") == "starting"
        return item if item&.dig("state") == "held"
        message = if item
          instead = (item["state"] == "queued") ? "rm" : "cancel"
          "Item #{item["id"]} is #{item["state"]}, not held; skip takes the held item. Use `work-queue #{instead} #{item["id"]} #{flags.join(" ")}`."
        elsif at_limit
          "No item is held in #{label}; its queue is paused at its limit#{limit_figures(@limits.paused_reading(queue.paused, queue.limits))}. #{go_on(action)}"
        else
          "No item is held in #{label}; a failed run that ended has already gone to history. Use `work-queue resume #{flags.join(" ")}` to clear a pause."
        end
        raise Workspace::Error.new(message, code: "item_not_held", details: {"id" => item&.dig("id"), "state" => item&.dig("state"), "next_actions" => [action]})
      end

      def cancellable(queue, id, label, flags)
        item = id ? queue.find(id) : queue.current
        raise starting(item) if item&.dig("state") == "starting"
        return item if item && item["state"] != "queued"
        message = item ? "Item #{item["id"]} is only queued; use `work-queue rm #{item["id"]} #{flags.join(" ")}` to remove it." : "Nothing is active in #{label} to cancel."
        raise Workspace::Error.new(message, code: "item_not_active", details: {"id" => item&.dig("id"), "state" => item&.dig("state")})
      end

      def starting(item)
        Workspace::Error.new("Item #{item["id"]} is starting; retry once its start has landed.", code: "item_starting", details: {"id" => item["id"]})
      end

      # The run, or nil when it has ended, is gone or there is none.
      def going_run(run_id)
        run = read_run(run_id)
        run unless run.nil? || WorkflowRunStore::TERMINAL_STATES.include?(run.state)
      end

      def waiting_on(item)
        run_id = item.dig("result", "run_id")
        run = read_run(run_id)
        base = {"run_id" => run_id, "run_state" => run&.state, "step" => run&.current}
        case item["state"]
        when "starting" then base.merge("on" => "start", "reason" => "its start has not landed")
        when "held" then base.merge("on" => "person", "reason" => item["reason"])
        else base.merge("on" => "run", "reason" => nil)
        end
      end

      def read_run(run_id)
        run_id && @run_store.run(run_id)
      rescue Workspace::Error => e
        raise unless e.code == "unknown_run"
        nil
      end

      def item_actions(item, flags) = WorkQueueItem.item_actions(item, flags)

      def workspaces_for(name, project)
        return [workspace_of(name)] if project.nil?
        scope = @status_scope.resolve(name: name, project: project, all: nil, working_dir: @working_dir)
        return [scope.workspace] if scope.kind == :workspace
        scope.project.members.filter_map(&:workspace)
      end

      # The project history's own entries for a project read (each carries its `project`), read
      # without pruning; nothing when no project queue was wired.
      def project_history_entries(project, since:, before:, state:)
        return [] unless project && @project_store_factory
        @project_store_factory.call(resolve_project(project).name).history
          .entries(since: since, before: before, state: state, prune: false)
      end

      # One finished item of a project's own history, so it can be added again with `--project`.
      def project_history_show(id, project)
        raise Workspace::Error, "work-queue history show --project is not available: no project queue was wired" unless @project_store_factory
        proj = resolve_project(project)
        store = @project_store_factory.call(proj.name)
        entry = store.history.find(id)
        @output.puts JSON.pretty_generate(entry)
        owner = {"project" => proj.name}
        owner.merge("entry" => entry).merge(again_or_warning(entry, owner) { add_again(entry, proj.name, store, project: proj) })
      end

      # The `next_actions` and `warnings` of a shown entry. The entry was read from the history, so a queue that can't be
      # read costs only the command that adds it again: an `add_again_unavailable` warning, also printed.
      def again_or_warning(entry, owner)
        {"next_actions" => [yield].compact, "warnings" => []}
      rescue Workspace::Error => e
        message = "The command that adds item #{entry["id"]} again can't be worked out: #{e.message}"
        @error_output.puts "Warning: #{message}"
        {"next_actions" => [], "warnings" => [{"code" => "add_again_unavailable", **owner, "message" => message}]}
      end

      def read_queues(name, project)
        queues, warnings = gather_queues(name, project)
        warnings.each { |w| @error_output.puts "Warning: #{w["message"]}" }
        own = queues.find { |queue| queue["scope"] == "project" }
        [queues, own ? warnings + stuck_warnings(own, queues, project) : warnings]
      end

      # {#member_warnings} for the items an enabled project queue would start, by the daemon answers the read already has.
      def stuck_warnings(own, queues, project)
        items = own["enabled"] ? own["items"].select { |item| WorkQueueItem.startable?(item) } : []
        return [] if items.empty?
        up = queues.to_h { |queue| [queue["workspace"], queue["daemon_running"]] }
        member_warnings(resolve_project(project), @project_store_factory.call(own["project"]), items, running: ->(workspace) { up.fetch(workspace) { daemon_running?(workspace) } })
      end

      def gather_queues(name, project)
        workspaces = workspaces_for(name, project)
        queues = workspaces.map { |workspace| queue_doc(workspace) }
        queues << project_queue_doc(resolve_project(project), workspaces) if project && @project_store_factory
        warnings = queues.select { |q| q["enabled"] && !q["daemon_running"] }.map { |q| queue_warning(q) }
        [queues, warnings]
      end

      def queue_warning(queue)
        if queue["scope"] == "project"
          name = queue["project"]
          {"code" => "daemon_not_running", "project" => name, "message" => format(PROJECT_DAEMON_HINT, name, name)}
        else
          workspace = queue["workspace"]
          {"code" => "daemon_not_running", "workspace" => workspace,
           "message" => "The agent daemon of '#{workspace}' is not answering, so its queue moves only on " \
             "`workspace work-queue advance`; `workspace agentd --ensure --name #{workspace}` starts it."}
        end
      end

      # The project's own queue as one more row of a project read, next to its members' rows:
      # a member daemon answering is what runs its pass, so `daemon_running` says whether any does.
      def project_queue_doc(proj, members)
        store = @project_store_factory.call(proj.name)
        data = store.snapshot
        name = ["--project", proj.name]
        actions = queue_actions(data, name)
        running = members.any? { |workspace| daemon_running?(workspace) }
        if data["enabled"] == true && !running
          actions << NextAction.build("work-queue advance", *name) if passable?(data)
        end
        {"project" => proj.name, "scope" => "project", "state" => queue_state(data), "enabled" => data["enabled"] == true,
         "paused_reason" => data["paused"]&.dig("reason"), "daemon_running" => running, "revision" => data["revision"],
         "items" => item_rows(store, data).map { |row, item| row.merge("target" => item["target"]) },
         "next_actions" => actions}
      end

      def queue_doc(workspace)
        store = @store_factory.call(workspace)
        data = store.snapshot
        state = queue_state(data)
        name = ["--name", workspace]
        actions = queue_actions(data, name)
        running = daemon_running?(workspace)
        # A running daemon advances an enabled queue itself; without one, a person does.
        if data["enabled"] == true && !running
          actions << NextAction.build("agentd --ensure", *name)
          actions << NextAction.build("work-queue advance", *name) if passable?(data)
        end
        {"workspace" => workspace, "state" => state, "enabled" => data["enabled"] == true, "paused_reason" => data["paused"]&.dig("reason"),
         "daemon_running" => running, "revision" => data["revision"],
         "items" => item_rows(store, data).map(&:first), "next_actions" => actions}
      end

      # `[row, item]` for each item of the snapshot; the verdicts are worked out after it was read.
      def item_rows(store, data)
        verdicts = need_verdicts(store, data["items"])
        data["items"].each_with_index.map { |item, i| [item_row(item, i + 1, verdicts[item]), item] }
      end

      # Whether a pass of an enabled queue has an item to start or to read: one that is not on hold.
      def passable?(data) = !data["paused"] && data["items"].any? { |item| !item["on_hold"] }

      # The one reading of a queue's state: paused beats the toggle, and an unset toggle is off.
      def queue_state(data)
        return "paused" if data["paused"]
        (data["enabled"] == true) ? "on" : "off"
      end

      # A daemon whose socket path can't be made (a state dir too deep) can't be answering either.
      def daemon_running?(workspace)
        @agent_running.call(workspace) == true
      rescue Workspace::Error
        false
      end

      def item_row(item, position, verdict = nil)
        row = {"id" => item["id"], "position" => position, "state" => item["state"], "kind" => item["kind"], "what" => what(item),
               "headless" => item["headless"], "on_fail" => item["on_fail"], "added_at" => item["added_at"], "started_at" => item["started_at"],
               "reason" => item["reason"], "run_id" => item.dig("result", "run_id"), "dedupe_key" => item["dedupe_key"]}
        row["detail"] = item["detail"] if item["detail"]
        row["source"] = item["source"] if item["source"]
        row = row.merge(item.slice("worktree", "base", "checkout", "target")).merge(needs_fields(item, verdict))
        item["on_hold"] ? row.merge("on_hold" => item["on_hold"], "reason" => "on_hold") : row
      end

      # `needs` and `blocked_by` of an item with needs; `reason` is the verdict too while the item waits. Nothing for an
      # item without needs, and no `blocked_by` when its verdict could not be worked out.
      def needs_fields(item, verdict)
        return {} unless item["needs"]
        fields = {"needs" => item["needs"]}
        return fields.merge("blocked_by" => []) if item["state"] != "queued"
        return fields unless verdict
        fields = fields.merge("blocked_by" => verdict.blockers)
        verdict.ready? ? fields : fields.merge("reason" => verdict.state)
      end

      def what(item) = shortened(WorkQueueItem.summary(item))

      def shortened(text)
        TerminalText.escape((text.length > WHAT_LENGTH) ? "#{text[0, WHAT_LENGTH - 3]}..." : text)
      end

      # One frame of a watch: runs the block into the loop's buffer and never asks the loop to stop.
      def watch(interval)
        @watch_loop.run(interval: interval) do |io|
          yield io
          false
        end
      end

      def render_active(name, project, io)
        owner, label, store, _history, flags = queue_of(name, project, "active")
        items = store.snapshot["items"]
        item = items.find { |i| WorkQueueStore::CURRENT_STATES.include?(i["state"]) }
        unless item
          io.puts "Nothing is active in #{label}."
          return owner.merge("item" => nil, "waiting_on" => nil, "next_actions" => [], "warnings" => [])
        end
        waiting = waiting_on(item)
        io.puts "#{item["id"]} #{item["state"]} #{item["kind"]} #{what(item)}"
        io.puts "  waiting on #{waiting["on"]}#{": #{waiting["reason"]}" if waiting["reason"]}"
        note = WorkQueueItem.detail_text(item, flags: flags)
        io.puts "  #{note}" if note
        owner.merge("item" => item_row(item, items.index(item) + 1), "waiting_on" => waiting, "next_actions" => item_actions(item, flags), "warnings" => [])
      end

      def print_list(queue, io)
        if queue["items"].empty?
          io.puts "#{queue_label(queue)}: no items."
        else
          print_table(queue, io)
        end
        queue["items"].each do |i|
          note = WorkQueueItem.detail_text(i, flags: queue_flags_of(queue))
          io.puts "  #{i["id"]}: #{note}" if note
          io.puts "  #{i["id"]}: it #{needs_line(i["blocked_by"])}" if waiting?(i)
        end
        io.puts "#{queue_name(queue)}: #{queue["state"]}#{" (#{queue["paused_reason"]})" if queue["paused_reason"]}, daemon #{queue["daemon_running"] ? "up" : "down"}"
        io.puts off_hint(queue["next_actions"], (queue["project"] if queue["scope"] == "project")) if queue["state"] == "off"
      end

      # Whether a row is of a queued item that waits for its needs and has blockers to name.
      def waiting?(row)
        [WorkQueueNeeds::WAITING, WorkQueueNeeds::FAILED].include?(row["reason"]) && row["blocked_by"].to_a.any?
      end

      # One row per item. TARGET is a column of a project's queue, and TASK one of a queue with an item from a task list.
      def print_table(queue, io)
        project = queue["scope"] == "project"
        tasks = queue["items"].map { |i| task_name(i["source"]) }
        task_width = ["TASK", *tasks.compact].map(&:length).max if tasks.any?
        widths = [3, 8, 9, 9, (8 if project), task_width, WHAT_LENGTH, 8, 0].compact
        lines = queue["items"].zip(tasks).map do |i, task|
          [i["position"], i["id"], state_text(i), i["kind"], *(i["target"].to_s if project), *(task || "-" if task_width),
            i["what"], i["headless"] ? "yes" : "no", age(i["added_at"])]
        end
        lines.unshift(["#", "ID", "STATE", "KIND", *("TARGET" if project), *("TASK" if task_width), "WHAT", "HEADLESS", "AGE"])
        lines.each { |cells| io.puts cells.zip(widths).map { |cell, width| cell.to_s.ljust(width) }.join(" ") }
      end

      # `LIST/TASK`, or nil for an item that is from no task list.
      def task_name(source)
        return unless source.is_a?(Hash) && source["list"] && source["task"]
        TerminalText.escape("#{source["list"]}/#{source["task"]}")
      end

      # The line `show` gives an item from a task list: which task it is and where the list was read.
      def task_line(source)
        name = task_name(source) or return
        title = " (#{shortened(source["title"])})" if source["title"]
        size = ", size #{TerminalText.escape(source["size"])}" if source["size"]
        origin = if source["type"] == "run"
          "run #{source["run_id"]}, step #{source["step"]}, attempt #{source["attempt"]}"
        else
          source["path"]
        end
        "task #{name}#{title}#{size}, from #{TerminalText.escape(origin)}"
      end

      # The line `show` gives an item with a worktree of its own: where it is, or that its start has yet to choose.
      def worktree_line(item)
        return unless item["worktree"]
        checkout = item["checkout"]
        return "its own worktree#{" from #{TerminalText.escape(item["base"])}" if item["base"]}, made when the item starts" unless checkout
        workspace, branch, path = checkout.values_at("workspace", "branch", "path").map { |text| TerminalText.escape(text) }
        "worktree '#{workspace}' on branch #{branch} at #{path}"
      end

      # The one name a row's footer and status line go by: the project's own row by its project.
      def queue_name(queue)
        return "project '#{queue["project"]}'" if queue["scope"] == "project"
        queue["workspace"]
      end

      # The same, quoted as the "no items" line has always quoted a workspace.
      def queue_label(queue)
        return queue_name(queue) if queue["scope"] == "project"
        "'#{queue["workspace"]}'"
      end

      def print_item(label, item, flags)
        @output.puts "#{item["id"]} in #{label}: #{state_text(item)} #{item["kind"]} #{item["what"]}"
        @output.puts "  position #{item["position"]}, headless #{item["headless"] ? "yes" : "no"}, on_fail #{item["on_fail"]}, added #{item["added_at"]}"
        task = task_line(item["source"])
        @output.puts "  #{task}" if task
        worktree = worktree_line(item)
        @output.puts "  #{worktree}" if worktree
        @output.puts "  run #{item["run_id"]}" if item["run_id"]
        @output.puts "  reason #{item["reason"]}" if item["reason"]
        @output.puts "  it #{needs_line(item["blocked_by"])}" if waiting?(item)
        note = WorkQueueItem.detail_text(item, flags: flags)
        @output.puts "  #{note}" if note
        @output.puts "  log #{item.dig("result", "log_path")}" if item.dig("result", "log_path")
        @output.puts "  error #{TerminalText.escape(item.dig("result", "error"))}" if item.dig("result", "error")
      end

      # The queue's limits read fresh from its counted runs, for `status` alone; nil when it has none.
      def limits_reading(queue)
        snapshot = if queue["scope"] == "project"
          @project_store_factory.call(queue["project"]).snapshot
        else
          @store_factory.call(queue["workspace"]).snapshot
        end
        @limits.reading(snapshot["limits"])
      end

      def limits_line(reading)
        "  limits since #{reading["set_at"]}: #{WorkQueueLimits.text(reading)}#{" (reached)" if reading["reached"]}"
      end

      def status_line(line)
        active = line["active"]
        text = "#{queue_name(line)}: #{line["state"]}#{" (#{line["paused_reason"]})" if line["paused_reason"]}"
        text += active ? ", active #{active["id"]} (#{active["state"]})" : ", nothing active"
        held = line["on_hold"].to_i.positive? ? " (#{line["on_hold"]} on hold)" : ""
        "#{text}, #{line["queued"]} queued#{held}, daemon #{line["daemon_running"] ? "up" : "down"}"
      end

      def age(time)
        seconds = (@clock.now - Time.iso8601(time.to_s)).to_i
        return "#{seconds}s" if seconds < 60
        return "#{seconds / 60}m" if seconds < 3600
        return "#{seconds / 3600}h" if seconds < 86_400
        "#{seconds / 86_400}d"
      rescue ArgumentError
        "?"
      end

      def refuse_to_ask!(json)
        Prompt.refuse_if_no_input!(@input, "Delete finished items?", retry_flags: ["--yes"], destructive: true)
        return unless json || !tty?
        raise Workspace::Error.new("history clear asks first and can't here; pass --yes to skip the question.",
          code: "confirmation_required", details: {"prompt" => "Delete finished items?"},
          retry_with: {"flags" => ["--yes"], "destructive" => true})
      end

      # The `work-queue add` that queues a finished item again, as `add` takes it now, or nil when it would take it
      # nowhere. `why` says what had to differ from the entry. An argument that starts with a dash comes last, after `--`.
      #
      # @param workspace [String] the workspace or, with `project`, the project's name
      # @param path [String, nil] the workspace's checkout
      def add_again(entry, workspace, store, path: nil, project: nil)
        target, worktree, why = project ? again_in_project(entry, store, project) : again_in_workspace(entry, workspace, path)
        return if worktree.nil?
        spec = entry["spec"] || {}
        flags = []
        word = case entry["kind"]
        when "workflow"
          flags += ["--ref", spec["ref"]] if spec["ref"]
          flags += ["--prompt", spec["prompt"]] if spec["prompt"]
          spec["workflow"]
        else
          flags += ["--text"] if spec["text"]
          flags += ["--workflow", spec["workflow"]] if spec["workflow"]
          spec["argument"] || spec["text"]
        end
        (spec["inputs"] || {}).each { |k, v| flags += ["--input", "#{k}=#{v}"] }
        flags << "--headless" if entry["headless"]
        flags += ["--on-fail", entry["on_fail"]] if entry["on_fail"]
        flags += worktree_flags(worktree, entry["base"])
        needs, lost = needs_again(entry, store)
        needs.each { |need| flags += ["--needs", "#{need["item"]}:#{need["until"]}"] }
        why << "without --needs #{lost.map { |need| need["item"] }.join(", ")}: no longer in the queue or its history" if lost.any?
        flags += ["--target", target] if target
        flags += queue_flags(workspace, !!project)
        args = word.to_s.start_with?("-") ? [*flags, "--", word] : [*word, *flags]
        NextAction.build("work-queue add", entry["kind"], *args, why: (why.join("; ") if why.any?))
      end

      # The needs of a finished item, each with the id it is found under now (a task's retry has another), and those that
      # match nothing any more, as when `rm` took the item out. An item that started had its needs met; one that ended
      # before it ever started (as `cleanup --leftovers` does) did not.
      def needs_again(entry, store)
        needs = entry["started_at"] ? [] : entry["needs"].to_a
        return [[], []] if needs.empty?
        resolver = WorkQueueNeeds.new(items: store.snapshot["items"], finished: -> { store.history.entries(prune: false) })
        found, lost = needs.map { |need| [need, resolver.find(need)] }.partition(&:last)
        [found.map { |need, item| need.merge("item" => item["id"]) }, lost.map(&:first)]
      end

      # The target, whether the item gets a worktree, and why either differs from the entry: a `go` item that can't run
      # in place any more gets one.
      def again_in_workspace(entry, workspace, path)
        in_place = entry["kind"] != "go" || entry["worktree"] || @go.in_place_checkout(path, workspace: workspace)
        in_place ? [nil, !!entry["worktree"], []] : [nil, true, ["with --worktree: go can't run in place in '#{workspace}'"]]
      end

      # The same for a project's queue. A target that is no member any more, or whose directory is gone, is dropped, and
      # an item that {#member_refusal} refuses gets a worktree. Nil when no worktree could be made for it.
      def again_in_project(entry, store, project)
        there = project.members.select(&:exists)
        pinned = entry["target"] unless [nil, "", "any"].include?(entry["target"])
        target = pinned if there.any? { |member| member.workspace == pinned }
        why = (pinned == target) ? [] : ["without --target #{TerminalText.escape(pinned)}: not a member any more, or its directory is gone"]
        return [target, true, why] if entry["worktree"]
        refusal = member_refusal(project, store, entry["kind"], target || "any") or return [target, false, why]
        return if project.vcs != "git" || there.empty?
        reasons = refusal.details["members"].map { |row| "#{TerminalText.escape(row["workspace"])} (#{MEMBER_REASONS.fetch(row["reason"])})" }
        [target, true, [*why, "with --worktree: it can't run in the checkout of #{reasons.join(", ")}"]]
      end

      def tty?
        @input.respond_to?(:tty?) && @input.tty?
      end
    end
  end
end
