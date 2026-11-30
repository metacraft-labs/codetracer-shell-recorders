#!/usr/bin/env zsh
# zsh runs the EXIT trap first, then a `zshexit` function, then the hooks
# of `zshexit_functions`, each with the exit status.
zshexit() { echo "zx $?"; }
hook() { echo "hook $?"; }
zshexit_functions+=(hook)
trap 'echo "tr $?"' EXIT
exit 3
