#!/usr/bin/env bash
# Verify that the cross-repo gate, scripts/run-cross-repo-tests.sh, fails when
# codetracer's flow tests did not run, and prints the counter line that says
# what did run.
#
# codetracer's `bash_flow_integration` and `zsh_flow_integration` tests return
# early when they cannot find the recorder launcher (or zsh), and cargo counts
# a test that returns early as passed. Only
# CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=false turns that into a failure, and
# the gate used to leave it unset, so a run that asserted nothing reported
# "All cross-repo tests passed" (codetracer-pm issue
# 2026-11-15-shell-recorders-cross-repo-gate-passes-when-the-flow-tests-skipped).
# The rules held here are codetracer-pm spec/Testing/Cross-Repo-CI-Integration.md,
# "Downstream Breakage Responsibility" (no zero-test or skipped-test run) and
# "Test Counter Line" (the TEST-COUNTS line and its counts).
#
# Each case runs a byte-identical copy of the script in a scratch workspace and
# asserts its exit status, its last line, and the environment it gave cargo:
#
#   1. the flow tests' prerequisite is missing and the caller set nothing:
#      cargo sees CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=false, the harness
#      fails both tests, the gate fails;
#   2. the caller set the variable to `true`: the gate still gives cargo
#      `false`;
#   3. a test printed the harness's "SKIPPED (NOT VERIFIED)" marker and cargo
#      counted it as passed anyway: the gate rejects it as a skip (the log of
#      the issue's own gate-function measurement);
#   3b. the same with codetracer's other skip writer, origin_dap_gate's
#      "*** SKIPPED (NOT VERIFIED): ..." banner: rejected as a skip;
#   4. control: both tests ran and passed: the gate passes;
#   5. a binary that ran no test is rejected;
#   6. a test binary that does not compile is one failed check, not zero tests;
#   7. an ignored test is a skip and is rejected;
#   8. a usage error exits 2 and prints no counter line;
#   9. a missing codetracer checkout is one failed check and still prints the
#      counter line.
#
# Every failing run that prints cargo's log tail is also checked for a line
# beginning "test result:": the gate rewrites those, because the CI test audit
# adds up cargo's summary lines as well as TEST-COUNTS lines, and a printed
# tail would count the failed run twice.
#
# Why a stand-in `cargo`: the script's only collaborator is
# `cargo test --test <name>` in codetracer's src/db-backend, and building that
# crate needs codetracer's dev shell, its native dependencies and its sibling
# checkouts, which this guard cannot assume (it runs in `just test` and
# `just lint` with no sibling). The stand-in prints what cargo and codetracer's
# harness print, transcribed from codetracer `skip_or_fail_missing_prerequisite`
# (src/db-backend/tests/test_harness/mod.rs) and libtest's summary line, and
# records the environment it was given. The real cargo and the real harness
# are exercised by `just cross-test`, which the Cross-Repo Integration Tests
# workflow runs on every change.
#
# The provoked runs' own counter lines are never printed as they are: the CI
# test audit adds up every TEST-COUNTS line in a job's log, so a provoked
# failure would be counted against the job running this guard. A run's output
# is shown on a failure with that prefix rewritten.
#
# Wire-up: `just verify-cross-repo-gate`, run by `just test` and `just lint`.
#
# Exit codes:
#   0  every assertion held
#   1  at least one assertion failed (each failure is printed to stderr)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
GATE_SCRIPT="${REPO_ROOT}/scripts/run-cross-repo-tests.sh"

SCRATCH="$(mktemp -d)"
trap 'rm -rf "${SCRATCH}"' EXIT

checks_passed=0
checks_failed=0

fail() {
	printf 'FAIL: %s\n' "$*" >&2
	checks_failed=$((checks_failed + 1))
}

pass() {
	printf 'ok: %s\n' "$*"
	checks_passed=$((checks_passed + 1))
}

# The stand-in cargo. FAKE_CARGO_SCENARIO_<test name> picks what
# `cargo test --test <test name>` prints; FAKE_CARGO_BUILD=fail makes
# `cargo build` fail. Every `cargo test` appends the value of
# CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING it was given to FAKE_CARGO_ENV_LOG.
make_fake_cargo() {
	local bin_dir="$1"
	mkdir -p "${bin_dir}"
	cat >"${bin_dir}/cargo" <<'FAKE_CARGO'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
build)
	[[ ${FAKE_CARGO_BUILD:-ok} == ok ]] || { echo "error: could not compile" >&2; exit 101; }
	exit 0
	;;
test) ;;
*) echo "fake cargo: unexpected command: $*" >&2; exit 99 ;;
esac
[[ ${2:-} == --test ]] || { echo "fake cargo: expected --test: $*" >&2; exit 99; }
name="$3"
printf '%s=%s\n' "${name}" "${CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING-<unset>}" >>"${FAKE_CARGO_ENV_LOG}"
scenario_var="FAKE_CARGO_SCENARIO_${name}"
scenario="${!scenario_var:-ran}"
test_fn="test_${name}"
summary() { printf '\ntest result: %s. %d passed; %d failed; %d ignored; 0 measured; 0 filtered out; finished in 0.01s\n\n' "$@"; }
skip_banner() {
	printf '\n*** SKIPPED (NOT VERIFIED) *** %s: the recorder is not found.\n' "${test_fn}"
	printf '*** Remedy: check out the codetracer-shell-recorders sibling.\n'
	printf '*** This test asserted NOTHING. Set CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=false to make a missing prerequisite fail instead.\n\n'
}
case "${scenario}" in
ran)
	printf 'running 1 test\ntest %s ... ok\n' "${test_fn}"
	summary ok 1 0 0
	;;
missing-prereq)
	# skip_or_fail_missing_prerequisite: graceful unless the variable is
	# false/0/no (case-insensitive, trimmed).
	v="$(printf '%s' "${CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING-}" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
	printf 'running 1 test\n'
	if [[ ${v} == false || ${v} == 0 || ${v} == no ]]; then
		printf "thread '%s' panicked: %s: MISSING PREREQUISITE: the recorder is not found.\n" "${test_fn}" "${test_fn}"
		printf 'test %s ... FAILED\n' "${test_fn}"
		summary FAILED 0 1 0
		exit 101
	fi
	skip_banner
	printf 'test %s ... ok\n' "${test_fn}"
	summary ok 1 0 0
	;;
marker-anyway)
	printf 'running 1 test\n'
	skip_banner
	printf 'test %s ... ok\n' "${test_fn}"
	summary ok 1 0 0
	;;
dap-marker-anyway)
	# common::origin_dap_gate::skip_banner, codetracer's second skip writer.
	printf 'running 1 test\n'
	printf 'SKIPPED: %s: the origin DAP prerequisite is unavailable\n' "${test_fn}"
	printf '*** SKIPPED (NOT VERIFIED): this test asserted NOTHING. Set CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=false (or CODETRACER_REQUIRE_ORIGIN_DAP=1) to make a missing prerequisite fail instead.\n'
	printf 'test %s ... ok\n' "${test_fn}"
	summary ok 1 0 0
	;;
no-tests)
	printf 'running 0 tests\n'
	summary ok 0 0 0
	;;
compile-error)
	printf 'error[E0425]: cannot find function `find_bash_recorder` in module `test_harness`\n'
	printf 'error: could not compile `db-backend` (test "%s") due to 1 previous error\n' "${name}"
	exit 101
	;;
ignored)
	printf 'running 1 test\ntest %s ... ignored\n' "${test_fn}"
	summary ok 0 0 1
	;;
*) echo "fake cargo: unknown scenario ${scenario}" >&2; exit 99 ;;
esac
FAKE_CARGO
	chmod +x "${bin_dir}/cargo"
}

make_fake_cargo "${SCRATCH}/bin"

# Run the gate in a fresh scratch workspace:
#   run_gate <case> <with-codetracer: yes|no> [VAR=value ...] -- [script args]
# Sets RUN_STATUS, RUN_OUTPUT (combined stdout+stderr), RUN_LAST (last line)
# and RUN_ENV (the stand-in cargo's environment log).
run_gate() {
	local case_name="$1"
	local with_codetracer="$2"
	shift 2
	local -a extra_env=()
	while [[ $# -gt 0 && $1 != -- ]]; do
		extra_env+=("$1")
		shift
	done
	[[ ${1:-} == -- ]] && shift

	local ws="${SCRATCH}/${case_name}"
	mkdir -p "${ws}/codetracer-shell-recorders/scripts"
	cp "${GATE_SCRIPT}" "${ws}/codetracer-shell-recorders/scripts/run-cross-repo-tests.sh"
	if [[ ${with_codetracer} == yes ]]; then
		mkdir -p "${ws}/codetracer/src/db-backend"
		: >"${ws}/codetracer/src/db-backend/Cargo.toml"
	fi
	local env_log="${ws}/cargo-env.log"
	: >"${env_log}"

	RUN_STATUS=0
	RUN_OUTPUT="$(
		env -u CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING -u METACRAFT_WORKSPACE_ROOT \
			PATH="${SCRATCH}/bin:${PATH}" CT_DEV_SHELL=1 FAKE_CARGO_ENV_LOG="${env_log}" \
			"${extra_env[@]}" \
			bash "${ws}/codetracer-shell-recorders/scripts/run-cross-repo-tests.sh" "$@" 2>&1
	)" || RUN_STATUS=$?
	RUN_LAST="$(printf '%s\n' "${RUN_OUTPUT}" | tail -n 1)"
	RUN_ENV="$(cat "${env_log}")"
}

# Show a provoked run's output with its counter line defused (see header).
show_run() {
	printf '%s\n' "${RUN_OUTPUT}" | sed 's/^TEST-COUNTS:/[provoked run] counts:/' | sed 's/^/    | /' >&2
}

expect_status() {
	local case_name="$1" want="$2"
	if [[ ${RUN_STATUS} -eq ${want} ]]; then
		pass "${case_name}: exit status ${want}"
	else
		fail "${case_name}: exit status ${RUN_STATUS}, expected ${want}"
		show_run
	fi
}

expect_last_line() {
	local case_name="$1" want="$2"
	if [[ ${RUN_LAST} == "${want}" ]]; then
		pass "${case_name}: last line reports ${want#TEST-COUNTS: }"
	else
		fail "${case_name}: last line is '${RUN_LAST}', expected '${want}'"
		show_run
	fi
}

expect_env() {
	local case_name="$1" want="$2"
	if [[ ${RUN_ENV} == "${want}" ]]; then
		pass "${case_name}: cargo got CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=false"
	else
		fail "${case_name}: cargo got '${RUN_ENV//$'\n'/, }', expected '${want//$'\n'/, }'"
	fi
}

expect_no_success_claim() {
	local case_name="$1"
	if grep -q 'All cross-repo tests passed' <<<"${RUN_OUTPUT}"; then
		fail "${case_name}: the gate claimed all cross-repo tests passed"
		show_run
	else
		pass "${case_name}: no success claim"
	fi
}

# A failing run prints cargo's log tail; its summary lines must not reach the
# job log as they are (see header).
expect_no_raw_summary() {
	local case_name="$1"
	if grep -q '^test result:' <<<"${RUN_OUTPUT}"; then
		fail "${case_name}: output carries a line beginning 'test result:'"
		show_run
	else
		pass "${case_name}: no raw cargo summary line in the output"
	fi
}

both_false=$'bash_flow_integration=false\nzsh_flow_integration=false'
both_tests=(FAKE_CARGO_SCENARIO_bash_flow_integration FAKE_CARGO_SCENARIO_zsh_flow_integration)

# 1. The issue's end-to-end case: no launcher where the tests look, caller
#    environment clean.
run_gate missing-prereq yes "${both_tests[0]}=missing-prereq" "${both_tests[1]}=missing-prereq" -- all
expect_status "missing prerequisite" 1
expect_env "missing prerequisite" "${both_false}"
expect_no_success_claim "missing prerequisite"
expect_last_line "missing prerequisite" "TEST-COUNTS: executed=2 passed=0 failed=2 skipped=0"
expect_no_raw_summary "missing prerequisite"

# 2. A caller's permissive value does not reopen the hole.
run_gate caller-true yes CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=true \
	"${both_tests[0]}=missing-prereq" "${both_tests[1]}=missing-prereq" -- all
expect_status "caller sets the variable to true" 1
expect_env "caller sets the variable to true" "${both_false}"
expect_last_line "caller sets the variable to true" "TEST-COUNTS: executed=2 passed=0 failed=2 skipped=0"

# 3. A skip marker in a log cargo reports as passed (the issue's gate-function
#    measurement): rejected even if the harness ignored the variable.
run_gate marker-anyway yes "${both_tests[0]}=marker-anyway" "${both_tests[1]}=marker-anyway" -- all
expect_status "skipped test counted as passed by cargo" 1
expect_no_success_claim "skipped test counted as passed by cargo"
expect_last_line "skipped test counted as passed by cargo" "TEST-COUNTS: executed=0 passed=0 failed=0 skipped=2"
expect_no_raw_summary "skipped test counted as passed by cargo"

# 3b. codetracer's other skip writer (origin_dap_gate) and its shorter banner.
run_gate dap-marker-anyway yes "${both_tests[0]}=dap-marker-anyway" -- bash-flow
expect_status "origin_dap_gate skip counted as passed by cargo" 1
expect_no_success_claim "origin_dap_gate skip counted as passed by cargo"
expect_last_line "origin_dap_gate skip counted as passed by cargo" "TEST-COUNTS: executed=0 passed=0 failed=0 skipped=1"
expect_no_raw_summary "origin_dap_gate skip counted as passed by cargo"

# 4. Control: both tests ran.
run_gate ran yes -- all
expect_status "control: both tests ran" 0
expect_env "control: both tests ran" "${both_false}"
if grep -q 'All cross-repo tests passed' <<<"${RUN_OUTPUT}"; then
	pass "control: both tests ran: success reported"
else
	fail "control: both tests ran: no success reported"
	show_run
fi
expect_last_line "control: both tests ran" "TEST-COUNTS: executed=2 passed=2 failed=0 skipped=0"

# 5. A binary that ran no test.
run_gate no-tests yes "${both_tests[1]}=no-tests" -- all
expect_status "binary ran no test" 1
expect_no_success_claim "binary ran no test"
expect_last_line "binary ran no test" "TEST-COUNTS: executed=1 passed=1 failed=0 skipped=0"
expect_no_raw_summary "binary ran no test"

# 6. A test binary that does not compile is a failed check.
run_gate compile-error yes "${both_tests[0]}=compile-error" -- all
expect_status "test binary does not compile" 1
expect_last_line "test binary does not compile" "TEST-COUNTS: executed=2 passed=1 failed=1 skipped=0"

# 7. An ignored test is a skip.
run_gate ignored yes "${both_tests[0]}=ignored" -- bash-flow
expect_status "ignored test" 1
expect_no_success_claim "ignored test"
expect_last_line "ignored test" "TEST-COUNTS: executed=0 passed=0 failed=0 skipped=1"
expect_no_raw_summary "ignored test"

# 8. A usage error prints no counter line.
run_gate usage yes -- bogus-selector
expect_status "unknown selector" 2
if grep -q '^TEST-COUNTS:' <<<"${RUN_OUTPUT}"; then
	fail "unknown selector: printed a counter line"
	show_run
else
	pass "unknown selector: no counter line"
fi

# 9. No codetracer checkout: a failed prerequisite, still counted.
run_gate no-codetracer no -- all
expect_status "no codetracer checkout" 1
expect_last_line "no codetracer checkout" "TEST-COUNTS: executed=1 passed=0 failed=1 skipped=0"
if [[ -z ${RUN_ENV} ]]; then
	pass "no codetracer checkout: cargo test never ran"
else
	fail "no codetracer checkout: cargo test ran: ${RUN_ENV}"
fi

printf 'TEST-COUNTS: executed=%d passed=%d failed=%d skipped=0\n' \
	"$((checks_passed + checks_failed))" "${checks_passed}" "${checks_failed}"
[[ ${checks_failed} -eq 0 ]]
