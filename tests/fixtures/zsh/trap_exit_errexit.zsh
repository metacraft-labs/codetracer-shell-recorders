#!/usr/bin/env zsh
# Under ERR_EXIT, a failing command ends the script, its EXIT action runs
# with that status (1) and calls `exit 9`: the process exits 9.
setopt errexit
trap 'echo "bye $?"; exit 9' EXIT
echo hi
false
echo "not reached"
