#!/usr/bin/env zsh
# No EXIT action. Under NO_UNSET, the zshexit hook `h1` expands an unset
# parameter: the error ends `h1`, zsh runs no hook after it, and the shell
# exits with the status it was exiting with, 2.
setopt nounset
h1() { echo h1; echo "$undefined_var"; echo "h1 after"; }
h2() { echo h2; }
zshexit_functions+=(h1 h2)
echo top; exit 2
