#!/usr/bin/env zsh
# With an EXIT action. The last command of `f` names `exit` but does not run
# it, and the script then runs off its end: after the action, zsh runs every
# hook of `zshexit_functions`.
h1() { echo "h1 $?"; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
trap 'echo "t $?"' EXIT
f() { [[ -z $x ]] || exit 3; }
f
