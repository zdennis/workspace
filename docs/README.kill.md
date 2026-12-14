# workspace kill

Kill a worktree project's session and remove its git worktree. The inverse of `workspace start`.

## Usage

```sh
workspace kill [options] [project]
```

## Options

| Option | Description |
|--------|-------------|
| `--name WS` | The worktree workspace to kill, the same as the positional `project` (giving both with different values is a usage error) |
| `-f`, `--force` | Skip confirmation, the uncommitted/unpushed-work check and the open-pull-request check, end the workspace's [work queue items](#work-queue-items) instead of refusing over them, and delete an unmerged start-created branch with `git branch -D` |
| `--delete-remote` | Also delete the branch on its upstream remote when `start` created it (any branch with `--force`). Never deletes an upstream of another name or the default branch. Refuses with `open_pull_request` when the branch has an open pull request, unless `--force` |

## Details

With no project (positionally or with `--name`), `kill` acts on the workspace the working directory is in: a worktree's `.workspace-project` marker, else the active workspace whose root holds the directory. Outside any workspace it refuses with `not_in_workspace` and removes nothing.

Removes the git worktree, cleans up the tmuxinator config, project settings and state entry, then kills the tmux session. Prompts for confirmation before proceeding unless `--force` is used.

### Order of steps

1. Check for unsaved work (skipped with `--force`), then for [work queue items](#work-queue-items) that stand in the way. With `--delete-remote`, when the remote branch would be deleted, also check that the branch has no open pull request (skipped with `--force`).
2. Ask for confirmation (skipped with `--force`). When the kill will delete branches, the question names them: `Remove worktree, delete branch PROJ-123 and remote branch origin/PROJ-123, and kill session? [y/N]`. Otherwise it is `Remove worktree and kill session? [y/N]`. A local branch that turns out not to be merged is kept (`git branch -d` refuses it), and the kill reports it as kept. When the branch has an upstream, though, `git branch -d` checks it against that upstream, not the default branch, so a pushed branch can be deleted locally while unmerged; that is why the remote copy is kept unless merged (see [Branches](#branches)).
3. If this worktree holds the `devenv` lock (see [`dev`](README.dev.md)), stop its dev environment as `dev down` does. One that cannot be stopped is reported and the removal goes on.
4. Check for unsaved work and for work queue items again, then remove the worktree with `git worktree remove --force`, so untracked files go with it. An edit made while the prompt waited is refused here, not deleted. Once the worktree is gone, the workspace's work queue items are ended, each printed with its outcome. Then the workspace's [workflow runs](README.workflow.md) are cancelled (`cancelled_by: "kill"`), so none goes on holding a lock (a run whose file is malformed is named in a warning instead, and `kill` goes on).
5. Delete the local branch, and with `--delete-remote` the remote one (see [Branches](#branches)).
6. Archive the workspace's [task](README.start.md#tasks) as `abandoned` (`discarded` with `--force`). Then the workspace's open and snoozed [inbox](README.inbox.md) items are resolved (`done_reason` `workspace_killed`) and its open [questions](README.ask.md) are withdrawn; `Closed N inbox items and M questions.` is printed when either count is above zero, and a store that cannot be written is a warning, never a failed kill. Project and global inbox items are shared with other checkouts and stay; answered questions stay; nothing is deleted, so the closed records remain as history. A question an agent in the dying pane asks after this step but before its session stops stays open.
7. Run the `post_kill` hook.
8. Remove the tmuxinator config and project settings.
9. Remove the state entry, kill the tmux session, then close the iTerm2 window iTerm2 brings back for it (see [`stop`](README.stop.md#the-window-iterm2-brings-back)).
10. The stop step also stops the workspace's agent daemon, found from its name alone, so it goes whether or not the workspace was in state. `Stopped agent daemon for NAME (pid 4242)` is printed (not with `--quiet`); nothing is printed when none was running. A daemon that could not be stopped, or that is not safe to signal, is a `Warning:` on stderr naming `workspace daemon status NAME`, and the kill still succeeds. [`finish`](README.finish.md) and `projects kill` do this too.

The session is killed last because `kill` often runs inside that session, and killing it ends the `kill` process. Everything that has to be written is done by then. For the same reason, the `post_kill` hook runs before the session is killed, not after. It still sees the project's settings, but the worktree directory is already gone, so it runs in the directory you ran `kill` from.

The window is closed after the kill, because iTerm2 only lists it then. A `kill` run from a pane inside the session it ends dies with that session, so that window stays open; close it by hand.

Only works on worktree-based projects created by `workspace start`. For non-worktree projects, use `workspace stop` instead.

### Branches

`kill` deletes the local branch only if `start` created it, once the worktree is gone, with `git branch -d`, so work that is not merged stays. (`start` marks a branch it creates with `branch.<name>.workspace-created` in the repository's git config; `kill` looks for that mark.) Otherwise it keeps the branch and says why:

- a branch that existed before `start` is kept (`existed_before_start`);
- an unmerged branch is kept with a warning that names `git branch -D <name>` (`not_merged`); `--force` deletes it with `-D` instead (the warning names both ways);
- a detached HEAD has no branch (`detached_head`);
- a checkout that was already gone has nothing to read the branch from (`checkout_missing`);
- git could not delete it, or the repository could not be found (`error`).

A branch that cannot be deleted is a warning, never a failed `kill`.

With `--delete-remote`, `kill` also deletes the branch on its upstream remote (the remote and branch named by the branch's upstream setting). It runs before anything is removed: a branch with an open pull request is refused with `open_pull_request`, and one whose pull request state `gh` cannot read with `pull_request_status_unknown`, and nothing is removed. `--force` skips both checks. A `timeout` (`details.reason`) is often brief: run the same command again before reaching for `--force`. They run only when a delete would follow, so a branch kept for one of the reasons below is never refused. A remote that will not delete is a warning, not a failed `kill`. It is kept, with a reason, when:

- the repository has no remote (`no_remote`) or the branch has no upstream (`no_upstream`);
- the upstream has another name than the local branch (`upstream_mismatch`), as when `start --base origin/main` left the branch tracking `main`; `--force` does not change this;
- the upstream is the default branch (`default_branch`); `--force` does not change this;
- `start` did not create the branch (`existed_before_start`); `--force` deletes it anyway;
- the branch is not merged into the default branch, the remote branch (as last fetched) has commits the local branch lacks, or that cannot be told (`not_merged`); `--force` deletes it anyway. A squash-merged branch counts as not merged;
- the remote branch was already gone (`not_found`);
- the remote did not answer in time (`timeout`) or git failed (`error`);
- the HEAD is detached (`detached_head`) or the checkout was already gone (`checkout_missing`).

Text output has one line for each: `Deleted branch NAME`, `Kept branch NAME (it existed before start)`, `Warning: kept branch NAME: not fully merged. ...` (one line, naming `git branch -D NAME` and `--force`), `Deleted remote branch REMOTE/NAME`, `Kept remote branch REMOTE/NAME (the branch existed before start; rerun with --force to delete it)`, or a `Warning:` line naming the cause.

### Work queue items

An item in the workspace's [work queue](README.work-queue.md), or one in a project's queue that `--target` pins to the workspace, can never start once the workspace is gone. So `kill` refuses while there are any, names each one, and removes nothing. `--force` ends them instead, and they stay in the queue's history. `work-queue history list --name WS` answers `unknown_workspace` once the workspace is gone, so the CLI cannot list its own history; it is the file `work-queue-history.jsonl` in the workspace's state directory (`$XDG_STATE_HOME/workspace/WS/`, by default `~/.local/state/workspace/WS/`). A project's queue still shows its items, ended ones included, with `work-queue history list --project NAME`. `--force` also skips the unsaved-work check; to keep that check, take the items out first with the commands the refusal prints.

| Item | Without `--force` | Once the worktree is removed |
|------|-------------------|------------------------------|
| queued, also on hold | refuses (`queued_work`) | `cancelled`, reason `workspace_gone` |
| being started right now | refuses (`item_starting`), also with `--force` | |
| marked as starting, but the process that was starting it is gone | refuses; judged by its run if it made one. `work-queue advance` settles it, but only in a checkout that is on a branch; elsewhere only `--force` takes it out | `cancelled`, reason `workspace_gone`; `skipped` with a warning while some run file can't be read, as its run may be in that file |
| its run is going in this workspace | goes ahead | `cancelled`, reason `workspace_gone`; the run is cancelled too |
| its run is going in another workspace, as with `--worktree` | refuses, naming the run and its workspace | `skipped`, reason `workspace_gone`; the run goes on |
| its run has ended | goes ahead | as the run ended |
| its run's file is gone | goes ahead | `interrupted`, reason `unknown_run` |
| its run's file can't be read | refuses | `skipped`, reason `workspace_gone`, with a warning: the run may still be going |

The workspace's own queue file refuses when it can't be read, and is a warning with `--force`. A project's queue file that can't be read is only ever a warning that names the file, since it may hold nothing for this workspace.

A run left going is a warning that names it and `workspace workflow cancel RUN`, which ends it.

The check runs before the prompt and again right before the worktree is removed. If the second one refuses, the worktree and the queue are as they were, though the dev environment may have been stopped. What happens in the seconds git needs to remove the worktree is not checked again: an item added then is ended and printed like the others, and one whose start begins then stays in its queue, with a warning.

An item of a project's queue that is not pinned to the workspace is never looked at, not even while a pass is starting it in this workspace. If that start lands after the kill cancelled the workspace's runs, its run is left in a checkout that is gone; end it with `workspace workflow cancel RUN`.

### Notes inside the worktree

If the workspace's notes directory (see [`notes`](README.notes.md)) is inside the worktree and holds files, removing the worktree deletes them. `kill` says so before it asks for confirmation: `Warning: The notes directory /path holds 3 files and is inside the worktree; removing the worktree deletes them.` It does not stop: copy the notes out first if you want to keep them. A notes directory outside the worktree is untouched.

### Unsaved-work check

Before touching anything, `kill` refuses to remove a worktree that has:

- **uncommitted changes** to tracked files (staged or unstaged; untracked files never count), or
- **unpushed commits** — commits reachable from the worktree's HEAD that aren't reachable from any remote-tracking ref, or (if the repo has no remotes) from any other local branch

If git itself can't answer (an error running the check), `kill` also refuses rather than guess. The error names the worktree path, the counts, and the branch. The check runs before the prompt and again right before the removal; if the second check refuses, nothing has been removed. The way out is to commit/push the work, or rerun with `--force`, which skips this check along with the confirmation prompt. When the workspace has [work queue items](#work-queue-items) that `--force` would end too, the error names them.

A non-worktree project has nothing to check — `kill` already refuses it for not being a worktree project (see above).

## Examples

```sh
# After a confirmation, end the worktree workspace you are in: its session and git worktree, and the branch start made if it is merged
workspace kill

# The same for a named worktree workspace, from anywhere
workspace kill myproject.worktree-PROJ-123

# The same, naming it with a flag; one action document (it still asks first)
workspace kill --name myproject.worktree-PROJ-123 --json

# Scripted: no prompt; the unsaved-work check is skipped and queue items are ended too
workspace kill -f --json myproject.worktree-PROJ-123

# Force kill without confirmation or the unsaved-work check, ending its queue items
workspace kill -f myproject.worktree-PROJ-123

# Also delete the branch on its remote
workspace kill --delete-remote
```

## See also

`workspace finish` also removes a worktree, but requires the branch to be clean and fully pushed unless its `--force` is given (see [README.finish.md](README.finish.md)), and can optionally open a PR first.

## JSON output

`--json` prints an action document (see [README.json.md](README.json.md#actions)) with one row: `killed`, or `cancelled` (status `cancelled`, exit 0) when the confirmation was declined. When the notes directory was inside the worktree and held files, the row also has `"notes_inside_worktree":{"dir":"/abs","files":3}` and `warnings` has the sentence above; the key is absent otherwise. When step 3 stopped a dev environment the row also has `"dev_stopped": true`; the key is absent otherwise. The `killed` row also has `"inbox_resolved": N` and `"asks_withdrawn": M`, the counts of inbox items resolved and questions withdrawn; each key is absent when its count is zero. When work queue items were ended the row also has `"queue_cancelled":[{"id":"3fa9c1d2","outcome":"cancelled","reason":"workspace_gone","run_id":null,"queue":{"workspace":"app.worktree-x"}}]`, where `queue` is `{"project":NAME}` for a project's; read `outcome`, as not every one is `cancelled`. When a run was left going, or one could not be ended though its item is recorded as `cancelled`, the row also has `warnings` (`[{"code":"run_still_going","message"}]`) and `next_actions` (`workflow cancel RUN`). Each of these keys is absent otherwise. A queue that could not be read, an item left because it was being started, items taken out of a queue that could not be written to its history (with any run of theirs left going; those that were written are in `queue_cancelled`), and a run with no queue item that could not be ended, are sentences in the document's `warnings`. The `killed` row always has `"branch":{"name":"PROJ-123","deleted":true,"kept_reason":null}`; `name` is null when there is no branch, and `kept_reason` is one of `existed_before_start`, `not_merged`, `detached_head`, `checkout_missing` or `error`. With `--delete-remote` the row also has `"remote_branch":{"name":"PROJ-123","remote":"origin","deleted":true,"kept_reason":null}`; `name` and `remote` may be null, and `kept_reason` is one of `no_remote`, `no_upstream`, `upstream_mismatch`, `default_branch`, `existed_before_start`, `not_merged`, `not_found`, `error`, `timeout`, `detached_head` or `checkout_missing`. The key is absent without the flag. A `cancelled` row has neither key. A refusal is the failure envelope with `code` `unsaved_work`, `queued_work`, `item_starting`, `open_pull_request` or `pull_request_status_unknown`, each with `retry.flags` `["--force"]` (empty for `item_starting` and for a `pull_request_status_unknown` timeout: run the same command again). `queued_work` has `details.items` (`id`, `state`, `what`, `queue`, and for an item with a run `run_id` and `run_workspace`, null when the run can't be read), `details.unreadable` (`queue`, `path`, `message`) and `details.next_actions`, the commands that clear the way. `item_starting` has `details.id`, `details.items` and `details.next_actions`; outside any workspace with no project named, `code` is `not_in_workspace`. Run it from outside the session being killed, which ends last.
