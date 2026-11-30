# Forward to the engine's `unpin` subcommand (remove all hashes for a path).
function git-unpin
    gh:run-engine unpin $argv
end
