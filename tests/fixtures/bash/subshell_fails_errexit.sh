set -e
( false ) || echo handled
f() { ( exit 2 ) || echo "handled in f"; }
f
echo end
# Under `set -e`, a failing `( ... )` subshell whose failure the script
# handles (in an OR list) does not end the script, with or without the
# recorder: on Bash before 5.1 the recorder holds the subshell's step back
# and reads its bookkeeping files in its DEBUG trap, and a file that is not
# there must not fail the trap, which `set -e` would end the script for.
# Check it with `shellcheck -s bash`.
