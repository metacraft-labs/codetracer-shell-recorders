#!/usr/bin/env zsh
# ERR_RETURN, a function with an EXIT trap of the script's that ERR_RETURN
# leaves through an `always` block, called at the top level of the script:
# ERR_RETURN then ends the script with status 1, natively and so under the
# recorder.
setopt err_return
k() { trap 'echo "k trap"' EXIT; { false } always { echo "k always"; }; echo "k goes on (wrong)"; }
k
echo "top level goes on (wrong): $?"
