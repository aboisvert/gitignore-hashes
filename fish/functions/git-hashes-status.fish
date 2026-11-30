# Forward to the engine's read-only `status` subcommand.
function git-hashes-status
    gh:run-engine status $argv
end
