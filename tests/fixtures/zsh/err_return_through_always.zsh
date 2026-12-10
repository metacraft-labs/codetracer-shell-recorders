#!/usr/bin/env zsh
# ERR_RETURN in the caller of a function that ERR_RETURN leaves through an
# `always` block, with no ZERR trap of the script's: the function returns
# the failure of its try block, and its caller returns too, natively and so
# under the recorder. Each caller sets ERR_RETURN for itself, so that the
# script goes on after it. (With a ZERR trap of the script's, zsh marks the
# failure done and the caller goes on; see err_return_after_zerr.zsh.)
f() { false; }
g() { echo "g runs"; }
# The try block's own command fails.
k_cmd() {
    setopt localoptions errreturn
    { false } always { echo "k_cmd always"; }
    echo "k_cmd goes on (wrong)"
}
m_cmd() { setopt localoptions errreturn; k_cmd; echo "m_cmd goes on (wrong)"; }
m_cmd
echo "after m_cmd: $?"
# A function called in the try block fails.
k_call() {
    setopt localoptions errreturn
    { f } always { echo "k_call always"; }
    echo "k_call goes on (wrong)"
}
m_call() { setopt localoptions errreturn; k_call; echo "m_call goes on (wrong)"; }
m_call
echo "after m_call: $?"
# The always block calls a function and fails itself.
k_busy() {
    setopt localoptions errreturn
    { false } always { g; false; }
    echo "k_busy goes on (wrong)"
}
m_busy() { setopt localoptions errreturn; k_busy; echo "m_busy goes on (wrong)"; }
m_busy
echo "after m_busy: $?"
# The try/always list is the function's last command.
k_last() { setopt localoptions errreturn; echo "k_last runs"; { false } always { :; } }
m_last() { setopt localoptions errreturn; k_last; echo "m_last goes on (wrong)"; }
m_last
echo "after m_last: $?"
# In a loop: the first failure leaves the function.
k_loop() {
    setopt localoptions errreturn
    local i
    for i in 1 2; do { false } always { echo "k_loop always $i"; }; done
}
m_loop() { setopt localoptions errreturn; k_loop; echo "m_loop goes on (wrong)"; }
m_loop
echo "after m_loop: $?"
# Two callers up: ERR_RETURN leaves each of them.
n_two() { setopt localoptions errreturn; m_cmd; echo "n_two goes on (wrong)"; }
n_two
echo "after n_two: $?"
# Without ERR_RETURN in the function (the caller's is inherited, so it is
# turned off), it goes on after its always block, returns 0, and its caller
# goes on.
k_plain() {
    setopt localoptions noerrreturn
    { false } always { echo "k_plain always"; }
    echo "k_plain goes on"
}
m_plain() { setopt localoptions errreturn; k_plain; echo "m_plain goes on"; }
m_plain
echo "after m_plain: $?"
echo end
