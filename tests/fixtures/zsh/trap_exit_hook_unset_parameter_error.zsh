#!/usr/bin/env zsh
# As zshexit_hook_unset_parameter_error.zsh, with an EXIT action: the
# action runs, then the hook `h1` fails at `${x?boom}`, which ends the
# shell with status 1 and runs no hook after it.
h1() { echo h1; : ${x?boom}; echo "h1 after"; }
h2() { echo h2; }
zshexit_functions+=(h1 h2)
trap 'echo "t $?"' EXIT
echo top; exit 2
