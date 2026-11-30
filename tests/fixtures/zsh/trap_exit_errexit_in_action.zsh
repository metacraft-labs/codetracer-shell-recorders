#!/usr/bin/env zsh
# An EXIT action that turns ERR_EXIT on itself: its failing command ends the
# shell at once, with the status the shell was exiting with (2).
trap 'setopt errexit; echo "on"; false; echo "not reached"' EXIT
exit 2
