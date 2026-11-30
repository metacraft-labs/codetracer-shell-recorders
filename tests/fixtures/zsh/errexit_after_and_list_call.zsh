#!/usr/bin/env zsh
# ERR_EXIT and a function with its own EXIT trap called on the left of
# `&&`: zsh suppresses ERR_EXIT for the call, so it applies to the status of
# the caller, in the caller's caller, and the shell exits with status 1.
trap 'echo "Z $?"' ZERR
setopt err_exit
f() { trap ':' EXIT; false; }
k() { f && echo never; }
k
echo "goes on (wrong)"
