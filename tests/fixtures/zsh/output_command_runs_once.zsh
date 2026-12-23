#!/usr/bin/env zsh
# Commands whose text starts like an output command but that do more than
# print to their own standard output: `print -u` to a copy of standard
# output the script opened, and a helper named `echo` that writes to that
# copy. Each prints one line, as without the recorder, which takes an output
# command's WRITE event from its text and runs nothing of the script's
# itself.
exec {out}>&1
print -u $out one
echo() { builtin echo "$*" >&$out }
echo two
unfunction echo
exec {out}>&-
