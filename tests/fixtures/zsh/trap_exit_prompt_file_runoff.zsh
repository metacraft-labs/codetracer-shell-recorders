#!/usr/bin/env zsh
# The script-directory idiom in the EXIT action of a script that runs off
# its end names the script's directory, as without the recorder.
trap 'echo "dir=${${(%):-%x}:A:h:t} x=${${(%):-%x}:t}"' EXIT
echo hi
