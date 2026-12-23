#!/usr/bin/env zsh
# A function whose own EXIT trap cleans up runs `exit` through a parameter,
# so no command it runs is spelled `exit`: zsh still runs the function's
# EXIT trap, then exits.
leave=exit
finish() {
    trap 'echo "finish cleanup, status $?"' EXIT
    echo "finishing"
    $leave 3
}
finish
echo "not reached"
