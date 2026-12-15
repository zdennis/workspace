# Bundles

A bundle is one directory of workflow definitions, library entries and project defaults that is installed, listed and removed as a whole. What is kept about the installed ones lives in the state directory, under `<state_dir>/.bundles/`. The one-line index in `.claude/CLAUDE.md` links here.

- `lib/workspace/bundle_store.rb` — `BundleStore.new(state_dir:, renamer:)`, the record of installed bundles, their snapshots and the install lock. It only keeps what it is given: it compares nothing, and reads no library or settings file. The record's shape is below.
  - `#with_lock { }` holds `install.lock` and waits for another holder. An install, refresh or remove holds it from the first read to the last write. It is not reentrant: calling it again inside the block waits for ever.
  - `#all` (sorted by id) and `#find(id)` read without a lock and create nothing. `#save(record)` writes one bundle's record whole, raises `ArgumentError` for one without the shape below, and leaves the file alone when nothing changed. `#delete(id)` deletes the record only and answers whether there was one. Callers get a fresh copy each time, so changing a returned record changes nothing until `#save`.
  - `#snapshot_dir(id)` is the path of a snapshot. `#staging_dir` is the path to stage into, on the same disk so a rename works. The lock holder makes the staging directory, first clearing one a killed install left, and removes it at the end.
  - `#swap_snapshot(id, staged)` renames the old snapshot to `ID.replaced`, moves the staged directory in, and puts the old one back when that fails (the `SystemCallError` is raised again). If a swap was killed between the two renames, the next one starts by putting the old snapshot back; until then `#current_snapshot_dir(id)` answers the copy set aside. Use that method, not `#snapshot_dir`, to read a bundle's files: it gives the directory that holds the snapshot now, or nil, and moves nothing. `#delete_snapshot(id)` deletes both, the copy set aside first, answers whether there was anything, and raises when a file can't be deleted.
  - `#workflow_dirs` gives bundle id to the `workflows` directory of its `#current_snapshot_dir`, sorted by id, for the bundles that have that directory, `installing` ones included: the snapshot is always one whole version. `#library_owners` gives library ref to bundle id, for `owned` and `shared` entries alike.
  - A record that can't be read is never taken for an empty one, since the bundles' files would then look like the person's own. Every method that reads or writes the record raises `bundle_record_unreadable` (`details.path`) for a file that is blank, not JSON, of another `version`, out of shape or out of reach. Only `#workflow_dirs` gives an empty Hash instead, so a damaged record doesn't stop the person's own workflows.
- `lib/workspace/bundle_settings.rb` — `BundleSettings`, what an install or a remove does to one project's settings. Pure functions over hashes: it reads and writes no file, and changes none of its arguments. `recorded` is the `settings` mapping of one project in the record.
  - `.plan(current:, wanted:, recorded:, repair:, interrupted: false)` and `.undo(current:, recorded:)` answer a `Result`: `rows` sorted by key, the whole `settings` afterwards, `change?`, and the `settings` mappings to save in the record, `installing_record` before the write and `installed_record` at the end.
  - A `Row` has `key`, `outcome`, `old`, `new`, `wanted` (the bundle's value, nil when it doesn't hold the key), `ownership` and `values`. The outcomes are `set`, `unchanged`, `shared`, `kept` (the person's value stays), `unset` and `absent` (recorded, not there, and left that way).
  - A key is written when it isn't there, or still holds a value an `owned` entry lists. A value equal to the bundle's is `unchanged` when an `owned` entry lists it, and `shared` otherwise. Every other value is `kept`, a `shared` one the bundle has since changed included. A value that stands where the key needs a mapping is `kept` too, and is then the row's `old`.
  - With `repair: false`, a recorded key that isn't there stays that way. Pass `interrupted: true` for a record that is still `installing`: a missing key may be one the install didn't get to, so it is written, unless its entry is marked `absent`. `installing_record` marks each key that was planned to stay out, so finishing an interrupted refresh doesn't bring back what the person took out.
  - A `kept` or `absent` key that the bundle still holds keeps the record entry it had. Without it, the next refresh would take a key the person deleted for a new one and write it again. One the bundle no longer holds is left out of `installed_record`.
  - A null value counts as not there. An unset also removes the parent mappings it leaves empty, so an empty mapping the project had before the install is gone after a remove.
- `lib/workspace/bundle_yaml.rb` — `BundleYaml.read(text, permitted_classes: [])`, the one YAML read behind the two classes below. It answers `data` and `problems` (`key`, `message`). YAML readers differ on duplicate keys, merge keys (`<<`), tagged or non-text keys and a second document, so a check that reads one way could pass what another program reads the other way. All of these are problems here, as are aliases and text that isn't UTF-8.
- `lib/workspace/bundle_manifest.rb` — `BundleManifest.load(dir)` and `.parse(text)` answer a manifest with `id`, `version`, `needs` (through `WorkflowNeedsParser`, so `WorkflowNeeds` can take it) and `description`, or raise `bundle_invalid` with every fault in `details.problems`. An unquoted version is refused, since YAML reads `1.10` as 1.1.
- `lib/workspace/bundle_contents.rb` — `BundleContents#problems(dir)` lists what a staged bundle may not hold, as `file`, `key`, `code` and `message`; `#check(dir)` raises them as one error, `bundle_forbidden` when any of them is, else `bundle_invalid`. No option turns a check off. It walks the whole directory, never follows a link, and leaves out `.DS_Store`. Whether a definition, entry or setting is valid in other ways is checked elsewhere, so a file that isn't YAML may be reported twice.
  - `bundle_forbidden`, by name: a link, any path part that starts with a dot, and `hooks.json`, `settings.json` or `settings.local.json` anywhere. Names are compared as a Mac disk compares them, where `HOOKS.json` opens `hooks.json`.
  - In the project defaults: `hooks`, `worktree_hooks`, `pipeline`, `agent.permissions.rules`, any `agent.permissions.default` but `ask` or `deny`, and any `agent.permissions.hang_guard` but `deny_with_hint`. `library.install.skills_dir` and `agents_dir` must end in `skills` and `agents`, in a hidden directory: a skill is a whole directory, and one put in `.github` could add a `hooks` directory there. `notes.dir` and `notes.default_dir` may not go through a hidden directory: `spine init` copies a spine template there, and its frontmatter isn't checked. A `handoff.*_prompt` may not start with `!` once `format` has filled it in, so `%` is allowed only in `%{NAME}` and `%%`, and holds no control character but a line feed or tab. In `library/spine/` only Markdown files are allowed.
  - In a workflow or step library file: any `hang_guard` but `deny_with_hint`. YAML reads a bare `off` as `false`.
  - In the frontmatter of any Markdown file of a skill or agent: `hooks`, `allowed-tools`, `permissionMode` and `mcpServers` (Claude Code), `permission`, `permissions` and a `tools` that is a mapping (OpenCode), and `approval_policy` and `sandbox_mode` (Codex's names), in any letter case and with or without `-` and `_`. `tools` as text or a list passes: it only names the tools an agent has. Dates may stand unquoted. Frontmatter that can't be read for certain is refused too, with the line in the file and what to do; a byte order mark or blank lines before it don't hide it.
  - In a skill's `agents/openai.yaml` (Codex): the same keys, and `dependencies`, which names MCP servers.
  - `bundle_invalid`: a YAML file in a place nothing reads (`.yaml`, `workflows/lib/x.yml`), since an `import:` could reach it without its commands being listed; an unknown kind under `library/`; a directory inside a kind stored as files; a part whose name has other letter case; and a bundle with none of the three parts.
- `lib/workspace/bundle_commands.rb` — `BundleCommands#call(dir)` answers every command of a staged bundle that `BundleContents` passed, as place to text, sorted: the record's `commands`. Among the places are a step's `before.exec` entries and a definition's top-level `require.exec` and `require.command` entries. `.changes(before, after)` answers rows of `place`, `change` (`new`, `changed` or `removed`), `old` and `new`; the first two kinds need the person's `--yes`.
  - It reads the bundle's own files as written, unused `steps/` files included. What an `extends:` or a bare `import:` brings in from a preset or another workflow isn't listed, so a new workspace version doesn't look like a changed bundle. A changed `import:` or `extends:` is no row of its own.
  - In a workflow or step library, under `steps`, `replace` and a group's `fan_out`:

    | Written as | Place after the file |
    |---|---|
    | `status: CMD` or `status: {run: CMD}` | `steps.ID.status` |
    | `status: {command: test}` | `steps.ID.status.command` |
    | `require: - exec: CMD` | `steps.ID.require.exec`, then `.exec.2` |
    | `require: - command: test` | `steps.ID.require.command` |
    | `review: {revision: CMD}` | `steps.ID.review.revision` |
    | `guard: VALUE` | `steps.ID.guard` |

    A step of a group is at `steps.GROUP.fan_out.ID`, and one under `replace:` at `replace.ID`. A place holds the step's id and not its position, so moving a step changes nothing. Only `exec` entries of one step are told apart by their order.
  - In the project defaults: every `ConfigSchema` key of type `command`, `agent.kind`, `tmuxinator.template` and `tmuxinator.worktree_template`, at `project-defaults/project.yml KEY`.
  - Each entry under `library/template/` is one place with its `LibraryStore.digest` as the text, since its tmuxinator files hold shell text that isn't taken apart.
  - The text is the command as written. A number or boolean is its printed form, which is what the settings' readers run. No command is written as a list or a mapping, so one raises.
  - `bundle_invalid` for whatever it can't list for certain: a file that can't be read, steps of another shape, a step id that isn't one, text that isn't UTF-8, or two commands at one place. It never leaves such a thing out.
  - Not listed: prompts, plays, skills and agents, with the scripts in a skill. They are text the person trusts. A listed command that runs such a script doesn't change when the script does.
- `lib/workspace/bundle_fetcher.rb` — `BundleFetcher#fetch(source, into:, working_dir:) { |dir, files| }` copies one bundle into a directory the caller owns and answers `dir`, `source`, `ref` and `commit`. It copies `bundle.yml`, `workflows/`, `library/` and `project-defaults/`, every file of them with its bytes and whether its owner can execute it, and leaves out everything else at the top, and `.DS_Store` files.
  - It writes `bundle.yml` first and yields the directory and the list of the files it copies, so the caller can parse it, check the needs and stop the fetch by raising. Only the list of files has been read by then. A bundle without a `bundle.yml` yields too, and `BundleManifest.load` refuses it.
  - A GitHub source is read by `GithubSourceClient`: one commit lookup, one listing of the whole directory, then one raw read per file, all at that commit. `source` is as given. GitHub gives no file over 100 MB, so a larger one is refused from the listing.
  - A local source is copied, never used in place. One that starts with `.` or `..` starts from `working_dir`, and `source` is the absolute path. The directory itself may be reached through a link; nothing inside it may be one.
  - Before it writes anything it refuses, in `details.problems` as `BundleContents` gives them, what can't be copied as it is: `bundle_forbidden` for a link or a submodule, and `bundle_invalid` for a path with an empty, `.` or `..` part, something that isn't a file (such as a pipe), and two names that are the same on a Mac disk, which ignores letter case and how an accent is stored. A file is only ever created, never written over, so a clash this misses is an error too.
  - A part whose name has other letter case (`Workflows/`) is copied, so that `BundleContents` can name the mistake.
- `lib/workspace/bundle_planner.rb` — `BundlePlanner#call(source, working_dir:, expected_id: nil, refresh: false)` does all of an install that only reads, and answers a frozen `Plan`. It stages the files in `BundleStore#staging_dir` and writes nowhere else. The caller holds the install lock until it has used the plan, and then removes the staging directory, also after an error.
  - A record that is `removing` counts for conflicts like any other. An install plans it as a change and a first install (`Plan#first?`): every command needs a yes again and `installed_at` starts over. Settings the removal took out come back only in the project being installed into. A `refresh` with that `expected_id` is `bundle_removal_unfinished`.
  - A `refresh` with an `expected_id` that isn't in the record is `bundle_not_found`: the bundle was removed after the caller read its id, and must not come back.
  - Order: the record is read, `bundle.yml` is parsed, the id is compared with `expected_id`, the needs are judged, and only then are the other files read. Forbidden contents are an error of their own. After that every fault of the definitions, library entries, settings and commands, and every conflict, is in one error. Its code is `bundle_invalid` when something is wrong with the bundle itself, else `bundle_conflict`, else `library_entry_exists`.
  - Needs: a pack the bundle ships (`library/play/NAME.md` in the list of its files) counts as there. A need that can't be judged outside a checkout is refused like an unmet one, by name. Once the library entries are checked, a needed pack that only an entry this install deletes would supply is unmet too.
  - Conflicts are read from the other bundles' records: a workflow id, a library ref (`owned` or `shared`), or a setting key in a project this bundle is planned for.
  - The project is `WorkflowProject#for_directory`'s answer, so a marker file in a repository can't choose whose settings are written. `working_dir` may be nil or gone, which counts as outside any project.
  - Projects: the one the install runs in, when the bundle has defaults, and every one in the record. One whose settings file is gone is left alone and keeps its recorded entry (`skipped_projects`), with `created_file` set to false since the file it made is gone, unless it is the one being installed into, or an interrupted install was about to make the file: its `installing` entry has `make_file` true, which an `installed` one never has. Of a skipped entry's values the installed record keeps the oldest, since the newer ones may never have been written. Missing keys are written back for the project being installed into (`repair:`), and after an interrupted install (`interrupted:`) those not marked `absent`. A `refresh` writes back no missing key and makes no missing settings file for a recorded project unless an install was interrupted, and keeps the recorded `checkout`.
  - `Plan#change?` is false when every file and setting is as the bundle has it. `#record_change?` may still be true then, for a new commit of the same files; `installed_at` stays as it was. `#installing_record` and `#installed_record(at:)` are the two records to save, whole. `#commands_to_accept` has the new and changed commands.
  - To apply a plan: write the library before the snapshot is swapped in, since the library rows read the staged files, and compare a project's settings with `ProjectPlan#current` under the settings lock, since the plan was made without it. A listed `library install` waits for the install lock, but `library add` and an editor don't; `#apply_directory` looks at each entry again and stops when one changed.
  - Warnings: `bundle_source_changed`, `bundle_part_in_use` for a workflow or step library the new version drops (`BundlePartsInUse`), and `shadowed` for a definition that hides, or is hidden by, one of the same id in another layer, and for a `steps/` file that the person's imports now find before another layer's. A project's own definitions aren't looked at for that.
- `lib/workspace/bundle_status.rb` — `BundleStatus.new(store:, library_store:, project_settings:)#call` compares each recorded bundle with the disk and answers `Row`s sorted by id: `id`, `version`, `source`, `ref`, `commit`, `state`, `missing`, `changed`, `unreadable` and `projects` (every recorded project). It needs no network and writes nothing. It raises only `bundle_record_unreadable`, from the store.
  - `state` is `interrupted` for a record still `installing`, `removing` for one whose removal never finished, `incomplete` for an `installed` one with something missing, else `installed`. `Row#clean?` is true when all three lists are empty.
  - Names in the lists: `snapshot`, `workflow ID`, `library KIND/NAME`, `setting PROJECT KEY` and `settings PROJECT`. A library entry or workflow that isn't there is `missing`; one whose digest is none of the listed ones is `changed`. A missing snapshot is one `snapshot` entry, not one per workflow.
  - A snapshot whose digest differs from the record while no workflow does is `workflows`: a step library file changed. It isn't checked for an `installing` record, whose digest is the new one's.
  - A setting is `missing` when the key isn't in the project's settings, and `changed` when its value is none of the listed ones. A `shared` entry or setting counts the same way. A project whose settings file is gone is skipped, since `kill` removes it.
  - A file that can't be read goes to `unreadable` and is neither missing nor changed; the other entries are still checked.
- `lib/workspace/bundle_parts_in_use.rb` — `BundlePartsInUse#warnings(id, dir:, workflows:, steps:, holder:, after: nil)` answers one `bundle_part_in_use` warning for each of the given workflows that definitions outside the bundle extend, and each of the given step libraries they import. `dir` is the `workflows` directory of the snapshot, so it is asked before that is swapped or deleted. A definition counts as the bundle's own only when the catalog finds that id in the bundle's layer, so the person's own one of an id the bundle holds too is named. `BundleRemover` asks about every part, `BundlePlanner` about the ones an update drops, with the catalog of the new version as `after:`, so a workflow that only reached the part through one the new version changed isn't named.
- `lib/workspace/bundle_remover.rb` — `BundleRemover#remove(id, dry_run: false)` takes an installed bundle back out and answers a Hash: `id`, `version`, `dry_run`, `workflows` and `steps` (`name`, `outcome`; `steps` is read from the snapshot, since the record doesn't name step libraries), `library` (`ref`, `outcome`), `projects` (`project`, `path`, `file`, `settings`), `warnings` (`bundle_part_in_use`, for each workflow of the bundle in effect that definitions outside it extend and each of its step libraries they import) and `backups`. An unknown id is `bundle_not_found`. It holds the install lock throughout; `#with_lock` is not reentrant, so the caller must not hold it.
  - An `outcome` is `removed`, `kept` (changed since the install, or a link or something unreadable), `shared` (there before the bundle, so it stays) or `absent` (gone already). Only the record names what is taken out. An entry the bundle wrote goes while it has a listed digest, also when a library source has listed the same entry since; the next `library install` writes it again.
  - Order: every file is read first, so a settings file that can't be parsed stops the removal before anything changes. Then the record is saved as `removing`, so `self-update` doesn't install the bundle again if the removal stops. Then the staging directory a killed install left, the settings, the snapshot, the library entries, and last the record. A file that can't be deleted is `bundle_remove_failed`. That error and `bundle_settings_changed` list the backups made until then in `details.backups`. The record is still there then, and the next run finishes the rest and calls what is gone `absent`. A library entry that can't be deleted is put back when nothing in it is gone yet, and the next run tries it again. One that lost a part stays as `NAME.old-PID`, which isn't an entry any more: the error names it and says to delete it by hand, since the next run calls the entry `absent`.
  - A project's `file` is `deleted`, `written`, `unchanged` or `absent`. The settings file is deleted only when the bundle made it, nothing but empty `hooks` and `layouts` is left, and it isn't a link. A `written` file is backed up first, and so is a `deleted` one with a comment or anything else workspace didn't write. When the file is gone, or is a link to nothing, its settings are `absent` and no file is made; a project whose settings file was renamed by hand is not found.
  - A settings file edited between the read and the write is left alone and stops the removal (`bundle_settings_changed`). A library entry edited in between is `kept`, and the others still go.
  - The definitions go with the snapshot, whatever they hold now. A run that is going keeps its own definition.
- `lib/workspace/bundle_settings_file.rb` — `BundleSettingsFile`, the one writer of project settings for an install or a remove. `#write(name, expected:, settings:)` backs the file up, when there is one, saves the whole settings and answers the backup's path or nil. `#delete(name, expected:)` deletes the file and answers the same: it makes a backup unless the file is, to the byte, what `ProjectSettings` writes for `expected`, since a comment or a second YAML document isn't in the settings that are compared. `name` is the one `ProjectSettings` loads by.
  - Both hold `<settings path>.lock`, which `config set` and `project defaults install` take, from the comparison to the write. When the file doesn't hold `expected`, they change nothing and raise `bundle_settings_changed`; the caller's next run plans from the new file. A file that isn't there holds `{}`. The lock file stays, as it does for the other writers. When the write or the delete fails, the file is as it was and its backup is taken away again.
  - A settings file that is a link is never deleted. A write puts a real file in its place, as `config set` does, and leaves the file it led to alone; the backup is a copy of that file.
- `lib/workspace/bundle_installer.rb` — `BundleInstaller#install(source, working_dir:, yes: false, dry_run: false, expected_id: nil, refresh: false)` applies what `BundlePlanner` plans. It holds the install lock from the first read to the last write, and always removes the staging directory. It prints nothing and answers a Hash ready for JSON.
  - New or changed commands without `yes` raise `confirmation_required`, with every one in `details.commands` (`place`, `change`, `old`, `new`) and `--yes` in `retry`. The message gives only their number, so the caller prints them. A dry run never refuses for commands.
  - Order of the writes: the record as `installing`, the library, the snapshot, each project's settings, the record as `installed`. The first one also stores the accepted commands, so an install that was interrupted is finished by running it again, and doesn't ask for them a second time.
  - An error after the `installing` record was saved has the new and changed commands in `details.accepted_commands`, since the next run doesn't name them.
  - A run that changes nothing writes nothing. When only the source, commit or another detail of the record moved, the record alone is written, and `installed_at` stays.
  - The answer has `id`, `version`, `source`, `ref`, `commit`, `outcome` (`installed`, `updated` or `unchanged`), `dry_run`, `workflows` and `steps` (`name`, `outcome`), `library` (`ref`, `outcome`), `projects` (`project`, `path`, and `settings` with `key`, `outcome`, `old`, `new` and `wanted`), `skipped_projects`, `commands`, `warnings` and `backups`. The planner's warnings are joined by a `bundle_setting_kept` for each setting whose other value stays.
  - A settings file or library entry that changed after the plan was made stops the install, as does a file that can't be written (`bundle_install_failed`). That error and `bundle_settings_changed` list the backups made until then in `details.backups`. The record still says `installing` then, and the same install, run again, plans from what is there and finishes.
  - Even a refused install or a dry run leaves `.bundles/install.lock` behind, and nothing else.
- `lib/workspace/commands/bundle.rb` — `Commands::Bundle.new(installer:, status:, remover:, store:, output:, error_output:)`, the `bundle` verbs. `#install(source, working_dir:, yes:, dry_run:, json:)` calls `BundleInstaller#install`, `#remove(id, dry_run:, json:)` calls `BundleRemover#remove`, and each answers its Hash. `#list(json:)` answers the `BundleStatus` rows as Hashes with text keys. With `json: true` they print nothing, since the document has it all.
  - `#refresh(yes:)` is the `bundles` step of `self-update`. It reads the record, then calls `BundleInstaller#install` with `refresh: true` for each bundle: the recorded source, id and checkout. Each call takes and drops the install lock itself. It prints each one and answers a row per bundle; `accepted_commands` has the new and changed commands that `yes` accepted, also for an install that failed partway; a failed one gets `outcome` `failed`, the `code` and `message`, and doesn't stop the next. Only an unreadable record raises. The messages of `confirmation_required`, `bundle_needs_unmet` (when a need could not be looked for) and `bundle_project_unknown` are worded again, since the installer's speak of "this directory".
  - `#remove` prints a line for every part, also in a dry run, with the reason for each that stays. A project whose settings file is gone has one line, not one per setting.
  - The text of an install has a line for each part and setting that changed, then the commands, the backups, and the dry run note. A setting that is kept for the person's value is only in its warning. Warnings go to `error_output`.
  - A refusal's commands and an error's backups go to `error_output`, before the error the CLI prints there. The error itself is raised again.
  - Everything from the bundle goes through `TerminalText`. Each line of a command is printed after `    | `, so no line of one can pass for the place of another.

## On disk

```
<state_dir>/.bundles/
  bundles.json          the record
  bundles.json.lock     held for one read and write of the record
  install.lock          held for a whole install, refresh or remove
  snapshots/ID/         bundle.yml, workflows/, library/ and project-defaults/ as installed
  snapshots/ID.replaced the old snapshot, only while a swap is going on or after one was killed
  staging/              files being checked, only while an install is going on
```

## The record

`bundles.json` is `{"version": 1, "bundles": {ID: RECORD}}`. One record, with every key present:

```json
{
  "id": "team",
  "version": "1.2.0",
  "source": "acme/bundles/team",
  "ref": "main",
  "commit": "0123456789abcdef0123456789abcdef01234567",
  "state": "installed",
  "digest": "SHA256",
  "workflows": {"ship": {"digests": ["SHA256"]}},
  "library": {
    "play/review": {"digests": ["SHA256"], "ownership": "owned"},
    "skill/deploy": {"digests": ["SHA256"], "ownership": "shared"}
  },
  "projects": {
    "shop": {
      "checkout": "/Users/me/src/shop",
      "created_file": false,
      "settings": {"commands.test": {"values": ["bin/test"], "ownership": "owned"}}
    }
  },
  "commands": {"workflows/ship.yml steps.test.status": "bin/test --all"},
  "checkout": "/Users/me/src/shop",
  "installed_at": "2026-12-14T18:00:00Z"
}
```

| Key | What it holds |
|---|---|
| `id` | `IdPatterns::BUNDLE_ID`: a library name of 40 characters at most. The same as its key in `bundles`. |
| `version` | The `version` of `bundle.yml`, as text. |
| `source` | The source as given; an absolute path for a local one. |
| `ref`, `commit` | The ref as typed and the commit it was read at. Null when the source has none; both are null for a local source. |
| `state` | `installing`, `installed` or `removing`. |
| `digest` | `LibraryStore.digest` of the whole snapshot: paths, bytes, and whether a file's owner can execute it. While `installing`, the one of the new snapshot. |
| `workflows` | Workflow id (`IdPatterns::WORKFLOW_ID`) to the digests of its file. Step library files are covered by `digest` only. |
| `library` | Library ref (`KIND/NAME`, a kind of `LibraryStore::KINDS` and a valid library name) to the digests of the installed entry and its `ownership`. |
| `projects` | Normalized project name to the project's `checkout` (or null), `created_file` (true when the bundle made the settings file) and `settings`. |
| `projects.*.settings` | Dotted leaf key, as `ProjectDefaults` names them, to the values the bundle wrote and the `ownership`. A list is one value. A key the project already had with another value isn't the bundle's, so it isn't listed. While `installing`, an entry may have `absent: true`; see below. |
| `commands` | Place to command text: the commands the person accepted. |
| `checkout` | The checkout the install ran in, where files and remotes in `needs` are looked for; null outside one. |
| `installed_at` | ISO 8601 UTC time of the last install that changed something; null while a first install is going on. |

`ownership` is `owned` when the bundle wrote the entry or setting, and `shared` when it was already there and the same. A remove takes back an `owned` one only while its digest or value is one of those listed, and never a `shared` one.

### While an install is going on

`digests` and `values` are lists, newest first, and never empty. An `installed` record has exactly one item in each, and `#save` refuses any other. Before its first write outside the record, an install saves an `installing` record:

- A new entry or setting is listed as `owned` with what is about to be written.
- A project whose settings file still has to be made has `make_file: true`.
- A changed one lists the new digest or value, then every one the record already listed.
- A dropped one stays, with what the record already listed, until it has been removed.
- A setting that isn't there and is to stay that way, since the person took it out or the project's settings file is gone, has `absent: true`. Records written before this mark existed don't have it, and their missing settings are written. An `installed` record never has it.
- `version`, `commit`, `digest` and `commands` are those of the new version.

So whichever write was the last to finish, what is on disk matches the list, or is as it was before the install. To finish, install again: an `owned` entry that matches any listed digest is the bundle's and may be replaced, and an `owned` entry that isn't there yet is written. Look in the record before judging an entry "already there and the same", or one written by the interrupted install would become `shared`. To undo, remove the bundle: the same ownership rule covers the old and the new contents. The last step of an install saves the record as `installed`, with one item in each list and the dropped ones left out.

### While a removal is going on

A removal saves the record as `removing` before it takes anything out, and deletes the record last. Nothing else in the record changes, so it may list one or more digests and values, as the record before it did, and may have `absent` marks. `#workflow_dirs` and `#library_owners` count the bundle until the record is gone. Only a removal, or an install the person runs, moves it out of this state.
