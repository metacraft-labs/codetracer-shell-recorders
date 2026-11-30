#!/usr/bin/env zsh
# An `exit` in a hook of `zshexit_functions` sets the status (9) and ends
# that hook only: the hooks after it still run, all with the same `$?`.
h1() { echo "h1 $?"; exit 9; echo "not reached"; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
trap 'echo "t $?"' EXIT
exit 2
