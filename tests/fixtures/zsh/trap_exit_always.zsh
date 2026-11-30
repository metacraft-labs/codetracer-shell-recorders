#!/usr/bin/env zsh
# An `exit` in the try list of an `always` block in the EXIT action: the
# `always` block still runs, with status 0, and the code after it does not.
trap 'echo "tr $?"; { exit 6 } always { echo "alw $?" }; echo "not reached"' EXIT
exit 1
