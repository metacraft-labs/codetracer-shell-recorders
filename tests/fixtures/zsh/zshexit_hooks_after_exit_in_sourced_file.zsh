#!/usr/bin/env zsh
# No EXIT action. The `exit` is made at the top level of a sourced file (this
# script, sourced again with `inner`), which is not inside a function: zsh
# runs every hook of `zshexit_functions`.
if [[ "${1-}" == inner ]]; then
    exit 2
fi
h1() { echo "h1 $?"; }
h2() { echo "h2 $?"; }
zshexit_functions+=(h1 h2)
source "${0:A}" inner
echo "not reached"
