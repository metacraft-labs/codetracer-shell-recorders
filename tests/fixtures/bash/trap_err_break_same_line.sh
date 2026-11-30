#!/usr/bin/env bash
# An ERR action left by `break`, in a loop written on one line with the
# command after it: that command (`echo same-line`) runs at the action's own
# line and is the script's, to be recorded, as is the one after it.
trap 'echo caught; break' ERR
for _ in 1 2; do false; done; echo same-line
echo after
