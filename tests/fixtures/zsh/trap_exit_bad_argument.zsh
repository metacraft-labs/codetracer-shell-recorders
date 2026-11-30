#!/usr/bin/env zsh
# An `exit` whose argument is not an arithmetic expression is an error that
# ends the EXIT action and leaves the status the builtin evaluated it to,
# 0, not the 3 the script exited with.
trap 'exit "a b" 2>/dev/null; echo "not reached"' EXIT
exit 3
