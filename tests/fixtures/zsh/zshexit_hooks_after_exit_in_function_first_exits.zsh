#!/usr/bin/env zsh
# As zshexit_hooks_after_exit_in_function.zsh, with an `exit 6` in the first
# hook: zsh still runs no hook after `h1`, and the shell exits with the
# status of that `exit`.
h1() { echo "h1 $?"; exit 6; }
h2() { echo "h2 $?"; }
h3() { echo "h3 $?"; }
zshexit_functions+=(h1 h2 h3)
f() { echo f; exit 2; }
f
