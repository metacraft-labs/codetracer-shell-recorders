#!/usr/bin/env zsh
# Under KSH_ARRAYS, the EXIT action still runs from the recorder's hook:
# an `exit` in a function it calls sets the status (6), and the action goes
# on after the function.
setopt ksharrays
f() { exit 6; }
trap 'echo bye; f; echo "after $?"' EXIT
echo hi
