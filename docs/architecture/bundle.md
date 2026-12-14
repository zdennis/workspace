# Bundles

A bundle is one directory of workflow definitions, library entries and project defaults that is installed, listed and removed as a whole. What is kept about the installed ones lives in the state directory, under `<state_dir>/.bundles/`. The one-line index in `.claude/CLAUDE.md` links here.

- `lib/workspace/bundle_store.rb` — `BundleStore.new(state_dir:, renamer:)`, the record of installed bundles, their snapshots and the install lock. It only keeps what it is given: it compares nothing, and reads no library or settings file. The record's shape is below.
  - `#with_lock { }` holds `install.lock` and waits for another holder. An install, refresh or remove holds it from the first read to the last write. It is not reentrant: calling it again inside the block waits for ever.
  - `#all` (sorted by id) and `#find(id)` read without a lock and create nothing. `#save(record)` writes one bundle's record whole, raises `ArgumentError` for one without the shape below, and leaves the file alone when nothing changed. `#delete(id)` deletes the record only and answers whether there was one. Callers get a fresh copy each time, so changing a returned record changes nothing until `#save`.
  - `#snapshot_dir(id)` is the path of a snapshot. `#staging_dir` is the path to stage into, on the same disk so a rename works. The lock holder makes the staging directory, first clearing one a killed install left, and removes it at the end.
  - `#swap_snapshot(id, staged)` renames the old snapshot to `ID.replaced`, moves the staged directory in, and puts the old one back when that fails (the `SystemCallError` is raised again). If a swap was killed between the two renames, the next one starts by putting the old snapshot back; until then `#current_snapshot_dir(id)` answers the copy set aside. Use that method, not `#snapshot_dir`, to read a bundle's files: it gives the directory that holds the snapshot now, or nil, and moves nothing. `#delete_snapshot(id)` deletes both, the copy set aside first, answers whether there was anything, and raises when a file can't be deleted.
  - `#workflow_dirs` gives bundle id to the `workflows` directory of its `#current_snapshot_dir`, sorted by id, for the bundles that have that directory, `installing` ones included: the snapshot is always one whole version. `#library_owners` gives library ref to bundle id, for `owned` and `shared` entries alike.
  - A record that can't be read is never taken for an empty one, since the bundles' files would then look like the person's own. Every method that reads or writes the record raises `bundle_record_unreadable` (`details.path`) for a file that is blank, not JSON, of another `version`, out of shape or out of reach. Only `#workflow_dirs` gives an empty Hash instead, so a damaged record doesn't stop the person's own workflows.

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
| `state` | `installing` or `installed`. |
| `digest` | `LibraryStore.digest` of the whole snapshot: paths, bytes, and whether a file's owner can execute it. While `installing`, the one of the new snapshot. |
| `workflows` | Workflow id (`IdPatterns::WORKFLOW_ID`) to the digests of its file. Step library files are covered by `digest` only. |
| `library` | Library ref (`KIND/NAME`, a kind of `LibraryStore::KINDS` and a valid library name) to the digests of the installed entry and its `ownership`. |
| `projects` | Normalized project name to the project's `checkout` (or null), `created_file` (true when the bundle made the settings file) and `settings`. |
| `projects.*.settings` | Dotted leaf key, as `ProjectDefaults` names them, to the values the bundle wrote and the `ownership`. A list is one value. A key the project already had with another value isn't the bundle's, so it isn't listed. |
| `commands` | Place to command text: the commands the person accepted. |
| `checkout` | The checkout the install ran in, where files and remotes in `needs` are looked for; null outside one. |
| `installed_at` | ISO 8601 UTC time of the last install that changed something; null while a first install is going on. |

`ownership` is `owned` when the bundle wrote the entry or setting, and `shared` when it was already there and the same. A remove takes back an `owned` one only while its digest or value is one of those listed, and never a `shared` one.

### While an install is going on

`digests` and `values` are lists, newest first, and never empty. An `installed` record has exactly one item in each, and `#save` refuses any other. Before its first write outside the record, an install saves an `installing` record:

- A new entry or setting is listed as `owned` with what is about to be written.
- A changed one lists the new digest or value, then every one the record already listed.
- A dropped one stays, with what the record already listed, until it has been removed.
- `version`, `commit`, `digest` and `commands` are those of the new version.

So whichever write was the last to finish, what is on disk matches the list, or is as it was before the install. To finish, install again: an `owned` entry that matches any listed digest is the bundle's and may be replaced, and an `owned` entry that isn't there yet is written. Look in the record before judging an entry "already there and the same", or one written by the interrupted install would become `shared`. To undo, remove the bundle: the same ownership rule covers the old and the new contents. The last step of an install saves the record as `installed`, with one item in each list and the dropped ones left out.
