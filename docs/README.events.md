# workspace events

Read or follow the event log and every agent daemon's hook events as one stream, and resume it from a cursor.

## Usage

```sh
workspace events [--follow] [--json] [--types A,B] [--since CURSOR] [--name WS] [--limit N]
```

## Options

| Option | Description |
|--------|-------------|
| `--follow` | Keep reading new lines until stopped. With `--json`, one JSON object per line (JSONL) |
| `--json` | With `--follow`, JSONL. Without it, one document: `{"schema_version": 1, "ok": true, "events": [...], "cursor": "...", "more": false}` |
| `--types A,B` | Only lines of these types; repeat it or comma-separate several. `gap` and `follow_started` lines are always printed |
| `--since CURSOR` | Resume after the line that carried `CURSOR` |
| `--name WS` | Only that workspace's lines, by exact name: a worktree workspace of WS (`WS-feature`) is a different name and is not included. Event log lines match on `data.workspace`, else `project`. `gap` and `follow_started` lines are always printed. An unknown workspace is refused (`unknown_workspace`). The cursor still covers every line read, so it works across different `--name` values |
| `--limit N` | A plain read prints at most N lines (a positive integer); `gap` lines are always printed and not counted. With `--json`, `more` says whether the read stopped at the limit with lines left; see [Paging](#paging). Not with `--follow` (a usage error) |

Without `--since`, `--follow` starts at the end of every file and prints only what is written from then on. A plain read prints what is kept: the current event log, and each daemon's file and its rotated copy. Every line's cursor names every daemon file, so with a few hundred workspaces each line carries tens of kilobytes of cursor and an unfiltered document can run to gigabytes. A script that reads without a filter should page with `--limit`; one that wants recent lines should pass `--since` or `--types`.

The document is written as it is read, a piece at a time, so its size is bounded only by the disk or pipe it goes to. If reading or writing fails partway, stdout holds whatever was written so far (nothing, or a document cut at a buffer boundary, possibly mid-line), followed by the error document when stdout still takes it, and the command exits 1 (`could not read the event files` or `could not write the events`). A reader should check the exit status before parsing. A reader that goes away (a closed pipe) ends it quietly.

Without `--json`, each line is `at  workspace  type  key=value ...`, like [`event-log show`](README.event-log.md). Scripts should use `--json`.

## Details

The stream has two kinds of source:

- **The event log**, `~/.workspace-events.jsonl` ([`event-log`](README.event-log.md)): state changes and lifecycle events such as `plan_changed`, `plan_progress` (a plan task changed state), `spine_changed` (a spine stage's status or note changed, or a stage file was added or removed), `inbox_changed` (also when a workflow run's end resolves its inbox items), `ask_created`, `agent_state`, `workflow_alert` (below), `goal_changed` (below), `work_changed` (below), `prompt_queued`, `prompt_refused` and `prompt_dequeued`, and the `work_queue_*` lines (below). Its lines are printed as they are in the log (`timestamp`, `type`, `project`, `data`), with `source: "lifecycle"`, `at` (the `timestamp`) and `workspace` (`data.workspace`, else `project`) added.
- **Each agent daemon's hook event file**, `~/.local/state/workspace/.events/<workspace>.jsonl` (the `hook_events` path in [`capabilities --json`](README.capabilities.md)). [`agentd`](README.agentd.md) writes one line for each tool start and finish, permission request and its end, notification, sub-agent start and stop, session start and end, and user prompt that [`session-event`](README.session-event.md) forwards, and one for each [`agent status post`](README.agent.md#status). Other forwarded events write no line. Its lines are printed as they are in the file, with `source: "hook"` added.

Every printed line also carries `cursor`. Lines from different sources come out in time order, and lines from one file always keep that file's order.

`events` only reads files. A slow or stopped reader never holds up a daemon or a command that writes to the log, and one `events` process covers every workspace, including ones started after it.

### Queued prompt lines

[`agent-run send --when-idle`](README.agent-run.md#send---when-idle) queues a prompt with the workspace's agent daemon when the agent's turn hasn't ended. Only a prompt whose send answered `queued` produces these lines; one typed during its own call reports on the call. Neither carries the text: match on `id`, which the send answered.

| `type` | `data` |
|---|---|
| `prompt_queued` | `id`, `pane_id`, `position` (from 1, within the pane), `clear_first` (`true` for `--clear-first`) |
| `prompt_refused` | `id`, `pane_id`, `reason` (why the pane would not take the text, for example `input_not_empty` for a draft in the input line), `message` (the wording). Written when the reason first appears or changes, not on every retry; the prompt stays queued and the daemon tries again at the next scan. [`agent-run queue list`](README.agent-run.md#queue) shows the current reason |
| `prompt_dequeued` | `id`, `pane_id`, `outcome` (`delivered`, `cancelled` by [`agent-run queue cancel`](README.agent-run.md#queue) or `dropped`), `reason` (with `dropped`), `submitted` (with `delivered`: `true`; with `dropped` for `not_submitted`: `false`) |

`reason` is `pane_gone` (the pane closed or was replaced, or tmux restarted), `session_ended` (the agent exited or was restarted, or its session ended other than by `/clear`), `conversation_changed` (the pane started another conversation; a `--clear-first` prompt, and the prompts queued behind it once its own clear is confirmed, are kept), `not_submitted` (pasted, but Enter couldn't be confirmed; the text stays in the pane), `interrupted` (a delivery was cut off after its paste or its clear started), `clear_unconfirmed` (`--clear-first`: the clear was typed but no SessionStart with source `clear` came from the pane within 15s, or a prompt was submitted in between; the text was not typed) or `not_delivered` (`--clear-first`: the clear was confirmed but the text couldn't be typed; it is not tried again, so the pane is never cleared twice for one prompt). A prompt for a pane that is waiting on a person is kept, not dropped.

### Work queue lines

A [work queue](README.work-queue.md#watching-a-queue) writes one line per transition, whether a person's `work-queue advance` or the agent daemon's pass made it, and never one per pass, so a queue moving on its own reads as a short story: `workspace events --follow --types work_queue_item_started,work_queue_item_finished,work_queue_item_held,work_queue_paused,work_queue_resumed --name WS`.

| `type` | `data` |
|---|---|
| `work_queue_item_started` | `id`, `kind`, `what` (what it runs, in one line: the item's workflow, ref and prompt or text, cut to 80 characters), `run_id`. Written once the item's run is recorded, or adopted after the pass that started it died |
| `work_queue_item_finished` | `id`, `outcome` (`succeeded`, `failed`, `cancelled`, `skipped`, `interrupted` or `launch_failed`), `reason`, `run_id` (`null` when no run was made) |
| `work_queue_item_held` | `id`, `reason` (`gate`, `parked`, `paused`, `failed_work_on_branch`, or the code of the run's stop, such as `failed_check` or `waiting_agent_input`; see [`held`](README.json.md#work-queue)), and `detail` (an object, as the [item row](README.json.md#work-queue) gives it) only when the hold carries one. A later change to a held item's detail writes no line |
| `work_queue_paused` | `reason` (`failed`, `cancelled`, `launch_failed`, `claim_lost`, `interrupted`, `unknown_run`, `failed_work_on_branch`, or the code of the stop the item is held for, such as `failed_check` or `waiting_agent_input`), `id` (the current item, `null` for none), and `detail` when the pause has one (a queue paused at its run or token limit: reason `queue_limit_reached`, no current item). Not written again while the queue stays paused |
| `work_queue_resumed` | none |

A held item that goes back to `active` (its run moved on) writes no line; the next line for it is `work_queue_item_held` again or `work_queue_item_finished`. Unlike the other lifecycle lines, `work_queue_item_started` carries some of the item's own text in `what`.

### Handoff follow-up lines

When [`handoff check`](README.handoff.md#follow-ups) lands its save-state prompt, the workspace's agent daemon watches the pane and types a follow-up while it sits quiet with no handoff. These three event-log lines record the watch. The text of a follow-up is never in them.

| `type` | `data` |
|---|---|
| `handoff_watch_started` | `pane_id` |
| `handoff_followup` | `pane_id`, `attempt` (from 1), `outcome`: `submitted`, `not_submitted` (the text may be in the pane and Enter was not confirmed), `refused` (the pane could not take text), `not_landed` or `failed` (the paste never reached the pane), `raised` (the typing raised an error) |
| `handoff_watch_ended` | `pane_id`, `tries` (the follow-ups that counted), `reason`: `carried_out`, `other_prompt`, `session_changed`, `session_ended`, `pane_gone`, `plan_paused`, `not_submitted`, `stalled`, `expired` |

`carried_out` is any `/clear` in the pane, so a person's `/clear` or an `agent-run restart` reads the same as the agent's own `handoff new`. See [handoff](README.handoff.md#follow-ups) for what each `reason` means.

### Hook event lines

Every line has `type`, `at` (ISO 8601, UTC, milliseconds), `workspace` (the name the daemon serves), `pane_id` (the tmux pane), `boot_id` and `seq`.

| `type` | Fields |
|---|---|
| `tool_started` | `tool` (the tool's name), `tool_use_id`, `agent_id` (the sub-agent the tool ran in, `null` for the main agent), `path` (file tools only, below), `input` (a summary of the call, below; left out when the tool has none) |
| `tool_finished` | the same, plus `ok` (`false` when the tool's response says it failed or was interrupted) and `duration_ms` (the payload's own, else the time since this daemon saw the matching `tool_started`; `null` when it saw none), and, for a review pane's write of a verdict file, `sha256` (the file's hash after the write, 64 hex characters; see [`session-event`](README.session-event.md)) |
| `permission_requested` | `tool`, `agent_id` (`null` for the main agent), `input` (as for `tool_started`; left out when the tool has none). The agent is waiting for a person to allow the call. Written for Claude Code's permission request and for Codex's approval prompt |
| `permission_resolved` | the same fields, plus `outcome`, `by` (the event that ended the wait: `tool_use`, `stop`, `turn_failed`, `subagent_stop`, `user_prompt`, `session_start`, `session_end` or `permission_request`; `policy` when the [permission policy](README.config.md#permission-policy) answered the request, which also adds `rule`, such as `project:rules[2]`; `hang_guard` when the [hang guard](README.session-event.md#permissionrequest-replies) denied it, with `rule` `hang_guard`) and `wait_ms` (milliseconds since the request). Written just before the line of the event that ended the wait, so its `seq` is lower. See [Permission waits](#permission-waits) |
| `notification` | `notification_type` (for example `idle_prompt` or `permission_prompt`), `agent_id`. The message text is never written |
| `subagent_started` | `tool_use_id` (of the `Agent` call, `Task` on older Claude Code), `description` (cut to 120 characters), `subagent_type` (cut to 64), `agent_id` (`null`: Claude Code names a sub-agent only once it runs). A `tool_started` for `Agent` comes just before it |
| `subagent_stopped` | `agent_id` (the stopping sub-agent's, when Claude Code gives one) |
| `session_started` | `kind` (`claude`), `source` (`startup`, `resume`, `clear` or `compact`) |
| `session_ended` | `kind`, `reason` |
| `prompt_submitted` | none |
| `agent_status` | `summary` (cut to 500 characters), `task` (or `null`), `progress` (`{"done": N, "total": M}` or `null`), `reply_to` (the status request it answers, or `null`). Posted by an agent with [`agent status post`](README.agent.md#status), not by a hook |
| `workflow_advance_started` | `run_id`, `cause` (`turn_ended`: a turn ended in a pane bound to the run; `tick`: the daemon's timer woke it), and for `tick` the wake `reason` (`parked`, `continue`, `continue_expired`, `backoff`, `join`, `infra_retry`, `lock`, `background`, `remind`, `round`, `unanswered`, `review`, `redeliver` or `check`). `pane_id` is the bound pane for `turn_ended` and `null` for `tick`. Written by the agent daemon when it starts `workflow advance` |
| `workflow_run_skipped` | `run_id`, `reason` (`paused`, the run's stored reason code, or `not_due`). Written when a tick leaves a going run alone and its reason differs from the last tick's, so a run that stays the same writes nothing more. `paused` and `not_due` are not stored reasons: the daemon makes them up for a paused run and for a run with no reason and nothing due. A tick that wakes the run changes its reason, so the same skip is written again after it. The daemon keeps these reasons in memory only, so after a daemon restart each skipped run is written once more. `pane_id` is `null` |
| `workflow_sweep_started` | `run_ids` (the going runs of the workspace). Written when the daemon starts `workflow sweep`, at most every 300 seconds. `pane_id` is `null` |
| `workflow_process_exited` | How a process the daemon started ended: `kind` (`advance` or `sweep`), `run_id` (`run_ids` for a sweep) as on the start line, `pid`, `exit_code` or `signal` (name), `seconds`; best effort, lost if the daemon stops first. A start line with no exit line means the process could not be started (the reason is in the daemon log at `--debug`) or the daemon stopped before it ended |

`input` says what the call did, in one line of at most 4096 bytes (the `events_tool_input` capability). It is a summary, never the whole input:

| Tool | `input` |
|---|---|
| `Bash` | the first non-empty line of `command` |
| `Edit`, `Write`, `Read`, `MultiEdit`, `NotebookEdit`, `NotebookRead` | `file_path` or `notebook_path` as the tool was given it (not made relative; file contents, edit text and Write bodies are never read) |
| `Grep`, `Glob` | `pattern`, then ` (in PATH)` when `path` is given and 80 characters or fewer |
| `WebFetch` | `url` |
| any other tool | no `input` |

Control characters (newlines, ESC, tabs) are replaced with spaces. Past 4096 bytes the text is cut on a UTF-8 character boundary and ends with `…`, which counts toward the 4096; there is no separate truncated flag, so an `input` ending in `…` was cut. Values that look like secrets are replaced with `[redacted]` (`NAME=value` where the name contains token, secret, key, pass, auth or credential; `Bearer` and `Basic` tokens; the password in `user:pass@`). That is best effort: a command's first line can still hold a secret, so treat `input` as sensitive; a file tool's path is as the tool was given it, so it can be absolute; render it as text, never as HTML.

`path` is the file an `Edit`, `Write`, `Read`, `MultiEdit`, `NotebookEdit` or `NotebookRead` works on, relative to the checkout (the nearest directory at or above the agent's working directory that holds `.git`). A file outside the checkout has no `path`.

Beyond `input`, nothing that can hold a secret is written: no other command lines, tool input or output, prompt text, or notification message (a `notification` line has its type only). Text fields have control characters replaced and are capped.

### Permission waits

`permission_resolved.outcome` says how a `permission_requested` ended:

| `outcome` | Meaning |
|---|---|
| `approved` | the same agent ran the same tool (a `tool_finished` for it) |
| `denied` | the main agent's turn ended (`stop` or `turn_failed`), or that sub-agent stopped. Codex's Interrupt arrives as a stop, so it reads as `denied` |
| `interrupted` | a new prompt, session start or session end; each ends every pending request of the pane |
| `superseded` | the same agent asked again, which replaced the earlier request |

A request the policy decided has no dialog, so it is not pending: its `permission_resolved` follows its `permission_requested` at once, with `by: "policy"` (`by: "hang_guard"` for a hang guard deny), `rule`, `wait_ms: 0` and `outcome` `approved` (for `allow`) or `denied` (for `deny`). A request the policy left to the person (`ask`, or no decision) is logged like any other.

Pending requests are kept in memory, one per `pane_id` and `agent_id`; pair a `permission_resolved` with the `permission_requested` before it on those two fields. Limits:

- Claude Code sends nothing on a deny or Esc, so `denied` and `interrupted` are inferred from the next event, and a deny's `wait_ms` runs until that event, not until the person answered.
- A daemon restart can leave a `permission_requested` with no `permission_resolved`; a new `boot_id` shows it.
- Two parallel requests for the same tool from one agent can't be told apart: the second supersedes the first.
- A `permission_prompt` notification neither opens nor ends a wait.

**`boot_id` and `seq`.** `boot_id` is new each time the daemon starts, and `seq` starts at 1 for each boot and goes up by 1 for each line that daemon writes. The same `boot_id` with a skipped `seq` means a line is missing (one the daemon couldn't write, or one rotated away). A new `boot_id` means the daemon restarted. A reader can de-duplicate on `boot_id` and `seq`.

**Files and rotation.** Each daemon writes only its own file, so one busy workspace never pushes another's lines out, and none of these lines reach the event log: its rotation and [`event-log compact`](README.event-log.md) never see them. When a file passes 5MB (the default; set [`events.rotate_size`](README.config.md) to change it, read when the daemon starts) it is renamed to `<workspace>.jsonl.1`, replacing the one before, so about twice that size is kept per workspace. `kill` and `finish` leave the file in place.

### Workflow alert lines

Unlike the hook-file lines above, a `workflow_alert` line goes to the event log, `~/.workspace-events.jsonl`. It marks one alert episode of a workflow run: a gate that starts waiting, a failure, a stall (one line for each new cause), a finish, or a run file that can't be read. It is written whether or not `alerts.notify` or `alerts.workflow` is set, so the episode is findable without the notify command. Its `data` has `kind`, `run` (the run id, which other workflow lines call `run_id`), `workspace`, `step`, `reason`, `attempt`, `max`, `since`, `detected_at` and `dedupe_key`; `dedupe_key` groups the lines of one situation. It leaves out the attempt, so a later episode of the same step and reason (another attempt, a gate asked for again) carries the same key, and a client should update what it shows for that key rather than drop the line. `step`, `reason`, `attempt`, `max` and `since` may be null (a `gate` or `finished` line usually has no `reason`; `max` is null when the step has no attempt cap). Read them with `workspace events --types workflow_alert`. The line for an unreadable run file has `project: ""` and a null `workspace`, so `--name` leaves it out; read it without `--name`. See [`alerts.workflow`](README.workflow.md) for what counts as an episode.

### Goal changed lines

Like `workflow_alert`, a `goal_changed` line goes to the event log, `~/.workspace-events.jsonl`. The agent daemon writes one when a workspace's goal moves, so a reader can follow a goal without polling `goal show`. Its `data` has `workspace`, `state`, `waiting_on`, `step`, `next_event` and `reason`. `state` and `waiting_on` take the values [`goal show`](README.goal.md) reports, and `next_event` is its `next.event`, flattened; `waiting_on` and `next_event` may be null. `step` is the workflow step the state was read on (the cursor, or the waiting fan-out sibling chosen), else, when the workspace has no run, the plan's current task id, else null; a step id and a task id can look alike, so refetch `goal show` to tell which. `reason` is an object, `{code}`, unlike `workflow_changed`'s plain `reason`; `code` is that step's reason code, or null.

The lines say that the goal moved, not every move it made: changes inside one read interval are folded into one line, and a goal that leaves a state and returns to it between two reads writes none. Treat a line as the signal to refetch `goal show --json`, as `workflow_changed` is for `workflow status`.

A line is written when `state`, `waiting_on`, `step` or `next_event` changes. A change of `reason.code` alone writes none. The first read after the daemon starts is a baseline and writes no line, so a change made while the daemon was down is not announced; read `goal show` when you attach. A hook event only marks the goal for reading; the session monitor's next scan (about every 10 seconds) reads it, so the hook itself never waits on the read. The socket tick (about every 15 seconds) reads it again, so a change made by another process (an approve, a plan or spine verb) shows within about 15 seconds. The daemon writes at most one line every 5 seconds; a change inside that window goes out on the next pass.

`goal show` is the authority. The daemon reads spine stages from their frontmatter alone (no git, pull request or pane checks) and infers no stage when there is no `spine/` folder. It reads delivery (git) at most once every 60 seconds, and only when the goal is otherwise complete. `workspace digest` does not read these lines. Read them with `workspace events --types goal_changed`.

### Work changed lines

A `work_changed` line goes to the event log, `~/.workspace-events.jsonl`, as `goal_changed` does. The agent daemon writes one for each work item of a workspace that is new or whose state changed, so a reader can follow [`workspace work`](README.work.md) without polling it. Its `data` has `workspace`, `id` (the item's `id`, such as `goal:proj`, `run:wr_...` or `queue:proj:ID`), `state` and `reason`. `state` takes the values `work` reports (`needs_you`, `running`, `waiting`, `queued`, `done`, `dormant`), or `gone` when the item is no longer listed (a run that left the going set, a queue item that finished). `reason` is an object, `{code}`; for a `gone` item `code` is the last one seen. A `dormant` item is counted, not listed, in `work --json`, so a line with `state: "dormant"` names an item you will not find in `items`; it says the item went quiet. Treat a line as the signal to refetch `work --json`.

A line is written when an item's `state` or `reason.code` changes. The first read after the daemon starts is a baseline and writes no line. When a read could not take every source (`work --json` would list them under `warnings`), the pass is left out, so a source failing for a moment does not make items look gone. A hook event only marks the items for reading; the session monitor's next scan reads them, and the socket tick reads them again, so a change made by another process shows on a later pass. The daemon writes at most one pass every 5 seconds, each item changed in it on its own line; a change inside that window goes out on the next pass. A workspace whose daemon is down writes none. Read them with `workspace events --types work_changed`.

### Stream lines

| `type` | When | Fields |
|---|---|---|
| `follow_started` | first line of `--follow` | `at`, `source: "stream"`, `cursor` |
| `gap` | at the start, for each source the `--since` cursor is older than | `at`, `source` (`hook` or `lifecycle`), `workspace` (`null` for the event log), `reason` (`cursor_not_retained`), `cursor` |

`follow_started` gives a follower a cursor to save before any event arrives.

`workspace workflow events RUN --follow --json` follows one run's history and uses the same `follow_started` and `gap` type names, but its lines carry a line number (`since`, `next_since`) instead of this cursor; see [Following a run's events](README.workflow.md#following-a-runs-events).

### Cursor

A cursor is opaque: save it and pass it back with `--since`, and don't read its contents. Each one covers every source: the event log and every daemon's file. It starts with a format prefix (`1.`).

Resuming with `--since`:

- **The cursor's place is still kept** (the file is current, or is now a rotated copy): reading goes on just after that line, then through any newer files. No line is printed twice and none is skipped.
- **The cursor is older than what is kept** (the file was rotated out, or `event-log compact` replaced it): a `gap` line is printed first, then every kept line written after the cursor's time.
- **A workspace whose daemon file is gone** (with its `.1`): that part of the cursor is dropped without a word. It is not an error.
- **A daemon file the cursor doesn't name** (a new workspace): it is read from its start.

A cursor `events` can't read is a usage error with the code `invalid_cursor` (exit 1; with `--json`, the error document on stdout).

`--types` doesn't change what a cursor covers. The document's `cursor` without `--follow` covers every line read, including those `--types` left out, unless `more` is true (below). With `--follow`, each line's cursor covers everything before it.

### Paging

`--limit N` reads a page at a time:

```sh
workspace events --json --limit 1000                     # the first page
workspace events --json --limit 1000 --since "$CURSOR"   # each next page, while more is true
```

Paging needs `--json`: without it `--limit` only truncates the text output, whose lines carry no cursor and no `more`.

- **`more: true`**: the read stopped at the limit with at least one more line to print. `cursor` is the last printed line's own cursor, so the lines read past it are read again on the next page. No line is printed twice across pages and none is skipped.
- **`more: false`**: the read reached the end of what is kept. `cursor` covers every line read, as without `--limit`; pass it to `--since` later, or to `--follow`, to go on from there.
- `gap` lines all come at the start of a page and are not counted. A gap's source moves on only when one of its lines is printed, so if a page ends before a line from that gap's source is printed, the next page prints that `gap` line again.

**While following**, files are checked every 0.25 seconds and new daemon files every 2 seconds. A file that rotates or is compacted under a follower is read to its end and the follower goes on in the new file. Only lines after the last one read are printed, so the compacted copy a lifecycle rotation starts with is not printed again. Its `compacted` lines are new, so they are printed.

**Limits.** Across a rotation or compaction of the event log, lines are matched by time, not position. A line written in the same millisecond as the last one read before the switch, or one whose writer took its time before waiting for the log's lock and landed after the switch with an earlier time, is not printed. A daemon's file has no such limit, since its `seq` tells its lines apart. A cursor taken while the event log didn't exist yet replays every kept copy of the log when resumed. Each read takes at most 1MB from a source, so a large backlog comes out over several reads rather than all at once; while catching up that way, the order across sources is only approximate, though each file keeps its own order and every cursor stays correct.

A follower exits 0 on SIGINT or when its reader closes the pipe; SIGTERM ends it with the usual signal status. If reading fails in any other way, a follower with `--json` prints the error document (`{"schema_version": 1, "ok": false, "error": ..., "code": ...}`, which has no `type`) as its last line and exits 1, so a reader should restart it.

## Examples

```sh
# Follow every workspace's tool and sub-agent activity
workspace events --follow --json --types tool_started,tool_finished,subagent_started,subagent_stopped

# Resume a follower after a restart
workspace events --follow --json --since "$(cat ~/.cache/my-app/events.cursor)"

# One workspace's tool calls, with what each ran
workspace events --follow --json --name myapp --types tool_started,tool_finished

# What sessions started and ended recently, as text
workspace events --types session_started,session_ended
```
