#!/usr/bin/env bash
# Where a RETURN action of the script runs, as plain Bash runs it: on entry
# to a function without the trace attribute, while `functrace` is off,
# Bash saves the RETURN trap and clears it, and on return puts the saved
# one back unless the function set one of its own. So an action runs when
# the function that set it returns, then when each caller that was running
# at the time returns, and when a sourced file ends (`source` neither saves
# nor clears it); never when a function called after it was set returns.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
echo "set in a callee, runs as its callers return:"
inner() { trap 'echo "  r in ${FUNCNAME[0]}"' RETURN; }
outer() { inner; echo "  outer body"; }
outer
later() { :; }
later
echo "set at the top level, a sourced file runs it, a function does not:"
trap 'echo "  top action"' RETURN
later
source "$HERE/return_trap_scope_lib.sh"
sources() { source "$HERE/return_trap_scope_lib.sh"; }
sources
echo "reset in a function, the outer action is back after it:"
resets() { trap - RETURN; echo "  resets body"; }
resets
source "$HERE/return_trap_scope_lib.sh"
echo "an action that resets itself, the outer one is back after it:"
once() { trap 'echo "  once action"; trap - RETURN' RETURN; }
once
source "$HERE/return_trap_scope_lib.sh"
echo "set in a subshell's function, runs there only:"
(inner; later)
later
echo "a function calls a traced one, which inherits nothing:"
traced() { :; }
declare -ft traced
calls_traced() { traced; echo "  calls_traced body"; }
calls_traced
echo "a function sets its own while one is set outside:"
replaces() { trap 'echo "  replaced action"' RETURN; }
replaces
# Bash 5 keeps the function's action, Bash 4 puts the outer one back.
source "$HERE/return_trap_scope_lib.sh"
trap 'echo "  top action"' RETURN
echo "functrace on, then off again, in a subshell that sets its own action:"
(
    set -o functrace
    trap 'echo "  sub action"' RETURN
    later
    set +o functrace
    later
)
later
echo "the same with shopt -s -o and shopt -u -o:"
(
    shopt -s -o functrace
    trap 'echo "  sub action"' RETURN
    later
    shopt -u -o functrace
    later
)
echo "extdebug, in a subshell (Bash 5 turns functrace on with it):"
(
    shopt -s extdebug
    trap 'echo "  sub action"' RETURN
    later
)
trap - RETURN
echo end
