#!/usr/bin/env zsh
# The cases where the caller of a failing function does return under
# ERR_RETURN, natively and so under the recorder: zsh applies ERR_RETURN in
# the caller when no ZERR trap ran for the function's last command, or when
# a trap ran after it. Each caller sets ERR_RETURN for itself, so that the
# script goes on after it.
f() { false; }
# No ZERR trap at all: ERR_RETURN applies in the caller too.
k_no_trap() { setopt localoptions errreturn; f; echo "k_no_trap goes on (wrong)"; }
k_no_trap
echo "after k_no_trap: $?"
# Still no ZERR trap: a function whose own EXIT trap ends in a failure,
# called last by a function that its caller calls. ERR_RETURN applies in
# the outer caller too.
x() { trap 'echo "x exit"; false' EXIT; false; }
k_calls_x() { setopt localoptions errreturn; x; }
k_outer() { setopt localoptions errreturn; k_calls_x; echo "k_outer goes on (wrong)"; }
k_outer
echo "after k_outer: $?"
trap 'echo "Z $?"' ZERR
# The function's own EXIT trap runs after its last command, so the
# function's status is a fresh failure in the caller: ZERR runs there
# again, and ERR_RETURN applies.
e() { trap 'echo "e exit $?"' EXIT; false; }
k_exit_trap() { setopt localoptions errreturn; e; echo "k_exit_trap goes on (wrong)"; }
k_exit_trap
echo "after k_exit_trap"
# An EXIT trap of the function whose last command fails leaves the ZERR
# done: the caller goes on.
d() { trap 'echo "d exit"; false' EXIT; false; }
k_failing_exit_trap() { setopt localoptions errreturn; d; echo "k_failing_exit_trap goes on"; }
k_failing_exit_trap
# No ZERR ran for the last command of `a` (`false` before `&&` does not
# run it), so the caller's ZERR for the status of `a` is a genuine one: the
# script's handler runs for it, and ERR_RETURN applies in the caller, whose
# own caller then goes on because that ZERR ran.
a() { false && true; }
k_genuine() { setopt localoptions errreturn; a; echo "k_genuine goes on (wrong)"; }
k_genuine
echo "after k_genuine"
echo end
