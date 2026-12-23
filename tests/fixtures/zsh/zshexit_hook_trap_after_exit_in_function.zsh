#!/usr/bin/env zsh
# No EXIT action. The script's `exit 5` is made inside the function `f`,
# and the zshexit hook `h1` then calls `cl`, a function with an EXIT trap of
# its own (`trap` runs the recorder's shim): `cl` runs whole, zsh runs its
# EXIT trap as it returns, and `h1` goes on after it. The process exits 5.
cl() { trap 'echo "cl cleanup $?"' EXIT; echo "in cl"; }
h1() { echo "h1 $?"; cl; echo "h1 after cl $?"; }
zshexit_functions+=(h1)
f() { exit 5; }
f
