# workspace prune

Remove worktree-backed workspace projects whose associated GitHub PR is closed or merged. Scans all tmuxinator configs and state entries, checks each project's PR via `gh`, and offers bulk removal with a confirmation prompt.

## Usage

```sh
workspace prune [options]
```

## Options

| Option | Description |
|--------|-------------|
| `--dry-run` | Show what would be removed without making any changes; candidates with unsaved work or [work queue items](#work-queue-items) are reported as skipped, as a real run would |
| `-f, --force` | Skip confirmation, and remove candidates even with unsaved work or [work queue items](#work-queue-items), which are ended |
| `--name NAME` | Prune only this workspace; repeatable. Without `--json`, a name that is no candidate is a `not_prunable` error |
| `--json` | Print one action document of per-candidate rows; skips the confirmation, not the unsaved-work and work queue checks (see below) |

## Details

For each tmuxinator config and state entry, `prune`:

1. Checks whether the backing directory is a linked git worktree
2. Looks up the branch's PR state via `gh pr view`
3. Marks the project eligible if the PR is **CLOSED** or **MERGED**
4. Also marks projects eligible if their backing directory no longer exists on disk

On confirmation, for each eligible project, in this order:
- Checks for work queue items that stand in the way, and again for unsaved work (see below), right before removing anything
- Removes the git worktree (`git worktree remove --force`, so untracked files go with it)
- Ends the workspace's [work queue items](#work-queue-items), printing each with its outcome
- Removes the tmuxinator config (`~/.config/tmuxinator/workspace.<name>.yml`)
- Removes the project settings file (`~/.config/workspace/projects/<name>.yml`)
- Writes `worktree_finished` with outcome `pruned` to the [event log](README.event-log.md#state-and-lifecycle-events)
- Resolves the workspace's own [inbox](README.inbox.md) items (`done_reason` `workspace_pruned`) and withdraws its open [questions](README.ask.md), so nothing is left waiting on a person who is gone; prints `Closed N inbox items and M questions.` when either count is above zero. Project and global inbox items are not touched, answered questions stay as they are, and a store that can't be written is a `Warning:`, never a failed prune
- Removes the state entry and kills any live tmux session, last
- Stops the workspace's agent daemon whether or not it was in state, printing `Stopped agent daemon for NAME (pid N)`; one that can't be stopped is a `Warning:` on stderr naming `workspace daemon status NAME`, and the prune still succeeds

Requires the `gh` CLI to be installed and authenticated. If `gh` is unavailable, worktree projects are skipped with a warning. Directory-gone projects are always eligible regardless of `gh` availability.

### Unsaved-work check

Same check as `workspace kill`: a candidate with uncommitted changes to tracked files (untracked files don't count) or unpushed commits is **skipped**, not removed — one line is printed per skipped project naming the counts and branch. The check runs immediately before that candidate's worktree is removed, so an edit made while you answered the prompt still counts. A skipped candidate is left exactly as it was: its session keeps running and its config and state entry stay. The rest of the run keeps going regardless. `--force` removes those anyway, in addition to skipping the confirmation prompt.

If git can't answer the check for a candidate, it's skipped the same way (reported as such) rather than guessed about. If git refuses to remove a worktree (it's locked, for example), that candidate is skipped with git's message and the rest are still pruned. The final line counts every skipped candidate: `Pruned N project(s). Skipped M: a, b.`

### Work queue items

An item in the workspace's [work queue](README.work-queue.md), or one in a project's queue that `--target` pins to the workspace, can never start once the workspace is gone. So a candidate with such items is **skipped** too, also when its directory is gone. The items are named, with the commands that take them out of their queue, and the rest are still pruned. `--force` ends the items instead, and they stay in the queue's history. `work-queue history list --name WS` answers `unknown_workspace` once the workspace is gone, so the CLI cannot list its own history; it is the file `work-queue-history.jsonl` in the workspace's state directory (`$XDG_STATE_HOME/workspace/WS/`, by default `~/.local/state/workspace/WS/`). A project's queue still shows its items, ended ones included, with `work-queue history list --project NAME`. A candidate that also has unsaved work is reported for that, and the line names the items `--force` would end.

`prune` ends no [workflow run](README.workflow.md). This is the one difference from the table of [`kill`](README.kill.md#work-queue-items): an item whose run is going stands in the way wherever the run is, in the workspace itself too.

| Item | Without `--force` | Once the worktree is removed |
|------|-------------------|------------------------------|
| queued, also on hold | skipped (`queued_work`) | `cancelled`, reason `workspace_gone` |
| being started right now | skipped (`item_starting`), also with `--force` | |
| its run is going, in this workspace or in another | skipped, naming the run and its workspace | `skipped`, reason `workspace_gone`; the run is not ended |
| its run has ended, as is usual after a merge | pruned | as the run ended, such as `succeeded` |

The other rows, for a start that died and for a run file that is gone or can't be read, are as in `kill`'s table. When the directory is gone, no pass can settle an item whose start died, so only `--force` takes it out. A run that was not ended is a warning that names it and `workspace workflow cancel RUN`, which ends it.

The workspace's own queue file skips the candidate when it can't be read, and is a warning with `--force`. A project's queue file that can't be read is only ever a warning that names the file.

What happens in the seconds git needs to remove the worktree is not checked again: an item added then is ended and printed like the others, and one whose start begins then stays in its queue, with a warning.

`--force` without `--name` is for every candidate: it ends the items of all of them, and skips the unsaved-work check and the prompt as well. To clear one, use `--force --name WS`.

## Exit status

`prune` exits 0 only if every eligible candidate was removed. If any candidate was skipped (unsaved work, work queue items, or git refused to remove it), `prune` finishes processing and reporting the rest, saves state, then exits 1. The error says what to do for each reason a candidate was skipped.

## Examples

```sh
# Remove worktree workspaces whose pull request is closed or merged, or whose directory is gone, after a confirmation
workspace prune

# See what would be pruned without changing anything
workspace prune --dry-run

# The candidates as rows, outcome would_remove
workspace prune --dry-run --json

# Prune two without asking; one with unsaved work or work queue items is skipped
workspace prune --json --name=feat-a --name=feat-b

# Prune without asking, removing candidates with unsaved work too and ending their work queue items
workspace prune --force
```

## JSON output

`prune --json` prints one action document on stdout (see [JSON output](README.json.md#actions)); the scan text goes to stderr. It removes every selected worktree without asking (narrow with `--name`, or preview with `--dry-run`), but the unsaved-work and work queue checks still run: only `--force` skips them. `--name=WS` (repeatable) limits the run to those workspaces; the other candidates come back as `not_selected` and are untouched. Capability `prune_safe` revision 3 (revision 2 without the `skipped_queued` outcome).

```json
{"schema_version":1,"ok":true,"action":"prune","status":"partial",
 "results":[
  {"name":"feat-a","branch":"feat-a","reason":"merged","outcome":"removed","error":null,"message":null,"pr_number":12,"pr_url":"https://github.com/o/r/pull/12"},
  {"name":"feat-b","branch":"feat-b","reason":"closed","outcome":"skipped_unsaved","error":"unsaved_work","message":"Skipped feat-b: 2 changed file(s) ...","pr_number":13,"pr_url":"..."}],
 "warnings":[],"summary":{"removed":1,"skipped_unsaved":1}}
```

- One row per candidate: `name`, `branch` (null when the directory is gone), `reason` (`merged`, `closed` or `directory_gone`), `outcome`, `error` (a fixed code, or null), `message`, `pr_number` and `pr_url`.
- `outcome` is `removed`, `skipped_unsaved` (`error` is `unsaved_work` or `unsaved_unknown`), `skipped_queued` (`error` is `queued_work` or `item_starting`), `failed` (`error` is `prune_remove_failed` when git refused, or `not_prunable` for a `--name` that is no candidate; that row has a null `branch` and `reason`), or `not_selected`. With `--dry-run` nothing changes, but the unsaved-work and work queue checks run as a real run would run them: a selected row is `would_remove`, or `skipped_unsaved` or `skipped_queued` (same `error`) when a real run would skip it; `--force` skips the checks, but for `item_starting`. `status` is `dry_run` and the exit is 0 whichever rows are skipped.
- Work queue items add keys to a row, each absent otherwise. A `skipped_queued` row has `queue_items`, the items that stand in the way (`id`, `state`, `what`, `queue`, and with a run `run_id` and `run_workspace`), and `next_actions`, the commands that clear the way. On a dry run with `--force`, a `would_remove` row has the `queue_items` that would be ended. A `removed` row has `queue_cancelled`, the items that were ended, and for a run that was not ended `warnings` (`run_still_going`) and `next_actions` (`workflow cancel RUN`), as on [`kill`](README.kill.md#json-output)'s row. Read `outcome` in `queue_cancelled`, as not every one is `cancelled`.
- The top-level `warnings` has a sentence for each item that could not be ended, and for each queue that can't be read, whether the candidate was removed or skipped. The one exception is the workspace's own queue on a `skipped_queued` row with `queued_work`, whose `message` names it instead.
- `status` counts the selected rows only: `ok` when all were removed, `partial` when some were removed and some skipped or failed, `failed` when none were. A run with no candidates is `ok` with no rows.
- Exit status: 0 for `ok` and `dry_run`, 3 for `partial`, 1 for `failed`.
