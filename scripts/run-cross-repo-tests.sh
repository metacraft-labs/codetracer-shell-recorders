#!/usr/bin/env bash
# run-cross-repo-tests.sh -- Build ct-shell-trace-writer from this repo and
# run integration tests defined in the sibling codetracer repo.
#
# The script expects a workspace layout where both repos live side-by-side:
#
#   <workspace-root>/
#     codetracer/                        (the main codetracer repo)
#     codetracer-shell-recorders/        (this repo)
#
# Usage:
#   ./scripts/run-cross-repo-tests.sh [test-selector ...]
#
# Test selectors:
#   bash-flow     Run the Bash flow integration test
#   zsh-flow      Run the Zsh flow integration test
#   all           Run all tests (default)
#
# Environment variables:
#   METACRAFT_WORKSPACE_ROOT
#       Path to the metacraft workspace root containing both repos.
#       Falls back to auto-detection via ../codetracer if unset.
#
# Outcome:
#   The script is a required gate, so a test that did not run never counts as
#   a pass (codetracer-pm spec/Testing/Cross-Repo-CI-Integration.md,
#   "Downstream Breakage Responsibility"). It runs cargo with
#   CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=false, so codetracer's test
#   harness fails a test whose prerequisite (the recorder launcher, zsh) is
#   missing instead of returning early as a pass, and it rejects a log that
#   still carries codetracer's "SKIPPED (NOT VERIFIED)" marker or that
#   reports no executed test. Its last line is
#     TEST-COUNTS: executed=N passed=N failed=N skipped=N
#   summed over the selected test binaries (spec "Test Counter Line"); the
#   cargo output itself goes to target/cross-test-logs/ and is printed only
#   on a failure.
#
# Exit codes:
#   0  every selected test binary ran tests and all of them passed
#   1  a test failed or skipped, a binary ran no test, or a prerequisite of
#      the run (cargo, the codetracer checkout, the trace writer build) is
#      missing or broken
#   2  usage error (unknown option or selector); no counter line is printed
#
# Examples:
#   ./scripts/run-cross-repo-tests.sh              # runs all tests
#   ./scripts/run-cross-repo-tests.sh bash-flow     # runs only Bash flow test
#   ./scripts/run-cross-repo-tests.sh zsh-flow      # runs only Zsh flow test

set -euo pipefail

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

readonly SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

_log() { printf "[cross-test] %s\n" "$*"; }
_warn() { printf "[cross-test] WARN: %s\n" "$*" >&2; }
_err() { printf "[cross-test] ERROR: %s\n" "$*" >&2; }

# ---------------------------------------------------------------------------
# Workspace detection
# ---------------------------------------------------------------------------

detect_codetracer_repo() {
	local candidate=""

	if [[ -n ${METACRAFT_WORKSPACE_ROOT:-} ]]; then
		candidate="${METACRAFT_WORKSPACE_ROOT}/codetracer"
		if [[ -d ${candidate} ]]; then
			printf "[cross-test] Detected codetracer repo via METACRAFT_WORKSPACE_ROOT: %s\n" "${candidate}" >&2
			echo "${candidate}"
			return 0
		fi
		_warn "METACRAFT_WORKSPACE_ROOT is set (${METACRAFT_WORKSPACE_ROOT}) but ${candidate} does not exist"
	fi

	# Fallback: sibling directory relative to this repo
	candidate="$(cd "${REPO_ROOT}/.." && pwd)/codetracer"
	if [[ -d ${candidate} ]]; then
		printf "[cross-test] Detected codetracer repo as sibling directory: %s\n" "${candidate}" >&2
		echo "${candidate}"
		return 0
	fi

	return 1
}

# ---------------------------------------------------------------------------
# Log file management
# ---------------------------------------------------------------------------

readonly LOG_DIR="${REPO_ROOT}/target/cross-test-logs"

ensure_log_dir() {
	mkdir -p "${LOG_DIR}"
}

log_path_for() {
	local test_name="$1"
	local timestamp
	timestamp="$(date +%Y%m%d-%H%M%S)"
	echo "${LOG_DIR}/${test_name}-${timestamp}.log"
}

print_log_on_failure() {
	local log_file="$1"
	if [[ -f ${log_file} ]]; then
		local file_size
		file_size="$(du -h "${log_file}" | cut -f1)"
		_err "Full log (${file_size}): ${log_file}"
		# Print last 50 lines for quick diagnosis. cargo's own summary lines
		# are rewritten so that the CI test audit, which adds up every
		# "test result:" line and every TEST-COUNTS line in a job's log,
		# counts this run once, from the TEST-COUNTS line (codetracer-pm
		# spec/Testing/Cross-Repo-CI-Integration.md "Test Counter Line").
		_err "--- Last 50 lines ---"
		tail -50 "${log_file}" | sed 's/^test result:/[log] test result:/' >&2
		_err "--- End of log snippet ---"
	fi
}

# The marker codetracer's tests print when a test returns early because a
# prerequisite is missing. cargo tallies such a test as passed, so the marker
# is the only trace of the skip in the log. codetracer has two writers of it,
# and this is the part their banners share, printed once per skip:
#   `skip_or_fail_missing_prerequisite` (src/db-backend/tests/test_harness/mod.rs)
#     prints "*** SKIPPED (NOT VERIFIED) *** <test>: <what>."
#   `skip_banner` (src/db-backend/tests/common/origin_dap_gate.rs)
#     prints "*** SKIPPED (NOT VERIFIED): this test asserted NOTHING. ..."
readonly SKIP_MARKER='SKIPPED (NOT VERIFIED)'

# Totals over every test binary run so far, printed by print_test_counts.
TOTAL_PASSED=0
TOTAL_FAILED=0
TOTAL_SKIPPED=0

# Print "passed failed skipped" for one cargo test log.
#
# passed and failed are the sums of cargo's "test result:" lines; ignored
# tests did not run and count as skipped. A test that printed SKIP_MARKER was
# tallied by cargo as passed although it asserted nothing, so it moves from
# passed to skipped. A log with no "test result:" line at all (the test
# binary did not compile, or cargo died before running it) is one failed
# check when cargo failed, so a broken build is never reported as zero tests.
count_tests_in_log() {
	local log_file="$1"
	local cargo_exit="$2"
	awk -v marker="${SKIP_MARKER}" -v cargo_exit="${cargo_exit}" '
		function field_before(word,    i, n) {
			for (i = 2; i <= NF; i++) {
				if ($i == word) {
					n = $(i - 1)
					gsub(/[^0-9]/, "", n)
					return n + 0
				}
			}
			return 0
		}
		/^test result:/ {
			results++
			passed += field_before("passed;")
			failed += field_before("failed;")
			ignored += field_before("ignored;")
		}
		index($0, marker) { markers++ }
		END {
			if (results == 0 && cargo_exit != 0) {
				failed = 1
			}
			skipped_passes = markers
			if (skipped_passes > passed) {
				skipped_passes = passed
			}
			printf "%d %d %d\n", passed - skipped_passes, failed, ignored + markers
		}
	' "${log_file}"
}

# Add one binary's counts to the totals and decide whether it passed.
#
# A binary is accepted only when cargo exited 0, at least one test passed,
# and nothing failed or skipped. Every rejection prints the log, because the
# log is otherwise kept only in target/cross-test-logs/.
judge_test_log() {
	local log_file="$1"
	local display_name="$2"
	local cargo_exit="$3"
	local passed failed skipped
	read -r passed failed skipped < <(count_tests_in_log "${log_file}" "${cargo_exit}")

	TOTAL_PASSED=$((TOTAL_PASSED + passed))
	TOTAL_FAILED=$((TOTAL_FAILED + failed))
	TOTAL_SKIPPED=$((TOTAL_SKIPPED + skipped))
	_log "  ${display_name}: passed=${passed} failed=${failed} skipped=${skipped}"

	local reason=""
	if [[ ${cargo_exit} -ne 0 ]]; then
		reason="FAILED (exit code ${cargo_exit})"
	elif [[ ${failed} -gt 0 ]]; then
		reason="FAILED (${failed} failed test(s))"
	elif [[ ${skipped} -gt 0 ]]; then
		reason="skipped ${skipped} test(s); a required gate does not accept a skip as a pass"
	elif [[ ${passed} -eq 0 ]]; then
		reason="ran no tests; refusing to treat as success"
	fi
	if [[ -n ${reason} ]]; then
		_err "${display_name} ${reason}"
		print_log_on_failure "${log_file}"
		return 1
	fi
	return 0
}

# The counter line of codetracer-pm spec/Testing/Cross-Repo-CI-Integration.md
# "Test Counter Line": executed is passed + failed, and skips are not
# executed. Printed as the last line on success and on failure alike.
print_test_counts() {
	printf "TEST-COUNTS: executed=%d passed=%d failed=%d skipped=%d\n" \
		"$((TOTAL_PASSED + TOTAL_FAILED))" "${TOTAL_PASSED}" "${TOTAL_FAILED}" "${TOTAL_SKIPPED}"
}

# A prerequisite of the whole run is missing or broken before any test ran:
# count it as one failed check, print the counter line and fail.
_die_prerequisite() {
	_err "$@"
	TOTAL_FAILED=$((TOTAL_FAILED + 1))
	print_test_counts
	exit 1
}

# A usage error: no check ran, so no counter line (spec "Test Counter Line").
_die_usage() {
	_err "$@"
	exit 2
}

# ---------------------------------------------------------------------------
# Build ct-shell-trace-writer
# ---------------------------------------------------------------------------

build_trace_writer() {
	_log "Building ct-shell-trace-writer from ${REPO_ROOT} ..."
	(cd "${REPO_ROOT}" && cargo build) || _die_prerequisite "cargo build failed in ${REPO_ROOT}"
	_log "ct-shell-trace-writer built successfully"
}

# ---------------------------------------------------------------------------
# Test runners
# ---------------------------------------------------------------------------

run_cargo_test() {
	local test_name="$1"
	local display_name="$2"
	local log_file="$3"

	_log "Running ${display_name} ..."
	_log "  cargo test --test ${test_name} -- --nocapture"
	_log "  cwd: ${DB_BACKEND_DIR}"
	_log "  log: ${log_file}"

	local exit_code=0
	(
		cd "${DB_BACKEND_DIR}"

		# db-backend's build.rs regenerates the native recorder's C sources
		# with ct_emulator/build_native_api.sh. By default it wraps that
		# script in `repro exec <native-recorder>`, which needs `repro` on
		# PATH and a full nested activation of the recorder's environment.
		# Codetracer's own Linux builds (scripts/build-once.sh, the Nix
		# package, and the CI jobs that build db-backend) set
		# CODETRACER_DB_BACKEND_SKIP_DIRENV=1 instead, so the script runs
		# with the nim/nimble already on PATH, and point
		# CT_EMULATOR_EXTRA_NIM_PATHS at codetracer's vendored nim-stew and
		# nim-results so `nim c` resolves `stew` and `results` without a
		# nimble package store. Codetracer's dev shell, which the cargo test
		# below runs in, provides nim and nimble. A caller's own values win.
		export CODETRACER_DB_BACKEND_SKIP_DIRENV="${CODETRACER_DB_BACKEND_SKIP_DIRENV:-1}"

		# The flow tests return early, and cargo counts them as passed, when
		# they cannot find the recorder launcher or zsh, unless this variable
		# says a missing prerequisite is mandatory. This is a required gate,
		# so it is mandatory here, locally and in CI alike, and a caller's
		# value does not override it: a developer without the sibling gets
		# the harness's failure and its remedy instead of an empty pass.
		export CODETRACER_ALLOW_GRACEFUL_TEST_SKIPPING=false
		if [[ -z ${CT_EMULATOR_EXTRA_NIM_PATHS:-} ]]; then
			export CT_EMULATOR_EXTRA_NIM_PATHS="${CODETRACER_REPO}/libs/nim-stew/stew:${CODETRACER_REPO}/libs/nim-stew:${CODETRACER_REPO}/libs/nim-result"
		fi

		# db-backend is codetracer's code, so it is compiled and tested in
		# codetracer's own dev shell: that shell carries the toolchain and the
		# native dependencies (capnproto, tree-sitter grammars, ...) the
		# codetracer revision under test was written against. This repo's
		# dev shell is not a substitute even though it has a cargo and a
		# capnp: its Rust is the one rust-toolchain.toml pins for this
		# repository, and codetracer's tests can require a newer one (they
		# call std's File::lock, stable only since Rust 1.89). Codetracer's
		# dev shell marks itself with CT_DEV_SHELL=1 (its ci-base.nix), so a
		# caller already inside it runs cargo directly and anyone else enters
		# it.
		if [[ ${CT_DEV_SHELL:-} == 1 ]]; then
			cargo test --test "${test_name}" -- --nocapture
		else
			nix develop "${CODETRACER_REPO}" --command \
				cargo test --test "${test_name}" -- --nocapture
		fi
	) >"${log_file}" 2>&1 || exit_code=$?

	if ! judge_test_log "${log_file}" "${display_name}" "${exit_code}"; then
		return 1
	fi

	_log "${display_name} PASSED"
	return 0
}

run_bash_flow() {
	local log_file
	log_file="$(log_path_for bash-flow)"
	run_cargo_test "bash_flow_integration" "Bash flow integration test" "${log_file}"
}

run_zsh_flow() {
	local log_file
	log_file="$(log_path_for zsh-flow)"
	run_cargo_test "zsh_flow_integration" "Zsh flow integration test" "${log_file}"
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------

parse_args() {
	SELECTORS=()
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--help | -h)
			sed -n '2,/^set -euo pipefail$/p' "${BASH_SOURCE[0]}" | grep '^#' | sed 's/^# \?//'
			exit 0
			;;
		-*)
			_die_usage "Unknown option: '$1'. Use --help for usage."
			;;
		*)
			SELECTORS+=("$1")
			shift
			;;
		esac
	done
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

main() {
	parse_args "$@"

	if [[ ${#SELECTORS[@]} -eq 0 ]]; then
		SELECTORS=("all")
	fi

	# Resolve selectors before anything runs, so an unknown selector is a
	# usage error (exit 2, no counter line) rather than a failed run.
	local run_bash=false
	local run_zsh=false

	for sel in "${SELECTORS[@]}"; do
		case "${sel}" in
		bash-flow) run_bash=true ;;
		zsh-flow) run_zsh=true ;;
		all)
			run_bash=true
			run_zsh=true
			;;
		*) _die_usage "Unknown test selector: '${sel}'. Valid: bash-flow, zsh-flow, all" ;;
		esac
	done

	# Environment check
	if ! command -v cargo >/dev/null 2>&1; then
		_die_prerequisite "cargo is required but not found. Are you in the Nix dev shell?"
	fi
	if ! command -v zsh >/dev/null 2>&1; then
		_warn "zsh not found; the zsh-flow test will fail (missing prerequisites are mandatory here)"
	fi

	# Detect workspace
	CODETRACER_REPO="$(detect_codetracer_repo)" ||
		_die_prerequisite "Cannot locate the codetracer repo. Set METACRAFT_WORKSPACE_ROOT or ensure ../codetracer exists."

	DB_BACKEND_DIR="${CODETRACER_REPO}/src/db-backend"
	if [[ ! -f "${DB_BACKEND_DIR}/Cargo.toml" ]]; then
		_die_prerequisite "Expected Cargo.toml at ${DB_BACKEND_DIR}/Cargo.toml -- is the codetracer repo intact?"
	fi

	ensure_log_dir

	# Build the trace writer first (the flow tests need it)
	build_trace_writer

	local failures=0

	if ${run_bash}; then
		run_bash_flow || ((failures++)) || true
	fi

	if ${run_zsh}; then
		run_zsh_flow || ((failures++)) || true
	fi

	echo ""
	if [[ ${failures} -gt 0 ]]; then
		_err "${failures} test suite(s) failed."
		print_test_counts
		exit 1
	fi

	_log "All cross-repo tests passed."
	print_test_counts
}

main "$@"
