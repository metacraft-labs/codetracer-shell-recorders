#!/usr/bin/env zsh
# No EXIT action. The zshexit hook `h1` sets an EXIT trap of its own and
# calls `exit 3`: the `exit` ends `h1`, zsh runs `h1`'s EXIT trap as `h1`
# returns, and the next hook still runs. The process exits 3.
h1() { trap 'echo "h1 own cleanup $?"' EXIT; echo h1; exit 3; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
echo top
