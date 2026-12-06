# workspace cockpit

Watch what needs you in a full pane, and act on it. The cockpit draws the open situations of [`digest`](README.digest.md) by class, keeps them live as they open and resolve, and lets you jump to a pane, peek at it, resume a stuck run, approve a gate, mark inbox items done or answer an agent's ask.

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

The cockpit has no `--json`. For machine output, use [`digest --json`](README.digest.md#json), or `digest --follow --json` to follow changes.

## Where to run it

Start it with `workspace cockpit` and quit with `q`. Run it in a plain tmux pane or window, or in any terminal. It needs a terminal on both stdin and stdout; without one it fails with `cockpit needs a terminal on stdin and stdout; use --once to print one frame`.

Don't run it in a `tmux display-popup`. On an iTerm2 `tmux -CC` client a popup draws nothing, and the prefix keys can't fire there to open or close it.

## What it shows

The frame has five parts, top to bottom:

```
Cockpit  1 stuck · 2 need you
STUCK (1)
> myapp              failed_check                                   3m
NEED YOU (2)
  myapp              Bash                                          now
  docs               gate: review                                   1h
── run-stuck:wr_2612060332095qgm:failed_check ──────────────────────
Reason: failed_check
Refs: run=wr_2612060332095qgm
Actions: r resume
(status line)
j/k move  f focus  p peek  r resume  a approve  d done  i ask  q quit
```

- **Header.** `Cockpit` and the digest's strip: each non-zero class count, or `all clear`. The counts follow the rows shown.
- **Groups.** One heading per class that has open situations, in class order (`stuck`, `need`, `default`, `fyi`, `progress`, `done`), named with the header's labels: `STUCK`, `NEED YOU`, `TO REVIEW`, `FYI`, `RUNNING`, `DONE`. Under each heading, one row per situation, newest first: workspace, reason and age (`now`, `5m`, `2h`, `3d`). The selected row starts with `>` and is inverse with color on. With nothing open, the frame says `Nothing is waiting on you: all clear.`
- **Detail.** Four lines for the selected situation: its key, reason, refs and the action keys it offers.
- **Status line.** Blank until something happens; then the result of the last act, or a note such as `not available here`. It clears on the next key, except `Live feed stopped: ...`, which stays until the feed works again.
- **Footer.** The key list.

Text an agent wrote (workspace names, reasons, peeked pane text) is escaped and cut to the width, so it can't move the cursor or break a line.

When the groups don't fit the height, the view folds them. The selected row and its heading always stay. The `stuck` and `need` groups fill the room first, and what is left out shows as `… N more`. Hiding the detail with Enter gives its four lines to the rows.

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
| `a` | a run, and a `gate:` key |
| `d` | one or more inbox items |
| `i` | an ask |

The detail block's `Actions:` line lists the keys the selected situation offers, or `none`.

### Acts that confirm

`r`, `a` and `d` change something, so each opens a y/N line first, naming the target:

- `Resume run wr_2612060332095qgm? (y/N)`
- `Approve step review of run wr_2612060332095qgm? (y/N)`
- `Mark 2 inbox items done? (y/N)`

Only `y` runs it. Any other key cancels, with `Cancelled: ...` on the status line. Ctrl-C quits. The result of the act shows on the status line: the run's own hint after a resume, `Marked 2 inbox items done`, or the cause and hint of an error.

`f`, `p` and `i` don't ask:

- `f` and `p` read or switch focus and change nothing. A pane that has since gone says `pane %12 is gone`.
- `i` shows `<workspace> asks: <question>` as a prompt on the bottom row. Type the answer, Enter sends it, Esc or an empty line cancels. The answer goes to the asking workspace's own store, and is typed into the asking pane. When the ask has no pane, the answer is stored without typing and the status line says `(not typed: no pane)`. When the workspace's checkout can't be found, or doesn't belong to that workspace, it says `can't reach <workspace>'s questions`.

## `--once`

`--once` prints one frame to stdout and exits 0, with no terminal and no keys, so a script or a test can read what the cockpit would draw. Color is off unless `--color` is given; the frame is 100 columns by 40 lines unless `--width` and `--height` say otherwise. Escape bytes appear only with `--color`.

```sh
workspace cockpit --once --width 100 --height 30
```

## How it stays live

The cockpit reads the digest itself, in its own process: it reads the digest document once, then follows the digest's change lines on a thread and redraws as they arrive. It starts no `workspace digest` process, so a running `digest --follow` isn't needed and doesn't conflict. Like any digest run, it takes the digest lock one batch at a time and writes the same `situations.json`.

The selection follows a situation, so a row keeps its selection while others open and resolve. When the selected situation resolves, the selection moves to the row now in its place. If the digest's revision goes back (a damaged state file that restarted at 0), the cockpit reads the document again. If the feed fails, the status line says `Live feed stopped: ...`; quit and start the cockpit again.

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
