#!/usr/bin/env zsh
# An `exit` that refuses its arguments (`exit 1 2`) lets the EXIT action go
# on with status 1, and an `exit` without an argument exits with `$?`, the
# status of the command before it (4), not the 5 the script exited with.
trap 'exit 1 2 2>/dev/null; echo "after $?"; (exit 4); exit' EXIT
exit 5
