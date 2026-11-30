#!/usr/bin/env zsh
# A script that runs off its end: $LINENO in the EXIT action is the line
# after its last one (7), as when zsh runs the script file by itself, and
# `$0` is the script. (Run as `zsh <file>`: `zsh -c 'source <file>'`
# reports the line of the `-c` string instead.)
trap 'echo "line $LINENO ${0:t}"' EXIT
false
