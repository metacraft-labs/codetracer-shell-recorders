#!/usr/bin/env zsh
# As trap_exit_hooks_after_exit_in_function.zsh, with an `exit 6` in the
# first hook: the shell exits with the status of that `exit`, and still no
# hook after `h1` runs.
h1() { echo "h1 $?"; exit 6; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
trap 'echo "t $?"' EXIT
f() { echo f; exit 2; }
f
