#!/usr/bin/env zsh
# No EXIT action. The hook `h1` takes `h2` out of `zshexit_functions` and
# calls `exit 6`. zsh runs the hooks of the array as it was when they
# started, so `h2` still runs, once, and the process exits 6.
h1() { echo "h1 $?"; zshexit_functions=(h1); exit 6; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
exit 2
