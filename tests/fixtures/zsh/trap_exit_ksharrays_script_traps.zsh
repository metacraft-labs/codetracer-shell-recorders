#!/usr/bin/env zsh
# Under KSH_ARRAYS the script's own ZERR, DEBUG and function EXIT traps run
# as without the recorder, and `trap` and `trap -` behave natively.
setopt ksharrays
n=0
trap 'echo "zerr $?"' ZERR
trap 'echo int' INT
trap
f() { trap 'echo "fexit $?"' EXIT; return 3; }
f
trap '(( n++ ))' DEBUG
echo a
trap - DEBUG
echo "n=$n"
trap -
trap
false
echo end
