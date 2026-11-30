#!/usr/bin/env fish
#
# Global installer for gitignore-hashes.
#
#   fish install.fish [--force] [--install-hooks-here]
#
# --force                 overwrite existing installed files
# --install-hooks-here    also install hooks into the current repo's .git/hooks
#
# Installs:
#   engine  -> ~/.local/share/gitignore-hashes/bin/gitignore-hashes.fish
#   symlink -> ~/.local/bin/gitignore-hashes -> engine
#   fish fn -> ~/.config/fish/functions/{git,git-hashes-add,git-hashes-remove,
#              git-hashes-refresh,git-hashes-status,gh:engine-path,gh:run-engine}.fish
#   hooks   -> <global git template dir>/hooks/{pre-commit,post-checkout,
#              post-merge,post-rewrite,_refresh.fish}
#
# It never sets core.hooksPath globally (that would clobber other hooks).

set -l force false
set -l hooks_here false
set -l src (path dirname (status filename))
for arg in $argv
    switch $arg
        case --force
            set force true
        case --install-hooks-here
            set hooks_here true
        case '*'
            echo "install: unknown option: $arg" >&2
            exit 1
    end
end

function gh:install-copy --argument-names from to label force
    if test -e $to; and test "$force" != true
        echo "install: $label already exists at $to (use --force to overwrite)" >&2
        return 1
    end
    mkdir -p (path dirname $to)
    cp $from $to
    chmod +x $to
    echo "installed $label -> $to"
end

# Create a symlink at $to pointing at $from. An existing symlink to the same
# target is left alone; anything else requires --force, matching install-copy.
function gh:install-link --argument-names from to label force
    if test -L $to
        if test (path resolve $to) = (path resolve $from)
            echo "$label already installed at $to"
            return 0
        end
    end
    if test -e $to; or test -L $to
        if test "$force" != true
            echo "install: $label already exists at $to (use --force to overwrite)" >&2
            return 1
        end
        rm -f $to
    end
    mkdir -p (path dirname $to)
    ln -s $from $to
    echo "installed $label -> $to"
end

# 1. Engine
set -l engine_dst "$HOME/.local/share/gitignore-hashes/bin/gitignore-hashes.fish"
gh:install-copy "$src/bin/gitignore-hashes.fish" "$engine_dst" 'engine' $force
or exit 1

# 1b. Convenience symlink on PATH.
set -l bin_link "$HOME/.local/bin/gitignore-hashes"
gh:install-link "$engine_dst" "$bin_link" 'symlink' $force
or exit 1

# 2. Fish functions (including the shared resolver and runner).
set -l fndir "$HOME/.config/fish/functions"
mkdir -p $fndir
for name in git git-hashes-add git-hashes-remove git-hashes-refresh git-hashes-status \
        'gh:engine-path' 'gh:run-engine'
    gh:install-copy "$src/fish/functions/$name.fish" "$fndir/$name.fish" "function $name" $force
    or exit 1
end

# 3. Hooks into the global template dir.
set -l templatedir (command git config --global --get init.templateDir 2>/dev/null)
if test -z "$templatedir"
    set templatedir "$HOME/.git-template"
    command git config --global init.templateDir "$templatedir"
    echo "configured global init.templateDir = $templatedir"
end
set -l hookdir "$templatedir/hooks"
mkdir -p $hookdir
gh:install-copy "$src/templates/hooks/_refresh.fish" "$hookdir/_refresh.fish" 'hook _refresh.fish' $force
or exit 1
for hook in post-checkout post-merge post-rewrite
    gh:install-copy "$src/templates/hooks/$hook" "$hookdir/$hook" "hook $hook" $force
    or exit 1
end

# pre-commit may already exist in the template: chain rather than replace.
# Append the guard's path rather than sourcing it: an existing hook may be
# written in another shell, and invoking the path works in any of them.
# Keep a .bak so uninstall.fish can restore the original hook exactly.
set -l pc "$hookdir/pre-commit"
if test -e $pc; and test "$force" != true
    # If it is not already ours, append a call to our guard.
    if not grep -q 'gitignore-hashes' $pc
        cp $pc "$pc.bak"
        echo '' >> $pc
        echo "$src/templates/hooks/pre-commit" >> $pc
        echo "chained pre-commit guard after existing hook (backup: $pc.bak)"
    end
else
    gh:install-copy "$src/templates/hooks/pre-commit" $pc 'hook pre-commit' $force
    or exit 1
end

# 4. Optional: install hooks into current repo, chaining existing ones.
# The global template only affects repos created *after* it is configured,
# so already-existing repos need their hooks copied in explicitly.
if test "$hooks_here" = true
    set -l repo (command git rev-parse --git-dir 2>/dev/null)
    if test -z "$repo"
        echo "install: --install-hooks-here requires being inside a git repo" >&2
    else
        set -l repo_hooks "$repo/hooks"
        mkdir -p $repo_hooks
        for hook in post-checkout post-merge post-rewrite
            # Best effort: a repo hook we cannot overwrite must not abort the
            # rest of the installation.
            gh:install-copy "$src/templates/hooks/$hook" "$repo_hooks/$hook" "repo hook $hook" $force
            or true
        end
        set -l rpc "$repo_hooks/pre-commit"
        if test -e $rpc; and not grep -q 'gitignore-hashes' $rpc
            cp $rpc "$rpc.bak"
            echo '' >> $rpc
            echo "$pc" >> $rpc
            echo "chained repo pre-commit guard (backup: $rpc.bak)"
        else if not test -e $rpc
            gh:install-copy "$pc" $rpc 'repo hook pre-commit' $force
        end
    end
end

echo "install complete. Restart fish (or run: source $fndir/git.fish) and run 'gitignore-hashes install-check'."
