#!/usr/bin/env bash
# The cases the Bash recorder's variable capture once got wrong, found by
# review (bash-recorder/recorder.sh, "Variable capture"). The tests record
# this script with every way of listing names and compare each with the full
# listing, and check the events and the exit status below themselves, since
# a defect both ways share (the first one) is invisible to the comparison.
#
# - Under `set -e`, a declaration command makes the next step ask
#   `declare -p` about each word of it, `declare` and `A` included, which
#   fails for a word that is no variable; that failure ended the script.
# - A brace expansion makes names that are not words of the text
#   (`brace1` to `brace3`).
# - With `functrace` off the commands of a function run no DEBUG trap, so a
#   variable without a value it declared was never noticed.
# - Bash 4.0 left a value with a space unquoted under `IFS=:` in the full
#   listing, but not in the others.
#
# shellcheck disable=SC2034 # the variables are made to be recorded, not used

set -euo pipefail
declare -A assoc=()
f() {
    local x
    local -a y=()
    unset x
    echo "in f: ${#y[@]}"
}
f

declare brace{1..3}

IFS=:
spaced="a:b c"
IFS=$' \t\n'

set +o functrace
# `export` in a function makes a global (`declare -g` needs Bash 4.2).
g() {
    export untraced_hidden
}
g
set -o functrace
echo "done"
