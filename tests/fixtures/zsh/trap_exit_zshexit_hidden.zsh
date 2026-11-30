#!/usr/bin/env zsh
# A script that defines no `zshexit` sees none, also after a failing
# command (after which zsh runs the EXIT trap too early under the
# recorder's DEBUG trap).
trap 'echo bye' EXIT
typeset -f zshexit >/dev/null; echo "tf=$?"
(( ${+functions[zshexit]} )); echo "plus=$?"
whence -w zshexit
echo end
