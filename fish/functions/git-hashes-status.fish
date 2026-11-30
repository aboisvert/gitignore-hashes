function git-hashes-status
    set -l engine (gh:engine-path)
    if test -z "$engine"; or not test -x "$engine"
        echo "git-hashes-status: engine not found; run install.fish" >&2
        return 1
    end
    $engine status $argv
end
