#!/usr/bin/env bash
# Verify that the step-cost benchmark, tests/bench_recorder_step_cost.sh
# (`just bench`), measures every run it reports and fails only on its cost
# bound.
#
# The benchmark times a loop directly, under each recorder alone, and through
# each launcher, and fails when a recorded step costs more than
# CT_BENCH_MAX_MS_PER_STEP milliseconds over the direct run. Any other
# failure stops it before it has measured what it reports, and the red
# benchmark step then reads as a slow machine. That happened when the Bash
# recorder began to require a scratch directory of whoever runs recorder.sh
# directly: the benchmark ran it without one, the recorder refused to start,
# and `just bench` stopped at its first Bash measurement, never reaching Zsh.
# CI runs the benchmark only for `main` and `dev`, so this check runs in
# `just test`, to catch such a failure before a change gets there.
#
# The benchmark is run on a short loop (CT_BENCH_ITERATIONS), in a TMPDIR of
# its own, with:
#
#   1. a bound no step can reach: it passes, prints the figures of every run
#      it times (direct, recorder alone, launcher, launcher with 1000 more
#      environment variables) for Bash, and for Zsh when Zsh is installed,
#      and leaves nothing behind in its TMPDIR;
#   2. a bound of 0 ms: it fails, the failure is the bound's (on the first
#      run it checks, the Bash recorder alone), and it leaves nothing behind.
#
# The launcher runs record with the trace writer built here, named to the
# launchers through CODETRACER_{BASH,ZSH}_RECORDER_TRACE_WRITER, as in
# tests/test_bash_recorder_cli.sh: the launchers' own lookup prefers a
# release build, which may be left over from another revision.
#
# Wire-up: `just verify-bench`, run by `just test`.
#
# Usage: bash tests/verify-bench-fails-only-on-the-cost-bound.sh
#
# Exit codes:
#   0  every assertion held
#   1  at least one assertion failed (each failure is printed to stderr)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
BENCH="${REPO_ROOT}/tests/bench_recorder_step_cost.sh"

# Long enough for every run to record a few hundred steps, short enough that
# the benchmark takes seconds. The figures of so short a loop carry more of
# each run's start-up per step; the bounds used here do not depend on them.
ITERATIONS=100
# A bound in milliseconds per step that no recorded step comes near.
UNREACHABLE_MS=1000000

SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/ct-verify-bench-XXXXXX")"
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

# Print a file of a benchmark run to stderr, indented, so that the run's own
# `FAIL:` lines are not taken for this script's.
show() {
  if [[ -s "$1" ]]; then
    sed 's/^/    | /' "$1" >&2
  else
    echo "    (nothing)" >&2
  fi
}

# Build the trace writer and name it to both launchers (see the header).
# Cargo's build report names the executable it built, wherever
# CARGO_TARGET_DIR puts it.
TRACE_WRITER="$(
  cd "${REPO_ROOT}" &&
    cargo build --quiet --message-format=json |
    jq -r 'select(.reason == "compiler-artifact" and .target.name == "ct-shell-trace-writer" and .executable != null) | .executable'
)"
if [[ -z "${TRACE_WRITER}" || ! -x "${TRACE_WRITER}" ]]; then
  echo "FAIL: cargo build reported no ct-shell-trace-writer executable (got '${TRACE_WRITER}')" >&2
  exit 1
fi
export CODETRACER_BASH_RECORDER_TRACE_WRITER="${TRACE_WRITER}"
export CODETRACER_ZSH_RECORDER_TRACE_WRITER="${TRACE_WRITER}"

# run_bench <name> <bound>: run the benchmark on the short loop with a bound
# of <bound> ms per step, in an empty TMPDIR of its own. Leaves its stdout,
# stderr and TMPDIR in ${SCRATCH}/<name>.out, .err and .tmp, and its exit
# status in `bench_status`.
run_bench() {
  local name="$1" bound="$2"
  mkdir "${SCRATCH}/${name}.tmp"
  bench_status=0
  TMPDIR="${SCRATCH}/${name}.tmp" CT_BENCH_ITERATIONS="${ITERATIONS}" CT_BENCH_MAX_MS_PER_STEP="${bound}" \
    bash "${BENCH}" >"${SCRATCH}/${name}.out" 2>"${SCRATCH}/${name}.err" || bench_status=$?
}

# The lines the benchmark prints for one shell's loop, after its header: what
# each line reports, and the extended regular expression it matches (the
# format of `check_per_step` and the control's line in the benchmark).
MEASURED_RUNS=(
  "direct (control)" '^  direct \(control\) +[0-9]+\.[0-9]{3} s$'
  "recorder alone" '^  recorder alone +[0-9]+\.[0-9]{3} s +-?[0-9]+ us/step$'
  "launcher" '^  launcher \(recorder \+ writer\) +[0-9]+\.[0-9]{3} s +-?[0-9]+ us/step$'
  "launcher with more environment variables" '^  launcher, \+[0-9]+ environment variables +[0-9]+\.[0-9]{3} s +-?[0-9]+ us/step$'
)

# assert_measured <name> <shell>: the output of run <name> reports <shell>'s
# loop, with its step count and variable listing, and the figures of each of
# the four runs timed for it, under the header that names the shell.
assert_measured() {
  local name="$1" shell="$2" section i missing=()
  # The shell's header line and the indented lines that follow it.
  section="$(awk -v header="${shell} (" '
    index($0, header) == 1 { inside = 1; print; next }
    /^[^ ]/ { inside = 0 }
    inside { print }
  ' "${SCRATCH}/${name}.out")"
  grep -Eq "^${shell} \\(.+\\), [0-9]+ steps, variable listing: [^ ].*\$" <<<"${section}" ||
    missing+=("the header with the step count and the variable listing")
  for ((i = 0; i < ${#MEASURED_RUNS[@]}; i += 2)); do
    grep -Eq "${MEASURED_RUNS[i + 1]}" <<<"${section}" || missing+=("${MEASURED_RUNS[i]}")
  done
  if ((${#missing[@]})); then
    local joined
    printf -v joined '%s; ' "${missing[@]}"
    fail "${name}: the ${shell} figures lack: ${joined%; }; the benchmark printed:"
    show "${SCRATCH}/${name}.out"
  else
    pass "${name}: the ${shell} loop was timed directly, under the recorder alone and through the launcher, with and without more environment variables"
  fi
}

# assert_left_nothing <name>: run <name> left its TMPDIR empty (the
# benchmark's own directory, and the event files and scratch directories of
# the recorder and launcher runs, are all removed).
assert_left_nothing() {
  local name="$1" left
  left="$(ls -A "${SCRATCH}/${name}.tmp")"
  if [[ -n "${left}" ]]; then
    fail "${name}: the benchmark left behind in its TMPDIR: ${left//$'\n'/ }"
  else
    pass "${name}: the benchmark left nothing behind in its TMPDIR"
  fi
}

# 1. A bound no step can reach: only a failure that is not the bound's can
#    stop the benchmark.
run_bench unreachable-bound "${UNREACHABLE_MS}"
if ((bench_status == 0)); then
  pass "unreachable-bound: the benchmark passed"
else
  fail "unreachable-bound: the benchmark exited ${bench_status}, with a bound of ${UNREACHABLE_MS} ms per step; its stderr:"
  show "${SCRATCH}/unreachable-bound.err"
fi
assert_measured unreachable-bound bash
if command -v zsh >/dev/null 2>&1; then
  assert_measured unreachable-bound zsh
else
  echo "skipped: zsh is not installed, so the benchmark's Zsh figures were not checked"
fi
last_line="$(tail -n 1 "${SCRATCH}/unreachable-bound.out")"
if [[ "${last_line}" == "ok: every recorded step cost at most ${UNREACHABLE_MS} ms over the control"* ]]; then
  pass "unreachable-bound: the benchmark ended with its ok line"
else
  fail "unreachable-bound: the benchmark's last line is '${last_line}', not its ok line"
fi
assert_left_nothing unreachable-bound

# 2. A bound of 0 ms: every recorded step costs more, so the benchmark fails
#    on the bound, at the first run it checks.
run_bench zero-bound 0
last_line="$(tail -n 1 "${SCRATCH}/zero-bound.err")"
if ((bench_status == 1)) &&
  [[ "${last_line}" =~ ^FAIL:\ recorder\ alone:\ [0-9]+\ us\ per\ step,\ more\ than\ the\ bound\ of\ 0\ ms$ ]]; then
  pass "zero-bound: the benchmark failed on the bound, at the Bash recorder alone"
else
  fail "zero-bound: with a bound of 0 ms the benchmark did not fail on the bound at the Bash recorder alone (exit status ${bench_status}); its stderr:"
  show "${SCRATCH}/zero-bound.err"
fi
assert_left_nothing zero-bound

echo "${checks_passed} check(s) passed, ${checks_failed} failed"
((checks_failed == 0))
