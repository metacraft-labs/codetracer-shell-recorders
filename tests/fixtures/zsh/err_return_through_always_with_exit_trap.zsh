#!/usr/bin/env zsh
# As err_return_through_always.zsh, with an EXIT trap of the script's in
# the function that ERR_RETURN leaves through an `always` block: zsh runs
# that trap with `$?` 0 at the end of the `always` block, and the caller
# still returns after the call, natively and so under the recorder.
k_cmd() {
    setopt localoptions errreturn
    trap 'echo "k_cmd trap"' EXIT
    { false } always { echo "k_cmd always"; }
    echo "k_cmd goes on (wrong)"
}
m_cmd() { setopt localoptions errreturn; k_cmd; echo "m_cmd goes on (wrong)"; }
m_cmd
echo "after m_cmd: $?"
n_two() { setopt localoptions errreturn; m_cmd; echo "n_two goes on (wrong)"; }
n_two
echo "after n_two: $?"
echo end
