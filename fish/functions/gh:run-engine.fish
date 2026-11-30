# Shared body for the git-pin / git-unpin / git-hashes-* shims.
# Usage: gh:run-engine <subcommand> [args...]
function gh:run-engine --argument-names sub
    if not functions -q gh:engine-path
        set -l self (status filename)
        test -n "$self"; and source (path dirname $self)/gh:engine-path.fish
    end
    set -l engine (gh:engine-path)
    if test -z "$engine"; or not test -x "$engine"
        echo "gitignore-hashes: engine not found; run install.fish" >&2
        return 1
    end
    $engine $sub $argv[2..-1]
end
