# workspace work-queue

Keep a queue of work for a workspace: items that run one at a time, each a workflow run or a `workspace go`. `wq` is another name for `work-queue`. A project can have a queue of its own, whose items may run in any of its member workspaces. A new queue is off; once it is enabled, the workspace's agent daemon advances it, and `work-queue advance` does the same by hand when the daemon is down.

## Usage

```sh
workspace work-queue add workflow ID [--ref REF] [--prompt TEXT] [--input K=V]... [--needs ID[:completed|:merged]]... [OPTIONS]
workspace work-queue add go ARG [--text] [--workflow ID] [--input K=V]... [--needs ID[:completed|:merged]]... [OPTIONS]
workspace work-queue add (--from PATH | --from-run RUN) [--retry-failed] [--dry-run] [--headless] [--on-fail MODE] [--worktree [--base REF]] [--name WORKSPACE | --project [NAME] [--target WS]] [--json]
workspace work-queue list [--name WORKSPACE | --project [NAME]] [--watch [--interval SECONDS]] [--json]
workspace work-queue show ITEM [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue active [--name WORKSPACE | --project [NAME]] [--watch [--interval SECONDS]] [--json]
workspace work-queue graph [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue rm ITEM... [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue move ITEM (--before ID | --after ID | --top | --bottom) [--if-revision N] [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue edit ITEM [--prompt TEXT] [--input K=V]... [--on-fail MODE] [--if-revision N] [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue hold ITEM [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue release ITEM [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue cancel [ITEM] [--and-continue] [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue enable [--max-runs N] [--max-tokens N] [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue disable [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue resume [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue skip [ITEM] [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue advance [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue status [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue history list [--since DATE] [--before DATE] [--state STATE] [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue history show ITEM [--name WORKSPACE | --project [NAME]] [--json]
workspace work-queue history clear (--before DATE | --all) [--yes] [--name WORKSPACE] [--json]
```

Without `--name`, the workspace is the one detected from the current directory. `ITEM` is an item id or a unique start of one. `[OPTIONS]` on `add` stands for the flags in the table below that `add` takes.

## Options

A verb takes only the flags its own usage line and the table name; a flag it does not take is a usage error.

| Option | Description |
|--------|-------------|
| `--name NAME` | Workspace whose queue to use (default: detected from the current directory) |
| `--project [NAME]` | `list`, `status` and `history list`: every workspace of a project (NAME, or the project of the current workspace), read only. `show`, `active`, `graph`, `add`, `rm`, `move`, `edit`, `hold`, `release`, `skip`, `cancel`, `enable`, `disable`, `resume`, `advance` and `history show`: the project's own queue. Excludes `--name` |
| `--target WS` | `add --project`: the member workspace the item runs in, or `any` (the default) to let the pass pick one |
| `--top` | `add`: put the item first among the queued ones. `move`: move it there |
| `--bottom` | `move`: move the item to the end |
| `--after-current` | `add`: put the item right after the one that is running |
| `--before ID` or `--before DATE` | `add` and `move`: place the item before this item id. `history list` and `history clear`: finished before this date (`2026-01-31` or `2026-01-31T09:00:00Z`) |
| `--after ID` | `add` and `move`: place the item after this item id |
| `--if-revision N` | `move` and `edit`: refuse with `stale_revision` unless the queue's revision is N |
| `--headless` | `add`: run the item without a pane |
| `--on-fail MODE` | `add` and `edit`: `stop` (pause the queue when the item fails, the default) or `continue` (go on to the next item once the run has failed with no retry left, if the checkout is as the item found it or the item has `--worktree`, which is how a workflow that commits can go on; see [below](#failure-pauses-the-queue-and-outlives-the-run)) |
| `--worktree` | `add`: run the item in a new worktree workspace, made when the item starts and kept afterwards; see [below](#an-item-with-its-own-worktree) |
| `--base REF` | `add --worktree`: the branch, tag or commit a new branch starts from (default: origin's default branch) |
| `--dedupe-key KEY` | `add`: adding the same key again changes nothing and says `unchanged` |
| `--ref REF` | `add workflow`: the ticket, pull request or branch to start from |
| `--prompt TEXT` | `add workflow`: the task text. `edit`: the new task text, which must not be blank |
| `--input K=V` | `add` and `edit`: a workflow input (repeatable) |
| `--needs SPEC` | `add workflow` and `add go`: SPEC is `ID`, `ID:completed` or `ID:merged`; start the item only after that queued or finished item has succeeded (`completed`, the default) or its commit is also on the default branch (`merged`); repeatable; not with `--from` or `--from-run`, whose list gives each task's needs |
| `--text` | `add go`: ARG is free text, not a ticket, pull request or branch |
| `--workflow ID` | `add go`: the workflow to run instead of the one config picks |
| `--from PATH` | `add`: queue the tasks of this [task list](#task-lists) file, all or none |
| `--from-run RUN` | `add`: queue the tasks of the task list a step of this workflow run wrote; see [below](#a-list-from-a-run) |
| `--retry-failed` | `add` with a task list: also queue again the tasks that ended without succeeding |
| `--dry-run` | `add` with a task list: check the list and print what would be queued; queue nothing |
| `--watch` | `list` and `active`: redraw every `--interval` seconds until Ctrl-C (not with `--json`) |
| `--interval SECONDS` | `list` and `active`, with `--watch`: seconds between redraws, above 0 (default 2) |
| `--max-runs N` | `enable`: pause the queue after N runs (a whole number from 1 up, at most 12 digits); see [below](#limits-on-runs-and-tokens) |
| `--max-tokens N` | `enable`: pause the queue once its runs have used N tokens, checked between runs (a whole number from 1 up, at most 12 digits); see [below](#limits-on-runs-and-tokens) |
| `--and-continue` | `cancel`: go on to the next item instead of pausing the queue |
| `--since DATE` | `history list`: finished at or after this date (`2026-01-31` or `2026-01-31T09:00:00Z`) |
| `--state STATE` | `history list`: only this outcome (`succeeded`, `failed`, `cancelled`, `skipped`, `interrupted`, `launch_failed`) |
| `--all` | `history clear`: remove every finished item |
| `--yes` | `history clear`: skip the question |
| `--json` | Print one JSON document |
| `-h`, `--help` | Show the help page; `workspace work-queue VERB --help` shows a verb's |

## Details

Each workspace has its own queue, kept in its state directory, with a log of finished items next to it. Items run one at a time. `add` puts an item at the end (or where `--top`, `--after-current`, `--before` or `--after` say; give at most one) and prints its id and position. A queue holds a limited number of items; past it `add` fails with `queue_full`. Adding a `--dedupe-key` again changes nothing.

### The queue is off until `enable`, then the agent daemon advances it

A queue is off until `work-queue enable`; `add` alone runs nothing. `disable` stops new starts; the running item keeps going and a pass still reads it.

A pass reads the running item and finishes or holds it, or starts the next one when the queue is on, not paused, and no workflow run is going in the workspace. The next one is the first queued item whose [needs](#items-that-need-others) are met. The workspace's [agent daemon](README.agentd.md) runs a pass for a queue with items: after a coding agent's turn ends in the workspace (once the `workflow advance` that turn started has exited, since a run usually finishes there), and on its scan (`agentd.poll_interval`) whenever the queue file or the run it waits on changed, or at least once a minute while an item is current or a queued one waits for a need. It starts each pass as its own `workspace work-queue advance --name WORKSPACE` process, so it does exactly what a person's `advance` does, and writes the pass's output to the daemon's log. `enable` and `add` start the daemon when none answers; one that can't be started is a warning on the row (`daemon_not_started`), never a failure. `list` and `status` say whether the daemon is up and warn (`daemon_not_running`) for an enabled queue whose daemon does not answer.

`work-queue advance` runs the same pass by hand, for when the daemon is down. `advance` works in the workspace's own checkout, which must be on a branch; only an item with `--worktree` runs elsewhere. Each thing the pass did prints as a sentence. The exit code is 1 when every row of the pass ended badly, 3 when only some did, and 0 otherwise. A row ends badly when a start failed (`launch_failed`), a claim was lost, an item was `interrupted`, or a run `failed` or was `cancelled` and the queue paused for it; a failed or cancelled run under `--on-fail continue` does not count, and neither does an item that is just held. For `cancel --and-continue` the `cancelled` row is not counted. The outcomes and reasons are in [README.json.md](README.json.md#work-queue).

### Limits on runs and tokens

`enable --max-runs N` and `enable --max-tokens N` limit what a queue spends before it waits for you. Give one or both; with both, the first one reached counts. Once the queue's runs have used that much, it pauses with the reason `queue_limit_reached` instead of starting the next item. This works the same for a project's own queue with `--project`.

- Only runs the queue starts after the limits were set are counted. The count is kept in the queue file, so a restart of the daemon or `history clear` does not change it.
- The check is between runs, so one run can go past `--max-tokens`.
- Agents that record no tokens are held only by `--max-runs`. Their attempts show as "with no recorded tokens" next to the figures.

What `enable` does to the limits:

| Queue before | `enable` with a limit flag | Plain `enable` |
|--------------|----------------------------|----------------|
| On | Replaces both limits and starts a new count | Keeps its limits and its count |
| On, paused at its limit | The same, and the queue goes on | Changes nothing: the queue stays paused, and the output gives the `enable` command to go on |
| Off | Turns the queue on with the new limits and a new count | Turns the queue on without limits; the output names the ones it removed |

Running `enable` again on a queue that is already on, without limit flags, keeps its limits and its count. Turning an off queue on without limit flags means no limits: any it had are removed. So after `disable`, give the limits again on `enable` to keep them.

Giving either flag replaces both limits: `enable --max-runs 5` on a queue that also had a token limit leaves it with the run limit only. A pause with another cause, such as a failed item, stays whatever the flags; `enable` then says to run `work-queue resume`.

`work-queue resume` does not lift a limit. On a queue paused at its limit it fails with `queue_limit_reached`, changes nothing, and gives the figures and the `enable` command to go on. `work-queue skip` with no held item names the same command there. While an off queue has limits, `add`, `advance` and, when the queue is not also paused, `list` give the `enable` command with its limit flags and say that without them the limits are removed.

`work-queue status` shows when the count started and what is used, such as `limits since 2026-12-14T09:00:00.000Z: 2 of 5 runs, 300000 of 900000 tokens`. Its `--json` rows carry the same figures as `limits`. They are read from the runs each time. `list` does not show them.

### A project's own queue dispatches work across its workspaces

`--project NAME` (or `--project` alone, for the project of the current workspace) reaches a queue that belongs to the whole project instead of one workspace: one document per project, kept next to the per-workspace ones in the state directory. `add --project` queues into it, `--target WS` pins the item to one member, and the default `target` is `any` — the pass picks. Every other verb but `history clear` takes the project queue the same way (`--project` excludes `--name`).

`work-queue advance --project` reconciles its current item through the same rules a workspace pass uses, then claims the first queued item whose target is `any` (or a named member) and whose [needs](#items-that-need-others) are met, and starts it in the first member, in project order, that it [may run in](#which-members-an-item-may-run-in) and that has no workflow run going, holds no lock the item's workflow needs, and whose agent daemon answers; none qualifies and the item stays queued, with the reason on the pass's row. A project row names the member an item landed in. Without `--project` nothing changes: a workspace's queue still runs its own items in its own checkout. An item added with `--worktree` is different in both: the member or workspace is only where its start is made from, and it runs in [a worktree of its own](#an-item-with-its-own-worktree). Every member's daemon starts the project's pass the way it starts its own — after a turn ends, and on its scan when what a pass reads changed — and the queue file's lock lets exactly one pass claim at a time; a person's `advance --project` is one more runner over the same pass.

#### Which members an item may run in

An item without `--worktree` runs in the member's own checkout, so a project's queue starts it only in a linked worktree that is on a branch of its own. It never starts in:

- the main checkout, whatever branch that is on;
- a member on the default branch, or on the branch the main checkout has;
- a member with no branch to work on: a detached HEAD, or a branch with no commit yet;
- a worktree this queue made for another item, unless `--target` names it;
- a member whose directory is gone.

`--target` does not change this, except for the worktree of another item. An item with `--worktree` only needs the directory to exist, and is started from the main checkout when that is free. In a project that is not a git repository only the last two points apply.

A pass looks past an item that no member may run, and starts the next one that can start. The item stays queued. Switching a member's branch or making a worktree workspace can make it startable, but neither starts a pass by itself: it waits for the next pass, which the end of a turn, a change to the queue or `work-queue advance --project NAME` starts.

`add --project` refuses an item without `--worktree` that no member may ever run, and queues nothing: every member (or the one `--target` names) is the main checkout, on the default branch, another item's worktree or gone. The code is `branch_not_allowed`, or `go_here_unavailable` for a `go` item, and the message names each member's reason. There are two ways out:

- make a worktree workspace with `workspace start BRANCH`, and name it with `--target` if you pinned the item;
- add the item with `--worktree`, which gives it a checkout of its own. When the directory of the `--target` is gone, no worktree can start from it either, so also name another target or none.

A member with no branch now may have one later, so it does not count as never. Neither does a member that is busy, locked or without a daemon. A `go` item without `--worktree` is always refused in a project that is not a git repository. A [task list](#task-lists) is refused the same way, also under `--dry-run`, when it would add a task that gets no worktree. Adding an item again with a `--dedupe-key` that is queued still answers `unchanged`.

An item can lose its members after it was added: a branch is switched, or a workspace is finished or killed. `work-queue list --project NAME` and `work-queue status --project NAME` then warn (`no_queue_member`) when the queue is enabled. The warning names each queued item, not on hold, that no member can take until you act, with the reason for each member: one of those above, or an agent daemon that does not answer. `add` gives the same warning for the item it just queued. A member that is only busy with a run or held by a lock takes the item later, so it is no reason to warn. `list --watch` does not give this warning, since it would run git for every frame.

An item that does have such a member, when each of them is busy with a run, held by a lock or without an agent daemon, ends the pass instead (`no_destination`), and the items behind it wait too. A run or a lock ends by itself. A stopped workspace does not start by itself: until someone launches it, or runs `workspace agentd --ensure` in it, an item pinned to it keeps the items behind it waiting. `work-queue hold ITEM --project NAME` puts such an item aside.

A pass reads the branches just before it takes the queue's lock. A branch switched between that and the start is not noticed. That is usually a moment, but up to a minute when the pass has to fetch for a need on `merged`.

A pass that cannot start anything says why: the queue is `disabled`, `paused`, `empty` or at its limit (`queue_limit_reached`), a workflow run is going (`run_going`), no member can take the item of a project's queue (`no_destination`), every queued item is on hold (`on_hold`), or every queued item it could start [waits for another](#items-that-need-others) (`need_waiting` or `need_failed`).

### Restarts and reboots

A daemon that stops while an item is `starting` or `active` starts nothing twice and skips nothing. The next pass looks a `starting` item's run up by its claim before anything else starts: a run that was made is adopted and read, and an item with none is `interrupted` or, with `--worktree`, [started again](#item-states). An `active` item is read again from its run, never started again. A run that is still going keeps the queue waiting even when its pane is gone (after a reboot, say): the queue does not start the next item, and [`workflow recover`](README.workflow.md) brings the run back. A run that was ended as `failed` stays ended.

### Item states

An item is `queued`, `starting`, `active` or `held`. At most one item is not `queued`, and it comes first. A finished item leaves the queue for history with an outcome: `succeeded`, `failed`, `cancelled`, `skipped`, `interrupted` or `launch_failed`. History is kept for 365 days.

- `starting`: a pass has claimed the item and is starting its run. The claim names the process that holds it. While that process is alive, another pass says the start is in progress and does nothing; run `advance` again once it lands. `rm`, `move`, `edit`, `hold`, `release`, `skip` and `cancel` refuse a starting item with `item_starting`.
- `interrupted`: a pass found a `starting` item whose process had died and no run carrying its claim. The item goes to history as `interrupted` and the queue pauses with that reason, since it is not known whether the start did anything. If the run did get made, the pass adopts it and the item goes on as `active`. An item with `--worktree` goes back to `queued` in its place instead, and starts again in the same worktree once the queue is on, not paused and not blocked. It gets 3 starts; when the third is interrupted too, it ends `interrupted`. Stopping a hand-run `advance` with Ctrl-C during a start counts as an interruption too, so run `work-queue disable` as well if the item should not start again.
- `active`: the item's run is going. When the run completes the item finishes `succeeded`; when it fails or is cancelled the item finishes with that outcome.
- `on_hold`: not a state of its own. A queued item that a person put on hold with `work-queue hold` keeps `state: "queued"` and its place, and a pass passes it over and starts the next item that can run. `list` and `show` print its state as `on_hold`, its `reason` is `on_hold` whatever its needs say, and `status` counts it as `3 queued (1 on hold)`. An item that needs it waits for it. `work-queue release ITEM` takes it off hold, and it runs in its old place. Holding an item that is on hold, or releasing one that is not, says `unchanged`. Only a queued item can be put on hold or released; `starting`, `active` and `held` items refuse with `item_starting` or `item_active`. A pass that finds every queued item on hold starts nothing and says so, with the `release` command.
- `held`: the item waits on a person, and `reason` says for what. A held item moves on when its run does, or when you `work-queue skip` it. Which holds pause the queue is under [Holds](#holds-and-pauses).

### Editing an item that has not started

`work-queue edit ITEM` changes a queued item, one on hold too, before its run starts. Give at least one of `--prompt`, `--input` and `--on-fail`; `--if-revision N` refuses with `stale_revision` unless the queue is at that revision. `--input K=V` sets that input and keeps the others. `--prompt` is a `workflow` item's prompt and the text of a `go` item that is text: one added with `--text`, or whose argument is a sentence (`add go "Fix the login page"`). The new text of a `go` item must be a sentence too, since `go` reads a single word as a ticket, pull request or branch. A `workflow` item's `task` input, when it has one, is used in place of its prompt, as after `add`; `edit --prompt` without `--input task=TEXT` then warns (`task_input_kept`). The checks are those of `add`; the workflow is not looked up. Id, place, needs, target, hold and source stay, and an edit that changes nothing says `unchanged`.

A `go` item whose argument is a single word names a ref, so another text would be a different item: `edit --prompt` refuses it with `item_not_editable` (`details.reason` is `ref`); remove the item and add it again. A `go` item that already has a checkout, put back after an interrupted start, had its ref and workflow chosen from the old text, so it refuses `--prompt` too (`details.reason` is `checkout`); its `--input` and `--on-fail` still change. A `workflow` item with a checkout takes `--prompt`, since its start reads the prompt again; its branch keeps its old name.

A `go` item added with `--worktree` and no `--text` may name a ticket or pull request in its sentence. `go` reads the sentence when the item starts, not when it is added, so the new sentence is read the same way: a ref in it decides the branch, and one that is no longer in it does not. An item of a task list keeps its `source`, so `add --from --retry-failed` later queues the list's text, not the edit. A running, starting or held item refuses with `item_active` or `item_starting`; `held` there means its run waits for a person, which is not `on_hold`.

### Failure pauses the queue and outlives the run

When an item fails or is cancelled, the queue pauses with that reason, unless the item was added with `--on-fail continue`. The pause is kept in the queue file, not in the run: it stays until `work-queue resume` (a pause at a [limit](#limits-on-runs-and-tokens) stays until `work-queue enable`), even after the run has ended and its item is in history, and even after what caused it has cleared. `resume` clears only the pause. A held item stays held; use `skip` for that.

#### `--on-fail continue`

A run that failed on a verdict and has no retry left (a check that ran and failed, an unmet `require:` proof, or a failure the agent reported; its retries are used up, or the failed step has no step to go back to, such as the first one) waits for a person, and under `stop` the item is held and the queue pauses. Under `continue` the pass ends the run as `failed` and goes on, but only when the checkout is as the item found it: the branch the item started on is checked out, HEAD is the commit the run began at, no merge, rebase or similar is unfinished, and nothing is changed or untracked. Then the item finishes `failed` (its `error` names the step and cause), the queue does not pause, and the same pass starts the next item that can start. An item that needs the failed one [stays queued](#when-a-need-fails). Items share one branch, so the next one would otherwise run on top of what the failed one left.

An item added with `--worktree` skips the checkout check: its commits and changes stay in its own worktree, and the next item starts. Use it for a workflow that commits as it goes. The stops under [Holds and pauses](#holds-and-pauses) still hold it.

An ended run can't be resumed. Read it with `workflow status RUN`, `workflow attempts RUN` and `workflow trace RUN`.

A step the agent reported as failed counts even while its background tasks still run, so a late write from one may land in the checkout after the check passed, and the next item's run starts on top of it. A `skip` that lands in the moment a pass is ending the run still ends the run. Work that a failed task stashed does not hold the queue.

#### `failed_work_on_branch`

When the checkout is not as the item found it, the item is held as `failed_work_on_branch` and the queue pauses. The checkout is in the way when another branch is checked out, there are commits since the run began or HEAD moved, a merge, rebase, cherry-pick, revert or bisect is unfinished, or any file is changed or untracked (a submodule change counts as changed). Git that can't be read, or a start that was never recorded, hold too: an item that was already running when this was added has no recorded branch, so it holds here, and its ways out are to resume the run or skip it. A workflow that commits as it goes will usually hold here, unless the item has `--worktree`. The run stays `waiting`; nothing is reset, stashed or deleted. `show` and `active` say what is in the way.

To go on:

- Fix the work in the run: `workspace workflow resume RUN`. The queue stays paused until `work-queue resume`.
- Put the checkout back (branch, commits, changes). The item's `detail` then says `cleared`. Run `workspace work-queue resume --name WORKSPACE` (or `--project NAME` for a project queue); the next pass ends the run and goes on. While the queue is paused over this item no pass ends the run, since you may be about to resume it.
- Give up on the item. A workspace queue: `workspace work-queue skip --name WORKSPACE`, then `workspace workflow cancel RUN`. A project queue: `workspace work-queue skip --project NAME`, then `workspace workflow cancel RUN`.

#### Holds and pauses

These stops hold the item and pause the queue whatever `--on-fail` says, because a person can still act on them: a failure the workflow itself leaves to a person (the failed step says `on_fail: stop`, as the steps of `investigate` and the `fix` of `pr-feedback` do, or an `except:` names the failure), a check or proof that could not run or decide, a spent token budget, a timed-out run or step, a question to answer (`waiting_agent_input`), a permission prompt, spent review rounds, an unfinished turn, a gone pane, a stall or an idle step. Their codes are `held` in [README.json.md](README.json.md#work-queue).

These hold without pausing the queue: a gate (on one step of a parallel group too), a parked run, and a person's `workflow pause`. A stop on another step of the same group pauses it.

An open `workspace ask` neither holds the item nor hides a stop. Some holds wait for the sweep to decide: a gone pane holds once the sweep has recorded it with no restart to come, which can take about five minutes; an idle step holds after its stall limit plus 10 minutes; an automatic retry that is due but can't happen holds after 10 minutes. Time the machine was asleep or the run was paused does not count.

`work-queue cancel` cancels the workflow run of the item given, or with no ITEM the one that is `starting`, `active` or `held`, records it as `cancelled` and pauses the queue. A run that has already ended is left alone and only the item is recorded. With `--and-continue` it does not pause and clears any pause already set, and one pass starts the next item (this needs a checkout on a branch, as `advance` does, and refuses without one before it cancels anything; `cancel` alone also works when the checkout is gone or its HEAD is detached). A queued item, or no current item, is `item_not_active`: remove a queued item with `work-queue rm`. A `starting` item is `item_starting`; retry once its start has landed.

`rm` takes several items at once and removes all of them or none; a name that matches no item, or two, removes nothing. `rm`, `move`, `edit`, `hold` and `release` refuse a `starting` item with `item_starting` and an active or held one with `item_active`.

### When the workspace is gone

Items of a workspace that is gone can never start. So [`kill`](README.kill.md#work-queue-items) refuses with `queued_work` while the workspace's queue holds items that would be stranded, or a project's queue holds one pinned to the workspace with `--target`. `kill --force` ends them: queued items are `cancelled` with reason `workspace_gone`, and one whose run is going in another workspace is `skipped` with the same reason, its run left going. An item another process is starting right now refuses with `item_starting`, also with `--force`. The whole table is on [`kill`](README.kill.md#work-queue-items)'s page. [`finish`](README.finish.md#work-queue-items) refuses the same way, before it opens a pull request, and `finish --force` ends the items too. [`projects kill`](README.projects.md#kill) removes nothing while any worktree of the project has such items; its `--force` ends them without discarding unsaved work, and an item being started is never overridden. An item of a project's queue that needs one ended this way is then `need_failed`.

[`prune`](README.prune.md#work-queue-items) skips a workspace that has such items and removes the others, and `prune --force` ends them. It ends no workflow run, so an item whose run is going in the workspace itself stands in the way too, and with `--force` it is `skipped` and the run is named, not ended. An item whose run has ended is recorded as it ended.

Ended items stay in the queue's history, but `work-queue history list --name WS` answers `unknown_workspace` once the workspace is gone, so the CLI cannot list its own history; it is the file `work-queue-history.jsonl` in the workspace's state directory (`$XDG_STATE_HOME/workspace/WS/`, by default `~/.local/state/workspace/WS/`). A project's queue still shows its items, ended ones included, with `work-queue history list --project NAME`.

A workspace that was deleted by hand leaves its queue as it was. Close it with [`workspace cleanup --leftovers`](README.cleanup.md#leftovers-of-gone-workspaces), which does not look at project queues. Each item goes to the history as `cancelled` with reason `workspace_gone`, whatever its state was. If the queue was paused, the pause is lifted too. A workspace whose item another process is starting is skipped.

### What `skip` does to a run that is still going

`skip` finishes the held item as `skipped`, clears the pause and never touches its run. A run still going in the queue's workspace blocks the next start (a pass refuses with `run_going`); one in an item's own worktree does not. On a project's own queue (`--project`) a run that still goes keeps its workspace busy until it ends; another member may take the next item. While the run goes, the `skip` row carries a warning and a `workflow cancel RUN` next action; run that to end the run. `skip` without a held item fails with `item_not_held`.

### `go` items need a linked worktree workspace

A `go` item runs `workspace go --here` in the workspace's checkout. `add go` refuses with `go_here_unavailable` where that cannot run in place: a main checkout, a worktree with no workspace of its own, a detached HEAD, or the default branch. Add the item from a linked worktree workspace. For a project's queue the members are judged instead: [which members an item may run in](#which-members-an-item-may-run-in). If a run is already going when the pass reaches the item, `go` takes its task route instead of starting a run, so nothing is started and the item is `launch_failed` with `run_going`.

None of this applies with `--worktree`, which runs nothing in place: `add go ARG --worktree` works from the main checkout too.

### A `workflow` item without `--ref` runs in place

`add workflow ID` with no `--ref` and no `--worktree` starts the run in the workspace's checkout, on its current branch. The task comes from `--prompt` (when the workflow declares a `task` input), and the `task` and `pr` inputs are filled from the branch as `workflow start --here` fills them. With `--ref`, it starts as `workflow start --here` with that ref does: also in this checkout, which must be the one for the ref's branch. The run is never typed into the pane that runs the pass.

### The inputs are checked when the item is queued

`add workflow` and `edit` check the item's inputs against the workflow's definition before they write anything: a missing required input, an input name the workflow does not declare, a value that misses its `pattern:`, or a `--prompt` on a workflow that declares no `task` input are each refused, naming the input and the fix, and nothing is queued or changed. A prompt counts as the `task` input, and an item with `--ref` skips the missing-required rule, since the ref seeds the inputs at start — an unknown name or a bad pattern is still refused. A workflow that is not installed is only warned about (`Warning: could not check the inputs of workflow 'ID': ...`) and the item queues as before, to fail at start. Items added with `--project` are not checked.

### An item with its own worktree

`add --worktree` runs an item in a new worktree workspace instead of the queue's checkout, so it does not start on top of what earlier items left. `add` makes nothing. The pass that starts the item fetches `origin`, makes the worktree and starts the run there. The workspace opens in a window as [`launch`](README.launch.md#headless) decides; `--headless` on the item keeps it in the background. Items still run one at a time, and a run going in the queue's own workspace still blocks the start.

**The branch.** With a ref, or one that `go` reads out of its ARG, the run works on that ref's branch, as `workflow start REF` does. Otherwise the branch is named from the text (the workflow's id when there is none) and the item's id, such as `add-audit-log-3fa9c1d2`.

**The base.** A new branch starts from origin's default branch, or from the local one when there is no `origin`. `--base REF` names another branch, tag or commit, and a local one wins: `--base main` is your local `main`, `--base origin/main` is origin's. A ref's branch that already exists is used as it is, whatever the base. To start only once another item's work is on the default branch, see [Waiting for a merge](#waiting-for-a-merge).

**A start that is refused** ends the item as `launch_failed` and pauses the queue, under `--on-fail continue` too. `work-queue history show ITEM` gives the message. These are the ones to expect:

- The fetch failed (`fetch_failed`), or `--base` names nothing git can find (`unknown_base`).
- The ref's branch already has a worktree (`branch_exists`). Queueing a ref a second time does this while the first item's worktree is kept. Finish or kill that workspace, then add the item again.
- The ref is a pull request and its local `pr-N` branch has no worktree, which an interrupted start can leave behind. Delete or rename the branch.
- The worktree is locked (`branch_exists`), because `git worktree add` was killed while making it. The message has the command that removes it.
- The branch is the default branch or the main checkout's (`branch_not_allowed`).

**The worktree stays** when the item ends, with its branch and its agent session, and so does one a failed start had made. The output says where it is. Remove it with `workspace finish` or `workspace kill`, or with `workspace prune` once its pull request is merged or closed. Making a worktree also adds `.worktrees` to the main checkout's `.gitignore` when that file exists without it, which leaves an uncommitted change there.

In a project's queue, the member that is picked or named by `--target` is only where the start is made from. An item without `--worktree` is never put in a worktree this queue made for another item, unless `--target` names it ([all the rules](#which-members-an-item-may-run-in)). The queue knows those worktrees from its items and its history, so one is an ordinary member again once its item's history is gone, after 365 days. It does not know the ones a member's own queue made.

The run's turns end in another workspace, so a workspace's queue starts the next item on its daemon's next scan, not right after the turn.

### Items that need others

An item can name other items of its queue that it needs. A pass starts the first queued item whose needs are met and passes over the ones that still wait, so a waiting item holds nothing back behind it. Items without needs start in queue order.

#### Declaring a need

```sh
workspace work-queue add workflow rpiv --prompt "Add the CSV writer"      # prints its id, say a1b2c3d4
workspace work-queue add workflow rpiv --prompt "Add the export button" --needs a1b2
workspace work-queue add workflow rpiv --prompt "Document the export" --worktree --needs a1b2:merged
```

`--needs` takes the id, or a unique start of one, of a queued or finished item of the same queue. A workspace's queue and its project's are two queues. Repeat the flag for more needs; the item waits for all of them. In a [task list](#task-lists), a task's `needs` names other tasks of the list, as `"T1"` or as `{"task": "T1", "until": "merged"}`.

An item keeps the needs it was added with. To change them, remove the item and add it again; `move` changes only its place, and `edit` only its text, inputs and `--on-fail`. An `add` that would make items wait for each other is refused with `queue_needs_cycle`.

Items queued by an older version (`work_queue` 7 or lower in `workspace capabilities`) have no needs, even those from a task list with `needs`. They start in queue order. To make them wait, `rm` them and add the list again.

#### What meets a need

| `until` | The need is met once |
|---------|----------------------|
| `completed` (the default) | the needed item has finished as `succeeded` |
| `merged` | it has finished as `succeeded` and its run's final commit is on the default branch |

Only `succeeded` counts. An item you `skip` or `cancel` does not meet a need, even when its work is good.

#### When a need fails

A queued item reads `need_failed` when an item it needs:

- finished as `failed`, `cancelled`, `skipped`, `interrupted` or `launch_failed`
- was taken out with `rm`
- is gone from the history, through `history clear` or after 365 days
- succeeded with no commit recorded, for a `merged` need: it finished before `work-queue` recorded commits, or its checkout could not be read

The item stays queued and does not start until you act. It does not pause the queue, and the items after it go on. (The needed item's own failure still pauses the queue, unless that item has `--on-fail continue`.) This is new for task lists: under `--on-fail continue` a task used to start even when one it needs had failed.

Only the items that need the failed one directly read `need_failed`. When A failed, B needs A and C needs B, C reads `need_waiting`, on B.

What to do depends on where the needed item came from:

- **A task list.** Add the list again with `--retry-failed`. The failed task gets a new item, and the tasks that need it wait for that one. An item added with `--needs` on a task's item follows the retry too.
- **Added by hand.** Queueing it again gives it a new id, and the waiting item still names the old one. Remove the waiting item and add it again with `--needs` and the new id.
- **No longer needed**, say because you did the work yourself. Remove the waiting item and add it again without the need. For a task, `rm` its item, take the need out of the list's file and add the file with `--from`.

To remove an item from a project's queue, give `rm` the queue: `work-queue rm ITEM --project NAME`. `move`, `edit`, `hold`, `release`, `skip`, `cancel`, `show` and `active` take the project's queue the same way, and the actions they print then name `--project NAME`. `cancel --project` resolves no checkout; with `--and-continue` it runs one project pass.

`rm` warns when it removes an item that others need and names them (`needed_item_removed`). `add --needs` warns when a need has already failed (`need_failed`). Both still do what you asked.

#### Waiting for a merge

Use `merged` when an item must start from the needed item's work and that work gets there through the default branch. An item with `--worktree` is the usual case: its new branch starts from origin's default branch, and a need that is only `completed` does not put the work there. The other way is `--base` with the needed item's branch, which needs no merge. Items that run in the same checkout, one after another, find the earlier work there already.

A pass looks for the merge only when it could start something: no item is running and the queue is on and not paused. It looks in the checkout's own copy of the default branch first, and fetches that branch from `origin` when the commit is not there. Without an `origin` it looks at the local `main` or `master`. While an item waits, the agent daemon starts a pass about once a minute, so expect a minute or so between the merge and the start. A queue fetches at most once in 30 seconds; a pass inside that time goes by the last fetch, so a later item that is ready may start first. The needed item's branch and worktree may be gone by then. A merge that a pass has seen stays met.

These limits are worth knowing before you choose `merged`:

- **A squash or rebase merge never counts.** It puts new commits on the default branch, and the pass looks for the one the run made. The item goes on waiting, and `list` names the commit. Remove the item and add it again with a need on `completed`, or without one.
- **Commits made after the run ended are not seen.** The final commit is the one checked out when the run's last step ended. If you push fixes to the branch later, the item can start once the run's own commit is merged, with or without them.
- **A run that committed nothing** is judged by the commit it ended on. That one may be on the default branch already, and then the need is met at once.

When the fetch fails, the item keeps waiting and `work-queue advance` says why (`problem` in its JSON). A queue fetches at most once in 30 seconds, so a pass right after a failed one does not try again and gives no reason. If origin renamed its default branch, the message names the fix to run in the checkout: `git remote set-head origin --auto`.

#### Why an item waits

`list` prints a line below its table for each item that waits, and `show ITEM` prints the same line:

```text
b2c3d4e5: it needs a1b2c3d4 (Add the writer) to succeed; it is active
c3d4e5f6: it needs a1b2c3d4 (Add the writer) on the default branch; commit 1a2b3c4d is not there yet
```

For a need that failed, the line says how it failed and what helps. `advance` says the same of the first waiting item when nothing could start. [`graph`](#reading-the-queue) draws every item with its needs, and [`workspace work`](README.work.md#queue-items-with-needs) names what each waiting item of a workspace's queue is blocked by; it does not list a project's queue, so use `list --project` or `graph --project` there.

`list`, `show`, `graph` and `work` run no git. A merge reads as not there yet until a pass has seen it. When the history can't be read, `list` and `show` leave out the lines that depend on it. The fields for a script are `reason` and `blocked_by`, in [README.json.md](README.json.md#work-queue).

### Task lists

A task list is a JSON file of tasks to queue together. `add --from PATH` reads one you name; `add --from-run RUN` reads the `tasks.json` a step of a workflow run wrote. Either way the queue gets one `workflow` item per task, all of them or none:

```json
{
  "schema_version": 1,
  "id": "export-csv",
  "workflow": "rpiv",
  "tasks": [
    {
      "id": "T1",
      "title": "Write rows as CSV",
      "text": "Add a CSV writer for report rows. Quote fields as RFC 4180 says.",
      "size": "S"
    },
    {
      "id": "T2",
      "title": "Add the export button",
      "text": "Add an Export button to the report page that downloads the CSV.",
      "size": "M",
      "needs": ["T1", "T3"]
    },
    {
      "id": "T3",
      "title": "Fix the date column",
      "text": "Report dates are shown in UTC. Show them in the account's time zone.",
      "workflow": "bugfix",
      "inputs": {"spec": "docs/report-dates.md"}
    }
  ]
}
```

These are queued as T1, T3, T2: list order, except that a task comes after the ones it needs. T2 then starts only once T1 and T3 have succeeded.

The keys of the list:

| Key | Required | Rule |
|-----|----------|------|
| `schema_version` | yes | `1` |
| `id` | yes | 1 to 64 letters, digits, `.`, `_` and `-`, starting with a letter or digit. With a task's `id` it is how the queue knows the task again, so give each list its own |
| `workflow` | no | The workflow of every task that names none |
| `worktree` | no | `true` or `false` (default `false`): whether every task that says nothing runs in a worktree of its own. `work-queue add --worktree` makes every task one whatever this says |
| `tasks` | yes | 1 to 500 tasks |

The keys of a task:

| Key | Required | Rule |
|-----|----------|------|
| `id` | yes | As the list's `id`, and used once in the list |
| `text` | yes | What the run works on: it becomes the workflow's `task` input, so the workflow must declare one |
| `workflow` | unless the list has one | A workflow id, looked up from the queue's checkout (for a project's queue, from the `--target` member's, else the project's first member's) |
| `inputs` | no | An object of the workflow's other inputs, each value a string. Every required input must be here, also one that `--here` could fill from the branch |
| `worktree` | no | `true` or `false`, in place of the list's: whether this task runs in a worktree of its own. `--worktree` still makes it one when this is `false`. Only `true` or `false` is taken |
| `needs` | no | An array of the tasks in this list that this one [waits for](#items-that-need-others). Each is a task's id (`"T1"`) or an object such as `{"task": "T1", "until": "merged"}`, where `until` is `completed` (the default, and what the id alone means) or `merged`. One task given with both, any other key, and a cycle are refused |
| `title` | no | A short name, shown by `add` and `show` |
| `size` | no | `S`, `M` or `L`, shown by `show`. It changes nothing about the run |

Any other key is refused, and so are a file over 1 MiB and text that is not UTF-8. The whole list is checked first. When something is wrong, `add` prints every problem with the task it is in, queues nothing and exits 1 (`invalid_task_list`). `--dry-run` makes the same check, prints what `add` would do and queues nothing.

`--headless`, `--on-fail`, `--worktree`, `--base` and, with `--project`, `--target` apply to every task. The answer of `add`, dry run or not, does not say which tasks get a worktree; `show` and `list --json` do once they are queued. `--retry-failed` and `--dry-run` work only with a list. The position flags and the flags that say what one item runs (`--prompt`, `--input` and so on) are refused with one. New tasks go to the end of the queue, but before a queued task of the list that needs them; move one afterwards with `work-queue move`. As with any item, they wait until the queue is on (`work-queue enable`).

#### Adding the same list again

`add` answers for each task, and only queues the ones the queue doesn't know:

| The task | Answer |
|----------|--------|
| is new to this queue | queued (`added`, or `would_add` in a dry run) |
| is in the queue | left alone (`unchanged`) |
| succeeded | left alone (`unchanged`) |
| ended any other way (`failed`, `cancelled`, `skipped`, `interrupted` or `launch_failed`) | not queued (`not_queued`), with the command that queues it again: the same `add` with `--retry-failed` |

- The queue knows a task by the ids of the list and the task, not by its text. To run a task whose text you changed after it was queued or succeeded, give it a new id.
- Tasks already queued are not moved and keep the needs they were added with, even when you changed their `needs` in the file or gave them a new task to need. To give a queued task its new needs, `rm` its item and add the list again.
- A new task stores its needs as the file gives them, also when one of them is `not_queued`. It is queued, reads `need_failed` and the answer names the need.
- A task taken out with `work-queue rm` before it ever ended, or whose history is gone (`history clear`, or the 365-day limit), is new to the queue, so the next `add` queues it again.
- Each queue has its own history. The same list added to another workspace's queue, or to the project's, is queued there too.
- The `work-queue add` that `history show --json` offers queues the text as a plain item, outside its list. Use `--retry-failed` to run a task again as part of the list.

#### A list from a run

`add --from-run RUN` works for a run that is going or has ended, also after its worktree is gone. It takes the list from the step whose `produces` names a `tasks.json` (the shipped [`explore-to-queue`](README.workflow.md#the-explore-to-queue-preset) has one; so can a workflow of your own), and reads the copy workspace kept when that step's checks passed, before any review or gate of the step.

The run must still stand by the list. Otherwise `add` queues nothing and fails with `task_list_unavailable` and one of these reasons:

| Reason | What happened | What to do |
|--------|---------------|------------|
| `none` | No step that ran produces a `tasks.json` | Queue a file with `--from` |
| `ambiguous` | More than one `tasks.json` | Queue the one you want with `--from` |
| `step_not_passed` | The step is still at work, or failed | Wait for it, or `workflow resume RUN` |
| `gate_waiting` | The step's gate is not approved | Run the `workflow approve` command the message gives |
| `gate_rejected` | The list was rejected at the step's gate | Let the step write a new one |
| `run_not_past_step` | The run is at the step or a parallel one, or was sent back to or before it | Wait until it is past the step |
| `earlier_step_ran_again` | The list was made from work that has since been redone | Let the step run again |
| `later_step_failed` | A step after it failed, or was rejected at its gate, and has not passed since | Read why, then let the run go on |
| `attempt_overridden` | A person accepted the step's guard stop, and may have corrected the list after it was copied | Queue the file, or the copy, with `--from` |
| `checkout_differs` | The file in the checkout is not the one copied | Compare the two and queue the right one with `--from` |
| `too_large` | The list is over 1 MiB | Split it and queue the parts with `--from` |
| `not_copied`, `missing`, `changed`, `invalid_name`, `no_evidence_directory` | The copy can't be used | Queue the file in the checkout with `--from`, if it is still there |

When there is a good copy, the message names it (`details.copy`). If you have read it and want it whatever the reason, queue it with `--from`. A gate that can still be approved is the exception: the message then says how to approve it.

A list that is taken can still come with warnings, each with a [code](README.json.md#error-codes). Read them before you enable the queue:

- `run_not_completed`: later steps have not finished, so one may still turn the list down, or never checked it.
- `failed_step_passed_over`, `gate_passed_over`, `unanswered_step_passed_over`: the run went on past a step that failed, was not approved or gave no final answer.
- `copy_not_compared`: the step was reviewed more than once and its file is gone, so the list may have been edited between reviews.

**Don't edit a list at its gate.** The copy was made before the gate opened, so your edit is not in it. While the checkout is there, `add` notices (`checkout_differs`). Once it is gone, no edit made after the copy can be noticed, whoever made it, and the older list is queued. Reject the gate instead, with a note that says what to change: `workspace workflow reject RUN --note "..."`.

### Values and flags per kind

- `--on-fail` is `stop` (the default) or `continue`; anything else is a usage error. `--input` needs `KEY=VALUE`, and the value may hold `=`. `--if-revision` needs a whole number.
- `--base` needs the `--worktree` flag, also with a task list whose file says `"worktree": true`.
- `--ref` and `--prompt` belong to `add workflow`; `--text` and `--workflow` belong to `add go`. The other kind refuses them. `--input`, `--headless`, `--on-fail`, `--worktree`, `--base`, `--dedupe-key` and the position flags work for both.
- `add go` needs an ARG: a ticket, pull request or branch, or with `--text` the text itself. `add workflow` needs a workflow ID.

### Reading the queue

`list` prints one row per item (position, id, state, kind, what it runs, headless and age, plus a TASK column of `LIST/TASK` when an item came from a [task list](#task-lists)) and a footer: on, off or paused, and why. `show` prints one item: a line with its id, state, kind and what it runs, a line with its position, whether it is headless, its `on_fail` and when it was added, and, where set, one line each for its task (with its title, size and where its list came from), worktree (workspace, branch and path, once its start has chosen them), run id, reason, what is in the way (read from the held item's detail: the commits, changed paths, branch or moved HEAD, or the step of a gate with its `workflow approve RUN --step STEP`), log path and error. `active`, `status`, `list` and the sentence `advance` prints say the same about a held item. The JSON rows are in [JSON](README.json.md). A finished item is in `history show`. `active` prints the item that is starting, active or held and what it waits on, or `Nothing is active`. `status` prints one line per queue: on, off or paused, the active item and how many are queued (`3 queued (1 on hold)` when some are on hold). With `--project`, `status` reads every workspace's queue of the project plus the project's own, and `history show` finds the item in the project's history when no workspace's has it.

`list` and `show` also say what a queued item waits for; see [Why an item waits](#why-an-item-waits).

`move` takes exactly one of `--before`, `--after`, `--top` and `--bottom`. The running item cannot move (`item_active`), and moving an item to where it is says `unchanged`. `--if-revision N` guards against someone else changing the queue: it fails with `stale_revision` unless the queue is at revision N. `list --json` gives the revision.

`history list` shows finished items oldest first; `history show` prints one with its spec, and its next action is the `work-queue add` that queues it again as `add` takes it now. That command leaves out `--target` when the workspace is no longer a member of the project or its directory is gone, and a `--needs` whose item is in neither the queue nor its history. A need of a task from a list names the task's retry when there is one. It has `--worktree` when the item can't run in a checkout that is there any more: a project item with no member left that may run it, or a `go` item where `go` can't run in place. Under `--json` its `why` says what differs from the item and why. There is no such command when a worktree can't help either. When the queue file can't be read and the command depends on it, the entry still shows, with a warning (`add_again_unavailable`) in place of the command. `history clear` takes exactly one of `--before DATE` and `--all`, asks first unless `--yes`, and under `--json`, `--no-input` or without a terminal fails with `confirmation_required` instead of asking.

`graph [--name WS | --project [NAME]]` draws the queue in order, with a line under each item for each need. An item that others need and that has finished or is gone comes first, once, marked `✓` or `✗`. A queued item that waits for a need is `◆` `need_waiting`, or `need_failed` when the need ended without succeeding. A `merged` need says it must be on the default branch, with the short commit while it is not; `graph` does no git check, so a commit not recorded as met reads as not there yet. When the history can't be read, only the needs that depend on it show as `unknown`. `--json` gives `nodes` and `edges` (see [README.json.md](README.json.md#work-queue)).

### Watching a queue

`list --watch` and `active --watch` keep the table on screen, so you need not rerun the verb. They redraw every `--interval` seconds (default 2) until you press Ctrl-C, which ends with exit 0. On a terminal each frame replaces the last in place. When the output is not a terminal, a frame is appended only when it changed, with no escape codes. A warning, such as `daemon_not_running`, shows inside the frame and not on the error stream, so it does not repeat on every redraw. `--watch` is refused with `--json`, because a redrawn screen is not a document. `--interval` must be above 0 and needs `--watch`.

Other ways to follow a queue:

- `workspace work-queue list` (`wq list`): the items and whether the queue is on, off or paused.
- `workspace workflow status`: the run the active item waits on.
- `workspace events --follow --types work_queue_item_started,work_queue_item_finished,work_queue_item_held,work_queue_paused,work_queue_resumed --name WS`: one line per transition as it happens: an item started (with its run id), finished (with its outcome), held for a person, and the queue paused or resumed. Each is written once, whichever pass made it. The fields are in [events](README.events.md#work-queue-lines).
- `workspace daemon watch`: the workspace's workflow decision lines and its runs' events, for what the active item's run is doing.
- `workspace work-queue history list` (`wq history list`): the finished items and their outcomes.

### Who acted

Each act on the queue records who did it. `actor` is `agent` when a coding agent is among the processes above the command, else `person`; `via` is the agent's `{kind, pane, session}` and `null` for a person. When the caller cannot be told, `actor` is `person` and `via` is `null`. A command the daemon started, such as a pass that starts an item, reads as `person`.

- `add` stores `added_by` (the actor) and, for an agent, `added_via` on the item.
- `hold`, `release` and `edit` store `held_by`, `released_by` and `edited_by` on the item, each `{actor, via, at}`. `release` removes `held_by`.
- `skip` and `cancel` write `actor` and `via` on the item's history entry, as do the entries that `kill`, `prune` and `cleanup --leftovers` write when they end the items of a gone workspace. An item a run ended by itself has neither key.

Items and entries written before this have none of these keys.

### JSON output

See [README.json.md](README.json.md#work-queue). Action verbs (`add`, `rm`, `move`, `edit`, `hold`, `release`, `cancel`, `enable`, `disable`, `resume`, `skip`, `advance`, `history clear`) print an action document; the reading verbs print a document with their payload under `queues`, `item`, `entries` or `entry`.

## Examples

```sh
# Two workflow items: run the first to its gate, approve it, then the second
workspace work-queue add workflow rpiv --prompt "Add SSO login"
workspace work-queue add workflow rpiv --prompt "Add audit log"
workspace work-queue enable       # the agent daemon starts the first item
                                  # or, to pause after five runs: enable --max-runs 5
# ...once the run reaches its gate the daemon holds the item there:
workspace work-queue active        # shows the run id and the next action, `workflow approve RUN`
workspace workflow approve RUN     # RUN is the id `active` printed; see docs/README.workflow.md
# ...once the run completes the daemon records it `succeeded` and starts the second item

# With the agent daemon down: run the passes by hand
workspace work-queue status        # says `daemon down`
workspace work-queue advance

# Queue a ticket and run it before the others
workspace work-queue add go PROJ-42 --top

# A failure of this item does not pause the queue
workspace work-queue add go --text "Fix the flaky login spec" --on-fail continue

# Run the item in a worktree of its own, and go on past a failure whatever it left there
workspace work-queue add workflow rpiv --prompt "Add audit log" --worktree --on-fail continue

# Start the second item only once the first has succeeded (a1b2 is the first one's id)
workspace work-queue add workflow rpiv --prompt "Add the CSV writer"
workspace work-queue add workflow rpiv --prompt "Add the export button" --needs a1b2
workspace work-queue graph

# Queue a task list: check it, then add it
workspace work-queue add --from tasks.json --dry-run
workspace work-queue add --from tasks.json

# Queue the tasks a workflow run planned, and later the ones that failed
workspace work-queue add --from-run wr_261120120000abcd
workspace work-queue add --from-run wr_261120120000abcd --retry-failed

# See where the queue stands, then the item it waits on
workspace work-queue list
workspace work-queue active

# Give up on a held item; the daemon starts the next one
workspace work-queue skip

# After a failure: look at it, then let the queue go on
workspace work-queue history list --state failed --since 2026-01-01
workspace work-queue resume

# For a script: move an item only if nobody changed the queue since revision 12
workspace work-queue move 3fa9 --bottom --if-revision 12 --json

# Change the text and one input of an item that has not started
workspace work-queue edit 3fa9 --prompt "Fix the login page" --input depth=deep

# One line per workspace of the project
workspace wq status --project

# A project queue: review in one workspace, comments in another, the pass picks
workspace work-queue add workflow rpiv --project workspace --prompt "Rework the review gate" --target any
workspace work-queue enable --project workspace
workspace work-queue advance --project workspace
```

The first block is a walkthrough. Each step after `enable` happens when the daemon's next pass sees it: right after a turn ends, or on its next scan. A pass reads a run only when it runs, so the item shows `held` at the gate once a pass has seen the gate. The second item starts on the pass that records the first one `succeeded`. See [workflow](README.workflow.md) for `approve` and the gates. `add go` needs a linked worktree workspace or `--worktree` (see above).
