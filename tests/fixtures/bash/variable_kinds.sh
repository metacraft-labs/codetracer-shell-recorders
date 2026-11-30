#!/usr/bin/env bash
# Every way a script makes a variable that the Bash recorder's capture must
# see at the step after it (bash-recorder/recorder.sh, "Variable capture").
# The recorder finds the script's variables at a step from a listing of the
# visible names, and checks the names a declaration command mentions for
# the variables no listing shows: a variable declared without a value, a
# local the script unset, a nameref. The tests record this script with each
# way of listing names the Bash under test has, and compare every event
# with a recording that parses a full `declare -p` at every step
# (`_CT_BASH_RECORDER_VAR_LISTING=full`).
#
# It runs on Bash 4.0, the floor the spec supports: namerefs (Bash 4.3) are
# made through `eval` on a Bash that has them, so the script parses on 4.0.
#
# shellcheck disable=SC2034 # the variables are made to be recorded, not used

declare -i count=1
plain="a b"
Upper=1
_under=2
mixedCase=3
zed=4
arr=(one "two three")
declare -A map=([k]=v [x]="y z")

# Declared without a value: `declare -p` prints them, no listing does.
declare hidden_global
declare -a hidden_array
declare -i hidden_int hidden_second

# A name computed at run time: the recorder cannot read it from the text.
name=dyn_var
declare "$name=dynamic"
other=dyn_hidden
declare "$other"
hidden_global="has a value now"

printf -v by_printf '%s' pf
read -r by_read <<< "line"
mapfile -t lines <<< $'l1\nl2'
eval 'evaled=1'
(( arith = 7 ))
: "${defaulted:=dflt}"

has_namerefs=0
if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 3) )); then
    has_namerefs=1
    target="val"
    eval 'declare -n ref=target'
    eval 'declare -n dangling=not_yet'
    dangling=created_through_ref
fi

f() {
    local inner
    local -i li=5
    local x=1 y
    unset x
    local msg="two words" z
    eval 'local in_eval'
    if (( has_namerefs )); then
        eval 'local -n lref=plain'
    fi
    count+=1
    inner="set now"
    g_from_f=global
    y=late
}
f
f

for item in a b; do
    loop_var=$item
done

g() {
    local count=shadow
    echo "$count"
}
g

unset plain
unset Upper
echo "done"
