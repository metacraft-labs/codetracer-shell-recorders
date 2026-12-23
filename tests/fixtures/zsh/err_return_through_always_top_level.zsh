#!/usr/bin/env zsh
# ERR_RETURN, no ZERR trap of the script's, and a function that ERR_RETURN
# leaves through an `always` block, called at the top level of the script:
# the function returns 1, and ERR_RETURN then ends the script with status
# 1 there, natively and so under the recorder.
setopt err_return
k() { { false } always { echo "k always"; }; echo "k goes on (wrong)"; }
k
echo "top level goes on (wrong): $?"
