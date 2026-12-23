#!/usr/bin/env zsh
# As zshexit_hook_sets_exit_trap.zsh, under LOCAL_TRAPS: the EXIT trap the
# zshexit hook `h1` sets is still `h1`'s own, and zsh runs it when `h1`
# returns.
setopt localtraps
h1() { trap 'echo "h1 trap $?"' EXIT; echo h1; }
zshexit_functions+=(h1)
echo top
