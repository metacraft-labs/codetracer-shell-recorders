#!/usr/bin/env zsh
# Under ERR_EXIT, a failing command ends the script (status 1) and a failing
# command of its EXIT action ends the shell again, with its own status (4).
setopt errexit
trap 'echo "bye $?"; (exit 4); echo "not reached"' EXIT
false
echo "not reached"
