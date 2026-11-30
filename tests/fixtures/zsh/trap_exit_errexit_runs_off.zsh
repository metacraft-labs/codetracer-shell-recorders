#!/usr/bin/env zsh
# Under ERR_EXIT, a failing command ends the script with status 1; its EXIT
# action runs with that status and, since an `exit` in a function the action
# calls sets the status (5) and the action goes on after it, runs off its
# end, and the process exits 5.
setopt errexit
f() { exit 5; }
trap 'echo "bye $?"; f; echo "after f $?"' EXIT
false
echo "not reached"
