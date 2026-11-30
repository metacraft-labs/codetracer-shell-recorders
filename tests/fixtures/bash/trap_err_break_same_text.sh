#!/usr/bin/env bash
# An ERR action left by `break`, followed on the same line by a command
# with the text of one of the action's own (`echo caught`): it is the
# script's, to be recorded (line 6, after the ERROR), as is the next one.
trap 'echo caught; break' ERR
for _ in 1 2; do false; done; echo caught
echo after
