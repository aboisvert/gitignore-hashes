function git-pin
    set -l engine (gh:engine-path)
    if test -z "$engine"; or not test -x "$engine"
        echo "git-pin: engine not found; run install.fish" >&2
        return 1
    end
    $engine pin $argv
end
