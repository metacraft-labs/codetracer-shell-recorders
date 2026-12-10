#!/usr/bin/env bash
# Benchmark: what a recorded step costs, for the Bash and the Zsh recorder.
#
# The specification (codetracer-pm `spec/Recording-Backends/Shell-Recorder.md`,
# "Performance Overhead") bounds the recorder's own cost per step, and says it
# does not grow with the variables the script did not create. Both recorders
# once parsed a listing of every variable the shell had at every step, about
# 10-70 ms a step on a shell with two hundred variables and more with more,
# which slowed a loop of 2000 additions from 0.01 s to 30-140 s (codetracer-pm
# issue `2026-11-15-shell-recorders-slow-a-loop-down-by-four-orders-of-
# magnitude-where-the-spec-says-10-to-100x`).
#
# For each shell this runs that loop:
#
# 1. directly, the control: the time the script itself takes on this machine
#    now, which is subtracted;
# 2. under the recorder alone, given what the launcher gives it (FD 3 to a
#    file and, for Bash, a scratch directory), to count the steps and to say
#    which variable listing the recorder used;
# 3. through the launcher, recorder and trace writer together, with the
#    environment the benchmark was started with;
# 4. the same, with 1000 more environment variables.
#
# It fails when a recorded step of 2 or 3 costs more than the bound,
# `CT_BENCH_MAX_MS_PER_STEP` milliseconds (default 4), over the control, or a
# step of 4 more than three times that. The bounds are ceilings with a wide
# margin, not targets. Measured on 2026-11-30 on a loaded 32-core Linux host
# (load average 13), through the launcher: about 0.7 ms a step in both
# shells with the host's 200 environment variables, and with 1000 more
# 4.6 ms in Bash (Bash 5.3, `compgen -V`) and 1.3 ms in Zsh (5.9). The
# recorders of codetracer-shell-recorders 1e14f2b, which parsed a listing
# of every variable at every step, took 14 ms (Bash) and 68 ms (Zsh) a step
# alone on the same host, and more with more variables, so the bounds tell
# the two apart on a shared runner without failing on its noise. Timings
# are wall-clock (`EPOCHREALTIME`).
#
# The loop runs `CT_BENCH_ITERATIONS` times (default 2000). A shorter loop
# only checks that the benchmark runs through, as
# tests/verify-bench-fails-only-on-the-cost-bound.sh does: its runs spend more
# of their time starting up, so their figures are not the ones the bounds are
# for.
#
# Needs Bash 5.0 or later to run (EPOCHREALTIME) and the trace writer built
# (`just build`). Zsh is benchmarked when it is installed, and said to be
# skipped by name when it is not.
#
# Usage: bash tests/bench_recorder_step_cost.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
MAX_MS="${CT_BENCH_MAX_MS_PER_STEP:-4}"
ITERATIONS="${CT_BENCH_ITERATIONS:-2000}"
PAD_VARIABLES=1000

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -n "${EPOCHREALTIME:-}" ]] || fail "this benchmark needs Bash 5.0 or later (EPOCHREALTIME)"
[[ "${MAX_MS}" =~ ^[0-9]+([.][0-9]+)?$ ]] || fail "CT_BENCH_MAX_MS_PER_STEP=${MAX_MS} is not a number of milliseconds"
[[ "${ITERATIONS}" =~ ^[1-9][0-9]*$ ]] || fail "CT_BENCH_ITERATIONS=${ITERATIONS} is not a whole number of iterations above 0"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ct-recorder-bench-XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

# The microseconds since the epoch, from EPOCHREALTIME (`1700000000.123456`).
now_us() {
  local t="${EPOCHREALTIME}"
  echo $((10#${t%.*} * 1000000 + 10#${t#*.}))
}

# Run "$@" with stdout and stderr to files of WORK_DIR, and print the wall
# time it took in microseconds. A failing run fails the benchmark.
time_us() {
  local start end
  start="$(now_us)"
  "$@" >"${WORK_DIR}/out" 2>"${WORK_DIR}/err" || {
    cat "${WORK_DIR}/err" >&2
    fail "exit status $?: $*"
  }
  end="$(now_us)"
  echo $((end - start))
}

# Microseconds as seconds, to the millisecond.
seconds() {
  awk -v us="$1" 'BEGIN { printf "%.3f", us / 1000000 }'
}

pad_env=()
for ((i = 1; i <= PAD_VARIABLES; i++)); do
  pad_env+=("CT_BENCH_PAD_${i}=value_${i}")
done

# Assert that a run of `elapsed` microseconds, over a control of `control`,
# spent at most MAX_MS per step on `steps` steps. Prints the figure.
check_per_step() {
  local label="$1" elapsed="$2" control="$3" steps="$4" max_ms="${5:-${MAX_MS}}" per_step_us
  per_step_us=$(((elapsed - control) / steps))
  printf '  %-34s %8s s  %6d us/step\n' "${label}" "$(seconds "${elapsed}")" "${per_step_us}"
  if awk -v us="${per_step_us}" -v ms="${max_ms}" 'BEGIN { exit !(us > ms * 1000) }'; then
    fail "${label}: ${per_step_us} us per step, more than the bound of ${max_ms} ms"
  fi
}

# bench <shell> <recorder> <launcher> <extension> <listing variable> [<scratch directory variable>]
#
# The last argument is given for a recorder that takes a scratch directory
# from whoever runs it, and names the variable that hands it over (the Bash
# recorder's `_CT_BASH_RECORDER_SCRATCH_DIR`); see "recorder alone" below.
bench() {
  local shell="$1" recorder="$2" launcher="$3" ext="$4" listing_var="$5" scratch_var="${6:-}"
  local script="${WORK_DIR}/loop.${ext}"
  # shellcheck disable=SC2016 # the loop's expansions are the script's
  printf '#!/usr/bin/env %s\ntotal=0\nfor (( i=0; i<%d; i++ )); do\n    total=$(( total + i ))\ndone\necho "total=$total"\n' \
    "${shell}" "${ITERATIONS}" >"${script}"
  local expected="total=$((ITERATIONS * (ITERATIONS - 1) / 2))"

  local control
  control="$(time_us "${shell}" "${script}")"
  [[ "$(cat "${WORK_DIR}/out")" == "${expected}" ]] || fail "${shell} ${script} printed $(cat "${WORK_DIR}/out")"

  # The recorder alone is given what the launcher gives it. For the Bash
  # recorder that includes a scratch directory for its variable snapshots,
  # which whoever runs recorder.sh directly creates, names in
  # `_CT_BASH_RECORDER_SCRATCH_DIR` and removes: the recorder makes none of
  # its own, since a script that `exec`s would end its shell before it could
  # remove one, and it refuses to start without one (bash-recorder/recorder.sh,
  # bash-recorder/launcher.sh). The directory is made and removed outside the
  # timed command, so that only the recorder is timed.
  #
  # A selection value the recorder does not know makes it name the listing
  # it uses by default, and use it.
  local recorder_env=("${listing_var}=default")
  local scratch_dir="${WORK_DIR}/scratch"
  if [[ -n "${scratch_var}" ]]; then
    mkdir "${scratch_dir}"
    recorder_env+=("${scratch_var}=${scratch_dir}")
  fi
  local alone steps listing
  alone="$(time_us env "${recorder_env[@]}" "${shell}" "${REPO_ROOT}/${recorder}" "${script}" 3>"${WORK_DIR}/events")"
  rm -rf "${scratch_dir}"
  steps="$(grep -c '^STEP ' "${WORK_DIR}/events")"
  listing="$(sed -n 's/^recorder\.[a-z]*: variable listing: //p' "${WORK_DIR}/err")"
  ((steps >= ITERATIONS)) || fail "${shell}: only ${steps} steps recorded"
  [[ "$(cat "${WORK_DIR}/out")" == "${expected}" ]] || fail "${shell} recorder: the script printed $(cat "${WORK_DIR}/out")"

  # shellcheck disable=SC2016 # expanded by the shell benchmarked
  echo "${shell} ($("${shell}" -c 'echo ${BASH_VERSION:-${ZSH_VERSION:-}}')), ${steps} steps, variable listing: ${listing}"
  printf '  %-34s %8s s\n' "direct (control)" "$(seconds "${control}")"
  check_per_step "recorder alone" "${alone}" "${control}" "${steps}"

  local recorded padded
  recorded="$(time_us "${shell}" "${REPO_ROOT}/${launcher}" --out-dir "${WORK_DIR}/trace" "${script}")"
  check_per_step "launcher (recorder + writer)" "${recorded}" "${control}" "${steps}"
  rm -rf "${WORK_DIR}/trace"
  padded="$(time_us env "${pad_env[@]}" "${shell}" "${REPO_ROOT}/${launcher}" --out-dir "${WORK_DIR}/trace" "${script}")"
  check_per_step "launcher, +${PAD_VARIABLES} environment variables" "${padded}" "${control}" "${steps}" \
    "$(awk -v ms="${MAX_MS}" 'BEGIN { print ms * 3 }')"
  rm -rf "${WORK_DIR}/trace"
}

bench bash bash-recorder/recorder.sh bash-recorder/launcher.sh sh _CT_BASH_RECORDER_VAR_LISTING \
  _CT_BASH_RECORDER_SCRATCH_DIR
if command -v zsh >/dev/null 2>&1; then
  bench zsh zsh-recorder/recorder.zsh zsh-recorder/launcher.zsh zsh _CT_ZSH_RECORDER_VAR_LISTING
else
  echo "skipped: zsh is not installed, so the Zsh recorder was not benchmarked"
fi
echo "ok: every recorded step cost at most ${MAX_MS} ms over the control (three times that with ${PAD_VARIABLES} more environment variables)"
