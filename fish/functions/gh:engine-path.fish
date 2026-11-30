# Resolve the gitignore-hashes engine path. This is the single source of truth;
# git.fish, the shims, and the installer all defer to it.
#
# Resolution order:
#   1. $GITIGNORE_HASHES_ENGINE (development / testing override)
#   2. the installed location under ~/.local/share
#   3. the engine relative to this file (repo checkout: fish/functions -> bin)
function gh:engine-path
    if set -q GITIGNORE_HASHES_ENGINE
        echo $GITIGNORE_HASHES_ENGINE
        return
    end
    set -l installed "$HOME/.local/share/gitignore-hashes/bin/gitignore-hashes.fish"
    if test -x "$installed"
        echo $installed
        return
    end
    set -l self (status filename)
    if test -n "$self"
        set -l candidate (path resolve (path dirname $self)/../../bin/gitignore-hashes.fish 2>/dev/null)
        if test -x "$candidate"
            echo $candidate
        end
    end
end
