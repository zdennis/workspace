# workspace cleanup

Detect and remove zombie sessions from state. A zombie session is one where the state file has an entry but the corresponding tmux session or iTerm window no longer exists.

With `--leftovers` it does something else: it closes the questions, inbox items and queue items that workspaces which no longer exist left open. See [Leftovers of gone workspaces](#leftovers-of-gone-workspaces).

## Usage

```sh
workspace cleanup [options]
```

## Options

| Option | Description |
|--------|-------------|
| `-f`, `--force` | Skip confirmation and remove zombies (or close leftovers) immediately |
| `--dry-run` | List what would be removed or closed. No prompt, nothing changes, exit 0 (`--force` is ignored) |
| `--tmux-dead-only` | Count only entries whose tmux session is gone; a closed window alone does not make an entry a zombie |
| `--leftovers` | Close what gone workspaces left open, and leave the state file alone. Takes no workspace name and can't be combined with `--tmux-dead-only` |
| `--json` | Print one action document instead of text (see [JSON output](#json-output)) |

## Details

When you kill workspace projects externally (closing iTerm windows directly, killing tmux sessions manually, or system crashes), the state file can contain entries for sessions that no longer exist. These are "zombie" sessions.

The cleanup command:

1. **Detects zombies** by checking each state entry against live tmux sessions and iTerm windows
2. **Lists all zombies** with their status (tmux session alive/DEAD, iTerm window alive/DEAD)
3. **Asks for confirmation** before removing (unless `--force` is used)
4. **Removes zombie entries** from state

A session is considered a zombie if either its tmux session or iTerm window (or both) no longer exists. With `--tmux-dead-only` only a missing tmux session counts, so an entry whose session is running and whose window was closed is kept.

If iTerm's windows cannot be listed (`window-tool` missing, failing, or printing something that is not a window list), the window is shown as `unknown`, never `DEAD`, and it never makes an entry a zombie: an entry with a running tmux session is kept, and only an entry with no tmux session is removed. A [headless](README.launch.md#headless) project has no window, so only its tmux session is checked, and it's listed with `iTerm window: none (headless)`.

## Leftovers of gone workspaces

A workspace whose worktree and config were deleted by hand leaves its records behind: open [questions](README.ask.md), [inbox](README.inbox.md) items and [work queue](README.work-queue.md) items. Nothing can answer or run them, and they keep counting as waiting for you. [`kill`](README.kill.md#work-queue-items), [`finish`](README.finish.md#work-queue-items) and [`prune`](README.prune.md#work-queue-items) close these records themselves; for a workspace that went another way, `workspace cleanup --leftovers` closes them:

1. **Judges** each workspace that has something open, and lists the gone ones with what they left
2. **Asks for confirmation**, unless `--force` is used. No command undoes the closing, so look at `--dry-run` first
3. **Judges each one again**, holding its startup lock, since someone may have brought it back while the prompt waited
4. **Closes its records**: questions are withdrawn, inbox items are done with `done_reason` `workspace_gone`, and queue items in any state are cancelled with reason `workspace_gone`. If its queue was paused, the pause is lifted

### Which workspaces are gone

A workspace is **kept** when anything of it is left: a tmuxinator config, an entry in the state file or event log, a tmux session, a workflow run that is going, or its worktree directory. So a stopped workspace is kept, and so is one that has only its directory.

A workspace is **skipped**, with the reason, when that can't be told. Examples: a read fails, a rename of it isn't finished, a process is starting one of its queue items, or the place that held its directory is missing or empty, as with a volume that isn't mounted. Some reads decide for every workspace, such as tmux or the run files. When one of those fails, all are skipped. When the records themselves can't be listed, the command fails. A skipped workspace, even one skipped later because its lock can't be taken, never fails the command by itself: with nothing failed the exit is 0, so a script reads the rows. If another workspace failed, the skipped one counts among those that did not, so the exit is 3 (some failed), not 1 (all failed).

A worktree outside a `.worktrees/` directory that was the only thing in its folder leaves that folder empty, which looks the same as a volume that isn't mounted, so its workspace is skipped each time. If you know the worktree was deleted, put any file in the folder (make the folder again if it is gone too) and run the command again.

All others are **gone**, even one whose agent daemon still runs, since a daemon can outlive its workspace. `cleanup` leaves that daemon running. `path unknown` marks one for which no question and no known project says where it was. Check that you know the name before you close its records.

A worktree is found through the configs of its repository. With no readable config left for the repository, no name under its `.worktrees/` can be found either. A workspace that still has its directory there is then judged gone, with `path unknown`, unless one of its questions names the directory.

Only one tmux server is asked: the one you run the command in or, outside tmux, the default one. A session on another server isn't seen, so such a workspace is kept by its config, state entry or directory alone.

### Example output

```
Found 2 gone workspaces with open records:

  app.worktree-old-login: 3 questions, 1 inbox item
  demo: 5 queue items (path unknown)

Skipped 1 workspace that can't be judged:

  app.worktree-search: a rename that involves it isn't finished

Kept 1 workspace of which something is left:

  app: it has a tmuxinator config

Close these 9 records? No command undoes this. [y/N] y
Closed 3 questions, 1 inbox item, 5 queue items.
```

## Examples

```sh
# List zombie sessions and ask for confirmation before removing them from state
workspace cleanup

# Remove all zombie sessions immediately without confirmation
workspace cleanup --force

# See what would be removed, changing nothing
workspace cleanup --dry-run --json

# Remove only entries whose tmux session is gone
workspace cleanup --tmux-dead-only --force

# List what gone workspaces left open, changing nothing
workspace cleanup --leftovers --dry-run

# List it, then ask before closing it
workspace cleanup --leftovers
```

### Example output

```
Found 2 zombie session(s):

  old-project
    tmux session: DEAD
    iTerm window: DEAD (51515)
  stale-worktree
    tmux session: alive
    iTerm window: DEAD (54427)

Remove these 2 zombie session(s) from state? [y/N]
```

## JSON output

`--json` prints an action document (see [README.json.md](README.json.md#actions)) with a `cleaned` row per zombie removed. Without `--force` the prompt still asks, on stderr. Declining, or having nothing to clean, prints no rows (status `ok`).

Every row carries `tmux_alive` (boolean) and `window_alive` (`true`, `false`, or `null` for a headless entry or when iTerm's windows could not be listed; `null` never means the window is gone) and `headless` (boolean), which tells those two `null`s apart:

```json
{"schema_version":1,"ok":true,"action":"cleanup","status":"dry_run","results":[
  {"workspace":"api","outcome":"would_remove","reason":null,"message":null,"tmux_alive":false,"window_alive":null,"headless":false}],
 "warnings":[],"summary":{"would_remove":1}}
```

With `--dry-run` the status is `dry_run` and the rows' outcome is `would_remove`; it never prompts and exits 0. `cleanup_dry_run` in [`capabilities`](README.capabilities.md) is `1` when `--dry-run`, `--tmux-dead-only` and the row fields exist.

### With `--leftovers`

One row per gone or skipped workspace. `kept` counts the workspaces with open records that still exist (a skipped one isn't in it); the text output, on stderr here, names them with the reason:

```json
{"schema_version":1,"ok":true,"action":"cleanup","status":"ok","kept":1,"results":[
  {"workspace":"app.worktree-old-login","outcome":"closed","reason":null,"message":null,"asks_withdrawn":3,"inbox_resolved":1,"queue_cancelled":0,"path_unknown":false},
  {"workspace":"app.worktree-search","outcome":"skipped","reason":"rename_in_progress","message":"a rename that involves it isn't finished","asks_withdrawn":0,"inbox_resolved":0,"queue_cancelled":0,"path_unknown":false}],
 "warnings":[{"code":"rename_in_progress","workspace":"app.worktree-search","message":"app.worktree-search was skipped: a rename that involves it isn't finished"}],
 "summary":{"closed":1,"skipped":1}}
```

| `outcome` | Meaning |
|---|---|
| `would_close` | `--dry-run`: the workspace is gone. The counts are the records that would be closed |
| `closed` | Its records are closed. `reason` is `nothing_open` when something else had closed them first |
| `skipped` | It can't be judged, or it came back before its records were closed. `reason` and `message` say why, and `warnings` names it too |
| `failed` | A store could not be closed (`reason` `store_failed`). The counts are the records other stores closed; the failed store counts as 0, even when it had already written some |
| `cancelled` | The prompt was declined (`reason` `declined`); nothing was closed |

The status is `dry_run`, `cancelled` when the prompt was declined, `failed` (exit 1) when every row failed, `partial` (exit 3) when some did, else `ok`. Text output exits with the same codes. Without `--force`, `--no-input` fails with `confirmation_required`. `cleanup_leftovers` in [`capabilities`](README.capabilities.md) is `1` when `--leftovers` exists.
