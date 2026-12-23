#!/usr/bin/env zsh
# No EXIT action. The zshexit hook `h1` calls `cl`, a function with an EXIT
# trap of its own: zsh runs that trap when `cl` returns, inside the hook,
# as it does for any function. The script runs off its end and exits 0.
cl() { trap 'echo "cl cleanup $?"' EXIT; echo "in cl"; }
h1() { echo "h1 $?"; cl; echo "h1 after cl $?"; }
zshexit_functions+=(h1)
echo top
