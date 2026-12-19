#!/usr/bin/env bash
# An ignored RETURN trap (`trap '' RETURN`). Bash saves and clears the
# RETURN trap on entry to a function only when it is set and not ignored:
# over an ignored one it saves nothing, so it puts nothing back as the
# function returns, and what the function did to the trap stays in its
# caller. Over a set one, a function that ignores it gets the saved one
# back as it returns on Bash 4, and keeps its own on Bash 5. The same
# again in the EXIT action, where the recorder no longer sees the script's
# frames. The listing after each step, and the actions that run, must be
# plain Bash's.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
echo "a function resets the trap over an ignored one:"
trap '' RETURN
resets() { trap - RETURN; }
resets
trap -p RETURN
echo "a function sets its own over an ignored one:"
trap '' RETURN
sets() { trap 'echo "  own action"' RETURN; }
sets
source "$HERE/return_trap_scope_lib.sh"
trap -p RETURN
echo "a function ignores the trap over a set one:"
trap 'echo "  outer action"' RETURN
ignores() { trap '' RETURN; }
ignores
source "$HERE/return_trap_scope_lib.sh"
trap -p RETURN
later() { :; }
later
trap - RETURN
echo "the EXIT action ignores the trap, resets it and sets it, and functions set, ignore and reset their own:"
trap 'trap "" RETURN; sets; trap -p RETURN; trap - RETURN; trap -p RETURN; trap "echo \"  exit action\"" RETURN; ignores; trap -p RETURN; later; trap "" RETURN; resets; trap -p RETURN; later; trap "echo \"  exit action\"" RETURN; resets; trap -p RETURN; later' EXIT
echo end
