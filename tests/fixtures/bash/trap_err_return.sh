#!/usr/bin/env bash
# `trap '... $LINENO ...; return' ERR` under `errtrace`: `$LINENO` is the line
# of the failing command, and the recording goes on after `f` returns.
set -o errtrace
trap 'echo "caught at line $LINENO with status $?"; [[ ${FUNCNAME[0]-} == f ]] && return 1' ERR
f() {
    false
    echo "not reached"
}
f
echo "f -> $?"
trap - ERR
echo end
