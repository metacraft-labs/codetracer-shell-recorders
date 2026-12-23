#!/usr/bin/env zsh
# With an EXIT action. The `exit` is made inside the function `f`: after the
# action, zsh runs only the first function of `zshexit_functions`, `h1`
# (`no_such_hook` names none, and is skipped), and no hook after it.
h1() { echo "h1 $?"; }
h2() { echo "h2 $?"; }
zshexit_functions+=(no_such_hook h1 h2)
trap 'echo "t $?"' EXIT
f() { echo f; exit 2; }
f
