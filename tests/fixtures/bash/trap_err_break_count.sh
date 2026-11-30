#!/usr/bin/env bash
# An ERR action left by `break $n`: its count is a plain parameter, which
# the recorder reads. The command after the loop on the same line, with the
# text of one of the action's own, is the script's (line 7), as is the next.
n=1
trap 'echo caught; break $n' ERR
for _ in 1 2; do false; done; echo caught
echo after
