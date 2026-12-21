# Parse the fallback before adding the alias so existing aliases and functions still handle arguments.
__flock_install() {
    local name
    for name in "$@"; do
        case "$name" in ''|*[!a-zA-Z0-9_-]*) continue ;; esac
        eval 'function __flock_'"$name"' {
            if [[ $# == 0 && -t 0 && -t 1 && -t 2 ]] &&
               [[ ${ZSH_EVAL_CONTEXT-} == toplevel:shfunc || ( -n ${BASH_VERSION-} && ${#FUNCNAME[@]} == 1 ) ]]; then
                "$FLOCK_BIN/flock" '"$name"'
            else
                '"$name"' "$@"
            fi
        }'
        alias "$name=__flock_$name"
    done
}
if [[ $PATH != "$FLOCK_BIN:"* ]]; then export PATH="$FLOCK_BIN:$PATH"; fi
if [[ -n ${ZSH_VERSION-} ]]; then
    __flock_install ${=FLOCK_AGENTS}
else
    __flock_install $FLOCK_AGENTS
fi
unset -f __flock_install
unset FLOCK_AGENTS
