---
name: workspace-go
description: "Start a `workspace go` run from a ref, PR, ticket or text: `/workspace-go REF`, `/workspace-go \"TEXT\"`, or 'workspace go this', 'kick off a go run for PROJ-101', 'run rpiv on this', 'investigate PROJ-101'. Asks which workflow when none is named, dry-runs, then starts. Not following a run already going, `workflow start` or `workflow run`: use workspace-workflow."
argument-hint: '[REF | "TEXT"] [--workflow ID] [--input KEY=VALUE]... [--here] [--project NAME] [--text] [--base REF] [--file PATH] [--dry-run]'
---

Written against workspace 0.210.0; check with the working --help form.

Shared rules for `--json`, exit codes and error codes: [machine-contract](../workspace/references/machine-contract.md).

# workspace-go: start a go run

What the person typed after `/workspace-go`: $ARGUMENTS

If that line is empty or still reads a literal dollar-sign ARGUMENTS (a harness that does not fill it in), take the arguments from the person's message instead; if there are none, go to section 1.

Pass those words on to `workspace go` as they are: a REF or a quoted "TEXT", plus any of `--workflow ID`, `--file PATH`, `--input KEY=VALUE` (repeatable), `--here`, `--project NAME`, `--text`, `--base REF` and `--dry-run`. `workspace go --help` is the full list. Pass free text as one argument in single quotes, writing each `'` inside it as `'\''`, so the shell expands nothing in it. Before using a flag, check `workspace capabilities --json` `features.go` against the levels in "Start with go" of skill [workspace-workflow](../workspace-workflow/SKILL.md); if `features.go` is absent, tell the person `go` is missing and stop, and if it is below the level a flag the person typed needs, tell the person which flag this `workspace` lacks and stop. How a ref, a sentence and a lone word are read is in that section too.

Run each shell command below as one plain command. Add `--json` to every `go` call. Its fields sit under `results[0]`: `results[0].decision` (`workflow`, `source`, `route`), `results[0].branch`, `results[0].path` and `results[0].workspace`, which is null on a dry run that would make a new workspace.

## 1. Nothing typed

With no arguments, ask what to run, a ref (branch, pull request, issue, ticket key or link) or a sentence, and wait. Then go on with that.

## 2. No workflow named: ask

When neither `--workflow` nor `--file` was given, never let `go` pick silently.

1. Dry-run what the person typed: `workspace go ARGS --dry-run --json`. This dry run only finds `go`'s own pick; you do not show it as the plan. Note `decision.workflow` and `decision.source`: the workflow `go` would pick and where the pick came from (a `workflows.by_ref.KIND` or `workflows.default` config key, or the built-in fallback). A config default can sit in a project layer that reading the global config misses, so take it from the dry run. If this dry run is refused, go on without a suggestion; the dry run in section 3 decides whether the refusal stands.
2. List the workflows: `workspace workflow list --json`. Leave out rows whose `problems` is not empty and drills and labs: rows whose use-when says they are not for real work, the `drill` row, and ids starting `lab-`. Show each row's `id`, `title` and use-when text (the `workflows[].use_when` field); a row with an empty use-when is shown with its title or description.
3. Ask which to use. Put `go`'s pick first, marked as the suggested choice with where it came from ("go's default, from workflows.default"). In Claude Code use the question tool; otherwise ask in plain text and wait for the answer. The suggestion is `go`'s pick for the words as typed, without `--workflow`, so a lone lowercase word may be read differently once a workflow is named; the section 3 dry run shows what will run. Never start before the person chooses. Running unattended, record it with `workspace ask` and stop (skill workspace-inbox).
4. Add `--workflow ID` with the chosen id to the person's arguments and go to section 3.

## 3. Dry run, then start

1. Dry-run the full command, which is the one that counts and the one you show: `workspace go ARGS --workflow ID --dry-run --json` (or with the person's own `--workflow` or `--file`).
2. Show the person `decision.workflow`, `decision.route` (`start`: a new or reused checkout; `run`: in place; `task`: added to the plan of the run going here), the workspace (or, when it is null, the branch it would make), and the path.
3. If the person passed `--dry-run`, stop here.
4. Otherwise run the same command without `--dry-run`. Do not ask again: the person chose the workflow in section 2 or named it. Run exactly the command you dry-ran here, minus `--dry-run`. Adding `--workflow` can change how a lone lowercase word is read, which is why section 2's dry run is never the one shown.

## 4. After starting

Report the workspace it made or reused and the route. Then follow the after-start rule in "Start with go" of skill workspace-workflow: with route `start`, nothing comes to this pane; with `run` from this pane, `go` answers `parked`, so end your turn now and do not poll or run it again; with `task`, nothing is typed anywhere. To follow the run, use skill workspace-workflow.

## 5. Refusals

A refused `go` (dry run or real) prints an error code. Look it up in the Refusals table of skill workspace-workflow and do what it says; tell the person when it says so. Do not get round a refusal with `workflow start` or `workflow run` unless the person asks.
