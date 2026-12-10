#!/usr/bin/env bash
# A RETURN action set inside a function runs when that function returns,
# and not when a function called later returns: without `functrace`
# (`set -T`) or the trace attribute, a function does not inherit the RETURN
# trap, so plain Bash prints `r` once. The recorder turns `functrace` on
# for its own traps; the script must still print `r` once, and exit with
# the status of `g`.
f(){ trap 'echo r' RETURN; return 0; }
f
g(){ return 3; }
g
