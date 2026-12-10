#!/usr/bin/env bash
# The script's BASH_REMATCH after two commands the recorder reads the text of
# in paths bash_rematch_kept.sh does not reach: a `break` with a count that
# the script's ERR action runs inside a loop, and an `exit` of the main shell,
# read back by the EXIT action that runs after it. Each line printed must be
# what a run without the recorder prints, and the script exits with status 4.
# A `[[ =~ ]]` of the recorder's own in either path would replace the array
# (Bash keeps one, global) before the script reads it.
show() {
    printf '%s: %s [%s]\n' "$1" "${#BASH_REMATCH[@]}" "${BASH_REMATCH[*]}"
}

re='(x)(2)'
[[ x2 =~ $re ]]
show matched

# The ERR action leaves the loop at its first iteration with `break $n`: the
# recorder checks that command and reads its count (on Bash before 5.1, whose
# trap actions do not keep BASH_COMMAND; see _ct_trap_action_keeps_command).
n=1
trap 'break $n' ERR
for i in 1 2 3; do
    false
    show not-reached
done
trap - ERR
show "after-break i=$i"

# `builtin exit` in a function of the main shell: the recorder checks that
# command before the EXIT action runs.
trap 'show exit-action' EXIT
leave() {
    builtin exit 4
}
leave
# shellcheck disable=SC2317 # printed only if the `exit` did not end the shell
show not-reached
