#!/usr/bin/env bash
# String values that `declare -p` prints with quoting of its own: a double
# quote, a dollar sign, a backslash, a backtick, a newline, a carriage return, a
# single quote, the empty string and a trailing backslash. The recorded text
# of each must be its value, byte for byte, in both shells.
#
# The same script as tests/fixtures/zsh/string_values.zsh: the two traces
# must hold the same texts (e2e_cross_shell_string_values).
#
# `bait` and the second element of `lines` hold a newline followed by
# text shaped like a declaration. Bash 4.0 prints such a value across lines
# (Bash 5.3 prints it in `$'...'` form), so the line after the newline must
# not be read as a variable `phantom` of the script.
#
# `high` holds two bytes that are not UTF-8. A trace String is UTF-8, so
# each is recorded as U+FFFD, and the recording goes on after it.
quoted='say "hi"'
dollar='cost $5'
back='C:\dir'
tick='a`b'
multi=$'line1\nline2'
bait=$'x\ndeclare -- phantom="injected"'
cr=$'a\rb'
apos="it's"
empty=''
trail='end\'
high=$'\x80\xff'
lines=(a $'b\ndeclare -- phantom="injected"')
printf '%s|%s|%s|%s|%s\n' "$quoted" "$dollar" "$back" "$tick" "${#multi}"
