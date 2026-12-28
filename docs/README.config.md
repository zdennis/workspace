# workspace config

Show, validate, set, get, unset, edit or describe (`keys`) project or global workspace configuration, and list, add or remove the entries of a list key.

## Usage

```sh
workspace config [show] [options] [key]
workspace config show [--name NAME] [--json]
workspace config [show] <key> [--name NAME] [--json]
workspace config validate [--name NAME] [--json]
workspace config set [--scope SCOPE] [--name NAME] [--json] [-f] [WS] <key> [--] <value>
workspace config get [--scope SCOPE] [--name NAME] [WS] <key>
workspace config list [--scope SCOPE] [--name NAME] [--json] [WS] <key>
workspace config add [--scope SCOPE] [--name NAME] [--json] [WS] <key> [--] <value>...
workspace config remove [--scope SCOPE] [--name NAME] [--json] [WS] <key> [--] <value>...
workspace config unset [--scope SCOPE] [--name NAME] [--json] [WS] <key>
workspace config show --scope SCOPE [--name NAME] [--json] [key]
workspace config edit [--scope SCOPE] [--name NAME] [--json] [WS]
workspace config keys [QUERY] [--settable] [--json]
```

## Options

| Option | Description |
|--------|-------------|
| `--global` | Show global configuration instead of project config; the same as `--scope global` |
| `--scope SCOPE` | `global`, `project` or `workspace` (`worktree` is the same). `set`/`get`/`unset`/`list`/`add`/`remove`: the layer whose file is written or read. `show`: see [Scopes](#scopes) |
| `--name NAME` | (`show`, `validate`, `edit`) The workspace to report on instead of the one inferred from cwd |
| `--settable` | (`keys`) Only the keys `set` accepts |
| `-f`, `--force` | (`set`) Overwrite a list key's entries without asking; see [`config list`, `add` and `remove`](#config-list-add-and-remove) |
| `--json` | (`show`, `validate`, `set`, `unset`, `list`, `add`, `remove`, `edit`, `keys`) Print one JSON document (below) instead of text |
| `--project NAME`, `--name NAME` | (`set`/`get`/`unset`/`list`/`add`/`remove`/`edit`) Configure this project instead of the one inferred from cwd; the two are the same option, and a leading `WS` argument is a third spelling |

## Details

With no subcommand, displays the YAML configuration for the current directory's workspace (auto-detected), another workspace via `--name`, or the global workspace config via `--global`.

With no subcommand and a key, `workspace config <key>` prints that key's effective value for the current directory's workspace (or `--name`'s): the value the readers actually use, across the worktree/parent-project layers and the schema's default when unset. Unlike `config get`, which reads one file and prints only a stored value, this prints the effective one; `--json` prints the same show document as below with `keys` filtered to that one key's row. Like `config get`, a key with no effective value prints nothing on stdout, a short note on stderr, and exits 1. Sensitive keys (`dev.up`, `dev.ready`, `alerts.notify`, `statusline.command`, `context.pattern`) never print their value, only whether they are set.

`set`, `get`, and `unset` manage a project's config by dotted key, without needing to open the YAML file by hand. `get` prints the value and exits 0; if the key has no value, it prints nothing on stdout, a short note on stderr, and exits 1. The project is inferred from cwd via the same resolver used by `workspace parent`, `workspace lock`, and `dev`: a worktree resolves to its parent project. Pass `--project NAME` (or `--name NAME`, or the workspace as a leading argument: `workspace config get api dev.up`, `config set api dev.up bin/dev`, `config unset api dev.up`, `config edit api`) to target a different workspace explicitly; it is told from the key by the number of arguments. A named workspace (or, for the project file, its project) that has no config fails with `unknown_workspace`.

With no name, the current directory must be in a workspace: one that is running, a worktree with its `.workspace-project` marker, or the checkout of a configured workspace. Outside any, a command whose target is a project or workspace file fails with `not_in_workspace` and writes nothing, rather than making up a project named after the directory. The global file needs no workspace: `--scope global`, and a key whose only layer is global (`launch.headless`, `statusline.command`, ...), work from anywhere. `config show` keeps its own rules and takes no workspace argument. A workspace given with `--name` (or as the leading `WS`) must exist: an unknown name fails with `unknown_workspace`. A leading word is taken as `WS` only when a workspace of that name has a config. A linked worktree without a marker, and a directory outside git, are not matched by directory name. `config get` of a project-layer key outside a workspace now fails with `not_in_workspace` instead of printing nothing.

`notes.dir` is the key where a worktree reads only its own file. Inside a worktree, `set`, `get` and `unset` use the worktree's own file (`~/.config/workspace/projects/<project>.worktree-<name>.yml`), and a worktree never inherits the project's value: with none of its own, its `notes.dir` is unset. The main checkout reads and writes the project's file. `--name` picks the file from anywhere, so `workspace config set notes.dir /notes/api-fix --name api.worktree-fix` sets one worktree's directory and `--name api` sets the main checkout's. A value already in the project's file stays there and still applies to the main checkout only.

`show`, `validate`, `set`, `get`, `unset`, `list`, `add`, `remove`, `edit` and `keys` are reserved as the first argument to `workspace config`: they are always treated as subcommands, not as a key. A workspace literally named one of them is shown with `--name`, or by reading its YAML file directly.

<!-- The tables between GENERATED markers are rendered from lib/workspace/core/config_schema.rb; edit the schema and run script/generate-config-docs. -->

Only an allowlisted set of keys can be written this way, so a typo doesn't silently create unused config:

<!-- BEGIN GENERATED: keys -->
| Key | Layers | Description | Examples |
|-----|--------|-------------|----------|
| `dev.up` | project, worktree | Command that starts the project's dev environment | `./bin/dev` |
| `dev.ready` | project, worktree | Readiness probe for the dev environment | `curl -sf http://localhost:3000/up` |
| `dev.stop_timeout` | project | Grace period before force-stopping the dev environment, e.g. `20s` or `20` | `20s`, `1m` |
| `dev.startup_timeout` | project, worktree | How long `dev up` waits for the wrapper to take a free lock, e.g. `30s` (default `30s`) | `30s`, `1m` |
| `dev.ready_timeout` | project, worktree | How long `dev up` waits for the `dev.ready` check to pass, e.g. `2m` (default `120s`) | `2m`, `90s` |
| `dev.kill_grace` | project | How long `lock clear devenv`, `dev down` and `dev up --force` wait for a SIGKILLed dev environment's process group to disappear before keeping its lock (default `2s`, capped at `60s`) | `2s`, `10s` |
| `dev.release_on_session_end` | global, project, worktree | `true` or `false`: whether the dev environment a coding agent started with `dev up` is stopped when that agent's session ends (default `true`). A `/clear` never stops it. `false` leaves it running until `dev down` | `true`, `false` |
| `dev.instructions` | global, project, worktree | `true` or `false`: whether `start` and `launch` send the agent the built-in `dev` pack (queue for the shared dev environment before testing, release it when done) when the project sets `dev.up` (default `true`); `--no-packs` skips it for one run. A workflow step that declares `uses: [devenv]` never gets it | `true`, `false` |
| `locks.idle_grace` | project | How long an idle agent keeps a lock before the first waiter may take it over (default `5m`; see [`workspace lock`](README.lock.md)) | `5m`, `10m` |
| `locks.ps_timeout` | project | How long to wait for `ps` when reading the process table for lock/session checks, before giving up (default `5s`, must be between `1s` and `60s`) | `5s`, `10s` |
| `locks.reap_interval` | project | How often the session-monitor daemon sweeps for stale lock holders and waiters (default `30s`) | `30s`, `1m` |
| `alerts.notify` | global, project, worktree | Command the session-monitor daemon runs when an agent pane starts waiting on a person or stays idle past `alerts.idle_after` (unset: no alerts; see [`workspace sessions`](README.sessions.md#alerts)). It also runs for the workflow events named in `alerts.workflow`, with `WORKSPACE_ALERT=workflow` and none of the pane variables (`WORKSPACE_ALERT_PANE`, `_PANE_ID`, `_KIND`, `_SECONDS`, `_MESSAGE`): a script that treats every alert but `waiting` as idle must check for it | `say 'agent needs you'` |
| `alerts.workflow` | global, project, worktree | Workflow events `alerts.notify` also runs for, as names separated by commas: `gate` (a step waits for you), `failed` (a step or its check failed, its token budget held the run, an agent stopped for input, or a review stopped the run), `stalled` (the sweep found a stall, or a step's line could not be typed and will not be retried), `finished` (the run completed) and `unreadable_run` (the sweep found a run file it can't read; this one is read from the global layer only). Unset: none. Read each time, so no restart; see [`workspace workflow`](README.workflow.md#alerts) | `gate,failed,stalled,finished`, `gate` |
| `alerts.idle_after` | global, project, worktree | How long an agent pane may sit idle before `alerts.notify` runs (default `10m`) | `10m`, `30m` |
| `agentd.poll_interval` | global, project, worktree | How often the session-monitor daemon scans panes for agent state, alerts and stale locks (default `10s`) | `10s`, `30s` |
| `handoff.threshold` | global, project, worktree | Context-usage percent, 1 to 100, that triggers a handoff in [`workspace handoff check`](README.handoff.md) (default `11`) | `11`, `20` |
| `handoff.check_prompt` | global, project, worktree | Overrides the built-in save-state prompt `handoff check` sends when it names a doc (the default is that text); must not be blank (see [`workspace handoff`](README.handoff.md)) |  |
| `handoff.resume_prompt` | global, project, worktree | Overrides the built-in resume prompt `handoff new` sends (the default is that text); must not be blank (see [`workspace handoff`](README.handoff.md)) |  |
| `handoff.auto` | global, project, worktree | `true` or `false`: whether `start` and `launch` send a Claude Code agent the built-in `handoff` pack, which makes it run [`workspace handoff check`](README.handoff.md) after every task and hand off to a fresh conversation itself (default `false`); `--handoff` and `--no-handoff` override it for one run | `true`, `false` |
| `handoff.followup_interval` | global, project, worktree | How long a Claude Code pane must stay quiet after [`workspace handoff check`](README.handoff.md) before it sends a follow-up asking whether the agent is handing off, in seconds or with an `s`, `m` or `h` suffix (default `30`) | `30s`, `1m` |
| `handoff.followup_max` | global, project, worktree | Most follow-ups [`workspace handoff check`](README.handoff.md) sends one pane, an integer of 0 or more; `0` turns follow-ups off (default `10`) | `0`, `10` |
| `handoff.followup_prompt` | global, project, worktree | Overrides the built-in follow-up prompt, whose only placeholder is `%{new_cmd}`, the handoff command (the default is that text); must not be blank (see [`workspace handoff`](README.handoff.md)) |  |
| `commands.test` | project, worktree | Command that runs the project's tests, e.g. `bundle exec rspec`; [`workspace instructions compose`](README.instructions.md) names it in the `commits` pack | `bundle exec rspec` |
| `commands.lint` | project, worktree | Command that lints the project, e.g. `bundle exec standardrb lib/ spec/`; named in the `commits` pack beside `commands.test` | `bundle exec standardrb lib/ spec/` |
| `commands.test_files` | project, worktree | Globs, relative to the checkout and separated by spaces (or a YAML list), naming the files that count as tests, e.g. `spec/**/*_spec.rb test/*_test.rb`; they feed `{{changed.tests}}` in a workflow step's [`require: exec`](README.workflow.md#required-proofs) proof; unset: `{{changed.tests}}` is unproven and no test files are named | `spec/**/*_spec.rb test/*_test.rb` |
| `start.copy_files` | global, project | Files `start` copies from the main checkout into a worktree, at the same relative path, as a comma-separated list such as `.env,config/database.yml` (unset: nothing is copied). A file already in the worktree is never overwritten — a re-run of `start` tops up missing files without touching branch-local edits — and the file's mode is kept, so a 0600 `.env` stays 0600. `dev up` copies nothing itself. To refresh a copy, delete the file in the worktree and re-run `start`. `workspace add` does not copy (see [`start`](README.start.md#copy-files)) | `.env`, `.env,config/database.yml` |
| `notes.dir` | project, worktree | Directory where one workspace's notes are kept, as an absolute path; other tools read it to know where to store notes. A worktree reads only its own value (set it with `--name`), never the project's; the main checkout reads the project's (unset: the directory `notes.default_dir` gives it). A new worktree is given the main checkout's notes directory plus its branch (unless `notes.default_dir` is set) and keeps that value | `/Users/me/notes/api-fix` |
| `notes.default_dir` | global, project | The rule that gives each workspace its notes directory when it has no `notes.dir`: an absolute path, `~/…`, or a path relative to the worktree with no `..`; `{workspace}` and `{branch}` are filled in per workspace, so give an outside-the-repo path one or the other (unset: a worktree gets the main checkout's notes directory plus its branch; the main checkout gets its `notes.dir`, else `tmp/workspace-notes`) | `~/notes/{workspace}`, `tmp/workspace-notes` |
| `library.install.skills_dir` | global, project | Directory, relative to the checkout, where `library install` and `start --skill` copy a library skill (default `.claude/skills`); no `..` and not inside `.git`. Changing it does not move copies already installed (see [`library`](README.library.md#install-directories)) | `.claude/skills`, `.agents/skills` |
| `library.install.agents_dir` | global, project | Directory, relative to the checkout, where `library install` and `start --agent` copy a library agent (default `.claude/agents`); same rules as `library.install.skills_dir` | `.claude/agents`, `.agents/agents` |
| `library.install.user_skills_dir` | global | Global. Directory, absolute or under `~/`, where `library install --user` copies a library skill (default `~/.claude/skills`) | `~/.claude/skills`, `~/.agents/skills` |
| `library.install.user_agents_dir` | global | Global. Directory, absolute or under `~/`, where `library install --user` copies a library agent (default `~/.claude/agents`) | `~/.claude/agents` |
| `project.defaults_dir` | global | Global. Directory, absolute or under `~/`, that holds one project-defaults file per repository, at `OWNER/REPO/project.yml` (unset: no project defaults are read) | `~/project-defaults` |
| `notes.instructions` | global, project, worktree | `true` or `false`: whether `start` and `launch` send the agent the built-in `notes` pack (where working notes go) with its first prompt (default `true`); `--no-packs` skips it for one run | `true`, `false` |
| `spine.template` | global, project, worktree | The name of the `spine` library template that `spine init` and `start --spine` use when no `--template` is given (lowercase letters, digits and hyphens; default `default`, the built-in one). A worktree can set its own with `--name`; an unknown name is a `config validate` warning and `spine init` answers `unknown_template` | `default`, `team` |
| `spine.auto` | global, project, worktree | `true` or `false`: whether `start` runs [`spine init`](README.spine.md#spine-init) with the resolved `spine.template` once the worktree exists, so the new agent is sent the `spine` pack. `start --spine[=NAME]` and `--no-spine` override it for one start | `true`, `false` |
| `tmuxinator.template` | global, project, worktree | The name of the `template` library set that new tmuxinator configs are rendered from (lowercase letters, digits and hyphens; default `default`, the built-in one). It names the set for both project and worktree configs unless `tmuxinator.worktree_template` is set; an unknown name is a `config validate` warning and `unknown_template` when a config is made | `default`, `team` |
| `tmuxinator.worktree_template` | global, project, worktree | The name of the `template` library set that new worktree tmuxinator configs are rendered from, when it should differ from `tmuxinator.template` (unset: follows `tmuxinator.template`) | `default`, `team` |
| `plan.stall_seconds` | global, project, worktree | How long the agent pane that owns a workspace's plan may sit idle before [`workspace plan status`](README.plan.md) reads the plan as `stalled` (default `5m`) | `300`, `10m` |
| `go.branch_namer.enabled` | global, project | Whether `workspace go` asks a headless agent to name the branch for free text (default `true`); `false` skips the call and uses the slug of the text | `true`, `false` |
| `go.branch_namer.timeout` | global, project | How long the headless branch namer may run before it is stopped and the slug of the text is used (default `30s`) | `30s`, `1m` |
| `go.branch_namer.command` | global, project | Command that names the branch instead of the default agent's headless call (unset: the default agent is used). It is split into arguments with no shell, the description is appended as one last argument, stdin stays closed, and its stdout is the name | `my-namer --short` |
| `agent.kind` | global, project, worktree | Which coding agent a new workspace's main agent pane runs: `claude`, `codex`, `opencode`, `pi` (default `claude`) | `claude`, `codex`, `opencode`, `pi` |
| `agent.recovery.enabled` | global, project, worktree | `true` or `false`: whether the agent daemon recovers a Claude Code agent whose turn ended on an API error (`server_error`, `overloaded`, `rate_limit` or `unknown`): it types a message to continue at the live prompt first, then restarts and resumes the conversation if that fails, on a schedule of up to 12 attempts; any other error kind gets one inbox item (default `true`; ignored when `agent.kind` isn't `claude`) | `true`, `false` |
| `agent.claude.prompt_suggestion` | global, project, worktree | `true` or `false`: whether the Claude Code main agent pane starts with `CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=true`, which turns its inline prompt suggestions on. When `false` (the default) or unset, the pane starts with the variable set to `false` explicitly, so a value from your shell cannot reach the agent. The variable is set on every rendered pane line and every resume or restart line (default `false`; ignored when `agent.kind` isn't `claude`) | `true`, `false` |
| `agent.permissions.default` | global, project, worktree | What the permission policy does with a coding agent's tool call that no `agent.permissions.rules` entry matches: `ask` (default, the agent's own dialog), `allow` or `deny`. Of the layers that set it, the most restrictive value wins | `ask`, `allow`, `deny` |
| `agent.permissions.hang_guard` | global, project, worktree | What the hook does when a coding agent's tool call raises a permission dialog and no rule decided it, in every pane: `deny_with_hint` (default) denies the call with a hint to run simpler commands, so the agent tries again instead of waiting at a dialog nobody answers; the cost is that in an interactive pane the agent loses a turn on a call you would have approved, at most `agent.permissions.hang_guard_max_denies` times per turn. `off` leaves every such call to the agent's own dialog; turn it off with `workspace config set agent.permissions.hang_guard off`. The most specific layer that sets it wins | `off`, `deny_with_hint` |
| `agent.permissions.hang_guard_max_denies` | global, project, worktree | How many undecided tool calls `agent.permissions.hang_guard` denies with a hint in one turn of a pane (one attempt of a workflow step) before it lets the agent's own dialog through (default `2`, at least `1`) | `1`, `3` |
| `agent.commands.claude` | global, project, worktree | Command to run for Claude Code; a wrapper must pass its arguments through (e.g. `claude-dev`, default `claude`). See [Agent commands](README.config.md#agent-commands) | `claude-dev` |
| `agent.commands.codex` | global, project, worktree | Command to run for Codex; a wrapper must pass its arguments through (e.g. `codex-dev`, default `codex`). See [Agent commands](README.config.md#agent-commands) | `codex-dev` |
| `agent.commands.opencode` | global, project, worktree | Command to run for OpenCode; a wrapper must pass its arguments through (e.g. `opencode-dev`, default `opencode`). See [Agent commands](README.config.md#agent-commands) | `opencode-dev` |
| `agent.commands.pi` | global, project, worktree | Command to run for Pi; a wrapper must pass its arguments through (e.g. `pi-dev`, default `pi`). See [Agent commands](README.config.md#agent-commands) | `pi-dev` |
| `statusline.command` | global | Global. Delegates [`workspace statusline`](README.statusline.md) rendering to another command instead of the built-in renderer | `~/bin/my-statusline` |
| `context.source` | global | Global. `statusline` (default) or `scrape` — where `workspace sessions` reads a pane's context usage; see [`workspace statusline`](README.statusline.md) | `statusline`, `scrape` |
| `context.pattern` | global | Global. Regex with exactly one capture group, used when `context.source` is `scrape` | `(\d+)% used` |
| `launch.headless` | global | Global. `true` or `false`: whether `launch`, `start` and `doctor` run [headless](README.launch.md#headless) on this machine when no `--headless`/`--no-headless` flag is given. Unset, they pick headless off macOS, without `osascript`, or when `CI` is set | `true`, `false` |
| `agent.claude.trust_checkout` | global | Global. `true` or `false`: whether `launch`, `start` and `add` mark the checkout's real path as trusted in Claude Code's `.claude.json` (`hasTrustDialogAccepted`), so a first launch does not stop on the trust dialog. On by default; trust lets the folder's `.claude/settings.json` permissions and hooks, its MCP servers and its `CLAUDE.md` act without asking. Only the global file is read (default `true`; ignored when `agent.kind` isn't `claude`). See [Trusting a checkout for Claude Code](README.config.md#trusting-a-checkout-for-claude-code) | `true`, `false` |
| `launch.restore_window_position` | global | Global. `true` or `false`: whether `launch` puts a window back where it was when the workspace was stopped, if that spot is still on a connected screen (default `true`). `false` tiles every new window, as `launch --arrange` does; `stop` saves the position either way. See [`launch`](README.launch.md#window-position) | `true`, `false` |
| `launch.window_width_percent` | global | Global. Width of a window `launch` tiles, as a percent of the active screen's width, 1 to 100 (default `22`). Tiled windows overlap when they don't all fit side by side. A window put back at its saved position keeps its saved size; see [`launch`](README.launch.md#window-position) | `22`, `66` |
| `focus.chain` | global | Global. The window-tool steps `focus` runs on the window, joined by `+` (default `focus`, no extra steps). The first step is a bare `focus`; the others are `center`, `dim`, `highlight`, `flash`, `shake`, `snap` or `maximize` with their options. `dim` and `highlight` run in the background, so they must be last. Set `focus + center + dim --opacity 0.5 --duration 3` to also center the window and dim the others for three seconds | `focus`, `focus + center + highlight --color red` |
| `focus.detached_wait` | global | Global. How long `focus` watches a background `dim` or `highlight` step of `focus.chain` before it counts the step as started and stops waiting (default `0.25s`). A step still running then is left in the background, and a failure it meets later is not reported; raising this reports more of those failures, but makes `focus` wait that long whenever the step keeps running, as `dim --duration 3` always does | `1s`, `5s` |
| `workflows.defaults.include` | global, project, worktree | Instruction packs every workflow step and [`workspace instructions compose`](README.instructions.md) start with, as names separated by commas (default `binding, orchestrator, commits`) | `binding, commits` |
| `workflows.sources` | global | Global. Directories of workflow definitions to install from, separated by commas or newlines: a `https://github.com/` URL, `owner/repo/path` or an absolute or `~/` local path (none by default). A bare `owner/repo` and other relative paths are refused | `acme/workflows/presets`, `https://github.com/acme/workflows/tree/main/presets`, `~/workflows` |
| `library.sources` | global | Global. Directories of library entries to install from, separated by commas or newlines: a `https://github.com/` URL, `owner/repo/path` or an absolute or `~/` local path (none by default). A bare `owner/repo` and other relative paths are refused | `acme/library/entries`, `https://github.com/acme/library/tree/main/entries`, `~/library` |
| `workflows.default` | global, project, worktree | Id of the workflow `workflow start` runs when it is given no id and no `workflows.by_ref.*` key matches the reference (no default) | `rpiv` |
| `workflows.by_ref.jira` | global, project, worktree | Id of the workflow `workflow start` runs when it is given no id and the reference is a Jira ticket; it wins over `workflows.default` (no default) | `rpiv` |
| `workflows.by_ref.github_pr` | global, project, worktree | Id of the workflow `workflow start` runs when it is given no id and the reference is a GitHub pull request; it wins over `workflows.default` (no default) | `rpiv` |
| `workflows.by_ref.github_issue` | global, project, worktree | Id of the workflow `workflow start` runs when it is given no id and the reference is a GitHub issue; it wins over `workflows.default` (no default) | `rpiv` |
| `workflows.by_ref.branch` | global, project, worktree | Id of the workflow `workflow start` runs when it is given no id and the reference is a branch name; it wins over `workflows.default` (no default) | `rpiv` |
| `workflows.by_ref.prompt` | global, project, worktree | Id of the workflow `workflow start` runs when it is given no id and the reference is `--prompt` text; it wins over `workflows.default` (no default) | `rpiv` |
| `workflows.default_stall` | global | Global. How long a workflow step may sit idle, counted from when the agent's turn is proven over, before `workflow sweep` treats it as stalled, for a definition with no `stall:` of its own (default `10m`). `0` or `off` turns the default off | `10m`, `off` |
| `workflows.turn_failed_after` | global | Global. How long a pane whose agent turn ended on an API error (`turn_failed`) may sit before `workflow sweep` records its workflow step as stalled with cause `turn_failed` (default `30m`). `0` or `off` turns the time threshold off; recovery giving up still stalls the step | `10m`, `off` |
| `workflows.turn_stuck_after` | global | Global. How long a pane's screen may show a busy, moving spinner with no hook event and no open tool, permission or question before the daemon marks its agent turn `turn_stuck` (default `30m`). The longest silence of a healthy turn measured was 3.6 minutes, so a value under `10m` risks marking a healthy turn. `0` or `off` turns detection off | `30m`, `off` |
| `workflows.turn_stuck` | global | Global. What `workflow sweep` does for a workflow step whose agent turn is hung (`turn_stuck`): `ask` (default) records it, sends the `stalled` alert and presses nothing; `interrupt` also has the agent daemon press the agent's interrupt key (Escape) once for each attempt, which may not free a hung agent. A step whose turn the press ends goes straight to its checks, so one with no `produces` and no check can pass with its work unfinished: give such a step one or the other before you set `interrupt` | `ask`, `interrupt` |
| `workflows.permission_wait_limit` | global | Global. How long a workflow step may wait at an agent permission dialog (time the machine was off does not count) before `workflow sweep` fails the step with code `permission_wait_timeout` and stops the run, whatever `on_fail` says (default `1h`). Nothing is typed and the dialog is left open for a person to answer or close. A review round whose review pane waits at such a dialog that long is decided on the verdicts already written, running no reviewer again, and stops `review_incomplete` with its window kept when they fall short. `0` or `off` turns the limit off, so the step or round waits at a dialog for as long as it stays | `30m`, `off` |
| `workflows.downtime_after` | global | Global. How long a gap between two heartbeats (every agent daemon tick and `workflow sweep` pass records one) must be before workspace treats the machine as asleep or off for that gap and leaves it out of workflow run, step and review-round `timeout:` clocks (default `2m`, at least `30s`; `off` is refused: set a large value such as `24h` to count nearly every gap). Keep it well above the 15s daemon tick: a tick that blocks longer than this is wrongly left out of the clocks | `2m`, `5m` |
| `workflows.infra_retry.max` | global | Global. How many times `workflow advance` restarts a workflow step on its own after its agent or pane is gone (`agent_gone` or `pane_gone`) in a live workspace (default `2`). `0` turns automatic restarts off. The waits follow the redelivery schedule: 60s before the first, then 300s | `0`, `2` |
| `workflows.recover.max_per_run` | global | Global. How many times `workspace workflow recover` restarts a workflow run's steps on its own after a reboot or tmux restart took their panes (default `2`), counted per run. `0` turns automatic reboot recovery off | `0`, `2` |
| `workflows.archive.keep_runs` | global | Global. How many finished workflow runs are kept (default `2000`); the oldest by file time are summarised in `runs-summary.jsonl` and then removed. A config that can't be read stops this pruning until it is fixed | `500`, `5000` |
| `workflows.archive.keep_evidence` | global | Global. How many finished workflow runs keep their evidence directory (default `500`); older runs keep their run file and lose the copies. Evidence never outlives its run, so a value above `workflows.archive.keep_runs` has no extra effect | `100`, `1000` |
| `events.rotate_size` | global | Global. Size at which a daemon's hook-event file rotates to `<workspace>.jsonl.1` (default `5MB`, at least `64KB`). A byte count or a number with a `KB`, `MB` or `GB` suffix, where `1KB` is 1024 bytes; see [`workspace events`](README.events.md) | `512KB`, `5MB` |
| `event_log.compact_threshold` | global | Global. Size at which the lifecycle event log `~/.workspace-events.jsonl` (not the hook event files) compacts itself, keeping the old file as `.1` (default `100KB`, at least `16KB`). A byte count or a number with a `KB`, `MB` or `GB` suffix, where `1KB` is 1024 bytes. `off` (or `0`) turns off all automatic compaction, so the log then grows until `workspace event-log compact` is run by hand. Agent daemons read it when they start; see [`workspace event-log`](README.event-log.md) | `100KB`, `1MB`, `off` |
| `codex.hooks.install` | global | Global. `true` or `false`: whether `start` installs workspace's hooks into Codex's user-level `$CODEX_HOME/hooks.json` (default `true`). `false` leaves that file alone, `doctor` reports the hooks as turned off by config, and Codex panes read as `hook_mode: "scrape"`; `init`, `doctor --fix` and `hooks uninstall` are unaffected. See [`start`](README.start.md) | `true`, `false` |
| `tmuxinator.backups.keep` | global | Global. How many tmuxinator config backup batches (made by `template apply`, `template restore`, `template backup` and `template import`) are kept (default `20`); pruning never drops the newest batch holding a workspace or a template set `template import` replaced | `20`, `50` |
| `tmuxinator.backups.max_age` | global | Global. How old a tmuxinator config backup batch may get before pruning removes it (a duration; unset: batches are only limited by `tmuxinator.backups.keep`); pruning never drops the newest batch holding a workspace or a template set `template import` replaced | `720h`, `48h` |
<!-- END GENERATED: keys -->

`statusline.command`, `context.source`, `context.pattern`, and `launch.headless` are always written to the global config, never a project's — there's one status line, one context source and one launch mode per machine. `context.source` must be `statusline` or `scrape`; `context.pattern` must be a valid regex with exactly one capture group. `launch.headless` must be `true` or `false`.

`dev.stop_timeout`, `dev.startup_timeout`, `dev.ready_timeout`, `dev.kill_grace`, `locks.idle_grace`, `locks.ps_timeout`, `locks.reap_interval`, `alerts.idle_after`, and `agentd.poll_interval` must parse as a duration: a plain number of seconds, or a number with an `s`, `m` or `h` suffix (`20`, `20s`, `5m`, `1h`). `dev.startup_timeout`, `dev.ready_timeout`, `dev.kill_grace`, `locks.idle_grace`, `locks.ps_timeout`, `locks.reap_interval`, `alerts.idle_after`, and `agentd.poll_interval` must also be greater than 0. `alerts.notify` must not be blank. `dev.kill_grace` is also capped at 60s. `locks.ps_timeout` must be between 1s and 60s: too small and `ps` times out on nearly every call, which makes liveness checks come back unknown (treated as alive) and can stall a lock queue behind a clearing marker that never gets to show dead. Anything else is rejected before it's written. `notes.dir` must be an absolute path with no leading or trailing whitespace, and no newline or other control character. A relative path is rejected, and so is a literal `~`, which is not expanded. The value is otherwise stored as given: a trailing slash or `..` segments are not normalized. `config get` prints the stored string, so a client can use it as a path with no further processing. The directory doesn't have to exist. `notes.default_dir` is stored as typed too, and must not be blank, padded, contain a control character, use a placeholder other than `{workspace}` or `{branch}`, start with `~` unless it starts with `~/`, or be a relative path with a `..` segment.

<!-- BEGIN GENERATED: restart -->
`locks.ps_timeout`, `locks.reap_interval`, `alerts.notify`, `alerts.idle_after`, `agentd.poll_interval`, `agent.recovery.enabled`, `agent.commands.claude`, `agent.commands.codex`, `agent.commands.opencode`, `agent.commands.pi`, `events.rotate_size` and `event_log.compact_threshold` only take effect the next time the session-monitor daemon starts (`workspace launch`/`workspace agentd --force`); a daemon already running keeps the values it started with. `workspace config set` prints a reminder of this after setting any of these 12 keys.
<!-- END GENERATED: restart -->

`dev.up` runs via `/bin/sh -c`, so it can carry inline environment variables and quoting, e.g.:

```sh
workspace config set dev.up 'FOO="bar baz" ./start-dev'
```

`workflows.sources` is split on commas and newlines, and quotes do not protect either, so an entry whose path holds a comma or a newline can't be listed: a comma would make two entries and a newline would end the entry. Use a path without them, or point a symlink without them at the directory. To change the list one entry at a time, use [`config add` and `config remove`](#config-list-add-and-remove), which store a YAML list and need no separator:

```sh
workspace config add workflows.sources acme/workflows/presets ~/workflows
```

`config set` replaces the whole list; separate several entries with a comma or put one per line:

```sh
workspace config set workflows.sources 'acme/workflows/presets, ~/workflows'
```

`library.sources` follows the same rules. Run `workspace workflow install` or `workspace library install` (or `workspace self-update`, which runs both) to install what the list names.

A source may not hold a link or a `manifest.json` of its own (workspace writes that one), wherever they sit in its tree; see [Installing from sources](README.workflow.md#installing-from-sources).

`workflows.permission_wait_limit` is a hard stop for a workflow step that waits at an agent permission dialog (default `1h`, counted without the time the machine was off): past it, `workflow sweep` fails the step with `permission_wait_timeout` and stops the run, whatever `on_fail` says. It presses no key and types nothing, and the dialog stays open for a person to answer or close. A review round whose review pane waits at such a dialog that long is decided on the verdicts already written, with no reviewer run again, and stops `review_incomplete` with its window kept when they fall short. Turn the limit off with `workspace config set workflows.permission_wait_limit off` (or `0`); the step or round then waits at a dialog for as long as it stays.

A client that wants to know where to keep notes for a workspace reads `notes.dir`; a worktree reads only its own value, and the main checkout reads the project's:

```sh
workspace config set notes.dir /Users/me/notes/api
workspace config get notes.dir          # /Users/me/notes/api
workspace config show --json --name api  # the `notes.dir` row has the value in `value` and `effective`
```

`notes.default_dir` is the project's rule for giving each workspace a directory, used when the workspace has no `notes.dir` of its own. Unset, the rule is `tmp/workspace-notes` inside the checkout. It takes an absolute path, `~/…` (expanded when the path is worked out, stored as typed), or a path relative to the worktree root with no `..`. `{workspace}` and `{branch}` are filled in for each workspace, with characters a file name can't hold (`/ \ : * ? " < > |`) replaced by `-`; no other placeholder is accepted. A path outside the repo needs `{workspace}` or `{branch}`, or every worktree gets the same directory:

```sh
workspace config set notes.default_dir '~/notes/api/{workspace}'
```

The `notes.dir` and `notes.default_dir` rows of `config show --json` carry `effective_path`, the absolute directory for the workspace asked about: `notes.dir`'s is the workspace's own value, else the rule's result; `notes.default_dir`'s is the rule's result alone.

`config get` prints nothing on stdout and exits 1 when the key is unset, so a client that finds no output should pick its own location. The "is not set" message on stderr marks that case, and `config show --name N --json` gives `value: null` for an unset key.

Before writing, `set` and `unset` back up the project's config file (via the same backup mechanism used elsewhere in workspace) and then rewrite it through a temp file and rename. Global keys are backed up the same way. **`YAML.dump` drops comments**, so a file you've hand-edited with comments loses them the first time `set` or `unset` touches it; use [`config edit`](#config-edit) to change a commented file by hand and keep them. When the old text had a comment, the command prints `Note: comments in <path> were not kept; backup at <path>` on stderr, and the `config set --json` row carries `comments_preserved: false` (`true` otherwise). The check looks for a `#` at the start of a line or after whitespace, outside a quoted scalar; a `#` line inside a block scalar (`|`, `>`) counts too, so the note can appear when nothing was lost. The backup is the old file, so copy the comments back from it by hand.

If the file isn't valid YAML (or isn't a mapping at the top level), `set` and `unset` stop with `Cannot parse <path>: ...` and leave it as written; fix or remove it and retry. Readers that run in the background (lock, alert, and handoff settings) warn and use their defaults instead of failing.

### Agent commands

`agent.kind` is the coding agent a new workspace runs in its main pane (`claude`, `codex`, `opencode` or `pi`; `claude` when unset). `agent.commands.<kind>` is the command that starts that agent; it defaults to the agent's own name. Both can be set at global, project and workspace scope (a worktree's own file), the nearest value winning:

```sh
# global: every workspace runs claude-dev instead of claude
workspace config set --scope global agent.commands.claude claude-dev

# project: the api project runs a different wrapper
workspace config set --scope project --name api agent.commands.claude claude-notes

# workspace: one worktree runs a third, and uses codex as its agent
workspace config set --scope workspace --name api.worktree-PROJ-123 agent.commands.claude claude-ticket
workspace config set --scope workspace --name api.worktree-PROJ-123 agent.kind codex
```

**Choosing among installed launchers.** Run [`workspace agent executables`](README.agent.md#agent-executables) to see which launchers are on `PATH` for each agent (`claude`, `claude-opus`, `claude-sonnet`, ...) and which one each runs, then set the one you want at the scope you want:

```sh
workspace agent executables --kind claude
workspace config set agent.commands.claude claude-opus --scope global   # or: --scope project --name api, or --scope workspace --name WS
```

An absolute path works too (`/Users/me/bin/claude-opus`), for a launcher that is not on `PATH`; `agent executables` lists only launchers found on `PATH`, so you set an absolute path yourself.

**What the value may be.** One program, optionally preceded by `VAR=value` words (`FOO=1 claude-dev`). workspace appends its own flags (`--dangerously-skip-permissions --continue`, and `--resume <id>` on `restore`) to the end, so the value cannot be a pipeline, a `;` or `&&` list or `sh -c '...'`. A name without a slash is looked up on `PATH`; `init`, `doctor` and `start` check that program is there.

**What `config set` checks.** An absolute-path program must exist and be an executable regular file (symlinks are followed); otherwise `config set` refuses with `agent_command_not_executable` (`details.path`, `details.reason`: `missing`, `not_executable` or `not_a_file`) and writes nothing. These checks run only when you set the value, never when it is read, so a path that later goes stale is never silently swapped for the default. Two things are only warnings, and the value is still saved: a bare name that is not on `PATH`, and a program whose name is neither the agent's name nor `<name>-...` (`claude-dev` is fine for `claude` but warned about for `codex`). `init`, `doctor` and `start` then check the program again at launch time. Warnings go to stderr, and to `warnings` in the `--json` row when there are any.

Any wrapper therefore has to pass its arguments through. A complete one:

```sh
mkdir -p ~/bin
cat > ~/bin/claude-dev <<'EOF'
#!/bin/sh
exec claude "$@"
EOF
chmod +x ~/bin/claude-dev        # and have ~/bin on PATH
workspace config set --scope global agent.commands.claude claude-dev
```

To add an environment variable or flags of your own, put them before `"$@"`:

```sh
#!/bin/sh
exec env FOO=1 claude --model sonnet "$@"
```

The command is used by every config written from then on, and at once by what workspace types itself: `restore`, `reactivate` and `--spawn`. A pane whose program is the configured command counts as that agent for `sessions`, `handoff` and the rest. A tmuxinator template's Claude Code pane is recognised by its program (`claude`), not by one flag, so a hand-edited tmuxinator template still renders with the configured command in each half (an agent pane line is a shell chain such as `claude --continue || claude`: the first half runs, and the second runs if the first exits with an error); your tmuxinator templates are not changed. Configs written earlier keep the pane they have, including one where only the fallback half still runs `claude`; `workspace doctor` lists them and `workspace doctor --fix` rewrites the pane line (see [`doctor`](README.doctor.md#agent-pane-commands)). After upgrading, `workspace doctor` also reports configs whose fallback half still runs the old program; `workspace doctor --fix` rewrites them, keeping a backup beside each file, and a running session needs a relaunch. Or do nothing: `launch` fixes a stopped project when it next starts it. `launch` rewrites it, but only just before it starts a session that is not running (see [`launch`](README.launch.md#agent-pane-refresh)). The `agent.commands.*` keys only take effect in an agent daemon the next time it starts, and the value can carry `VAR=value` words, so `config show --json` masks it. Quote a program path that has a space (`"/Users/me/my bin/claude-dev" --model x`); the command is still typed as written.

### Trusting a checkout for Claude Code

Trusting a checkout is on by default. Claude Code asks "Do you trust the files in this folder?" the first time it starts in a directory, and waits there until someone answers; a headless launch has no one to answer, so its prompt wait would end with `agent prompt never appeared`. `agent.claude.trust_checkout` answers the dialog ahead of time.

Trust lets Claude Code act on what the folder holds without asking: the checkout's `.claude/settings.json` permissions and hooks (which can run shell commands), its MCP servers and its `CLAUDE.md`. To turn it off:

```sh
workspace config set --scope global agent.claude.trust_checkout false
```

Only the global config file is read. A value in a project or worktree file is ignored, and `workspace config validate` flags it.

When the key is `true` and the workspace's main agent is `claude`, `launch`, `start` (and what launches through them: `relaunch`, `restore`, `promote --launch`) and `add` set `projects["<checkout>"].hasTrustDialogAccepted` to `true` in Claude Code's own config file before the agent starts, and, when they newly set it, print `Note: marked <checkout> as trusted in <file> (agent.claude.trust_checkout).` (on stderr under `--json`; `add --json` rows also carry [`claude_trust`](README.add.md)).

- **The file** is `$CLAUDE_CONFIG_DIR/.claude.json` when `CLAUDE_CONFIG_DIR` is set to an absolute path, else `~/.claude.json`. Claude Code moves its config directory with that variable; that it reads `.claude.json` from there too is assumed, not confirmed. The file is chosen from workspace's own environment, so a `CLAUDE_CONFIG_DIR` set only inside `agent.commands.claude` or the tmux session is not seen. A symlinked file is written through to its target.
- **`<checkout>`** is the checkout's real path (`/tmp/demo` is recorded as `/private/tmp/demo`), and only that directory: never the parent repository, a main checkout or `$HOME`.
- **What is left alone.** Every other key in the file stays as it was. Nothing is written when the file is missing (Claude Code has never run), when the flag is already `true`, or when the key is off or the agent is another. A file that doesn't parse as JSON, or whose `projects` isn't an object, is left unchanged with a warning, and so is one that can't be written. A failure never stops the launch: the agent just meets the dialog.
- **The write** goes through a temp file and a rename, keeping the file's mode, then reads the file back. A running Claude Code rewrites this file often and its lock can't be taken, so when another writer replaced the file in between, the write is done once more, then given up with a warning.

### Permission policy

`agent.permissions` lets configuration answer a coding agent's permission dialogs, so a request you have already decided on never waits for you. Its `rules` and `default` keys are edited by hand in the config file of the layer you want (`config set` doesn't write a list): `~/.config/workspace/config.yml` (global), `~/.config/workspace/projects/<project>.yml` (project) or `~/.config/workspace/projects/<project>.worktree-<name>.yml` (one worktree); see [Layers](#layers) for which file a workspace reads.

```yaml
agent:
  permissions:
    default: ask            # allow, ask or deny: what no rule matches gets (default ask)
    rules:
      - {tool: Bash, pattern: "git status*", action: allow}
      - {tool: Bash, pattern: "bundle exec rspec*", action: allow}
      - {tool: Bash, pattern: "git push*", action: deny}
      - {tool: Edit, pattern: "~/.ssh/**", action: deny}
      - {tool: Write, pattern: "**/migrate/**", action: ask}
      - {tool: Read, action: allow}
```

A rule is `{tool, pattern, action}`. `tool` is a glob over the tool name (`Bash`, `Edit`, `mcp__*`). `pattern` is optional; a rule without one matches every call of the tool. `action` is `allow`, `ask` or `deny`. A pattern is at most 200 characters with at most 8 `*` or `?`. A bad value, an unknown key, or a `permissions` node holding anything but `rules`, `default`, `hang_guard` and `hang_guard_max_denies` makes the policy decide nothing, so the agent's own dialog shows; [`config validate` and `doctor`](#config-validate) name the problem.

**When it runs.** The policy is consulted from the agent's `PermissionRequest` hook, so only for a call Claude Code or Codex was about to ask a person about. A call the agent's own settings already allow or deny never reaches it, so Claude's own deny rules still win. An agent started with `--dangerously-skip-permissions` (the stock worktree template does) never asks, so the policy never runs for it. It needs the hooks installed (`workspace init --install-hooks`); see [`session-event`](README.session-event.md#permissionrequest-replies).

**Layers.** Unlike other keys, `rules` of the global, project and worktree files are joined, not replaced, and the `permissions:` rules of the workflow run the pane is bound to join them too (see [Definitions](README.workflow.md#definitions)). A global `deny` therefore holds in every project. Any matching `deny` wins, then any matching `ask`, then any matching `allow`; the order of rules and layers doesn't matter. With no match, `default` applies, and it is the most restrictive value any layer sets (`deny` over `ask` over `allow`), so a project can tighten it but not loosen it. With no `default` set, no match means `ask`.

**Bash patterns.** A pattern is a `File.fnmatch` glob with `FNM_DOTMATCH`, so `*` matches anything, `/` and spaces included. It is matched against each piece of the command, not the line: `cd x && git push` is the pieces `cd x` and `git push`. `;`, `&&`, `||`, `|`, `&`, newlines, parentheses and backticks cut a command. Each piece is matched without its leading `NAME=value` words, `sudo`, `env`, `exec`, a program path (`/usr/bin/git`) and git's and gh's global options (`git -C dir`). The actions combine the pieces differently:

- `deny` and `ask` apply when any piece matches, as written or with its quotes and escapes removed (`"rm" -rf /` and `r''m -rf /` both read as `rm -rf /`). They also match the command word in any case, so `rm *` denies `RM -rf x` (macOS file systems ignore case); `allow` stays case-sensitive. Wrappers, program paths and git's global options are only stripped when written in lowercase, so `NICE rm -rf x` or `GIT -C x push` slips past a deny or ask rule under `default: allow`.
- `allow` applies only when every piece matches some allow pattern, as written or without its harmless wrappers (`timeout 5`, `nice -n 5`, `nohup`, `time`, `command`, `builtin`, `ionice`, `stdbuf`, `caffeinate`). It never looks through `sudo`, `env` or `xargs`: `sudo rm x` needs an allow that matches `sudo rm x`.
- A command with a substitution (`$(...)`, `${...}`, backticks, `<(...)`), a file redirection, a Bash `tool_input.command` that isn't a string, or a piece whose program can't be known from its text is never allowed by a pattern and never by `default: allow`. It gets `deny` when a deny rule matches or the default is `deny`, and `ask` otherwise. The pieces whose program can't be known are: a command word holding a quote, backslash, `$` or glob character; `eval`, `source`, `.`, `trap`, `alias`, `coproc` and `awk` and its variants (`gawk`, `nawk`, `mawk`); a shell given `-c` (`sh -c`, `bash -lc`); an inline interpreter (`perl`, `python`, `ruby`, `node`, `osascript` with `-e` or `-c`, `script -c`, `su -c`); `env -S`; a wrapper with an option the policy doesn't know; `git -c alias.x=...`; and brace groups and compound keywords (`{`, `if`, `then`, `do`, `while`, `for`, `case`, `!`).
- A rule with `tool: Bash` and no `pattern` and `action: allow` allows every Bash call that no `deny` or `ask` rule matches, opaque ones included. Write a pattern.

**Path patterns.** For `Edit`, `Write`, `MultiEdit`, `NotebookEdit` (its `notebook_path`) and `Read`, the pattern matches the file's absolute path. A relative path is expanded against the agent's working directory; a pattern or path starting with `~/` is expanded against your home. The flags are `FNM_PATHNAME | FNM_DOTMATCH`: `*` stays within one directory, `**/` crosses directories (`/repo/**/*.rb`), `dir/**` matches everything under `dir` at any depth, and dotfiles match. Symlinks are followed: `deny` and `ask` match when the path or the place it really points matches, and `allow` needs both to match, so a link inside an allowed directory that points out of it isn't allowed. A path that can't be resolved (a link loop) is never allowed by a pattern. Any other tool (`WebFetch`, `mcp__*`) has no subject, so a rule with a pattern never matches it; match those by `tool` alone.

**Deny under `default: allow` is best effort.** The policy reads the text of a command; it doesn't run or expand it, and a `deny` rule names one spelling of a program:

- `rm *` doesn't see `find . -exec rm {} +`, `find . -delete` or `unlink x`, and `gh pr merge*` doesn't see the same merge made through `gh api`. Each way to the same effect needs its own rule; `git push*` doesn't see `git send-pack` either.
- Code in a file or in config the policy can't read isn't seen: `sh x.sh`, `make`, `npm run clean`, a git alias already in `~/.gitconfig`.
- `rm *` doesn't match a bare `rm`; deny both `rm` and `rm *`.

For a boundary you rely on, set `default: ask` and list what is safe with `allow` rules. Allow by pattern isn't affected by those gaps, since every piece must match an allow.

**Permission hang guard.** A tool call that raises a permission dialog no rule decided would otherwise wait for a person, and in an unattended pane (a workflow step or review round) nobody comes. With `agent.permissions.hang_guard: deny_with_hint`, the default, in every pane the hook denies such a call with a hint to run simpler commands, one step at a time, so the agent retries instead of waiting. In a pane bound to a live workflow run a person's own `ask` rule is guarded too; in any other pane it shows the dialog, and `AskUserQuestion` and `ExitPlanMode` are never denied. A config file that can't be parsed turns the guard off outside a bound pane. It denies at most `agent.permissions.hang_guard_max_denies` calls (default 2) in one turn of a pane (one attempt of a workflow step); past that the dialog shows as usual and goes into the inbox. A bound live run's definition `hang_guard:` wins over these keys. The hint texts and the reply are in [`session-event`](README.session-event.md#permissionrequest-replies). The cost is that in an interactive pane the agent loses a turn on a call you would have approved. To turn it off, run `workspace config set agent.permissions.hang_guard off`. Set it in the global, project or worktree layer; the most specific layer that sets it wins, and a value that does not parse reads as the default.

```yaml
agent:
  permissions:
    hang_guard: deny_with_hint   # or off
    hang_guard_max_denies: 2
```

**Answers.** `allow` and `deny` are answered to the agent at once, with no dialog, for Claude Code and Codex alike; a denied call carries `Denied by workspace permission policy (<rule>)`, the rule being `project:rules[2]`, `global:default` or `run:permissions[0]`. `ask`, no decision and any error leave the dialog to you. When some layer sets an `agent.permissions` key, that request also goes into the [inbox](README.inbox.md#permission-requests) until it is answered. Each decision is written as a [`permission_resolved`](README.events.md#permission-waits) line with `by: "policy"` and the `rule`. The policy runs in review, reflection and sub-agent panes too; an escalated request in a review pane gets the inbox item but never runs `alerts.notify`, as for any review pane (see [Alerts](README.sessions.md#alerts)).

### Scopes

`--scope` names the layer a command works on, with the names a person sees: `global` (`~/.config/workspace/config.yml`), `project` (the main checkout's file) and `workspace` (the workspace's own file). The `layer` values in JSON are `global`, `project` and `worktree`; `workspace` is the `worktree` layer, and `worktree` is accepted as another spelling of `--scope workspace`. In a main checkout there is no file besides the project's, so `--scope workspace` means the project file there, and the result reports `scope: "project"`, `layer: "project"`. Naming a workspace that isn't known fails with `unknown_workspace` (for a project-file write through a worktree name, the project must be known), and with no name outside any workspace a project or workspace scope fails with `not_in_workspace` (`details.path`).

With no `--scope`, `set`, `get` and `unset` use the highest layer the key allows at or below the workspace (`target_layer` in `config show --json`): the workspace's own file for a key a worktree may override, else the project's file, and the global file for a global-only key and for the keys that a project may override but that live in the global file (`workflows.defaults.include` and the default-workflow keys). That holds for `--name <worktree>` as well as for a worktree cwd. A project-only key such as `locks.idle_grace` therefore lands in the parent project's file.

Because `get` reads one layer's file, a key can come back "not set" in a worktree while the layered result still finds it in the project's or global file (the readers use that inherited value). When that happens, `get` adds a note on stderr saying what the layered result resolves to and from which layer's file, and the command to see it: the value for a non-sensitive key, or the `--scope` read that shows a sensitive one. The suggested command carries `--name` when the workspace was named by `--name` or a positional WS rather than cwd. The note is a hint only — stdout stays empty and the exit code stays 1, so clients parsing `get`'s output are unaffected; a layer file that can't be parsed suppresses the note instead of failing the read.

Precedence is workspace > project > global > default (see [Layers](#layers)). `workflows.defaults.include` and the default-workflow keys (`workflows.default`, `workflows.by_ref.*`) are global-file keys that may also be set at project and workspace scope: the packs a project's workflow steps start with, and the workflow it starts by default, are a project's choice, so a project may override the machine-wide setting. A scope the key doesn't allow (see `overridable_in`) fails with code `scope_not_allowed`, a message that says why in a few words and which `--scope` to use, `details.key`, `details.scope` (the scope as typed) and `details.allowed` (the scopes it does allow, lowest first), and writes nothing. An unknown key fails with `unknown_config_key` (`details.key`), a bad value or an unknown `--scope` with `usage`, and a file that can't be parsed with `config_parse` (`details.path`, `details.reason`; the reason is the parser's message and never quotes a stored value).

`set --json` and `unset --json` print an action document whose row has `workspace` (the name whose file was written, null for the global file), `outcome` (`set`, `unset`, or `noop` for an `unset` of a key that wasn't in that file, which writes and backs up nothing), `key`, `value` (`set` only), `global`, `scope`, `layer`, `file`, `comments_preserved` and `effective`, the key's effective value for the workspace asked about after the write (null for a sensitive key). `effective` has the type `config show` gives the key (a number may be a float, a boolean may be a string). After a restart-required key (on `set` and on `unset`), the text output names the affected daemons: the workspace's own for a `workspace` write, the project and each of its worktrees for a `project` write, every known workspace for a `global` write. Past three workspaces it gives their count and `workspace daemon restart --all` instead of a list. Put a value that starts with a dash after `--`: `workspace config set dev.up -- -x`.

`config show --scope S` keeps the document and changes what each row means. `value`, `source_file`, `line` and `column` come from S's file alone (`value` is null when the key isn't in that file), `effective` and `source` are the resolution up to S (`project`: global < project; `global`: global < default; `workspace`: everything), and `layers[]` stops at S. The document gains `scope` and `scope_layer` (the layer S names for this workspace). Text mode prints S's file. `--json` now works with `--global` (it is `--scope global`).

```sh
workspace config set --scope project handoff.auto true
workspace config set --scope workspace dev.ready_timeout 90s --name myapp.worktree-fix
workspace config set --scope project workflows.defaults.include commits
workspace config unset --scope workspace dev.ready_timeout --name myapp.worktree-fix --json
workspace config show --scope project --json dev.ready_timeout --name myapp.worktree-fix
```

### Layers

Each key lists the layers it may be set in (`overridable_in`, also the **Layers** column of the key table above). The highest layer that holds a value wins; a key with no value anywhere falls back to its built-in default.

| Layer | `--scope` | File | Wins over |
|-------|-----------|------|-----------|
| `worktree` | `workspace` | `~/.config/workspace/projects/<project>.worktree-<name>.yml` | project, global, default |
| `project` | `project` | `~/.config/workspace/projects/<project>.yml` (the main checkout's) | global, default |
| `global` | `global` | `~/.config/workspace/config.yml` | default |

Two things to know about the worktree layer. A worktree with no `.workspace-project` marker has no name of its own for the tool to find, so its worktree-level overrides are ignored there, and `config set --scope workspace` from inside it fails and asks for `--name <project>.worktree-<name>` (`start` and `add` write the marker). And `kill` and `prune` delete the worktree's file, and its overrides with it.

```sh
workspace config set --scope project handoff.auto true
workspace config set --scope workspace dev.ready_timeout 90s
```

### `config list`, `add` and `remove`

```sh
workspace config list [--scope SCOPE] [--name NAME] [--json] [WS] <key>
workspace config add [--scope SCOPE] [--name NAME] [--json] [WS] <key> [--] <value>...
workspace config remove [--scope SCOPE] [--name NAME] [--json] [WS] <key> [--] <value>...
```

These work on the list keys: `workflows.sources`, `library.sources`, `workflows.defaults.include`, `commands.test_files` and `start.copy_files`. Any other key fails with `not_a_list_key` (`details.key`) and writes nothing. They act on one layer's file, the one `set` would write unless `--scope` names another, and read that file alone, as `get` does.

`list` prints each entry on its own line and writes nothing. A key not set in that layer prints a note on stderr (and what another layer sets, as `get` does), nothing on stdout, and exits 0. `--json` prints `{key, entries, layer, scope, file}`, with `entries` empty when the key is not set in that layer.

`add` appends each `VALUE` to the list the layer holds, after the entries it has, and stores a YAML list. A layer with nothing starts from an empty list, not from a default. An entry already there is not added twice; when every `VALUE` is already there nothing is written and `--json` reports `outcome: "noop"`. Each `VALUE` is checked as `set` checks it, and one bad value refuses the whole command before anything is written. Put a value that starts with a dash after `--`.

`remove` takes each `VALUE` out of the list. An entry matches by its exact text, so `~/x` does not match `/Users/me/x`. A `VALUE` that is not in the list fails with `config_entry_not_found` (`details.key`, `details.missing`) and writes nothing. Removing the last entry unsets the key in that layer, as `unset` does. Removing a source renumbers the later `source:N` positions, so run `workspace self-update` afterwards to install again.

Like `set`, `add` and `remove` back up the file first and drop its comments. With `--json` each prints an action document with one row, as `set` does, whose `value` is the list the layer holds afterwards.

```sh
workspace config list workflows.sources
workspace config add workflows.sources ~/my-workflows
workspace config add commands.test_files 'spec/**/*_spec.rb' 'test/**/*_test.rb'
workspace config remove --scope global library.sources owner/repo
```

**`set` asks before it replaces a list.** When the target layer already holds a non-empty list that parses to different entries than the new value, `set` asks `Overwrite KEY (N entries: a, b)? [y/N]` first. Anything but `y` or `yes` prints `Cancelled.` and writes nothing. No question is asked when the layer holds nothing, when the value parses to the same entries, or when the key is not a list. `-f` or `--force` skips the question. Without a terminal, with `--json` or under `--no-input` the command refuses instead of asking, so a script that ran `config set workflows.sources ...` over an existing list must now pass `--force`, or use `add` and `remove`. The refusal is `confirmation_required`, with `--force` as its retry flag.

### `config edit`

```sh
workspace config edit [--scope SCOPE] [--name NAME] [--json]
```

Opens one layer's file in `$VISUAL`, else `$EDITOR`. The scope defaults to `workspace`, which is the workspace's own file; in a main checkout that is the project's file. It resolves the file as `set`, `get` and `unset` do (same names, `unknown_workspace` for a workspace that isn't known, the same refusal for a worktree with no name) but checks no key. A file that doesn't exist yet is created first, through a temp file and rename, with the one-line header `# workspace config (<layer>). See docs/README.config.md`; an existing file is not touched.

The editor is run without a shell: the variable is split into words (`code --wait` is two) and the path is the last argument, so nothing in the path or the variable is interpreted by a shell. A path to the editor that contains spaces must be quoted in `$EDITOR`. A blank `$VISUAL` or `$EDITOR` counts as unset. If the variable is not a valid command (an unbalanced quote), or the editor can't be run or exits non-zero, the command fails with the error code `editor_failed`. With neither variable set, under `--no-input` (or `WORKSPACE_NO_INPUT`), or when stdin or stdout is not a terminal, it prints the path, opens nothing and exits 0.

Example for a script or an agent that edits the file itself:

```sh
workspace config edit --scope global --json    # just the path
```

With `--json` no editor is opened either; the action document gives the path, which suits a script or an agent that edits the file itself:

```json
{"schema_version":1,"ok":true,"action":"config edit","status":"ok",
 "results":[{"workspace":"api.worktree-fix","outcome":"ready","reason":null,"message":null,"global":false,
  "scope":"workspace","layer":"worktree","file":"/Users/me/.config/workspace/projects/api.worktree-fix.yml","created":true}],
 "warnings":[],"summary":{"ready":1}}
```

Editing by hand is the way to keep comments: `config set` and `unset` rewrite the whole file and drop them. Nothing checks a hand edit, so run `workspace config validate` afterwards.

### `config keys`

```sh
workspace config keys [QUERY] [--settable] [--json]
```

Describes the keys in the schema; it reads no config file and prints no stored value. With no `QUERY` it lists every key on one line: name, type, default (`20s` for a duration, `(unset)` when there is none) and a shortened description. A `QUERY` equal to a key name prints that key in full: description, type (with unit, min, max or choices), default, the layers that may hold it, whether `set` accepts it, when a change applies (`next call`, `next event` or `daemon restart`) and example `workspace config set KEY VALUE` lines. Any other `QUERY` keeps the keys whose name or description contains it as a substring, ignoring case, so `workspace config keys timeout` finds every key whose description mentions a timeout. The list also has a `scope` column (the file the key lives in, `global` or `project`) and a `set` column (`set` when `config set` accepts the key, `-` otherwise), and ends with a footer line pointing at the detail view (text only, never in `--json`). `--settable` keeps only the keys `set` accepts. When nothing matches, it fails with `unknown_config_key` (`details.key`, and `details.settable: true` when `--settable` was given, in which case the message says no *settable* key matches) and a message that points at `workspace config keys`. With `--json` that failure is the usual error document on stdout, exit 1.

`--json` prints one document, also for a single key:

```json
{"schema_version":1,"ok":true,"keys":[
 {"name":"dev.stop_timeout","scope":"project","doc":"Grace period before force-stopping the dev environment, e.g. `20s` or `20`",
  "type":"duration","default":20,"choices":null,"min":null,"max":null,"unit":"seconds",
  "layers":["project"],"settable":true,"applies":"next_call","restart":false,"sensitive":false,
  "examples":["20s","1m"]}]}
```

`scope` is the same field `config show --json` calls `scope`. A few names, `hooks` and `layouts`, exist in both scopes, so a key is identified by `(name, scope)`, not by name alone. `layers` uses the layer names `global`, `project` and `worktree`, while `--scope` takes `global`, `project` and `workspace` (`worktree` is the same as `workspace`). `default` is the value in the unit given (seconds for a duration) and `examples` is empty for a key `set` doesn't accept. Example values come from the key's `examples` in the schema, else from its `choices`; the table above shows them in its Examples column.

### `config show --json`

```sh
workspace config show --name api.worktree-fix --json
```

With a key instead of a workspace, the same document with `keys` filtered to that key's one row:

```sh
workspace config dev.ready_timeout --name api.worktree-fix --json
```

Prints one document with every key in the table above, the value each reader would use, and the file it comes from. It reads the layers the workspace reads, which is not always the file `workspace config` prints: `dev`, `locks`, `alerts`, `handoff`, `commands` and `notes` come from the **parent project's** file even in a worktree (the same file `config set` writes), except `notes.dir`, which a worktree reads from its own file and the main checkout from the project's, `hooks` and `pipeline` from the workspace's own file, and `statusline`, `context` and `launch` from the global file.

```json
{"schema_version":1,"ok":true,"workspace":"api.worktree-fix","parent":"api",
 "files":[
  {"layer":"worktree","path":"/Users/me/.config/workspace/projects/api.worktree-fix.yml","exists":true,"etag":"sha256:9be0...","parse_error":null},
  {"layer":"project","path":"/Users/me/.config/workspace/projects/api.yml","exists":true,"etag":"sha256:3f9a...","parse_error":null},
  {"layer":"global","path":"/Users/me/.config/workspace/config.yml","exists":false,"etag":null,"parse_error":null}],
 "keys":[
  {"key":"dev.ready_timeout","scope":"project","type":"duration","value":"90s","masked":false,"default":120,"effective":90,
   "source":"project","source_file":"/Users/me/.config/workspace/projects/api.yml","line":10,"column":3,
   "resolve":"parent","target_layer":"project","affects":["api","api.worktree-fix","api.worktree-search"],
   "applies":"next_call","settable":true,"sensitive":false,"problems":[]},
  {"key":"dev.up","scope":"project","type":"command","value":null,"masked":true,"default":null,"effective":null,
   "source":"project","source_file":"/Users/me/.config/workspace/projects/api.yml","line":9,"column":3,
   "resolve":"parent","target_layer":"project","affects":["api","api.worktree-fix","api.worktree-search"],
   "applies":"next_call","settable":true,"sensitive":true,"problems":[]}],
 "unknown_keys":[{"key":"deploy_url","layer":"project","line":14,"column":1}]}
```

- `files` lists the worktree's own file (only for a worktree), the project's, and the global one, in that order. `etag` is `sha256:` and the hash of the file's bytes, or null when the file is missing. `parse_error` is null, or `{"message", "line", "column"}` for a file that can't be parsed (`line` and `column` are omitted for an error without a position, such as a disallowed alias).
- `keys` has one row per schema key, in schema order. `hooks` and `layouts` appear twice, once per `scope`.
- `value` is what the file holds, as written. `effective` is what a reader uses: the stored value as parsed (durations are in seconds), or `default` when the key is unset or its stored value is invalid (see `problems`). It is null for a `sensitive` key and when the key's file is `unreadable`. `default` is null when the reader has none. A value in a layer the key's readers don't consult (a `dev` key in a worktree's file) isn't checked and doesn't change `effective`; `config validate` notes it as `not_read`.
- `source` is `project`, `worktree` or `global` (the layer the value is in), `default`, or `unreadable` when the file that would hold it can't be parsed; the other layers stay readable. `source_file`, `line` and `column` are null unless the value is in a file.
- `resolve` says whose file the readers consult: `parent`, `own`, `own_then_parent` (a worktree's own file and never the project's; a main checkout reads the project's; today that is `notes.dir`), `merge` (global, then the workspace's own; the row reports one scope's file), `global`, or `none` (nothing reads it; today that is global `hooks`). `target_layer` is where `config set` writes the key (`worktree` or `project` for a key a worktree owns, depending on the workspace asked about), and null for a key edited by hand. `affects` lists the workspaces that read the file a change lands in. `applies` is `next_call`, `next_event` or `daemon_restart`; treat an unknown value as plain text.
- `sensitive` keys are commands and hooks. Their `value` and `effective` are always null; `masked` is true when the key has a value. Neither `problems` nor `unknown_keys` ever quote a value.
- `problems` holds the problems `config validate` reports for that key, with `severity`, `code`, `message`, `line` and `column`.
- `overridable_in` lists the layers a key can be set in, lowest precedence first. An empty list means the key can't be set per layer.
- `layers[]` lists only the layers that hold a value for the key (lowest precedence first); use `files[].exists` to see which files exist.
- `type` is `command`, `duration`, `percent`, `integer`, `text`, `path`, `enum`, `regex`, `boolean` or `mapping`.
- `effective_path` appears only on the `notes.dir` and `notes.default_dir` rows (`capabilities` reports `config_json: 2` when a client can rely on it). It is an absolute path with `~` expanded, and cleaned of `..` segments and a trailing slash, or null when it can't be worked out: the rule is relative to a checkout the workspace doesn't have, the rule uses `{branch}` and the checkout has no branch (a detached HEAD), or a file the key depends on can't be parsed. An invalid stored value is ignored, as in `effective`.
- `dev.configured` is a derived, read-only row (it can't be set, and a value written for it in a file is ignored and reported as `not_read`): `effective` is `true` when the project's `dev.up` is set, `false` when it is not, and `null` when the project's file can't be read. It is what makes `start` and `launch` send the `dev` pack, so a reader need not infer it from `dev.up`, whose `value` and `effective` are always masked. `value` is `null`, `masked` is `false` and `source` is `default`.

A file that can't be parsed doesn't fail `config show --json`: it is reported in `files` and its keys are `unreadable`. (Plain `workspace config` still refuses and prints the error.) An unknown workspace is an error document with code `unknown_workspace`.

### `config validate`

```sh
workspace config validate [--name NAME] [--json]
```

Checks the files `config show --json` lists, without writing anything: YAML syntax, the type and value of each key (the same checks `config set` makes), keys nothing reads, and keys set in a layer where they have no effect. Exits 0 when no problem is an error, 1 when one is. Warnings and notes don't change the exit status. A file that can't be parsed is a problem with a position, not a crash.

```json
{"schema_version":1,"ok":true,"valid":false,"workspace":"api",
 "problems":[
  {"severity":"error","code":"invalid_value","layer":"project","file":"/Users/me/.config/workspace/projects/api.yml",
   "line":3,"column":3,"key":"dev.ready_timeout","message":"dev.ready_timeout: expected a duration like \"20\", \"20s\", \"5m\" or \"1h\", got \"soon\""},
  {"severity":"warning","code":"unknown_key","layer":"project","file":"...","line":14,"column":1,"key":"deploy_url",
   "message":"deploy_url isn't a known project config key. Nothing reads it here."}]}
```

`ok` means the command ran; `valid` means there are no errors. Problems are ordered worktree file, project file, global file, then by line. `line` and `column` are 1-based and point at the key, and are null when the problem has no position. Without `--json`, each problem prints as `severity: file:line:column: message`.

| `code` | `severity` | Meaning |
|---|---|---|
| `yaml_syntax` | error | The file isn't valid YAML, isn't a mapping at the top level, or uses an alias or tag a config file may not use |
| `invalid_value` | error | A key's value fails the check `config set` would make, or a section isn't a mapping |
| `unknown_key` | warning | Nothing reads the key in this file; the message says when it is a setting of the other scope. An unknown key under `agent.permissions` (e.g. `rule`, `defualt`) is also reported: the permission policy reads it as malformed and decides nothing |
| `escaped_path` | warning | A path key (`notes.dir`, `notes.default_dir`) has a backslash before a space or `~`, as if typed for a shell; config values are used as written, so the directory name would contain the backslash |
| `shared_notes_dir` | warning | `notes.default_dir` is an absolute path (or `~/…`) with no `{workspace}` or `{branch}`, in a project that has worktrees, so they would all share one notes directory |
| `unknown_tmuxinator_template` | warning | `tmuxinator.template` or `tmuxinator.worktree_template` names no `template` library set, so a new config would fail with `unknown_template` |
| `invalid_tmuxinator_template` | warning | The set that `tmuxinator.template` or `tmuxinator.worktree_template` names has errors (see `workspace template validate`), so a new config would be refused or wrong |
| `unknown_spine_template` | warning | `spine.template` names no `spine` library entry, so `spine init` would answer `unknown_template` |
| `unknown_default_workflow` | warning | `workflows.default` or a `workflows.by_ref.<kind>` names no workflow, so `workflow start` would refuse it with `unknown_workflow` |
| `pattern_without_subject` | warning | A permission rule has a `pattern` but its `tool` glob matches none of Bash, Edit, Write, MultiEdit, NotebookEdit and Read (e.g. `mcp__*`), the only tools a pattern is matched against, so the rule never matches |
| `allow_without_deny` | warning | `agent.permissions.default` is `allow` and no layer has a `deny` rule, so every tool call no rule names is allowed |
| `not_read` | info | The key is set where no reader looks: a parent-scoped key in a worktree's file, or global `hooks` |

New codes may be added; treat an unknown one by its `severity`.

### Config file locations

- **Global:** `~/.config/workspace/config.yml`
- **Project:** `~/.config/workspace/projects/<name>.yml`

### Global settings

<!-- BEGIN GENERATED: global-settings -->
| Setting | Description |
|---------|-------------|
| `context.patterns` | Edited in the file by hand: a mapping of agent kind (`claude`, `codex`, ...) to a regex with exactly one capture group that reads the percent of the context window used from that agent's pane. A kind listed here is read from its pane whatever `context.source` says; Codex has a built-in reading of its "Context N% used" line. `context.pattern` stays the fallback in `scrape` mode for a kind with neither. See [`handoff`](README.handoff.md#codex) |
| `hooks` | Global hooks applied to all projects |
| `layouts` | Default tmux pane layouts |
<!-- END GENERATED: global-settings -->

### Project settings

<!-- BEGIN GENERATED: project-settings -->
| Setting | Description |
|---------|-------------|
| `agent.permissions.rules` | Edited in the file by hand: a list of `{tool, pattern, action}` rules (`tool` a glob over the tool name, optional `pattern`, `action` one of `allow`, `ask`, `deny`) the permission policy matches a tool call against. Unlike other keys, the lists of the global, project and worktree files are joined, not replaced; `deny` beats `ask` beats `allow` |
| `dev.configured` | Read-only, shown by `config show --json` only: `effective` is `true` when the project's `dev.up` is set, which is what makes `start` and `launch` send the `dev` pack. Not a key to write |
| `hooks` | Project-specific hooks run around workspace commands (e.g., `post_launch`, `pre_dev_up`, `post_dev_up`) |
| `layouts` | Project-specific tmux pane layouts |
| `worktree_hooks` | Hooks seeded into new worktrees created from this project |
| `pipeline` | Deprecated (use [`workspace workflow`](README.workflow.md)): pipeline stages (`pipeline.panes`: role, timeout) the agent daemon dispatches work through |
<!-- END GENERATED: project-settings -->

Keys you can set with `workspace config set` are listed in the table above; the settings here are edited by hand.

## Examples

```sh
# Show config for the current directory's workspace
workspace config

# Show config for a specific workspace
workspace config --name myproject

# Print one key's effective value
workspace config dev.stop_timeout

# Print where a workspace's notes go
workspace config notes.dir

# Show global configuration
workspace config --global

# Configure how a project's dev environment starts
workspace config set dev.up "./start-dev"
workspace config set dev.ready "port:3000"
workspace config set dev.stop_timeout 20s

# Get a macOS notification when an agent waits on you or sits idle for 15 minutes
workspace config set alerts.notify 'osascript -e "display notification (system attribute \"WORKSPACE_ALERT_TEXT\") with title \"workspace\""'
workspace config set alerts.idle_after 15m

# Let a waiter take over a lock after its holder has been idle for 10 minutes
workspace config set locks.idle_grace 10m

# Give a slow-to-die dev server 10s after SIGKILL before its lock is kept
workspace config set dev.kill_grace 10s

# Read a key back
workspace config get dev.up

# Remove a key
workspace config unset dev.ready

# Target a project other than the one inferred from cwd
workspace config set --project myapp dev.up "bin/dev"

# Set a key for the whole project, or for one worktree only
workspace config set --scope project handoff.auto true
workspace config set --scope workspace dev.ready_timeout 90s

# Edit a config file by hand, keeping its comments
workspace config edit --scope global
workspace config edit --name myproject.worktree-fix
workspace config edit --scope global --json    # just the path
```

## JSON output

`config edit --json` prints an action document (the action is `config edit`) with one `ready` row carrying `global`, `scope`, `layer`, `file` and `created`; see [`config edit`](#config-edit).

`config set --json` prints an action document (see [README.json.md](README.json.md#actions); the action is `config set`) with one `set` row carrying `key`, `value` and `global`; `workspace` is the project, or null for a global key.
