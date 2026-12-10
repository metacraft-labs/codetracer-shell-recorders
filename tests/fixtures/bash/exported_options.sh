#!/usr/bin/env bash
# Prints which of the options that change how the recorder's own commands
# run are on as the script starts, and POSIXLY_CORRECT, which POSIX mode
# sets, and whether the programs the script starts get it (`printenv`);
# then a pipeline whose first command fails. With `pipefail` and
# `errexit` on, the script ends there, with status 1. An exported
# SHELLOPTS turns these options on as the script starts, without the
# recorder and under it alike; the output and the status must be the
# same. No command substitution, which loses its output in POSIX mode
# under the recorder on Bash 4.3.
for o in allexport errexit keyword noclobber noglob nounset pipefail posix verbose xtrace; do
    if [[ -o $o ]]; then
        echo "$o on"
    else
        echo "$o off"
    fi
done
if printenv POSIXLY_CORRECT >/dev/null; then
    echo "POSIXLY_CORRECT=${POSIXLY_CORRECT-unset}, exported"
else
    echo "POSIXLY_CORRECT=${POSIXLY_CORRECT-unset}, not exported"
fi
false | true
echo "ran on after the failing pipeline"
