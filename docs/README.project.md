# workspace project

Keep one file of starting settings per repository. `project defaults` shows that file, copies it into a project's settings, or writes the project's settings out as the file. `add` and `start` also copy it in on their own when a project has no settings yet.

Not to be confused with [`projects`](README.projects.md), which groups workspaces by repository.

## Usage

```sh
workspace project defaults [--name NAME] [--json]
workspace project defaults install [--name NAME] [--force] [--dry-run] [--json]
workspace project defaults export [--name NAME] [--force] [--stdout] [--json]
```

## Options

| Option | Description |
|--------|-------------|
| `--name NAME` | The workspace whose repository and project to use. Default: the workspace detected from the current directory |
| `--force` | `install`: replace the settable keys of settings that already exist. `export`: replace a defaults file that exists |
| `--dry-run` | `install` only: report what would be installed and write nothing |
| `--stdout` | `export` only: print the YAML and write no file |
| `--json` | Print one schema-versioned JSON document (an action document for `install` and `export`) |

## Details

### Where the file lives

Set the directory once:

```sh
workspace config set project.defaults_dir ~/project-defaults
```

The key is global, and the path must be absolute or start with `~/`. While it is unset, every `project defaults` verb exits 1 with `project_defaults_dir_unset`, and `add` and `start` install nothing.

A repository's file is `<project.defaults_dir>/<owner>/<repo>/project.yml`. The owner and repo come from the checkout's `origin` remote, lowercased, with a trailing `.git` dropped. There is no host level, so `git@github.com:Acme/API.git` and `https://github.com/acme/api` both read `acme/api/project.yml`. A checkout with no `origin`, or one whose URL names no `owner/repo`, has no defaults: the verbs exit 1 with `repository_unknown`, and `add` and `start` skip it without a message.

### What the file holds

The file is a YAML mapping of config keys, written as nested YAML (`notes:` then `dir:`), not as dotted names. Every key must be one that `workspace config set` accepts and that may be set in a project's settings file. That includes global-scope keys a project file may override, such as `workflows.by_ref.*`. It leaves out global-only keys, keys `config set` cannot write, and unknown keys. The scope column in [README.config.md](README.config.md) says which keys qualify.

A file that is not a mapping, or has a bad key or value, fails as a whole with `project_defaults_invalid`. `details.problems` lists every problem as `{key, message}`, and nothing is written.

### defaults

Prints the file's path, its `owner/repo` key, whether the project's settings are `absent` (no settings file), `matches` (its default-able keys equal the file) or `differs`, and the file's values. It changes nothing. With `--json` the document holds `path`, `key`, `values` and `settings`. A missing file exits 1 with `project_defaults_not_found`.

### defaults install

Writes the file's values as the project's settings. When the project already has a settings file with more in it than the empty `hooks` and `layouts` that `add` writes, it refuses with `project_settings_exist` and `details.path`, unless you pass `--force`.

`--force` replaces the project's settings with the file's values after copying the old settings aside to a backup; the row's `backup` has its path. The `hooks`, `layouts` and `worktree_hooks` keys of the old settings stay, because the defaults file cannot hold them. Every other key in the old settings is gone.

`--dry-run` writes and backs up nothing, and checks the file and the refusal as usual.

The row has `path`, `settings_path`, `values`, `replaced`, `backup`, `dry_run` and `outcome` (`installed`, `replaced` or `dry_run`).

### defaults export

Writes the project's default-able settings to the repository's file, creating its directories. Keys that cannot be defaults, such as `hooks` and `layouts`, are left out. A project with no settings file exits 1 with `project_settings_not_found`. A file that exists is refused with `project_defaults_exist` unless you pass `--force`.

`--stdout` prints the YAML and writes nothing, so `--force` is not needed. When `notes.dir` is set and the file is written or printed, a warning on stderr says it is one checkout's own path; review it before sharing the file. The row has `path`, `values`, `written` and `outcome` (`written` or `printed`). With `--json` the same warning is in the document's `warnings` as `{"code": "notes_dir_checkout_path", "message": "..."}`.

### Installing on add and start

`workspace add` installs the file when the project has no settings (or only the empty `hooks` and `layouts` stub), and `start` does the same for the parent project before it makes the worktree's config, so the first start reads the defaults. A project that already has settings is left alone.

Without `--json`, the note `Installed project defaults from PATH` goes to stdout and a skip warning to stderr. With `--json`, both go into the action document's `warnings`. An invalid or unreadable file never fails `add` or `start`: it is skipped with `Skipped project defaults: ...`. Once the file is fixed, run `project defaults install`. A missing directory key, origin or file is skipped silently, and so is an empty file.

### Errors

| Code | When |
|------|------|
| `project_defaults_dir_unset` | `project.defaults_dir` is not set |
| `repository_unknown` | No `origin` remote, or its URL names no `owner/repo`. `details.remote` |
| `project_defaults_not_found` | No file at the path. `details.path` |
| `project_defaults_invalid` | The file is not a mapping, or a key or value is wrong. `details.problems`, and `details.path` for a file |
| `project_settings_exist` | `install` without `--force` on a project that has settings. `details.path` |
| `project_defaults_exist` | `export` without `--force` or `--stdout` over an existing file. `details.path` |
| `project_settings_not_found` | `export` on a project with no settings file. `details.project` |

The full list is in [README.json.md](README.json.md).

## Examples

```sh
# Point workspace at a defaults directory
workspace config set project.defaults_dir ~/project-defaults

# Share this project's settings as its repository's defaults
workspace project defaults export --stdout
workspace project defaults export

# Compare, then re-seed a project from the file
workspace project defaults
workspace project defaults install --force --dry-run
workspace project defaults install --force
```
