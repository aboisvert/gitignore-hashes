#!/usr/bin/env fish
#
# gitignore-hashes — hide untracked files only while their content matches an
# approved hash from the checked-in .gitignore-hashes manifest.
#
# This is the core engine. All commands and hooks delegate here. It is invoked
# as:  gitignore-hashes <subcommand> [options] [args]
#
# Subcommands:
#   refresh             regenerate the generated block in info/exclude, report drift
#   add <path> ...      approve the current hash of one or more paths
#   remove <path> ...   remove all entries for one or more paths from the manifest
#   status              show manifest entries vs on-disk state (read-only)
#   install-check       verify that hooks/functions are installed (advisory)

set -g MANIFEST_NAME .gitignore-hashes
set -g BLOCK_BEGIN '# >>> gitignore-hashes (generated; do not edit) >>>'
set -g BLOCK_END   '# <<< gitignore-hashes <<<'
set -g TAB (printf '\t')

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

function gh:die --argument-names message
    echo "gitignore-hashes: $message" >&2
    exit 1
end

function gh:warn --argument-names message
    echo "gitignore-hashes: warning: $message" >&2
end

# Non-fatal error: report and let the caller continue with other paths.
function gh:error --argument-names message
    echo "gitignore-hashes: $message" >&2
end

# Run a git command that is definitely the real git, never the fish wrapper.
function gh:git
    command git $argv
end

function gh:usage
    echo "usage: gitignore-hashes refresh [--fail-on-drift] [--drift-to-stdout]"
    echo "       gitignore-hashes add [--replace] [--dry-run] [--quiet] [--] <path> ..."
    echo "       gitignore-hashes remove [--dry-run] [--quiet] [--] <path> ..."
    echo "       gitignore-hashes status"
    echo "       gitignore-hashes install-check"
end

# Locate the repo root. Print it on stdout; die on failure.
function gh:repo-root
    set -l root (gh:git rev-parse --show-toplevel 2>/dev/null)
    or gh:die 'not inside a git repository'
    echo $root
end

# Locate the manifest path for the given repo root.
function gh:manifest-path --argument-names root
    echo $root/$MANIFEST_NAME
end

# Locate the worktree-correct exclude file. `git rev-parse --git-path` returns
# a path relative to the current working dir; resolve it to absolute.
function gh:exclude-path
    set -l p (gh:git rev-parse --git-path info/exclude 2>/dev/null)
    or gh:die 'cannot locate info/exclude'
    if string match -q -- '/*' $p
        echo $p
    else
        echo (pwd)/$p
    end
end

# Hash a path using raw bytes. --no-filters is essential: otherwise per-repo
# .gitattributes clean filters change the hash across machines.
function gh:hash-path --argument-names root path
    # Run from the repo root so relative pathspecs are unambiguous.
    pushd $root >/dev/null
    set -l h (gh:git hash-object --no-filters -- $path 2>/dev/null)
    set -l st $status
    popd >/dev/null
    if test $st -ne 0; or test -z "$h"
        return 1
    end
    echo $h
end

# Convert a bare git object ID to our prefixed form. The repo's object format
# determines the length (sha1 = 40 hex, sha256 = 64 hex); the manifest stores
# the same prefix so entries are self-describing.
function gh:hash-to-prefixed --argument-names hexhash
    set -l len (string length -- $hexhash)
    switch $len
        case 64
            echo "sha256:$hexhash"
        case 40
            echo "sha1:$hexhash"
        case '*'
            echo "unknown:$hexhash"
    end
end

# Return the reason a repo-relative path is invalid (empty output means valid).
# Keeping this separate from gh:validate-path lets batch commands report one
# bad path without aborting the whole invocation.
function gh:path-problem --argument-names path
    if test -z "$path"
        echo 'empty path'
        return 1
    end
    if string match -q -- '/*' $path
        echo "absolute path not allowed: $path"
        return 1
    end
    if string match -q -- '*..*' $path
        echo "path may not contain '..': $path"
        return 1
    end
    if string match -q -- '* *' $path
        echo "path contains a space (unsupported in v1): $path"
        return 1
    end
    if test "$path" = "$MANIFEST_NAME"; or string match -q -- '.git' $path; or string match -q -- '.git/*' $path
        echo "repository metadata path not allowed: $path"
        return 1
    end
    # info/exclude uses pattern syntax; these characters would change meaning.
    for meta in '*' '?' '[' ']' '!' '\\'
        set -l stripped (string replace -a -- $meta '' $path)
        if test (string length -- $stripped) -ne (string length -- $path)
            echo "path contains a gitignore metacharacter ($meta): $path"
            return 1
        end
    end
    return 0
end

# Validate a repo-relative path used in the manifest. `where` is a human-facing
# location (e.g. "manifest:12") used in error messages.
function gh:validate-path --argument-names where path
    set -l problem (gh:path-problem $path)
    if test -n "$problem"
        gh:die "$where: $problem"
    end
end

# Return 0 when the path is tracked in the index.
function gh:is-tracked --argument-names root path
    gh:git -C $root ls-files --error-unmatch -- $path >/dev/null 2>&1
end

# Convert one user-supplied argument (cwd-relative or absolute) to a
# repo-root-relative path. Lexical normalization only: a symlink argument must
# stay the symlink path, not its target. Returns 1 when the path is outside the
# repository. The repo root itself is returned as ".".
function gh:normalize-arg --argument-names root arg
    set -l abs
    if string match -q -- '/*' $arg
        set abs $arg
    else
        set abs (pwd)/$arg
    end
    set abs (path normalize -- $abs)
    if test "$abs" = "$root"
        echo .
        return 0
    end
    set -l prefix "$root/"
    if test (string sub -l (string length -- $prefix) -- $abs) != "$prefix"
        return 1
    end
    echo (string sub -s (math (string length -- $prefix) + 1) -- $abs)
end

# Normalize and deduplicate a list of path arguments. Prints the unique paths;
# sets GH_NORMALIZE_ERRORS to the number of arguments outside the repository.
function gh:normalize-args --argument-names root
    set -g GH_NORMALIZE_ERRORS 0
    set -l unique
    for arg in $argv[2..-1]
        set -l rel (gh:normalize-arg $root $arg)
        set -l rc $status
        if test $rc -ne 0
            gh:error "outside repository: $arg"
            set -g GH_NORMALIZE_ERRORS (math $GH_NORMALIZE_ERRORS + 1)
            continue
        end
        if not contains -- $rel $unique
            set -a unique $rel
        end
    end
    if test (count $unique) -gt 0
        printf '%s\n' $unique
    end
end

# List files under a repo-relative directory that Git currently shows as
# untracked and not ignored by ordinary ignore rules. `:(literal)` keeps a
# directory name with glob characters from being interpreted as a pathspec.
function gh:list-visible-untracked --argument-names root rel
    if test "$rel" = '.'
        gh:git -C $root ls-files --others --exclude-standard -- .
    else
        gh:git -C $root ls-files --others --exclude-standard -- ":(literal)$rel"
    end
end

# Print the accepted hashspecs for a path, one per line. Usage:
#   gh:hashes-for-path <path> <entry> [<entry> ...]
function gh:hashes-for-path --argument-names path
    set -l entries $argv[2..-1]
    printf '%s\n' $entries | string match -r "^"(string escape --style=regex -- $path)"\t.*" | string replace -r '^[^\t]*\t' ''
end

# Return 0 if the bare hex `actual` matches any hashspec's hex part.
#   gh:hash-matches <actual-hex> <hashspec> [<hashspec> ...]
# Only the hex is compared: the algorithm prefix is metadata used for display
# and validation, not part of the identity being checked.
function gh:hash-matches --argument-names actual
    for hashspec in $argv[2..-1]
        set -l parts (string split -m 1 -- ':' $hashspec)
        if test (count $parts) -eq 2; and test "$parts[2]" = "$actual"
            return 0
        end
    end
    return 1
end

# ---------------------------------------------------------------------------
# manifest parsing
# ---------------------------------------------------------------------------

# Output format: lines of "path<TAB>hash" for every manifest entry, with
# duplicate (path, hash) pairs collapsed.
function gh:parse-manifest --argument-names manifest
    test -f $manifest; or return 0

    set -l seen_header false
    set -l seen
    set -l lineno 0

    while read -l line
        set lineno (math $lineno + 1)
        set -l trimmed (string trim -- $line)

        # Strip inline comments (but keep '#' at column 0 as full comment).
        set -l code (string replace -r -- '\s+#.*$' '' $trimmed)

        if test -z "$code"
            continue
        end

        if string match -q '#*' $code
            if string match -q '# gitignore-hashes v1*' $code
                set seen_header true
            end
            continue
        end

        if test "$seen_header" != true
            gh:die "$manifest:$lineno: missing '# gitignore-hashes v1' header"
        end

        set -l fields (string split -m 1 -- ' ' $code)
        if test (count $fields) -ne 2
            gh:die "$manifest:$lineno: expected 'path hash', got: $line"
        end
        set -l path $fields[1]
        set -l hashspec $fields[2]

        gh:validate-path "$manifest:$lineno" $path

        # Hash validation: <algo>:<hex>, 40 or 64 hex chars.
        set -l parts (string split -m 1 -- ':' $hashspec)
        if test (count $parts) -ne 2
            gh:die "$manifest:$lineno: hash must be prefixed (sha256:<hex>): $hashspec"
        end
        set -l algo $parts[1]
        set -l hex $parts[2]
        switch $algo
            case sha256
                if not string match -qr '^[0-9a-f]{64}$' -- $hex
                    gh:die "$manifest:$lineno: invalid sha256 hash: $hex"
                end
            case sha1
                if not string match -qr '^[0-9a-f]{40}$' -- $hex
                    gh:die "$manifest:$lineno: invalid sha1 hash: $hex"
                end
            case '*'
                gh:die "$manifest:$lineno: unknown hash algorithm: $algo"
        end

        set -l key "$path$TAB$hashspec"
        if contains -- $key $seen
            continue
        end
        set -a seen $key
        echo $key
    end < $manifest
end

# ---------------------------------------------------------------------------
# atomic, lock-guarded rewrite of the generated block in info/exclude
# ---------------------------------------------------------------------------

function gh:lock-acquire --argument-names exclude
    set -l lockdir "$exclude.gh-lock"
    set -l tries 0
    while test $tries -lt 50
        if mkdir $lockdir 2>/dev/null
            echo $lockdir
            return 0
        end
        set tries (math $tries + 1)
        sleep 0.1
    end
    gh:die "could not acquire lock $lockdir (another refresh running?)"
end

function gh:lock-release --argument-names lockdir
    test -n "$lockdir"; and rmdir $lockdir 2>/dev/null
end

# Emit `exclude` with any generated block removed. Fails on malformed markers
# so an ambiguous file is never silently rewritten (and manual rules lost).
function gh:strip-block --argument-names exclude
    set -l in_block false
    set -l seen_block false
    while read -l line
        if test "$line" = "$BLOCK_BEGIN"
            if test "$seen_block" = true
                echo "gitignore-hashes: duplicate generated block in $exclude" >&2
                return 1
            end
            set seen_block true
            set in_block true
            continue
        end
        if test "$line" = "$BLOCK_END"
            if test "$in_block" != true
                echo "gitignore-hashes: stray end marker in $exclude" >&2
                return 1
            end
            set in_block false
            continue
        end
        if test "$in_block" != true
            echo $line
        end
    end < $exclude
    if test "$in_block" = true
        echo "gitignore-hashes: unterminated generated block in $exclude" >&2
        return 1
    end
    return 0
end

# Lock + write-to-temp + mv is what makes refresh safe under concurrency:
# readers never see a half-written file, and competing refreshes serialize.
function gh:write-exclude --argument-names exclude ignorefile
    # A repo initialized from a minimal template may not have .git/info yet.
    mkdir -p (path dirname $exclude)
    or gh:die "cannot create directory for $exclude"

    set -l lockdir (gh:lock-acquire $exclude)
    or return 1

    set -l dir (path dirname $exclude)
    set -l tmp (mktemp "$dir/.gitignore-hashes.XXXXXX")
    if test -z "$tmp"
        gh:lock-release $lockdir
        gh:die 'mktemp failed'
    end

    # Strip any previous block, then append a fresh one.
    set -l ok true
    if test -f $exclude
        if not gh:strip-block $exclude > $tmp
            set ok false
        end
    end

    if test "$ok" = true
        echo $BLOCK_BEGIN >> $tmp
        while read -l ignoreline
            echo $ignoreline >> $tmp
        end < $ignorefile
        echo $BLOCK_END >> $tmp
        mv -f $tmp $exclude
    else
        rm -f $tmp
    end
    gh:lock-release $lockdir
    test "$ok" = true
end

# Atomically rewrite the manifest, dropping paths in GH_DROP_PATHS and appending
# lines from GH_APPEND_LINES. Raw lines are preserved so comments, inline
# comments, and the user's ordering survive. The caller must have validated the
# existing manifest with gh:parse-manifest first.
function gh:manifest-rewrite --argument-names manifest
    set -l dir (path dirname $manifest)
    mkdir -p $dir
    or gh:die "cannot create directory for $manifest"

    set -l lockdir (gh:lock-acquire $manifest)
    or return 1

    set -l tmp (mktemp "$dir/.gitignore-hashes.XXXXXX")
    if test -z "$tmp"
        gh:lock-release $lockdir
        gh:die 'mktemp failed'
    end

    if test -s $manifest
        while read -l line
            set -l trimmed (string trim -- $line)
            set -l code (string replace -r -- '\s+#.*$' '' $trimmed)
            if test -z "$code"; or string match -q '#*' $code
                echo $line >> $tmp
                continue
            end
            set -l fields (string split -m 1 -- ' ' $code)
            set -l path $fields[1]
            if contains -- $path $GH_DROP_PATHS
                continue
            end
            echo $line >> $tmp
        end < $manifest
    else
        printf '# gitignore-hashes v1\n' >> $tmp
    end

    if test (count $GH_APPEND_LINES) -gt 0
        printf '%s\n' $GH_APPEND_LINES >> $tmp
    end

    mv -f $tmp $manifest
    gh:lock-release $lockdir
    return 0
end

# ---------------------------------------------------------------------------
# refresh
# ---------------------------------------------------------------------------

function gh:cmd-refresh
    set -l fail_on_drift false
    set -l drift_to_stdout false
    for arg in $argv
        switch $arg
            case '--fail-on-drift'
                set fail_on_drift true
            case '--drift-to-stdout'
                set drift_to_stdout true
            case '*'
                gh:die "unknown option for refresh: $arg"
        end
    end

    set -l root (gh:repo-root)
    set -l manifest (gh:manifest-path $root)
    # No manifest is a no-op; an *empty* manifest is not: we still rewrite the
    # exclude block so that previously approved paths stop being hidden.
    test -f $manifest; or return 0

    set -l entries (gh:parse-manifest $manifest)
    or return 1

    set -l ignorefile (mktemp)
    set -l driftlines

    # One hash check per distinct path; compare against all accepted hashes.
    set -l paths (printf '%s\n' $entries | string replace -r '\t.*$' '' | sort -u)
    for path in $paths
        test -n "$path"; or continue

        # Refuse tracked paths: the manifest is only for untracked files.
        pushd $root >/dev/null
        gh:git ls-files --error-unmatch -- $path >/dev/null 2>&1
        set -l tracked $status
        popd >/dev/null
        if test $tracked -eq 0
            gh:die "$MANIFEST_NAME lists tracked path: $path"
        end

        set -l fullpath "$root/$path"
        if not test -e $fullpath; and not test -L $fullpath
            continue
        end

        set -l actual (gh:hash-path $root $path)
        if test -z "$actual"
            gh:warn "cannot hash $path"
            continue
        end

        set -l accepted (gh:hashes-for-path $path $entries)
        if gh:hash-matches $actual $accepted
            echo $path >> $ignorefile
        else
            set -a driftlines "  $path  "(gh:hash-to-prefixed $actual)"  (approved: "(count $accepted)" hashes)"
        end
    end

    set -l exclude (gh:exclude-path)
    gh:write-exclude $exclude $ignorefile
    or return 1
    rm -f $ignorefile

    if test (count $driftlines) -gt 0
        if test "$drift_to_stdout" = true
            printf '%s\n' 'Unrecognized versions (content does not match any approved hash):' $driftlines
        else
            printf '%s\n' 'Unrecognized versions (content does not match any approved hash):' $driftlines >&2
        end
        if test "$fail_on_drift" = true
            return 2
        end
    end
    return 0
end

# ---------------------------------------------------------------------------
# add / remove / status / install-check
# ---------------------------------------------------------------------------

function gh:cmd-add
    set -l replace false
    set -l dry_run false
    set -l quiet false
    set -l args
    set -l end_opts false
    for arg in $argv
        if test "$end_opts" = true
            set -a args $arg
            continue
        end
        switch $arg
            case '--'
                set end_opts true
            case '--replace'
                set replace true
            case '--dry-run'
                set dry_run true
            case '--quiet'
                set quiet true
            case '-*'
                gh:die "unknown option for add: $arg"
            case '*'
                set -a args $arg
        end
    end
    if test (count $args) -eq 0
        gh:usage
        exit 1
    end

    set -l root (gh:repo-root)
    set -l manifest (gh:manifest-path $root)

    # Validate the existing manifest before changing anything.
    set -l entries
    if test -f $manifest
        set entries (gh:parse-manifest $manifest)
    end
    set -l manifest_paths
    if test (count $entries) -gt 0
        set manifest_paths (printf '%s\n' $entries | string replace -r '\t.*$' '' | sort -u)
    end

    set -l unique (gh:normalize-args $root $args)
    set -l errorc $GH_NORMALIZE_ERRORS

    # Expand directory arguments to visible untracked files plus manifest paths
    # already under that directory (which the generated block may hide).
    set -l expanded
    for rel in $unique
        set -l full "$root/$rel"
        if test "$rel" = '.'
            set full $root
        end
        if test -d $full; and not test -L $full
            set -l before (count $expanded)
            for p in (gh:list-visible-untracked $root $rel)
                test -n "$p"; and set -a expanded $p
            end
            for p in $manifest_paths
                set -l inside true
                if test "$rel" != '.'
                    set inside false
                    if string match -qr -- '^'(string escape --style=regex -- $rel)'/' $p
                        set inside true
                    end
                end
                if test "$inside" = true
                    set -l pf "$root/$p"
                    if test -e $pf; or test -L $pf
                        set -a expanded $p
                    end
                end
            end
            if test (count $expanded) -eq $before
                gh:error "no files matched: $rel"
                set errorc (math $errorc + 1)
            end
        else
            set -a expanded $rel
        end
    end

    # Keep first-seen order; overlapping arguments must not double-add.
    set -l paths
    for p in $expanded
        if not contains -- $p $paths
            set -a paths $p
        end
    end

    set -l drop_paths
    set -l append_lines
    set -l actions
    set -l added 0
    set -l already 0
    set -l updated 0
    set -l replaced 0

    for path in $paths
        set -l problem (gh:path-problem $path)
        if test -n "$problem"
            gh:error "$path: $problem"
            set errorc (math $errorc + 1)
            continue
        end

        set -l full "$root/$path"
        if not test -e $full; and not test -L $full
            gh:error "$path does not exist"
            set errorc (math $errorc + 1)
            continue
        end
        if gh:is-tracked $root $path
            gh:error "$path is tracked; refusing to add"
            set errorc (math $errorc + 1)
            continue
        end

        set -l hash (gh:hash-path $root $path)
        if test -z "$hash"
            gh:error "cannot hash $path"
            set errorc (math $errorc + 1)
            continue
        end
        set -l prefixed (gh:hash-to-prefixed $hash)
        set -l accepted (gh:hashes-for-path $path $entries)
        set -l matched false
        if gh:hash-matches $hash $accepted
            set matched true
        end

        # A path that already matches our own generated block is not a
        # redundant ordinary ignore. Anything else that check-ignore matches is
        # hidden by .gitignore/global excludes, so the hash entry adds nothing.
        if test "$matched" != true
            if gh:git -C $root check-ignore -q --no-index -- $path
                gh:warn "$path is already ignored by an ordinary ignore rule; the hash entry is redundant"
            end
        end

        if test "$replace" = true
            set -a drop_paths $path
            set -a append_lines "$path $prefixed"
            set replaced (math $replaced + 1)
            set -a actions "replaced: $path $prefixed (dropped "(count $accepted)")"
        else if test "$matched" = true
            set already (math $already + 1)
            set -a actions "already approved: $path $prefixed"
        else if test (count $accepted) -gt 0
            set -a append_lines "$path $prefixed"
            set updated (math $updated + 1)
            set -a actions "updated: $path $prefixed (kept "(count $accepted)")"
        else
            set -a append_lines "$path $prefixed"
            set added (math $added + 1)
            set -a actions "added: $path $prefixed"
        end
    end

    set -g GH_DROP_PATHS $drop_paths
    set -g GH_APPEND_LINES $append_lines

    if test "$dry_run" != true
        if test (count $drop_paths) -gt 0; or test (count $append_lines) -gt 0
            if not gh:manifest-rewrite $manifest
                gh:error 'could not update the manifest'
                set errorc (math $errorc + 1)
            end
        end
        gh:cmd-refresh
        set -l rrc $status
        if test $rrc -ne 0
            gh:error "refresh failed (exit $rrc)"
            set errorc (math $errorc + 1)
        end
    end

    if test "$quiet" != true
        for line in $actions
            if test "$dry_run" = true
                echo "would $line"
            else
                echo $line
            end
        end
        set -l eword error
        if test $errorc -ne 1
            set eword errors
        end
        set -l suffix ''
        if test "$dry_run" = true
            set suffix ' (dry run)'
        end
        echo "add: $added added, $already already approved, $updated updated, $replaced replaced, $errorc $eword$suffix"
    end

    if test $errorc -gt 0
        return 1
    end
    return 0
end

function gh:cmd-remove
    set -l dry_run false
    set -l quiet false
    set -l args
    set -l end_opts false
    for arg in $argv
        if test "$end_opts" = true
            set -a args $arg
            continue
        end
        switch $arg
            case '--'
                set end_opts true
            case '--dry-run'
                set dry_run true
            case '--quiet'
                set quiet true
            case '-*'
                gh:die "unknown option for remove: $arg"
            case '*'
                set -a args $arg
        end
    end
    if test (count $args) -eq 0
        gh:usage
        exit 1
    end

    set -l root (gh:repo-root)
    set -l manifest (gh:manifest-path $root)
    test -f $manifest; or gh:die "no manifest at $manifest"
    set -l entries (gh:parse-manifest $manifest)
    or return 1

    set -l unique (gh:normalize-args $root $args)
    set -l errorc $GH_NORMALIZE_ERRORS

    set -l drop_paths
    set -l actions
    set -l removed 0
    set -l missing 0

    for path in $unique
        set -l problem (gh:path-problem $path)
        if test -n "$problem"
            gh:error "$path: $problem"
            set errorc (math $errorc + 1)
            continue
        end
        set -l full "$root/$path"
        set -l is_dir false
        if test -d $full; and not test -L $full
            set is_dir true
        end
        if test "$path" = '.'; or test "$is_dir" = true
            gh:error "$path: directory arguments are not supported; pass files"
            set errorc (math $errorc + 1)
            continue
        end

        set -l accepted (gh:hashes-for-path $path $entries)
        if test (count $accepted) -eq 0
            gh:warn "not in manifest: $path"
            set missing (math $missing + 1)
            continue
        end

        set -a drop_paths $path
        set removed (math $removed + 1)
        set -a actions "removed: $path ("(count $accepted)" hashes)"
    end

    set -g GH_DROP_PATHS $drop_paths
    set -g GH_APPEND_LINES

    if test "$dry_run" != true
        if test (count $drop_paths) -gt 0
            if not gh:manifest-rewrite $manifest
                gh:error 'could not update the manifest'
                set errorc (math $errorc + 1)
            end
        end
        gh:cmd-refresh
        set -l rrc $status
        if test $rrc -ne 0
            gh:error "refresh failed (exit $rrc)"
            set errorc (math $errorc + 1)
        end
    end

    if test "$quiet" != true
        for line in $actions
            if test "$dry_run" = true
                echo "would $line"
            else
                echo $line
            end
        end
        set -l eword error
        if test $errorc -ne 1
            set eword errors
        end
        set -l suffix ''
        if test "$dry_run" = true
            set suffix ' (dry run)'
        end
        echo "remove: $removed paths removed, $missing not in manifest, $errorc $eword$suffix"
    end

    if test $errorc -gt 0
        return 1
    end
    return 0
end

function gh:cmd-status
    set -l root (gh:repo-root)
    set -l manifest (gh:manifest-path $root)
    test -f $manifest; or gh:die "no manifest at $manifest"
    set -l entries (gh:parse-manifest $manifest)
    or return 1
    set -l paths (printf '%s\n' $entries | string replace -r '\t.*$' '' | sort -u)
    echo "manifest: $manifest"
    for path in $paths
        test -n "$path"; or continue
        set -l fullpath "$root/$path"
        set -l accepted (gh:hashes-for-path $path $entries)
        if not test -e $fullpath; and not test -L $fullpath
            echo "$path: missing (approved: "(count $accepted)" hashes)"
            continue
        end
        set -l hash (gh:hash-path $root $path)
        set -l prefixed (gh:hash-to-prefixed $hash)
        set -l state DRIFT
        if gh:hash-matches $hash $accepted
            set state MATCH
        end
        echo "$path: $state $prefixed (approved: "(count $accepted)" hashes)"
    end
end

function gh:cmd-install-check
    set -l ok true
    if not functions -q git
        gh:warn 'fish git wrapper is not loaded (run install.fish and restart fish)'
        set ok false
    end
    if not functions -q git-hashes-add
        gh:warn 'git-hashes-add function is not loaded'
        set ok false
    end
    if not functions -q git-hashes-remove
        gh:warn 'git-hashes-remove function is not loaded'
        set ok false
    end
    set -l template (gh:git config --global --get init.templateDir 2>/dev/null)
    if test -z "$template"
        gh:warn 'global init.templateDir is not configured'
        set ok false
    else if not test -x "$template/hooks/pre-commit"
        gh:warn "no pre-commit hook installed in template $template/hooks"
        set ok false
    end
    if test "$ok" = true
        echo 'gitignore-hashes: installation looks healthy'
    end
    return 0
end

# ---------------------------------------------------------------------------
# dispatch
# ---------------------------------------------------------------------------

set -l subcommand $argv[1]
set -l rest $argv[2..-1]

switch $subcommand
    case refresh
        gh:cmd-refresh $rest
    case add
        gh:cmd-add $rest
    case remove
        gh:cmd-remove $rest
    case pin
        echo "gitignore-hashes: 'pin' was renamed to 'add'" >&2
        gh:usage
        exit 1
    case unpin
        echo "gitignore-hashes: 'unpin' was renamed to 'remove'" >&2
        gh:usage
        exit 1
    case status
        gh:cmd-status $rest
    case install-check
        gh:cmd-install-check $rest
    case '' help -h --help
        gh:usage
    case '*'
        echo "gitignore-hashes: unknown subcommand: $subcommand" >&2
        gh:usage
        exit 1
end
