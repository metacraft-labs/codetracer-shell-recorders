#!/usr/bin/env zsh
# The EXIT action calls the script's `zshexit` itself; zsh calls it again
# after the action, and the status is the action's.
zshexit() { echo "zx $?"; }
trap 'zshexit; echo tr; exit 15' EXIT
