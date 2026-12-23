#!/usr/bin/env zsh
# No EXIT action. The zshexit hook `h1` sets an EXIT trap, which is `h1`'s
# own: zsh runs it when `h1` returns.
h1() { trap 'echo "h1 trap $?"' EXIT; echo h1; }
zshexit_functions+=(h1)
echo top
