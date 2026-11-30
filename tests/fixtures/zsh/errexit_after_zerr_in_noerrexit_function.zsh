#!/usr/bin/env zsh
# ERR_EXIT, turned off with LOCAL_OPTIONS in a function whose last command
# fails: the ZERR trap runs there, and the shell does not exit when the
# function returns its status to the caller, which has ERR_EXIT back on.
trap 'echo "Z $?"' ZERR
setopt err_exit
f() {
    setopt localoptions noerrexit
    false
}
k() { f; echo "k goes on"; }
k
echo end
