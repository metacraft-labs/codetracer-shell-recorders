#!/usr/bin/env bash
# Failing subshells in forms a DEBUG trap before Bash 5.0 does not show: each
# ERROR names the subshell as Bash prints it, after a step at its `)`.
# shellcheck disable=SC2116 # the command substitution is the point
y=$(echo hi); ( exit 3 )
(exit 4)
(
  exit 5
)
( ( exit 6 ) )
f() {
  x=1
  ( exit 7 )
  echo "in f $x"
}
f
( false ) || y=2
if ( exit 8 ); then :; fi
echo "end $y"
