#!/usr/bin/env zsh
# No EXIT action. The last command of `f` names `exit` but does not run it,
# and the `exit` after `f`, in the same list, is made at the top level: zsh
# runs every hook of `zshexit_functions`. The DEBUG trap runs once for the
# whole list, before `f`, so the last command it sees is the one in `f`.
h1() { echo "h1 $?"; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
f() { [[ -z $x ]] || exit 3; }
f && exit 4
