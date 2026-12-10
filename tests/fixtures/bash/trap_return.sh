#!/usr/bin/env bash
# A RETURN action set by the script runs in the returning function's own
# context: FUNCNAME and the positional parameters are the function's. The
# script turns `functrace` on, so that `f` runs the action set outside it:
# without it Bash saves and clears the RETURN trap on entry to `f`.
set -T
f() {
    x=1
    return 3
}
trap 'echo "ret from ${FUNCNAME[0]} args=$*"' RETURN
f one two
echo "f -> $?"
trap - RETURN
f
echo "f -> $?"
