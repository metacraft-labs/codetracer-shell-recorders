# shellcheck shell=bash
# shellcheck disable=SC1090 # `$lib` names return_trap_scope_lib.sh
# Sourced by `return_trap_err_action.sh`, whose `lib` names another file:
# sets a RETURN action over the one its caller has, and an ERR action that
# sources that file, then fails.
trap 'echo "  file action"' RETURN
# shellcheck disable=SC2154 # set by the fixture that sources this file
trap 'source "$lib"' ERR
false
trap - ERR
echo "  file body"
