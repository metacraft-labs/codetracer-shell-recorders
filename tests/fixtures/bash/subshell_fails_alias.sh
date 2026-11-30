#!/usr/bin/env bash
# A failing subshell whose first command is an alias: Bash shows the
# alias's value, as it prints it (`>&2` as `1>&2`), and the ERROR names the
# subshell with it.
shopt -s expand_aliases
alias W='echo hi >&2'
x=1
( W; exit 5 )
x=2
echo "end $x"
