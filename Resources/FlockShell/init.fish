if test "$PATH[1]" != "$FLOCK_BIN"
    set -gx PATH "$FLOCK_BIN" $PATH
end
for agent in (string split ' ' -- "$FLOCK_AGENTS")
    if functions -q $agent
        functions -c $agent __flock_original_$agent
    end
    function $agent --inherit-variable agent
        if not set -q argv[1]; and test "$(status current-commandline | string trim)" = "$agent"
            "$FLOCK_BIN/flock" $agent
        else if functions -q __flock_original_$agent
            __flock_original_$agent $argv
        else
            command $agent $argv
        end
    end
end
set -e FLOCK_AGENTS
