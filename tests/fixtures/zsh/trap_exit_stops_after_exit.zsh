#!/usr/bin/env zsh
# An `exit` in the EXIT action ends the action there, also from inside a
# loop and an `eval`: nothing after it runs, and the first `exit` decides
# the status (6). The action's `trap` lists the action itself.
trap 'trap; for i in 1 2; do echo "i $i"; eval "exit 6"; echo "not reached"; done; exit 9' EXIT
echo hi
