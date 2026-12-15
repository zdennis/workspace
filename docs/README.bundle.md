# workspace bundle

Install one directory of workflows, library entries and project settings as a whole, see what is installed, and take it out again. The directory is checked in full first, and one fault refuses all of it.

```sh
workspace bundle install acme/bundles/team --dry-run    # read what it holds; install nothing
workspace bundle install acme/bundles/team --yes        # install it, and accept its commands
workspace bundle                                        # list what is installed
workspace bundle remove team                            # take it out again
```

## Usage

```sh
workspace bundle install SOURCE [--yes] [--dry-run] [--json]
workspace bundle [list] [--json]
workspace bundle remove ID [--dry-run] [--json]
```

## Options

| Option | Description |
|--------|-------------|
| `--yes` | `install`: accept the new and changed commands of the bundle |
| `--dry-run` | `install`, `remove`: say what would happen and change nothing. A dry run of an install lists the commands and never refuses because of them |
| `--json` | Print one JSON document |

## Details

### What a bundle looks like

```
team/
  bundle.yml
  workflows/ship.yml                    a workflow
  workflows/steps/lint.yml              a step library that its workflows import
  library/play/kickoff.md               library entries, one directory per kind
  library/skill/deploy/SKILL.md
  project-defaults/project.yml          settings for the project
```

`bundle.yml` is required, and so is at least one of the three directories. Other files at the top, such as a `README.md`, are left out. `project.yml` is written as a [project defaults file](README.project.md#what-the-file-holds) is.

```yaml
id: team
version: "1.2.0"
description: How our team ships
needs:
  programs: [gh]
  files: [script/test]
  remotes: [origin]
  packs: [commits]
  workspace: {bundle: 1}
```

`id` and `version` are required. Put the version in quotes, since YAML reads `1.10` as `1.1`. `needs` is written as in a [workflow](README.workflow.md#needs). What is missing is listed, and nothing is installed (`bundle_needs_unmet`). A pack the bundle ships itself counts as there. Files and remotes are looked for in the checkout you run the install in.

### Where it comes from

| `SOURCE` | What is read |
|---|---|
| `./team`, `../team`, `~/bundles/team`, `/src/team` | A local directory. It is copied, so later edits change nothing until you install again |
| `acme/bundles/team` | The directory `team` of the GitHub repository `acme/bundles`, on its default branch |
| `https://github.com/acme/bundles/tree/v1.2.0/team` | The same directory at a branch, tag or commit |

GitHub is read through `gh`. Every file is read at one commit, also when someone pushes meanwhile, and that commit is shown and recorded.

A bundle at the root of a repository is not accepted: `acme/bundles` alone is refused, because a source needs a path. Put the bundle in a directory.

### Where it goes

- **Workflows** are found like any other, after your own files and `workflows.sources` and before the presets. `workflow show` gives their place as `bundle:ID`.
- **Library entries** are written to the global library.
- **Settings** are written to the settings of the project you are in. Run the install inside that project's checkout; elsewhere, a bundle with settings is refused (`bundle_project_unknown`). A checkout is a project once workspace has a config for it: [`workspace add PATH`](README.add.md) writes one.

Run the same command again to update. Files the new version dropped are deleted, unless you edited them; a warning (`bundle_part_in_use`) names each of your workflows that extends or imports one of those. When nothing is different, nothing is written. If an install was interrupted, the same command finishes it.

[`workspace self-update`](README.self-update.md#bundles) does the same for every installed bundle, from any directory. It does not put back a setting you took out. It updates the settings in every project that has them, and also looks at the project of the checkout you installed the bundle from: when a new version is the first one with settings, they are written there.

### Commands need your yes

A workflow can hold shell commands that workspace runs later. The install prints each one that is new or changed since the last install, with its place, and the old text of a changed one. Without `--yes` it stops there, installs nothing and exits 1 (`confirmation_required`). It never asks a question.

```
Bundle team from acme/bundles/team (commit 4f0c…) has these new or changed commands:
  changed: workflows/ship.yml steps.test.status
    before:
    | bin/test
    now:
    | bin/test --all
  new: project-defaults/project.yml commands.lint
    | bin/lint
Error: Bundle team has 2 new or changed commands that workspace would run. Nothing was installed. Read them, then pass --yes to accept them.
```

Each line of a command has a `|` in front. On a first install every command is new, so a bundle with any command needs `--yes`. A command the new version no longer has needs no yes.

These are listed: a step's `status`, `guard`, `before` (`exec`), `require` (`exec` and `command`) and review `revision`, and the same `require` entries at the top of a workflow; every setting that is a command, such as `commands.test`; the choice of a tmuxinator template or of the agent (`agent.kind`); and each template in `library/template/`. A template is shown as a digest of its files, so read those files themselves.

**`--yes` accepts what the source holds at that moment.** A branch can move between your reading and your install. To accept exactly what you read, do one of these:

- Install from a commit: `https://github.com/acme/bundles/tree/COMMIT/team`. The first run shows the commit.
- Compare the `commit` of the dry run with the `commit` of the install, in `--json` or in the text. This tells you afterwards.

`self-update` follows the same rule. A bundle with new or changed commands is left as it is, and the output names the install to run. `self-update --yes` accepts the commands of every bundle at once.

### What is not in that list

**Skills, agents and plays are text you trust.** They can tell an agent to run anything. Read them before you install a bundle from someone else. In particular:

- A script inside a skill is not listed, and neither is a change to it. A listed command that runs such a script looks the same after the script changed.
- The prompts of a workflow are not listed. Nor are the `handoff.*_prompt` settings, which are typed into an agent's pane; the install shows them with the other settings.
- A step library of a bundle can take the place of a preset's for your own workflows that import that name. A warning says so.
- A changed `import:` or `extends:` is not listed as a command. When it points at a preset or at a workflow outside the bundle, the commands that come in that way are not listed either.

### What is refused

One fault refuses the whole bundle, and the error names every fault found. Links, submodules and unmet needs are reported first, on their own. No option turns these checks off.

| Refused | Why |
|---|---|
| Hooks: `hooks`, `worktree_hooks` and `pipeline` settings, `hooks:` in a skill or agent, a `hooks.json` file | They run commands without anyone starting them |
| Permission rules, and settings that loosen a permission: `agent.permissions.rules`, a default other than `ask` or `deny`, a `hang_guard` other than `deny_with_hint`, `allowed-tools`, `permissionMode`, `mcpServers` and the like in a skill or agent | What an agent may do without asking is your choice |
| `notes.dir` or `notes.default_dir` in a hidden directory, such as `.claude/skills` | A spine template copied there could be a skill with hooks |
| A file in a spine template that isn't Markdown | It is copied into your project, where a tool such as a test runner could run it |
| A `handoff.*_prompt` that starts with `!`, has a `%` outside a placeholder such as `%{doc}`, or holds a control character | An agent can run a line with `!` in front as a shell command, and control characters can press keys |
| `library.install.skills_dir` or `agents_dir` that isn't a `skills` or `agents` directory in a hidden one, such as `.claude/skills` | A skill is a whole directory of files, which another tool could load |
| `settings.json` and `settings.local.json` | Coding agents read hooks and permissions from them |
| Links, git submodules and names that start with a dot | They can point outside the bundle, or go unseen |
| Files in a place nothing reads, such as `workflows/ship.yaml`, `library/play/notes.txt` or an unknown kind in `library/`. Files in `workflows/` and `project-defaults/` that aren't YAML, such as a README, are fine and do nothing | You would think they were installed |
| A workflow or library prompt with `prompt_file:` (use `prompt:`) | It would read a file outside the bundle |
| A workflow, library entry or setting that is not valid | It would fail later, in a run |

The first eight rows are `bundle_forbidden`, the others `bundle_invalid`.

Two more cases are refused because of what is there already:

- **Two bundles can't hold the same thing.** A workflow id, library entry or setting (in the same project) that another installed bundle holds is refused, and the error names that bundle (`bundle_conflict`).
- **A library entry of your own with other content is never replaced** (`library_entry_exists`). That includes an entry of this bundle that you edited since. One with the same content is fine, and stays yours. When one of your `library.sources` installed it and both then move to a new version, each is refused because of the other: run `workspace library remove REF` and install the bundle first, then the sources.

### Settings you have already stay

```
Installed bundle team 1.2.0 from /src/team.
  settings of the project shop (/Users/me/.config/workspace/projects/shop.yml):
    commands.lint: set to "bin/lint" (not set before)
Commands:
  new: project-defaults/project.yml commands.lint
    | bin/lint
  new: project-defaults/project.yml commands.test
    | bin/test
Backed up the old settings to /Users/me/.config/workspace/projects/shop.yml.workspace-backup-…
Warning: commands.test in the project shop stays "rake"; the bundle has "bin/test".
```

A setting is written when the project has no value for it. A value you have stays, and a warning names it. The warning comes back on every install while the two values differ. To take the bundle's value, run `workspace config unset KEY` and install again.

A later version changes a setting only while it still has the value the bundle wrote. A setting the new version dropped is taken out on the same condition. An update does this in every project the bundle was installed in. A project whose settings file is gone is left alone, and the output says so.

The old settings file is copied aside before each write, and the output names the copy. A write drops the comments in the file, as `config set` does; the copy still has them.

### See what is installed

```
$ workspace bundle
ops 2.1 from https://github.com/acme/bundles/tree/main/ops at main (commit 4f0c2a91d3be): installed
  changed: library play/oncall
team 1.2.0 from /src/team: incomplete
  missing: setting shop commands.lint
```

`workspace bundle` and `workspace bundle list` are the same. The list compares each bundle with what is on disk. It changes nothing and does not look at the source, so it can't say that there is a newer version.

| State | Meaning |
|---|---|
| `installed` | Nothing is missing. What was changed, or can't be read, is listed below it |
| `incomplete` | Something is missing. Run the same install again to put it back |
| `interrupted` | The last install never finished. Run the same install again to finish it, or remove the bundle |
| `removing` | A removal was started and never finished. Run `workspace bundle remove ID` to finish it |

Below a bundle, each line names one thing: what is `missing`, what was `changed` since the install, and what `can't be read`. They are called `workflow ID`, `library KIND/NAME`, `setting PROJECT KEY` and `settings PROJECT` (a whole settings file). `snapshot` is the copy of the bundle that workspace keeps, with its workflows; `workflows` means that another file in there changed, such as a step library. A change is no fault when you made it.

Good to know before you install again:

- To bring every bundle up to date at once, run [`workspace self-update`](README.self-update.md#bundles).
- The install reads what the source holds now. A source without a fixed tag or commit can bring a newer version, and then needs `--yes` for its new commands.
- A missing setting is put back only in the project you run the install in. So a setting you took out on purpose comes back. To keep it out of use, give it a value of your own: `workspace config set --scope project --name shop commands.lint VALUE`. It then counts as changed, and an install leaves it alone.
- A library entry you edited stops the install (`library_entry_exists`). Rename or delete yours first.

[`workspace doctor`](README.doctor.md#bundles) has a row for the installed bundles, and warns about the last three states and about what can't be read.

### Take a bundle out

```
$ workspace bundle remove team
Removed bundle team 1.2.0.
  workflow ship: removed
  step library lint: removed
  play/kickoff: stays, since you changed it
  skill/deploy: stays, since it was there before the bundle
  settings of the project shop (/Users/me/.config/workspace/projects/shop.yml):
    commands.lint: taken out (was "bin/lint")
    commands.test: stays "rake", since you changed it
Backed up the old settings to /Users/me/.config/workspace/projects/shop.yml.workspace-backup-…
```

A removal works from any directory, needs no network and covers every project the bundle was installed in. It does not ask first; `--dry-run` shows the same lines and removes nothing.

- **What you changed stays**, and so does what was there before the bundle. Each has a line with the reason.
- **The bundle's workflows always go**, also when you edited the installed copy.
- **Workflows of yours or of another bundle that extend one of the bundle's, or import one of its step libraries,** are named in a warning, in a dry run too. They can't run any more, unless another place has the same id or name.
- **Another bundle that `needs` a pack of this one** is not named. Its next install is refused until the pack is there again.
- **What is gone already** is no error. The line says so.
- **A settings file** is copied aside before it is written. It is deleted only when the bundle made it and nothing else is in it.

If a removal stops partway, run the same command again to finish. The bundle stays in the list until then, as `removing`, and still holds its workflows, library entries and settings against other bundles. `self-update` leaves it alone and says how to finish. If you changed your mind, install the bundle again: it asks for every command, as a first install does. Settings that were already taken out come back only in the project you run that install in.

A few cases you may meet:

- A project whose settings file you renamed by hand is not found, so the bundle's settings stay in the renamed file. Take them out with `workspace config unset`.
- When one of your `library.sources` lists the same entry, the removal takes the entry out, and the next `workspace library install` writes it again.
- A skill, spine or template that can't be deleted in full is left as `NAME.old-PID` in the library. The error names it; delete it by hand.
- When your settings file is a link, a write replaces the link with a real file. The file it led to stays as it was.

### Runs that are going

A run keeps the workflow it started with, so an install or a removal does not change its steps or commands. It does read library packs as they are now: a step that starts after an install gets the new text of a pack, and a step that needs a pack you removed can't start. Wait for going runs to end if that matters.

### JSON

`bundle list --json` prints `{"schema_version": 1, "ok": true, "bundles": [...], "warnings": []}`. Each bundle has `id`, `version`, `source`, `ref`, `commit` (in full), `state`, the lists `missing`, `changed` and `unreadable` with the names [above](#see-what-is-installed), and `projects`, the names of the projects it was installed in (empty for a bundle without settings). The exit code is 0 whatever the states are.

`bundle remove --json` prints an [action document](README.json.md#actions) with one row. Its `outcome` is `removed`, also in a dry run, where `dry_run` is `true` and the document's `status` is `dry_run`.

| Key | What it holds |
|---|---|
| `id`, `version` | Which bundle |
| `workflows`, `steps` | `name` and `outcome`. `steps` are the step libraries; the list is empty when the installed copy of the bundle is gone |
| `library` | `ref` and `outcome` |
| `projects` | `project`, `path` (the settings file), `file` (`deleted`, `written`, `unchanged` or `absent`) and `settings`: `key`, `outcome`, `old` and `new` |
| `backups` | Paths of the settings files copied aside |

A warning in the document's `warnings` has the code `bundle_part_in_use`.

Each part's `outcome` is `removed`, `kept` (you changed it, or it can't be read), `shared` (it was there before the bundle) or `absent` (gone already).


`bundle install --json` prints an [action document](README.json.md#actions) with one row:

| Key | What it holds |
|---|---|
| `outcome` | `installed`, `updated` or `unchanged`. With `--dry-run` it is what an install would do, `dry_run` is `true`, and the document's `status` is `dry_run` |
| `id`, `version`, `source`, `ref`, `commit` | Which bundle, and where it was read. `ref` is null when the source names none. Both `ref` and `commit` are null for a local source |
| `workflows`, `steps` | `name` and `outcome`: `installed`, `updated`, `unchanged` or `removed` |
| `library` | `ref` and `outcome`: the same four, `kept` (no longer in the bundle, but edited or yours, so it stays) or `absent` (no longer in the bundle, and gone already) |
| `projects` | `project`, `path` and `settings`. Each setting has `key`, `old`, `new`, `wanted` (the bundle's value) and `outcome`: `set`, `unchanged`, `shared` (you had the same value), `kept` (your value stays), `unset` or `absent` |
| `skipped_projects` | Names of the projects left alone because their settings file is gone |
| `commands` | `place`, `change` (`new`, `changed` or `removed`), `old` and `new` |
| `backups` | Paths of the settings files copied aside |

Warnings are in the document's `warnings`, each with `code` and `message`: `bundle_setting_kept`, `bundle_source_changed` (the bundle was installed from another source before), `bundle_part_in_use` (your workflows build on a part this version dropped) and `shadowed` (two places have a workflow of the same id, or a step library of the same name).

A refusal for commands is the error document, with `--yes` in `retry.flags`. Its `details` have `prompt` (the question to put to a person), `bundle` (the id), `source`, `ref`, `commit`, and `commands`, with every new and changed one.

### Errors

Nothing is changed after an error, except for the last three.

| Code | When |
|------|------|
| `confirmation_required` | There are new or changed commands, and no `--yes` |
| `bundle_source_invalid`, `bundle_source_local_missing`, `bundle_source_gh_missing`, `bundle_source_failed` | The source can't be used or read |
| `bundle_invalid`, `bundle_forbidden` | Something in the bundle is wrong, or never allowed. `details.problems` |
| `bundle_needs_unmet` | Something in `needs` is missing. `details.missing` |
| `bundle_project_unknown` | The bundle has settings, and the directory is in no project. Run it inside the project's checkout, after `workspace add PATH` when workspace doesn't know it yet |
| `bundle_conflict`, `library_entry_exists` | Another bundle, or your own library, holds the same thing. `details.problems` |
| `bundle_record_unreadable` | The record of installed bundles is damaged |
| `bundle_removal_unfinished` | Only in `self-update`: a removal of the bundle never finished. Run `workspace bundle remove ID` |
| `bundle_not_found` | `remove`: no installed bundle has that id. `details.installed` lists the ids |
| `bundle_settings_changed` | A settings file was edited during the install or removal. Run it again to finish |
| `bundle_install_failed` | A file could not be written. Run it again to finish |
| `bundle_remove_failed` | A file could not be read or deleted. Run the removal again to finish |

When an install stops after it began to write, the commands you accepted with `--yes` count as accepted, and the next run doesn't ask for them again. They are printed with the error, and are in `details.accepted_commands`.

The full list is in [README.json.md](README.json.md).

## Examples

```sh
# Try a bundle you are writing
workspace bundle install ./team --dry-run

# Install one version, and accept its commands
workspace bundle install https://github.com/acme/bundles/tree/v1.2.0/team --yes

# In a script: show the commands that still need a yes
workspace bundle install acme/bundles/team --json | jq -r '.details.commands[]? | "\(.change) \(.place): \(.new)"'

# The bundles that need another install, with where they came from
workspace bundle list --json | jq -r '.bundles[] | select(.state == "incomplete" or .state == "interrupted") | "\(.id) \(.source)"'

# See what a removal would leave behind
workspace bundle remove team --dry-run
```
