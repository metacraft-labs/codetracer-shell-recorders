#!/usr/bin/env bash
# The script's own `functrace` in the forms Bash takes it: option words in
# quotes (`set -o 'functrace'`, `set "-T"`), `shopt -s -o` and `-u -o`, an
# expansion that turns it off (`set +$opt`), and `local -`, which puts the
# caller's options back as a function returns (Bash 4.4 and later; earlier
# releases refuse `-` as a name, and the function's `set` stays). A
# function takes the RETURN action set outside it when the script had
# `functrace` on as the function was called, whatever it or a function it
# calls turns on or off. The output must be plain Bash's.
trap 'echo "  R in ${FUNCNAME[0]}"' RETURN
later() { :; }
echo "quoted option words:"
set -o 'functrace'
later
set +o functrace
later
set "-T"
later
echo "an expansion turns it off:"
opt=T
set +$opt
later
echo "shopt -s -o and shopt -u -o:"
shopt -s -o functrace
later
shopt -u -o functrace
later
echo "a function turns it off, with and without local -:"
set -T
off_local() { local - 2>/dev/null; set +T; }
off_local
later
set -T
off() { set +T; }
off
later
echo "a function turns it on, with and without local -:"
on_local() { local - 2>/dev/null; set -T; }
on_local
later
on() { set -T; }
on
later
echo "a function turns it off inside a caller called with it on:"
calls_off() { off; echo "  calls_off body"; }
calls_off
later
set +T
trap - RETURN
echo end
