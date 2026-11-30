#!/usr/bin/env zsh
# An error that does not end the shell (a bad substitution flag) ends the
# EXIT action; the status stays 2, and the hooks run with `$?` at 1.
hook() { echo "hook $?"; }
zshexit_functions+=(hook)
trap 'echo a; echo ${(Z)x}; echo "not reached"' EXIT
exit 2
