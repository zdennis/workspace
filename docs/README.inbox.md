# workspace inbox

A durable list of things that need a person. Agents, scripts and outside tools post items; the person (or the app) reads them. Items live in one of three scopes: a workspace, a project (all worktrees of one repository), or global.

## Usage

```sh
workspace inbox add TITLE [--type TYPE] [--body TEXT | --body-file PATH|-] [--source-kind K] [--source-ref R] [--source-url URL]
                          [--dedupe-key KEY [--reopen]] [--expires DURATION|ISO] [--note REL] [--link-pane P] [--link-plan-task T] [--link-pr N] [--link-run R]
                          [--as-user] [scope] [--json]
workspace inbox add --from-json PATH|- [--json]
workspace inbox list [--state S[,S]] [--type TYPE] [--all] [--include-derived] [scope] [--json]
workspace inbox show ID [scope] [--json]
workspace inbox edit ID [--title TEXT] [--body TEXT | --body-file PATH|-] [--expires DURATION|ISO | --no-expires]
                       [--link-pane P] [--link-plan-task T] [--link-pr N] [--link-run R] [scope] [--json]
workspace inbox done ID... [scope] [--json]
workspace inbox done --dedupe-key KEY [scope] [--json]
workspace inbox dismiss ID... [scope] [--json]
workspace inbox dismiss --dedupe-key KEY [scope] [--json]
workspace inbox reopen ID... [scope] [--json]
workspace inbox snooze ID... (--until ISO | --for DURATION) [scope] [--json]
workspace inbox ack DERIVED_ID... [scope] [--json]
```

Scope: at most one of `--name WORKSPACE`, `--project NAME|PATH`, `--global`. Every flag accepts the `--flag=value` form. `workspace inbox VERB --help` prints the page of one subcommand, with its options and examples.

## Examples

```sh
workspace inbox add "Check the deploy" --type todo
workspace inbox add "CI failed" --type alert --source-kind github_check --global --json
workspace inbox list --all --state open,snoozed
workspace inbox list --all --name api
workspace inbox list --all --include-derived --json
workspace inbox show a1b2c3d4e5
workspace inbox done a1b2c3d4e5 f6a7b8c9d0
workspace inbox dismiss a1b2c3d4e5 --json
workspace inbox add "CI failed" --type alert --dedupe-key github_check:zdennis/api:rspec:9f3c2e1 --global
workspace inbox done --dedupe-key github_check:zdennis/api:rspec:9f3c2e1 --global
workspace inbox reopen a1b2c3d4e5
workspace inbox snooze a1b2c3d4e5 --for 2h
workspace inbox snooze a1b2c3d4e5 --until 2026-10-20T09:00:00Z --json
```

## Adding from JSON

`add --from-json PATH|-` takes the whole item from one JSON object, read from a file or stdin (64 KB at most). Use it alone: a title, scope flag or item flag with it is a `usage` error; only `--json` goes with it. The output is the same as `add`.

```sh
echo '{"title":"CI failed","type":"alert","source":{"kind":"github_check","ref":"api#412"},"scope":{"kind":"global"}}' \
  | workspace inbox add --from-json - --json
```

| Key | Value |
|---|---|
| `title` | Required string |
| `type`, `body`, `expires_at` | Strings; the same rules as `--type`, `--body`, `--expires` (`expires_at` may be a duration or an ISO 8601 time) |
| `source` | Object with `kind`, `ref`, `url` |
| `links` | Object with `pane`, `plan_task`, `run_id` (strings) and `pr` (a positive integer) |
| `scope` | `{"kind": "global"}`, or `{"kind": "workspace" or "project", "name": "..."}`; left out, the workspace of the current directory |
| `note` | Object with `path` (a string): the same as `--note` |
| `dedupe_key` | A string or `null`; a string makes the add an upsert (see Dedupe). `--reopen` has no key here: to reopen a resolved item by key, use the flag form |

Any other key, a value of the wrong type, a non-object, invalid JSON or UTF-8, or input over 64 KB is `invalid_inbox_item` (`details.field` names the key, such as `state` or `source.host`; `json` for the document itself). Every field then passes the checks in the table below, and nothing is written when one fails.

## Dedupe

`add --dedupe-key KEY` (or `dedupe_key` in `--from-json`) adds an item once per key and scope, so a poster that repeats itself never duplicates. A key is 1 to 200 characters of `A-Z a-z 0-9 . _ : / # @ -`; anything else is `invalid_inbox_item` with `details.field` `dedupe_key`. The outcome says what happened:

| Outcome | When | What changes |
|---|---|---|
| `created` | No item in the scope holds the key | A new open item |
| `updated` | An open or snoozed item holds it | `title`, `body`, `source`, `links`, `expires_at` and `updated_at` (a field the repeat leaves out is cleared; every repeat stamps `updated_at` and writes `inbox_changed`; `type` is not changed); `id`, `state` and `snooze_until` stay |
| `suppressed` | A done, dismissed or expired item holds it | Nothing: a person who dismissed an alert is not nagged. The row carries the existing item |
| `reopened` | As `suppressed`, with `--reopen` | The item opens with the new fields |

The check and the write happen under one lock, so two processes upserting one key leave one item. A CI failure should key on the check and the head SHA (`github_check:<repo>:<check>:<sha>`): a new push that fails again is a new key. `--reopen` without `--dedupe-key` is a `usage` error.

`done --dedupe-key KEY` and `dismiss --dedupe-key KEY` resolve the item holding the key, which is how a poster clears its own alert. They take no ids. Unlike `done ID`, which searches every scope, the scope is the one `add` uses (a scope flag, else the workspace of the current directory, else `not_in_workspace`). The single row has `dedupe_key` and the item's `id`; with no match it is `unchanged` (`id` and `item` are `null`) and the exit code is 0, so a retry is safe.

## Items the built-in plays post

The built-in `plan-review` play posts its verdict as one item per verdict. workspace-ui and scripts may match on these keys:

| Verdict | `dedupe_key` | `type` | Title |
|---|---|---|---|
| Blocking issues | `plan-review:WS:blocking` | `review_request` | Plan review: blocking issues |
| Passed | `plan-review:WS:passed` | `note` | Plan review passed |

`WS` is the workspace name. `source.ref` holds the 8-hex plan revision the reviewers read (`plan status --json` `revision`), `source.kind` is `agent`, and `note.path` is `plan-review.md`. The play posts the new verdict first (with `--reopen`), then runs `done --dedupe-key` on the other key, so a crash between the two leaves both items open and never none. The close step leaves only the latest verdict open. A blocking verdict never records a failed spine check, so an earlier passed check on the plan stage stays. Do not match on the titles.

## Items the agent daemon posts

When the agent daemon gives up recovering an agent from an API error, it posts one `alert` item to the workspace: `dedupe_key` `agent-recovery:SESSION_ID`, `source.kind` `session`, `links.pane` the pane id, and a body that names the reason (`attempts_exhausted`, `not_retryable`, `cannot_restart`, `fresh_conversation`, `deferred` or `unconfirmed`; see [`agentd`](README.agentd.md#recovering-from-an-api-error)). The daemon marks it `done` when a later turn of that session completes.

### Permission requests

When a coding agent's permission request is left to the person, the daemon posts one `alert` item to the workspace, as long as some layer sets an `agent.permissions` key (see [the permission policy](README.config.md#permission-policy)): the policy answered `ask`, or it decided nothing, for a broken setting too. A request the policy allowed or denied posts nothing. Claude Code's request and Codex's approval prompt both do. The `dedupe_key` is `permission:<workspace>:<pane id>:<agent id or main>`, so a pane's sub-agents each get an item; `links.pane` is the pane id; the title is `<workspace> pane <pane id>: <tool> needs permission`; the body is the first line of the call's input summary (never the raw input), `Escalated by rule: <rule>` or `No rule decided it.`, and the sub-agent's id when there is one. It is marked `done` when the agent's next event shows the wait is over, and the daemon's scan closes one whose pane no longer waits, for a dialog answered with no hook, after 30 seconds. While the item is open or snoozed, the pane's derived `pane_waiting` row is hidden (see [Derived items](#derived-items)). A review pane gets the item too, but no `alerts.notify` command runs for it, as for any review pane.

### Items a workflow run posts

A workflow run posts two kinds of item to its workspace, both with `links.run_id` set to the run's id: a `review_request` for a finished review round (see [Reviews](README.workflow.md)), and the `alert` with `dedupe_key` `workflow-guard:RUN:config_changed` when a guarded step finds the repository's config changed. When the run ends as `completed`, `failed` or `cancelled`, each of its open or snoozed `review_request` and `alert` items in the run's workspace is moved to `done` with `resolved_by` `{"kind":"run_ended"}` and `done_reason` `run_ended`, and one `inbox_changed` event with `change` `resolved` and `done_reason` `run_ended` is written per item. A done, dismissed or expired item, and an item of another type or without that `links.run_id`, is left as it is. A run that is only parked or waiting keeps its items. `workflow sweep` closes items of runs that ended before this existed, once; see [Sweeping stopped runs](README.workflow.md#sweeping-stopped-runs).

## Retention

A scope holds at most 500 items in `open` or `snoozed`. A write that would make the 501st (an `add`, a `created` or `reopened` upsert, or a `reopen`) is refused as `inbox_full` (`details.scope`, `details.limit`) and changes nothing; resolve some items first. Only the newest 200 `done` or `dismissed` items per scope are kept: every write drops the older ones, oldest `resolved_at` first (an item without one counts as oldest). Items are dropped without an event, and a dropped item forgets its `dedupe_key`: a poster that repeats an alert resolved more than 200 resolutions ago creates a new item.

## Scope

| Command | Without a scope flag |
|---|---|
| `add` | The workspace detected from the current directory; outside any, `not_in_workspace` |
| `list` | Open items of the current workspace, its project and the global list; outside a workspace, the global list. `--all` reads every scope that has a file; `--all --name WS` reads that workspace, its project and the global list; `--all` with `--project` or `--global` is refused (usage error) |
| `show` | Searches every scope for the id; `ambiguous_inbox_item` if it is in more than one |
| `edit` | As `show`: searches every scope; `ambiguous_inbox_item` if the id is in more than one |
| `done`, `dismiss`, `reopen` | As `show`, once per id; an id in more than one scope is that row's `ambiguous_inbox_item` failure, so pass a scope flag |

A project is keyed by the realpath of its git common dir, so two clones with the same name stay apart.

## Derived items

`list --include-derived` adds rows worked out at read time from state the CLI already owns, so one read answers "what needs me". They are never stored, and they follow the rules of workspace-ui's needs-you queue:

| `kind` | `id` | `fingerprint` | Counted when |
|---|---|---|---|
| `ask` | `ask:<workspace>:<ask id>` | `asked_at` | A `workspace ask` question is open |
| `pane_waiting` | `pane:waiting:<workspace>:<pane id>` | the pane's `state_since` | The agent daemon reports the pane `waiting` (a permission prompt); a pane in a review window gives no row, its run's `workflow_waiting_you` row stands for it |
| `plan_blocked`, `plan_stalled` | `plan:<state>:<workspace>` | the plan file's `updated_at`, else its current task id | `plan status` would say `blocked` or `stalled` |
| `workflow_waiting_you` | `workflow:waiting_you:<run id>` | `<step>:<since>` | A run waits at a step's gate for `workflow approve`, or its review round stopped (`review_incomplete`, `review_rejected`, ...) or its review pane waits on a permission prompt (review panes get no `pane_waiting` row; a question holding a run is already its question's row) |
| `workflow_undelivered` | `workflow:undelivered:<run id>` | `<step>:<since>` | A step's line never reached an agent (while the agent in its pane [looks hung](README.workflow.md#a-hung-turn-in-status), the body leads with that): the run's reason is a `dispatch` one, `waiting_you` (`not_started`, `parked_timeout`) or a stored `pane_gone`. A dispatch that ended in `pane_busy` shows here too, with the same reason. Not while a `workflow resume` is parked (a live park shows no row), and a park that ran out at a waiting gate keeps the gate row. Body is the reason's `message`; `links.run_id`, `links.step`, `links.attempt` |
| `workflow_failed_check`, `workflow_waiting_lock`, `workflow_budget_spent`, `workflow_run_timed_out`, `workflow_stalled`, `workflow_idle` | `workflow:<code>:<run id>` | `<step>:<attempt>:<since>` | The same runs `workflow status --needs-me` lists, with that command's rule (nothing separate): a going run whose step failed its check, whose lock wait is past 30 minutes (a shorter one clears by itself and has no row), that waits with `budget_spent` (its token budget is used, see [Token budgets](README.workflow.md#token-budgets)), that waits with `run_timed_out` (its time limit is used, see [Run timeouts](README.workflow.md#run-timeouts)), or that is `stalled` or `idle` (the sweep's mark, or a turn over unseen). A run with another reason keeps its own row (gate, undelivered step, the pane's prompt or the question). Title names the step and, for a check or stall, its code or cause (escaped); body is null. `links.next_action` is the run's first suggested command as data, a [next action](README.json.md#next-actions), `{action, args, needs}` as `workflow status --json` gives it (null for a bare cancel on a lock wait): a suggestion for a person who has read the run, which nothing runs, and `needs` lists what must be added (such as `--extra-attempts`); also `links.run_id`, `links.step`, `links.attempt`. A later failure, wait or stall of the run has a new fingerprint, so an `ack` or `snooze` covers one episode |
| `lock_stale` | `lock:stale:<namespace sha1[0,12]>:<lock>` | the holder's `acquired_at`, plus its `idle_since` when idle | A held lock has a live waiter and its holder is gone, or is an agent idle past `locks.idle_grace`; never a dev environment holder or one being cleared |

A `workflow_waiting_you` row also has `links.step` and `links.attempt` (the gate's `current.step` and `current.attempt`) and `covered_by` (only on these rows, absent on every other derived row): the id of the one open or snoozed stored `review_request` in the same workspace that an agent session posted (`created_by.kind` and `source.kind` both `agent`), that links the gate's run, and whose `links.step` and `links.attempt` equal the gate's; otherwise `null` (none, two or more for the run, or one at another step or attempt). The row stays in `--json`, so a client can fold the two; the text output leaves a covered row out.

A pane with an open stored `permission:<workspace>:<pane>:` item (an escalated permission request) has no `pane_waiting` row while that item is open or snoozed, since the item already says it waits and a snooze means the person wants the pane quiet; a done or dismissed item hides nothing.

Each derived row has `"derived": true`, `type` `alert`, `state` `open`, `kind`, `fingerprint`, `scope` (the workspace; a lock's project), `title`, `body` (the question or the waiting message, as data), `links` and `created_at`/`updated_at` (when the episode began). The fingerprint changes with each new episode: a new question, a new wait, a new lock holder.

`ack DERIVED_ID...` hides a derived row until its fingerprint changes, and `snooze DERIVED_ID... (--until | --for)` hides it until a time (or until the fingerprint changes, whichever comes first). Both store `{id, fingerprint, acked_at}` (plus `until` for a snooze) in `.inbox/acks.json` beside the scope files, written the way the scope files are (`flock`, temp file, `rename`); `list --include-derived` leaves out a row whose id and current fingerprint match an entry, and a new episode (a new wait, plan state, lock holder) has a new fingerprint and shows again. Entries are dropped on the next write to the file: acks older than 30 days, snoozes past their `until`. The row must be one a derived source produces right now, because the fingerprint comes from it: without a scope flag `ack` and `snooze` read every workspace and project (as `show` searches every scope), and an id nothing produces (a pane that stopped waiting, a stored item's id) is a `failed` row with `unknown_derived_item`. An `ask:` id is a `failed` row with `use_ask_answer`: a question leaves the inbox when it is answered. `snooze` takes stored and derived ids together. Outcomes are `acked` (or `snoozed`), `unchanged` (the same fingerprint, and for a snooze the same time, is already stored) and `failed`; the row's `item` is the derived row. A change writes one `inbox_changed` event (`change` `acked` or `snoozed`, `id` the derived id, `state` `open`). An acks file that can't be read shows every row with an `inbox_store_unreadable` warning on `list`, and fails the write as `inbox_store_unreadable`.

Rows come only for the scopes `list` reads: the current workspace (and its project's locks) by default, the one named by `--name`, the project's locks with `--project`, none for `--global`, and with `--all` every configured workspace and project in the catalog. They are added only when the listed states include `open` and `--type` is absent or `alert`; without the flag, no daemon, plan, workflow or lock is read.

A source that can't be read adds a warning and no rows, never an empty answer: `daemons_unavailable` (with `workspace`; a daemon of a running workspace did not answer within 1s; the daemons are read in parallel), `tmux_unavailable` (every daemon is asked), `questions_unreadable`, `plan_unreadable`, `workflow_unreadable` and `locks_unreadable` (with `project`).

## Item

| Field | Rules |
|---|---|
| `title` | One line, 1 to 200 characters |
| `body` | Up to 8192 characters; newlines and tabs allowed. `--body-file` reads at most 64 KB |
| `type` | `todo` (default), `alert`, `note`, `review_request` |
| `source.kind` | `jira`, `github_pr`, `github_check`, `session`, `agent`, `cli`, `user`; default follows `created_by.kind` |
| `source.ref` | Up to 200 characters |
| `source.url` | `https://` only |
| `links` | `pane`, `plan_task`, `run_id` up to 64 characters; `pr` a positive number |
| `done_reason` | Why an item was moved to `done`: `run_ended` when a workflow run's end resolved it (see [Items a workflow run posts](#items-a-workflow-run-posts)); `workspace_killed` (`kill`, `finish`), `workspace_pruned` (`prune`) or `workspace_gone` ([`cleanup --leftovers`](README.cleanup.md#leftovers-of-gone-workspaces)) when its workspace's end did; else `null`; `null` in any other state, and `reopen` clears it. An item stored before the field existed has no `done_reason` key |
| `expires_at` | From `--expires`: a duration such as `2h` or an ISO 8601 time in the future. Once passed, the item reads as `dismissed` with `resolved_by` `{"kind":"expiry"}` and `resolved_at` set to the expiry time |
| `note.path` | From `--note REL`: a Markdown file in the workspace's notes directory, so a client can open it. `REL` is at most 4 segments of letters, digits, `.`, `_` and `-`, each at most 255 characters and none starting with a dot, ending in `.md` or `.markdown`; it must exist as a regular file whose real path is the notes directory plus `REL` (a symlink inside the directory or a case mismatch is refused). It needs a workspace scope (detected or `--name`); a project or global scope is refused. Any refusal is `invalid_inbox_item` with `details.field` `note.path` and a `details.reason`. The check is advisory: the app checks again when it opens the note. Stored as `{"path": REL}`, or `null`; a repeat of a dedupe key without `--note` clears it. `edit` can't change `note` yet: use a dedupe upsert (`add --dedupe-key KEY --note REL`) to change it. A notes directory inside the checkout is deleted by `finish` and `kill`, with the note, so `add` prints a warning on stderr when it is. `show` prints `Note: REL (absolute path)`, the relative path alone when the directory can't be resolved, and does not check that the file still exists |
| `created_by` | `kind` is `agent` when the session ledger shows an agent session open in `$TMUX_PANE`, `user` with `--as-user`, else `cli`; also `pane`, `session_id`, `tmux_server` |

Text with NUL or another control character (an escape sequence, a C1 control, a line separator) is refused as `invalid_inbox_item`; a body may hold `\n` and `\t`. Text is data: it is never run, typed into a pane or put in the event log, and human output shows any control character as an escape such as `\e`.

## Output

`add --json` prints an action document (`inbox add`, one row with outcome `created`, the `id`, the scope as a label such as `workspace:api` or `global`, and the `item`, whose own `scope` is an object with `kind`, `key` and `name`). `list --json` prints `{"schema_version":1,"ok":true,"items":[...],"warnings":[...]}`, newest `updated_at` first. `show --json` prints `{"schema_version":1,"ok":true,"item":{...},"warnings":[...]}`. A scope file that can't be parsed reads as empty with an `inbox_store_unreadable` warning (on stderr in text mode); writing to it fails with the `inbox_store_unreadable` error.

`done`, `dismiss` and `reopen` take one or more ids and print an action document (`inbox done`, `inbox dismiss`, `inbox reopen`) with one row per id: `id`, `outcome`, `scope` (a label) and the `item`. Outcomes are `resolved` (done and dismiss), `reopened`, `unchanged` (already in that state, so a retry is safe; nothing is rewritten) and `failed`, whose row carries `code` (`unknown_inbox_item`, `ambiguous_inbox_item`), `error` and `details`. The action `status` is `ok`, `partial` (exit 3) or `failed` (exit 1); rows are processed in order and each one that can be resolved is. `done` or `dismiss` stamps `resolved_at` and `resolved_by` (`kind` `cli`, or `agent` when the session ledger shows an agent session open in `$TMUX_PANE`, plus `pane`; `run_ended` for an item closed by a finished workflow run, see below); `reopen` clears both and any snooze.

**Run links.** When `--link-run RUN` (or `--from-json` `links.run_id`) names a run going in the item's workspace, `add` stores `links.step` (the run's current step) and `links.attempt` (that step's latest attempt number), the values `workflow status` shows as `current.step` and `current.attempt`; a repeat by `--dedupe-key` takes them again, so a repost after a reject carries the new attempt. They are stamped from the run, never passed: there is no `--link-step` or `--link-attempt`, and a `step` or `attempt` key in `--from-json` `links` is refused. For a run that is unknown, unreadable, finished or in another workspace the item is still written with `links.run_id` as given, `links.step` and `links.attempt` `null`, and one line on stderr (`Run RUN is not going in this workspace, so this item is not tied to a step.`). `edit --link-run RUN` stamps the same way, and `--link-run ""` clears all three. An item that links no run has no `step` or `attempt` keys. Only `--link-run` stamps them: editing other fields leaves them as they were. A project or global item can't be tied to a run, so a run link on one is stored with null `step` and `attempt` and a different stderr line.

`edit` changes the title, body, expiry and links of one item, in any state (an edit never reopens a done or dismissed item). Pass at least one option; a missing one leaves that field as it is. Each value is checked like `add` (`invalid_inbox_item` names the field, and nothing is written when any is refused). An empty `--body` or link value clears it (`--link-pr ""` too), and `--no-expires` drops the expiry. The action document (`inbox edit`) has one row, outcome `updated`, or `unchanged` when every value is what the item already holds (nothing is rewritten, `updated_at` stays; a relative `--expires` such as `2h` is a new time each call, so repeating it is `updated`). An empty `--body-file` is refused (`--body ""` clears the body). An unknown or ambiguous id is the command's error, not a row. `type`, `source`, `scope` and the dedupe key are not editable.

Each `created`, `updated`, `resolved`, `reopened` or `snoozed` outcome (an `edit` that changed something is `updated`) writes one `inbox_changed` event with ids and states only (see [`event-log`](README.event-log.md#state-and-lifecycle-events)); `unchanged`, `suppressed` and `failed` rows write none, and an event log that cannot be written does not fail the command.

`snooze` hides open items until a time, given as `--until` (an ISO 8601 time) or `--for` (a duration such as `30m` or `2h`); pass exactly one, and it must be in the future (`invalid_inbox_item` with `details.field` `until` or `for` otherwise). It takes one or more ids and prints an action document (`inbox snooze`) shaped like `done`'s, with outcome `snoozed` (the item carries `state` `snoozed` and `snooze_until`), `unchanged` (already snoozed to that time) or `failed`. A snoozed item can be given a new time. An item whose `expires_at` falls before the wake time expires first. A done or dismissed item is a `failed` row with `invalid_inbox_item` (`details.field` `state`): `reopen` it first. `reopen` also clears a snooze.

Snoozes and expiries are time-driven, so reads work them out and never write: `list` leaves a snoozed item out of the default `open` list until `snooze_until`, after which it reads `open` with `snooze_until` null, and an item past its `expires_at` reads `dismissed` with `resolved_by` `{"kind":"expiry"}`. The next write to the scope (any `add`, `edit`, `done`, `dismiss`, `reopen` or `snooze` that reaches it) stores both and writes one `inbox_changed` event with `change` `expired` for each item that expired; a wake writes no event.

Errors use the [`--json` error envelope](README.json.md): `invalid_inbox_item`, `unknown_inbox_item`, `ambiguous_inbox_item`, `inbox_store_unreadable`, `unknown_derived_item`, `use_ask_answer`, `not_in_workspace`, `unknown_workspace`, `usage`.

`workspace capabilities --json` reports `features.inbox: 5` for these commands (level 2: `edit`, `snooze`, `--dedupe-key`, expiry and the caps below; level 3: `list --include-derived`, `ack` and `snooze` of derived ids; level 4: `list --all --name WS`; level 5 adds `note.path`: `add --note`, `--from-json` `note`; `show` and `list --json` carry it).

Exit 0, 1 on an error; `done`, `dismiss`, `reopen` and `snooze` exit 3 when only some ids failed.
