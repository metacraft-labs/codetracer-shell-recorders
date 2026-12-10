#!/usr/bin/env bash
# `return_trap_set_in_function.sh` where `g` has the trace attribute
# (`declare -ft`), so `g` alone inherits the RETURN trap and runs the action
# that `f` set: the script prints `r` twice. `declare -t` without `-f`
# gives the attribute to a variable of that name instead, which leaves the
# function `h` untraced: `h` prints no `r`.
f(){ trap 'echo r' RETURN; return 0; }
f
g(){ return 3; }
declare -ft g
h(){ return 4; }
# shellcheck disable=SC2034 # the variable `h` getting the attribute is the point
declare -t h
h
g
