#!/usr/bin/env bash
# An ERR action, in a function (`errtrace`), that goes on to the next
# iteration with `continue`: the commands after it are the script's own, and
# recorded: the next iteration (lines 8, 9) and after the loop (12, 13).
set -o errtrace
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
