#!/usr/bin/env fish
#
# Uninstall exactly the files installed by install.fish.
# Restores template pre-commit from its .bak if one was made.

set -l src (path dirname (status filename))
set -l fndir "$HOME/.config/fish/functions"
set -l engine_dst "$HOME/.local/share/gitignore-hashes/bin/gitignore-hashes.fish"
set -l bin_link "$HOME/.local/bin/gitignore-hashes"

# Keep the legacy pin/unpin names in this list so an upgrade from an older
# install removes the functions that no longer exist.
for name in git git-hashes-add git-hashes-remove git-hashes-refresh git-hashes-status \
        'gh:engine-path' 'gh:run-engine' git-pin git-unpin
    if test -e "$fndir/$name.fish"
        rm -f "$fndir/$name.fish"
        echo "removed $fndir/$name.fish"
    end
end
# Only remove the PATH symlink if it still points at our engine; leave any
# unrelated file/symlink the user placed there alone.
if test -L "$bin_link"; and test (path resolve "$bin_link") = (path resolve "$engine_dst")
    rm -f "$bin_link"
    echo "removed $bin_link"
end
if test -e "$engine_dst"
    rm -f "$engine_dst"
    echo "removed $engine_dst"
end
# Best effort: leave directories in place if the user put other files there.
rmdir "$HOME/.local/share/gitignore-hashes/bin" "$HOME/.local/share/gitignore-hashes" 2>/dev/null

# The global init.templateDir setting is intentionally left alone: it may have
# existed before installation or be shared with other tooling. Only our files
# in its hooks/ directory are removed.
set -l templatedir (command git config --global --get init.templateDir 2>/dev/null)
if test -n "$templatedir"; and test -d "$templatedir/hooks"
    for hook in post-checkout post-merge post-rewrite _refresh.fish
        rm -f "$templatedir/hooks/$hook"
    end
    set -l pc "$templatedir/hooks/pre-commit"
    if test -f "$pc.bak"
        mv -f "$pc.bak" $pc
        echo "restored $pc from backup"
    else if test -f $pc
        rm -f $pc
    end
    echo "removed hooks from $templatedir/hooks"
end

# Repo-local hooks installed with --install-hooks-here are deliberately left
# in place: we cannot tell them apart from hooks the user manages themselves.
echo "uninstall complete. Restart fish to drop loaded functions."
