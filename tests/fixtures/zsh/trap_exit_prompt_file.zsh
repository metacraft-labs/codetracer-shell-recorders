#!/usr/bin/env zsh
# `%x` and `%N` in a prompt expansion in the EXIT action are the script's
# file, as in the trap, also when the script exits in a function.
trap 'echo "N=${${(%):-%N}:t} x=${${(%):-%x}:t}"' EXIT
f() { exit 0; }
f
