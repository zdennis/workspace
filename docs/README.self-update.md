# workspace self-update

Brings the running system in line with the installed `workspace`: restarts every agent daemon, re-installs the library sources and the workflow sources, brings the installed bundles up to date, then adds a summary line for every archived workflow run that has none. Run it after upgrading, so daemons run the new code and the global library, workflows and bundles match their sources.

It does not upgrade the binary itself. Install the new version first (for example with Homebrew), then run `self-update`.

## Usage

```sh
workspace self-update [--yes] [--json]
```

| Option | Description |
|--------|-------------|
| `--yes` | Accept the new and changed commands of every installed bundle, without a chance to read them first (see [Bundles](#bundles)) |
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
| `bundles` | `workspace bundle install SOURCE`, for each installed bundle | Installs every installed bundle again from its recorded source (see [Bundles](#bundles)) |
| `summaries` | `workspace workflow learn backfill` | Adds a line to the permanent runs summary file for each archived run that has none (see [README.workflow.md](README.workflow.md)) |

A step that fails does not stop the next one. A step counts as failed when:

- `daemons`: any daemon's restart failed.
- `library`: any source was refused, or the install reported a failure.
- `workflows`: the install failed.
- `bundles`: any bundle could not be brought up to date, or has commands that wait for your yes. The reason names each one. Also when the record of installed bundles can't be read.
- `summaries`: some archived runs could not be summarised (an unreadable run file, or a line that could not be built or written), or the summary file could not be written. The reason names how many runs. An unreadable file fails this step every time until you delete or repair it in `archive/`, and a damaged summary line does until you delete that line from `runs-summary.jsonl`; `workspace workflow learn backfill` names the runs.

### Bundles

Each [bundle](README.bundle.md) is installed again from the source you gave when you installed it, one after the other. A branch can bring a newer version; a tag, a commit or a local directory that is still the same reports `Nothing changed`. An install that was interrupted is finished. With no bundles the step is `ok`.

It works from any directory. What the bundle needs is looked for in the checkout you installed it from, and its settings are updated in every project that has them. When a new version is the first one with settings, they are written to the project of that checkout. A setting you took out stays out, also when an update was interrupted and this run finishes it.

One bundle that fails doesn't stop the next:

| What happened | What to do |
|---|---|
| The new version has new or changed commands. They are printed, and the bundle is left as it is | Read them, then run the install the reason names: `workspace bundle install SOURCE --yes`. Run it inside the project when the bundle has settings; the reason says which. Or run `self-update --yes` |
| The checkout you installed it from is gone, and the bundle needs files or remotes | Run `workspace bundle install SOURCE` inside a git checkout of the project. The next `self-update` looks there |
| You started to remove the bundle, and that never finished (`bundle_removal_unfinished`) | Run `workspace bundle remove ID` to finish it. To keep the bundle, install it again |
| GitHub can't be reached, or `gh` is missing | Run `self-update` again later. The installed version still works |
| You edited a library entry of the bundle (`library_entry_exists`) | Rename or delete yours, then run it again |

`--yes` accepts what each source holds at that moment, for every bundle. Use it only when you trust all the sources. What else is checked or refused is the same as for an [install](README.bundle.md#commands-need-your-yes), and no option turns that off.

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
==> Bundles: workspace bundle install SOURCE
Bundle team from acme/bundles/team (commit 4f0c…) has these new or changed commands:
  changed: workflows/ship.yml steps.test.status
    before:
    | bin/test
    now:
    | bin/test --all
Bundle team: 1 new or changed command needs your yes, so the bundle was left as it is. Read it, then run `workspace bundle install acme/bundles/team --yes`.
✗ Bundles failed: team: 1 new or changed command needs your yes, so the bundle was left as it is. Read it, then run `workspace bundle install acme/bundles/team --yes`.
==> Run summaries: workspace workflow learn backfill
Run summaries: 0 added, 41 already there. File: /Users/you/.local/state/workspace/.workflows/runs-summary.jsonl
✓ Run summaries ok
```

On a terminal the `✓` lines are green and the `✗` lines red. Set a non-empty `NO_COLOR` to turn color off; color is also off when output is not a terminal. A step's error message is also written to stderr, and so are a bundle's commands, errors and warnings.

## Exit status

- `0`: every step passed.
- `1`: any step failed.
- With `--json`: `3` when only some steps failed, `1` when all did (as for other actions, see [README.json.md](README.json.md)).

## --json

Prints the action document; the collaborators' progress text goes to stderr so stdout holds only the document. `status` is `ok` when every step passed, `failed` when none did, and `partial` otherwise. Each row in `results` has the step id in `step`, its command in `command`, its title in `message`, and `outcome` (`ok` or `failed`) with the failure text in `reason` when failed.

The row of the `bundles` step also has `bundles`, a list with one row per installed bundle, sorted by id. It is empty when none is installed, and missing when the record of installed bundles can't be read.

| Key | What it holds |
|---|---|
| `id` | Which bundle |
| `outcome` | `installed` (a first install that was interrupted is now finished), `updated`, `unchanged` or `failed` |
| `version`, `source`, `ref`, `commit` | What is installed now, as in [`bundle install`](README.bundle.md#json). For a `failed` one, what was recorded before |
| `code`, `message` | The error code and text of a `failed` one, else null. The codes are those of [`bundle install`](README.bundle.md#errors), `bundle_removal_unfinished`, and `bundle_not_found` when the bundle was removed meanwhile |
| `commands` | The commands that wait for your yes, each with `place`, `change`, `old` and `new`. Empty unless `code` is `confirmation_required` |
| `new_commit` | The commit those commands were read at. Null when none wait, or for a local source |
| `accepted_commands` | The new and changed commands that `--yes` accepted in this run, in the same shape. Also for a `failed` bundle whose install stopped partway: the next run doesn't ask for them again |
| `projects`, `skipped_projects` | The projects whose settings were looked at, with what came of each setting, and the names of those left alone because their settings file is gone, as in [`bundle install`](README.bundle.md#json). Empty for a `failed` one |
| `warnings` | `code` and `message`, as for an install |
| `backups` | Paths of the settings files copied aside |

```sh
workspace self-update --json | jq -r '.results[] | select(.outcome == "failed") | .reason'

# The commands that wait for a yes, per bundle
workspace self-update --json | jq -r '.results[] | .bundles[]? | .id as $id | .commands[] | "\($id) \(.change) \(.place): \(.new)"'
```
