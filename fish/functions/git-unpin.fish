function git-unpin
    set -l engine (gh:engine-path)
    if test -z "$engine"; or not test -x "$engine"
        echo "git-unpin: engine not found; run install.fish" >&2
        return 1
    end
    $engine unpin $argv
end
