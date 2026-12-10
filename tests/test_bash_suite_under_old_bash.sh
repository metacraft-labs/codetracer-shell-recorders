#!/usr/bin/env bash
# Run the Bash recorder's cargo suite (crates/ct-shell-trace-writer/tests/
# bash_recording_test.rs) under an old Bash release: 4.0, 4.2 or 4.3.
#
# The Shell Recorder specification (`Recording-Backends/Shell-Recorder.md`,
# "Supported Shells") supports Bash 4.0 and newer. The recorder depends on
# trap behaviour that changed release by release between 4.0 and 5.1 (the
# line numbers of an ERR action, BASH_COMMAND inside trap actions, the
# status a trap action leaves behind, pipelines and the DEBUG trap; see
# bash-recorder/recorder.sh), so the suite that checks recordings runs on
# the floor release and on the releases in between too, not only on the
# dev shell's Bash 5: 4.0 is the floor, 4.2 is the one release whose trap
# actions share one saved status, and 4.3 the first that names a failing
# subshell in BASH_COMMAND (built at its last patch level, 4.3.48; see
# `oldBashEnv` in flake.nix).
#
# Each release is named by CT_TEST_BASH_<major>_<minor> (CT_TEST_BASH_4_0,
# CT_TEST_BASH_4_2, CT_TEST_BASH_4_3), which the Linux dev shell exports
# (`oldBashEnv` in flake.nix). As in tests/test_bash_recorder_cli.sh (T8),
# it is selected through PATH: a directory holding only a `bash` symlink is
# put first, so the recorder, the launcher, the launcher's
# `bash recorder.sh` and the tests' own `bash` all resolve to it. The test
# binary is built first with the unchanged PATH, so that no build script
# runs under the old Bash, and then run directly with the new one.
#
# Positive controls: `bash` and `env bash` through that PATH report the
# release here, and the suite's `test_bash_suite_runs_on_the_expected_bash`
# checks, with CT_TEST_EXPECT_BASH_VERSION, that the recorder and the
# launcher really ran on it.
#
# Without the release's variable the run fails on Linux, where the dev
# shell provides it, rather than skipping silently; elsewhere it is skipped
# by name.
#
# Usage: bash tests/test_bash_suite_under_old_bash.sh <release> [test-binary args...]
# where <release> is 4.0, 4.2 or 4.3, and the further arguments go to the
# test binary (for example a test name filter, or `--test-threads=4`).

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

release="${1:-}"
case "${release}" in
  4.0 | 4.2 | 4.3) ;;
  *) fail "usage: $0 <4.0|4.2|4.3> [test-binary args...] (got '${release}')" ;;
esac
shift
var="CT_TEST_BASH_${release/./_}"
old_bash="${!var:-}"

if [[ -z "${old_bash}" ]]; then
  if [[ "$(uname -s)" == Linux ]]; then
    fail "${var} is unset; run this test in the dev shell (nix develop), which exports it on Linux — it must not silently skip"
  fi
  echo "skipped: the Bash cargo suite under Bash ${release} — ${var} is unset (Linux dev shell only)"
  exit 0
fi
[[ -x "${old_bash}" ]] \
  || fail "${var}=${old_bash} is not executable"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ct-old-bash-suite-XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT
mkdir -p "${WORK_DIR}/bin"
ln -s "${old_bash}" "${WORK_DIR}/bin/bash"
OLD_PATH="${WORK_DIR}/bin:${PATH}"

# shellcheck disable=SC2016 # expanded by the Bash under test, not here
seen="$(PATH="${OLD_PATH}" bash -c 'echo "${BASH_VERSION}"')"
[[ "${seen}" == "${release}".* ]] \
  || fail "bash through ${WORK_DIR}/bin reports ${seen}, expected ${release}.*"
# shellcheck disable=SC2016 # expanded by the Bash under test, not here
seen_env="$(PATH="${OLD_PATH}" env bash -c 'echo "${BASH_VERSION}"')"
[[ "${seen_env}" == "${release}".* ]] \
  || fail "'env bash' through ${WORK_DIR}/bin reports ${seen_env}, expected ${release}.*"
echo "ok: PATH selects Bash ${seen}"

# Build the test binary (and the writer it runs) with the unchanged PATH,
# and find it in cargo's build report.
cd "${REPO_ROOT}"
test_bin="$(cargo test -p ct-shell-trace-writer --test bash_recording_test \
  --no-run --message-format=json \
  | jq -r 'select(.reason == "compiler-artifact" and .profile.test
                  and .target.name == "bash_recording_test") | .executable')"
[[ -n "${test_bin}" && -x "${test_bin}" ]] \
  || fail "cargo did not report an executable for bash_recording_test (got '${test_bin}')"

PATH="${OLD_PATH}" CT_TEST_EXPECT_BASH_VERSION="${release}." "${test_bin}" "$@"
echo "ok: the Bash cargo suite passed under Bash ${seen}"
