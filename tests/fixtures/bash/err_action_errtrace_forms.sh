#!/usr/bin/env bash
# The script's own `errtrace` as Bash changes it: by `set -E` written after
# an assignment, `command -p` or `\command`, and as `local -` (`declare -`)
# puts it back when a function returns. `p` fails inside, and as a whole:
# where the script has `errtrace` the action runs for both failures,
# elsewhere only for the second. Bash before 4.4 refuses `-` as a name (its
# message is discarded), so there the function's `set` stays. The output
# must be the script's without the recorder, on every Bash.
trap 'echo "caught $?"' ERR
p() { false; return 4; }
X=1 set -E
p
set +E
command -p set -E
p
set +E
\command set -E
p
set +E
p
set -E
g() { local - 2>/dev/null; set +E; :; }
g
p
set +E
m() { local - 2>/dev/null; set -E; :; }
m
p
set +E
d() { declare - 2>/dev/null; set -E; :; }
d
p
set +E
w() { local - 2>/dev/null; set -E; local - 2>/dev/null; set +E; :; }
w
p
set +E
echo done
