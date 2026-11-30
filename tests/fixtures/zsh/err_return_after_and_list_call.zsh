#!/usr/bin/env zsh
# A function called on the left of `&&`: zsh suppresses ZERR and
# ERR_RETURN for the whole call, its own EXIT trap included, and marks no
# failure done there, whatever the trap's last command did. So the caller's
# caller runs ZERR for the status and returns under ERR_RETURN, natively and
# so under the recorder. Each outer caller prints `... returned` natively.
trap 'echo "Z $?"' ZERR
setopt err_return
d() { trap 'echo dx' EXIT; false; }
k() { d && echo never; }
m() { k; echo "m goes on (wrong)"; }
m
echo "m returned: $?"
d2() { trap 'echo dx2; false' EXIT; false; }
k2() { d2 && echo never; }
m2() { k2; echo "m2 goes on (wrong)"; }
m2
echo "m2 returned: $?"
p() { false; }
k3() { p && echo never; }
m3() { k3; echo "m3 goes on (wrong)"; }
m3
echo "m3 returned: $?"
