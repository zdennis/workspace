# workspace finish

Verify a worktree project is clean and fully pushed, then remove it the same way `workspace kill` does. A local counterpart to a merge-and-cleanup workflow, for agents that shouldn't depend on `gh` being configured.

## Usage

```sh
workspace finish [options] [project]
```

## Options

| Option | Description |
|--------|-------------|
| `--name WS` | The worktree workspace to finish, the same as the positional `project` (giving both with different values is a usage error) |
| `--pr` | Open a PR with `gh pr create --fill` (or reuse an existing one) before cleanup |
| `-f`, `--force` | Skip the clean-and-pushed checks and finish even with changed or unpushed work; it is removed with the worktree. Also end the workspace's [work queue items](#work-queue-items) instead of refusing over them |
| `--json` | Emit the JSON schema below instead of plain text |

## Details

With no project (positionally or with `--name`), `finish` acts on the workspace the working directory is in: a worktree's `.workspace-project` marker, else the active workspace whose root holds the directory, the same way `kill` does. Outside any workspace it refuses with `not_in_workspace` and removes nothing.

Before touching anything, `finish` checks:

1. **Clean** — no uncommitted changes to tracked files (`git status --porcelain --untracked-files=no`); untracked files never block it.
2. **On a branch, with an upstream** — the worktree must have a branch checked out (a detached HEAD is refused, with a hint to check out a branch first), and the branch must be tracking a remote branch. Without one, `finish` refuses with a hint: `git push -u origin <branch>`.
3. **Not ahead of its upstream** — if HEAD has commits the upstream doesn't, `finish` refuses with a hint: `git push`.

If git can't answer one of these checks, `finish` refuses rather than guess. `--force` skips these checks entirely and finishes anyway — a tracked-and-locally-modified file (`.bundle/config` rewritten by `bundle config set`, say), a branch that was never pushed — and the changed or unpushed work, and any untracked files, are removed with the worktree. Use it when you know the work is disposable or already somewhere else.

`finish` checks against the upstream branch as it was last fetched; it doesn't fetch first. If a teammate pushed to the same branch since your last fetch, run `git fetch` before `finish` to get an accurate check.

`finish` removes the worktree through `kill` and archives the workspace's [task](README.start.md#tasks) with outcome `merged` only when the branch's commits are already on the default branch, else `pushed`. This is the same check `goal show` uses, read from local refs only (`finish` does no fetch for it). With an `origin` remote, the default branch is `origin/HEAD`, else `origin/main`, else `origin/master`; with no `origin` remote, it is local `main` or `master`. `merged` means the commits are on that branch, so a squash or rebase merge, which leaves them off it, reads `pushed`. A few edge cases follow from this:

- A branch with no commits of its own reads `merged`.
- A repo whose default branch is neither `main` nor `master` and has no `origin/HEAD`, or whose origin's default branch was never fetched, reads `pushed`.
- A repo with no `origin` remote reads `merged` when the branch is on local `main` or `master` (earlier versions always read `pushed` there). `finish` requires an upstream, so the only ways to reach this case are an upstream on another remote or a local branch.

The same outcome goes in the `worktree_finished` event and the `--json` document. A PR found or created by `--pr` does not change it; the URL is `pr_url`.

With `--force` the clean-and-pushed check never ran, so the outcome is computed from git facts alone and says what happened to the branch's work: `merged` when the branch is on the default branch, `pushed` when the branch has an upstream and no commits the upstream lacks (every commit is on the remote), else `discarded`. A PR found by `--pr` never makes unpushed work read `pushed`: the PR step looks up or opens a PR but does not push. One mixed case is known: with every commit pushed but uncommitted changes present, a forced finish records `pushed` even though the destroyed edits went nowhere — the one-word outcome cannot express both.

With `--pr`, `finish` looks for an existing PR for the branch (`gh pr view`) and prints its URL if found, or opens one (`gh pr create --fill`) otherwise. This is the same step [`pr create`](README.pr.md) runs, without its push or its check for commits: `finish` has already required the branch to be pushed. If `gh` isn't installed, this step is skipped with a one-line note and `finish` keeps going. If `gh` fails (not authenticated, no fill-able commits, etc.), `finish` reports the error and stops — the worktree is *not* removed.

Once the checks (and optional PR step) pass, `finish` removes the project the same way `workspace kill` does, without the confirmation prompt but *with* its unsaved-work check (unless `--force` was given, which skips that check too). That check runs again right before the worktree is removed, so work committed or edited after the checks above (while the PR step ran, say) is refused rather than deleted. The worktree is then removed with `git worktree remove --force`, so untracked files go with it.

### Work queue items

After the checks above, and before `--pr` opens anything, `finish` refuses over the workspace's [work queue](README.work-queue.md) items by the same table as [`kill`](README.kill.md#work-queue-items): with `queued_work` over items that would never start, those of a project's queue pinned to the workspace included, and over an item whose run is going in another workspace, as with `--worktree`; with `item_starting` over one that is being started right now. An item whose run is going in the workspace itself does not refuse: its run is cancelled with the workspace. The refusal names each item and the commands that take them out of the queue, which keep the clean-and-pushed checks.

`--force` ends the items instead and prints each with its outcome: queued ones are `cancelled`, and one whose run is going elsewhere is `skipped`, its run left going. It skips the clean-and-pushed checks as well. `item_starting` refuses with `--force` too; retry once the start has landed.

The items are checked again right before the worktree is removed. One added since then, while the pull request was being made, say, refuses with the pull request already open. Take it out and run `finish` again without `--pr` to go on from there. Such a refusal, or one over unsaved work made since then, names the pull request, and has its URL as `details.pr_url` under `--json`.

### Running `finish` from inside the session it kills

An agent typically runs `workspace finish` from inside the tmux pane that command is about to tear down. Killing that tmux session can terminate the very process running `finish` (SIGHUP), so order matters: the worktree, tmuxinator config, project settings and state entry are all removed, and the `post_kill` hook runs, *before* the tmux session is killed. Killing the session is the last step, so if it cuts the process off, nothing is left half-done. After it, `finish` stops the workspace's agent daemon as [`kill`](README.kill.md) does (step 9), whether or not the workspace was in state. See "Order of steps" in [README.kill.md](README.kill.md). Like `kill`, `finish` also resolves the workspace's own inbox items and withdraws its open questions.

Under `--json`, the `post_kill` hook doesn't run, so stdout carries only the JSON line.

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | Finished (removed) |
| 1 | Not clean/pushed, work queue items in the way, no config found, `gh` failed, or another error. Nothing was removed, unless `--json` says `worktree_removed` |

## `--json`

`workspace finish --json` emits one JSON object on stdout instead of plain text.

Success:

```json
{"schema_version": 1, "ok": true, "project": "myproject.worktree-PROJ-123", "outcome": "pushed", "pr_url": null}
```

Error (nothing was removed, unless `details.worktree_removed` is there):

```json
{"schema_version": 1, "ok": false, "error": "'myproject.worktree-PROJ-123' has 2 changed file(s) at /path/to/worktree.\nCommit or stash them before finishing, or rerun with --force to finish anyway.", "code": "unsaved_work"}
```

- `outcome` is `merged` (the branch's commits are on the default branch), `pushed` (clean and pushed, not known to be merged), or, under `--force`, also `discarded` (the branch's work was not all on its remote and is removed with the worktree — see "Details").
- `schema_version` is bumped only on a breaking change to this shape.
- `notes_inside_worktree` is present, with a sentence in `warnings`, only when the workspace's notes directory was inside the worktree and held files, which finishing deleted: `{"schema_version": 1, "ok": true, "project": "…", "notes_inside_worktree": {"dir": "/abs/tmp/workspace-notes", "files": 3}, "warnings": ["The notes directory /abs/tmp/workspace-notes holds 3 files and is inside the worktree; removing the worktree deletes them."]}`. `warnings` is a list of sentences, absent when there are none. In plain-text mode `finish` prints the same sentence, prefixed `Warning:`, before it removes anything.
- `queue_cancelled` is present only when `finish` ended work queue items: `[{"id":"3fa9c1d2","outcome":"cancelled","reason":"workspace_gone","run_id":null,"queue":{"workspace":"app.worktree-x"}}]`, as on the row of [`kill`](README.kill.md#json-output). Read `outcome`, as not every one is `cancelled`. For a run left going, or one that could not be ended, `next_actions` has the `workflow cancel RUN` that ends it, and `warnings` a sentence that names it (here a plain sentence, not the `run_still_going` object of `kill`'s row). A queue that could not be read, and an item left because it was being started, are sentences in `warnings` too.
- When `finish` fails after the worktree is removed, the error's `details` has `worktree_removed: true`, with the `queue_cancelled`, `next_actions` and `warnings` described above, each only when there are any. The config, settings or session may be left behind. `details.worktree_removed` is absent when nothing was removed.
- A refusal over work queue items has `code` `queued_work` or `item_starting`, with the `details` and `retry` that [`kill`](README.kill.md#json-output) gives.
- `pr_url` is always present: the URL of the pull request `--pr` found or opened, or `null` without `--pr`, when `gh` is not installed, or when no URL came back.
- `dev_stopped: true` is present only when the worktree held the `devenv` lock and `finish` stopped that dev environment before removing the worktree (as [`kill`](README.kill.md) does); the key is absent otherwise.
- `finish` also closes the workspace's own inbox items and withdraws its open questions (as [`kill`](README.kill.md) does), but the `--json` document does not carry the `inbox_resolved` and `asks_withdrawn` counts that `kill --json` does.
- Usage/validation errors (an unknown flag, extra arguments) get the same treatment when `--json` is present: `{"schema_version": 1, "ok": false, "error": "<message>", "code": "<code>"}` on stdout, exit 1 — never plain text on stderr.
- Exit codes: `0` on success, `1` on any error (see above).

## Examples

```sh
# Remove the worktree workspace you are in (session, worktree, config), once it is clean and pushed; the branch is kept
workspace finish

# Open (or reuse) a PR for the branch first, then remove the workspace
workspace finish --pr

# Finish a named worktree workspace, from anywhere
workspace finish --name myproject.worktree-PROJ-123

# The same, scripted
workspace finish myproject.worktree-PROJ-123 --json

# Finish despite changed or unpushed work (it is removed with the worktree), ending its work queue items
workspace finish --force
```

## See also

[`workspace pr create`](README.pr.md) opens a pull request and keeps the workspace. `workspace kill` removes a worktree unconditionally (with an unsaved-work check that `--force` can skip); `finish --force` skips its clean-and-pushed checks the same way.
