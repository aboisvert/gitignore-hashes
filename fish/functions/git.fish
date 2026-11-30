# Fish wrapper for git that refreshes content-based ignores before the
# commands whose behaviour depends on them: status, add, commit.
# All other subcommands pass straight through to the real git.
#
# Escape hatches: `command git ...`, `/usr/bin/git ...`, or setting
# GITIGNORE_HASHES_NO_WRAPPER=1 bypasses this wrapper entirely.

# Make sure the shared engine resolver is available, even when this file is
# sourced directly from a checkout rather than autoloaded from an install.
if not functions -q gh:engine-path
    set -l _gh_self (status filename)
    if test -n "$_gh_self"
        source (path dirname $_gh_self)/gh:engine-path.fish
    end
end

function git
    if set -q GITIGNORE_HASHES_NO_WRAPPER
        command git $argv
        return $status
    end

    set -l subcommand $argv[1]
    set -l refresh_needed false

    switch $subcommand
        case status st add commit
            set refresh_needed true
    end

    if test "$refresh_needed" = true
        # Only refresh when we are inside a repo that actually uses us.
        set -l manifest (command git rev-parse --show-toplevel 2>/dev/null)
        if test -n "$manifest"; and test -f "$manifest/.gitignore-hashes"
            set -l engine (gh:engine-path)
            if test -n "$engine"; and test -x "$engine"
                # Refresh output (drift) goes to stderr; always continue, even
                # if the engine reports an error, so git itself still runs.
                $engine refresh
            end
        end
    end

    command git $argv
end
