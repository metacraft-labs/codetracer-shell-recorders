#!/usr/bin/env zsh
# As zshexit_hook_readonly_error.zsh, with an EXIT action: the action runs,
# then the hook `h1` fails assigning a read-only parameter, zsh runs no hook
# after it, and the shell exits with the status it was exiting with, 2.
typeset -r ro=1
h1() { echo h1; ro=2; echo "h1 after"; }
h2() { echo h2; }
zshexit_functions+=(h1 h2)
trap 'echo "t $?"' EXIT
echo top; exit 2
