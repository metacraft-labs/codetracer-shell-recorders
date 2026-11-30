#!/usr/bin/env zsh
# A `zshexit` function the EXIT action defines runs after the action.
trap 'zshexit() { echo "zx-in $?"; }; echo tr; exit 5' EXIT
echo hi
