#!/usr/bin/env zsh
# Under NO_UNSET, an unset parameter in the EXIT action is an error that
# ends the action, with zsh's message naming the script's file and the line
# the exit began at; the status stays 3.
setopt nounset
trap 'echo a; echo $undefined_var; echo b' EXIT
exit 3
