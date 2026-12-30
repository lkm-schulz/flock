#!/bin/sh
# Use the login shell and environment of herdr-core.
export FLOCK_BIN="$1"
export PATH="$FLOCK_BIN:$PATH"
shift
export FLOCK_AGENTS="$*"
shell="${SHELL:-/bin/zsh}"
case "${shell##*/}" in
    fish) exec "$shell" -l -C 'source "$FLOCK_BIN/../FlockShell/init.fish"' ;;
    bash) exec "$shell" --rcfile "$FLOCK_BIN/../FlockShell/bashrc" ;;
    zsh)
        if [ "${ZDOTDIR+x}" ]; then export FLOCK_ZDOTDIR="$ZDOTDIR"; fi
        export ZDOTDIR="$FLOCK_BIN/../FlockShell"
        exec "$shell" -l ;;
    *) exec "$shell" -l ;;
esac
