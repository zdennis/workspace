# workspace next

A cross-workspace rollup of what to do next: one block per workspace in scope, its items that wait for a person first, each row its state, reason code and the next action's command line. It builds the items through the same reads as [`work`](README.work.md) — it never re-derives a state or an action, never takes the digest lock and runs no git.

To watch this live on one screen and act on it, use [`cockpit`](README.cockpit.md). `--json` stays the document for programs.

## Usage

```sh
workspace next [--name WORKSPACE] [--project NAME] [--all] [--json]
```

## Options

| Option | Description |
|--------|-------------|
| `--name WORKSPACE` | Only this workspace |
| `--project NAME` | Only the workspaces of this project: its members and the workspaces of going runs that belong to it |
| `--all` | Every workspace: each project's members and in-project going-run workspaces, plus every going run's workspace, even one whose workspace belongs to no project, so a run waiting on a person cannot vanish |
| `--json` | One document (below) |

An empty `--project`, more than one scope flag or a leftover argument is a usage error (exit 1, code `usage`). An unknown project or workspace is `unknown_workspace`; the default scope — and a bare `--project` — run from a directory that belongs to no workspace is `not_in_workspace`.

## Default scope

Without a scope flag, the current workspace's project: its members' workspaces plus the workspaces of its going runs.

## JSON

```json
{
  "schema_version": 1,
  "ok": true,
  "workspaces": [
    {
      "workspace": "my-app",
      "project": "my-app",
      "items": [
        {
          "id": "goal:my-app",
          "kind": "goal",
          "project": "my-app",
          "workspace": "my-app",
          "title": "Add the export",
          "state": "needs_you",
          "reason": {"code": "waiting_you", "text": "...", "since": "2026-12-06T09:00:00Z", "source": "run"},
          "actions": [{"label": "Approve the plan", "argv": ["workspace", "workflow", "approve", "wr_..."], "needs": []}]
        }
      ]
    }
  ],
  "dormant": 3,
  "warnings": [],
  "complete": true
}
```

`workspaces` is sorted by workspace name. Each workspace's items are ordered `needs_you` first, then by the [`work`](README.work.md) state order (`running`, `waiting`, `queued`, `done`), then id. Each item's `actions` array is its suggested next actions, the first entry the next one; an item with none lists `actions: []`. Items whose state is `dormant` are counted in `dormant` and left out of `items`.

A workspace with nothing in flight is still listed, with `items: []` — it is not dropped.

Items have the same shape as in [`work`](README.work.md), so a queue item also carries `queue`, `position`, `queued_ahead` and `queue_revision`. `next` leaves out project queues, since they belong to no workspace; [`work`](README.work.md) shows them (`queue:@<project>:<id>`, null `workspace`).

### `warnings` and `complete`

The same rule as [`work`](README.work.md): a source that could not be read is skipped and the rest kept. `warnings` names each one: `{"workspace", "source"}` for one workspace's own reads, `{"source"}` alone for a read every workspace shares (`runs`, `marks`). `complete` is false when there is any warning. A caller that acts on the rollup should check it.

## Readable output

One block per workspace: the workspace's name on its own line, then one indented line per item — the state (`needs_you` reads `needs you`, so a person-waiting row stands out), the id, the title, the reason code and the first action's command line, each need shown as the flag a person supplies and an upper-case placeholder where its value goes. A workspace with nothing in flight gets one clear line rather than being dropped. Then a warning line for each warning, and a last line with the dormant count, for example `3 dormant. all clear.` When nothing is in flight anywhere, one line: `Nothing in flight.`

## Examples

```sh
workspace next                       # what to do next in this workspace's project
workspace next --all                 # every workspace, even one no project owns
workspace next --json                # for a program: the whole rollup as one document
```
