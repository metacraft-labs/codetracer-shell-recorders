#!/usr/bin/env zsh
# No EXIT action. `g` runs `exit 2`, an `exit` alone, so the `exit` after it
# in the same list never runs: the `exit` is made inside a function, and zsh
# runs only the first hook of `zshexit_functions`.
h1() { echo "h1 $?"; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
g() { echo g; exit 2; }
g && exit 4
