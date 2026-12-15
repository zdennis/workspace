# workspace cockpit

Watch what needs you, and what is running and queued, in one full pane, and act on it. The cockpit draws the open situations of [`digest`](README.digest.md) by class, with a Work section of running and queued items under what needs you, and keeps both live. It lets you jump to a pane, peek at it, resume a stuck run, unpause a paused one, approve a gate, mark inbox items done, answer an agent's ask, and pause, hold, release, skip or move work.

## Usage

```sh
workspace cockpit [--once] [--width N] [--height N] [--class LIST] [--[no-]color]
```

## Options

| Option | Description |
|--------|-------------|
| `--once` | Print one frame and exit, with no terminal and no keys |
| `--width N` | Frame columns. Default: the terminal's, or 100 with `--once` |
| `--height N` | Frame lines. Default: the terminal's, or 40 with `--once` |
| `--class LIST` | Show only these digest classes, comma-separated (`stuck,need`). A repeated `--class` merges its values |
| `--color`, `--no-color` | Bold and inverse. Default: on in the terminal, off with `--once` |
| `-h`, `--help` | Show the help |

`--width` and `--height` must be positive numbers. An unknown class, an empty `--class` and a leftover argument are usage errors (exit 1).

The cockpit has no `--json`. For machine output, use [`digest --json`](README.digest.md#json) or `digest --follow --json` for situations, and [`work --json`](README.work.md) or [`next --json`](README.next.md) for work.

## Where to run it

Start it with `workspace cockpit` and quit with `q`. Run it in a plain tmux pane or window, or in any terminal. It needs a terminal on both stdin and stdout; without one it fails with `cockpit needs a terminal on stdin and stdout; use --once to print one frame`.

Don't run it in a `tmux display-popup`. On an iTerm2 `tmux -CC` client a popup draws nothing, and the prefix keys can't fire there to open or close it.

## What it shows

The frame has these parts, top to bottom:

```
Cockpit  1 stuck · 2 need you
STUCK (1)
> myapp              failed_check                                   3m
NEED YOU (2)
  myapp              Bash                                          now
  docs               gate: review                                   1h
WORK (2)
  myapp              running: Add the export                       4m
  @myapp             queued: Fix the docs                 @myapp#2  1h
── run-stuck:wr_2612060332095qgm:failed_check ──────────────────────
Reason: failed_check
Refs: run=wr_2612060332095qgm
Actions: r resume
(status line)
q quit j/k move f focus p peek P pause r resume u unpause a approve d done i ask h hold s skip t top
```

- **Header.** `Cockpit` and the digest's strip: each non-zero class count, or `all clear`. The counts follow the rows shown.
- **Groups.** One heading per class that has open situations, in class order (`stuck`, `need`, `default`, `fyi`, `progress`, `done`), named with the header's labels: `STUCK`, `NEED YOU`, `TO REVIEW`, `FYI`, `RUNNING`, `DONE`. Under each heading, one row per situation, newest first: workspace, reason and age (`now`, `5m`, `2h`, `3d`). One selection spans both lists: `j` and `k` walk the situations and the work rows in the order drawn, and the selected row starts with `>` and is inverse with color on. With nothing open, the frame says `Nothing is waiting on you: all clear.`
- **Work.** A `WORK (n)` heading under the `stuck` and `need` groups, with one row for each running or queued item, and each queue item held for a person (so `s` can skip it). A row is the owner (a workspace, or `@project` for a project's queue), the item's state and title, its place in its queue and its age. The place is `ws#N` for a workspace's queue and `@proj#N` for a project's, counted as [`work-queue list`](README.work-queue.md) counts, the current item included. A work item held in a workspace's queue shows as its `queue-held:` situation, and `s` skips it from there. When the work read is not complete, the header says `work partial` right after `Cockpit`: some rows may be missing. The section is left out when nothing is running or queued. `P`, `h`, `s`, `t` and a release `u` act on these rows.
- **Detail.** Four lines for the selected row. For a situation: its key, reason, refs and the action keys it offers. For a work item: its title, reason, run and the action keys it offers.
- **Status line.** Blank until something happens; then the result of the last act, or a note such as `not available here`. It clears on the next key, except `Live feed stopped: ...`, which stays until the feed works again.
- **Footer.** The key list.

Text an agent wrote (workspace names, reasons, peeked pane text) is escaped and cut to the width, so it can't move the cursor or break a line.

When the groups don't fit the height, the view folds them. The selected row and its heading always stay. The `stuck` and `need` groups fill the room first, then the Work section, and what is left out shows as `… N more`. Hiding the detail with Enter gives its four lines to the rows.

Below 60 columns the frame is one line: `Terminal too narrow: the cockpit needs 60 columns.`

## Keys

| Key | Does |
|-----|------|
| `j`, Down | Select the next row (stops at the last) |
| `k`, Up | Select the previous row (stops at the first) |
| Enter | Show or hide the detail block |
| `f` | Focus the situation's workspace window and pane |
| `p` | Peek: show the last 40 lines of the situation's pane in a box. Esc closes it |
| `r` | Resume a stuck run (asks y/N) |
| `u` | Unpause a paused run, or release a queued item from hold (asks y/N) |
| `P` | Pause a running item's run (asks y/N) |
| `h` | Hold a queued item (asks y/N) |
| `s` | Skip a queue item held for you (asks y/N) |
| `t` | Move a queued item to the top of its queue (asks y/N) |
| `a` | Approve the waiting gate (asks y/N) |
| `d` | Mark the situation's inbox items done (asks y/N) |
| `i` | Answer the situation's ask on a prompt line |
| `q`, Ctrl-C | Quit. The terminal is restored |
| Esc | Close a box |

A key the selected situation doesn't offer sets the status line to `not available here` and does nothing. Which situation offers which action key:

| Key | The situation needs |
|-----|---------------------|
| `f`, `p` | a pane and a workspace |
| `r` | a run, and a `run-stuck:` key (not a `lock-wait` or `gate:`) |
| `u` | a run and a `run-paused:` key, or a queued item that is on hold |
| `P` | a running work item with a run that is not paused |
| `h` | a queued item that is not on hold, in a workspace's or a project's queue |
| `s` | a queue item held for a person |
| `t` | a queued item with another queued item ahead of it. It is offered only then, since moving the first queued item to the top changes nothing |
| `a` | a run, and a `gate:` key |
| `d` | one or more inbox items |
| `i` | an ask |

The detail block's `Actions:` line lists the keys the selected situation offers, or `none`.

### Acts that confirm

`r`, `u`, `a`, `d`, `P`, `h`, `s` and `t` change something, so each opens a y/N line first, naming the target:

- `Resume run wr_2612060332095qgm? (y/N)`
- `Approve step review of run wr_2612060332095qgm? (y/N)`
- `Mark 2 inbox items done? (y/N)`
- `Unpause run wr_2612060332095qgm? (y/N)`, or `Release <item> from hold? (y/N)` on a held queue item
- `Pause run wr_2612060332095qgm? (y/N)`
- `Hold <item>? (y/N)`, `Skip <item>? (y/N)` and `Move <item> to the top of its queue? (y/N)`

Only `y` runs it; nothing in the cockpit changes a run or a queue without it. Any other key cancels, with `Cancelled: ...` on the status line. Each act calls the same command as its CLI verb (`workflow resume`, `workflow unpause`, `workflow pause`, `workflow approve`, `work-queue hold`, `release`, `skip` and `move --top`), so it refuses what the verb refuses. After `y`, the cockpit checks that the situation or item is still as it was shown. If it changed or is gone, the status line says `the situation changed or resolved; nothing done` or `the item changed or is gone; nothing done`, and nothing runs. Ctrl-C quits. The result of the act shows on the status line: the run's own hint after a resume, `Marked 2 inbox items done`, or the cause and hint of an error.

`f`, `p` and `i` don't ask:

- `f` and `p` read or switch focus and change nothing. A pane that has since gone says `pane %12 is gone`.
- `i` shows `<workspace> asks: <question>` as a prompt on the bottom row. Type the answer, Enter sends it, Esc or an empty line cancels. The answer goes to the asking workspace's own store, and is typed into the asking pane. When the ask has no pane, the answer is stored without typing and the status line says `(not typed: no pane)`. When the workspace's checkout can't be found, or doesn't belong to that workspace, it says `can't reach <workspace>'s questions`.

## `--once`

`--once` prints one frame to stdout and exits 0, with no terminal and no keys, so a script or a test can read what the cockpit would draw. Color is off unless `--color` is given; the frame is 100 columns by 40 lines unless `--width` and `--height` say otherwise. Escape bytes appear only with `--color`.

```sh
workspace cockpit --once --width 100 --height 30
```

## How it stays live

The cockpit reads the digest itself, in its own process. It draws its first frame at once from the digest's saved state and a work read that asks no agent daemon, so no lock or daemon can hold up the screen. It then follows the digest's change lines on a thread, which does the fold, and redraws as they arrive. `--once` has no such shortcut: it does a full fold, so its one frame is current. It starts no `workspace digest` process, so a running `digest --follow` isn't needed and doesn't conflict. Like any digest run, it takes the digest lock one batch at a time and writes the same `situations.json`.

Until the first fold lands, the frame is read only:

- With saved state, the header ends `· saved 5m ago, updating…` (`saved just now` when it is fresh), and the rows are the saved ones.
- With no saved state, the header says `reading the digest…`, the body says `Nothing to show yet: reading the digest…` instead of `all clear`, and the status line says `Reading the digest for the first time…`.
- `f` and `p` work on a saved row, and on a Work row before the full work read. Any other action key on a situation answers `Still reading; nothing was done.` and does nothing. The same answer comes for a Work row's keys (`P`, `h`, `u`, `s`, `t`) until the first full work read lands, which is a little after the first frame.
- If the first read fails, the keys stay off: a situation's key answers `Live feed stopped: ...; nothing was done.`, and a Work row's key answers `Could not read work: ...; nothing was done.` With saved state, the header then drops `updating…`. With none, the header says `could not read the digest` and the body `Nothing to show: could not read the digest.`

The header goes back to the plain counts when the first fold reports.

Work is read again every 3 seconds and after each digest change, on its own thread, since holding and releasing a queue item write no event. A read that fails shows `Could not read work: ...` on the status line and keeps the last items.

The selection follows a row, so a row keeps its selection while others open and resolve. When the selected situation resolves, the selection moves to the row now in its place. If the digest's revision goes back (a damaged state file that restarted at 0), the cockpit reads the document again. If the feed fails, or the digest follow ends on its own, the status line says `Live feed stopped: ...` (`Live feed stopped: the digest follow ended` for the latter); quit and start the cockpit again.

Quit works even when nothing is changing: it stops the follow thread, waits up to a second for it to end, and restores the screen.

## Examples

```sh
# Watch what needs you and act on it
workspace cockpit

# Only what blocks a person
workspace cockpit --class stuck,need

# One frame, for a script
workspace cockpit --once --width 100 --height 30

# Machine-readable situations: use the digest
workspace digest --json --class stuck,need
```
