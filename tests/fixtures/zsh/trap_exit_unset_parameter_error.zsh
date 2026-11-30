#!/usr/bin/env zsh
# `${name?message}` on an unset name in the EXIT action ends the shell with
# status 1, and zsh runs no hook after it.
hook() { echo "hook $?"; }
zshexit_functions+=(hook)
trap 'echo a; echo ${undefined_ct_v?boom}; echo "not reached"' EXIT
exit 2
