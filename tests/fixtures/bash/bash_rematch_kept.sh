#!/usr/bin/env bash
# The script's BASH_REMATCH, read after steps of every kind the recorder
# handles: each line printed must be what a run without the recorder
# prints. The recorder runs between any two of these commands, and a
# `[[ =~ ]]` of its own would replace the array (Bash keeps one, global).
# shellcheck disable=SC2034 # the variables are there for the recorder to read
show() {
    printf '%s: %s [%s]\n' "$1" "${#BASH_REMATCH[@]}" "${BASH_REMATCH[*]}"
}

# Before the script's first match: empty, as in a plain run.
show start

re='^([a-z]+)=([0-9]+)$'
[[ "key=42" =~ $re ]]
show matched

# Variables of every kind, so that the recorder reads their declarations.
count=7
words=(alpha beta)
declare -A map=([k]=v)
declare -i num=3
unset_later=x
unset unset_later
show variables

# A function that returns a status: the recorder reads the `return`.
ret() {
    local inside=1
    return 3
}
ret || show after-return

# A sourced file, a subshell that exits, and a loop left by `break`.
source /dev/null
show after-source
(exit 0)
show after-subshell-exit
for i in 1 2; do
    break
done
show after-break

# An action of the script's own, and the `trap` builtin the recorder wraps.
trap 'show in-err-action' ERR
false
trap - ERR
trap -p 0
trap : NO_SUCH_SIGNAL 2>/dev/null || show after-trap-error

show end
