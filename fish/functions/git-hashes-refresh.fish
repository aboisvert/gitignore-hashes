# Forward to the engine's `refresh` subcommand (regenerate the exclude block).
function git-hashes-refresh
    gh:run-engine refresh $argv
end
