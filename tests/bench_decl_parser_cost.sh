#!/usr/bin/env bash
# Benchmark: what the Bash recorder's `declare -p` parser costs on a long
# value, against the parser it replaced, timed alternately in the same run.
#
# The recorder reads the script's variables from `declare -p`
# (`_ct_parse_declarations` in bash-recorder/recorder.sh), and every step
# of a Bash before 4.4 parses the declaration of every variable of the
# script. The parser once took the flags, the name and how the value starts
# from one `[[ =~ ]]` match per line; that match replaced the script's
# BASH_REMATCH, so it was replaced by globs and parameter expansions. The
# first such parser cut the whole line apart with about seven removals and
# matches, each of which copies the line and, under Bash 4.0 in a UTF-8
# locale, converts all of it to wide characters: parsing a 300 kB line took
# about four times as long, and a script holding a 300 kB variable recorded
# about 1.8 times slower under Bash 4.0.
#
# Two parsers are compared:
#
# - baseline: the parser of commit 9004ecc, one `=~` match per line, frozen
#   in tests/bench/decl_parser_baseline.sh;
# - current: `_ct_parse_declarations` of bash-recorder/recorder.sh.
#
# Each runs beside the current recorder's helpers, so the parser is the only
# thing that differs. For Bash 4.0 (CT_TEST_BASH_4_0, the specification's
# floor, which the Linux dev shell exports) and for the Bash on PATH, under
# the locale C.UTF-8 (CT_BENCH_DECL_LOCALE, falling back to en_US.UTF-8
# where C.UTF-8 is not a UTF-8 locale), and for a value of 300 kB of ASCII
# and one of 300 kB of two-byte UTF-8 characters, it measures:
#
# 1. parser: 40 parses of the variable's one `declare -p` line in
#    `declared` mode, which parses the line and emits nothing, so that the
#    time is the parser's own (tests/bench/decl_parser_harness.sh);
# 2. end to end: the launcher, the recorder and the trace writer recording
#    a script that sets the variable and then runs a loop of 40 iterations
#    (`big=$(printf 'a%.0s' $(seq 300000)); for i in $(seq 40); do x=$i;
#    done`), with the current recorder, and with the same recorder holding
#    the baseline parser.
#
# Each measurement is taken CT_BENCH_DECL_ROUNDS times for each parser
# (default 5; CT_BENCH_DECL_E2E_ROUNDS, default 3, end to end), the two
# parsers alternately, and the check fails when the median of the current
# parser is more than CT_BENCH_DECL_MAX_RATIO (default 1.5) times the median
# of the baseline. It compares a ratio of two medians taken in one run on one
# machine, not a time, so a slow or busy host slows both alike. Every
# measurement is reported before the check fails. Positive controls: both
# parsers emit the same VAR event for the variable, the event holds the
# whole value, both recordings succeed, and each Bash really ran in a UTF-8
# locale and is the release it is said to be.
#
# Not part of `just test`: CI runs it (`just bench-decl-parser`) as a step of
# its own, as it runs `just bench`. Needs Bash 5.0 or later to run
# (EPOCHREALTIME) and the trace writer built (`just build`). Without
# CT_TEST_BASH_4_0 it fails on Linux, where the dev shell provides it,
# rather than skipping, and elsewhere measures the Bash on PATH alone.
#
# Usage: bash tests/bench_decl_parser_cost.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
RECORDER_DIR="${REPO_ROOT}/bash-recorder"
BASELINE_PARSER="${SCRIPT_DIR}/bench/decl_parser_baseline.sh"
HARNESS="${SCRIPT_DIR}/bench/decl_parser_harness.sh"
MAX_RATIO="${CT_BENCH_DECL_MAX_RATIO:-1.5}"
ROUNDS="${CT_BENCH_DECL_ROUNDS:-5}"
E2E_ROUNDS="${CT_BENCH_DECL_E2E_ROUNDS:-3}"
PARSES=40
VALUE_BYTES=300000
LOOP_ITERATIONS=40

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

[[ -n "${EPOCHREALTIME:-}" ]] || fail "this benchmark needs Bash 5.0 or later (EPOCHREALTIME)"
[[ "${MAX_RATIO}" =~ ^[0-9]+([.][0-9]+)?$ ]] \
  || fail "CT_BENCH_DECL_MAX_RATIO=${MAX_RATIO} is not a number"
[[ "${ROUNDS}" =~ ^[1-9][0-9]*$ ]] || fail "CT_BENCH_DECL_ROUNDS=${ROUNDS} is not a positive integer"
[[ "${E2E_ROUNDS}" =~ ^[1-9][0-9]*$ ]] || fail "CT_BENCH_DECL_E2E_ROUNDS=${E2E_ROUNDS} is not a positive integer"
[[ -f "${BASELINE_PARSER}" && -f "${HARNESS}" ]] || fail "missing ${BASELINE_PARSER} or ${HARNESS}"

# The Bash releases measured: Bash 4.0, then the Bash on PATH.
bashes=()
if [[ -n "${CT_TEST_BASH_4_0:-}" ]]; then
  [[ -x "${CT_TEST_BASH_4_0}" ]] || fail "CT_TEST_BASH_4_0=${CT_TEST_BASH_4_0} is not executable"
  bashes+=("${CT_TEST_BASH_4_0}")
elif [[ "$(uname -s)" == Linux ]]; then
  fail "CT_TEST_BASH_4_0 is unset; run this benchmark in the dev shell (nix develop), which exports it on Linux — it must not silently skip"
else
  echo "skipped: Bash 4.0 — CT_TEST_BASH_4_0 is unset (Linux dev shell only); measuring the Bash on PATH alone"
fi
bashes+=("$(command -v bash)")

# The trace writer the end-to-end recordings run: the one named as the
# launcher would take it, else the release build `just build` makes.
writer="${CODETRACER_BASH_RECORDER_TRACE_WRITER:-}"
if [[ -z "${writer}" ]]; then
  target_dir="${CARGO_TARGET_DIR:-target}"
  [[ "${target_dir}" == /* ]] || target_dir="${REPO_ROOT}/${target_dir}"
  writer="${target_dir}/release/ct-shell-trace-writer"
fi
[[ -f "${writer}" && -x "${writer}" ]] || fail "no trace writer at ${writer}; build it first (just build)"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ct-decl-parser-bench-XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

# Print the definition of the function $1 of the file $2: from its
# `name() {` line to the first line that is a lone `}`.
extract_function() {
  local name="$1" file="$2" text
  text="$(awk -v name="${name}" '$0 == name "() {" { on = 1 } on { print } on && /^}$/ { exit }' "${file}")"
  [[ "${text}" == "${name}() {"*$'\n}' ]] || fail "cannot find the function ${name} in ${file}"
  printf '%s\n' "${text}"
}

# The recorder's functions the parser calls, and the current parser.
for fn in _ct_decl_closing_quote _ct_strip_outer_quotes _ct_emit_array_var _ct_inline_quote; do
  extract_function "${fn}" "${RECORDER_DIR}/recorder.sh"
done >"${WORK_DIR}/helpers.sh"
extract_function _ct_parse_declarations "${RECORDER_DIR}/recorder.sh" >"${WORK_DIR}/parser-current.sh"

# Two copies of bash-recorder/ (and of VERSION, which the launcher reads),
# one of them with the baseline parser in place of the current one, so that
# the two recordings run the same launcher from the same depth of path.
mkdir -p "${WORK_DIR}/current/bash-recorder" "${WORK_DIR}/baseline/bash-recorder"
for side in current baseline; do
  cp "${RECORDER_DIR}/launcher.sh" "${WORK_DIR}/${side}/bash-recorder/launcher.sh"
  cp "${REPO_ROOT}/VERSION" "${WORK_DIR}/${side}/VERSION"
done
cp "${RECORDER_DIR}/recorder.sh" "${WORK_DIR}/current/bash-recorder/recorder.sh"
awk -v baseline="${BASELINE_PARSER}" '
  $0 == "_ct_parse_declarations() {" {
    while ((getline line < baseline) > 0) print line
    skipping = 1
    next
  }
  skipping && /^}$/ { skipping = 0; next }
  !skipping { print }
' "${RECORDER_DIR}/recorder.sh" >"${WORK_DIR}/baseline/bash-recorder/recorder.sh"
if [[ "$(grep -c '^_ct_parse_declarations() {$' "${WORK_DIR}/baseline/bash-recorder/recorder.sh")" != 1 ]] ||
  ! grep -q '^_ct_decl_re=' "${WORK_DIR}/baseline/bash-recorder/recorder.sh"; then
  fail "the baseline parser did not replace the current one in the copy of recorder.sh"
fi

# The values, one line each: 300 kB of `a`, and 300 kB of `é` (two bytes
# each in UTF-8): `value_char` of each, `value_count` times.
values=(ascii utf8)
declare -A value_char=([ascii]=a [utf8]=é)
declare -A value_count=([ascii]=${VALUE_BYTES} [utf8]=$((VALUE_BYTES / 2)))
head -c "${VALUE_BYTES}" /dev/zero | tr '\0' a >"${WORK_DIR}/value-ascii"
{ yes 'é' || :; } | head -n "${value_count[utf8]}" | tr -d '\n' >"${WORK_DIR}/value-utf8"
for value in "${values[@]}"; do
  echo >>"${WORK_DIR}/value-${value}"
  [[ "$(wc -c <"${WORK_DIR}/value-${value}")" -eq $((VALUE_BYTES + 1)) ]] \
    || fail "the ${value} value is not ${VALUE_BYTES} bytes"
done

# The median of the numbers in "$@".
median() {
  printf '%s\n' "$@" | sort -g | awk '{ v[NR] = $1 } END {
    if (NR % 2) printf "%.3f", v[(NR + 1) / 2]
    else printf "%.3f", (v[NR / 2] + v[NR / 2 + 1]) / 2
  }'
}

# The microseconds since the epoch, from EPOCHREALTIME.
now_us() {
  local t="${EPOCHREALTIME}"
  echo $((10#${t%.*} * 1000000 + 10#${t#*.}))
}

failures=()

# Report one measurement and check its ratio: $1 is its label, $2 the
# number of rounds, then the baseline's times and the current parser's.
check_ratio() {
  local label="$1" n="$2"
  shift 2
  local baseline=("${@:1:n}") current=("${@:n+1:n}") b c ratio
  b="$(median "${baseline[@]}")"
  c="$(median "${current[@]}")"
  ratio="$(awk -v c="${c}" -v b="${b}" 'BEGIN { printf "%.2f", (b > 0 ? c / b : 999) }')"
  printf '  %-30s baseline %8s s  current %8s s  ratio %5s  (baseline: %s; current: %s)\n' \
    "${label}" "${b}" "${c}" "${ratio}" "${baseline[*]}" "${current[*]}"
  if awk -v r="${ratio}" -v m="${MAX_RATIO}" 'BEGIN { exit !(r > m) }'; then
    failures+=("${label} under ${bash_version}: the current parser's median ${c} s is ${ratio} times the baseline's ${b} s, more than ${MAX_RATIO}")
  fi
}

for bash in "${bashes[@]}"; do
  # shellcheck disable=SC2016 # expanded by the Bash measured
  bash_version="$("${bash}" -c 'echo "${BASH_VERSION}"')"
  [[ "${bash}" != "${CT_TEST_BASH_4_0:-}" || "${bash_version}" == 4.0.* ]] \
    || fail "CT_TEST_BASH_4_0=${bash} reports ${bash_version}, not 4.0"

  # A UTF-8 locale this Bash takes as one: `é` is one character there.
  locale=""
  for candidate in "${CT_BENCH_DECL_LOCALE:-C.UTF-8}" en_US.UTF-8; do
    # shellcheck disable=SC2016 # expanded by the Bash measured
    if [[ "$(LC_ALL="${candidate}" "${bash}" -c 'x=é; echo "${#x}"' 2>/dev/null)" == 1 ]]; then
      locale="${candidate}"
      break
    fi
  done
  [[ -n "${locale}" ]] || fail "${bash} (${bash_version}) treats neither C.UTF-8 nor en_US.UTF-8 as a UTF-8 locale"

  # A directory holding only `bash`, put first on PATH, so that the
  # launcher's own `bash recorder.sh` runs the Bash measured too (as in
  # tests/test_bash_suite_under_old_bash.sh).
  bin_dir="${WORK_DIR}/bin-${bash_version}"
  mkdir -p "${bin_dir}"
  ln -sf "${bash}" "${bin_dir}/bash"
  # shellcheck disable=SC2016 # expanded by the Bash measured
  [[ "$(PATH="${bin_dir}:${PATH}" bash -c 'echo "${BASH_VERSION}"')" == "${bash_version}" ]] \
    || fail "bash through ${bin_dir} is not ${bash_version}"

  echo "Bash ${bash_version} (${bash}), locale ${locale}; failing above ${MAX_RATIO} times the baseline"

  for value in "${values[@]}"; do
    times_b=()
    times_c=()
    for ((round = 0; round < ROUNDS; round++)); do
      for side in baseline current; do
        mkdir -p "${WORK_DIR}/parse-${side}"
        if [[ "${side}" == baseline ]]; then parser="${BASELINE_PARSER}"; else parser="${WORK_DIR}/parser-current.sh"; fi
        t="$(LC_ALL="${locale}" "${bash}" "${HARNESS}" "${WORK_DIR}/helpers.sh" "${parser}" \
          "${WORK_DIR}/value-${value}" "${WORK_DIR}/parse-${side}/events" declared "${PARSES}")" \
          || fail "the ${side} parser failed under ${bash_version}"
        [[ "${t}" =~ ^[0-9]+[.][0-9]+$ ]] || fail "the ${side} parser under ${bash_version} printed '${t}', not a time"
        if [[ "${side}" == baseline ]]; then times_b+=("${t}"); else times_c+=("${t}"); fi
      done
    done
    # The two parsers emit the same event, and it holds the whole value.
    cmp -s "${WORK_DIR}/parse-baseline/events" "${WORK_DIR}/parse-current/events" \
      || fail "the two parsers emit different events for the ${value} value under ${bash_version}"
    expected="VAR name=big value=$(head -c "${VALUE_BYTES}" "${WORK_DIR}/value-${value}") type=s"
    [[ "$(cat "${WORK_DIR}/parse-current/events")" == "${expected}" ]] \
      || fail "the event for the ${value} value under ${bash_version} is not '${expected:0:40}...'"
    check_ratio "parser, ${value}, ${PARSES} parses" "${ROUNDS}" "${times_b[@]}" "${times_c[@]}"

    # End to end: the script sets the variable and runs the loop.
    script="${WORK_DIR}/big_${value}.sh"
    # shellcheck disable=SC2016 # the script's own expansions
    printf '#!/usr/bin/env bash\nbig=$(printf '\''%s%%.0s'\'' $(seq %d)); for i in $(seq %d); do x=$i; done\n' \
      "${value_char[${value}]}" "${value_count[${value}]}" "${LOOP_ITERATIONS}" >"${script}"
    times_b=()
    times_c=()
    for ((round = 0; round < E2E_ROUNDS; round++)); do
      for side in baseline current; do
        rm -rf "${WORK_DIR}/trace"
        start="$(now_us)"
        LC_ALL="${locale}" PATH="${bin_dir}:${PATH}" CODETRACER_BASH_RECORDER_TRACE_WRITER="${writer}" \
          "${bash}" "${WORK_DIR}/${side}/bash-recorder/launcher.sh" --out-dir "${WORK_DIR}/trace" "${script}" \
          >"${WORK_DIR}/e2e.out" 2>"${WORK_DIR}/e2e.err" \
          || { cat "${WORK_DIR}/e2e.err" >&2; fail "recording ${script} with the ${side} parser under ${bash_version} failed"; }
        end="$(now_us)"
        [[ -f "${WORK_DIR}/trace/big_${value}.ct" ]] \
          || fail "recording ${script} with the ${side} parser under ${bash_version} wrote no trace"
        t="$(awk -v us=$((end - start)) 'BEGIN { printf "%.3f", us / 1000000 }')"
        if [[ "${side}" == baseline ]]; then times_b+=("${t}"); else times_c+=("${t}"); fi
      done
    done
    rm -rf "${WORK_DIR}/trace"
    check_ratio "end to end, ${value}" "${E2E_ROUNDS}" "${times_b[@]}" "${times_c[@]}"
  done
done

if ((${#failures[@]})); then
  printf 'FAIL: %s\n' "${failures[@]}" >&2
  exit 1
fi
echo "ok: the current parser took at most ${MAX_RATIO} times the baseline's median in every measurement"
