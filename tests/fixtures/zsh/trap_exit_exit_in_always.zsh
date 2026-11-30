#!/usr/bin/env zsh
# An `exit` in the `always` block of the EXIT action ends that block and
# the action there.
trap '{ echo a } always { echo b; exit 6; echo "not reached" }; echo "not reached"' EXIT
exit 1
