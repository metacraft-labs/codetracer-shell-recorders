#!/usr/bin/env zsh
# No EXIT action. The script exits 2, and its zshexit hook `h1` then calls
# `exit 6`, which sets the status the process exits with: the EXIT event
# must say 6. The `exit` ends that hook only: `h2` still runs, with the
# same `$?` as `h1`.
h1() { echo "h1 $?"; exit 6; echo "not reached"; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
exit 2
