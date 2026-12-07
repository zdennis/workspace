# workspace fan-out

Send one message to the main agent pane of every running workspace whose name matches, without naming each workspace. The text goes through each workspace's agent daemon and waits for an idle pane, so a busy agent gets it when its turn ends (the same path as `agent-run send --when-idle`). One workspace failing does not stop the others.

## Usage

```sh
workspace fan-out [--name-matches TEXT]... [--body TEXT | TEXT... | -] [--dry-run] [--include-runs] [--json]
```

With no `--name-matches`, the message goes to every running workspace, so run with `--dry-run` first.

## Options

| Option | Description |
|--------|-------------|
| `--name-matches TEXT` | Pick workspaces whose name contains TEXT, ignoring case (repeatable; any one match picks it). A blank TEXT is a usage error |
| `--body TEXT` | The message (or `-` to read it from stdin); else give it as words after the options. Not together with words |
| `--dry-run` | List the panes the message would go to and send nothing |
| `--include-runs` | Also send to a pane a going workflow run owns (default: skip it) |
| `--json` | Print one action document with a row per workspace |

A bare `-` as the message reads it from stdin. `--` ends the options, so a message may start with `-`. The message is at most 32 KB.

## Row outcomes

Each matched workspace gets one row with a `workspace` and an `outcome`:

| Outcome | Meaning |
|---------|---------|
| `delivered` | Typed into the pane now (`pane`, `id`) |
| `queued` | The pane was busy; the daemon will type it at the turn's end (`pane`, `id`, `position`) |
| `would_send` | Dry run only: the pane the message would go to |
| `skipped` | Not sent, and not a failure. `reason` is `self` (your own pane, from `TMUX_PANE`), `run_owned` (a going workflow run owns the pane; `run` names it; use `--include-runs` to send anyway) or `unknown_liveness` (tmux could not say whether the workspace runs) |
| `failed` | The send failed: `code`, `message`, `details`. `maybe_delivered: true` means the text may already be in the pane, so do not resend blindly |

## Exit codes

| Code | When |
|------|------|
| 0 | At least one row was delivered, queued or listed (`would_send`) and none failed |
| 3 | Some rows failed and others did not (`partial`) |
| 1 | Every row failed, every row was skipped (no pane got the message), or no running workspace matched (`no_matching_workspaces`) |

Skipped rows are never failures, but a run where every row is skipped exits 1 with `status: failed`, so a script can tell that nothing was sent.

The human summary counts queued rows as sent, for example `Sent to 3 of 4 workspaces (1 queued); 1 skipped`. A dry run lists each `would_send` row (`  name: would_send`); a real send lists only the rows that were not delivered.

## JSON document

```json
{"schema_version":1,"ok":true,"action":"fan-out","status":"ok","warnings":[],"summary":{"delivered":1,"queued":1,"skipped":1},
 "results":[
  {"workspace":"api","outcome":"delivered","pane":"%12"},
  {"workspace":"web","outcome":"queued","pane":"%15","id":"q1","position":1},
  {"workspace":"docs","outcome":"skipped","reason":"self","pane":"%7"}]}
```

`status` is `ok`, `dry_run`, `partial` or `failed`. An error such as `no_matching_workspaces` is the usual [error envelope](README.json.md#failure).

## Examples

```sh
# Which agents would hear it, nothing sent
workspace fan-out --name-matches myapp --dry-run

# Words after the options are the message
workspace fan-out --name-matches myapp Please rebase onto main

# Two filters
workspace fan-out --name-matches myapp --name-matches docs --body "Stop and commit"

# Read the message from stdin, for a long or piped one
workspace fan-out --name-matches myapp -

# One row per workspace, for a program
workspace fan-out --name-matches myapp --json Status please
```
