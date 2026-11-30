# Forward to the engine's `remove` subcommand (drop all hashes for paths).
function git-hashes-remove
    gh:run-engine remove $argv
end
