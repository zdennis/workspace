# workspace sessions

Show which panes in a workspace are running a coding agent, whether each is working, idle, or waiting on a person, and any sub-agents they have started.

## Usage

```sh
workspace sessions [options] [project]
```

## Options

| Option | Description |
|--------|-------------|
| `--name WS` | The project, as an option; same as the positional `[project]`. Giving both with different names is a usage error |
| `--json` | Emit the raw payload instead of a table |
| `--watch` | Redraw until interrupted |
| `--interval SECONDS` | Seconds between redraws when watching (default 2) |
| `--worktrees` | Also show sessions for child worktree workspaces |

## Details

Requires a running agent daemon for the project (`workspace agentd <project>`, or launched automatically by [`workspace launch`](README.launch.md)). If no daemon is listening, the command fails with a message telling you how to start one. `workspace doctor` also reports whether the daemon is running for the current project.

`project` defaults to the project detected from the current directory, same as other commands.

The daemon holds the session state; this command only asks for it, over the agent's Unix socket. That keeps `--json` and the table behind one code path, so scripting against `--json` sees exactly what the table shows.

The reply is read with a 5 second limit, so a daemon that accepts the connection but never answers can't hang the command. It fails like a missing daemon, with `Agent daemon for '<project>' did not answer within 5.0s.` (and exit 1 with `--json`); under `--worktrees` that member is left out like any other without an answering daemon. [`workspace projects show`](README.projects.md#agents) reads the same snapshot with its own `--timeout`.

`--json` output starts with `"schema_version": 1`, matching [`workspace lock status --json`](README.lock.md) and [`workspace dev status --json`](README.dev.md). If no agent daemon is listening, `--json` writes `{"schema_version":1,"ok":false,"error":"..."}` to stdout and exits 1, instead of the plain-text error the table view prints to stderr.

Each pane shows its index, kind, title, state, how long it's been idle, a LOCK column, and an ASK column.

**STATE column** — one of:

| State | Meaning |
|-------|---------|
| `working` | The pane's output changed in the last 30 seconds |
| `idle` | The pane's output has not changed for 30 seconds or more |
| `done` | The agent's turn ended (Claude Code's `Stop` hook) and nothing has happened since. It outranks `working`, `idle` and `waiting`: a quiet screen or the agent's own "waiting for your input" notification a minute later leaves it `done`. A new prompt, a tool call, a sub-agent starting, a session starting or ending, or the agent leaving the pane ends it. A `Stop` from inside a sub-agent does not set it |
| `waiting` | The agent asked for permission or for input (Claude Code's `Notification` hook) and nothing has happened since. The agent's message is shown on the line below the pane |

A pane leaves `waiting` on the agent's next hook event: a submitted prompt, a finished tool (`PostToolUse`, which follows an approved permission prompt, or `PostToolUseFailure` for a tool that failed; Claude Code does not send it on Esc), or the turn or session ending. It also leaves `waiting` when the pane no longer runs an agent, and when the screen proves a question closed by Esc, which sends no hook (see `open_tools` below). The main agent and each sub-agent keep their own wait: two sub-agents can wait on a person at once, each alerting once, and an event from one agent (main or sub-agent) ends only that agent's wait, never another's. A new prompt, stop, or session start/end clears all of a pane's waits at once. `sessions` shows the pane's oldest wait (its time and message) when more than one is active. `waiting` needs the `Notification`, `PostToolUse` and `PostToolUseFailure` hooks, which `workspace init` installs; a project whose hooks predate them shows only `working`/`idle` until `workspace init` is re-run (`workspace doctor` reports the hooks as not installed until then).

`waiting` is detected for Claude Code and, once its hooks are installed and trusted, Codex (on an approval prompt, Codex's `PermissionRequest`; see [hook mode](#hook-mode)). OpenCode and Pi have no hook workspace can install, so their panes only ever show `working` or `idle`, never `waiting`.

The waiting message is cleaned before it is shown or passed on: each run of whitespace and control characters becomes a single space, and it is cut to 200 characters. `sessions --json` and the `WORKSPACE_ALERT_*` variables get the same cleaned text; the table further shortens it to 60 characters for display.

**`--json` `stop_reason`** — each pane carries `stop_reason`: the reason the `Stop` hook reported (cut to 64 characters), or `end_turn` when the hook carries none, which is what Claude Code sends today. It is `null` unless `state` is `"done"`. `state_since` is when the turn ended. Idle alerts are unchanged: a `done` pane still alerts once its output has been quiet for `alerts.idle_after`, since alerts go by screen activity. `workspace agent restart` still treats a done pane as idle.

**`--json` waiting fields** — each pane carries `waiting_since` (ISO 8601 UTC, or `null`), `waiting_seconds` (integer, or `null`) and `waiting_message` (the agent's cleaned message, cut to 200 characters, or `null`). All three are `null` unless `state` is `"waiting"`. `state_since` (ISO 8601 UTC) is when the pane entered its current `state`.

**`--json` `turn_failed`** — each pane carries `turn_failed`, `true` when the agent's last turn ended on an API error (Claude Code's `StopFailure` hook) and nothing since has started a new turn or ended the session, else `false`, and `turn_failed_since` (ISO 8601 UTC, or `null` when `turn_failed` is `false`) is when the failure was recorded. `snapshot --json` panes don't list it. [`workflow`](README.workflow.md) does not take such a pane for a finished step. The agent daemon recovers the pane by itself unless `agent.recovery.enabled` is off (see [`agentd`](README.agentd.md#recovering-from-an-api-error)).

**`--json` `state_changed_by`** — each pane carries `state_changed_by`, the input its `state` comes from: for `done`, the hook event that ended the turn (`stop`); for `waiting`, the hook event that raised the oldest wait (`notification`, say) or `screen` when a screen the agent shows raised it; for `working` and `idle`, `screen` (the pane's output last changed) or `restore`. A hook event that arrives later does not change it. A state read back from the event log after a daemon restart reports `restore` until it changes, as `state_since` keeps its logged time until then. It is `null` when nothing recorded a source. For `working`, `state_since` is when the screen last changed, not when the pane started working.

**`--json` `turn_failed_kind`** — when `turn_failed` is `true`, `turn_failed_kind` is the kind of API error the `StopFailure` hook reported (`rate_limit`, `server_error`, ...), or `null` when the hook gave none; it is `null` when `turn_failed` is `false`.

**State history** — the agent daemon appends each agent pane's state changes (`working`, `idle`, `waiting`, and `exited` or `closed` once the agent goes) to the event log as `agent_state` events; read them with `workspace event-log show --type agent_state`. A restarted daemon reads each pane's last state back, so `state` and `state_since` carry over instead of starting afresh. A pending wait is not carried over, since the event that ended it may have arrived while no daemon was running. Sub-agents started within a pane (Claude Code's `Agent` tool calls, `Task` on older versions) are listed indented underneath their parent pane.

### Tool status fields

A coding-agent pane (any pane whose `kind` isn't `"shell"`) carries four fields (and the two [hook mode](#hook-mode) fields) built from the hook events the agent daemon receives (see [`events`](README.events.md)), so one read answers "busy or hung?" without following the stream. A shell pane carries none of them. They are held in the daemon's memory, so a restarted daemon starts with them empty until the next hook event. A pane whose agent has no hooks reports `null`s and an empty `subagents`.

| Field | Meaning |
|-------|---------|
| `last_event_at` | ISO 8601 UTC time of the last hook event the daemon saw for the pane (any event, including a notification), or `null` |
| `current_tool` | The tool name only (`Bash`, `Read`, ...) of the main agent's most recently started tool that has not finished, or `null` between tools. Never the command, input or output (`waiting_input` differs; see [Waiting detail](#waiting-detail)). Tools a sub-agent runs are not counted; while the main agent waits on one, `current_tool` is `Agent` (`Task` on older Claude Code) |
| `current_tool_since` | ISO 8601 UTC time that tool started, or `null` |
| `subagents` | The sub-agents running now, each `{"agent_id", "description", "since"}`. `description` is the Agent call's description (cut to 120 characters; the sub-agent's name when it has none) and `since` is ISO 8601 UTC. `agent_id` is `null` until it can be told which sub-agent an id belongs to: Claude Code names a sub-agent only once it runs, so the id is taken from its first hook event when exactly one running sub-agent has none, and from its stop. A sub-agent leaves the list when its stop is seen, or when the turn or session ends. Its Agent call returning does not end it, since a background Agent call returns at once. With sub-agents in parallel and no id, a stop closes the oldest running one |

`current_tool` ends on the tool's PostToolUse or PostToolUseFailure, and on the turn or session ending or a new prompt, so a tool whose finish was never seen does not stay current past the turn. A pane that is `working` with `current_tool: "Bash"` since 12 seconds ago is busy; one whose `last_event_at` is many minutes old may be hung, which `turn_stuck` says (see [hung-turn fields](#hung-turn-fields)). The older `agents` list stays as it was.

### Turn-end fields

A pane the monitor watches carries five more fields, which [`workflow`](README.workflow.md) reads to tell whether a turn is over before it types into the pane. They are held in the daemon's memory, like the tool fields, and a restarted daemon starts with them empty.

| Field | Meaning |
|-------|---------|
| `activity_state` | `working`, `idle` or `waiting`, worked out from the pane's output and waits alone. Unlike `state` it is not replaced by `done`, so a pane whose turn ended and whose screen is still moving reads `working` here and `done` in `state` |
| `main_turn_over_since` | ISO 8601 UTC time of the main agent's last `Stop`, when this daemon heard it and nothing since says the turn went on: no main-agent tool, sub-agent start, prompt or session event, no wait, no open tool and no failed turn (a stopped sub-agent or a redraw says nothing). `null` otherwise: a pane that is not Claude Code, has no hooks, or whose `Stop` this daemon never saw (a daemon restarted since reads `null` until the next `Stop`) |
| `user_prompt_at` | ISO 8601 UTC time (milliseconds) of the last prompt submitted in the pane, as the hooks reported it (`UserPromptSubmit`), or `null` before one. With `main_turn_over_since` `null` it says a turn was asked for and no `Stop` ended it; a review window `workflow` has just opened is typed into while there is none, whatever the screen makes `state` (sessions revision 5) |
| `transcript_path` | The agent's transcript file, as the hooks reported it, or `null`. A caller reads it to see whether the main agent wrote anything after `main_turn_over_since` |
| `open_tools` | The names of the main agent's tools that have started and not ended, oldest first (`[]` between tools). Esc on an `AskUserQuestion` or `ExitPlanMode` sends no hook, so it stays here until the screen shows the empty input box unchanged for 8 seconds; see [`workflow`](README.workflow.md) |

`sessions --json` also carries a top-level `features` list naming what the daemon can do, today `["parked_resume"]`: it can release a parked [`workflow resume`](README.workflow.md#resuming-from-the-runs-own-pane). A daemon started before that code has no `features` key at all, and a caller treats that as "not available". Run `workspace daemon restart` once after upgrading to get it.

### Hung-turn fields

A hung Claude Code turn still shows a moving spinner, so its pane reads `working` (or `done`, when the hang came after the turn's `Stop`) for hours. Each pane carries three fields about it (capability `sessions` revision 8):

| Field | Meaning |
|-------|---------|
| `turn_stuck` | `true` once the pane has shown a moving spinner for `workflows.turn_stuck_after` (default `30m`, see [`config`](README.config.md)) with no hook event and nothing open that explains the silence, else `false` |
| `turn_stuck_since` | ISO 8601 UTC time (milliseconds) the pane was marked, or `null`. `last_event_at` says when the silence began |
| `unstuck_at` | ISO 8601 UTC time (milliseconds) of the last proof this daemon had that the turn is not hung, or `null` when it has had none |

Read the two facts apart: a pane with `turn_stuck: false` and `unstuck_at: null` means "can't say", which is what every pane reads just after a daemon restart.

Proof is a hook event, a pane with no agent in it, a screen that stayed the same for 30 seconds, or two scans in a row, at least 5 seconds apart and with the screen changed between them, that show no running turn (an agent waiting to retry an API call counts as that). Any of them ends the mark.

The silence counts from a minute after the last hook event. It stands still, and starts again where it was, while a permission dialog or question is open, a tool or sub-agent runs, the screen can't be read, the agent's own process can't be found, or the agent has a child process started since the turn began. An MCP server older than the turn and `caffeinate` don't count as such a child. Time the machine slept adds at most a minute, or two poll intervals when that is longer.

Only Claude Code panes whose hooks have reported to this daemon are marked. A pane whose turn ended on an API error has `turn_failed` instead. A change to `workflows.turn_stuck_after` applies at the next scan, with no daemon restart; with `off`, no pane is marked and `unstuck_at` goes by events, a still screen and a missing agent alone. After a daemon restart a pane that hangs is not marked until it has sent the new daemon a hook event.

### Waiting detail

During a Claude Code permission wait, each `--json` pane (and each [`snapshot`](README.snapshot.md) pane) also carries `waiting_tool` and `waiting_input` (capability `waiting_detail`): the tool the dialog asks about and a one-line summary of the call, at most 4096 bytes, built like the events stream's [`input`](README.events.md#hook-event-lines). Unlike `current_tool`, `waiting_input` can hold the start of a command or a file path, so treat it as sensitive. Both come from Claude's `PermissionRequest` hook, which `session-event` forwards but which opens no wait and changes no `state`; the `Notification` still opens the wait.

Limits:

- Both fields are `null`, not absent, on every pane, and always on a pane that isn't Claude Code or isn't waiting.
- `sessions --json` panes also list every open wait as `waits` (`agent_id`, `tool`, `input`, `permission`, `since`; the main agent is `null`), where `waiting_tool` and `waiting_input` speak for the oldest one. `input` is as sensitive as `waiting_input`. `snapshot` panes leave `waits` out.
- `waiting_reason` (capability `sessions` revision 6, as is `pending_permissions`) is `waiting_permission` when a wait was opened by a permission request, even one whose tool is unknown, `waiting_prompt` for any other wait, and `null` when the pane isn't waiting. With several waits, any permission wait makes it `waiting_permission`. The table shows a permission wait as `waiting (permission: Bash)` under the pane, naming the tool of the oldest permission wait. `snapshot` panes carry it too (capability `snapshot` revision 7). `pending_permissions` is how many permission requests the monitor holds for the pane that no later event has answered, ended or dropped; the daemon uses it to tell a request whose wait has not arrived from one that is over. It is unrelated to the `waiting_reason` of `agent-run queue list`, which has its own values.
- `waiting_input` is `null` for a tool the summary has no rule for, MCP tools included. `waiting_tool` is still set.
- Both are `null` while several requests are pending, or none is. A `Notification` doesn't say whose dialog it is, so the daemon names a tool only when one request is pending. The wait is then filed under the main agent, and it can end while one of those dialogs is still open.
- A lost main request can leave a sub-agent's only request labelling a main dialog. So can one the daemon dropped: a main tool of the same name finishing beside the dialog clears it.
- A wait filed under a sub-agent ends on any event from that sub-agent, as a main wait does on a main event, so a parallel tool finishing can end it with the dialog still open. A repeat `Notification` then opens it again with a new `waiting_since` and alert.
- `waiting_tool` is one line cut to 200 characters. A daemon started before the upgrade leaves both keys out of `sessions --json`; `snapshot` still reports `null`.
- A replaced request shows only at the next `Notification`, so a dialog answered within about 6s can leave the old tool showing.
- Requests are kept in memory. A daemon restart during a wait can repeat its alert, and the wait is then filed under the main agent, so only a main event ends it.
- An allow fires no hook until the tool ends, and a tool that fails fires none that is forwarded, so its fields can stay until a later event.
- Deny and Esc fire no hook. A wait with a tool ends through the screen scan once the ready prompt is back in the last 12 lines of the pane, which also happens at an allow. A long multi-line draft or a tall footer pushes the prompt out of those lines and leaves the wait open, and so does a draft starting with a numbered item (`1. `), which reads like a menu row. Whether an `idle_prompt` follows a deny wasn't observed.
- `state` can read `done` during a background sub-agent's prompt, as it did before; test `waiting_tool` instead.
- Hooks installed before `PermissionRequest` was added leave the fields `null`. Run `workspace init --install-hooks` or `workspace doctor --fix`.

### Window and review

Every pane row carries `window` (the tmux window index, `0` for the main window) and `review` (the mark of a [review window](README.workflow.md), `null` for any other pane). The monitor scans window 0 and any other window marked as a review window; panes of other windows, such as a `dev` window, are not listed. Rows are sorted by `window`, then `index`. The `PANE` column of the table reads `window.index`, `0.1` for window 0.

### Tmux socket

`sessions --json` carries a top-level `tmux` block that says where the workspace's tmux session lives, so a client can attach to it or send it commands (capability `sessions` revision 7). The table does not show it, and [`snapshot`](README.snapshot.md) documents leave it out.

```json
"tmux": {"socket": {"kind": "name", "value": "default"}, "session": "myapp-wt-fix-login"}
```

| Field | Meaning |
|-------|---------|
| `socket.kind` | `path` for a socket file (tmux's `-S`), `name` for a named socket (tmux's `-L`) |
| `socket.value` | The path or name. A config that picks no socket runs on tmux's default server, reported as the name `default` |
| `session` | The session name tmux stores: the config's `name:` with each `.` and `:` turned into `_`, as tmux does |

The socket comes from the workspace's tmuxinator config, read the way tmuxinator builds its tmux command and tmux reads it: the top-level `socket_path:` key, else `-S` in `tmux_options:`, else the `socket_name:` key, else `-L` in `tmux_options:`. Values are reported as the config writes them; a `~` or an ERB tag is not expanded, and a relative path stays relative. To reach the session, run `tmux -L <value>` or `tmux -S <value>` with `TMUX` unset, for example `env -u TMUX tmux -L default attach -t <session>`. tmux names its default server's socket `default`, so `-L default` reaches it. A daemon document from a CLI before revision 7 has no `tmux` key; read that as "not available".

### Hook mode

Each coding-agent pane also says how the daemon knows what its agent is doing, so a reader can tell a pane that can report `waiting` from one that can't without going by its `kind` (capability `agent_hooks` 1). A shell pane carries neither field.

| Field | Meaning |
|-------|---------|
| `hook_mode` | `hooks` once the daemon has had a hook event from the pane's current kind of agent. `scrape` for a recognized agent it has had none from: its hooks aren't installed, Codex hasn't been told to trust them yet, or the daemon restarted and no event has come since. Such a pane is watched by screen activity alone (`working`/`idle`), with context read from the screen where the agent has a pattern. `none` for a pane whose agent isn't identified yet (`kind: "unknown"`) |
| `hook_events` | The event types that kind of agent's hooks can report, whatever the mode: any of `session_started`, `session_ended`, `prompt_submitted`, `tool_started`, `tool_finished`, `subagent_started`, `subagent_stopped`, `turn_ended`, `waiting`. Empty for an agent with no hooks |

A Codex pane also reads `scrape` for as long as `codex.hooks.install` is `false`, since `start` then leaves Codex's hook file alone (an installation made earlier still reports, so it stays `hooks`).

`hook_mode` goes by events received, not by files: a trusted, installed hook that hasn't fired yet reads `scrape` until the agent's next event (a Claude Code or Codex session reports `SessionStart` as it opens). A pane where Claude Code exits and Codex starts reads `scrape` again until Codex's first event. `hooks` means the agent has reported at least once since the daemon started, not that it is reporting now: it stays `hooks` if the hooks are later removed or no longer trusted, until another kind of agent takes the pane. `last_event_at` says how recent the last report was.

Read `hook_mode` to decide what a pane can tell you; `hook_events: []` alone does not tell an agent with no hooks from a pane not identified yet. The `hook_events` names are the [events stream](README.events.md)'s line types, plus `turn_ended` (the agent's turn ended: `state` becomes `done`) and `waiting` (it can put the pane in `state: "waiting"`).

One row per agent kind:

| Kind | `hook_events` | Hook surface | Reports | Cannot report |
|---|---|---|---|---|
| `claude` | all nine | Per project: `.claude/settings.json` `hooks`, installed by `init` and `start` | Every type. `waiting` from `Notification`: a permission prompt, or input wanted after a quiet spell | A sub-agent's id until it runs (see `subagents`) |
| `codex` | all nine | User-level: `$CODEX_HOME/hooks.json` (default `~/.codex/hooks.json`), installed by `init`, `start` and `doctor --fix`; Codex runs them only once trusted with `/hooks` | Every type. `waiting` from `PermissionRequest` (an approval prompt); `turn_ended` from `Stop` and `Interrupt`; sub-agents from `SubagentStart`/`SubagentStop`, with their ids | `waiting` for a question asked in plain text (Codex has no `Notification`); tool events for hosted tools such as web search; which sub-agent a tool ran in; a session-end reason (always `other`). `restore` does not resume Codex sessions |
| `opencode` | none | Plugins only (JavaScript in `.opencode/plugins/`); no command hook workspace can install | Activity only: `working`/`idle` | Every type |
| `pi` | none | Extensions only (TypeScript in `~/.pi/agent/extensions/`); no command hook workspace can install | Activity only: `working`/`idle` | Every type |

```json
{"pane_id":"%7","index":1,"kind":"codex","label":"Codex","state":"waiting",
 "waiting_message":"Approval requested for Bash","current_tool":"Bash",
 "hook_mode":"hooks",
 "hook_events":["session_started","session_ended","prompt_submitted","tool_started","tool_finished",
   "subagent_started","subagent_stopped","turn_ended","waiting"]}
```

### Screen waits

Codex stops on screens that no hook can report: sign-in, folder trust, and approval before its hooks are trusted. The daemon also reads the last 40 lines of a Codex pane, in any `hook_mode`, and while one of these screens is shown the pane is `waiting` with a `waiting_message` of `Codex is asking you to sign in`, `Codex is asking you to trust this folder` or `Codex is asking you to approve a command, patch or network access`. When a hook wait (a `PermissionRequest`) is also open, only the hook's wait is kept, so one prompt gives one wait and one alert. A screen wait's alert carries `agent_id: "screen"`. The screen is matched on its heading plus its first option line (`1. Trust and continue`, `1. Yes, proceed`), so ordinary output that quotes a heading does not match. The wait ends only when the screen goes. Text is from openai/codex `codex-rs/tui` as of codex-cli 0.163.0; a Codex release that rewords a screen stops it matching until the pattern is updated (`CODEX_WAITING_SCREENS` in `lib/workspace/core/agent_provider.rb`). Capability `codex_waiting`.

**LOCK column** — shows this pane's relationship to every lock in the project's namespace ([`workspace lock`](README.lock.md)), not just `edit`: a pane holding or queued for more than one lock (e.g. `edit` plus a `devenv` process lock) shows all of them, space-joined, `edit` first and any others alphabetical after it — `edit ✓ devenv #2`. A pane with no lock relationship shows blank, including one with no agent at all. A lock a workflow run holds or waits for shows in the pane that run's step runs in. A dead holder or waiter (its process no longer alive) never shows `✓`, and is skipped when numbering each lock's queue, so `#1` always refers to the next live waiter. The namespace is resolved from the *rendered workspace's* project root (its tmuxinator config), not the command's own working directory, so `workspace sessions other-project` always shows `other-project`'s lock state, never whatever project happens to be in front of it. If that project's root can't be resolved, the column is hidden rather than guessed. The lock store is loaded once per render (never once per pane), so the column costs one extra file read, not a `git`/`ps` call per row.

**`--json` lock fields** — alongside the human `"lock"` string described above, each pane in `--json` carries structured fields for scripting:

| Field | Values | Meaning |
|-------|--------|---------|
| `lock_state` | `"held"`, `"queued"`, or `null` | This pane's relationship to the `edit` lock, or to its first lock if it doesn't hold or queue for `edit` |
| `lock_position` | integer (1-based) or `null` | Live-queue position when `lock_state` is `"queued"`; `null` otherwise |
| `lock_name` | lock name or `null` | The lock these three fields describe; `null` if the pane holds or queues for no lock |
| `locks` | array | Every lock the pane holds or queues for, each `{"name", "state", "position"}` with the same meanings as above, in the same `edit`-first order as the `lock` label |

`lock_state`/`lock_position`/`lock_name` are kept for scripts written before multi-lock support: they always describe the `edit` lock when the pane has one, falling back to the pane's first lock (by the label's ordering) otherwise. A script that needs every lock a pane holds should read `locks` instead.

When the LOCK column is hidden (project root unresolved), all five fields (`lock`, `lock_state`, `lock_position`, `lock_name`, `locks`) are absent from each pane's JSON, not merely `null` — a consumer should treat a missing `lock_state` key the same as a `null` one.

**`--json` `display_label`** — each pane carries `display_label`, a short name for what the pane is working on, for a UI row to show instead of `claude · Claude Code`. It is the first of these that exists: the AI title in the pane's transcript (Claude's last `ai-title` line), the last prompt the agent daemon saw in that pane, or the transcript's `last-prompt` line. It is `null` for a shell pane, and for a pane no hook event has reached yet. Whitespace is collapsed and it is cut to 80 characters. The workspace's task title (`workspace start --title`) comes first when it has one.

**`--json` `task`** — the document carries `task`: `null` when the workspace has no active task, else `{"id", "title", "ref", "branch", "status"}` (see [`start`](README.start.md#tasks)). `status` is derived each time it is read, never stored: `blocked` when a coding-agent pane is `waiting`, else `working` when one is `working`, else `done` when one is `done`, else `idle`. `needs-review` (done, ahead of its base, no open question) is not reported yet.

`label` is unchanged: it is still the agent's name (`Claude Code`) or a shell's command, which is why the new field has its own name. The daemon keeps the transcript path and prompt in memory only, from the `session-event` hook; neither is written to the event log, and the prompt is not written anywhere (the transcript path is, as before, in the session ledger). It does read the transcript file, which Claude already keeps on disk, and only its last 256 KB, once per change to the file. A new session in the same pane starts with no label source. The table's TITLE column still shows `label`.

**ASK column** — the pane's open [`workspace ask`](README.ask.md) count: blank when there are none, `"N asked"` otherwise. `--json` carries the same count as `open_questions` (an integer, always present, `0` when there are none). A question recorded outside tmux carries no pane id and isn't counted against any row; `workspace ask list` still shows it. Answering a question (`workspace ask answer`) drops it from the count on the next render.

**Queued prompts** — `--json` stamps each coding-agent pane (any pane whose `kind` isn't `"shell"`) with `queued`, an integer: how many prompts [`agent-run send --when-idle`](README.agent-run.md#send---when-idle) holds for it, `queued` and `delivering` both, `0` when there are none. It is read from the workspace's `prompt-queue.json` once per render (each member's own file under `--worktrees`). When that file can't be read, `queued` is left off the panes, never `0`, and a warning goes to stderr. The table does not show it; `agent-run queue list` does.

**Context usage fields** — a coding-agent pane (any pane whose `kind` isn't `"shell"`) carries `context_pct` (integer 0-100, or `null`), `context_error` (`null`, or a reason it couldn't be determined), and `context_updated_at` (ISO 8601 UTC, or `null`; set whenever a reading was recorded, including one from a session that hasn't reported usage yet). A shell pane never carries these fields at all. See [`workspace statusline`](README.statusline.md) for how the reading gets there. When `context_pct` is `null`, `context_error` is one of:

| Reason | Meaning |
|--------|---------|
| `no reading recorded (status line not routed through workspace, or not rendered yet)` | Claude's `statusLine` isn't set to `workspace statusline`, or it hasn't rendered yet this session |
| `no pane id (status-line process lacked $TMUX_PANE)` | The status-line process ran without `$TMUX_PANE` set; usually resolved automatically via the pane's agent process id |
| `no context.pattern configured (scrape mode)` | `context.source` is `scrape` but `context.pattern` isn't set |
| `pattern didn't match (scrape mode)` | `context.source` is `scrape` and `context.pattern` didn't match the pane's text |
| `couldn't scrape the pane (every scan slot busy) and no fresh reading is cached` | `context.source` is `scrape` and every machine-wide scan slot was held, so the pane wasn't captured, and no reading ≤30s old was cached to fall back on |
| `the last reading is from an earlier Claude session in this pane` | The pane was reused (e.g. Claude restarted in it) and the only reading on record predates the current session |

The fix is always one of: run `workspace doctor --fix` (or add a `statusLine` entry to `~/.claude/settings.json` by hand: `"statusLine": {"type": "command", "command": "workspace statusline"}`), switch to scrape mode (`workspace config set context.source scrape` and `workspace config set context.pattern '(\d+)% ctx'`), or pass `--context-pct N` to whatever command needs the number. `context_pct` is never guessed — a stale reading is reported as-is, with `context_updated_at` showing its age, since renders are event-driven and none happen during a long tool call.

## --worktrees

`--worktrees` shows the root project's sessions plus every child worktree workspace's (config names `<project>.worktree-*`, same family `workspace tile` groups). With no `project`, the root is the parent of the current worktree (via `.workspace-project`/git ancestry), so running it from inside a worktree still shows the whole family. Passing a worktree's own name works the same way — it's resolved to its parent first.

A member workspace with no agent daemon running is left out silently; only when *none* of the family answers does the command fail the same way plain `sessions` does for a single project, naming the root. The table shows one section per workspace that answered — a `workspace: <name>` heading and its usual pane table, root first, then children sorted, separated by a blank line. `--json` nests each member's usual payload (same shape as plain `sessions --json`, `schema_version` included) under a `"workspaces"` array, itself wrapped in `{"schema_version": 1, "ok": true, "workspaces": [...]}`. Each member carries its own `tmux` block, read from that member's config. `--watch`/`--interval` redraw every section each tick.

## Alerts

The session-monitor daemon can run a command of your choosing when an agent pane starts `waiting`, or when an agent pane's output stays unchanged for longer than `alerts.idle_after` (default `10m`). Set it with [`workspace config`](README.config.md):

```sh
workspace config set alerts.notify 'say "$WORKSPACE_ALERT_TEXT"'
workspace config set alerts.idle_after 15m
```

With no `alerts.notify` set, nothing runs; `sessions` still shows the state. Both settings are read when the daemon starts, so restart it (`workspace agentd <project> --force`, or relaunch) after changing them (`workspace doctor` confirms it's running). For a worktree, the settings come from its parent project, where `workspace config set` stores them, but the daemon to restart is the worktree's own.

Each wait alerts once, and each stretch of unchanged output alerts once, however long it lasts; a new wait, or output that changes and then goes quiet again, alerts again. A pane that is `waiting` doesn't also alert for being idle. Shell panes (no agent) never alert, and neither does a pane in a [review window](README.workflow.md): a run's review agent is not a pane to watch for waits or idleness, and a review pane stuck on a permission prompt shows up as the run's own `waiting_you` row in `workflow status` and the inbox. A restarted daemon reads the alerts it already sent back from the event log, so it doesn't alert again for a quiet stretch that is still going, or for a wait the agent asks about again before sending any other hook event (see [event-log](README.event-log.md#agent-activity)).

The command runs through `/bin/sh -c`, in its own process group, with stdin and stdout discarded and stderr going to the daemon's log. It gets the alert only as environment variables; nothing from the agent is ever spliced into the command line, so quote the variables you use (`"$WORKSPACE_ALERT_TEXT"`):

| Variable | Value |
|----------|-------|
| `WORKSPACE_ALERT` | `waiting`, `idle`, `handoff_stalled` or `workflow` |
| `WORKSPACE_ALERT_WORKSPACE` | The workspace (tmux session) name |
| `WORKSPACE_ALERT_PANE` | `window.index` of the pane, e.g. `0.1` |
| `WORKSPACE_ALERT_PANE_ID` | tmux pane id, e.g. `%12` |
| `WORKSPACE_ALERT_KIND` | Agent kind, e.g. `claude` |
| `WORKSPACE_ALERT_SECONDS` | Seconds the pane has been waiting or idle (for `handoff_stalled`, since the handoff watch began) |
| `WORKSPACE_ALERT_MESSAGE` | The agent's notification message (empty for `idle`) |
| `WORKSPACE_ALERT_REASON` | For `waiting` only: `waiting_permission` for a permission dialog, `waiting_prompt` for any other prompt |
| `WORKSPACE_ALERT_TOOL` | For a `waiting_permission` alert, the tool asking, when known |
| `WORKSPACE_ALERT_COMMAND` | For a `waiting_permission` alert, the first line of the tool's input (a Bash command, a file path, a pattern, a URL), at most 4096 bytes, when known |
| `WORKSPACE_ALERT_TEXT` | One-line summary, e.g. `myapp pane 0.1 (Claude Code) is waiting: Claude needs your permission to use Bash` |

`workflow` is sent for a workflow run's events named in `alerts.workflow` (see [workflow alerts](README.workflow.md#alerts)); it has none of the pane variables below (no `PANE`, `PANE_ID`, `KIND`, `SECONDS` or `MESSAGE`), so a script must check `WORKSPACE_ALERT=workflow` before treating any other value as idle, and it sets `WORKSPACE_ALERT_EVENT`, `WORKSPACE_ALERT_RUN_ID`, `WORKSPACE_ALERT_STEP` and `WORKSPACE_ALERT_TEXT`, and no pane variables.

`handoff_stalled` is sent when a [handoff follow-up](README.handoff.md#follow-ups) watch ends `stalled`, `expired` or `not_submitted`: the pane was asked to hand off and did not. `WORKSPACE_ALERT_MESSAGE` is empty, and `WORKSPACE_ALERT_TEXT` reads like `myapp pane 0.1 (Claude Code) has not handed off after 10 follow-ups`. It writes no `agent_alert` event; the `handoff_watch_ended` event is the record.

The daemon never waits on the command. One still running after 10 seconds gets SIGTERM, then SIGKILL 2 seconds later, sent to its process group; a command that exits non-zero, can't start, or is stopped is reported in the daemon's log. At most 4 runs go at once; an alert raised while 4 are still running isn't lost, it goes out on a later scan once one of those finishes, and the daemon logs "skipped notify command for … (N earlier runs still going)" each time. Stopping the agent daemon stops any notify command still running the same way (SIGTERM, then SIGKILL after 2s).

If the daemon can't read the process table for 5 scans in a row (needed to tell working/idle/waiting apart), it prints one line to stderr — `workspace agent: can't read the process table for <workspace> (5 scans in a row: <error>); idle alerts are paused until it can` — once per streak; a scan that succeeds resets the count.

## Examples

```sh
# Show sessions for the current directory's project
workspace sessions

# Show sessions for a named project
workspace sessions my-project

# Watch and redraw every 2 seconds
workspace sessions --watch

# Watch with a custom interval
workspace sessions --watch --interval 5

# Emit raw JSON for scripting
workspace sessions --json

# Show sessions for a project and all its worktree workspaces
workspace sessions my-project --worktrees
```
