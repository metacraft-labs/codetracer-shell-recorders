#!/usr/bin/env bash
# The status a failing pipeline, a failing subshell in a loop and a function
# that ends with a failing subshell leave in `$?`, with the script's own ERR
# and RETURN actions set: what the script prints is what it prints without
# the recorder (Bash 4.2 kept one status for all its trap actions, and the
# recorder's own ran inside the script's). `errtrace` and `functrace` run
# both actions in `f` as well.
set -o errtrace -o functrace
trap 'echo "err st=$?"' ERR
false | ( exit 5 )
echo "pipeline -> $?"
for _ in 1 2; do ( exit 6 ); done
echo "loop -> $?"
trap 'echo "ret st=$?"' RETURN
f() { ( exit 4 ); }
f
echo "f -> $?"
trap - RETURN
