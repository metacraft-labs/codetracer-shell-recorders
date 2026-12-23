#!/usr/bin/env zsh
# No EXIT action. The zshexit hook `h1` fails at `${x?boom}` on an unset
# `x`: that error ends the shell with status 1, and zsh runs neither the
# rest of `h1` nor any hook after it. The EXIT event must say 1.
h1() { echo h1; : ${x?boom}; echo "h1 after"; }
h2() { echo h2; }
zshexit_functions+=(h1 h2)
echo top; exit 2
