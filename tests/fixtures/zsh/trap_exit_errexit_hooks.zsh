#!/usr/bin/env zsh
# Under ERR_EXIT, an EXIT action that calls `exit` in its own list runs the
# zshexit hooks (with that status, 16); one that does not would not.
setopt errexit
hook() { echo "hook $?"; }
zshexit_functions+=(hook)
trap 'echo "tr $?"; exit 16' EXIT
false
