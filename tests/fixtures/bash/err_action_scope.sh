#!/usr/bin/env bash
# Where the script's own ERR action runs. Without `errtrace` (`set -E`),
# Bash runs it for a function, subshell or command substitution that fails
# as a whole, but not for a failure inside one: a function starts without
# the caller's ERR action (and gets it back as it returns), and so does a
# subshell. With `errtrace` on it runs inside them as well. Each function
# returns a status of its own. The output must be the script's without the
# recorder, which records every failure all the same.
echo one
trap 'echo "caught $?"' ERR
f() { false; return 3; }
f
( false; exit 4 )
x=$(false; echo "comsub ran on")
echo "$x"
{ false; echo "group ran on"; } | cat
( trap 'echo "subshell caught $?"' ERR; false; echo "subshell ran on" )
g() { echo "g lists [$(trap -p ERR)]"; }
g
echo "top lists [$(trap -p ERR)]"
k() { trap - ERR; false; return 5; }
k
false
h() { trap 'echo "h caught $?"' ERR; false; return 6; }
h
false
trap 'echo "caught $?"' ERR
set -E
p() { false; echo "p ran on"; }
p
( false; echo "errtrace subshell ran on" )
set +E
p
q() { set -o errtrace; false; r; }
r() { false; return 7; }
q
set +o errtrace
p
shopt -s extdebug
p
echo two
