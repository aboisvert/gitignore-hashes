function git-hashes-refresh
    set -l engine (gh:engine-path)
    if test -z "$engine"; or not test -x "$engine"
        echo "git-hashes-refresh: engine not found; run install.fish" >&2
        return 1
    end
    $engine refresh $argv
end
