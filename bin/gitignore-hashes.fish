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
#   pin <path>          append the current hash of <path> to the manifest
#   unpin <path>        remove all entries for <path> from the manifest
#   status              show manifest entries vs on-disk state (read-only)
#   install-check       verify that hooks/functions are installed (advisory)

set -l PROGRAM (status filename)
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

# Run a git command that is definitely the real git, never the fish wrapper.
function gh:git
    command git $argv
end

function gh:usage
    echo "usage: gitignore-hashes refresh [--fail-on-drift] [--drift-to-stdout]"
    echo "       gitignore-hashes pin <path> [--dry-run]"
    echo "       gitignore-hashes unpin <path>"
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

# Convert a git blob SHA-256 to our prefixed form. Git's object format may be
# sha1 or sha256; we validate in the manifest parser and store whatever prefix
# the repo uses, but our documented format is sha256.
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

# ---------------------------------------------------------------------------
# manifest parsing
# ---------------------------------------------------------------------------

# Output format: lines of "path<TAB>hash" for every manifest entry.
function gh:parse-manifest --argument-names manifest
    test -f $manifest; or return 0

    set -l seen_header false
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

        # Path validation.
        if string match -q -- '/*' $path
            gh:die "$manifest:$lineno: absolute path not allowed: $path"
        end
        if string match -q -- '*..*' $path
            gh:die "$manifest:$lineno: path may not contain '..': $path"
        end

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

        echo "$path$TAB$hashspec"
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

function gh:write-exclude --argument-names exclude ignorefile
    # A repo initialized from a minimal template may not have .git/info yet.
    mkdir -p (path dirname $exclude)
    or gh:die "cannot create directory for $exclude"

    set -l lockdir (gh:lock-acquire $exclude)
    or return 1

    # Build the new content in a temp file in the same directory, then mv.
    set -l dir (path dirname $exclude)
    set -l tmp (mktemp "$dir/.gitignore-hashes.XXXXXX")
    if test -z "$tmp"
        gh:lock-release $lockdir
        gh:die 'mktemp failed'
    end

    set -l status_code 0

    if test -f $exclude
        set -l in_block false
        set -l found_begin false
        set -l found_end false
        while read -l line
            if test "$line" = "$BLOCK_BEGIN"
                if test "$in_block" = true
                    echo "gitignore-hashes: duplicate generated block in $exclude" >&2
                    set status_code 1
                    break
                end
                set in_block true
                set found_begin true
                echo $line >> $tmp
                # Replace block contents with the new ignore list.
                while read -l ignoreline
                    echo $ignoreline >> $tmp
                end < $ignorefile
                continue
            end
            if test "$line" = "$BLOCK_END"
                if test "$in_block" != true
                    echo "gitignore-hashes: stray end marker in $exclude" >&2
                    set status_code 1
                    break
                end
                set in_block false
                set found_end true
                echo $line >> $tmp
                continue
            end
            if test "$in_block" != true
                echo $line >> $tmp
            end
        end < $exclude

        if test $status_code -eq 0
            if test "$found_begin" != true; and test "$found_end" != true
                # No block at all: append one.
                echo '' >> $tmp
                echo $BLOCK_BEGIN >> $tmp
                while read -l ignoreline
                    echo $ignoreline >> $tmp
                end < $ignorefile
                echo $BLOCK_END >> $tmp
            else if test "$found_begin" != "$found_end"
                echo "gitignore-hashes: mismatched generated block markers in $exclude" >&2
                set status_code 1
            end
        end
    else
        echo $BLOCK_BEGIN >> $tmp
        while read -l ignoreline
            echo $ignoreline >> $tmp
        end < $ignorefile
        echo $BLOCK_END >> $tmp
    end

    if test $status_code -eq 0
        mv -f $tmp $exclude
    else
        rm -f $tmp
    end
    gh:lock-release $lockdir
    return $status_code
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
    test -f $manifest; or return 0

    set -l entries (gh:parse-manifest $manifest)
    or return 1

    set -l ignorefile (mktemp)
    set -l driftfile (mktemp)
    set -l driftcount 0

    # Group hashes by path using a simple associative list: path<TAB>hash.
    # For every distinct path, hash the file and compare against all accepted.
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
        set -l prefixed (gh:hash-to-prefixed $actual)

        set -l accepted (printf '%s\n' $entries | string match -r "^"(string escape --style=regex -- $path)"\t.*" | string replace -r '^[^\t]*\t' '')
        set -l matched false
        for hashspec in $accepted
            set -l parts (string split -m 1 -- ':' $hashspec)
            if test (count $parts) -eq 2; and test "$parts[2]" = "$actual"
                set matched true
                break
            end
        end

        if test "$matched" = true
            echo $path >> $ignorefile
        else
            set driftcount (math $driftcount + 1)
            echo "$path$TAB$prefixed$TAB(approved: "(count $accepted)" hashes)" >> $driftfile
        end
    end

    set -l exclude (gh:exclude-path)
    gh:write-exclude $exclude $ignorefile
    or return 1
    rm -f $ignorefile

    if test $driftcount -gt 0
        set -l report "Unrecognized versions (content does not match any approved hash):"
        while read -l path hashspec note
            set report "$report\n  $path  $hashspec  $note"
        end < $driftfile
        if test "$drift_to_stdout" = true
            echo -e $report
        else
            echo -e $report >&2
        end
        if test "$fail_on_drift" = true
            rm -f $driftfile
            exit 2
        end
    end
    rm -f $driftfile
    return 0
end

# ---------------------------------------------------------------------------
# pin / unpin / status / install-check
# ---------------------------------------------------------------------------

function gh:cmd-pin
    set -l path
    set -l dry_run false
    for arg in $argv
        switch $arg
            case '--dry-run'
                set dry_run true
            case '-*'
                gh:die "unknown option for pin: $arg"
            case '*'
                if test -z "$path"
                    set path $arg
                else
                    gh:die 'pin accepts exactly one path'
                end
        end
    end
    test -n "$path"; or begin gh:usage; exit 1; end

    set -l root (gh:repo-root)
    set -l manifest (gh:manifest-path $root)
    set -l fullpath "$root/$path"

    # Refuse tracked paths.
    pushd $root >/dev/null
    gh:git ls-files --error-unmatch -- $path >/dev/null 2>&1
    set -l tracked $status
    popd >/dev/null
    if test $tracked -eq 0
        gh:die "$path is tracked; refusing to pin"
    end
    if not test -e $fullpath; and not test -L $fullpath
        gh:die "$path does not exist"
    end

    set -l hash (gh:hash-path $root $path)
    or gh:die "cannot hash $path"
    set -l prefixed (gh:hash-to-prefixed $hash)

    # Avoid duplicate entries.
    if test -f $manifest
        if gh:parse-manifest $manifest | string match -r "^"(string escape --style=regex -- $path)"\t.*" | string replace -r '^[^\t]*\t' '' | string match -q -- $prefixed
            echo "already pinned: $path $prefixed"
            return 0
        end
    end

    if test "$dry_run" = true
        echo "would pin: $path $prefixed"
        return 0
    end

    if not test -f $manifest
        echo '# gitignore-hashes v1' > $manifest
    end
    echo "$path $prefixed" >> $manifest
    echo "pinned: $path $prefixed"
    gh:cmd-refresh
end

function gh:cmd-unpin
    set -l path $argv[1]
    test -n "$path"; or begin gh:usage; exit 1; end
    set -l root (gh:repo-root)
    set -l manifest (gh:manifest-path $root)
    test -f $manifest; or gh:die "no manifest at $manifest"

    set -l tmp (mktemp)
    set -l removed 0
    while read -l line
        set -l trimmed (string trim -- $line)
        set -l fields (string split -m 1 -- ' ' $trimmed)
        if test (count $fields) -ge 1; and test "$fields[1]" = "$path"
            set removed (math $removed + 1)
            continue
        end
        echo $line >> $tmp
    end < $manifest
    mv -f $tmp $manifest
    echo "unpinned $removed hash(es) for $path"
    gh:cmd-refresh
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
        set -l accepted (printf '%s\n' $entries | string match -r "^"(string escape --style=regex -- $path)"\t.*" | string replace -r '^[^\t]*\t' '')
        if not test -e $fullpath; and not test -L $fullpath
            echo "$path: missing (approved: "(count $accepted)" hashes)"
            continue
        end
        set -l hash (gh:hash-path $root $path)
        set -l prefixed (gh:hash-to-prefixed $hash)
        set -l state DRIFT
        for hashspec in $accepted
            set -l parts (string split -m 1 -- ':' $hashspec)
            if test (count $parts) -eq 2; and test "$parts[2]" = "$hash"
                set state MATCH
                break
            end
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
    if not functions -q git-pin
        gh:warn 'git-pin function is not loaded'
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
    case pin
        gh:cmd-pin $rest
    case unpin
        gh:cmd-unpin $rest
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
