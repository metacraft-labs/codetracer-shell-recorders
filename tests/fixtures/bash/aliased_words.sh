#!/usr/bin/env bash
# A script that aliases a reserved word and a builtin, and sets traps of its
# own: no alias body runs more often than without the recorder, as the
# recorder's trap actions quote every word an alias could stand for, as do
# the recorder's own commands read after the script ran (`exit`).
shopt -s expand_aliases
alias case='echo ALIAS-case;'
alias builtin='echo ALIAS-builtin;'
alias eval='echo ALIAS-eval;'
alias :='echo ALIAS-colon;'
alias exit='echo ALIAS-exit; exit'
alias _ct_stop_recording='echo ALIAS-stop;'
echo one
trap 'echo caught' ERR
trap 'n=1' RETURN
f() { false; }
f
echo two
