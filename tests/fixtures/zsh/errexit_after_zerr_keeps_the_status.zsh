#!/usr/bin/env zsh
# ERR_EXIT ends the shell at `return 3`, inside two functions: the shell
# exits with status 3, and the recorder's per-function EXIT traps, which run
# on the way out, do not change it.
trap 'echo "Z $?"' ZERR
setopt err_exit
f() { return 3; }
k() {
    f
    echo "k goes on (wrong)"
}
k
echo "end (wrong)"
