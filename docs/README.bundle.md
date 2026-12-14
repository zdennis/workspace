# workspace bundle

Install one directory of workflows, library entries and project settings as a whole. The directory is checked in full first, so a bundle is installed complete or not at all.

```sh
workspace bundle install acme/bundles/team --dry-run    # read what it holds; install nothing
workspace bundle install acme/bundles/team --yes        # install it, and accept its commands
```

## Usage

```sh
workspace bundle install SOURCE [--yes] [--dry-run] [--json]
```

## Options

| Option | Description |
|--------|-------------|
| `--yes` | Accept the new and changed commands of the bundle |
| `--dry-run` | Say what would happen and install nothing. It lists the commands and never refuses because of them |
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
- **Settings** are written to the settings of the project you are in. Run the install inside that project's checkout; elsewhere, a bundle with settings is refused (`bundle_project_unknown`).

Run the same command again to update. Files the new version dropped are deleted, unless you edited them. When nothing is different, nothing is written. If an install was interrupted, the same command finishes it.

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

These are listed: a step's `status`, `guard`, `require` (`exec` and `command`) and review `revision`; every setting that is a command, such as `commands.test`; the choice of a tmuxinator template; and each template in `library/template/`. A template is shown as a digest of its files, so read those files themselves.

**`--yes` accepts what the source holds at that moment.** A branch can move between your reading and your install. To accept exactly what you read, do one of these:

- Install from a commit: `https://github.com/acme/bundles/tree/COMMIT/team`. The first run shows the commit.
- Compare the `commit` of the dry run with the `commit` of the install, in `--json` or in the text. This tells you afterwards.

### What is not in that list

**Skills, agents and plays are text you trust.** They can tell an agent to run anything. Read them before you install a bundle from someone else. In particular:

- A script inside a skill is not listed, and neither is a change to it. A listed command that runs such a script looks the same after the script changed.
- The prompts of a workflow are not listed.
- A changed `import:` or `extends:` is not listed as a command. When it points at a preset or at a workflow outside the bundle, the commands that come in that way are not listed either.

### What is refused

One fault refuses the whole bundle, and the error names every fault found. No option turns these checks off.

| Refused | Why |
|---|---|
| Hooks: `hooks`, `worktree_hooks` and `pipeline` settings, `hooks:` in a skill or agent, a `hooks.json` file | They run commands without anyone starting them |
| Permission rules, and settings that loosen a permission: `agent.permissions.rules`, a default other than `ask` or `deny`, a `hang_guard` other than `deny_with_hint`, `allowed-tools`, `permissionMode`, `mcpServers` and the like in a skill or agent | What an agent may do without asking is your choice |
| `settings.json` and `settings.local.json` | Coding agents read hooks and permissions from them |
| Links, git submodules and names that start with a dot | They can point outside the bundle, or go unseen |
| Files in a place nothing reads, such as `workflows/ship.yaml` or an unknown kind in `library/` | You would think they were installed |
| A workflow, library entry or setting that is not valid | It would fail later, in a run |

The first four rows are `bundle_forbidden`, the others `bundle_invalid`.

Two more cases are refused because of what is there already:

- **Two bundles can't hold the same thing.** A workflow id, library entry or setting (in the same project) that another installed bundle holds is refused, and the error names that bundle (`bundle_conflict`).
- **A library entry of your own with other content is never replaced** (`library_entry_exists`). That includes an entry of this bundle that you edited since. One with the same content is fine, and stays yours.

### Settings you have already stay

```
Installed bundle team 1.2.0 from /src/team.
  settings of the project shop (/Users/me/.config/workspace/projects/shop.yml):
    commands.lint: set to "bin/lint" (not set before)
Warning: commands.test in the project shop stays "rake"; the bundle has "bin/test".
```

A setting is written when the project has no value for it. A value you have stays, and a warning names it. To take the bundle's value, run `workspace config unset KEY` and install again.

A later version changes a setting only while it still has the value the bundle wrote. A setting the new version dropped is taken out on the same condition. An update does this in every project the bundle was installed in. A project whose settings file is gone is left alone, and the output says so.

The old settings file is copied aside before each write, and the output names the copy.

### Runs that are going

A run keeps the workflow it started with, so an install does not change its steps or commands. It does read library packs as they are now, so a step that starts after the install gets the new text of a pack. Wait for going runs to end if that matters.

### JSON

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

Warnings are in the document's `warnings`, each with `code` and `message`: `bundle_setting_kept`, `bundle_source_changed` (the bundle was installed from another source before) and `shadowed` (two places have a workflow of the same id).

A refusal for commands is the error document, with every new and changed one in `details.commands`, the commit in `details.commit`, and `--yes` in `retry.flags`.

### Errors

Nothing is installed after an error, except for the last two.

| Code | When |
|------|------|
| `confirmation_required` | There are new or changed commands, and no `--yes` |
| `bundle_source_invalid`, `bundle_source_local_missing`, `bundle_source_gh_missing`, `bundle_source_failed` | The source can't be used or read |
| `bundle_invalid`, `bundle_forbidden` | Something in the bundle is wrong, or never allowed. `details.problems` |
| `bundle_needs_unmet` | Something in `needs` is missing. `details.missing` |
| `bundle_project_unknown` | The bundle has settings, and the directory is in no project |
| `bundle_conflict`, `library_entry_exists` | Another bundle, or your own library, holds the same thing. `details.problems` |
| `bundle_record_unreadable` | The record of installed bundles is damaged |
| `bundle_settings_changed` | A settings file was edited during the install. Run it again to finish |
| `bundle_install_failed` | A file could not be written. Run it again to finish |

The full list is in [README.json.md](README.json.md).

## Examples

```sh
# Try a bundle you are writing
workspace bundle install ./team --dry-run

# Install one version, and accept its commands
workspace bundle install https://github.com/acme/bundles/tree/v1.2.0/team --yes

# In a script: show the commands that still need a yes
workspace bundle install acme/bundles/team --json | jq -r '.details.commands[]? | "\(.change) \(.place): \(.new)"'
```
