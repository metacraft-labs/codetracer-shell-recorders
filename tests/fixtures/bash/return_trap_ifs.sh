#!/usr/bin/env bash
# The script's RETURN action with IFS set to the decimal digits, which the
# script is free to do: the recorder's own arithmetic, passed to its
# functions as arguments, must not be split by it. `t` has the trace
# attribute: it inherits the action set in `f` and runs it there. `o` sets
# one and calls `u`, which calls `t`: `u` has no trace attribute, so
# neither `u` nor `t` runs it. The output must be plain Bash's.
IFS=0123456789
t() { echo "  t"; }
declare -ft t
f() { trap 'echo "  R in ${FUNCNAME[0]}"' RETURN; t; echo "  f body"; }
f
trap - RETURN
u() { t; }
o() { trap 'echo "  R in ${FUNCNAME[0]}"' RETURN; u; echo "  o body"; }
o
trap - RETURN
echo end
