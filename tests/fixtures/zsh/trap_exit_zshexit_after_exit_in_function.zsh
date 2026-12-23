#!/usr/bin/env zsh
# With an EXIT action and a `zshexit` function. The `exit` is made inside
# the function `f`: after the action, zsh runs `zshexit`, the first of the
# exit hooks, and no hook of `zshexit_functions`.
zshexit() { echo "zshexit $?"; }
h1() { echo "h1 $?"; }
zshexit_functions+=(h1)
trap 'echo "t $?"' EXIT
f() { echo f; exit 2; }
f
