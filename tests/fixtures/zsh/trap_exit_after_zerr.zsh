#!/usr/bin/env zsh
# A failing command runs the recorder's ZERR trap, after which zsh, with a
# DEBUG trap set, runs the EXIT trap at the next command rather than at the
# exit. The script's EXIT action must still run at the exit, after "mid",
# with the status the script exits with (3).
trap 'echo "bye $?"' EXIT
false
echo mid
exit 3
