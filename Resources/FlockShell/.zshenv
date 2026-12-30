# Restore ZDOTDIR before the user's startup files and install functions after .zlogin.
if (( ${+FLOCK_ZDOTDIR} )); then
    export ZDOTDIR="$FLOCK_ZDOTDIR"
    unset FLOCK_ZDOTDIR
else
    unset ZDOTDIR
fi
if [[ -r ${ZDOTDIR-$HOME}/.zshenv ]]; then source "${ZDOTDIR-$HOME}/.zshenv"; fi
__flock_init() {
    precmd_functions=(${precmd_functions:#__flock_init})
    source "$FLOCK_BIN/../FlockShell/agents.sh"
    unfunction __flock_init
}
typeset -ga precmd_functions
precmd_functions+=(__flock_init)
