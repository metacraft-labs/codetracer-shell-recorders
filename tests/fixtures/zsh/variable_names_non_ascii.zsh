#!/usr/bin/env zsh
# Parameter names with bytes above 127, which `typeset -p` does not print in
# byte order: it compares names as C `char`s, and puts `aé` before `a`
# (zsh-recorder/recorder.zsh, `_ct_update_script_names`). The tests compare
# the `parameters` listing with the full one on this script, so the order
# must be the same. The names are made through `eval` once the locale is
# one in which `é` is a letter, so the script parses in any locale.

export LC_ALL=C.UTF-8
eval 'é=1'
z=2
E=3
eval 'école=4'
a=5
eval 'aé=6'
f() {
    eval 'local ù=7'
    local x
    print -r -- in
}
f
print -r -- done
