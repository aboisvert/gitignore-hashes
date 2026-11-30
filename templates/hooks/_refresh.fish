#!/usr/bin/env fish
# Shared body for post-checkout / post-merge / post-rewrite. Refreshes
# content-based ignores when the manifest may have changed. Sourced by the
# thin hook wrappers that live beside this file.
set -l root (command git rev-parse --show-toplevel 2>/dev/null)
if test -z "$root"; or not test -f "$root/.gitignore-hashes"
    exit 0
end
set -l engine $GITIGNORE_HASHES_ENGINE
test -n "$engine"; or set engine "$HOME/.local/share/gitignore-hashes/bin/gitignore-hashes.fish"
if test -x "$engine"
    $engine refresh
end
exit 0
