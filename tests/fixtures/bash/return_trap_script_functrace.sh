#!/usr/bin/env bash
# `return_trap_set_in_function.sh` with `functrace` turned on by the script
# itself: every function inherits the RETURN trap, so `g` runs the action
# that `f` set, and the script prints `r` twice.
set -T
f(){ trap 'echo r' RETURN; return 0; }
f
g(){ return 3; }
g
