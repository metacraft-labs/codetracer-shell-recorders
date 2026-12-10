#!/usr/bin/env bash
# Verify that the Bash recorder runs no `[[ =~ ]]`.
#
# Bash keeps one BASH_REMATCH, global, which every `=~` replaces (a failed
# match empties it), and before Bash 5.1 the array is read-only, so it could
# not be saved and put back either. The recorder runs between any two
# commands of the script, so a match of its own would change the array the
# script reads next: `[[ abc =~ (b) ]]; echo "${BASH_REMATCH[1]}"` printed a
# recorder's capture instead of `b`. bash-recorder/recorder.sh matches with
# `case` and `[[ == ]]` globs and cuts with parameter expansions instead (see
# "Reading the text of a command" there).
# See: https://www.gnu.org/software/bash/manual/html_node/Conditional-Constructs.html
#
# The recording tests (`test_bash_script_bash_rematch_is_kept` and
# `test_bash_script_bash_rematch_is_kept_after_exit_and_trap_break` in
# crates/ct-shell-trace-writer/tests/bash_recording_test.rs) catch a `=~` in
# the paths their fixtures reach; this catches one anywhere in the file.
#
# The check: no line of bash-recorder/recorder.sh, outside a comment, holds
# `=~` as a word of its own (`[[` needs blanks around its operators). A line
# whose first word starts with `#` is a comment, and so is the rest of a line
# from a blank and a `#`. A comment may name the operator, as the recorder's
# do to say why it is not used.
#
# Positive controls: the same check finds the operator in a sample that
# holds it, at the start of a continued line too, and finds none in a sample
# that only names it in comments.
#
# Wire-up: `just verify-bash-recorder-has-no-regex-match`, run by `just lint`.
#
# Usage: bash tests/verify-bash-recorder-has-no-regex-match.sh [file...]
# (default: bash-recorder/recorder.sh)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

# Print `<file>:<line>: <text>` for each line of the files "$@" that uses
# `=~` outside a comment.
regex_matches() {
  awk '
    /^[[:space:]]*#/ { next }
    {
      code = $0
      sub(/[[:space:]]#.*$/, "", code)
      if (code ~ /(^|[[:space:]])=~([[:space:]]|$)/) print FILENAME ":" FNR ": " $0
    }
  ' "$@"
}

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ct-no-regex-XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

cat >"${WORK_DIR}/clean.sh" <<'EOF'
# a comment that names `=~`
x=1 # and one after code: [[ $x =~ y ]]
[[ "$a" == b ]] && echo "a=~b"
    # an indented comment, [[ $a =~ b ]]
EOF
cat >"${WORK_DIR}/dirty.sh" <<'EOF'
if [[ "$_ct_command" =~ $_ct_exit_re ]]; then
[[ "$a" \
=~ b ]]
EOF
[[ -z "$(regex_matches "${WORK_DIR}/clean.sh")" ]] \
  || fail "positive control: the check finds a regex match in comments: $(regex_matches "${WORK_DIR}/clean.sh")"
[[ "$(regex_matches "${WORK_DIR}/dirty.sh" | wc -l)" -eq 2 ]] \
  || fail "positive control: the check must find both matches in the sample, found: $(regex_matches "${WORK_DIR}/dirty.sh")"
echo "ok: positive controls (a match in code is found, one named in a comment is not)"

if (($# == 0)); then
  set -- "${REPO_ROOT}/bash-recorder/recorder.sh"
fi
for file in "$@"; do
  [[ -f "${file}" ]] || fail "${file} does not exist"
done
found="$(regex_matches "$@")"
if [[ -n "${found}" ]]; then
  echo "${found}" >&2
  fail "the Bash recorder must not run [[ =~ ]], which replaces the script's BASH_REMATCH; match with case or [[ == ]] globs"
fi
echo "ok: no [[ =~ ]] in $*"
