# gitignore-hashes

Have you ever wanted to keep a local config file out of `git status` without adding it to `.gitignore` — so that the moment someone changes its contents, it shows right back up? Now you can.

Hide untracked files from `git status` **only while their bytes match an approved hash** from a checked-in manifest. If a file's content matches none of the approved hashes, it stays visible as a normal untracked (`??`) file and is reported separately as an "unrecognized version". Manifest-listed paths can never be committed.

## Why plain Git cannot do this

`.gitignore` matches paths, never content. Because the files are untracked, `skip-worktree` and `assume-unchanged` do not apply — they only work on tracked index entries. So a layer must compute hashes and feed the result into Git's ignore mechanism. This tool writes the matching paths into a generated block inside `info/exclude`.

## How it works

1. A checked-in manifest, `.gitignore-hashes`, lists accepted hashes per path.
2. `gitignore-hashes refresh` hashes each existing listed path with `git hash-object --no-filters` and writes matching paths into a marked block in `.git/info/exclude` (resolved via `git rev-parse --git-path info/exclude`). Non-matching paths are omitted, so Git shows them as `??`.
3. Drift is reported on **stderr**, keeping `git status --porcelain` pipelines clean.
4. A global fish `git` function refreshes before `status`, `add`, and `commit` — Git does not allow aliases to shadow built-in commands, so a function is required.
5. Hooks refresh after checkout/merge/rebase and a `pre-commit` hook refuses any manifest-listed path, even if it was force-added with `git add -f`.

## Install

Fish shell and git are required.

```fish
fish install.fish
```

This installs:

- Engine → `~/.local/share/gitignore-hashes/bin/gitignore-hashes.fish`
- Symlink → `~/.local/bin/gitignore-hashes` pointing at the engine, so the tool is available on `PATH` as `gitignore-hashes` (make sure `~/.local/bin` is in your `PATH`)
- Fish functions → `~/.config/fish/functions/` (`git`, `git-hashes-add`, `git-hashes-remove`, `git-hashes-refresh`, `git-hashes-status`, and the shared `gh:engine-path` / `gh:run-engine` helpers)
- Hooks → the global git template dir (`init.templateDir`, created as `~/.git-template` if unset)

It does **not** set `core.hooksPath` globally, which would clobber other hook systems. Existing template hooks are chained, not replaced. Restart fish (or `source ~/.config/fish/functions/git.fish`) after installing.

To also install hooks into the current repo's `.git/hooks`:

```fish
fish install.fish --install-hooks-here
```

Run `gitignore-hashes install-check` to verify. `fish uninstall.fish` removes exactly what was installed (including the `~/.local/bin/gitignore-hashes` symlink, restoring backed-up hooks).

## Manifest format

```
# gitignore-hashes v1
config/local.yml sha256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08
config/local.yml sha256:2cf24dba5fb0a...   # a second approved version
```

- The header line is required; unknown versions are rejected.
- Each data line has exactly two fields: a repo-relative path and `<algo>:<hex>`.
- Supported algorithms: `sha256` (64 lowercase hex) and `sha1` (40 lowercase hex). Git's own object ID length depends on the repo's `extensions.objectFormat`; `git-hashes-add` picks the right prefix automatically.
- Multiple hashes per path are allowed: the file is ignored if its hash matches **any** of them.
- Inline comments (`# ...`) are allowed; full-line comments are allowed.
- Duplicate `(path, hash)` lines are collapsed automatically.
- An empty manifest (or a manifest with only comments) is valid and hides nothing; refresh clears the generated block.
- Rejected: absolute paths, `..` in paths, malformed hashes, gitignore metacharacters in paths (`* ? [ ] ! \`), and **tracked paths** (the tool is only for untracked files).
- Paths containing spaces are not supported in v1.

## Commands

- `git status` / `git st` — refresh, print any drift on stderr, then run git status.
- `git add` / `git commit` — refresh first so stale excludes do not affect staging.
- `git-hashes-refresh [--fail-on-drift] [--drift-to-stdout]` — regenerate the block and report drift. `--fail-on-drift` exits 2 if any drift exists (for CI).
- `git-hashes-status` — show each manifest path with MATCH / DRIFT / missing and its current hash. Read-only.
- `git-hashes-add [--replace] [--dry-run] [--quiet] [--] <path> ...` — approve the current hash of one or more files or directories, then refresh. Refuses tracked paths. By default a changed file gains an additional approved hash; `--replace` keeps only the current hash.
- `git-hashes-remove [--dry-run] [--quiet] [--] <path> ...` — remove all hashes for one or more paths, then refresh (the files reappear in `git status`).

See [`docs/add-remove-spec.md`](docs/add-remove-spec.md) for the full `add`/`remove` contract: path resolution, directory expansion, validation, output, and exit codes.

## Drift display

With a drifted file, `git status` looks like this:

```
Unrecognized versions (content does not match any approved hash):
  config/local.yml  sha1:5ea2ed416fbd4a4cbe227b75fe255dd7fa6bd4d6  (approved: 2 hashes)
On branch main
Untracked files:
  (use "git add <file>..." to include in what will be committed)
        config/local.yml
```

The labeled block goes to stderr, so `git status --porcelain` remains machine-parseable. Git's own `??` entry is what makes the file visibly different from a tracked modification (` M`).

## Hashing notes

`git hash-object` applies `.gitattributes` clean filters by default, which would make the same file hash differently on machines with different attributes. This tool always passes `--no-filters`, hashing raw bytes. Symlinks hash to their target string (Git's blob semantics), not the target file's contents.

## Worktrees

`info/exclude` is shared across linked worktrees through Git's common dir. The engine resolves the path with `git rev-parse --git-path info/exclude`, so refresh works from a linked worktree as well as the main worktree. Consequently, an approved hash in one worktree hides the file in all worktrees of that repository.

## Limitations

- The wrapper only intercepts commands run through the fish `git` function. IDEs, `command git`, `/usr/bin/git`, and other shells bypass the automatic refresh; set `GITIGNORE_HASHES_NO_WRAPPER=1` to bypass deliberately. The hooks still cover manifest changes from checkout/merge/rebase, and the pre-commit hook still guards commits.
- Drift only refreshes when a wrapper command or hook runs. A pure file edit followed by `command git status` will show the stale state.
- No caching in v1: every listed file is hashed on each refresh. Fine for a handful of files; an mtime/size cache with `--no-cache` is planned.
- Paths with spaces are unsupported in v1.
- When the installer chains the guard after an existing `pre-commit` hook, that hook runs first; if it exits early without reaching the appended guard, the guard does not run. Prepend the guard manually if your existing hook can exit early.

## Tests

```fish
fish test/run-tests.fish
```

Integration tests create temporary repos and cover recognized/drifted/multi-hash files, commit safety (including multi-file commits), hook refresh, worktrees, exclude hygiene, tracked-path rejection, clean filters, malformed/empty manifests, duplicate collapsing, inline comments, metacharacter rejection, concurrency, symlinks, multi-path `add`/`remove` (including directories, `--replace`, `--dry-run`, and batch errors), `--fail-on-drift`/`--drift-to-stdout`, `status`, and the installer/uninstaller.
