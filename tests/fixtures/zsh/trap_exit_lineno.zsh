#!/usr/bin/env zsh
# $LINENO in the EXIT action is the line the exit began at (8), for every
# command of the action, and zsh's messages name it.
trap 'echo "line $LINENO"; nosuchcmd_ct_lineno; exit 5' EXIT
f() {
    return 0
}
f; exit 2
