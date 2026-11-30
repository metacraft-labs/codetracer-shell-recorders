#!/usr/bin/env zsh
# Every kind of parameter the Zsh recorder's capture reads in its own way
# (zsh-recorder/recorder.zsh, "Variable capture"): a scalar, an integer in
# base 10 and in another base, a float, an array, and the kinds it takes
# from `typeset -p` instead (an associative array, a width, case, tie or
# uniqueness attribute, a hidden value). The tests record this script with
# the `parameters` listing and compare every event with a recording that
# parses a `typeset -p` of every parameter at every step
# (`_CT_ZSH_RECORDER_VAR_LISTING=full`).

plain="a b"
Upper=1
_under=2
mixedCase=3
integer count=1
typeset -i16 hex=255
float fl=1.5
typeset -F3 fixed=2.25
typeset -E4 sci=12.5
arr=(one 'two three' "it's" '' $'nl\nx' '$x' 'a"b' '\' '*' '~a' 'a=b' '#c' $'\t')
empty=()
typeset -A map=([k]=v [x]='y z' ['k ey']="it's")
typeset -Z5 zero=42
typeset -L3 left=abcdef
typeset -l lower=ABC
typeset -U uniq=(b a b)
typeset -T TIED tied=(p q)
typeset -H hidden=secret
export exported=yes
typeset -r ro=fixed

# A name computed at run time.
name=dyn_var
typeset "$name=dynamic"

print -v by_print pf
read -r by_read <<< "line"
[[ abc =~ b ]]

f() {
    local inner
    local -i li=5
    local x=1
    unset x
    local -a la
    count+=1
    inner="set now"
    g_from_f=global
    arr+=(more)
}
f
f

for item in a b; do
    loop_var=$item
done

g() {
    local count=shadow
    print -r -- "$count"
}
g

unset plain
unset Upper
print done
