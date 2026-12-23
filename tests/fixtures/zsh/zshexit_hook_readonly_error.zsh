#!/usr/bin/env zsh
# No EXIT action. The zshexit hook `h1` assigns a read-only parameter: the
# error ends `h1`, zsh runs no hook after it, and the shell exits with the
# status it was exiting with, 2.
typeset -r ro=1
h1() { echo h1; ro=2; echo "h1 after"; }
h2() { echo h2; }
zshexit_functions+=(h1 h2)
echo top; exit 2
