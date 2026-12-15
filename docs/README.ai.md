# workspace ai

What each of a workspace's AI panes runs, and the managed way to restart one: `ai restart` stops the pane's coding agent and types its resume line, so the conversation picks up where it left off. `ai monitor` starts a second agent in the current pane that keeps the main agent pane moving. The fresh-conversation variant is `agent-run restart`, which types `/clear` and a prompt instead; each verb's help names the other.

## Usage

```sh
workspace ai list [--name NAME] [--pane PANE] [--json]
workspace ai status [--name NAME] [--pane PANE] [--json]
workspace ai restart [--pane PANE] [--name NAME] [--force] [--resume ID] [--wait] [--timeout DURATION] [--json]
workspace ai monitor [--name NAME] [--main-pane PANE] [--dry-run]
```

## Options

| Option | Description |
|--------|-------------|
| `--name NAME`, `--workspace NAME` | Workspace name (default: detected from cwd) |
| `--pane PANE` | A pane id (`%19`) or window.pane (`0.1`); `restart` defaults to the first restartable pane in the snapshot's own order |
| `--force` | `restart`: discard an unsubmitted draft or stop a mid-turn agent |
| `--resume ID` | `restart`: resume this session id instead of the snapshot's |
| `--wait` | `restart`: wait for the restart to finish and report how it went |
| `--timeout DURATION` | `restart`: longest wait for the relaunched agent; default 60s, at most 600s |
| `--main-pane PANE` | `monitor`: the main agent pane (`%12`), named in the start prompt; by default the monitor finds it each tick |
| `--dry-run` | `monitor`: print the agent command line and exit; binds nothing and starts nothing |
| `--json` | One action document on stdout (see [the JSON contract](README.json.md)); text goes to stderr |

## Details

`list` and `status` (the same rows, both read-only) show every pane of the workspace that runs a coding agent: its kind, state and the exact line `ai restart` would type — the kind's resume form, `--resume <session-id>` from the daemon's snapshot when it knows one, else the continue form (`claude --continue`; `codex resume --last`). A pane whose flags can't be read from the tmuxinator config shows no command, and neither does a kind that can't be restarted.

The agents of raw tmux sessions no workspace's daemon owns (the sweep's blind spot) come last, marked unmanaged and not restartable: with no daemon there are no claims, no hook events and no confirmation, which is exactly the fragility a managed restart exists to avoid. Their state and session id are always null, since only hooks report those.

`restart` is daemon-mediated: the CLI asks the pane's agent daemon, which checks the pane, takes its restart claim (a second restart is refused with `restart_in_progress`), and only then acts:

1. **Pre-checks, before anything is signalled.** A pane waiting on a person (a permission prompt or a question) refuses (`pane_waiting`), whatever the flags. An unsubmitted draft in the input box refuses (`pane_has_draft`) unless `--force`; a mid-turn pane refuses (`pane_busy`) unless `--force`. Codex has no draft check (its screen can't be checked for a dialog): the row warns `unsupported_agent` (in `warning_code`, its message in `warning`) and the restart goes on.
2. **Stop.** SIGINT to the agent's process only, after identity checks, and only when a shell wrapper sits above it (`unsupported_agent` otherwise — the signal must never fall through to a wrapper that starts a new, empty conversation).
3. **Relaunch.** The daemon waits for the stopped agent to leave the pane, types the resume line under the delivery lock, waits for the new agent to be ready, and waits for the SessionStart hook that names the relaunched session. A pane whose hooks don't reach the daemon stands confirmed by readiness alone.

Every attempt, including every refusal, leaves exactly one `ai_restart` line in the event log (see [the event log](README.event-log.md)); the side that refuses writes it, so no path writes twice.

If the stop succeeded but the relaunch did not take (typing, readiness or the SessionStart confirmation), the outcome is `relaunch_failed`: the agent is down, and the message shows the line to type by hand. There is no undo step.

Carried flags (e.g. `--dangerously-skip-permissions`) are read from the agent's process and kept for Claude; Codex carries none in this version.

## ai monitor

`ai monitor` is run inside a tmux pane (it reads `$TMUX_PANE`). It binds that pane to the built-in `ai-monitor` pack, then replaces itself with the workspace's default coding agent, started on the pack. It has no `--json`: a successful run replaces the process, so there is no document to print. `--dry-run` prints the command line that would start and changes nothing.

The monitor reads the main agent pane, nudges it when it has sat idle or finished a turn for a few minutes (at most three nudges an hour), runs `workspace handoff check` on it, and records a dialog it is waiting on. The start prompt tells the agent to keep a schedule of five minutes or less running that re-reads the pack, so it wakes on that schedule whatever harness it runs. It finds the main pane each tick (the non-review agent pane with the lowest window and index that is not its own); `--main-pane %N` names one instead. It never edits files, never presses keys on a permission dialog (it records those with `workspace inbox add`), and never types into a pane bound to a workflow run: for a stalled run it adds one inbox item and leaves moving the run to the person or `workflow sweep`.

A configured agent command of the form `cmd --continue || cmd` is reduced to its last alternative, so the monitor starts a fresh conversation and does not resume the main agent's, which it shares a directory with.

Because the pane is bound to the pack, a restart, `ai restart`, `restore`, a recovery, `/clear` or `handoff new` hands the pack back through the SessionStart hook, and the pack re-creates the five-minute schedule if the restart dropped it. If the binding failed at start, the monitor still runs, with a warning, but it does not get its schedule back after a restart; run `ai monitor` again in that pane.

Any agent kind can start a monitor: the start prompt tells the agent to set up the five-minute schedule itself, so whether its harness has a scheduler is discovered at runtime, and a harness with none follows the pack once and records that with `workspace inbox add`. Without `$TMUX_PANE` it refuses with `monitor_no_pane` and starts nothing. In a pane a going workflow run owns it refuses with `pane_bound_to_run`, since binding the monitor there would take the pane from the run.

No shipped template opens a monitor pane. Run `workspace ai monitor` by hand in a second pane (never the main agent's own), or have a template set open one with `{{MONITOR_COMMAND}}`, which renders `workspace ai monitor`, placed after the agent pane. See "Adding a monitor pane" in [the template docs](README.template.md).

## Examples

```sh
workspace ai list    # every pane of the current directory's workspace that runs an agent
workspace ai list --pane %19    # one pane: its kind, state and the exact resume line
workspace ai restart    # stop the first restartable pane's agent and relaunch it where it left off
workspace ai restart --pane %19 --wait    # restart one pane and wait for the outcome
workspace ai restart --force    # stop the agent even though it is mid-turn or holds a draft
workspace ai restart --resume 123e4567-… --json    # resume a named session, for a script
workspace ai monitor    # bind this pane and start the monitor agent here
workspace ai monitor --dry-run    # print the command that would start, without binding or starting
workspace ai monitor --main-pane %12    # pin the main pane instead of letting the monitor find it
```
