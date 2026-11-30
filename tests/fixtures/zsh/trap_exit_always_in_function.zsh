#!/usr/bin/env zsh
# The same in a function the EXIT action calls, with commands after the
# `exit` in the try list: they do not run, the `always` block does, and the
# action goes on after the function.
f() {
    { echo t; exit 4; echo "not reached" } always { echo alw; }
    echo "not reached"
}
trap 'f; echo "after $?"' EXIT
