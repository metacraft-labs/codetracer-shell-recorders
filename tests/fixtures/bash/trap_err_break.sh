#!/usr/bin/env bash
# An ERR action that leaves a loop in a function (`errtrace`) with `break`: it
# ends early, and the commands after the loop (lines 11, 12) are recorded.
set -o errtrace
trap 'echo caught; break' ERR
f() {
    for i in 1 2; do
        false
        echo "in loop $i"
    done
    echo "after loop"
    echo "leaving f"
}
f
echo end
