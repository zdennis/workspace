# workspace self-update

Brings the running system in line with the installed `workspace`: restarts every agent daemon, re-installs the library sources and the workflow sources, then adds a summary line for every archived workflow run that has none. Run it after upgrading, so daemons run the new code and the global library and workflows match your configured sources.

It does not upgrade the binary itself. Install the new version first (for example with Homebrew), then run `self-update`.

## Usage

```sh
workspace self-update [--json]
```

| Option | Description |
|--------|-------------|
| `--json` | Print one JSON action document with a row per step |
| `-h`, `--help` | Show help |

It takes no arguments.

## Steps

The steps run in this order, each by calling the same code as the command shown:

| Step id | Equivalent command | What it does |
|---------|--------------------|--------------|
| `daemons` | `workspace daemon restart --all` | Restarts every running agent daemon (see [README.daemon.md](README.daemon.md#restart---all)) |
| `library` | `workspace library install` | Installs the `library.sources` entries into the global library (see [README.library.md](README.library.md)) |
| `workflows` | `workspace workflow install` | Installs the `workflows.sources` entries (see [README.workflow.md](README.workflow.md)) |
| `summaries` | `workspace workflow learn backfill` | Adds a line to the permanent runs summary file for each archived run that has none (see [README.workflow.md](README.workflow.md)) |

A step that fails does not stop the next one. A step counts as failed when:

- `daemons`: any daemon's restart failed.
- `library`: any source was refused, or the install reported a failure.
- `workflows`: the install failed.
- `summaries`: some archived runs could not be summarised (an unreadable run file, or a line that could not be built or written), or the summary file could not be written. The reason names how many runs. An unreadable file fails this step every time until you delete or repair it in `archive/`, and a damaged summary line does until you delete that line from `runs-summary.jsonl`; `workspace workflow learn backfill` names the runs.

## Output

Each step prints a header, then the lines its own command prints, then a verdict:

```
==> Agent daemons: workspace daemon restart --all
...
✓ Agent daemons ok
==> Library sources: workspace library install
...
✗ Library sources failed: 1 source(s) refused
==> Workflow sources: workspace workflow install
...
✓ Workflow sources ok
==> Run summaries: workspace workflow learn backfill
Run summaries: 0 added, 41 already there. File: /Users/you/.local/state/workspace/.workflows/runs-summary.jsonl
✓ Run summaries ok
```

On a terminal the `✓` lines are green and the `✗` lines red. Set a non-empty `NO_COLOR` to turn color off; color is also off when output is not a terminal. A step's error message is also written to stderr.

## Exit status

- `0`: every step passed.
- `1`: any step failed.
- With `--json`: `3` when only some steps failed, `1` when all did (as for other actions, see [README.json.md](README.json.md)).

## --json

Prints the action document; the collaborators' progress text goes to stderr so stdout holds only the document. `status` is `ok` when every step passed, `failed` when none did, and `partial` otherwise. Each row in `results` has the step id in `step`, its command in `command`, its title in `message`, and `outcome` (`ok` or `failed`) with the failure text in `reason` when failed.

```sh
workspace self-update --json | jq -r '.results[] | select(.outcome == "failed") | .reason'
```
