#!/usr/bin/env zsh
# The hooks that run are those of `zshexit_functions` as the EXIT action
# leaves it.
h1() { echo "h1 $?"; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1)
trap 'zshexit_functions+=(h2); zshexit_functions=(${zshexit_functions:#h1}); echo "tr ${#zshexit_functions}"; exit 6' EXIT
echo hi
