#!/usr/bin/env fish
# Shared body for post-checkout / post-merge / post-rewrite. Refreshes
# content-based ignores when the manifest may have changed. Sourced by the
# thin hook wrappers that live beside this file.
# Resolve the engine directly instead of via gh:engine-path: the hooks are
# installed independently of the fish functions, so those functions may not
# be present at all.
set -l root (command git rev-parse --show-toplevel 2>/dev/null)
if test -z "$root"; or not test -f "$root/.gitignore-hashes"
    exit 0
end
set -l engine $GITIGNORE_HASHES_ENGINE
test -n "$engine"; or set engine "$HOME/.local/share/gitignore-hashes/bin/gitignore-hashes.fish"
if test -x "$engine"
    $engine refresh
end
# Explicit success: this file is sourced, and a nonzero status here would be
# reported by git as a hook failure.
exit 0
