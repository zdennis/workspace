# workspace capture

Read a tmux pane's scrollback buffer and print it to stdout. Auto-detects the project from the current directory when the project name is omitted.

## Usage

```sh
workspace capture [project] [options]
```

## Options

| Option | Description |
|--------|-------------|
| `--name WS` | The project, as an option; same as the positional `[project]`. Giving both with different names is a usage error |
| `--pane N` | Target pane by zero-based index, `window.pane` (e.g. `0.1`), a tmux pane id (e.g. `%19`, from `workspace sessions --json`), `bottom` for the last pane, or a title substring (e.g. `Claude Code`), matched against the raw pane title then the agent label shown in `workspace sessions` TITLE; the first matching pane wins, so use `window.pane` or a `%id` to be exact (default: `bottom`) |
| `--lines N` | Number of lines from the bottom to capture (default: 100, must be positive) |
| `--all` | Capture the full pane history up to tmux's `history-limit` (mutually exclusive with `--lines`; with `--json`, still capped at 2000 lines) |
| `--json` | Print one JSON line instead of text: the pane's facts, its lines and a cursor (see [JSON document](#json-document)). `--lines` is at most 2000 with `--json` |
| `--follow` | With `--json`, keep reading the pane and print one JSON line per change (see [Following a pane](#following-a-pane)). Not with `--all` |
| `--since CURSOR` | With `--follow`, the `cursor` of an earlier capture of this pane: if the screen still matches it, nothing is repeated |
| `--interval SECONDS` | With `--follow`, seconds between reads (default `1`; below `0.25` is raised to `0.25`) |

## Details

Output is printed to stdout, making it composable with pipes and other tools.

**Pane targeting** — defaults to the bottommost pane (highest index at invocation time). The pane is read by its tmux pane id once it is resolved, so a pane in any window is the one captured, not the pane with the same index in window 1. Use `--pane N` for a specific zero-based index, `--pane 0.1` for `window.pane` (from `workspace sessions`), `--pane %19` for a tmux pane id (from `workspace sessions --json`), `--pane "Claude Code"` for a title substring, or `--pane bottom` to be explicit. A title is matched against the raw pane title, then the agent label shown in `workspace sessions` TITLE (e.g. `Claude Code`); the first matching pane wins, so use `window.pane` or a `%id` to be exact.

**Line range** — by default captures the last 100 lines of the scrollback buffer using `tmux capture-pane -S -100`. Use `--lines N` for a different count. Use `--all` to capture everything up to tmux's `history-limit` setting (equivalent to `tmux capture-pane -S -`).

**`--all` and `--lines` are mutually exclusive** — specifying both raises an error.

**Output format** — plain text with no ANSI escape sequences. Programs that use the alternate screen (vim, less, htop) will show their current visible screen state, not scrollback history.

**Auto-detection** — when no project is given, the project is detected from the current working directory the same way `workspace run` and `workspace focus` do.

## JSON document

`--json` prints one line, `{"schema_version":1,"ok":true,"workspace","pane","lines","truncated","cursor"}`:

- `pane` is `{"id","window","index","kind","state"}`: the tmux pane id (`%19`), its window and pane index, and the agent `kind` and `state` as `sessions --json` gives them. `kind` and `state` are `null` when the workspace's agent daemon is not running or does not answer within 0.5 s; the capture still succeeds.
- `lines` is the text split into lines, with invalid UTF-8 replaced and trailing empty lines dropped. It holds at most `--lines` lines (2000 at most) and 256 KB of JSON-encoded text. Lines are dropped from the top to fit. One line that alone is over 256 KB is cut to its tail.
- `truncated` is `true` when any line was dropped or cut.
- `cursor` is an opaque string (`c1.…`) naming the pane and a hash of the `lines` sent. Treat it as a token: pass it back as `--since`.

Errors are the usual [error envelope](README.json.md#failure) on stdout, with exit 1:

| Code | When |
|---|---|
| `no_session` | The workspace has no running tmux session. `details.workspace` |
| `no_such_pane` | No pane matches `--pane`. `details.pane` |
| `pane_gone` | tmux could not read the pane |
| `usage` | A bad flag combination, `--lines` over 2000 with `--json`, a malformed `--since` or a `--since` for another pane |

These flag combinations are `usage` errors: `--follow` without `--json`, `--since` or `--interval` without `--follow`, `--follow` with `--all`, and `--lines` over 2000 with `--json`. A malformed `--since` is rejected before tmux is called.

## Following a pane

`capture --follow --json` reads the pane every `--interval` seconds and prints one flushed JSON line per change, until the pane or session goes away or the process is interrupted. Each record carries the full `pane` object, `{id, window, index, kind, state}`, read once when the stream starts.

```json
{"type":"lines","pane":{"id":"%19","window":0,"index":1,"kind":"claude","state":"idle"},"seq":1,"text":["..."],"reset":true,"truncated":false,"cursor":"c1...."}
{"type":"follow_ended","pane":{"id":"%19","window":0,"index":1,"kind":"claude","state":"idle"},"reason":"pane_gone","cursor":"c1...."}
```

How a client keeps the view:

- `reset: true`: replace the whole view with `text`. `truncated` says whether the lines were cut to fit the caps.
- `reset: false`: append `text` to the view, then trim the view to the last `--lines` lines. `truncated` is `false`.
- Nothing is printed while the screen is unchanged. `seq` counts the `lines` records from 1.
- An append may drop lines from the top only when the previous screen filled the `--lines` window (or was cut by the caps). Any other redraw is a reset.
- The first record is the tail with `reset: true`, unless `--since` matched: when the cursor names this pane and its hash matches the current screen, nothing is sent first and the stream waits for a change. The hash is over the lines after the caps, so a `--lines` that differs from the call that made the cursor never matches, and the first record is a reset tail.
- A `--since` for another pane is a `usage` error.

The stream ends with a `follow_ended` record whose `reason` is `pane_gone` (the session lists panes but not this one), `session_gone` (the session is no longer listed) or `interrupted` (SIGINT or SIGTERM). Every one of these endings exits 0, so read `reason` to tell them apart. Its `cursor` is the last cursor emitted, the matched `--since`, or `null`. When the pane listing comes back empty, the read is treated as failed and that poll is skipped. The interval defaults to 1 s and is raised to 0.25 s when shorter.

If an unexpected error stops the stream, the last line is the CLI's `{"ok":false,"code",...}` error envelope with no `follow_ended` record. A client should treat any end of stream without `follow_ended` as the end. A closed pipe ends the command quietly.

Follow runs only `tmux capture-pane` and `list-panes`; it does not need the agent daemon.

## Examples

```sh
# Last 100 lines of the bottommost pane (project auto-detected from cwd)
workspace capture

# Explicit project
workspace capture scooter

# Last 200 lines
workspace capture scooter --lines 200

# Full history
workspace capture scooter --all

# Specific pane by index
workspace capture scooter --pane 1

# Composable — pipe to other tools
workspace capture scooter | grep ERROR
workspace capture scooter | tail -20
workspace capture scooter | claude -p 'summarize the errors'

# Save scrollback to a file
workspace capture scooter --all > /tmp/scooter-history.txt

# One JSON document, then follow from its cursor
workspace capture scooter --pane %19 --json
workspace capture scooter --pane %19 --follow --json --since 'c1.…'
```
