#!/usr/bin/env bash
# End-to-end CLI convention tests for codetracer-zsh-recorder.
#
# Mirrors tests/test_bash_recorder_cli.sh — see that file for the
# rationale.  We run the zsh launcher under `zsh` directly (since it
# relies on zsh-specific syntax for path resolution), but the test
# runner itself stays in bash for portability with the rest of the
# verifier suite.
#
# T6 covers the legacy `ct-print --json` substring presence layer.
# T7 mirrors the cairo / cardano / ... / js / python / ruby
# `ct-print --full` upgrade — exact decoded values for every step
# var, call arg, and return value, plus a strict ValueRecord variant
# invariant so any future format additions surface loudly.
# T14 checks that `trace_db_metadata.json` is valid JSON for every path
# and argument, and T15 that a missing, unreadable or folder script is
# refused with the status and message of a direct `zsh` call and no
# bundle. The unreadable-file case is skipped by name when read
# permission does not bind this user. T16 checks that `--out-dir` keeps
# the original bytes of a name that is not UTF-8, and T17 that a script
# whose own name is not UTF-8 is recorded under that name.
#
# Usage: bash tests/test_zsh_recorder_cli.sh
#
# Exit codes: 0 on success, 1 on first failed assertion.  If `zsh` is
# not available the runner exits 0 with a single "skipped" line —
# matching the cargo zsh tests' `require_zsh!` policy.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

if ! command -v zsh >/dev/null 2>&1; then
  echo "ok: zsh not available — skipping test_zsh_recorder_cli"
  exit 0
fi

LAUNCHER="${REPO_ROOT}/zsh-recorder/launcher.zsh"
BIN="${REPO_ROOT}/zsh-recorder/codetracer-zsh-recorder"
CT_PRINT="${CT_PRINT:-${REPO_ROOT}/../codetracer-trace-format-nim/ct-print}"

PASS_COUNT=0
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
pass() {
  echo "ok: $*"
  PASS_COUNT=$((PASS_COUNT + 1))
}

# The recorder stores each traced path in canonical form, and the
# assertions below compare it with FIXTURE byte for byte, so FIXTURE must
# not carry the doubled slash a trailing-slash TMPDIR would put into it
# (macOS sets TMPDIR to ".../T/"). A TMPDIR of "/" leaves it empty.
TMP_ROOT="${TMPDIR:-/tmp}"
while [[ ${TMP_ROOT} == */ ]]; do
  TMP_ROOT="${TMP_ROOT%/}"
done
WORK_DIR="$(mktemp -d "${TMP_ROOT}/ct-zsh-cli-XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

# Keep the user's zsh startup files out of every zsh this test starts: the
# launcher, the recorder and the fixtures it records. zsh reads them from
# $ZDOTDIR, or from $HOME when ZDOTDIR is unset, and a non-interactive zsh
# still reads `.zshenv` there. A user's `.zshenv` would change what the
# assertions see: one that opens files takes descriptors the T13 runs under
# `ulimit -n` count on, and one that prints changes outputs compared byte for
# byte. ZDOTDIR points at an empty directory, so no such file exists, and it
# is exported, so every zsh below inherits it. The system-wide `/etc/zshenv`
# (`/etc/zsh/zshenv` on Debian and Ubuntu) still runs: zsh reads it before
# ZDOTDIR matters, and no option turns it off (not even `zsh -f`). It can
# also set ZDOTDIR itself (a common XDG setup exports ZDOTDIR=$HOME/.config/zsh
# there), and then the user's `.zshenv` in that directory is read after all;
# this test cannot prevent that. T0 checks that a `.zshenv` in the home
# directory is not read.
# https://zsh.sourceforge.io/Doc/Release/Files.html#Startup_002fShutdown-Files
ZDOTDIR="${WORK_DIR}/zdotdir"
mkdir "${ZDOTDIR}"
export ZDOTDIR

# Build the trace writer once up-front, and record with that build: name it
# to the launcher through CODETRACER_ZSH_RECORDER_TRACE_WRITER instead of
# leaving it to the launcher's lookup, which prefers a writer on PATH and a
# release build to this debug one, so it would otherwise run whatever an
# earlier `just build` left in target/release, and these checks would test a
# writer other than the one just built.
# Cargo's build report names the executable it built, wherever
# CARGO_TARGET_DIR puts it. The variable is exported, so every launcher run
# below, including those under another Bash or a changed PATH, inherits it.
TRACE_WRITER="$(
  cd "${REPO_ROOT}" &&
    cargo build --quiet --message-format=json |
    jq -r 'select(.reason == "compiler-artifact" and .target.name == "ct-shell-trace-writer" and .executable != null) | .executable'
)"
[[ -n "${TRACE_WRITER}" && -x "${TRACE_WRITER}" ]] \
  || fail "cargo build reported no ct-shell-trace-writer executable (got '${TRACE_WRITER}')"
export CODETRACER_ZSH_RECORDER_TRACE_WRITER="${TRACE_WRITER}"
echo "recording with the ct-shell-trace-writer at ${TRACE_WRITER}"

FIXTURE="${WORK_DIR}/fixture.zsh"
cat > "${FIXTURE}" <<'EOF'
#!/usr/bin/env zsh
echo "fixture-marker"
EOF
chmod +x "${FIXTURE}"

# The recording names FIXTURE in the form a native reader opens. Under
# MSYS2 or Cygwin (Windows) that is the `cygpath -m -l` form of this shell's
# path (`C:/Users/...`: drive letter, forward slashes, long names); elsewhere
# it is the path itself. The assertions compare against this form.
# https://cygwin.com/cygwin-ug-net/cygpath.html
case "${OSTYPE}" in
  msys* | cygwin*) FIXTURE_RECORDED="$(cygpath -m -l -- "${FIXTURE}")" ;;
  *) FIXTURE_RECORDED="${FIXTURE}" ;;
esac

# Richer fixture — used by T7 (`ct-print --full` exact-value layer).
# Surfaces a positional-arg call so we can assert on a decoded
# (varname, value) pair (`$1 = "world"`) and a function-table entry.
# The shape mirrors the cairo / cardano / ... / js / python / ruby
# precedents: a small program with one user function called with
# literal arguments, asserted on the decoded ValueRecord.
FIXTURE_FULL="${WORK_DIR}/fixture_full.zsh"
cat > "${FIXTURE_FULL}" <<'EOF'
#!/usr/bin/env zsh
greet() {
    echo "hello $1"
}
greet "world"
EOF
chmod +x "${FIXTURE_FULL}"

# ---------------------------------------------------------------------------
# T0. The zsh runs of this test read none of the user's startup files. A
# home directory whose `.zshenv` leaves a mark when it runs is put in place
# of the user's; the launcher run with it must leave no mark and print what
# it prints without it.
# ---------------------------------------------------------------------------

T0_HOME="${WORK_DIR}/t0-home"
T0_MARK="${WORK_DIR}/t0-zshenv-was-read"
mkdir -p "${T0_HOME}"
printf ': > %q\n' "${T0_MARK}" > "${T0_HOME}/.zshenv"
T0_REF="$(zsh "${LAUNCHER}" --version)"
T0_OUT="$(HOME="${T0_HOME}" zsh "${LAUNCHER}" --version)"
[[ ! -e "${T0_MARK}" ]] \
  || fail "T0: a zsh started by this test ran \$HOME/.zshenv (ZDOTDIR=${ZDOTDIR-unset})"
[[ "${T0_OUT}" == "${T0_REF}" ]] \
  || fail "T0: --version under a home with a .zshenv printed '${T0_OUT}', not '${T0_REF}'"
pass "T0 the user's zsh startup files are not read"

# ---------------------------------------------------------------------------
# T1. --help: --format absent, --out-dir + --version + `ct print` present.
# ---------------------------------------------------------------------------

HELP_OUT="$(zsh "${LAUNCHER}" --help)"
grep -qF -- "--format" <<< "${HELP_OUT}" && fail "--help must NOT mention --format"
grep -qF -- "--out-dir" <<< "${HELP_OUT}" || fail "--help missing --out-dir"
grep -qF -- "--version" <<< "${HELP_OUT}" || fail "--help missing --version"
grep -qF -- "ct print" <<< "${HELP_OUT}" || fail "--help missing 'ct print'"
grep -qF -- "CODETRACER_ZSH_RECORDER_OUT_DIR" <<< "${HELP_OUT}" \
  || fail "--help missing CODETRACER_ZSH_RECORDER_OUT_DIR"
grep -qF -- "CODETRACER_ZSH_RECORDER_DISABLED" <<< "${HELP_OUT}" \
  || fail "--help missing CODETRACER_ZSH_RECORDER_DISABLED"
pass "--help: --format absent, --out-dir/--version/ct print present"

# ---------------------------------------------------------------------------
# T2. --version: canonical binary-name + version line.
# ---------------------------------------------------------------------------

VERSION_OUT="$(zsh "${LAUNCHER}" --version)"
grep -qE '^codetracer-zsh-recorder [0-9]+\.[0-9]+\.[0-9]+$' <<< "${VERSION_OUT}" \
  || fail "--version output not in 'codetracer-zsh-recorder X.Y.Z' form: ${VERSION_OUT}"
WRAPPER_VERSION_OUT="$(bash "${BIN}" --version)"
[[ "${WRAPPER_VERSION_OUT}" == "${VERSION_OUT}" ]] \
  || fail "wrapper --version mismatch: '${WRAPPER_VERSION_OUT}' vs '${VERSION_OUT}'"
pass "--version: canonical 'codetracer-zsh-recorder X.Y.Z' line"

# ---------------------------------------------------------------------------
# T3. --format json must be rejected with a non-zero exit.
# ---------------------------------------------------------------------------

if zsh "${LAUNCHER}" --format json -- "${FIXTURE}" >/dev/null 2>&1; then
  fail "launcher must reject --format json"
fi
if zsh "${LAUNCHER}" --format binary -- "${FIXTURE}" >/dev/null 2>&1; then
  fail "launcher must reject --format binary"
fi
pass "--format {json,binary}: rejected with non-zero exit"

# ---------------------------------------------------------------------------
# T4. CODETRACER_ZSH_RECORDER_OUT_DIR fallback.
# ---------------------------------------------------------------------------

OUT_DIR_T4="${WORK_DIR}/t4-env-out"
mkdir -p "${OUT_DIR_T4}"
RUN_OUT="$(CODETRACER_ZSH_RECORDER_OUT_DIR="${OUT_DIR_T4}" \
  zsh "${LAUNCHER}" "${FIXTURE}")"
grep -qF "fixture-marker" <<< "${RUN_OUT}" \
  || fail "_OUT_DIR fallback: target script's stdout missing"
[[ -f "${OUT_DIR_T4}/fixture.ct" ]] \
  || fail "_OUT_DIR fallback: ${OUT_DIR_T4}/fixture.ct not produced"
pass "CODETRACER_ZSH_RECORDER_OUT_DIR honoured when --out-dir omitted"

OUT_DIR_T4B="${WORK_DIR}/t4-cli-out"
mkdir -p "${OUT_DIR_T4B}"
CODETRACER_ZSH_RECORDER_OUT_DIR="${OUT_DIR_T4}" \
  zsh "${LAUNCHER}" --out-dir "${OUT_DIR_T4B}" "${FIXTURE}" >/dev/null
[[ -f "${OUT_DIR_T4B}/fixture.ct" ]] \
  || fail "--out-dir flag must override _OUT_DIR env var"
pass "--out-dir takes precedence over CODETRACER_ZSH_RECORDER_OUT_DIR"

# ---------------------------------------------------------------------------
# T5. CODETRACER_ZSH_RECORDER_DISABLED short-circuits without recording.
# ---------------------------------------------------------------------------

OUT_DIR_T5="${WORK_DIR}/t5-disabled-out"
RUN_OUT_T5="$(CODETRACER_ZSH_RECORDER_DISABLED=1 \
  zsh "${LAUNCHER}" --out-dir "${OUT_DIR_T5}" "${FIXTURE}")"
grep -qF "fixture-marker" <<< "${RUN_OUT_T5}" \
  || fail "_DISABLED=1: target script must still run"
[[ ! -e "${OUT_DIR_T5}" || -z "$(ls -A "${OUT_DIR_T5}" 2>/dev/null)" ]] \
  || fail "_DISABLED=1: must NOT produce trace artifacts in ${OUT_DIR_T5}"
pass "CODETRACER_ZSH_RECORDER_DISABLED=1 runs target without recording"

RUN_OUT_T5B="$(CODETRACER_ZSH_RECORDER_DISABLED=true \
  zsh "${LAUNCHER}" "${FIXTURE}")"
grep -qF "fixture-marker" <<< "${RUN_OUT_T5B}" \
  || fail "_DISABLED=true: target script must still run without --out-dir"
pass "CODETRACER_ZSH_RECORDER_DISABLED=true works without --out-dir"

# ---------------------------------------------------------------------------
# T6. ct-print --json round-trip on the recorded .ct bundle (Layer 1 —
# legacy substring presence).  Kept as a safety net even after the
# `--full` upgrade lands in T7, so a regression in the textual rendering
# is caught even if the `--full` JSON shape evolves.
# ---------------------------------------------------------------------------

# `ct-print` links zstd via an absolute Nix-store path, so it normally
# runs without LD_LIBRARY_PATH.  We still wire one up if the user has
# nix available, matching the conventional invocation documented for
# this test suite.
CT_PRINT_LD_LIBRARY_PATH="${CT_PRINT_LD_LIBRARY_PATH:-}"
if [[ -z "${CT_PRINT_LD_LIBRARY_PATH}" ]] && command -v nix >/dev/null 2>&1; then
  CT_PRINT_LD_LIBRARY_PATH="$(nix eval --raw nixpkgs#zstd.out 2>/dev/null)/lib" || \
    CT_PRINT_LD_LIBRARY_PATH=""
fi

run_ct_print() {
  if [[ -n "${CT_PRINT_LD_LIBRARY_PATH}" ]]; then
    LD_LIBRARY_PATH="${CT_PRINT_LD_LIBRARY_PATH}:${LD_LIBRARY_PATH:-}" \
      "${CT_PRINT}" "$@"
  else
    "${CT_PRINT}" "$@"
  fi
}

if [[ -x "${CT_PRINT}" ]]; then
  CT_JSON="$(run_ct_print --json "${OUT_DIR_T4}/fixture.ct")"
  grep -qF "\"program\": \"${FIXTURE_RECORDED}\"" <<< "${CT_JSON}" \
    || fail "ct-print --json: metadata.program missing ${FIXTURE_RECORDED}: ${CT_JSON}"
  grep -qF "\"${FIXTURE_RECORDED}\"" <<< "${CT_JSON}" \
    || fail "ct-print --json: paths/steps do not reference ${FIXTURE_RECORDED}: ${CT_JSON}"
  grep -qF '<toplevel>' <<< "${CT_JSON}" \
    || fail "ct-print --json: <toplevel> call missing: ${CT_JSON}"
  pass "ct print --json round-trips the recorded .ct bundle"
else
  fail "ct-print round-trip: ${CT_PRINT} not executable; this test must not silently skip"
fi

# ---------------------------------------------------------------------------
# T7. ct-print --full --strip-paths: exact decoded values (Layer 2).
#
# Mirrors the cairo / cardano / circom / flow / fuel / leo / miden /
# move / polkavm / solana / ton (Int round-trip), evm (Raw byte), js
# (String / Raw), python (String / None) and ruby precedents.
#
# Why exact-value assertions matter: the legacy `ct-print --json` layer
# only checks for substring presence ("does the trace mention `greet`
# somewhere"), so a recorder regression that silently dropped or
# corrupted a value would not be caught.  The `--full` layer pins:
#
#   - **Strict `value.kind` invariant** — every step var, call arg,
#     and return value must decode to one of the known ValueRecord
#     variants (Int / Float / String / Bool / Raw / None / Void /
#     Sequence / Struct / Tuple).  A new variant fires the test
#     loudly so the next maintainer can extend the assertion rather
#     than silently weakening it.
#   - **Exact (varname, value) pair assertions** — `greet`'s `$1`
#     positional arg decodes to ValueRecord::String { text: "world" };
#     the `$1` step-var snapshot inside greet's body decodes to
#     ValueRecord::Raw { r: "world" } (the zsh recorder uses the
#     textual `Raw` form for step-var snapshots and the typed
#     `String` form for call args — both are valid current
#     behaviour, captured exactly).
#   - **Exact return value** — `greet`'s call_exit return_value
#     decodes to ValueRecord::Int { i: 0 } (the zsh recorder uses
#     the function exit status as the typed return value).
#   - **Function / path / counts / call-sequence anchors** —
#     4 steps, 1 call, 1 io_event; the call sequence's only
#     entry is `greet`; path table contains `fixture_full.zsh`;
#     function table contains `<toplevel>` and `greet` (`ends_with`
#     checks for tolerance to future namespacing).  Note that the
#     zsh recorder does NOT stage a synthetic `source` wrapper the
#     way the bash recorder does — that's an intentional difference
#     between the two backends.
# ---------------------------------------------------------------------------

if ! command -v jq >/dev/null 2>&1; then
  fail "T7 requires jq for JSON parsing — install jq to run this test"
fi

OUT_DIR_T7="${WORK_DIR}/t7-full-out"
mkdir -p "${OUT_DIR_T7}"
zsh "${LAUNCHER}" --out-dir "${OUT_DIR_T7}" "${FIXTURE_FULL}" >/dev/null

CT_FULL="$(run_ct_print --full --strip-paths "${OUT_DIR_T7}/fixture_full.ct")"

# Sanity: ct-print --full must produce parseable JSON.
echo "${CT_FULL}" | jq . >/dev/null 2>&1 \
  || fail "ct-print --full produced invalid JSON: ${CT_FULL}"

# ----- Function table: <toplevel> + greet ---------------------------
HAS_TOPLEVEL="$(jq -r '[.functions[] | select(endswith("<toplevel>"))] | length' <<< "${CT_FULL}")"
[[ "${HAS_TOPLEVEL}" -ge 1 ]] \
  || fail "T7: missing <toplevel> in functions: $(jq -c .functions <<< "${CT_FULL}")"
HAS_GREET="$(jq -r '[.functions[] | select(endswith("greet"))] | length' <<< "${CT_FULL}")"
[[ "${HAS_GREET}" -ge 1 ]] \
  || fail "T7: missing greet in functions: $(jq -c .functions <<< "${CT_FULL}")"
pass "T7 function table: <toplevel> + greet present"

# ----- Path table: the canonical fixture path must appear -----------
# `--strip-paths` rewrites absolute /tmp prefixes; only the trailing
# component is stable.
HAS_PATH="$(jq -r '[.paths[] | select(endswith("fixture_full.zsh"))] | length' <<< "${CT_FULL}")"
[[ "${HAS_PATH}" -ge 1 ]] \
  || fail "T7: missing fixture_full.zsh in paths: $(jq -c .paths <<< "${CT_FULL}")"
pass "T7 path table: fixture_full.zsh present"

# ----- Counts — stable for the canonical fixture --------------------
# The zsh recorder produces a deterministic event count for this
# fixture under DEBUG-trap instrumentation:
#   - 4 step events (absolute step on the source-load line, delta
#     step inside greet's body for the echo line, delta steps on
#     closing `}` / post-call positions)
#   - 3 calls: writer-owned <toplevel>, the <script> entry carrying
#     script argv, and greet. The canonical root is never opened twice.
#   - 1 io_event (the DEBUG-trap path emits a single ioStdout for
#     the `echo` source rendering — fewer than bash because zsh's
#     trap fires once rather than wrapping the builtin)
# If these change, that's a real regression to investigate, not
# a flake — pin the values strictly.
STEPS="$(jq -r .counts.steps <<< "${CT_FULL}")"
[[ "${STEPS}" == "4" ]] \
  || fail "T7: expected 4 steps, got ${STEPS}; counts=$(jq -c .counts <<< "${CT_FULL}")"
CALLS="$(jq -r .counts.calls <<< "${CT_FULL}")"
[[ "${CALLS}" == "3" ]] \
  || fail "T7: expected 3 calls (<toplevel> + <script> + greet), got ${CALLS}; counts=$(jq -c .counts <<< "${CT_FULL}")"
IO_EVENTS="$(jq -r .counts.io_events <<< "${CT_FULL}")"
[[ "${IO_EVENTS}" == "1" ]] \
  || fail "T7: expected 1 io_event, got ${IO_EVENTS}; counts=$(jq -c .counts <<< "${CT_FULL}")"
pass "T7 counts: 4 steps / 3 calls / 1 io_event"

# Assert identities and parentage, not only the number of frames: accepting
# three anonymous calls would also accept the old duplicated-root defect.
CALL_TREE="$(jq -c '[.events[] | select(.kind == "call_entry") | [.function, .depth, .parent_call_key]]' <<< "${CT_FULL}")"
[[ "${CALL_TREE}" == '[["<toplevel>",0,-1],["<script>",1,0],["greet",2,1]]' ]] \
  || fail "T7: unexpected call hierarchy: ${CALL_TREE}"
ROOT_ARG_COUNT="$(jq '[.events[] | select(.kind == "call_entry" and .function == "<toplevel>") | .args[]] | length' <<< "${CT_FULL}")"
[[ "${ROOT_ARG_COUNT}" == "0" ]] || fail "T7: canonical root has arguments"
pass "T7 call sequence: unique root, script entry, greet"

# ----- Strict ValueRecord variant invariant -------------------------
# Every step var / call arg / return value must carry a `value.kind`
# field belonging to the expected, finite set of known ValueRecord
# variants.  Recurses through Sequence.elements and
# Struct.field_values too via jq's `..` operator.
ALLOWED_KINDS=(Int Float String Bool Raw None Void Sequence Struct Tuple)
is_allowed_kind() {
  local k="$1"
  for allowed in "${ALLOWED_KINDS[@]}"; do
    [[ "${k}" == "${allowed}" ]] && return 0
  done
  return 1
}

mapfile -t OBSERVED_KINDS < <(jq -r '
  [
    (.events[] | select(.kind == "step") | .vars[]?.value),
    (.events[] | select(.kind == "call_entry") | .args[]?.value),
    (.events[] | select(.kind == "call_exit") | .return_value)
  ]
  | .. | objects
  | select(has("kind"))
  | .kind
' <<< "${CT_FULL}" | sort -u)

[[ "${#OBSERVED_KINDS[@]}" -ge 1 ]] \
  || fail "T7: no value.kind fields observed — recorder produced no values?"

for k in "${OBSERVED_KINDS[@]}"; do
  is_allowed_kind "${k}" \
    || fail "T7: unknown ValueRecord kind=${k}; observed=${OBSERVED_KINDS[*]}; if a new variant has landed for the zsh recorder, extend this test to assert on it explicitly rather than weakening the check"
done
pass "T7 ValueRecord variant invariant: observed kinds ${OBSERVED_KINDS[*]} ⊂ {${ALLOWED_KINDS[*]}}"

# ----- Exact decoded call-arg values: greet($1="world") -------------
# The zsh recorder uses ValueRecord::String for typed positional-arg
# values (mirrors the bash recorder's call_entry path).
GREET_ARG_KIND="$(jq -r '
  [.events[]
   | select(.kind == "call_entry")
   | select(.args | length > 0)
   | .args[]
   | select(.varname == "$1" and .value.text == "world")]
   | first
   | .value.kind' <<< "${CT_FULL}")"
[[ "${GREET_ARG_KIND}" == "String" ]] \
  || fail "T7: greet(\$1=\"world\") arg should decode as String, got kind=${GREET_ARG_KIND}; bundle=${CT_FULL}"
GREET_ARG_TEXT="$(jq -r '
  [.events[]
   | select(.kind == "call_entry")
   | select(.args | length > 0)
   | .args[]
   | select(.varname == "$1" and .value.text == "world")]
   | first
   | .value.text' <<< "${CT_FULL}")"
[[ "${GREET_ARG_TEXT}" == "world" ]] \
  || fail "T7: greet(\$1=...) text payload should be \"world\", got ${GREET_ARG_TEXT}"
pass "T7 exact call-arg: greet(\$1=String(\"world\"))"

# ----- Exact decoded step-var: $1 = "world" inside greet's body -----
# The zsh recorder shares the ct-shell-trace-writer binary with the bash
# recorder, so positional-arg step-vars flow through the SAME wire path
# as call args: `handle_var` → `value_record_for_flag`
# (ct-shell-trace-writer/src/trace_bridge.rs) maps the `s` (string) type
# flag to `ValueRecord::String { text }`.  There is no `ValueRecord::Raw`
# code path in the shell writer at all, so the decoded step-var is
# `{"kind":"String","text":"world"}` — the same variant asserted for the
# call_entry arg above (they share the helper).
STEP_VAR_KIND="$(jq -r '
  [.events[]
   | select(.kind == "step")
   | .vars[]?
   | select(.varname == "$1" and .value.text == "world")]
   | first
   | .value.kind' <<< "${CT_FULL}")"
[[ "${STEP_VAR_KIND}" == "String" ]] \
  || fail "T7: step var \$1=\"world\" should decode as String, got kind=${STEP_VAR_KIND}"
STEP_VAR_TEXT="$(jq -r '
  [.events[]
   | select(.kind == "step")
   | .vars[]?
   | select(.varname == "$1" and .value.text == "world")]
   | first
   | .value.text' <<< "${CT_FULL}")"
[[ "${STEP_VAR_TEXT}" == "world" ]] \
  || fail "T7: step var \$1 should snapshot \"world\", got ${STEP_VAR_TEXT}"
pass "T7 exact step-var: \$1=String(\"world\")"

# ----- Exact decoded return value: greet returns Int(0) -------------
# Zsh function exit status surfaces as ValueRecord::Int { i: 0 } via
# the recorder's RETURN-event handler.
RETURN_KIND="$(jq -r '
  [.events[]
   | select(.kind == "call_exit")
   | .return_value]
   | first
   | .kind' <<< "${CT_FULL}")"
[[ "${RETURN_KIND}" == "Int" ]] \
  || fail "T7: call_exit return_value should decode as Int, got kind=${RETURN_KIND}"
RETURN_I="$(jq -r '
  [.events[]
   | select(.kind == "call_exit")
   | .return_value]
   | first
   | .i' <<< "${CT_FULL}")"
[[ "${RETURN_I}" == "0" ]] \
  || fail "T7: call_exit return_value should be 0 (success), got ${RETURN_I}"
pass "T7 exact return: call_exit → Int(0)"

# run_launcher <out-dir> [launcher-args...] -- runs the zsh launcher as
# `--out-dir <out-dir> <launcher-args...>`. Sets RUN_RC, RUN_STDOUT and
# RUN_STDERR; never aborts the test on a non-zero exit.
run_launcher() {
  local out_dir="$1"
  shift
  RUN_RC=0
  zsh "${LAUNCHER}" --out-dir "${out_dir}" "$@" \
    >"${WORK_DIR}/run.out" 2>"${WORK_DIR}/run.err" || RUN_RC=$?
  RUN_STDOUT="$(cat "${WORK_DIR}/run.out")"
  RUN_STDERR="$(cat "${WORK_DIR}/run.err")"
}

# ---------------------------------------------------------------------------
# T10. A script argument that is one of the recorder's or the writer's own
# flags (`-h`, `--help`, `-V`, `--version`) belongs to the script. See T10 in
# tests/test_bash_recorder_cli.sh for the behaviour it checks.
# ---------------------------------------------------------------------------

ARGS_FIXTURE="${WORK_DIR}/args.zsh"
cat > "${ARGS_FIXTURE}" <<'EOF'
echo "args: $*"
EOF

for flag in -h --help -V --version; do
  for form in plain dashdash; do
    label="T10 script argument ${flag} (${form})"
    out="${WORK_DIR}/t10-${flag#--}-${form}"
    if [[ "${form}" == dashdash ]]; then
      run_launcher "${out}" -- "${ARGS_FIXTURE}" "${flag}"
    else
      run_launcher "${out}" "${ARGS_FIXTURE}" "${flag}"
    fi
    [[ "${RUN_RC}" == "0" ]] \
      || fail "${label}: launcher exited ${RUN_RC}; stdout: ${RUN_STDOUT}; stderr: ${RUN_STDERR}"
    [[ "${RUN_STDOUT}" == "args: ${flag}" ]] \
      || fail "${label}: stdout must be exactly the script's 'args: ${flag}'; got: ${RUN_STDOUT}"
    shopt -s nullglob
    cts=("${out}"/*.ct)
    shopt -u nullglob
    [[ "${#cts[@]}" == "1" && -f "${out}/args.ct" ]] \
      || fail "${label}: expected exactly one *.ct (args.ct) in ${out}, found ${#cts[@]}: $(ls -A "${out}" 2>/dev/null)"
    SCRIPT_ARGS="$(run_ct_print --full --strip-paths "${out}/args.ct" | jq -c '
      [.events[] | select(.kind == "call_entry" and .function == "<script>")
       | [.args[] | [.varname, .value.kind, .value.text]]]')"
    [[ "${SCRIPT_ARGS}" == "[[[\"\$1\",\"String\",\"${flag}\"]]]" ]] \
      || fail "${label}: the <script> call must carry \$1=String(\"${flag}\") and nothing else; got: ${SCRIPT_ARGS}"
    pass "${label}: exit 0, one .ct, stdout is the script's, <script>(\$1=\"${flag}\")"
  done
done

# ---------------------------------------------------------------------------
# T11. A recording whose trace writer finishes without writing `<script>.ct`
# fails: a message on stderr naming the missing trace, and exit 1, also when
# the script itself failed. See T11 in tests/test_bash_recorder_cli.sh for
# why. The trigger is the real writer meeting a directory
# named `<script>.ct` in the output directory: it cannot create the
# container and exits 1, and a stale `args.ct` in a read-only output
# directory must not pass for this run's trace. (The bash test's second
# trigger, an open-files limit, does not reach the writer here:
# codetracer-zsh-recorder refuses such a limit before zsh starts; see T13.)
# ---------------------------------------------------------------------------

FAIL3_FIXTURE="${WORK_DIR}/args3.zsh"
cat > "${FAIL3_FIXTURE}" <<'EOF'
echo "args: $*"
exit 3
EOF

# expect_no_trace_failure <label> <trace-path> <script-stdout> [status-phrase]
expect_no_trace_failure() {
  local label="$1" trace="$2" stdout="$3" status_phrase="${4:-}"
  [[ "${RUN_RC}" == "1" ]] \
    || fail "${label}: launcher must exit 1, got ${RUN_RC}; stdout: ${RUN_STDOUT}; stderr: ${RUN_STDERR}"
  [[ "${RUN_STDOUT}" == "${stdout}" ]] \
    || fail "${label}: the script must still run; stdout: ${RUN_STDOUT}"
  grep -qF "recording failed" <<< "${RUN_STDERR}" \
    || fail "${label}: stderr must say the recording failed; stderr: ${RUN_STDERR}"
  grep -qF "${trace}" <<< "${RUN_STDERR}" \
    || fail "${label}: stderr must name the missing trace ${trace}; stderr: ${RUN_STDERR}"
  if [[ -n "${status_phrase}" ]]; then
    grep -qF "${status_phrase}" <<< "${RUN_STDERR}" \
      || fail "${label}: stderr must report '${status_phrase}'; stderr: ${RUN_STDERR}"
  fi
  pass "${label}: exit 1, stderr names ${trace##*/}"
}

OUT_DIR_T11="${WORK_DIR}/t11-ct-is-dir"
mkdir -p "${OUT_DIR_T11}/args.ct"
run_launcher "${OUT_DIR_T11}" "${ARGS_FIXTURE}" one
expect_no_trace_failure "T11 args.ct is a directory" \
  "${OUT_DIR_T11}/args.ct" "args: one"

OUT_DIR_T11B="${WORK_DIR}/t11-ct-is-dir-status3"
mkdir -p "${OUT_DIR_T11B}/args3.ct"
run_launcher "${OUT_DIR_T11B}" "${FAIL3_FIXTURE}" one
expect_no_trace_failure "T11 args3.ct is a directory, script exits 3" \
  "${OUT_DIR_T11B}/args3.ct" "args: one" "status 3"

# A `<script>.ct` left in the output directory by a previous run is not this
# run's trace. The writer fails here because it cannot create the container
# (the old `args.ct` and its directory are read-only), and the launcher must
# take the writer's exit status as the verdict rather than find the old file
# and report success; the writer, for its part, must not exit 0 when it
# could not create the trace container.
# The old file must be left as it was. Permissions do not bind root, so the
# case is skipped by name when the file stays writable.
OUT_DIR_T11S="${WORK_DIR}/t11-stale-trace"
mkdir -p "${OUT_DIR_T11S}"
printf 'stale trace from a previous run' > "${OUT_DIR_T11S}/args.ct"
chmod 444 "${OUT_DIR_T11S}/args.ct"
chmod 555 "${OUT_DIR_T11S}"
if [[ -w "${OUT_DIR_T11S}/args.ct" || -w "${OUT_DIR_T11S}" ]]; then
  echo "skipped: T11 stale args.ct — read-only permissions do not bind this user"
else
  run_launcher "${OUT_DIR_T11S}" "${ARGS_FIXTURE}" one
  grep -qF "failed to create streaming CTFS container" <<< "${RUN_STDERR}" \
    || fail "T11 stale args.ct control: the writer must fail to create the container; stderr: ${RUN_STDERR}"
  expect_no_trace_failure "T11 stale args.ct, writer fails" \
    "${OUT_DIR_T11S}/args.ct" "args: one" "trace writer exited with status 1"
  [[ "$(cat "${OUT_DIR_T11S}/args.ct")" == "stale trace from a previous run" ]] \
    || fail "T11 stale args.ct: the old file must be left as it was"
  [[ ! -e "${OUT_DIR_T11S}/trace_db_metadata.json" ]] \
    || fail "T11 stale args.ct: a failed recording must not write the launcher's sidecars"
fi
chmod 755 "${OUT_DIR_T11S}"
chmod 644 "${OUT_DIR_T11S}/args.ct"

# ---------------------------------------------------------------------------
# T12. The EXIT event carries the status the process exits with, also when
# the script's EXIT action changes it with `exit`: the event must record
# the code the process really exits with, not the code that was in effect
# before the EXIT action ran. Each
# `trap_exit_*` fixture is compared with its own run without the recorder,
# as `zsh <file>` (the recorder's shell runs a script file too; `zsh -c`
# differs in the line and `$0` a script that runs off its end has): the
# recorder must exit with that status, print the same standard output and
# error (the script's path, which the recorder gives zsh in absolute form,
# normalised), and end its event stream with exactly one
# `EXIT code=<that status>`. The cargo tests check the rest of the
# recording.
# ---------------------------------------------------------------------------
FIXTURES_ZSH="${REPO_ROOT}/tests/fixtures/zsh"
for fixture in "${FIXTURES_ZSH}"/trap_exit_*.zsh; do
  name="$(basename "${fixture}" .zsh)"
  native_rc=0
  (cd "${FIXTURES_ZSH}" && zsh "${name}.zsh") \
    >"${WORK_DIR}/t12-${name}.native.out" 2>"${WORK_DIR}/t12-${name}.native.err" || native_rc=$?
  events="${WORK_DIR}/t12-${name}.events"
  rec_rc=0
  (cd "${FIXTURES_ZSH}" && zsh "${REPO_ROOT}/zsh-recorder/recorder.zsh" "${name}.zsh") \
    >"${WORK_DIR}/t12-${name}.rec.out" 2>"${WORK_DIR}/t12-${name}.rec.err" 3>"${events}" || rec_rc=$?
  [[ "${rec_rc}" == "${native_rc}" ]] \
    || fail "T12 ${name}: the recorder exited ${rec_rc}, the script exits ${native_rc} without it"
  cmp -s "${WORK_DIR}/t12-${name}.native.out" "${WORK_DIR}/t12-${name}.rec.out" \
    || fail "T12 ${name}: standard output differs from the run without the recorder: $(diff "${WORK_DIR}/t12-${name}.native.out" "${WORK_DIR}/t12-${name}.rec.out" | head -n 10)"
  native_err="$(cat "${WORK_DIR}/t12-${name}.native.err")"
  rec_err="$(cat "${WORK_DIR}/t12-${name}.rec.err")"
  rec_err="${rec_err//"${fixture}"/"${name}.zsh"}"
  [[ "${rec_err}" == "${native_err}" ]] \
    || fail "T12 ${name}: standard error differs from the run without the recorder: native '${native_err}', recorded '${rec_err}'"
  exits="$(grep -c '^EXIT ' "${events}" || true)"
  last="$(tail -n 1 "${events}")"
  [[ "${exits}" == 1 && "${last}" == "EXIT code=${native_rc}" ]] \
    || fail "T12 ${name}: expected one EXIT event, code=${native_rc}, last; got ${exits}, last event '${last}'"
  pass "T12 ${name}: exit ${native_rc}, EXIT code=${native_rc}"
done

# ---------------------------------------------------------------------------
# T13. Under an open-files limit too low to record under, the recording fails
# before the script runs, with exit 1 and a message naming the limit; at the
# lowest limit the recorder accepts, every Zsh fixture records exactly as it
# does without a limit. A recording must never fail silently under a low
# open-files limit, nor break the script's own output; it either records
# the script faithfully or refuses to start, naming the limit.
#
# Before the fix, `echo "args: $*"` run as `ulimit -n N && exec
# codetracer-zsh-recorder ...` exited 1 with messages about the launcher's
# internal lines at 12, exited 1 saying nothing at 13, and at 14 exited 0
# with a trace while the script's own `echo` failed ("cannot duplicate fd 1")
# and the recorder warned about traps the script never replaced.
#
# The runs go through codetracer-zsh-recorder ($BIN), the installed entry
# point, which is where the limit is checked: zsh cannot read the limit
# without one of the descriptors that are missing. The limit is set in a
# subshell so that it binds only the run.
# ---------------------------------------------------------------------------

# run_bin_limited <limit> <out-dir> [args...] -- runs `$BIN --out-dir <out-dir>
# args...` under `ulimit -n <limit>`. Sets RUN_RC, RUN_STDOUT and RUN_STDERR.
run_bin_limited() {
  local limit="$1" out_dir="$2"
  shift 2
  RUN_RC=0
  ( ulimit -n "${limit}" && exec "${BIN}" --out-dir "${out_dir}" "$@" ) \
    </dev/null >"${WORK_DIR}/run.out" 2>"${WORK_DIR}/run.err" || RUN_RC=$?
  RUN_STDOUT="$(cat "${WORK_DIR}/run.out")"
  RUN_STDERR="$(cat "${WORK_DIR}/run.err")"
}

# The minimum is read from the refusal itself, so that the boundary checks
# below follow the recorder's constant rather than a copy of it.
run_bin_limited 11 "${WORK_DIR}/t13-probe" "${ARGS_FIXTURE}" one
T13_MIN="$(sed -n 's/.*needs at least \([0-9][0-9]*\) .*/\1/p' <<< "${RUN_STDERR}")"
[[ "${T13_MIN}" =~ ^[0-9]+$ ]] \
  || fail "T13: under 'ulimit -n 11' the recorder must refuse and name the limit it needs; rc ${RUN_RC}; stdout: ${RUN_STDOUT}; stderr: ${RUN_STDERR}"
# The minimum must lie above every limit the recorder was seen failing at
# (11 to 14; and 15, where only the simplest script records).
(( T13_MIN > 15 )) \
  || fail "T13: the minimum open-files limit ${T13_MIN} is one the issue observed failing at"

for limit in $(seq 11 $((T13_MIN - 1))); do
  label="T13 ulimit -n ${limit}"
  out="${WORK_DIR}/t13-limit-${limit}"
  run_bin_limited "${limit}" "${out}" "${ARGS_FIXTURE}" one
  [[ "${RUN_RC}" == "1" ]] \
    || fail "${label}: the recorder must exit 1, got ${RUN_RC}; stdout: ${RUN_STDOUT}; stderr: ${RUN_STDERR}"
  [[ -z "${RUN_STDOUT}" ]] \
    || fail "${label}: the script must not run; stdout: ${RUN_STDOUT}"
  # Exactly the one message: nothing about the launcher's internals.
  expected="codetracer-zsh-recorder: the open-files limit (ulimit -n) is ${limit}, and recording a Zsh script needs at least ${T13_MIN} (raise it with 'ulimit -n ${T13_MIN}'); nothing was run"
  [[ "${RUN_STDERR}" == "${expected}" ]] \
    || fail "${label}: stderr must be exactly the open-files-limit message; got: ${RUN_STDERR}"
  [[ ! -e "${out}" ]] \
    || fail "${label}: nothing may be written for a run that was refused: $(ls -A "${out}")"
  pass "${label}: exit 1, script not run, stderr names the limit"
done

# A run with recording disabled executes the script directly and needs no
# more descriptors than the script, so it is not refused.
RUN_RC=0
( ulimit -n 11 && CODETRACER_ZSH_RECORDER_DISABLED=1 exec "${BIN}" "${ARGS_FIXTURE}" one ) \
  </dev/null >"${WORK_DIR}/run.out" 2>"${WORK_DIR}/run.err" || RUN_RC=$?
[[ "${RUN_RC}" == "0" && "$(cat "${WORK_DIR}/run.out")" == "args: one" ]] \
  || fail "T13 disabled under 'ulimit -n 11': the script must run; rc ${RUN_RC}; stdout: $(cat "${WORK_DIR}/run.out"); stderr: $(cat "${WORK_DIR}/run.err")"
pass "T13 disabled under 'ulimit -n 11': the script runs unrecorded"

# `--help` and `--version` record nothing and must always work, as for
# every recorder, so a limit below the recording minimum
# does not refuse them: from the limit the launcher needs to print them up,
# they print exactly what they print without a limit, and below it they are
# refused with a message naming that limit, never answered without the
# version. That limit is read from the refusal at 11, like the minimum.
for flag in --help --version; do
  "${BIN}" "${flag}" >"${WORK_DIR}/t13-info.ref" </dev/null \
    || fail "T13 ${flag}: fails without a limit"
  run_bin_limited 11 "${WORK_DIR}/t13-info" "${flag}"
  T13_INFO_MIN="$(sed -n 's/.*printing the help or the version needs at least \([0-9][0-9]*\) .*/\1/p' <<< "${RUN_STDERR}")"
  [[ "${T13_INFO_MIN}" =~ ^[0-9]+$ && "${T13_INFO_MIN}" -lt "${T13_MIN}" ]] \
    || fail "T13 ${flag} under 'ulimit -n 11': must be refused with the limit printing it needs, below ${T13_MIN}; rc ${RUN_RC}; stdout: ${RUN_STDOUT}; stderr: ${RUN_STDERR}"
  for limit in $(seq 11 $((T13_MIN - 1))); do
    label="T13 ${flag} under 'ulimit -n ${limit}'"
    run_bin_limited "${limit}" "${WORK_DIR}/t13-info" "${flag}"
    if (( limit >= T13_INFO_MIN )); then
      [[ "${RUN_RC}" == "0" && -z "${RUN_STDERR}" ]] \
        || fail "${label}: must exit 0 with nothing on stderr; rc ${RUN_RC}; stderr: ${RUN_STDERR}"
      cmp -s "${WORK_DIR}/run.out" "${WORK_DIR}/t13-info.ref" \
        || fail "${label}: output differs from the run without a limit: ${RUN_STDOUT}"
      pass "${label}: printed as without a limit"
    else
      expected="codetracer-zsh-recorder: the open-files limit (ulimit -n) is ${limit}, and printing the help or the version needs at least ${T13_INFO_MIN} (raise it with 'ulimit -n ${T13_INFO_MIN}')"
      [[ "${RUN_RC}" == "1" && -z "${RUN_STDOUT}" && "${RUN_STDERR}" == "${expected}" ]] \
        || fail "${label}: must exit 1 with only the open-files-limit message; rc ${RUN_RC}; stdout: ${RUN_STDOUT}; stderr: ${RUN_STDERR}"
      pass "${label}: refused, stderr names the limit"
    fi
  done
done

# At the minimum, every fixture records as it does without a limit: the same
# exit status, standard output and standard error, and the same decoded
# trace. The fixtures run from their own directory, as the cargo tests run
# them, with no arguments and no input.
t13_count=0
for fixture in "${FIXTURES_ZSH}"/*.zsh; do
  name="$(basename "${fixture}" .zsh)"
  for mode in free limited; do
    out="${WORK_DIR}/t13-${mode}-${name}"
    rc=0
    if [[ "${mode}" == limited ]]; then
      ( cd "${FIXTURES_ZSH}" && ulimit -n "${T13_MIN}" && exec "${BIN}" --out-dir "${out}" "${fixture}" ) \
        </dev/null >"${out}.out" 2>"${out}.err" || rc=$?
    else
      ( cd "${FIXTURES_ZSH}" && exec "${BIN}" --out-dir "${out}" "${fixture}" ) \
        </dev/null >"${out}.out" 2>"${out}.err" || rc=$?
    fi
    echo "${rc}" > "${out}.rc"
    [[ -f "${out}/${name}.ct" ]] \
      || fail "T13 ${name} (${mode}): no trace written; rc ${rc}; stderr: $(cat "${out}.err")"
    run_ct_print --full --strip-paths "${out}/${name}.ct" > "${out}.trace.json" \
      || fail "T13 ${name} (${mode}): ct-print could not decode the trace"
  done
  free="${WORK_DIR}/t13-free-${name}"
  limited="${WORK_DIR}/t13-limited-${name}"
  for part in rc out err trace.json; do
    # The output directory differs between the runs and may appear in the
    # recorder's own messages; it is the only difference allowed.
    if ! diff <(sed "s#${free}#OUT#g" "${free}.${part}") \
              <(sed "s#${limited}#OUT#g" "${limited}.${part}") >"${WORK_DIR}/t13.diff"; then
      fail "T13 ${name} under 'ulimit -n ${T13_MIN}': ${part} differs from the run without a limit: $(head -20 "${WORK_DIR}/t13.diff")"
    fi
  done
  t13_count=$((t13_count + 1))
done
(( t13_count > 0 )) || fail "T13: no Zsh fixtures found in ${FIXTURES_ZSH}"
pass "T13 ulimit -n ${T13_MIN}: all ${t13_count} Zsh fixtures record as they do without a limit"

# The recorder checks the move of its event channel off FD 3 and its START
# write itself, and stops before the script runs when either fails: a
# non-interactive zsh carries on after a failed redirection, so the script
# would otherwise run unrecorded. The launcher then reads the empty event
# file as the recorder having stopped before the script ran, rather than
# reporting the recorder's status as the script's.
#
# A failed move is produced through the real launcher by handing it, as the
# zsh it runs the recorder with (CODETRACER_ZSH), a wrapper that closes FD 3
# first.
T13_CLOSING_ZSH="${WORK_DIR}/zsh-closing-fd3"
printf '#!/usr/bin/env bash\nexec %q "$@" 3>&-\n' "$(command -v zsh)" > "${T13_CLOSING_ZSH}"
chmod +x "${T13_CLOSING_ZSH}"
OUT_DIR_T13M="${WORK_DIR}/t13-move"
RUN_RC=0
CODETRACER_ZSH="${T13_CLOSING_ZSH}" "${BIN}" --out-dir "${OUT_DIR_T13M}" "${ARGS_FIXTURE}" one \
  </dev/null >"${WORK_DIR}/run.out" 2>"${WORK_DIR}/run.err" || RUN_RC=$?
RUN_STDOUT="$(cat "${WORK_DIR}/run.out")"
RUN_STDERR="$(cat "${WORK_DIR}/run.err")"
[[ "${RUN_RC}" == "1" ]] \
  || fail "T13 failed FD move: the launcher must exit 1, got ${RUN_RC}; stderr: ${RUN_STDERR}"
[[ -z "${RUN_STDOUT}" ]] \
  || fail "T13 failed FD move: the script must not run unrecorded; stdout: ${RUN_STDOUT}"
grep -qF "recorder.zsh: cannot move the event stream from FD 3 to a descriptor of 10 or above" <<< "${RUN_STDERR}" \
  || fail "T13 failed FD move: stderr must say the event stream could not be moved; stderr: ${RUN_STDERR}"
grep -qF "recording failed" <<< "${RUN_STDERR}" \
  || fail "T13 failed FD move: stderr must say the recording failed; stderr: ${RUN_STDERR}"
grep -qF "(the recorder stopped with status 1 before the script ran)" <<< "${RUN_STDERR}" \
  || fail "T13 failed FD move: stderr must say the script never ran; stderr: ${RUN_STDERR}"
! grep -qF "the script exited with status" <<< "${RUN_STDERR}" \
  || fail "T13 failed FD move: the recorder's status must not be reported as the script's; stderr: ${RUN_STDERR}"
pass "T13 failed FD move: script not run, launcher says the recorder stopped first"

# A failed START write: the recorder is run directly, with FD 3 on /dev/full,
# where every write fails with ENOSPC (the launcher always hands it a fresh
# file from `mktemp`). /dev/full is Linux-only; elsewhere this case is
# skipped by name.
if [[ -c /dev/full ]]; then
  RUN_RC=0
  zsh "${REPO_ROOT}/zsh-recorder/recorder.zsh" "${ARGS_FIXTURE}" one \
    3>/dev/full </dev/null >"${WORK_DIR}/run.out" 2>"${WORK_DIR}/run.err" || RUN_RC=$?
  RUN_STDOUT="$(cat "${WORK_DIR}/run.out")"
  RUN_STDERR="$(cat "${WORK_DIR}/run.err")"
  [[ "${RUN_RC}" == "1" ]] \
    || fail "T13 failed START write: the recorder must exit 1, got ${RUN_RC}; stderr: ${RUN_STDERR}"
  [[ -z "${RUN_STDOUT}" ]] \
    || fail "T13 failed START write: the script must not run unrecorded; stdout: ${RUN_STDOUT}"
  grep -qE "recorder\.zsh: cannot write the START event to FD [0-9]+; the script was not run" <<< "${RUN_STDERR}" \
    || fail "T13 failed START write: stderr must say the START write failed; stderr: ${RUN_STDERR}"
  pass "T13 failed START write (FD 3 on /dev/full): script not run"
elif [[ "$(uname -s)" == Linux ]]; then
  fail "T13 failed START write: /dev/full is missing on Linux"
else
  echo "skipped: T13 failed START write — no /dev/full on $(uname -s)"
fi

# ---------------------------------------------------------------------------
# T14. trace_db_metadata.json is valid JSON for every path and argument.
# See T15 in tests/test_bash_recorder_cli.sh for the behaviour it checks.
# ---------------------------------------------------------------------------

# lossy_utf8_of <string> -- prints $1 with every invalid UTF-8 sequence
# replaced by U+FFFD, matching String::from_utf8_lossy.
lossy_utf8_of() {
  python3 -c '
import sys
s = sys.argv[1]
b = s.encode("utf-8", "surrogateescape")
sys.stdout.write(b.decode("utf-8", "replace"))
' "$1"
}

# native_recorded_path <path> -- the form the launcher writes for a path.
native_recorded_path() {
  case "${OSTYPE}" in
    msys* | cygwin*) cygpath -m -l -- "$1" ;;
    *) printf '%s\n' "$1" ;;
  esac
}

# expect_metadata_json <label> <out-dir> <program> <workdir> [args...]
expect_metadata_json() {
  local label="$1" out_dir="$2" program="$3" workdir="$4"
  shift 4
  local meta="${out_dir}/trace_db_metadata.json"
  local want_program want_workdir want_args got
  [[ -f "${meta}" ]] || fail "${label}: ${meta} was not written"
  jq -e . "${meta}" >/dev/null \
    || fail "${label}: ${meta} is not valid JSON: $(cat -A "${meta}" 2>&1)"
  want_program="$(lossy_utf8_of "$(native_recorded_path "${program}")")"
  want_workdir="$(lossy_utf8_of "$(native_recorded_path "${workdir}")")"
  want_args="$(
    python3 -c '
import json, sys
args = []
for s in sys.argv[1:]:
    b = s.encode("utf-8", "surrogateescape")
    args.append(b.decode("utf-8", "replace"))
json.dump(args, sys.stdout, ensure_ascii=False)
' "$@"
  )"
  got="$(jq -c '{program, workdir, args}' "${meta}")"
  jq -e --arg program "${want_program}" --arg workdir "${want_workdir}" \
    --argjson args "${want_args}" \
    '.program == $program and .workdir == $workdir and .args == $args' \
    "${meta}" >/dev/null \
    || fail "${label}: decoded metadata ${got} does not match program=${want_program} workdir=${want_workdir} args=${want_args}"
  pass "${label}: jq parsed metadata, program/workdir/args match the originals"
}

JSON_SCRIPT_BODY='echo json-marker'
JSON_PLAIN="${WORK_DIR}/json-plain.zsh"
printf '%s\n' "${JSON_SCRIPT_BODY}" > "${JSON_PLAIN}"

JSON_QUOTE_DIR="${WORK_DIR}/we\"ird"
mkdir -p "${JSON_QUOTE_DIR}"
JSON_QUOTE_SCRIPT="${JSON_QUOTE_DIR}/quoted.zsh"
printf '%s\n' "${JSON_SCRIPT_BODY}" > "${JSON_QUOTE_SCRIPT}"

JSON_TAB_DIR="${WORK_DIR}/tab"$'\t'"dir"
mkdir -p "${JSON_TAB_DIR}"
JSON_TAB_SCRIPT="${JSON_TAB_DIR}/tabbed.zsh"
printf '%s\n' "${JSON_SCRIPT_BODY}" > "${JSON_TAB_SCRIPT}"

JSON_BSLASH_DIR="${WORK_DIR}/back\\slash"
mkdir -p "${JSON_BSLASH_DIR}"
JSON_BSLASH_SCRIPT="${JSON_BSLASH_DIR}/slashed.zsh"
printf '%s\n' "${JSON_SCRIPT_BODY}" > "${JSON_BSLASH_SCRIPT}"

OUT_DIR_T14="${WORK_DIR}/t14-quote-dir"
mkdir -p "${OUT_DIR_T14}"
pushd "${JSON_QUOTE_DIR}" >/dev/null
run_launcher "${OUT_DIR_T14}" "${JSON_QUOTE_SCRIPT}" 'arg"quote' $'tab\targ' $'nl\narg' 'back\\slash'
popd >/dev/null
[[ "${RUN_RC}" == "0" ]] \
  || fail "T14 quote dir: launcher exited ${RUN_RC}; stderr: ${RUN_STDERR}"
expect_metadata_json "T14 quote in path, workdir and arguments" \
  "${OUT_DIR_T14}" "${JSON_QUOTE_SCRIPT}" "${JSON_QUOTE_DIR}" \
  'arg"quote' $'tab\targ' $'nl\narg' 'back\\slash'

OUT_DIR_T14B="${WORK_DIR}/t14-tab-path"
mkdir -p "${OUT_DIR_T14B}"
run_launcher "${OUT_DIR_T14B}" "${JSON_TAB_SCRIPT}" $'a\tb'
[[ "${RUN_RC}" == "0" ]] \
  || fail "T14 tab path: launcher exited ${RUN_RC}; stderr: ${RUN_STDERR}"
expect_metadata_json "T14 tab in path and argument" \
  "${OUT_DIR_T14B}" "${JSON_TAB_SCRIPT}" "$(pwd)" $'a\tb'

OUT_DIR_T14C="${WORK_DIR}/t14-backslash-path"
mkdir -p "${OUT_DIR_T14C}"
run_launcher "${OUT_DIR_T14C}" "${JSON_BSLASH_SCRIPT}" $'\x01\x1f'
[[ "${RUN_RC}" == "0" ]] \
  || fail "T14 backslash path: launcher exited ${RUN_RC}; stderr: ${RUN_STDERR}"
expect_metadata_json "T14 backslash in path, controls in argument" \
  "${OUT_DIR_T14C}" "${JSON_BSLASH_SCRIPT}" "$(pwd)" $'\x01\x1f'

JSON_BAD_ARG=$'pre\x80\xffpost'
OUT_DIR_T14D="${WORK_DIR}/t14-bad-utf8-arg"
mkdir -p "${OUT_DIR_T14D}"
run_launcher "${OUT_DIR_T14D}" "${JSON_PLAIN}" "${JSON_BAD_ARG}"
[[ "${RUN_RC}" == "0" ]] \
  || fail "T14 invalid UTF-8 argument: launcher exited ${RUN_RC}; stderr: ${RUN_STDERR}"
expect_metadata_json "T14 invalid UTF-8 in argument" \
  "${OUT_DIR_T14D}" "${JSON_PLAIN}" "$(pwd)" "${JSON_BAD_ARG}"

JSON_BAD_DIR="${WORK_DIR}/bad"$'\x80'"utf8"
if mkdir -p "${JSON_BAD_DIR}" 2>/dev/null && [[ -d "${JSON_BAD_DIR}" ]]; then
  JSON_BAD_SCRIPT="${JSON_BAD_DIR}/bad.zsh"
  printf '%s\n' "${JSON_SCRIPT_BODY}" > "${JSON_BAD_SCRIPT}"
  OUT_DIR_T14E="${WORK_DIR}/t14-bad-utf8-path"
  mkdir -p "${OUT_DIR_T14E}"
  pushd "${JSON_BAD_DIR}" >/dev/null
  run_launcher "${OUT_DIR_T14E}" "${JSON_BAD_SCRIPT}"
  popd >/dev/null
  [[ "${RUN_RC}" == "0" ]] \
    || fail "T14 invalid UTF-8 path: launcher exited ${RUN_RC}; stderr: ${RUN_STDERR}"
  expect_metadata_json "T14 invalid UTF-8 in path and workdir" \
    "${OUT_DIR_T14E}" "${JSON_BAD_SCRIPT}" "${JSON_BAD_DIR}"
elif [[ "$(uname -s)" == Linux ]]; then
  fail "T14: could not create a directory whose name is not UTF-8 on Linux"
else
  echo "skipped: T14 invalid UTF-8 path — this filesystem rejects such names"
fi

# ---------------------------------------------------------------------------
# T15. A missing script, an unreadable script and a folder get the status
# and, as far as possible, the message of a direct `zsh` call, and leave
# no bundle. Direct `zsh` exits 127 with `can't open input file` for all
# three. The unreadable-file case is skipped by name when read permission
# does not bind this user, so it cannot pass by accident as root.
# ---------------------------------------------------------------------------

# expect_script_open_failure <label> <script-path> <out-dir>
expect_script_open_failure() {
  local label="$1" script="$2" out_dir="$3"
  local native_rc=0 native_err
  native_err="$(zsh "${script}" 2>&1 >/dev/null)" || native_rc=$?
  run_launcher "${out_dir}" "${script}"
  [[ "${RUN_RC}" == "${native_rc}" ]] \
    || fail "${label}: launcher exited ${RUN_RC}, direct zsh exited ${native_rc}; stderr: ${RUN_STDERR}"
  [[ "${RUN_STDERR}" == "${native_err}" ]] \
    || fail "${label}: launcher stderr must match direct zsh; launcher: ${RUN_STDERR}; zsh: ${native_err}"
  [[ ! -e "${out_dir}" ]] \
    || fail "${label}: a refused script must leave no bundle, found: $(ls -A "${out_dir}" 2>/dev/null)"
  pass "${label}: exit ${RUN_RC}, message matches zsh, no bundle"
}

T15_MISSING="${WORK_DIR}/t15-missing.zsh"
expect_script_open_failure "T15 missing script" "${T15_MISSING}" "${WORK_DIR}/t15-missing-out"

T15_UNREADABLE="${WORK_DIR}/t15-unreadable.zsh"
printf '%s\n' 'echo unreadable-marker' > "${T15_UNREADABLE}"
chmod 000 "${T15_UNREADABLE}"
if [[ -r "${T15_UNREADABLE}" ]]; then
  echo "skipped: T15 unreadable script — read permission does not bind this user"
else
  expect_script_open_failure "T15 unreadable script" "${T15_UNREADABLE}" "${WORK_DIR}/t15-unreadable-out"
fi
chmod 644 "${T15_UNREADABLE}"

T15_FOLDER="${WORK_DIR}/t15-folder"
mkdir -p "${T15_FOLDER}"
expect_script_open_failure "T15 folder as script" "${T15_FOLDER}" "${WORK_DIR}/t15-folder-out"

# ---------------------------------------------------------------------------
# T16. `--out-dir` keeps the original bytes of a name that is not UTF-8.
# See T18 in tests/test_bash_recorder_cli.sh for the behaviour it checks.
# ---------------------------------------------------------------------------

T16_BAD_OUT="${WORK_DIR}/t16-out"$'\x80'
T16_LOSSY_OUT="${WORK_DIR}/t16-out"$'\xef\xbf\xbd'
if mkdir -p "${T16_BAD_OUT}" 2>/dev/null && [[ -d "${T16_BAD_OUT}" ]]; then
  mkdir -p "${T16_LOSSY_OUT}"
  printf 'stale-recording\n' > "${T16_LOSSY_OUT}/stale.txt"
  run_launcher "${T16_BAD_OUT}" "${FIXTURE}"
  [[ "${RUN_RC}" == "0" ]] \
    || fail "T16 invalid UTF-8 out-dir: launcher exited ${RUN_RC}; stderr: ${RUN_STDERR}"
  [[ -f "${T16_BAD_OUT}/fixture.ct" ]] \
    || fail "T16 invalid UTF-8 out-dir: recording was not written to the requested folder"
  [[ "$(cat "${T16_LOSSY_OUT}/stale.txt")" == "stale-recording" ]] \
    || fail "T16 invalid UTF-8 out-dir: the lossy-named folder was written; stale marker: $(cat "${T16_LOSSY_OUT}/stale.txt" 2>/dev/null)"
  [[ ! -e "${T16_LOSSY_OUT}/fixture.ct" ]] \
    || fail "T16 invalid UTF-8 out-dir: fixture.ct appeared in the lossy-named folder"
  pass "T16 --out-dir with invalid UTF-8 writes to that folder and leaves the lossy name alone"
elif [[ "$(uname -s)" == Linux ]]; then
  fail "T16: could not create an --out-dir whose name is not UTF-8 on Linux"
else
  echo "skipped: T16 invalid UTF-8 --out-dir — this filesystem rejects such names"
fi

# ---------------------------------------------------------------------------
# T17. A script whose own name is not UTF-8 is recorded, and the launcher
# finds the `.ct` the writer produced. See T19 in
# tests/test_bash_recorder_cli.sh.
# ---------------------------------------------------------------------------

T17_BAD_SCRIPT="${WORK_DIR}/bad"$'\x80'".zsh"
if printf '%s\n' 'echo bad-name-marker' > "${T17_BAD_SCRIPT}" 2>/dev/null && [[ -f "${T17_BAD_SCRIPT}" ]]; then
  OUT_DIR_T17="${WORK_DIR}/t17-bad-name-out"
  mkdir -p "${OUT_DIR_T17}"
  run_launcher "${OUT_DIR_T17}" "${T17_BAD_SCRIPT}"
  [[ "${RUN_RC}" == "0" ]] \
    || fail "T17 invalid UTF-8 script name: launcher exited ${RUN_RC}; stderr: ${RUN_STDERR}"
  grep -qF "bad-name-marker" <<< "${RUN_STDOUT}" \
    || fail "T17 invalid UTF-8 script name: script did not run; stdout: ${RUN_STDOUT}"
  [[ -f "${OUT_DIR_T17}/bad"$'\x80'".ct" ]] \
    || fail "T17 invalid UTF-8 script name: the original-stem .ct was not written; found: $(ls -A "${OUT_DIR_T17}")"
  pass "T17 script whose name is not UTF-8 is recorded under the original stem"
elif [[ "$(uname -s)" == Linux ]]; then
  fail "T17: could not create a script whose name is not UTF-8 on Linux"
else
  echo "skipped: T17 invalid UTF-8 script name — this filesystem rejects such names"
fi

echo ""
echo "test_zsh_recorder_cli: ${PASS_COUNT} assertions passed"
