#!/usr/bin/env zsh
# Inside the EXIT action, `trap` lists the EXIT trap the action set in its
# own place (which never runs), as zsh does.
trap 'echo a; trap "echo inner" EXIT; trap; echo b' EXIT
echo x
