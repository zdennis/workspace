# workspace hooks

Manage the hooks workspace installs into coding agents' own settings files. [`init`](README.init.md#agent-session-hooks), [`start`](README.start.md) and [`doctor --fix`](README.doctor.md) install them; `hooks uninstall` takes them out.

## Usage

```sh
workspace hooks uninstall --agent KIND [--name WS | --project [NAME]] [--dry-run] [--json]
```

## Options

| Option | Description |
|--------|-------------|
| `--agent KIND` | The agent whose hooks to remove: `codex` or `claude` (any case). Required |
| `--name WS` | `claude` only: the checkout of workspace `WS` instead of the current directory |
| `--project [NAME]` | `claude` only: every checkout of the project, main and worktrees (a worktree without a workspace config too). `NAME` is a project name, a path in it or a member workspace; bare, it is the current directory's project. Not with `--name` |
| `--dry-run` | Say what would be removed, and change nothing |
| `--json` | Print one action document (below) |

## Details

For `codex` it edits `$CODEX_HOME/hooks.json` (default `~/.codex/hooks.json`); for `claude`, the current project's `.claude/settings.json`. Only hook handlers whose command is workspace's go: the current guarded command and the older unguarded `workspace session-event --agent codex`. A matcher group left with no handler goes with them, and so does an event left with no group. Your own hooks, a group that mixes yours with workspace's (yours stay), and every other key in the file are left as they were.

The file is backed up first (`hooks.json.workspace-backup-<timestamp>`, see [`init`](README.init.md#agent-session-hooks)) and replaced in one rename, so Codex never reads half a file; a symlinked file is written at its target. Running it again finds nothing and changes nothing, with no backup.

`workspace init`, `start` and `doctor --fix` install the hooks again when Codex is on `PATH`; run `init --no-install-hooks` to skip that step. To stop `start` from touching the file, run `workspace config set codex.hooks.install false` (see [`start`](README.start.md)); `init` and `doctor --fix` are explicit and still install.

The hooks workspace installs for Claude Code cover `SessionStart`, `SessionEnd`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `Stop`, `StopFailure`, `SubagentStop`, `Notification` and `PermissionRequest` (`workspace init --install-hooks` lists them). `StopFailure` is the one that tells the agent daemon a turn ended on an API error, so it can [recover the agent](README.agentd.md#recovering-from-an-api-error). `PermissionRequest` names the tool a permission dialog asks about, for [`waiting_tool` and `waiting_input`](README.sessions.md#waiting-detail), and is the hook through which the [permission policy](README.config.md#permission-policy) answers a dialog for you (Codex's `PermissionRequest` does the same; its hooks must be trusted). `PostToolUseFailure` fires in place of `PostToolUse` when a tool fails, so the daemon can close that tool instead of leaving it open. Claude Code 2.1.316 does not send it on Esc. `hooks uninstall` removes them with the rest.

Hooks installed before `PostToolUseFailure` was added read as out of date: `workspace doctor` reports the project's hooks as not installed, and a tool that failed stays open in `sessions --json` (`open_tools`) until the next hook event. Run `workspace init` again to add it. Esc sends neither hook, so it is not what this is about; see `question_open` after Esc in [`workflow`](README.workflow.md).

Each Claude Code hook entry carries a `timeout`: 10 seconds for `SessionEnd`, 30 for the rest. Each is longer than the limit `session-event` sets on itself (see [`session-event`](README.session-event.md#time-limits)), so the hook ends itself first and Claude Code's timeout is only the backstop. Hooks installed before the timeout was added read as out of date: `workspace doctor` reports them as not installed until you run `workspace init` (or `doctor --fix`) again, which updates each entry in place and adds no second one; `hooks uninstall` removes it as before. A `.claude/settings.json` that is committed to git shows a diff after that. Codex's timeouts are unchanged.

### Other checkouts (`--name`, `--project`)

Without them, `claude` works on the checkout of the current directory. `--name WS` works on that workspace's checkout and `--project` on every checkout of the project; each gets its own file, backup and result. A checkout whose directory is gone is `skipped`; one whose file can't be read is `failed` and the others still go. Codex's file is user-level, so `--agent codex` with `--name` or `--project` (or both flags together) is a `usage` error. Unknown names fail with `unknown_workspace`, `not_in_workspace` or an uncoded `error` when no project is found.

With `--name` or `--project` each result row also has `checkout` (the directory) and `workspace` (`null` for a worktree with no config); `path` is its settings file. `status` is `partial` and the exit code 3 when some checkouts failed, `failed` and 1 when all did, in text mode too. A row's `outcome` can also be `failed` (`reason` is the error code, such as `hook_settings_unreadable`) or `skipped` (`reason` `checkout_missing`).

```sh
workspace hooks uninstall --agent claude --project --dry-run --json
```

### JSON output

One [action document](README.json.md) with one row (one per checkout with `--name`/`--project`):

```json
{"schema_version":1,"ok":true,"action":"hooks uninstall","status":"ok",
 "results":[{"workspace":null,"outcome":"removed","reason":null,"message":null,
   "agent":"codex","path":"/Users/me/.codex/hooks.json","removed":10,
   "backup":"/Users/me/.codex/hooks.json.workspace-backup-20261018090000","dry_run":false}],
 "warnings":[],"summary":{"removed":1}}
```

`outcome` is `removed`, `would_remove` (with `--dry-run`; `status` is then `dry_run`) or `not_installed` (nothing of workspace's in the file, or no file). `removed` counts hook handlers; `backup` is `null` unless a file was written.

Errors: `unknown_agent_kind` for an agent workspace installs no hooks for (`details.known` lists the ones it does), `hook_settings_unreadable` for a file that isn't a JSON object with a `hooks` object (left alone), and `usage` when `--agent` is missing.

## Examples

```sh
# See what would go from Codex's hooks.json first
workspace hooks uninstall --agent codex --dry-run

# Stop Codex reporting to workspace, keeping your own hooks
workspace hooks uninstall --agent codex

# Clean up one workspace's checkout
workspace hooks uninstall --agent claude --name my-feature

# Preview every checkout of this project
workspace hooks uninstall --agent claude --project --dry-run

# A script removing the hooks and reading the outcome
workspace hooks uninstall --agent=codex --json
```
