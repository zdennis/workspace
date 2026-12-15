# workspace work

List every piece of work in progress as one list of items: a workspace's goal (with its newest going workflow run), further runs and queued work items. Each item has a state, the reason for it, its tmux pane and the actions that move it on. The list is read from saved state and the agent daemons' sockets; it never takes the digest lock, never folds the event streams and runs no git.

To watch this list live on one screen and act on it, use [`cockpit`](README.cockpit.md). `--json` stays the document for programs.

## Usage

```sh
workspace work [--since WINDOW] [--project NAME] [--json]
```

## Options

| Option | Description |
|--------|-------------|
| `--since WINDOW` | Keep the items whose `reason.since` is at or after the cutoff; items with no timestamp are kept. `WINDOW` is a look-back (`90s`, `5m`, `2h`, `3d`, `1w`) or an ISO-8601 time (`2026-12-06T09:00:00Z`). A digest cursor (`d1.4`) is not accepted |
| `--project NAME` | Only the workspaces of this project: its members and the workspaces of going runs that belong to it, plus the project's own work queue (`work-queue --project`) |
| `--json` | One document (below) |

A bad `--since`, an empty `--project` or a leftover argument is a usage error (exit 1, code `usage`). An unknown project is `unknown_workspace`.

## Default scope

Without `--project`, every workspace that has a going workflow run, a work queue file, an active task or a plan file. The list is not narrowed to the current workspace. Every project's own work queue (the one `work-queue --project` reads) is read as well, and its items are listed with a null `workspace`.

## JSON

```json
{
  "schema_version": 1,
  "ok": true,
  "items": [
    {
      "id": "goal:my-app",
      "kind": "goal",
      "project": "my-app",
      "workspace": "my-app",
      "title": "Add the export",
      "state": "needs_you",
      "reason": {"code": "waiting_you", "text": "...", "since": "2026-12-06T09:00:00Z", "source": "run"},
      "run": {"id": "wr_...", "workflow": "rpiv", "node": "plan", "attempt": 1, "loops": {"verify->implement": 2}, "dots": "..."},
      "tmux": {"socket": {"kind": "default", "value": null}, "session": "my-app", "pane": "%12"},
      "holds": [],
      "blocked_by": [],
      "actions": [{"label": "Approve the plan", "argv": ["workspace", "workflow", "approve", "wr_..."], "needs": []}]
    }
  ],
  "dormant": 3,
  "digest": {"cursor": "d1.0", "counts": {"stuck": 0, "need": 0, "default": 0, "fyi": 0, "progress": 0, "done": 0}},
  "warnings": [],
  "complete": true
}
```

Items are ordered by state (the order below), then workspace, then id.

### States

| State | Meaning |
|-------|---------|
| `needs_you` | A person has to act: a run waits for approval or an answer, a goal is stuck or waits on a person, a queue item is held |
| `running` | An agent or a workflow step is working on it, or a queue item is starting or active |
| `waiting` | It waits for something that is not a person: a lock, CI or an agent |
| `queued` | A queue item waits its turn |
| `done` | A run has ended, or the goal is done |
| `dormant` | A goal with nothing moving it (stopped, idle or none). Dormant items are counted in `dormant` and not listed in `items` |

States come from the rules that already exist ([`workflow status`](README.workflow.md), `goal show`, the work queue); `work` does not re-derive them.

### Kinds and ids

| Kind | Id | What it is |
|------|----|------------|
| `goal` | `goal:<workspace>` | A workspace's goal. When the workspace has a going run, its newest run is part of this item (`run` block) |
| `run` | `run:<run id>` | A further going run in the same workspace |
| `queue` | `queue:<workspace>:<item id>` or `queue:@<project>:<item id>` | A work queue item of a workspace's queue, or of a project's queue (`work-queue --project`). One whose run is already shown as an item is not listed twice |
| `task` | | Reserved for a future backlog. No item has this kind yet |

`project` is the project's name, or null when it can't be found. An item of a project's queue has `project` set and `workspace` null.

Every queue item also carries these fields, which a program can use to act on the queue (they are additive; no other item has them):

- `queue`: `{"workspace": NAME}` or `{"project": NAME}`, the queue the item sits in.
- `position`: its 1-based place in that queue, the current item counted, as [`work-queue list`](README.work-queue.md) counts.
- `queued_ahead`: how many queued items come before it. `work-queue move --top` changes something only when this is above 0.
- `queue_revision`: the queue's revision, for `work-queue move --if-revision`.

`run` is null for an item with no run; a queue item with a run carries only `run.id`. `holds` is reserved and always empty. `blocked_by` lists what an item waits for, each entry with a `kind`: `lock` (`resource`, `holder`) for a run waiting on a lock, and `queue_item` (`id`, `title`, `until`, `state`, and `commit` when it waits for that commit to reach the default branch) for a queued item that needs another item; `state` is as in the `blocked_by` of [`work-queue list --json`](README.json.md#work-queue), `on_hold` for a needed item that is on hold. See [Queue items with needs](#queue-items-with-needs).

### Queue items with needs

A queued item that a person put on hold (`work-queue hold`) keeps `state: "queued"`, with `reason.code` `on_hold`, a `reason.text` that says it is on hold, the time it was put on hold as `reason.since` and the `release` action first, whatever its needs say.

A queued item that [needs other items](README.work-queue.md#items-that-need-others) keeps `state: "queued"`. While a need is unmet, its `reason.code` is `need_waiting` (the item needed is queued, running or its commit is not on the default branch yet) or `need_failed` (it ended as anything but `succeeded`, was removed, or has no recorded commit to check), and `reason.text` says which. The verdict is worked out each time you read, never stored. Merges are judged from the commits a work-queue pass has already seen, since no git runs here, so a merge no pass has seen yet shows as `not_merged`. When the history of finished items can't be read, the items are still listed with their plain `queued` code, and `warnings` names the source `queue_history`; read only when a queued item has needs.

### Actions

Each action is `{label, argv, needs}`. `argv` is `["workspace", ...words, ...args]`, ready to run. When `needs` is not empty, the caller appends one value per entry, after the entry's `flag` unless the flag is null, as [`workflow status`](README.workflow.md) documents; no placeholder is ever in `argv`.

### `--since`

`--since` filters the listed items by `reason.since`: an item is kept when that time is at or after the cutoff. An item with no `reason.since` (a goal with no run takes its plan file's modification time, and has none without a plan) or one whose time can't be read is kept, so work is never hidden for lack of a timestamp. `dormant` is not affected.

### `tmux`

A project queue item (`queue:@<project>:<id>`) belongs to no workspace, so its `tmux` block is all null: `socket`, `session` and `pane`.

### `digest`

`digest.cursor` and `digest.counts` are the digest's own, read from its saved file without the lock (see [`digest`](README.digest.md)). Use the cursor with `digest --since` to read what changed. Every count is zero and the cursor is `d1.0` until `workspace digest` has run once.

### `warnings` and `complete`

A source that could not be read is skipped and the rest kept. `warnings` names each one: `{"workspace", "source"}` for one workspace's `goal`, `queue`, `queue_history`, `tmux` or `project`, `{"project", "source": "queue"}` for a project queue that could not be read (or `"queue_history"` when its history could not be, which leaves the needs of its items unjudged), `{"source"}` alone for a read every workspace shares (`runs`, `marks`), and `{"source": "digest"}` for an unreadable digest file. `complete` is false when there is any warning. A caller that acts on the list should check it.

### Following changes

The agent daemon writes a `work_changed` line to the event log when an item is new, changes `state` or `reason.code`, or is gone (`state: "gone"`). A line with `state: "dormant"` names an item that `work --json` counts but does not list. Read them with `workspace events --types work_changed`, and refetch `work --json` for the item. See [`events`](README.events.md).

### Not in the document

- Delivery (pushed, merged) is not judged, since that needs git. Use `workspace goal show` for it.
- A `watch` block (the sweep and daemons) is reserved and absent.
- `digest` replaces the design's `mail` and `cursor`.
- `reason.detected_at` is not given yet; it belongs with the sweep (item 11).
- There is no item-level `needs`: each action carries its own `needs`.
- `blocked_by` lock entries are `{kind: "lock", resource, holder}`, read from a lock reason; queue entries are as above.
- `holds` is always empty today.
- `run.loops` maps each loop key (`STEP->GOTO`) to the run's count, the same counts `workflow graph --run --json` puts on its `fail` edges. It is `{}` for a run with no stored definition or no loops.

## Readable output

One line per item: state, id, title and reason code. Then a warning line for each warning, and a last line with the dormant count and the digest's cursor and counts, for example `3 dormant. Digest d1.0: all clear.`

## Examples

```sh
workspace work                          # one line per item
workspace work --json --project my-app  # one project's items, for a program
workspace work --json --since 2h        # what changed in the last two hours
```
