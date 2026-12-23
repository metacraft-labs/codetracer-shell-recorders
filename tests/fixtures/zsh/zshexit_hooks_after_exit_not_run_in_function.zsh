#!/usr/bin/env zsh
# No EXIT action. The last command of `f` names `exit` but does not run it,
# and the script then runs off its end: no `exit` was made inside a
# function, so zsh runs every hook of `zshexit_functions`.
h1() { echo "h1 $?"; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
f() { [[ -z $x ]] || exit 3; }
f
