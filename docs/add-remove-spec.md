# `add` / `remove` CLI spec

This document is the authoritative behavior contract for the multi-path
`add` and `remove` commands. It replaces the older single-path `pin` and
`unpin` commands. The manifest format itself is documented in the README and is
unchanged.

## Synopsis

```
gitignore-hashes add [--replace] [--dry-run] [--quiet] [--] <path> ...
gitignore-hashes remove [--dry-run] [--quiet] [--] <path> ...

git-hashes-add   [--replace] [--dry-run] [--quiet] [--] <path> ...
git-hashes-remove [--dry-run] [--quiet] [--] <path> ...
```

The `git-hashes-*` forms are thin fish functions that invoke the engine; the
behavior is identical.

At least one path argument is required. `--` ends option parsing so paths that
begin with `-` can be passed. Unknown options are errors.

## Path arguments

Arguments may be files, symlinks, or directories. Each argument is resolved
against the **current working directory**, not the repository root, so the
commands work from subdirectories. The resulting path is stored
repo-root-relative in `.gitignore-hashes`, and hashing runs from the repo root.

Resolution is lexical:

- `.` and `..` components are normalized, but symlinks are **not** followed.
  A symlink argument remains the symlink path.
- Absolute arguments are accepted only when they resolve inside the repo.
- Arguments outside the repo are reported individually and counted as errors.

A path is rejected when it:

- is empty,
- is absolute in manifest form,
- contains `..`,
- contains a space (manifest v1 limitation),
- contains a gitignore metacharacter (`* ? [ ] ! \`),
- is `.gitignore-hashes` itself, or
- is `.git` or under `.git/`.

Overlapping or repeated arguments are processed once, in first-seen order.

## Directory arguments

A directory argument expands recursively to the union of:

1. files Git currently shows as untracked and not ignored by ordinary ignore
   rules (`git ls-files --others --exclude-standard -- :(literal)<dir>`); and
2. paths already listed in `.gitignore-hashes` under that directory that still
   exist on disk.

The second set exists because the generated `info/exclude` block hides already
approved files from `git ls-files --others`; without it, a directory argument
could never re-add or `--replace` an existing entry.

Tracked files are never included. If a directory yields no eligible files, the
command reports `no files matched: <dir>` and counts it as an error.

## `add` behavior

For each resolved path:

1. The path must exist (or be a symlink); otherwise it is an error.
2. The path must not be tracked (`git ls-files --error-unmatch`); tracked paths
   are refused.
3. The path must pass the rules in **Path arguments**.
4. If an ordinary `.gitignore` or global exclude already hides the path (and it
   is not currently hidden by our generated hash block), print a warning that
   the hash entry is redundant. The entry is still added.
5. Hash the raw bytes with `git hash-object --no-filters -- <path>` from the
   repo root. A failure is an error.

Per-path errors do not stop the batch. Every valid path is still processed.

Each path is then classified against the existing manifest entries:

| State | Condition | Manifest change |
| --- | --- | --- |
| added | no entry for the path | append current hash |
| already approved | an entry already has the current hash | none |
| updated | entries exist, none match | append current hash, keep old ones |
| replaced | `--replace` in effect | drop every old entry, write current hash once |

`--replace` applies to the whole invocation. A path with no existing entries is
simply added. Duplicate `(path, hash)` raw lines are only collapsed when that
path is replaced.

## Manifest mutation

- The existing manifest is validated with the normal parser before any change.
  A malformed manifest aborts the operation.
- Writes are atomic and lock-guarded with `<manifest>.gh-lock`, a temp file in
  the same directory, and `mv -f`.
- Comments, blank lines, inline comments, the header, and the order of
  untouched lines are preserved.
- New entries are appended at the end in processing order.
- A missing or zero-byte manifest is created with the `# gitignore-hashes v1`
  header.
- After a non-dry-run change, the engine runs `refresh` so `info/exclude`
  matches the new manifest. A refresh failure is reported and makes the command
  exit nonzero.

## Output and exit codes

Success lines go to stdout:

```
added: path sha256:...
already approved: path sha256:...
updated: path sha256:... (kept N previous)
replaced: path sha256:... (dropped N previous)
```

Warnings and errors go to stderr. Unless `--quiet` is given, the command ends
with a summary:

```
add: 2 added, 1 already approved, 1 updated, 0 replaced, 0 errors
```

`--dry-run` performs validation, hashing, directory expansion, and reporting,
but writes neither the manifest nor the exclude file. Its action lines are
prefixed with `would ` and the summary ends with ` (dry run)`.

`--quiet` suppresses per-path success lines and the summary; warnings, errors,
and the exit code are unaffected.

Exit code is `0` when no path errored, including when everything was already
approved or nothing was replaced. It is `1` if any path errored or a refresh
failed.

## `remove` behavior

`remove` deletes every manifest entry for each named path and then refreshes the
exclude block so the file can reappear in `git status`.

- Relative and absolute paths are resolved exactly as for `add`.
- Directory arguments are rejected: `directory arguments are not supported;
  pass files`.
- The path does not have to exist on disk; removing an entry for a deleted file
  is valid.
- A path with no manifest entries produces the warning `not in manifest: <path>`
  and is not an error.
- Manifest rewriting uses the same atomic, lock-guarded path as `add`, preserving
  all unrelated lines.
- `--dry-run` and `--quiet` behave as for `add`.

Output:

```
removed: path (N hashes)
remove: 2 paths removed, 1 not in manifest, 0 errors
```

Exit code is `0` when no path was invalid and no refresh failed, `1` otherwise.

## Migration from `pin` / `unpin`

`pin` and `unpin` are removed:

- Engine subcommand `pin` prints `'pin' was renamed to 'add'`, prints usage, and
  exits `1`.
- Engine subcommand `unpin` prints `'unpin' was renamed to 'remove'`, prints
  usage, and exits `1`.
- The `git-pin` and `git-unpin` fish functions are deleted.
- `install.fish` installs `git-hashes-add` and `git-hashes-remove`.
- `uninstall.fish` removes both the new names and any legacy `git-pin` /
  `git-unpin` files left by an older installation.

Run `fish install.fish --force` after upgrading to replace the installed
functions.

## Examples

```fish
# Approve the current contents of two files.
git-hashes-add config/local.yml secrets.env

# Approve everything visible and untracked under a directory.
git-hashes-add config/

# Accept a new version while keeping the previously approved one.
git-hashes-add config/local.yml

# Accept only the new version, dropping all older hashes.
git-hashes-add --replace config/local.yml

# Preview a batch without touching the manifest.
git-hashes-add --dry-run config/

# Stop approving two paths.
git-hashes-remove config/local.yml secrets.env

# A path whose name starts with a dash.
git-hashes-add -- -generated.env
```

## Limitations

- Paths containing spaces or newlines are unsupported in manifest v1.
- Globs are expanded by the shell; the engine does not do pathspec magic beyond
  the directory expansion described above.
- Hash caching is out of scope; every selected file is hashed on each call.
