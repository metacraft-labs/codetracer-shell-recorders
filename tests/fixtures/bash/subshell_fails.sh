x=1
( exit 3 )
f() { :; }
f
( exit 4 )
echo "after $x"
# Two `( ... )` subshells that fail: one right after an assignment, one right
# after a function call returned. Each ERROR names the subshell, and the step
# repeated for it is at the subshell's line (2 and 5). The assignment is on
# line 1, with no shebang before it, because Bash 4.0 numbers the lines of an
# ERR action from 1 (see `_ct_debug_trap` in bash-recorder/recorder.sh). For
# the same reason the file has no `# shellcheck shell=bash` line either:
# check it with `shellcheck -s bash`.
