#!/usr/bin/env bash
# The trace attribute given to a function and taken away again while the
# script's RETURN action is set, in the forms Bash takes: `typeset -ft`,
# `declare -f +t`, `declare -f -t`, `unset -f` followed by a new definition
# (which has no attribute), a command name made by an expansion, and one in
# quotes (`declare +ft` would name a variable, and leaves the function as it
# is). `g`, called by `f`, inherits the action set in `f` and runs it
# exactly when it has the attribute as it returns. The output must be plain
# Bash's.
g() { echo "  g"; }
f() { trap 'echo "  R in ${FUNCNAME[0]}"' RETURN; g; echo "  f body"; }
echo "no attribute:"
f
trap - RETURN
echo "typeset -ft:"
typeset -ft g
f
trap - RETURN
echo "declare -f +t:"
declare -f +t g
f
trap - RETURN
echo "declare -f -t:"
declare -f -t g
f
trap - RETURN
echo "unset -f, then defined again:"
unset -f g
g() { echo "  g again"; }
f
trap - RETURN
echo "a command name made by an expansion gives it:"
decl=declare
$decl -ft g
f
trap - RETURN
echo "a command name in quotes takes it away:"
"declare" +t -f g
f
trap - RETURN
echo end
