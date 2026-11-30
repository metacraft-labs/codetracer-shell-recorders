#!/usr/bin/env zsh
# Under NO_UNSET, the EXIT action runs and its `exit 4` sets the status: the
# recorder's own code there does not run under the script's options.
setopt nounset
echo one
trap 'echo "bye $?"; exit 4' EXIT
echo two
