#!/usr/bin/env zsh
# A function whose own EXIT trap cleans up runs `exit` in the try block of
# an `always` block, whose commands run on the way out: zsh still runs the
# function's EXIT trap, then exits.
finish() {
    trap 'echo "finish cleanup, status $?"' EXIT
    {
        echo "finishing"
        exit 3
    } always {
        echo "always block"
    }
    echo "not reached"
}
finish
echo "not reached"
