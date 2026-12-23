#!/usr/bin/env zsh
# No EXIT action. The `exit` is made inside the function `f`: zsh then runs
# only the first function of `zshexit_functions`, `h1`, and no hook after
# it.
h1() { echo "h1 $?"; }
h2() { echo "h2 $?"; }
h3() { echo "h3 $?"; }
zshexit_functions+=(h1 h2 h3)
f() { echo f; exit 2; }
f
