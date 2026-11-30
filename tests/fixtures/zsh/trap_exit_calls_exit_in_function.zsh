#!/usr/bin/env zsh
# The script exits 3 from inside a function; its EXIT action calls a
# function that exits with 3 + 300, so the process exits 47 (the low eight
# bits of 303), after a subshell and a command substitution of the action
# have called `exit` of their own, which end only themselves. The `exit`
# ends that function only: the action goes on after it, as zsh runs it.
finish() {
    echo "finish $1"
    ( exit 9 )
    echo "sub $? $(exit 8; echo unreached)"
    exit $(( $1 + 300 ))
    echo "not reached"
}
trap 'finish "$?"; echo "after finish $?"' EXIT
die() { exit 3; }
die
echo "not reached"
