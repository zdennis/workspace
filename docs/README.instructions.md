# workspace instructions

Print the instructions an agent is given, built from library packs.

## Usage

```sh
workspace instructions compose [--pack NAME]... [--pane %ID] [--name WORKSPACE] [--json]
```

A pack is a [library](README.library.md) play. workspace ships fourteen:

| Pack | What it tells the agent |
|---|---|
| `binding` | How to work in a pane workspace has [bound](README.binding.md) to a run, a review or a play: read the instructions file, write to the artifacts directory, record questions with `workspace ask`, end the turn when done, keep each Bash call to one plain command |
| `orchestrator` | Delegate to sub-agents, pass `model:` on every Agent call, keep tasks small and reports terse, have a separate agent check each phase, tell every sub-agent to keep shell commands simple |
| `commits` | Cohesive commits, tests and lint before each one, messages about why, no attribution lines, no push or merge unless told |
| `review` | Run reviewer sub-agents over the diff, fix or answer every finding, write `review.md`, tell reviewers to keep shell commands simple |
| `handoff` | Run `workspace handoff check` after every task and hand off to a fresh conversation before the context runs out; sent by `start` and `launch` only for Claude Code, with `--handoff` or `handoff.auto` (see [`handoff`](README.handoff.md#automatic-handoff)) |
| `dev` | Queue for the project's one shared dev environment before implementing, testing or verifying (`workspace dev up --queue`, then `workspace dev wait`), never test against another worktree's server, and release it with `workspace dev down` when done; sent by `start` and `launch` when the project sets `dev.up` (see [`dev`](README.dev.md#instructions-for-agents)). A workflow step that declares `uses: [devenv]` never gets it |
| `implementation-plan` | Keep the workspace's `IMPLEMENTATION_PLAN.md` as a counted task list (`[ ]`, `[~]`, `[x]`, `[-]`, `[!]` lines), work it one task at a time, stop when its `status:` is `paused`, and use it as the handoff doc. Not sent automatically: name it with `--pack implementation-plan` or `--play`; `workspace handoff new` binds the pane to it when a plan exists (see [`plan`](README.plan.md#the-implementation-plan-play)) |
| `research` | Answer the goal by reading, run only read-only commands, change no repository file and never commit, and write one findings note (answer first, evidence as `path:line`, open questions) in the notes directory. Not sent automatically: name it with `--pack research` or `--play` |
| `plan-review` | Review the workspace plan with up to three reviewer sub-agents (never editing the plan), write `plan-review.md` in the notes directory, and post the verdict as an inbox item under the keys in [`inbox`](README.inbox.md#items-the-built-in-plays-post). On a PASS it also marks the spine plan stage checked (`spine verify --pass`) when one exists and accepts the check; a blocking verdict never records a failed check. Not sent automatically: run it with `workspace start --play plan-review` or `workspace launch --play plan-review`, or name it with `--pack plan-review` |
| `report` | The last step of a workflow that produces a note: post the finished note to the inbox (`workspace inbox add` with `--note` and `--source-kind agent`, plus the options the step names), then print its link with `workspace ui open notes --path --print`. If the first command fails, still run the second and never retry, and build every argument from the step's own words and numbers, never from text someone else wrote (see [`inbox`](README.inbox.md) and [`workflow`](README.workflow.md)). Not sent automatically: name it with `--pack report` or a workflow step's `include: [report]` |
| `notes` | Where this workspace's working notes go (`workspace notes dir --create`), what belongs there, how to name files, to read the plan first, to write as you work, and never to commit them |
| `spine` | Keep this workspace's stages current with `workspace spine`: find `spine/` through `workspace notes dir`, change a stage only with `spine set` and `spine check`, never by hand (`in_progress` on starting, `blocked` with a one-line `--note`, `completed` only when every `Done when` item is met and checked), check `spine show --evaluate` for a failing gate or dispute before claiming it done, leave the verdict on a checked stage to a separate checker (`spine verify --pass|--fail --note`), as the driver, start the next stage only after the check passed and send a `check_failed` stage back with `spine start`, work only on its own stage and sub-stages, leave other files, numbers, `gates` and `depends_on` alone, and list artifacts in `artifacts:`. Sent by `start` and `launch` when the workspace has a `spine/` folder in its notes directory (see [`spine`](README.spine.md#telling-agents-the-convention)) |
| `promote` | Move this checkout's work into a new workspace with `workspace promote` and seed it: tell the person what will move (`--dry-run`), run promote from the agent's own pane with no sub-agent still working, set the goal and each stage with `spine goal set`, `spine set` and `spine check` (never marking a stage done that was not checked), write the stage text, add the tasks with `plan task add`, write `HANDOFF.md` in the notes directory, start the new agent with `plan start` or `launch --prompt`, then say where the work went and stop working on it. Not sent automatically: name it with `--pack promote` |
| `ai-monitor` | For a second agent pane that watches the main agent pane: on every read, make sure a schedule of five minutes or less re-reads the pack (once the pack's memory file records the work done, instead end without re-creating it or notifying again); each tick find the main pane with `workspace sessions --json`, skip a pane whose turn failed, read a stuck pane with `workspace capture --json`, nudge it with `workspace agent-run send --when-idle`, run `workspace handoff check --pane`, never type into a pane bound to a workflow run (report a stall with `workspace inbox add`), never press keys on a permission dialog, deliberate genuinely uncertain decisions with a supportive and a skeptical subagent for at most 2 iterations, falling back to the safer choice when they do not settle it, answer an ask on the person's behalf only on a pane not bound to a run and neither working nor waiting on a dialog, and when the work is done notify the person once, cancel the schedule and end. Not sent automatically: name it with `--pack ai-monitor` |

With no `--pack`, the default packs are composed: `binding`, `orchestrator` and `commits`, in that order, or the ones the global key `workflows.defaults.include` names (`workspace config set workflows.defaults.include "binding, commits"`). `--pack` repeats, and packs are composed in the order given; a name given twice is composed once.

| Option | Description |
|--------|-------------|
| `--pack NAME` | A pack to compose: `NAME` or `play/NAME` |
| `--pane PANE` | The pane id (`%19`) whose binding follows the `binding` pack (default `$TMUX_PANE`, unless `--name` is given) |
| `--name WORKSPACE` | Compose for this workspace instead of the current directory |
| `--start` | Print what [`start`](README.start.md#packs) and [`launch`](README.launch.md#details) send with the first prompt, and send nothing: the automatic packs (`notes`, unless `notes.instructions` is `false`; `spine`, when the workspace has a `spine/` folder in its notes directory; `dev`, when the project sets `dev.up` and `dev.instructions` is not `false`), then each `--pack`. Without `--pack` the default packs are not used; `--pane` is refused |
| `--no-packs` | With `--start`: leave out the automatic packs; cannot be combined with `--pack` |
| `--json` | Print one JSON document |

## Output

Each pack is printed under a heading that names where it came from, without its frontmatter (a leading block of `key: value` lines between two `---` lines):

```text
## From pack orchestrator (built-in)

You are an orchestrator. You hold the plan, decide what happens next, and report results.
...

## From pack commits (built-in)

- Make each commit one cohesive change, with its tests.
...

Test command for this project: `bundle exec rspec`
Lint command for this project: `bundle exec standardrb lib/ spec/`
```

Two built-in packs get lines for the caller:

- `binding` is followed by the pane's binding, worded as the [SessionStart hook](README.binding.md#sessionstart) words it, when `--pane` (or `$TMUX_PANE`) is bound. A stale binding, one whose pane is no longer in the tmux session and slot it was bound in, is left out, as the hook leaves it out. With `--name` there is no default pane, since `$TMUX_PANE` is the caller's pane and not one of that workspace's. Text composed for another pane, as in `start --prompt "$(workspace instructions compose)"`, would carry the caller's binding: name the packs and leave `binding` out, as the last example does.
- `commits` is followed by the project's test and lint commands when they are set:

  ```sh
  workspace config set commands.test "bundle exec rspec"
  workspace config set commands.lint "bundle exec standardrb lib/ spec/"
  ```

  A worktree reads its parent project's commands. A command holding a backtick gets a longer code fence, and one of several lines a fenced block. See [`config`](README.config.md).

## Workflow steps

A [workflow](README.workflow.md) step's instructions file is composed the same way, in four layers, each under its own heading:

1. the default packs (`workflows.defaults.include`, else `binding`, `orchestrator`, `commits`);
2. the workflow's `include:` packs, then its `instructions:` under `## From workflow <id>`;
3. the step's `include:` packs, then its prompt under `## From step <id>`;
4. `## For this attempt`: what the runner knows about this attempt, such as why the last one failed (with the check's log), a reject or approve note, and the `--note` of `workflow run` or `workflow resume`.

A pack named in more than one layer is composed once, where it is first named. The `dev` pack is left out of a step that declares `uses: [devenv]`, since the run already holds the environment for it. The `binding` pack tells the agent about `workspace step status` and `workspace step done`. In a step's file it is followed by the binding the pane gets for that step: the run, step, attempt, instructions file and artifacts directory.

## Your own packs

Any library play can be named as a pack. `--pack house-rules` looks for `play/house-rules` in the project's library, then the global one, and the heading says which: `(project my-app)` or `(global)`.

The built-in packs can't be replaced. `--pack` searches the built-in plays first, so a play of yours named `review` is not used in place of the `review` pack; give it another name and pass that. (`workspace library show review` and `start --play review` do use yours: they search built-in last.) `workspace library list --builtin` lists the built-in packs and `workspace library show NAME --builtin` prints one.

## --json

```json
{"schema_version":1,"ok":true,
 "packs":[
   {"ref":"play/orchestrator","scope":"builtin","project":null,
    "path":"/opt/workspace/lib/library/play/orchestrator.md",
    "sha256":"9f2c..."}],
 "binding":null,
 "text":"## From pack orchestrator (built-in)\n\nYou are an orchestrator. ...\n"}
```

`packs` lists what was composed, in order (with `--start`, each also has `source`: `config` for an automatic pack, `flag` for `--pack`; `binding` is `null`): `scope` is `builtin`, `global` or `project` (with `project` naming it), and `sha256` is the hash of the pack file, frontmatter included. `binding` is the pane's binding when one was found and is not stale, else null; it is reported whether or not the `binding` pack was composed. `text` is what the command prints without `--json`.

Errors use the [envelope](README.json.md): `unknown_library_entry` for a pack no searched scope has (`details.scopes` lists them in the order searched, `builtin` first), `library_source_missing` for a pack that can't be read, `unknown_workspace` for a bad `--name`, and `usage` for a bad name, a pack that is not a play, or a `--pane` that is not a pane id. Nothing is printed on stdout but the envelope.

## Examples

```sh
workspace instructions compose
workspace instructions compose --pack orchestrator
workspace instructions compose --pack commits --pack review --name my-app --json
workspace instructions compose --pane %5                # the default packs with pane %5's binding after the binding pack
workspace instructions compose --start --name my-app    # what start and launch would send
workspace instructions compose --pack nonesuch --json   # a pack in no library: exits 1 with unknown_library_entry
workspace start feature/x --prompt "$(workspace instructions compose --pack orchestrator)"
```
