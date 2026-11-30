#!/usr/bin/env zsh
# ERR_RETURN with the script's own ZERR trap: zsh runs the ZERR trap once
# for a failing command, and the caller of a function whose last command
# failed (and ran ZERR) neither runs it again nor returns. Each caller below
# prints its `... goes on` line natively; under the recorder, whose
# per-function EXIT trap would make the function's status a fresh failure
# in the caller, each must too.
trap 'echo "Z $?"' ZERR
setopt err_return
f() { false; }
r() { return 3; }
g() { f; }
k_plain() { f; echo "k_plain goes on"; }
k_return() { r; echo "k_return goes on"; }
k_nested() { g; echo "k_nested goes on"; }
k_eval() { eval f; echo "k_eval goes on"; }
k_for() { local i; for i in 1 2; do f; done; echo "k_for goes on"; }
k_always() { { f } always { echo "always ran" }; echo "k_always goes on"; }
k_subst() { local out; out=$(f; echo "in subst"); echo "k_subst goes on: $out"; }
# The function's own EXIT trap ends in a failure, which leaves the ZERR
# done; the function is the last command of its caller, so the caller's
# own caller goes on too.
d() { trap 'echo "d exit"; false' EXIT; false; }
k_chain() { d; }
k_plain
k_return
k_nested
k_eval
k_for
k_always
k_subst
k_chain
echo "after k_chain"
# A call at the top level of the script, which the recorder sources: there
# ERR_RETURN would end the sourced file.
f
echo "top level goes on"
