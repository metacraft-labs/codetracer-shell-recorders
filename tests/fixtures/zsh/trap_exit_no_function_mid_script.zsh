#!/usr/bin/env zsh
# After a failing command (after which zsh runs the EXIT trap too early
# under the recorder's DEBUG trap), the script still sees no function named
# after itself: the recorder defines the one its EXIT action runs in only
# at the exit. `$0` names the script, so a function of that name would run
# in place of a re-run of the script as `"$0"`.
if [[ "${1-}" == child ]]; then
    echo "child ran"
    exit 3
fi
trap 'echo "bye $?"' EXIT
false
echo "fn=${+functions[$0]}"
whence -w -- "$0" | sed 's/^.*: //'
zsh "$0" child; echo "child=$?"
