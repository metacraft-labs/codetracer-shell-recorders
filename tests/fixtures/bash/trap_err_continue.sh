#!/usr/bin/env bash
# An ERR action that goes on to the next iteration with `continue`: the
# action ends without running to its end, and the commands after it are the
# script's own, to be recorded: the loop's next iteration (lines 8 and 9)
# and the commands after the loop (lines 12 and 13).
trap 'echo caught; continue' ERR
f() {
    for i in 1 2; do
        false
        echo "never $i"
    done
    echo "after loop"
    echo "leaving f"
}
f
echo end
