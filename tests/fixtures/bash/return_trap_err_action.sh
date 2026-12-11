#!/usr/bin/env bash
# shellcheck disable=SC1090 # `$lib` names return_trap_scope_lib.sh, beside this file
# The script's ERR and RETURN actions together, with `errtrace` and
# `functrace` off and then on, as the script has them: without them Bash
# runs neither action inside a function the action was not set in (the ERR
# action still runs for a function that fails as a whole). A file sourced
# by an ERR action, by the DEBUG action, by a subshell's EXIT action or by
# the script's own EXIT action runs the RETURN action of the function it
# was sourced in as it ends, and that function runs it again as it
# returns. A file sourced at the top level that sets its own RETURN action
# keeps it for the top level, and its ERR action sources another file. The
# EXIT action runs under the top level's RETURN action, and lists the one
# a function it called left. The output must be plain Bash's.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lib="$HERE/return_trap_scope_lib.sh"
echo "neither action runs inside a function it was not set in:"
trap 'echo "  caught $?"' ERR
g() { trap 'echo "  R in ${FUNCNAME[0]}"' RETURN; false; return 4; }
g
h() { false; return 5; }
h
trap - ERR RETURN
echo "an ERR action calls a function that sets a RETURN action and sources a file:"
onerr() { trap 'echo "  cleanup in ${FUNCNAME[0]}"' RETURN; source "$lib"; echo "  onerr body"; }
trap onerr ERR
false
echo "  after"
trap - ERR RETURN
echo "an ERR action set beside a RETURN action in a function sources a file:"
f() { trap 'echo "  R in ${FUNCNAME[0]}"' RETURN; trap 'source "$lib"' ERR; false; echo "  f body"; }
f
trap - ERR RETURN
echo "the DEBUG action sources a file, in a function with a RETURN action:"
# shellcheck disable=SC2034 # read by the DEBUG action
n=0
d() { trap 'echo "  R in ${FUNCNAME[0]}"' RETURN; trap '(( n++ == 0 )) && source "$lib"' DEBUG; echo "  d body"; trap - DEBUG; }
d
trap - RETURN
echo "a subshell's EXIT action calls a function that sets a RETURN action and sources a file:"
(
    # shellcheck disable=SC2329 # called by the EXIT action
    ex() { trap 'echo "  R in ${FUNCNAME[0]}"' RETURN; source "$lib"; echo "  ex body"; }
    trap ex EXIT
    echo "  subshell body"
)
echo "a sourced file sets a RETURN action over the top level's; its ERR action sources a file:"
trap 'echo "  top action"' RETURN
source "$HERE/return_trap_err_action_lib.sh"
later() { :; }
later
source "$lib"
trap - RETURN
echo "with errtrace and functrace on, both actions run inside functions:"
set -E -T
trap 'echo "  caught $?"' ERR
trap 'echo "  R in ${FUNCNAME[0]}"' RETURN
h
set +E +T
trap - ERR RETURN
echo "the EXIT action sources a file and calls a function that sets a RETURN action and sources it:"
ex() { trap 'echo "  R in ex"' RETURN; source "$lib"; quiet; echo "  ex body"; }
quiet() { :; }
trap 'echo "  top action"' RETURN
trap 'source "$lib"; ex; trap -p RETURN; source "$lib"' EXIT
echo end
