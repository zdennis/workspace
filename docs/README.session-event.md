# workspace session-event

Forward one coding-agent hook event, read as JSON on stdin, to that workspace's agent daemon.

## Usage

```sh
workspace session-event [options]
```

## Options

| Option | Description |
|--------|-------------|
| `--workspace NAME` | Send to NAME instead of the workspace detected from the pane |
| `--agent KIND` | Read the payload by KIND's hook event names: `claude` (the default) or `codex`, in any case. Any other KIND is dropped, exit 0, so a hook never fails over it |

## Details

Installed as a hook by [`workspace init`](README.init.md); not normally run by hand. `workspace doctor` reports whether hooks are installed for the current project's coding agent.

Reads a coding agent's hook payload from stdin, translates it into workspace's event vocabulary, and forwards it over the target workspace's agent socket to the daemon started by `workspace agentd` (or automatically by `workspace launch`). The workspace is normally resolved from the tmux pane the hook is running in (`TMUX_PANE`); `--workspace` overrides that.

It also keeps [`workspace lock`](README.lock.md)'s idle tracking current: `Stop` marks any lock the calling agent holds as idle, and `UserPromptSubmit` or any `PreToolUse` marks it active again, so a waiter can take over a lock whose agent has been idle for `locks.idle_grace`. Only the calling agent's own hold is changed. When there is no lock store, or no lock anywhere is held from this pane, this costs only file reads across the (few, small) namespace directories under the lock store — no subprocess. Only once a matching hold is found does it resolve which project's namespace it belongs to (shelling out to `git`) to act on it.

It also enforces the `edit` lock: a `PreToolUse` for `Edit`, `Write`, `MultiEdit`, `NotebookEdit` or Codex's `apply_patch` is denied when this namespace's `edit` lock is held by another agent — see [`workspace lock`](README.lock.md#details) for the message and cost. `SessionEnd`, and a `SessionStart` whose `source` is `clear`, release every lock the calling agent holds.

It also guards a review pane (a binding with `role: reviewer`): a `PreToolUse` for `Edit`, `Write`, `MultiEdit`, `NotebookEdit` or `apply_patch` is denied unless it comes from a sub-agent (the payload has an `agent_id`) and names a file directly in the round's directory (not a subdirectory, and never `summary.md`, which the engine writes), `.workflow/<run>/reviews/<step>.<attempt>.r<round>/` (the run's artifacts directory from the binding, else the checkout above the hook's `cwd`), with no link on the way down; a file not yet created is fine. The pane's main thread therefore writes nothing, not even a verdict file, and a sub-agent writes only its round's verdict files. The one exception is a pane whose binding has `direct: true` (a [direct round](README.workflow.md#direct-rounds): one reviewer, which names a `model`): its main thread is the reviewer, so its write is allowed under the same round-directory rule. The message on stderr (for the main thread: `the review pane's main thread (no sub-agent id) writes no files`) names the run, step and round and ends `Report this and stop.`; each denial writes `review_write_denied` to the [event log](README.event-log.md). It is a tripwire, not a sandbox: a Bash command is not covered here (the run's `deny:` list is, in a review pane as in the author's). A pane with no binding, or any other binding, costs one read of the bindings file; a reviewer binding also pays the stale check (a binding from another tmux session or server, such as one left by a crashed round, is skipped). A binding that can't be read allows the call, but once a live reviewer binding is found, an error in the check refuses the write (`reason: check_failed`).

On a `SessionEnd` whose `reason` is not `clear`, it also looks (file reads only, no subprocess) for a `devenv` lock record whose `started_by.session_id` is the ending session, and if one exists starts `workspace dev __release SESSION_ID` as its own process, which stops that dev environment unless the project's `dev.release_on_session_end` is `false`. The hook does not wait for the stop. A `/clear` (`SessionEnd` with reason `clear`, then `SessionStart` with source `clear`) never releases it. See [`dev`](README.dev.md#release-when-the-session-ends).

A Claude Code `StopFailure` (the turn ended on an API error) is forwarded as `turn_failed` with `error`, the error's kind (`server_error`, `rate_limit`, ...), kept only when it is a bare lowercase name, never the error's text; a sub-agent's `StopFailure` is not forwarded. It also marks the agent's locks idle, like `Stop`. The agent daemon's [recovery](README.agentd.md#recovering-from-an-api-error) acts on it.

Exits 2, with the deny message on stderr, when an edit is denied (by the edit lock or the review guard); a denied tool is not forwarded. Otherwise always exits 0, whether or not a daemon is listening, so a missing daemon never fails an agent's turn. Currently understands Claude Code's hook events (`SessionStart`, `SessionEnd`, `UserPromptSubmit`, `Stop`, `SubagentStop`, `PreToolUse` for every tool — the `Task` tool marks a sub-agent starting; `Edit`/`Write`/`MultiEdit`/`NotebookEdit` are checked against the edit lock — `PermissionRequest`, `Notification`, which marks the pane `waiting` in [`workspace sessions`](README.sessions.md) and carries the agent's message (cut to 200 characters), `PostToolUse`, which ends that wait once a tool runs after a permission prompt, and `PostToolUseFailure`, which does the same for a tool that failed or was interrupted). `PermissionRequest` is forwarded as `permission_request` with the tool and an `input` summary, and opens no wait and ends none (see [Waiting detail](README.sessions.md#waiting-detail)). Every event it forwards, except `Notification`, `PermissionRequest` and a `PreToolUse` for a tool other than `Task`, ends a wait: tools can run side by side, so one starting says nothing about another's permission prompt.

### PermissionRequest replies

For a `PermissionRequest`, it first asks the [permission policy](README.config.md#permission-policy) (the `agent.permissions` config keys and the bound run's `permissions:`) what to do, reading config files and the run only, with no daemon call. For an `allow` or `deny` it prints one line on stdout, and nothing else is ever printed there on this path:

```json
{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied by workspace permission policy (project:rules[2])"}}}
```

An `allow` reply has `"behavior":"allow"` and no message. The reply never carries `updatedInput`, `updatedPermissions` or `interrupt`. A request the policy left undecided (an `ask`, no policy, or an error) goes to the hang guard next (below). When the guard does not deny it, nothing is printed, so the agent shows its own dialog, and the exit code stays 0: a `PermissionRequest` never exits 2 and never fails, even when delivery to the daemon does (the failure goes to the debug log and, for a resolved workspace, the [delivery log](#delivery)). That is the safety floor: whatever goes wrong, the person still gets the dialog.

**Hang guard.** Unless [`agent.permissions.hang_guard`](README.config.md#permission-policy) is `off` (a bound live run's definition `hang_guard:` wins over config), an undecided request is denied with a hint, so the agent tries again instead of waiting at the dialog:

```json
{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"deny","message":"Denied by workspace's hang guard: ..."}}}
```

- The hint depends on the pane and the call. A Bash command with a substitution, backticks, an array, a loop (a pipe into one included) or a command word that can't be read from its text is compound; any other call is not.
  - In a pane bound to a live workflow run (unattended): a compound command's hint says to run each command as its own Bash call (no `$(...)`, backticks, arrays, `for`/`while` loops or pipes into loops), or to write the steps to a script outside the checkout and run it with one `bash <path>` call. Any other call's hint says it can't be approved unattended: record the question with `workspace ask "<question>" --default "<choice>"` and carry on, or end the turn with `WORKFLOW_STATUS: needs_input — <question>`.
  - In any other pane: the call was held back so the agent doesn't wait at a dialog. A compound command's hint gives the same simpler shapes (no script) or says to ask the person in chat; any other call's hint says to ask the person in chat to approve it, or do without it.
  - Every hint ends with the off switch. The texts are `SessionEvent::HANG_GUARD_HINTS`.
- A person's own `ask` rule (`project:rules[2]`, `run:permissions[0]`) is guarded only in a pane bound to a live run; elsewhere it shows the dialog.
- A config file that can't be parsed, or a malformed `agent.permissions` node, guards at the defaults in a pane bound to a live run, and turns the guard off in any other pane, so the dialog shows there as before.
- It denies at most `agent.permissions.hang_guard_max_denies` (default 2) requests a turn, counted in `hang-guard.json` in the state directory: per step attempt (per review round for a reviewer, per binding for a fan_out group pane) in a pane bound to a live run, per pane and session otherwise, started again by the pane's next `UserPromptSubmit` or `SessionStart` (a new turn); a run's count is never reset that way. Past the cap it prints nothing and forwards `decision: "ask"`, `rule: "hang_guard:cap"`, so the dialog shows and the daemon [puts it in the inbox](README.inbox.md#permission-requests).
- In a pane bound to no live run, `AskUserQuestion` and `ExitPlanMode` are never denied. A pane bound to a run gets the other tools' hint for them.
- A count that can't be taken in a quarter second (the file is locked) or any error denies nothing: the dialog shows.
- A deny is forwarded as `decision: "deny"`, `rule: "hang_guard"`, and logged with `by: "hang_guard"`.
- In a pane bound to a live run, each deny and the cap also append a `permission_guarded` line to the run's history (`step`, `attempt`, `round` for a reviewer, `group` for a fan_out group pane, `tool`, `input`, `rule` `hang_guard` or `hang_guard:cap`, and `count`), and the attempt records how many calls were denied as `hang_guard_denies` when it ends. A line that can't be written changes nothing.

The decision is forwarded with the event, as `decision` and `rule`. The daemon logs an allowed or denied request as a `permission_requested` followed at once by a `permission_resolved` with `by: "policy"` (`by: "hang_guard"` for a hang guard deny; see [`events`](README.events.md#permission-waits)), and opens no wait for it: the pane does not show `waiting`. For a request left to the person, the daemon [puts it in the inbox](README.inbox.md#permission-requests). The daemon also keeps a marker for a request the policy decided, so a `permission_prompt` notification that arrived after the decision wouldn't open a wait; whether Claude Code sends one has not been confirmed, and the marker is only a defensive guard.

Codex supports the same replies, `allow` and `deny` (the hang guard's deny included), and needs its hooks installed and trusted (see [`sessions`](README.sessions.md#hook-mode)); until then Codex shows its own approval prompt and the policy is never consulted. Codex's hook schema takes the deny `message`, but it is not yet confirmed that Codex shows that message to the model, so a guarded Codex agent may see only that the call was denied. A Codex run held at a dialog is stopped by `workflows.permission_wait_limit` (see [Sweeping stopped runs](README.workflow.md#sweeping-stopped-runs)).

### Codex

With `--agent codex` (how [`init`](README.init.md#agent-session-hooks) installs it into `~/.codex/hooks.json`), it reads Codex's hook events instead:

| Codex event | Forwarded as | Notes |
|---|---|---|
| `SessionStart`, `SessionEnd` | `session_start`, `session_end` | `kind` is `codex`. Recorded in the session ledger with `kind: "codex"`, so [`restore`](README.restore.md) leaves the pane alone. Codex's `SessionEnd` reason is always `other` |
| `UserPromptSubmit` | `user_prompt` | The prompt is not forwarded |
| `PreToolUse`, `PostToolUse` | `tool_start`, `tool_use` | `tool` and `tool_use_id` only (`Bash`, `apply_patch`, `mcp__server__tool`, ...); `apply_patch` is checked against the edit lock. No `path`: Codex's `apply_patch` names no single file. `ok` is `true` unless the response carries one of the failure flags above |
| `PermissionRequest` | `notification` | Marks the pane `waiting`, with the message `Approval requested for <tool>`; the command it asks about is not forwarded. The PostToolUse that follows an approval ends the wait |
| `SubagentStart`, `SubagentStop` | `subagent_start`, `subagent_stop` | The sub-agent's own id and `agent_type`; no `Task` tool is watched for it |
| `Stop`, `Interrupt` | `stop` | An `Interrupt` carries `stop_reason: "interrupted"`. `last_assistant_message` is not forwarded |

The hooks are user-level, so they run in every Codex session on the machine, including ones outside a workspace. The installed command is guarded in the shell: `if [ -n "$TMUX_PANE" ]; then workspace session-event --agent codex; else cat >/dev/null; fi`. A Codex session outside tmux pays one `sh` and one `cat` per hook (a few milliseconds) and never starts Ruby; it gets no edit lock check either. A Codex session in a tmux pane that isn't a workspace's still starts Ruby (a few tenths of a second) and drops the event. `workspace hooks uninstall --agent codex` removes the hooks (see [`hooks`](README.hooks.md)). `SessionEnd` and `Interrupt` hooks get 3 seconds, the most Codex allows; the rest get 10.

`PreCompact` and `PostCompact` are ignored. Codex has no `Notification` event, so a Codex pane is `waiting` only on an approval prompt, not on a question asked in plain text. A `SessionStart` for a bound pane prints the same `additionalContext`, which Codex adds as developer context.

### What is forwarded

Every forwarded event carries the agent's `transcript_path` when the payload has one, and a `UserPromptSubmit` carries the user's `prompt` (cut to 1000 characters). The prompt is forwarded as typed, so anything pasted into it travels to the daemon too. A `Stop` also carries its `stop_reason` when it has a text one (cut to 64 characters); the daemon reports it on a `done` pane. A Claude Code `Notification` carries its `notification_type` (`idle_prompt`, `permission_prompt`, ...); an `idle_prompt` ("Claude is waiting for your input") after a turn has ended opens no wait, so the pane stays `done` or `idle`. The transcript path and the last prompt are kept in memory only, for the pane labels in `workspace sessions`, and are written nowhere else.

For the [events stream](README.events.md), tool and session events also carry:

| Event | Fields |
|---|---|
| `PreToolUse`, `PostToolUse`, `PostToolUseFailure` | `tool` (the tool's name) and `tool_use_id`, each cut to 64 characters; `path` for a file tool (`Edit`, `Write`, `Read`, `MultiEdit`, `NotebookEdit`, `NotebookRead`): its `file_path` or `notebook_path`, relative to the checkout (the nearest directory at or above the hook's `cwd` that holds `.git`). A file outside the checkout, a path with control characters or one over 1024 characters is left out; `input`: a one-line summary of the call, at most 4096 bytes (first line of a `Bash` command, a file tool's path as given, a `Grep` or `Glob` pattern, a `WebFetch` URL; none for other tools), with control characters blanked and a trailing `…` when cut (see [`events`](README.events.md)) |
| `PostToolUse`, `PostToolUseFailure` | `ok`: always `false` for `PostToolUseFailure`; for `PostToolUse`, `false` when the tool's response says `is_error: true`, `success: false` or `interrupted: true`, else `true`; `duration_ms` when the payload carries a number for it; `sha256` on a `PostToolUse` with `ok: true` of a `Write`, `Edit` or `MultiEdit` made in a review pane (a binding with `role: reviewer`) to a file under that pane's round directory (`.workflow/<run>/reviews/<step>.<attempt>.r<round>/` in its checkout): the hash of the file as it is on disk after the write, taken only for a regular file that is not a link (no link on the way to it either) of at most 1 MiB; otherwise left out |
| `PreToolUse` for `Agent` (`Task` on older Claude Code) | `description` (cut to 120 characters) and `subagent_type` (cut to 64) from the tool's input |
| `SessionStart`, `SessionEnd` | `kind` (`claude`), and `source` or `reason` |

Nothing else is read from a tool's input or response: no command text past the first line, file contents, edit text, sub-agent prompt or tool output is forwarded. Text fields have control characters and runs of whitespace replaced by one space.

### Time limits

A hook that hangs stalls the agent's turn, so `session-event` bounds itself. It waits at most 5 seconds for the payload on standard input and drops the event if none arrives. Once started, the whole run may take 20 seconds (8 for a `SessionEnd`, which the agent waits for as it exits or clears), counted from the run's start. When the limit passes, the hook ends itself and the agent goes on. The limits are `CLI::SessionEventEntry::STDIN_WAIT`, `RUN_LIMIT` and `SESSION_END_LIMIT`. The `timeout` in the Claude Code hook entries (30 seconds, 10 for `SessionEnd`) is longer than these, so it is only a backstop; see [`hooks`](README.hooks.md).

### Delivery

The send to the daemon is bounded, because it now happens before every tool call: the connection must be taken within 0.2 seconds, and the hook then waits at most 0.3 seconds for the daemon's reply before closing. A line already written stays in the socket's buffer, so a daemon that is busy still reads it when it gets to it; a hung or restarting daemon costs a hook at most about half a second. The edit lock check runs before the send and is not affected by it.

It also appends every `SessionStart` and `SessionEnd` to `ledger.jsonl` in workspace's state directory (`$XDG_STATE_HOME/workspace`, default `~/.local/state/workspace`), mode 0600. Each line is JSON: `at`, `event` (`session_start` or `session_end`), `workspace`, `pane_slot` (`session:window.index`, which survives a tmux restart), `pane_id`, `tmux_server` (the tmux server's process id), `layout` (the tmux layout string of the pane's window), `session_id`, `transcript_path`, `cwd`, `role` (`reviewer` when `WORKSPACE_REVIEW_RUN` is set in the pane's environment, on both events; [`restore`](README.restore.md) never resumes such a session), and the payload's `source` or `reason`; missing fields are left out. The file is append-only. [`restore`](README.restore.md) reads it to recreate panes and resume their sessions, and [`review`](README.review.md) reads it for a workspace's sessions. It is written before the event goes to the daemon, so a missing daemon doesn't lose it, and a failed write never fails the hook. Outside tmux nothing is recorded.

A `SessionStart` for a pane bound with [`workspace binding`](README.binding.md) also prints the binding's `additionalContext` on stdout, for every `source`, so the agent knows its run, review or play (or plays) again after a restart, `/clear`, resume or compaction. Nothing is printed for an unbound pane, or for a binding made in another tmux session or pane slot. If the binding lists [packs](README.binding.md#packs), they are composed again and printed after the subject, so `/clear` and compaction do not lose them; a pack that can't be read leaves them out and the subject still prints. A lookup that fails prints nothing and never fails the hook.

## Examples

These show what hooks send. Running one records it as a real event: a session start writes a ledger row, and in a tmux pane the event reaches the daemon.

```sh
# As a Claude Code hook calls it, from the agent's pane
workspace session-event <<< '{"hook_event_name":"SessionStart","session_id":"abc"}'

# From a tmux pane, send to my-project instead of the pane's own session
workspace session-event --workspace my-project <<< '{"hook_event_name":"Stop"}'

# In a repo where another agent holds the edit lock: exits 2, deny message on stderr
workspace session-event <<< '{"hook_event_name":"PreToolUse","tool_name":"Edit","cwd":"/src/api"}'

# A Codex approval prompt, as Codex's hook sends it
workspace session-event --agent=codex <<< '{"hook_event_name":"PermissionRequest","tool_name":"Bash"}'
```
