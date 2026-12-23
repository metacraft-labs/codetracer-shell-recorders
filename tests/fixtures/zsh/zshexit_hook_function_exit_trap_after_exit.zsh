#!/usr/bin/env zsh
# No EXIT action. The script exits 4, and its zshexit hook `h1` then calls
# `cl`, a function with an EXIT trap of its own: zsh runs that trap when
# `cl` returns, inside the hook, with `cl`'s status, and the process exits 4.
cl() { trap 'echo "cl cleanup $?"' EXIT; echo "in cl"; }
h1() { echo "h1 $?"; cl; echo "h1 after cl $?"; }
zshexit_functions+=(h1)
echo top
exit 4
