# workspace digest

Show what needs a person, by cause. The event log and every agent daemon's hook events are folded into situations, each with a class and a key, and `digest` prints them as readable lines, a one-line strip, one JSON document, or a stream of changes.

To watch the situations in a pane and act on them, use [`cockpit`](README.cockpit.md).

## Usage

```sh
workspace digest [--since CURSOR] [--class LIST] [--strip] [--follow] [--json]
```

## Options

| Option | Description |
|--------|-------------|
| `--since CURSOR` | List what changed after `CURSOR`, a `d1.<revision>` cursor an earlier run printed. Handled situations are listed too, so a reader learns what resolved |
| `--class LIST` | Keep only these classes in the listed situations, comma-separated (`stuck,need`). Counts are not filtered |
| `--strip` | Print only the one-line summary. It never waits for a lock and never asks an agent daemon |
| `--follow` | Keep folding and print one JSON line per change until stopped. Needs `--json` |
| `--json` | One document (below). With `--follow`, JSONL |

Each of these is a usage error (exit 1, code `usage`):

- an unknown class in `--class`: `Unknown class: x. Classes are stuck, need, default, fyi, progress, done.`
- an empty `--class` (`--class ""` or `--class ,`): `--class needs at least one class: stuck, need, default, fyi, progress, done.`
- `--strip` with `--json`, `--follow`, `--since` or `--class` (the strip prints totals only)
- `--follow` without `--json`
- a leftover argument

A `--since` that is not a `d1.<revision>` cursor is a usage error with the code `invalid_cursor`. With `--json`, the error document goes to stdout like any other.

A repeated `--class` merges its values: `--class stuck --class need` is `--class stuck,need`.

`--since` and `--class` apply to the one-shot reads (readable or `--json`) and to `--follow` (see Follow). `--strip` refuses both.

## Readable output

The strip line, then one line for each open situation:

```
1 stuck · 1 to review
stuck  myapp  failed_check  (run-stuck:wr_2612060332095qgm:failed_check)
default  myapp  Review the plan  (inbox-group:workspace:myapp:review_request:Review the plan)
```

Each situation line is `class  workspace  reason  (key)`, with `-` for a situation with no workspace and control characters in the text replaced by spaces. `--class` and `--since` narrow the lines; only open situations are printed.

## The strip

The strip lists each non-zero count in class order as `<n> <label>`, joined by ` · `:

| Class | Label |
|---|---|
| `stuck` | `stuck` |
| `need` | `need you` |
| `default` | `to review` |
| `fyi` | `fyi` |
| `progress` | `running` |
| `done` | `done` |

When every count is zero the strip is `all clear`.

With no stored position yet (a fresh install or a reset file), `--strip` folds nothing: it prints the strip of the saved state, which is `all clear` for an empty file, and leaves the first fold to a one-shot run or `--follow`. Otherwise `--strip` folds with local reads only when the lock is free, so a status bar can call it often. When another `digest` holds the lock, it prints the strip of the last saved file and returns. It reads no pane states, which come from the agent daemons, so a waiting pane can show in a one-shot `digest` before it shows in the strip. With no pane facts, a `notification` event opens a wait only for the types that mean the agent waits on a person (`permission_prompt`, `permission_request`, `elicitation_dialog`); `idle_prompt` and the rest open none.

## Situations

A situation is one cause that needs, or tells, a person something. The fold keeps one situation per key; it opens, updates and resolves it as events arrive.

### Classes

| Class | Meaning |
|---|---|
| `stuck` | Something stopped and won't move without help: a stopped run, a held queue item |
| `need` | An agent or run is blocked on a person: a permission, a gate, a paused run, a waiting pane, an alert |
| `default` | Work to review or answer: an ask, a review request |
| `fyi` | Worth knowing; nobody is blocked: a todo, a note, a short lock wait |
| `progress` | Something is running |
| `done` | Something finished |

### Keys, classes and what resolves them

| Key | Class | Opens | Resolves |
|---|---|---|---|
| `perm:<pane>:<seq>` | `need` | `permission_requested` for that pane | `permission_resolved` for the same pane and agent; an `agent_state` that is not waiting; `session_ended`; a request from a new `boot_id` |
| `run-stuck:<run>:<reason>` | `stuck` | a going run with any stored stop reason that waits for a person, by the rule [`workflow status --needs-me`](README.workflow.md) uses. Left out: reasons that clear by themselves (`turn_ended_background`, `retry_backoff`), `waiting_lock` (its `lock-wait:` situation shows it, and turns `stuck` after 30 minutes) and a gate wait (its `gate:` situation shows it) | the reason changes, or the run ends. Known gaps against `--needs-me`: a `retry_backoff` that needs another pane is never listed, and `turn_ended_incomplete` opens at once, with no 10 second grace and no "pane working again" hide, since the digest reads no pane |
| `run-paused:<run>` | `need` | a going run that is paused (reason `paused`). While it is open the run has no `run-stuck:` situation | the run is unpaused or ends. After an unpause, a stop reason shows again as `run-stuck:` |
| `gate:<run>:<step>` | `need` | a run's re-read shows a gate waiting | the gate is no longer waiting, the step changes or the run ends |
| `ask:<ws>:<id>` | `default` | an open ask in that workspace | the ask is answered or withdrawn |
| `waiting:<pane>` | `need` | a notification or `agent_alert` for a waiting pane that has no open permission | the pane is no longer waiting, its session ends, or a permission for it opens |
| `queue-held:<ws>:<item or "paused">` | `stuck` | a held work queue item, or a paused queue | the item moves on, finishes, or the queue resumes |
| `lock-wait:<repo>:<lock>` | `fyi`, then `stuck` | `lock_wait_started` | the lock is acquired, released, taken over, the dev environment stops, or the wait gives up, clears or is abandoned |
| `inbox-group:<scope>:<type>:<dedupe key or title>` | by inbox type, below | open inbox items in that scope | no open item is left in the group |
| `progress:<run>` | `progress` | a run's step | the run ends, or 24 hours pass without an update |
| `progress:plan:<ws>` | `progress` | a plan checklist change | 24 hours pass without an update |
| `progress:queue:<ws>` | `progress` | a work queue item started | the queue item finishes, or 24 hours pass without an update |
| `done:<run or ws>` | `done` | a run completed, or a worktree finished | 24 hours pass without an update |

Two rules sit across the table:

- A `lock-wait` situation turns `stuck` after 30 minutes.
- A `progress` or `done` situation is one per subject and is replaced in place when its subject reports again.

A permission the [permission policy](README.config.md#permission-policy) or the hang guard decided in the same batch that asked for it was never shown to a person. Both lines drop out of the digest.

### Inbox and ask mapping

Inbox items come from the stored items of each scope (global, project and workspace), never from the derived rows `inbox list --include-derived` computes, so one cause is not counted twice. Items with the same type and the same `dedupe_key` (the title when there is none) in a scope are one situation, and its `count` is the number of items.

| Inbox type | Class |
|---|---|
| `alert` | `need` |
| `review_request` | `default` |
| `todo`, `note`, any other type | `fyi` |

A `review_request` whose run has ended, or is unknown, is not counted: the review it asked for is no longer wanted. Asks are `default`, one situation for each open ask. An ask's `first_seen` is the time it was asked, so its age counts from then, not from when the digest first saw it. Every other situation keeps `first_seen` as the time the digest first saw it.

### States

| State | Meaning |
|---|---|
| `open` | Waiting on someone, or running |
| `deferred` | Set aside by the person. Nothing in this release sets it; the state is reserved |
| `handled` | Resolved. A situation that opens again after it is handled is a new situation with a new `id` |

A handled situation is kept for 24 hours (by `last_seen`) and then removed from the file. A `--since` cursor older than that no longer lists it.

Counts cover open situations only. They ignore `--class` and `--since`, so a filtered reader still sees the whole picture.

## JSON

```json
{"schema_version":1,"ok":true,"cursor":"d1.42",
 "situations":[{"id":"s_3f9a1c7d02be","class":"stuck","key":"run-stuck:wr_2612060332095qgm:failed_check",
   "workspace":"myapp","refs":{"run":"wr_2612060332095qgm","pane":null,"ask":null,"inbox":[],
   "request_seq":null,"boot_id":null,"agent_id":null},
   "reason":"failed_check","count":1,"first_seen":"2026-12-05T14:02:11.120Z","last_seen":"2026-12-05T14:02:11.120Z",
   "state":"open","notified_at":null,"rev":42}],
 "counts":{"stuck":1,"need":0,"default":0,"fyi":0,"progress":0,"done":0}}
```

| Field | Meaning |
|---|---|
| `schema_version` | `1` (the `digest` capability's revision) |
| `ok` | `true` |
| `cursor` | `d1.<revision>` for the state this document describes; pass it as `--since` to read only later changes |
| `situations` | The situations kept by `--since` and `--class`, oldest change first (by `rev`, then `key`). Without `--since`, every situation that is not handled |
| `counts` | Open situations in each of the six classes, every class present |

A situation:

| Field | Meaning |
|---|---|
| `id` | `s_` and 12 hex digits, from the key and `first_seen` |
| `class` | One of the six classes |
| `key` | The cause, as in the table above |
| `workspace` | The workspace it belongs to, or `null` |
| `refs` | `run`, `pane`, `ask`, `inbox` (item ids, `[]` for none), `request_seq`, `boot_id` and `agent_id`; the ones that don't apply are `null`. `agent_id` is how a permission is resolved |
| `reason` | A short text: the stuck reason, the tool a permission is for, an ask's question, an inbox title. Control characters are replaced and it is cut to 200 characters |
| `count` | How many times the event repeated, or how many inbox items the group holds |
| `first_seen`, `last_seen` | ISO 8601 UTC with milliseconds. The event's own time when it has one; `last_seen` never goes back |
| `state` | `open`, `deferred` or `handled` |
| `notified_at` | Always `null` for now: nothing notifies yet |
| `rev` | The revision at which the situation last changed |

## Follow

`digest --follow --json` folds once, prints `follow_started`, then folds a batch every 0.25 seconds and prints one line for each change. The lock is held for one batch at a time, never across the wait.

| `type` | Fields |
|---|---|
| `follow_started` | `at`, `cursor`, `counts` |
| `situation_opened` | `situation`, `cursor` |
| `situation_updated` | `situation`, `cursor` |
| `situation_resolved` | `situation` (now `handled`), `cursor` |

`situation` is the whole situation as it stood after that change. `cursor` is `d1.<revision>` after the batch that made it, so a follower can save the last one and later run `digest --json --since CURSOR` to read what it missed.

`--follow --class LIST` prints only the `situation_*` lines whose situation's class is in `LIST`. The counts in `follow_started` are not filtered. The filter is the situation's class after the change, so a follower does not learn when a situation leaves its class (a `stuck` situation that becomes `fyi` is not printed to `--class stuck`).

`--follow --since CURSOR` prints, right after `follow_started`, one catch-up line for every situation whose `rev` is above the cursor, oldest change first, so a client that resumes from its last cursor misses nothing; then it goes live. A catch-up line can't tell opened from updated, so it is `situation_updated`, or `situation_resolved` for a handled situation, and its `cursor` is the current one. `--class` filters the catch-up lines too. A cursor that isn't `d1.<revision>` is `invalid_cursor`, raised before anything is printed.

A follower exits 0 on SIGINT or when its reader closes the pipe; those are the only two ways it ends with exit 0. SIGTERM ends it by signal, so a supervisor should not read its status as a clean exit. A file it can't read stops it with an error: it prints one final line with no `type` and `"ok":false` (the error document) and exits non-zero.

Without `--since`, a follower gets only `follow_started`, whose `counts` say how many situations are already open, not which. A client that needs them should run one-shot `digest --json` first, or pass `--since`.

## Cursor

`d1.<revision>` names a revision of the digest's state. The revision goes up by one each time a fold changes the situations, so `--since d1.40` lists every situation whose `rev` is above 40. The cursor belongs to `digest`; it is not an [`events`](README.events.md) cursor and `events --since` refuses it. A cursor that isn't `d1.` followed by digits is `invalid_cursor`. A damaged or reset state file restarts the revision at 0, so a client holding a higher `d1.N` cursor than the one it now reads should treat the lower cursor as a reset and re-read without `--since`.

## How it is kept

The state is one file, `~/.local/state/workspace/.digest/situations.json` (under `XDG_STATE_HOME` when set). It holds the situations, the revision and the position in the event streams the next run resumes from, so a situation and the position it was folded to are always written together in one atomic write. There is no separate cursor file. Writes take a lock, so `--follow`, `--strip` and one-shot runs never overwrite each other.

The file is derived data. A file that is missing or can't be parsed reads as empty, and the next run rebuilds it from the stores.

Each run reads the lines written since the stored position and folds them in. For each line it re-reads the thing the line names (the run, the workspace's asks, the inbox scope, the queue or the pane), so a situation reflects the stores and not only the event. Pane states come from the workspace's agent daemon and are left out when a daemon can't answer.

A pause writes no event when the run's state fingerprint does not change, so a `run-paused:` situation can first appear at a full re-read.

`workspace cockpit` reads the saved file without folding for its first frame, then folds on a thread; see [`cockpit`](README.cockpit.md#how-it-stays-live).

A run does one full re-read of everything the digest watches, resolving situations the stores no longer back, when:

- there is no stored position (the first run, which reads the retained logs from the start), or the stored one can't be read;
- a `gap` line came, because the stream lost lines (a cursor older than what is kept);
- the stream opened on a gap that left nothing to read. The digest remembers the position it reconciled for (the exact position it saved), so the same gap reconciles once;
- the last full re-read, kept as `last_reconciled_at`, is missing (a file from an older version) or more than 10 minutes old. `--strip` never does this one.

A `worktree_finished` event (kill, finish, prune) resolves that workspace's permission and `waiting` situations. A plain `stop` clears them at the next full re-read (at most 10 minutes). Asks, inbox groups and queue holds stay open as long as their stores hold them. `kill` and `prune` close the workspace's asks and inbox items, but not its queue items; `workspace cleanup --leftovers` closes all three once the workspace is gone.

## Limits

- `lock-wait` keys name the repository, not a path. Two repositories with the same name share a key, so one's lock wait can open, update or resolve the other's.
- `--strip` skips the pane read. A `waiting` situation that only a pane read would open appears at the next one-shot run.
- Events rotated out before the first run are never read; the full re-read covers what the stores still hold.

## Examples

```sh
# What needs me, in the status bar
workspace digest --strip

# Everything that blocks a person, for a program
workspace digest --json --class stuck,need

# Watch changes as they happen
workspace digest --follow --json

# What changed since a cursor, handled situations included
workspace digest --json --since d1.40
```
