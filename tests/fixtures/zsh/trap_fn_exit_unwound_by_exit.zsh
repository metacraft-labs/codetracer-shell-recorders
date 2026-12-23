#!/usr/bin/env zsh
# Functions whose own EXIT trap cleans up, and that then call `exit`: zsh
# runs each function's EXIT trap as `exit` unwinds it, before the shell
# exits. First in a subshell, through two nested functions, where the
# `exit` ends the subshell; then in a function whose last command could
# exit and does not, so it returns 1 to its trap; last in the shell itself.
outer() {
    trap 'echo "outer cleanup, status $?"' EXIT
    inner
    echo "outer not reached"
}
inner() {
    trap 'echo "inner cleanup of $scratch, status $?"; unset scratch' EXIT
    scratch="inner scratch"
    false || exit 4
}
( outer )
echo "subshell -> $?"
may_exit() {
    trap 'echo "may_exit cleanup, status $?"' EXIT
    [[ -z "x" ]] && exit 9
}
may_exit
echo "may_exit -> $?"
finish() {
    trap 'echo "finish cleanup, status $?"' EXIT
    echo "finishing"
    exit 3
}
finish
echo "not reached"
