#!/usr/bin/env zsh
# The script's `zshexit` runs after the EXIT action and its `exit 9` sets
# the status the process exits with.
zshexit() { echo "zx $?"; exit 9; }
trap 'echo "tr $?"; exit 4' EXIT
echo hi
