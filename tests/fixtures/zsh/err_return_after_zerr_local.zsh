#!/usr/bin/env zsh
# ERR_RETURN set by the caller only, with LOCAL_OPTIONS, and a function-form
# ZERR trap set with LOCAL_TRAPS: the caller of a function whose last
# command failed goes on, as it does without the recorder.
TRAPZERR() { echo "Z $1"; }
f() { false; }
k_local() {
    setopt localoptions errreturn
    f
    echo "k_local goes on"
}
k_local_traps() {
    setopt localoptions localtraps errreturn
    trap 'echo "inner Z"' ZERR
    f
    echo "k_local_traps goes on"
}
k_local
k_local_traps
f
echo end
