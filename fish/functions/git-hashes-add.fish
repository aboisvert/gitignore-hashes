# Forward to the engine's `add` subcommand (approve the current hash of paths).
function git-hashes-add
    gh:run-engine add $argv
end
