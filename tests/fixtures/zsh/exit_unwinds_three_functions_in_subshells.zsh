#!/usr/bin/env zsh
# `exit` three functions deep, in a command substitution and in a subshell:
# it unwinds each function, and each one returns with the subshell's exit
# status.
a() { b; echo "a goes on (wrong)"; }
b() { c; echo "b goes on (wrong)"; }
c() { echo "in c"; exit 5; }
x=$(a)
echo "cmdsubst [$x] $?"
( a )
echo "subshell $?"
