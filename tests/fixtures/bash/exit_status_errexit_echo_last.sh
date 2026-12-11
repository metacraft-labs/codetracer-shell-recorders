#!/usr/bin/env bash
# Stops at a failing pipeline whose last command is an `echo`, under
# `set -eo pipefail`: the pipeline has the status of `false`, 1, and `errexit`
# ends the script there, after `piped`. Before Bash 5.1, a child process
# started from the DEBUG trap of the `echo` would take the place of `false` in
# the pipeline's statuses, and the script would run on with status 0.
set -eo pipefail
# shellcheck disable=SC2216 # nothing is read from the pipe: it is there for its statuses
false | echo piped
echo "not reached"
