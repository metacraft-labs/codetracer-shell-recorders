#!/usr/bin/env bash
# Commands whose text starts like an output command but that run the
# script's own code: a helper named `print` (Bash has no `print` builtin, so
# a `print` command in a Bash script is always a function, an alias or a
# program) and one named `echo`. Both write their arguments to descriptor 5,
# a copy of standard output, so each call prints one line, as without the
# recorder, which takes an output command's WRITE event from its text and
# runs nothing of the script's itself.
exec 5>&1
print() { builtin echo "$*" >&5; }
print one
echo() { builtin echo "$*" >&5; }
echo two
unset -f echo print
exec 5>&-
