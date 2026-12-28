#!/usr/bin/env bash
# ct-bash-recorder: Records a Bash script execution via trap-based instrumentation.
# FD 3 must be open and connected to ct-shell-trace-writer's stdin. The
# recorder moves that channel to a free descriptor of 10 or above before the
# script runs (see `_ct_events_fd` below).
#
# The target is run as a script file, not sourced: a sourced script sees
# `return` at the top level, `${BASH_SOURCE[1]}` and `caller` as a sourced
# file does, and whole scripts that guard on those would take the wrong
# path. Bash reads `BASH_ENV` before a non-interactive script, in the same
# shell, so the recorder is loaded from there and then returns; the script
# that follows is the shell's main script, as in a direct run.
# See: https://www.gnu.org/software/bash/manual/html_node/Bash-Startup-Files.html

# Invoked as `recorder.sh <script> [args...]`: re-enter as that script, with
# this file as `BASH_ENV`. FD 3, the scratch directory and the rest of the
# environment are inherited. The recording itself happens in the re-entered
# shell, when this file is sourced.
if [[ -z "${_CT_BASH_RECORDER_AS_SCRIPT:-}" ]]; then
    if [[ -z "${1:-}" ]]; then
        echo "Usage: recorder.sh <script.sh> [args...]" >&2
        exit 1
    fi
    _ct_target_script="$(cd "$(dirname "$1")" && pwd)/$(basename "$1")"
    shift
    _ct_recorder_file=${BASH_SOURCE[0]}
    [[ "$_ct_recorder_file" == /* ]] || _ct_recorder_file="$PWD/$_ct_recorder_file"
    export _CT_BASH_RECORDER_AS_SCRIPT=1
    export _CT_BASH_RECORDER_TARGET=$_ct_target_script
    export _CT_BASH_RECORDER_ORIG_BASH_ENV="${BASH_ENV-}"
    export BASH_ENV=$_ct_recorder_file
    exec "$BASH" "$_ct_target_script" "$@"
fi

# Loaded as `BASH_ENV`: a direct run of the script would have read the
# caller's `BASH_ENV` first, so do that before the recorder changes any
# option. Restore the caller's value afterwards; the script can read it.
if [[ -n "${_CT_BASH_RECORDER_ORIG_BASH_ENV:-}" &&
      -r "${_CT_BASH_RECORDER_ORIG_BASH_ENV}" &&
      "${_CT_BASH_RECORDER_ORIG_BASH_ENV}" != "${BASH_ENV-}" ]]; then
    # shellcheck disable=SC1090 # the caller's own startup file
    source "${_CT_BASH_RECORDER_ORIG_BASH_ENV}"
fi

# Whether the script has `errtrace` (`set -E`) and `functrace` (`set -T`)
# of its own: as this shell was started (an exported SHELLOPTS can turn
# them on, as for a direct run), before the recorder turns them on for its
# own traps. The script's ERR and RETURN actions run only where they
# do without the recorder (see "The script's own `errtrace`" and "Where the
# script's RETURN action runs").
_ct_script_errtrace=0
_ct_script_functrace=0
if [[ -n "${_ct_reentered_with_argv0:-}" &&
      ( "${_ct_reentered_errtrace-}" == 0 || "${_ct_reentered_errtrace-}" == 1 ) &&
      ( "${_ct_reentered_functrace-}" == 0 || "${_ct_reentered_functrace-}" == 1 ) ]]; then
    _ct_script_errtrace=$_ct_reentered_errtrace
    _ct_script_functrace=$_ct_reentered_functrace
    unset _ct_reentered_errtrace _ct_reentered_functrace
else
    case $- in
        *E*) _ct_script_errtrace=1 ;;
    esac
    case $- in
        *T*) _ct_script_functrace=1 ;;
    esac
fi

# These three are required for the DEBUG trap in functions and for the
# RETURN trap. They are turned on in the DEBUG trap, not here: Bash treats
# `extdebug` set while `BASH_ENV` is read as debugger mode, and a patched
# Bash then prints a warning a direct run does not.
# See: https://www.gnu.org/software/bash/manual/html_node/The-Shopt-Builtin.html (extdebug)

# The path of this file, by which the traps tell the recorder's own commands
# from the script's. `$0` cannot serve: it is the script's path.
_ct_recorder_file=${BASH_SOURCE[0]}

_ct_target_script="${_CT_BASH_RECORDER_TARGET:-}"
if [[ -z "$_ct_target_script" ]]; then
    echo "Usage: recorder.sh <script.sh> [args...]" >&2
    exit 1
fi

# `$0` is the path this shell was started with, the absolute path the
# executed-mode re-entry used, so it equals `${BASH_SOURCE[0]}` at the
# script's top level. One difference from a direct run remains: a script
# given by a relative path (`./x.sh`) sees `$0` as an absolute path.
# See: https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html#index-BASH_005fARGV0
_ct_reentry_command=""

# Bash resets `functrace`, `errtrace` and `extdebug` after `BASH_ENV` is
# read, so the DEBUG trap turns them back on before the script's first
# command (see `_ct_debug_trap`).

# Whether Bash keeps the status of each element of a pipeline when a DEBUG
# trap runs between them. Bash 4.3.0 and 4.3.1 do not: Bash runs the DEBUG
# trap in this shell before it starts each later element, and there the
# trap runner saved the pipeline a second time over the first save and put
# back nothing, so `$?` under `pipefail`, `set -e` and PIPESTATUS see the
# last element alone (`false | true` gives 0). Upstream's patch bash43-002
# fixed it, and every distributed 4.3 carries that fix. The recorder cannot
# run without its DEBUG trap, so on such a Bash the script may not behave
# as it does without the recorder. That is probed here, as the recorder
# must probe the trap behaviours that changed between releases rather than
# decide them by version number, in a command substitution that sets a DEBUG
# trap and `pipefail` and runs `false | true`; the recording goes on, and
# the loss is said once on standard error.
#
# `_CT_BASH_RECORDER_TEST_PIPELINE_STATUS_LOST`, when set, stands for the
# probe's answer (1: lost, 0: kept), so that the warning can be tested on a
# Bash that has the fix; it is not passed on to the script.
# See: https://ftp.gnu.org/gnu/bash/bash-4.3-patches/bash43-002
_ct_check_pipeline_status() {
    local _ct_lost
    if [[ -n "${_CT_BASH_RECORDER_TEST_PIPELINE_STATUS_LOST:-}" ]]; then
        _ct_lost=$_CT_BASH_RECORDER_TEST_PIPELINE_STATUS_LOST
    else
        local _ct_probe
        _ct_probe=$(\builtin trap ':' DEBUG; set -o pipefail; false | true; printf %s "$?")
        _ct_lost=0
        [[ "$_ct_probe" == 0 ]] && _ct_lost=1
    fi
    [[ "$_ct_lost" == 1 ]] || return 0
    # shellcheck disable=SC2016 # the backquotes mark names, not commands
    printf 'codetracer-bash-recorder: warning: Bash %s loses the status of pipeline elements while a DEBUG trap is set (fixed by the upstream patch bash43-002, in Bash 4.3.2); under the recorder, `pipefail`, `set -e` and PIPESTATUS may not see a failing element of a pipeline\n' "$BASH_VERSION" >&2
}
# After the re-entry above, so that it is said once.
_ct_check_pipeline_status
unset -f _ct_check_pipeline_status
unset _CT_BASH_RECORDER_TEST_PIPELINE_STATUS_LOST

# Move the event channel off FD 3 before the script runs.
#
# The script is sourced into this shell, so it shares our descriptors. FD 3
# is one scripts take for themselves (`exec 3>&1` keeps a handle on the
# original standard output; `exec 3>&-` closes it), and every event written
# to `>&3` would then go wherever the script pointed it -- onto the user's
# terminal, or nowhere -- and the trace would end at that line. The trace
# channel must stay invisible to both the script and the user, so the
# recorder keeps it out of the script's way.
#
# The channel is duplicated onto the lowest free descriptor of 10 or above
# and FD 3 is closed, leaving the script the descriptors a script normally
# uses (0-9) and the state it would have without the recorder. A script can
# still redirect or close a descriptor of 10 or above by number; that
# residual risk is accepted. Bash's `exec {var}>&3`, which picks the
# descriptor the same way, needs Bash 4.1, and the recorder supports 4.0,
# so the free descriptor is found by probing: `: >&N` fails exactly when N
# is not open. A descriptor Bash itself holds during the probe (its saved
# copy of FD 2) reads as open and is skipped, which only moves the choice up.
# See: https://www.gnu.org/software/bash/manual/html_node/Redirections.html
if ! { : >&3; } 2>/dev/null; then
    echo "recorder.sh: FD 3 is not open; run the recorder through launcher.sh" >&2
    exit 1
fi
_ct_events_fd=10
while { : >&"$_ct_events_fd"; } 2>/dev/null; do
    if (( ++_ct_events_fd > 255 )); then
        echo "recorder.sh: no free file descriptor between 10 and 255 for the event stream" >&2
        exit 1
    fi
done
# The move itself can still fail, and must be checked: a non-interactive Bash
# outside POSIX mode does not exit when a redirection on `exec` fails, it
# returns non-zero and carries on, so the script would run with no event
# channel at all and the writer would get an empty stream. The probe above
# cannot rule this out, because it reads a descriptor at or above the
# open-files limit as free (`: >&N` fails there too), and `dup2` then refuses
# it. Under `ulimit -n 12`, with 10 and 11 taken, that is FD 12. The
# recorder must then fail the recording rather than let the script run
# unrecorded. Bash's own diagnostic ("3: Bad file
# descriptor") names the source, not the descriptor it could not open, so
# it is replaced by one that does.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html (exec)
if ! eval "\\exec $_ct_events_fd>&3 3>&-" 2>/dev/null; then
    echo "recorder.sh: cannot move the event stream from FD 3 to FD $_ct_events_fd (open-files limit: $(ulimit -n)); the script was not run" >&2
    exit 1
fi

# A private directory for the variable snapshots the DEBUG trap takes (see
# `_ct_capture_variables`).
#
# Whoever runs the recorder makes it, removes it when the recording is
# over, and names it in `_CT_BASH_RECORDER_SCRATCH_DIR`: the launcher, or
# the test harness for the tests that read the raw event stream. The
# recorder cannot clean up reliably itself, since a script that `exec`s
# another program ends this shell without running the EXIT trap, so it
# makes no directory of its own: one it made would be left behind by every
# such script, and a recording leaves no temporary files behind. The
# variable is unset here,
# after the Bash 4 re-entry above has passed it on and before the variable
# baseline below, so the script and its children never see it.
#
# A directory that is not named, or cannot be used, stops the recorder
# before START, as the failures above do: without it, every step would be
# recorded without its variables. A relative name is made absolute, as it
# would stop resolving once the script changes directory.
_ct_scratch_dir="${_CT_BASH_RECORDER_SCRATCH_DIR:-}"
unset _CT_BASH_RECORDER_SCRATCH_DIR
if [[ -z "$_ct_scratch_dir" ]]; then
    echo "recorder.sh: _CT_BASH_RECORDER_SCRATCH_DIR names no scratch directory; run the recorder through launcher.sh; the script was not run" >&2
    exit 1
fi
if [[ ! -d "$_ct_scratch_dir" || ! -w "$_ct_scratch_dir" ]]; then
    echo "recorder.sh: the scratch directory '$_ct_scratch_dir' (_CT_BASH_RECORDER_SCRATCH_DIR) is not a writable directory; the script was not run" >&2
    exit 1
fi
[[ "$_ct_scratch_dir" == /* ]] || _ct_scratch_dir="$PWD/$_ct_scratch_dir"

# Quote a value for the wire protocol, without a subshell: sets `_ct_qv`.
#
# The writer ends an unquoted value at the first whitespace and reads a
# double-quoted value with `\"`, `\\` and `\n` escapes (`parse_key_values` in
# crates/ct-shell-trace-writer/src/wire_protocol.rs). Every free-form value
# an event carries goes through here: variable and argument values, command
# texts, and every path and function name, which may hold a space, a tab, a
# `"` or a `\` like any other string. A newline, which would end the event
# line, is written as the two characters `\n` inside the quotes; `\` is
# escaped first, so a backslash followed by `n` in the value arrives as
# `\\n` and is not read as a newline.
#
# It runs inside the DEBUG trap, so it sets a variable instead of printing
# into a `$(...)` that would fork each time (and, before Bash 5.1, break the
# status of a pipeline: see `_ct_capture_variables`); and a path or a function name,
# which every STEP and CALL repeats, is quoted once, when it is registered,
# and read back from `_ct_registered_paths` / `_ct_registered_funcs`. A
# glob rather than `=~`, so that quoting never touches the script's
# BASH_REMATCH. Kept the same as `_ct_inline_quote` in recorder.zsh.
_ct_inline_quote() {
    _ct_qv="$1"
    if [[ "$_ct_qv" == *[[:space:]\"\\]* ]]; then
        _ct_qv="${_ct_qv//\\/\\\\}"
        _ct_qv="${_ct_qv//\"/\\\"}"
        _ct_qv="${_ct_qv//$'\n'/\\n}"
        _ct_qv="\"$_ct_qv\""
    fi
}

# Make a source file's path absolute, without a subshell: sets `_ct_ap`.
#
# Bash reports a sourced file in BASH_SOURCE by the path it was opened by:
# `./helpers.sh` for `source ./helpers.sh`, `../bin/h.sh` for `source h.sh`
# found through a `PATH` entry `../bin`. Such a path names the file only in
# the working directory the script had at that moment, and the trace writer
# copies sources after the script has ended, from its own directory. So
# the DEBUG trap resolves a file the first time it sees it, against the
# directory the path is relative to (`_ct_resolve_source_file`), and every
# event carries the result: the wire protocol on FD 3 names each source file
# by an absolute path, so that the writer can find and copy the file even
# when the script sourced it by a relative one.
#
# The path is joined to the logical `$PWD` and normalised lexically: empty
# and `.` components are dropped and `..` removes the component before it
# (and nothing at `/`). That is the form the main script gets from the
# logical `cd "$(dirname ...)" && pwd` above, so the same file reached both
# ways is one path; it is also what `cd` does to `..`.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html#index-cd
#
# The system resolves a `..` that follows a symlinked directory from the
# link's target instead, so there the folded path names another file than
# the one Bash opened, or none (`$(dirname "$0")/../lib/x.sh` for a script
# in a symlinked `bin`). When the joined path names an existing file that
# the folded one is not (`-ef`, a stat of each, no fork), the joined path
# is kept as it is: absolute, and naming the file Bash opened.
#
# It runs inside the DEBUG trap, so it forks nothing (no `$(...)`, which
# `functrace` would also trace), uses only quoted parameter expansions and
# `case` (unaffected by the script's IFS, `noglob`, `extglob` or
# `nocasematch`), and reads `$PWD` with a default for a script under
# `set -u` that unset it; without a working directory a relative path is
# left as it is.
#
# Under an MSYS2 or Cygwin bash (Windows) a path that starts with a drive
# letter and a separator (`C:/x`, `C:\x`) is absolute as well: both
# runtimes open it as the Win32 path it is, so `source "C:/lib/x.sh"` works
# there and BASH_SOURCE reports it in that spelling. Joined to `$PWD` it
# would name `<cwd>/C:/lib/x.sh`, which `cygpath` then maps to a file name
# holding a `:`. Such a path keeps its drive, its backslashes become
# slashes (the two are the same separator to Win32) and the rest is folded
# as above. A drive-relative `C:x` is not absolute in Win32 and is left to
# the `$PWD` join. Elsewhere `C:/x` is a relative path like any other, so
# this is decided once, from `$OSTYPE`, as for `_ct_use_cygpath` below.
# https://www.msys2.org/docs/filesystem-paths/
# https://cygwin.com/cygwin-ug-net/using.html#using-pathnames
# https://learn.microsoft.com/en-us/dotnet/standard/io/file-path-formats#traditional-dos-paths
_ct_drive_paths=0
case "$OSTYPE" in
    msys* | cygwin*) _ct_drive_paths=1 ;;
esac

# True when $1 is a drive-absolute path (`X:/...` or `X:\...`) and the
# shell is a Windows one (`_ct_drive_paths`).
_ct_is_drive_path() {
    (( _ct_drive_paths )) || return 1
    case "$1" in
        [A-Za-z]:/* | [A-Za-z]:\\*) return 0 ;;
    esac
    return 1
}

_ct_absolute_path() {
    local _ct_rest="$1" _ct_comp="" _ct_out="" _ct_joined _ct_drive=""
    if _ct_is_drive_path "$_ct_rest"; then
        _ct_drive="${_ct_rest:0:2}"
        _ct_rest="${_ct_rest:2}"
        _ct_rest="${_ct_rest//\\//}"
    elif [[ "$_ct_rest" != /* ]]; then
        if [[ -z "${PWD:-}" ]]; then
            _ct_ap="$_ct_rest"
            return 0
        fi
        _ct_rest="$PWD/$_ct_rest"
    fi
    _ct_joined="$_ct_drive$_ct_rest"
    while [[ -n "$_ct_rest" ]]; do
        _ct_comp="${_ct_rest%%/*}"
        if [[ "$_ct_rest" == */* ]]; then
            _ct_rest="${_ct_rest#*/}"
        else
            _ct_rest=""
        fi
        case "$_ct_comp" in
            "" | .) ;;
            ..) _ct_out="${_ct_out%/*}" ;;
            *) _ct_out="$_ct_out/$_ct_comp" ;;
        esac
    done
    _ct_ap="$_ct_drive${_ct_out:-/}"
    if [[ -e "$_ct_joined" && ! "$_ct_ap" -ef "$_ct_joined" ]]; then
        _ct_ap="$_ct_joined"
    fi
}

# The working directories `source` and `.` commands ran in, newest last,
# each once: `_ct_source_dirs` holds them by the order they were last used
# (a sparse array; `_ct_source_dir_index` maps a directory to its index,
# and `_ct_source_dir_next` is the next index to use).
#
# Bash runs no DEBUG trap for a function definition, so a sourced file that
# only defines functions is first seen when one of them is called, and by
# then the script may have changed directory again. Its relative path is
# then resolved against the directory of the newest `source` command it
# names a file from (`_ct_resolve_source_file`).
_ct_source_dirs=()
declare -A _ct_source_dir_index
_ct_source_dir_next=0

# Remember `$PWD` as the directory of a `source` or `.` command the DEBUG
# trap is about to run. A glob, not `=~`, which would change the script's
# BASH_REMATCH; one that also matches a command that only starts with one
# of these words just adds a directory to try.
_ct_note_source_dir() {
    case "$1" in
        source[[:space:]]* | .[[:space:]]* | builtin[[:space:]]* | command[[:space:]]*) ;;
        *) return 0 ;;
    esac
    local _ct_dir="${PWD:-}"
    [[ -n "$_ct_dir" ]] || return 0
    local _ct_old="${_ct_source_dir_index[$_ct_dir]:-}"
    if [[ -n "$_ct_old" ]]; then
        (( _ct_old == _ct_source_dir_next - 1 )) && return 0
        unset "_ct_source_dirs[$_ct_old]"
    fi
    _ct_source_dirs[_ct_source_dir_next]=$_ct_dir
    _ct_source_dir_index["$_ct_dir"]=$_ct_source_dir_next
    _ct_source_dir_next=$(( _ct_source_dir_next + 1 ))
}

# The absolute path of the source file BASH_SOURCE reports as $1, seen for
# the first time in a frame named $2: sets `_ct_ap`.
#
# In the file's own `source` frame its first command has not run yet, so
# `$PWD` is the directory `source` opened it in. Anywhere else (a function
# of a file that only defines functions) the file was opened by an earlier
# `source`, and the newest directory of one in which the path names a
# regular file is taken; when there is none, `$PWD`.
_ct_resolve_source_file() {
    if [[ "$1" != /* && "$2" != source ]] && ! _ct_is_drive_path "$1"; then
        local _ct_i
        for (( _ct_i = _ct_source_dir_next - 1; _ct_i >= 0; _ct_i-- )); do
            [[ -n "${_ct_source_dirs[_ct_i]+x}" ]] || continue
            if [[ -f "${_ct_source_dirs[_ct_i]}/$1" ]]; then
                _ct_absolute_path "${_ct_source_dirs[_ct_i]}/$1"
                return 0
            fi
        done
    fi
    _ct_absolute_path "$1"
}

# The trace writer is a native executable. On Windows this recorder runs
# under an MSYS2 or Cygwin bash, whose paths (`/c/...`, `/tmp/...`) only
# that runtime can resolve, and MSYS rewrites command-line arguments but not
# the events stream. Every path sent to the writer is therefore converted
# once to Windows mixed form: drive letter, forward slashes and long names
# (`C:/Users/...`), which both the writer and the trace readers open.
# Everywhere else the path is sent unchanged.
# https://www.msys2.org/docs/filesystem-paths/
# https://cygwin.com/cygwin-ug-net/cygpath.html
_ct_use_cygpath=0
case "$OSTYPE" in
    msys* | cygwin*)
        command -v cygpath >/dev/null 2>&1 && _ct_use_cygpath=1
        ;;
esac

# Sets _ct_np to the writer's form of the path in $1. A variable rather than
# stdout, so that no subshell is spawned off Windows.
_ct_native_path() {
    _ct_np="$1"
    if (( _ct_use_cygpath )); then
        _ct_np="$(\cygpath -m -l -- "$1")" || {
            echo "ct-bash-recorder: cygpath could not convert '$1'" >&2
            _ct_np="$1"
        }
    fi
}

_ct_native_path "$_ct_target_script"
_ct_target_script_native="$_ct_np"

# Emit START event
#
# The write is checked for the same reason as the move above: a failed
# `printf` (the event file's filesystem is full, say) does not stop Bash,
# and the script would run with no START, so unrecorded. Stopping here also
# keeps the launcher's reading of an empty event file true: the recorder
# stopped before the script ran (launcher.sh, after the trace writer).
_ct_inline_quote "$_ct_target_script_native"
_ct_target_script_q=$_ct_qv
_ct_inline_quote "$BASH_VERSION"
if ! printf 'START program=%s shell=bash shell_version=%s\n' "$_ct_target_script_q" "$_ct_qv" >&"$_ct_events_fd"; then
    echo "recorder.sh: cannot write the START event to FD $_ct_events_fd; the script was not run" >&2
    exit 1
fi

# Register the main script path
printf 'PATH file=%s\n' "$_ct_target_script_q" >&"$_ct_events_fd"

# The source files already registered, by the path BASH_SOURCE reports,
# each mapped to the quoted writer form (see `_ct_native_path`) of its
# absolute path for the PATH, FUNC and STEP events (see
# `_ct_resolve_source_file`). Keyed by the reported string because that is
# all a later step offers: a function keeps the BASH_SOURCE it was defined
# with, and a step in it after another `cd` must map to the path fixed when
# the file was first seen. The same key makes one limit inherent: two
# different files reported by the same relative string from different
# directories cannot be told apart, and both are recorded as the first one
# resolved. A file that only defines
# functions has a second, narrower one: it is resolved against the newest
# `source` directory that has a file by that relative path, which is
# another file when a newer `source` ran where one by that name exists.
declare -A _ct_registered_paths
_ct_registered_paths["$_ct_target_script"]=$_ct_target_script_q

# The same files, each mapped to its absolute path, from which the source
# text of a failing `( ... )` is read on Bash 4.0 (see
# `_ct_subshell_reports`).
declare -A _ct_absolute_paths
_ct_absolute_paths["$_ct_target_script"]=$_ct_target_script

# The absolute paths a PATH event has registered: two reported strings for
# one file (`./h.sh`, and `h.sh` after a `cd`) register it once.
declare -A _ct_emitted_paths
_ct_emitted_paths["$_ct_target_script"]=1

# The functions already registered, each mapped to its quoted name for the
# FUNC and CALL events
declare -A _ct_registered_funcs

# FUNCNAME stack depth at the previous DEBUG trap, or the caller's depth after
# the RETURN trap closed a frame (initial depth is 1 for the top-level). A
# DEBUG trap deeper than this is the first command of a new frame: a CALL.
_ct_prev_depth=1

# Set once the DEBUG trap has turned `functrace`, `errtrace` and `extdebug`
# back on after Bash reset them at the end of `BASH_ENV`.
_ct_opts_restored_after_bash_env=0

# Set after the DEBUG trap before an ERR action repeated the last step, so
# the later DEBUG trap before the EXIT action can be told from it.
_ct_exit_dup_armed=0

# Flag: set to 1 inside the RETURN trap so the DEBUG trap skips processing
_ct_in_return_trap=0

# The line each handler was called at (see `_ct_recorder_handlers`).
_ct_trap_line_DEBUG=0
_ct_trap_line_ERR=0
_ct_trap_line_RETURN=0
# The line the ERR or RETURN handler that ran last for a script command
# was called at, and the shell it ran in (see `_ct_lineno_lost`).
_ct_handler_line=0
_ct_handler_pid=0

# ---------------------------------------------------------------------------
# Open frames
# ---------------------------------------------------------------------------
# One entry per frame the recorder wrote a CALL for and has not yet written
# the RETURN for, innermost last: its FUNCNAME depth as the DEBUG trap counts
# it, its name, its kind, `f` for a function and `s` for a sourced file
# (bash puts a `source` frame on FUNCNAME for `source` and `.`), and the
# command of the caller's that opened it: the step last recorded at the
# caller's depth when the frame's CALL was written (see `_ct_return_trap`),
# the script's ERR action the frame put aside, or nothing, the script's
# `errtrace` and `functrace` when the function ran `local -`, or nothing
# (see "The script's own `errtrace`"), and the script's `functrace` when
# the frame was entered (see "Where the script's RETURN action runs").
#
# Every RETURN the recorder writes pops one entry, so the event stream holds
# exactly one RETURN per CALL. A subshell (`( ... )`, `$( ... )`) inherits a
# copy of the arrays; the frames it opens are closed in the subshell, by
# the RETURN trap or, when it calls `exit`, by `_ct_close_subshell_frames`.
# See: https://www.gnu.org/software/bash/manual/html_node/Command-Execution-Environment.html
_ct_frame_depths=()
_ct_frame_names=()
_ct_frame_kinds=()
_ct_frame_cmds=()
_ct_frame_errs=()
_ct_frame_opts=()
_ct_frame_fts=()

# Who closes a frame. A function's frame is closed by the RETURN trap, which
# bash runs in the returning function's own shell, subshell or not, before
# execution resumes in the caller. A sourced file's frame is closed by the
# DEBUG trap that first runs shallower than it (the RETURN trap that `source`
# runs comes after bash has already removed the file's FUNCNAME entry, in
# the caller's context, where it looks exactly like the caller's own return).
#
# Bash runs the DEBUG trap before the first command of every trap action,
# the RETURN trap's included, with BASH_COMMAND still naming the last command
# that ran ("the command executing at the time of the trap"). So every
# RETURN trap is preceded by a DEBUG trap that is not a script command. Two
# consequences are handled below:
#
# - When a sourced file returns, that extra DEBUG trap runs at the caller's
#   depth while the file's frame is still open. It is not taken as the
#   file's end: the RETURN trap that follows closes the frame. Only a second
#   DEBUG trap that still finds the frame open closes it (`_ct_deferred_pop`),
#   which covers a script that replaced the recorder's RETURN trap.
# - A command seen once, then once more as that extra DEBUG trap, is counted
#   twice before the RETURN trap. A command seen only once before the RETURN
#   trap is the stale BASH_COMMAND of a frame that returned earlier. See
#   `_ct_note_command`.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html#index-trap
#      https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html#index-BASH_005fCOMMAND

# Set to the frame count when a DEBUG trap left a sourced file's frame open
# for the RETURN trap to close; -1 when no such frame is waiting.
_ct_deferred_pop=-1

# The last `return` or `source` command the DEBUG trap saw: its depth, its
# text and how many consecutive DEBUG traps saw it (see `_ct_note_command`).
_ct_cmd_depth=-1
_ct_cmd_text=""
_ct_cmd_hits=0

# The shell the frame arrays belong to, and how many of their entries it
# inherited from its parent. Updated by the first DEBUG trap of a subshell.
_ct_frames_pid=$BASHPID
_ct_subshell_base=0

# Set in a subshell that is about to exit (an `exit` command, or `errexit`):
# its frames are closed by its EXIT trap, and nothing after that is a script
# command to record.
_ct_subshell_exiting=0
_ct_subshell_status=0

# The recorder's own shell. `$BASHPID` differs from it in every subshell,
# `( ... )` and `$( ... )` included, while `$$` does not.
# See: https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html
_ct_recorder_pid=$BASHPID

# The step the DEBUG trap recorded last at each FUNCNAME depth (as the
# trap counts it): its file, line and command text, indexed by depth. A
# subshell inherits a copy, which describes the frames it goes on running.
# Read by the Bash 4.0 line numbering in `_ct_debug_trap`.
_ct_depth_step_file=()
_ct_depth_step_line=()
_ct_depth_step_cmd=()

# Set when the recorder's own shell is about to exit, so that the DEBUG
# trap Bash runs before the first command of the EXIT action is not taken
# for a script command: 1 after the step of the script's `exit` (the
# command text is in `_ct_exit_pending_cmd`), 2 after the ERR trap of a
# command that `errexit` stops the script at. The next DEBUG trap in this
# shell clears it, and skips itself when it is that trap: for 1, one that
# sees the same command text (a failed `exit`, `exit 1 2`, is followed by
# the script's next command instead, or by the ERR action's DEBUG trap,
# which repeats the step); for 2, one that runs with `errexit` still on.
#
# On Bash 5.0 and later that DEBUG trap sees the recorder's script-load
# command as BASH_COMMAND and is skipped for it, and Bash 4.4 unwinds the
# script's frames before the EXIT action; but Bash 4.0 runs it inside the
# script's frame, at line 1 of the action, with BASH_COMMAND the `exit`
# command or, after `errexit`, what a trap action ran last (see
# `_ct_trap_action_keeps_command` and `_ct_leftover_command`).
_ct_exit_pending=0
_ct_exit_pending_cmd=""

# BASH_COMMAND as the DEBUG trap last saw it for a command of the script:
# for the DEBUG trap Bash runs before a trap action, the command that
# triggered the trap (see `_ct_trap_action_keeps_command`).
_ct_debug_command=""
# The command text the last DEBUG trap ran for (see `_ct_debug_trap`).
_ct_prev_command=""

# The status every `return` of `_ct_return_trap` returns, and the text Bash
# gives those commands: the BASH_COMMAND a trap action leaves behind on a
# Bash before 5.1.
#
# There BASH_COMMAND follows the commands of a trap action after its first
# (see `_ct_trap_action_keeps_command`), and keeps the last of them after
# the action, until the next command of the script replaces it. The DEBUG
# trap Bash runs before the first command of the next trap action sees that
# leftover: an ERR action right after a function returned (`f` failing as
# a whole), or the RETURN action of `outer` right after `inner` returned.
# Every action of the recorder ends in `_ct_return_trap` or in
# `_ct_script_action_end`: the RETURN action's handler or its last command,
# or, in an ERR action, the RETURN trap that the return of the recorder
# function the action called last runs (`functrace` is on). So the
# leftover is the text of one of their `return` commands, all spelled the
# same, and a DEBUG trap that sees it is one for the first command of a
# trap action. It is then given the command that Bash 5.1 and later show
# there: the script's command the DEBUG trap saw last
# (`_ct_debug_command`). On Bash 5.1 and later BASH_COMMAND never takes
# this text.
_ct_trap_done=0
# shellcheck disable=SC2016 # the unexpanded command text is the point
_ct_leftover_command='return "$_ct_trap_done"'
# The DEBUG action's last command, which puts LINENO back (see
# `_ct_recorder_handlers`). Before Bash 5.1 it is still BASH_COMMAND when
# the command the DEBUG trap ran for has run, because Bash sets
# BASH_COMMAND to a simple command before its DEBUG trap and not again
# after it. A DEBUG trap that sees that text therefore runs, with no simple
# command run since, for a trap action that follows the command the DEBUG
# trap saw last (`_ct_debug_command`).
# shellcheck disable=SC2016 # the unexpanded command text is the point
_ct_debug_restore_command='LINENO=$_ct_trap_line_DEBUG'

# The depth (as the DEBUG trap counts it) a function or sourced file last
# returned into, set by `_ct_return_trap` and cleared when the next step is
# recorded; -1 for none. A leftover seen at line 1 on Bash 4.0 is the ERR
# action of the call that returned there, and the step last recorded at
# that depth is the call's.
_ct_returned_into=-1

# Whether BASH_COMMAND stays the command that triggered a trap for every
# command of the trap's action (1), or only until the first of them (0).
#
# The manual says the former, and the handlers (`_ct_err_trap`,
# `_ct_begin_script_action`) and `_ct_in_script_action_command` read
# BASH_COMMAND inside trap actions. But when a DEBUG trap is set, as the
# recorder's always is, Bash before 5.1 changes BASH_COMMAND to each
# command of the action after its first: the DEBUG trap that runs before
# that first command ends by setting `running_trap` to 0 (trap.c,
# `_run_trap_internal`), and `execute_simple_command` updates
# BASH_COMMAND whenever `running_trap` is 0. Bash 5.1 restores the
# previous `running_trap` instead (CWRU/changelog, 1/14/2020, trap.c:
# "_run_trap_internal: save and restore the value of running_trap around
# running the trap handler"). Measured with `trap : DEBUG; trap ':; echo
# "$BASH_COMMAND"' ERR; false`: `false` on Bash 5.1, 5.2 and 5.3, the
# `echo` command on 4.0, 4.4 and 5.0.
#
# So the behaviour is probed, here, in a command substitution that sets
# both traps and runs a failing command. Where it does not hold, the
# triggering command is the one the DEBUG trap saw last
# (`_ct_debug_command`).
#
# The probe is a plain assignment, not the test of an `if` or a `[[ ]]`: a
# command substitution there inherits the condition's exemption from the
# ERR trap, so its `false` would run no ERR action and the probe would
# report "does not hold" on every Bash.
# shellcheck disable=SC2016 # expanded by the probe's ERR action
_ct_probe=$(\builtin trap ':' DEBUG; builtin trap ':; printf %s "$BASH_COMMAND"' ERR; false; :)
if [[ "$_ct_probe" == false ]]; then
    _ct_trap_action_keeps_command=1
else
    _ct_trap_action_keeps_command=0
fi
unset _ct_probe

# Whether a trap action that runs inside an ERR action leaves `$?` after
# the ERR action at its own entry status (1). Bash 4.2 keeps the status a
# trap action was entered with in one variable for all of them (trap.c,
# `trap_saved_exit_value`), and puts `$?` back from it when the ERR action
# ends; so a DEBUG or RETURN action run inside the ERR action, as the
# recorder's are (`functrace`), makes `$?` the status the last of them was
# entered with. `false | ( exit 6 ); echo $?` then prints 0, and a function
# that ends with a failing subshell returns 0, where they give 6 and 5
# without the recorder (measured with Bash 4.2.0; 4.0, 4.1, 4.3 and later
# save the status per trap). There the last trap action Bash runs inside
# the recorder's ERR action is the DEBUG action before the `return` of the
# RETURN handler that `_ct_err_trap`'s own return runs, and that is entered
# with the status of the command before the `return`. So `_ct_err_trap`
# ends, where its action is the handler alone, with a command whose status
# is the failing one, and `_ct_return_trap` ends a recorder function's
# return with one whose status is the one it was entered with. The probe
# below shows the loss with an ERR action that calls a function of two
# commands and a RETURN action, in a command substitution. `functrace`,
# `errtrace` and `extdebug` are turned on inside the probe: they are not
# on in this shell while `BASH_ENV` is read.
# shellcheck disable=SC2016 # expanded by the probe
_ct_probe=$(
    set -o functrace -o errtrace
    shopt -s extdebug
    _ct_probe_e() { :; return 0; }
    _ct_probe_r() { :; }
    builtin trap '_ct_probe_e' ERR
    builtin trap '_ct_probe_r' RETURN
    false | ( exit 6 )
    printf %s "$?"
)
_ct_err_status_lost=0
[[ "$_ct_probe" == 6 ]] || _ct_err_status_lost=1
unset _ct_probe

# Whether LINENO is left at a line of a function a DEBUG trap ran once the
# function returns (1), so that a trap action that starts with no command
# of the script run since sees that line, not the script's. Bash 4.1 and
# 4.2 do: measured with a DEBUG action that calls a function and an ERR
# action that prints LINENO after a failing command, which prints a line
# of the function there, the failing command's line on 4.3 to 5.3, and 1
# on 4.0, which numbers an ERR action's lines from 1 (see `_ct_debug_trap`).
# The DEBUG action puts the line back itself (see `_ct_recorder_handlers`);
# after the ERR and RETURN handlers, the next DEBUG trap does, where it
# starts a trap action (`_ct_handler_line`). Probed, in a command
# substitution, as the probes above.
# shellcheck disable=SC2016 # expanded by the probe's ERR action
_ct_probe=$(
    _ct_probe_d() {
        :
    }
    builtin trap '_ct_probe_d' DEBUG
    builtin trap 'printf "%s %s" "$LINENO" "$_ct_probe_line"' ERR
    _ct_probe_line=$LINENO; false
    :
)
_ct_lineno_lost=0
if [[ "${_ct_probe% *}" != "${_ct_probe#* }" && "${_ct_probe% *}" != 1 ]]; then
    _ct_lineno_lost=1
fi
unset _ct_probe

# How much higher than the current line `eval` numbers the first line of
# its text: 1 on Bash 4.0 to 4.4, 0 on 5.0 and later (measured). Probed in
# the recorder's own shell, where the line is that of this file. The
# composed trap actions run the script's action by `eval` and set the line
# first so that the action's lines are numbered as Bash numbers a trap
# action's (see `_ct_compose_trap_action`).
_ct_probe_line=$LINENO; builtin eval '_ct_probe=$LINENO'
_ct_eval_shift=$(( _ct_probe - _ct_probe_line ))
unset _ct_probe _ct_probe_line
# The line `_ct_compose_trap_action`'s actions set before their `eval`, one
# per condition (set by each handler).
_ct_eval_line_DEBUG=0
_ct_eval_line_ERR=0
_ct_eval_line_RETURN=0
_ct_eval_line_EXIT=0

# ---------------------------------------------------------------------------
# A failing `( ... )` subshell
# ---------------------------------------------------------------------------
# Bash runs no DEBUG trap in the parent shell for a `( ... )` (it runs them
# for the subshell's own commands, in the subshell). What the parent's DEBUG
# trap before the ERR action of a failing subshell, and the ERR action, see
# of it depends on the release. Measured with an ERR action that prints
# BASH_COMMAND and LINENO, after `x=1` and a failing `( exit 3 )` on the
# next line, at the top level and inside a function:
#
# - Bash 5.0 and later: BASH_COMMAND is the subshell, `( exit 3 )`, and
#   LINENO its line (that of its `)`), in a function too.
# - Bash 4.3 and 4.4: the same, except that inside a function LINENO is the
#   line the function's definition starts on.
# - Bash 4.1 and 4.2: BASH_COMMAND stays the last simple command this shell
#   ran (`x=1`), and LINENO is as on 4.3.
# - Bash 4.0: BASH_COMMAND as on 4.1, and LINENO 1, because 4.0 numbers the
#   lines of an ERR action from 1 (see `_ct_debug_trap`).
#
# The text came with bash-4.3-alpha, which prints a subshell's command for
# BASH_COMMAND, and the line inside functions with bash-5.0-alpha.
# See: https://tiswww.case.edu/php/chet/bash/CHANGES
#
# Both are probed here, rather than decided by version number, with the
# probe's own DEBUG and ERR traps and a function whose failing subshell is
# not its first command: `_ct_subshell_text_known` is whether the ERR
# action names the subshell, and `_ct_subshell_line_known` whether LINENO
# there is the line of the subshell. The ERR action reads both in its first
# command, the one where every release still has the triggering command,
# and keeps them only in the probe's own shell (the subshell runs it for
# its own `false`, `errtrace` being on), the first time.
#
# This probe runs in the recorder's own shell, not in a command
# substitution as the ones above: Bash 5.3 numbers the lines of a function
# defined inside a command substitution one higher in an ERR action than
# in the function itself, which would fail the line test. No trap of the
# recorder's is set yet, and the probe's are removed again.
_ct_probe_pid=$BASHPID
_ct_probe_c=""
_ct_probe_l=""
_ct_probe_line=""
# `errtrace` so the function's failing subshell runs the ERR action. It is
# turned off again unless the script already had it: it must not stay on
# through the end of `BASH_ENV`.
_ct_probe_errtrace=0
[[ $- == *E* ]] && _ct_probe_errtrace=1
set -o errtrace
# shellcheck disable=SC2016 # expanded by the probe's ERR action
builtin trap '_ct_probe_x=$BASH_COMMAND _ct_probe_y=$LINENO; if [[ $BASHPID == "$_ct_probe_pid" && -z "$_ct_probe_c" ]]; then _ct_probe_c=$_ct_probe_x _ct_probe_l=$_ct_probe_y; fi' ERR
builtin trap ':' DEBUG
_ct_probe_f() {
    :
    _ct_probe_line=$LINENO; ( false )
    :
}
_ct_probe_f
builtin trap - DEBUG ERR
(( _ct_probe_errtrace )) || set +o errtrace
unset _ct_probe_errtrace
unset -f _ct_probe_f
_ct_subshell_text_known=0
_ct_subshell_line_known=0
[[ "$_ct_probe_c" == "( false )" ]] && _ct_subshell_text_known=1
[[ "$_ct_probe_l" == "$_ct_probe_line" ]] && _ct_subshell_line_known=1
unset _ct_probe_pid _ct_probe_c _ct_probe_l _ct_probe_line _ct_probe_x _ct_probe_y

# Where the parent does not see the subshell's text or line, the subshell
# tells it what it ran, and the parent finds the subshell in the source
# (`_ct_resolve_subshell`). Every subshell does: the first DEBUG trap of a
# subshell (`( ... )`, a command or process substitution, a pipeline
# element, a background job) appends a record to `subshell.<BASHPID of the
# shell that started it>` in the scratch directory: the starting shell's
# step count at the moment the subshell was started (`_ct_step_count`,
# which the subshell inherits), the line and the file of its first command,
# and that command's text, each ended by a NUL byte. One small write,
# without a fork. A record whose step count is the shell's current one is
# from a subshell started after the last step that shell recorded; the
# file is emptied when the shell records a step after it was written to.
_ct_subshell_reports=0
if (( ! _ct_subshell_text_known || ! _ct_subshell_line_known )); then
    _ct_subshell_reports=1
fi

# How many STEP events this shell has written: a subshell inherits the
# count of the moment it was started.
_ct_step_count=0

# The BASHPID of the shell whose records a subshell's first DEBUG trap
# wrote, kept by the subshell for its own grandchildren started before that
# trap ran (see `_ct_subshell_records`).
_ct_report_parent=0

# The fresh records of this shell's subshells (see `_ct_subshell_reports`)
# for file $1: sets the arrays `_ct_rec_line` and `_ct_rec_cmd` and returns
# 0 when there is at least one. Records from the file of the shell this
# subshell was started from are read too: a subshell started by this one
# before this one's first DEBUG trap ran wrote there.
_ct_subshell_records() {
    _ct_rec_line=() _ct_rec_cmd=()
    local _ct_pid _ct_rf _ct_count _ct_line _ct_file _ct_cmd
    for _ct_pid in "$BASHPID" "$_ct_report_parent"; do
        (( _ct_pid )) || continue
        _ct_rf="$_ct_scratch_dir/subshell.$_ct_pid"
        [[ -s "$_ct_rf" ]] || continue
        while IFS= read -r -d '' _ct_count && IFS= read -r -d '' _ct_line &&
              IFS= read -r -d '' _ct_file && IFS= read -r -d '' _ct_cmd; do
            [[ "$_ct_count" == "$_ct_step_count" && "$_ct_file" == "$1" ]] || continue
            [[ "$_ct_line" == [1-9]* && "$_ct_line" != *[!0-9]* ]] || continue
            _ct_rec_line+=("$_ct_line")
            _ct_rec_cmd+=("$_ct_cmd")
        done < "$_ct_rf" 2>/dev/null
    done
    (( ${#_ct_rec_line[@]} ))
}

# Set `_ct_reply` to the commands of the shell text $1 as the running Bash
# prints them, each of their lines without its indentation and the lines
# joined by one space, and return 0; return 1 when $1 does not parse.
#
# Bash prints a command in its own form when it prints a function
# (`declare -f`): `(exit 3)` as `( exit 3 )`, `( a ;  b )` as `( a; b )`.
# For a subshell of simple commands, pipelines and lists that is the text
# Bash 4.3 and later give BASH_COMMAND; one that holds a compound command
# (`if`, `for`, `case`, `{ }`) Bash prints over several lines both ways,
# and with other line breaks in BASH_COMMAND than in `declare -f`. The text
# is defined as a function body and printed, without a fork: the function
# is written to a file of the scratch directory and read back, and removed
# again. Nothing of $1 runs (`_ct_define_text`): the definition is nested
# in one more function than $1 has `}` characters, so that no `}` in $1
# can end the outermost definition and leave a command after it at the
# top level; a text that does not parse defines nothing. For the script's
# aliases, see `_ct_define_text`.
# See: https://www.gnu.org/software/bash/manual/html_node/Shell-Functions.html
# See: https://www.gnu.org/software/bash/manual/html_node/Aliases.html
_ct_canonical_text() {
    local _ct_n
    _ct_define_text "$1" "${2:-0}" || return 1
    _ct_n=$_ct_reply
    local _ct_out="$_ct_scratch_dir/canon.$BASHPID" _ct_line _ct_k
    { declare -f _ct_canon_0 >| "$_ct_out"; } 2>/dev/null || :
    unset -f _ct_canon_0
    local -a _ct_lines=()
    { mapfile -t _ct_lines < "$_ct_out"; } 2>/dev/null || return 1
    # Each function prints as a line with its name and one with `{`, and
    # ends with a line `}`.
    local _ct_last=$(( ${#_ct_lines[@]} - _ct_n ))
    _ct_reply=""
    for (( _ct_k = 2 * _ct_n; _ct_k < _ct_last; _ct_k++ )); do
        _ct_line=${_ct_lines[_ct_k]}
        _ct_line=${_ct_line#"${_ct_line%%[![:space:]]*}"}
        _ct_line=${_ct_line%"${_ct_line##*[![:space:]]}"}
        _ct_reply+="${_ct_reply:+ }$_ct_line"
    done
    [[ -n "$_ct_reply" ]]
}

# Define the shell text $1 as the body of the function `_ct_canon_0`,
# nested in as many functions as `_ct_canonical_text` says, without running
# any of it: sets `_ct_reply` to the number of functions and returns 0, or
# returns 1, defining nothing, when $1 does not parse. With $2 set to 1,
# aliases are never expanded.
#
# The script's aliases are expanded while the text is parsed, as Bash
# expanded them in the commands the text is compared with
# (BASH_COMMAND), unless one could make the parse run something: an alias
# whose value holds a `}` could end the outermost definition and leave a
# command after it at the top level, and an alias named `{`, `}` or like
# one of the wrapping functions would change the wrapping itself. Then
# expansion is off for the parse (`_ct_aliases_were_off`, see
# `_ct_text_has_record`).
_ct_aliases_were_off=0
# Status 0 when no alias could make `_ct_define_text` run a part of its
# text (see there).
_ct_aliases_safe() {
    local _ct_name
    for _ct_name in ${BASH_ALIASES[@]+"${!BASH_ALIASES[@]}"}; do
        case "$_ct_name" in
            '{' | '}' | _ct_canon_*) return 1 ;;
        esac
        [[ "${BASH_ALIASES[$_ct_name]}" == *\}* ]] && return 1
    done
    return 0
}

_ct_define_text() {
    local _ct_closers="${1//[!\}]/}" _ct_n _ct_k _ct_open="" _ct_close=""
    local _ct_aliases_off=0 _ct_parsed=0
    _ct_n=$(( ${#_ct_closers} + 1 ))
    for (( _ct_k = 0; _ct_k < _ct_n; _ct_k++ )); do
        _ct_open+="_ct_canon_${_ct_k}() {"$'\n'
        _ct_close+=$'\n}'
    done
    unset -f _ct_canon_0 2>/dev/null
    _ct_aliases_were_off=0
    if builtin shopt -q expand_aliases && { (( ${2:-0} )) || ! _ct_aliases_safe; }; then
        _ct_aliases_off=1
        _ct_aliases_were_off=1
        builtin shopt -u expand_aliases
    fi
    builtin eval "${_ct_open}${1}${_ct_close}" 2>/dev/null && _ct_parsed=1
    (( _ct_aliases_off )) && builtin shopt -s expand_aliases
    if (( ! _ct_parsed )) || ! declare -F _ct_canon_0 >/dev/null; then
        unset -f _ct_canon_0 2>/dev/null
        return 1
    fi
    _ct_reply=$_ct_n
}

# Status 0 when the text $1 holds the command text $2 as a whole command:
# not followed or preceded by more of a word (`echo c` is not in
# `echo caught`). The texts are Bash's printing of commands (see
# `_ct_canonical_text`), where commands are separated by blanks, `;`, `|`,
# `&`, parentheses or braces.
_ct_text_has_command() {
    local _ct_rest="$1" _ct_pre="" _ct_before _ct_after
    [[ -n "$2" ]] || return 1
    while [[ "$_ct_rest" == *"$2"* ]]; do
        _ct_before=$_ct_pre${_ct_rest%%"$2"*}
        _ct_after=${_ct_rest#*"$2"}
        if [[ -z "$_ct_before" || "$_ct_before" == *[[:space:]\;\|\&\(\{\!] ]] &&
           [[ -z "$_ct_after" || "$_ct_after" == [[:space:]\;\|\&\)\}]* ]]; then
            return 0
        fi
        # On from the occurrence's second character.
        _ct_pre=$_ct_before${2:0:1}
        _ct_rest=${2:1}$_ct_after
    done
    return 1
}

# Scan the lines of `_ct_src_lines`, the first of which is line $1 of its
# file, for the outermost `( ... )` subshells and for the `break` and
# `continue` commands: sets the arrays `_ct_ss_first` and `_ct_ss_last` to
# the lines of each subshell's `(` and `)`, and `_ct_ss_text` to its source
# text, in source order; and `_ct_bk_line` and `_ct_bk_inloop` to the line
# of each `break` or `continue` and whether it is inside a loop of the text
# (1) or not (0). A subshell inside a command or process substitution, or
# inside another subshell, is not listed: it is not a command of the shell
# the text runs in; nor is a `break` or `continue` inside one. The scan
# stops at the end of the first line after line $2 at which every
# construct the scan opened is closed again, or after the last line.
#
# Bash's parser offers no way to find where a command is, so this is a
# small scanner of the shell grammar, enough to tell a subshell's `(` and
# its `)` from the other uses of parentheses: in quotes, in comments, in
# here-documents, in `$(...)`, `<(...)`, `$((...))`, `((...))`, `[[...]]`,
# an array value `a=(...)`, a function definition's `()` and a case
# pattern's `)`.
#
# It reads one line at a time (`_ct_t`, the current line and its newline;
# `_ct_i`, the position in it), so that every character it looks at costs
# the length of its line, never that of the whole text: Bash finds the
# character at an offset of a string by walking it, and a scan of the whole
# text by offset would take time quadratic in its length.
# See: https://www.gnu.org/software/bash/manual/html_node/Shell-Syntax.html
_ct_find_subshells() {
    local _ct_ln0="$1" _ct_stop="$2"
    local _ct_li=-1 _ct_ln=$(( $1 - 1 )) _ct_t="" _ct_i=0 _ct_n=0
    local _ct_c _ct_c2 _ct_cmdpos=1 _ct_word _ct_d _ct_q _ct_from _ct_fromli
    # The open contexts, innermost last, `_ct_k` of them: `S` a subshell
    # (its `(` at line index `_ct_sli` and column `_ct_scol` of the same
    # index), `C` a command or process substitution, `Q` double quotes, `B`
    # `[[ ]]`, `L` a loop, and `K:kw`, `K:pat` and `K:body` a case command
    # before its `in`, in a pattern, and in an item's commands.
    local -a _ct_stack=() _ct_sli=() _ct_scol=() _ct_heredocs=()
    local _ct_top _ct_k=0 _ct_below _ct_loop _ct_j _ct_strip _ct_heredoc_unclosed=0
    _ct_ss_first=() _ct_ss_last=() _ct_ss_text=() _ct_bk_line=() _ct_bk_inloop=()
    while :; do
        if (( _ct_i >= _ct_n )); then
            _ct_next_line || break
        fi
        _ct_from=$_ct_i
        _ct_fromli=$_ct_li
        _ct_c=${_ct_t:_ct_i:1}
        _ct_top=""
        (( _ct_k )) && _ct_top=${_ct_stack[_ct_k - 1]}
        if [[ "$_ct_top" == Q ]]; then
            # Inside double quotes: only a substitution can open a command.
            case "$_ct_c" in
                '"') (( _ct_k--, ++_ct_i )) ;;
                \\) (( _ct_i += 2 )) ;;
                '`') _ct_skip_backquote ;;
                '$')
                    _ct_c2=${_ct_t:_ct_i+1:1}
                    if [[ "$_ct_c2" == '(' && "${_ct_t:_ct_i+2:1}" == '(' ]]; then
                        (( ++_ct_i ))
                        _ct_skip_parens
                    elif [[ "$_ct_c2" == '(' ]]; then
                        _ct_stack[_ct_k++]=C
                        (( _ct_i += 2 ))
                        _ct_cmdpos=1
                    elif [[ "$_ct_c2" == '{' ]]; then
                        (( ++_ct_i ))
                        _ct_skip_braces
                    else
                        (( ++_ct_i ))
                    fi
                    ;;
                *) (( ++_ct_i )) ;;
            esac
            continue
        fi
        case "$_ct_c" in
            $'\n')
                (( ++_ct_i ))
                [[ "$_ct_top" == K:pat ]] || _ct_cmdpos=1
                if (( ${#_ct_heredocs[@]} )); then
                    _ct_skip_heredocs
                elif (( _ct_k == 0 && _ct_ln >= _ct_stop )); then
                    break
                fi
                ;;
            ' ' | $'\t') (( ++_ct_i )) ;;
            '#')
                # A comment: to the end of the line.
                _ct_i=$(( _ct_n - 1 ))
                ;;
            ';')
                (( ++_ct_i ))
                if [[ "${_ct_t:_ct_i:1}" == [\;\&] ]]; then
                    # `;;`, `;;&` or `;&`: the end of a case item.
                    (( ++_ct_i ))
                    [[ "${_ct_t:_ct_i:1}" == '&' ]] && (( ++_ct_i ))
                    [[ "$_ct_top" == K:* ]] && _ct_stack[_ct_k - 1]=K:pat
                fi
                _ct_cmdpos=1
                ;;
            '&' | '|') (( ++_ct_i )); _ct_cmdpos=1 ;;
            '(')
                if [[ "$_ct_top" == K:pat || "$_ct_top" == B ]]; then
                    (( ++_ct_i ))
                elif [[ "${_ct_t:_ct_i+1:1}" == '(' ]]; then
                    # `((`: an arithmetic command, or that of `for ((`.
                    _ct_skip_parens
                    _ct_cmdpos=0
                elif (( _ct_cmdpos )); then
                    _ct_sli[_ct_k]=$_ct_li
                    _ct_scol[_ct_k]=$_ct_i
                    _ct_stack[_ct_k++]=S
                    (( ++_ct_i ))
                else
                    # The `()` of a function definition.
                    (( ++_ct_i ))
                    while [[ "${_ct_t:_ct_i:1}" == [[:blank:]] ]]; do (( ++_ct_i )); done
                    [[ "${_ct_t:_ct_i:1}" == ')' ]] && (( ++_ct_i ))
                    _ct_cmdpos=1
                fi
                ;;
            ')')
                (( ++_ct_i ))
                if [[ "$_ct_top" == K:pat ]]; then
                    _ct_stack[_ct_k - 1]=K:body
                    _ct_cmdpos=1
                elif [[ "$_ct_top" == S ]]; then
                    (( _ct_k-- ))
                    _ct_below=0
                    for (( _ct_j = 0; _ct_j < _ct_k; _ct_j++ )); do
                        [[ "${_ct_stack[_ct_j]}" == [SC] ]] && _ct_below=1
                    done
                    if (( ! _ct_below )); then
                        _ct_ss_first+=($(( _ct_ln0 + _ct_sli[_ct_k] )))
                        _ct_ss_last+=("$_ct_ln")
                        _ct_span_text "${_ct_sli[_ct_k]}" "${_ct_scol[_ct_k]}" "$_ct_li" "$_ct_i"
                        _ct_ss_text+=("$_ct_reply")
                    fi
                    _ct_cmdpos=0
                elif [[ "$_ct_top" == C ]]; then
                    (( _ct_k-- ))
                    _ct_cmdpos=0
                fi
                ;;
            '<' | '>')
                _ct_c2=${_ct_t:_ct_i+1:1}
                if [[ "$_ct_top" == B ]]; then
                    (( ++_ct_i ))
                elif [[ "$_ct_c2" == '(' ]]; then
                    # A process substitution.
                    _ct_stack[_ct_k++]=C
                    (( _ct_i += 2 ))
                    _ct_cmdpos=1
                elif [[ "$_ct_c$_ct_c2" == '<<' && "${_ct_t:_ct_i+2:1}" != '<' ]]; then
                    # A here-document: its body starts on the next line.
                    (( _ct_i += 2 ))
                    _ct_strip=0
                    if [[ "${_ct_t:_ct_i:1}" == '-' ]]; then
                        _ct_strip=1
                        (( ++_ct_i ))
                    fi
                    while [[ "${_ct_t:_ct_i:1}" == [[:blank:]] ]]; do (( ++_ct_i )); done
                    _ct_read_word
                    _ct_q=${_ct_word//[\'\"\\]/}
                    _ct_heredocs+=("$_ct_strip$_ct_q")
                else
                    (( ++_ct_i ))
                    [[ "${_ct_t:_ct_i:1}" == [\<\>\&\|] ]] && (( ++_ct_i ))
                fi
                ;;
            *)
                _ct_read_word
                if [[ "$_ct_top" == K:kw ]]; then
                    [[ "$_ct_word" == 'in' ]] && _ct_stack[_ct_k - 1]=K:pat
                elif [[ "$_ct_top" == K:pat ]]; then
                    [[ "$_ct_word" == 'esac' ]] && { (( _ct_k-- )); _ct_cmdpos=0; }
                elif [[ "$_ct_top" == B ]]; then
                    [[ "$_ct_word" == ']]' ]] && { (( _ct_k-- )); _ct_cmdpos=0; }
                elif (( _ct_cmdpos )) && [[ -n "$_ct_word" ]]; then
                    case "$_ct_word" in
                        'if' | 'then' | 'else' | 'elif' | 'do' | '!' | '{' | '}' | 'fi' | 'time' | 'builtin' | 'command') ;;
                        'while' | 'until') _ct_stack[_ct_k++]=L ;;
                        'for' | 'select') _ct_stack[_ct_k++]=L; _ct_cmdpos=0 ;;
                        'done') [[ "$_ct_top" == L ]] && (( _ct_k-- )) ;;
                        'break' | 'continue')
                            _ct_below=0
                            _ct_loop=0
                            for (( _ct_j = 0; _ct_j < _ct_k; _ct_j++ )); do
                                [[ "${_ct_stack[_ct_j]}" == [SC] ]] && _ct_below=1
                                [[ "${_ct_stack[_ct_j]}" == L ]] && _ct_loop=1
                            done
                            if (( ! _ct_below )); then
                                _ct_bk_line+=("$_ct_ln")
                                _ct_bk_inloop+=("$_ct_loop")
                            fi
                            _ct_cmdpos=0
                            ;;
                        'case') _ct_stack[_ct_k++]=K:kw; _ct_cmdpos=0 ;;
                        'esac')
                            [[ "$_ct_top" == K:* ]] && (( _ct_k-- ))
                            _ct_cmdpos=0
                            ;;
                        '[[') _ct_stack[_ct_k++]=B; _ct_cmdpos=0 ;;
                        *) _ct_cmdpos=0 ;;
                    esac
                fi
                ;;
        esac
        # Every branch moves on; a character none of them takes is skipped.
        (( _ct_li > _ct_fromli || _ct_i > _ct_from )) || (( ++_ct_i ))
    done
    _ct_lex_open=0
    (( _ct_k || ${#_ct_heredocs[@]} || _ct_heredoc_unclosed )) && _ct_lex_open=1
    return 0
}

# Whether the last scan ended with a construct still open (see
# `_ct_find_subshells`).
_ct_lex_open=0

# Make the next line of `_ct_src_lines` the current one of the scan (see
# `_ct_find_subshells`); status 1 after the last.
_ct_next_line() {
    (( _ct_li + 1 < ${#_ct_src_lines[@]} )) || return 1
    (( ++_ct_li, ++_ct_ln ))
    _ct_t=${_ct_src_lines[_ct_li]}$'\n'
    _ct_n=${#_ct_t}
    _ct_i=0
}

# The source text from column $2 of line index $1 up to column $4 of line
# index $3 of `_ct_src_lines`, into `_ct_reply`.
_ct_span_text() {
    if (( $1 == $3 )); then
        _ct_reply=${_ct_src_lines[$1]:$2:$4 - $2}
        return 0
    fi
    local _ct_x
    _ct_reply=${_ct_src_lines[$1]:$2}
    for (( _ct_x = $1 + 1; _ct_x < $3; _ct_x++ )); do
        _ct_reply+=$'\n'${_ct_src_lines[_ct_x]}
    done
    _ct_reply+=$'\n'${_ct_src_lines[$3]:0:$4}
}

# The word at `_ct_i` of the current line, for `_ct_find_subshells`: into
# `_ct_word`, its source text (empty when it goes on over more lines),
# leaving `_ct_i` after it. A double quote or a `$(` in it is pushed for the
# caller to go on with, and ends the word.
_ct_read_word() {
    local _ct_s=$_ct_i _ct_sl=$_ct_li _ct_ch _ct_nx
    while :; do
        if (( _ct_i >= _ct_n )); then
            break
        fi
        _ct_ch=${_ct_t:_ct_i:1}
        case "$_ct_ch" in
            [[:blank:]] | $'\n' | ';' | '&' | '|' | '<' | '>' | ')') break ;;
            '(')
                # `a=(...)`, an extended pattern `@(...)`: part of the word.
                if (( _ct_i > _ct_s )) && [[ "${_ct_t:_ct_i-1:1}" == [=@?*+!] ]]; then
                    _ct_skip_parens
                else
                    break
                fi
                ;;
            \\) (( _ct_i += 2 )) ;;
            "'") (( ++_ct_i )); _ct_skip_to "'" ;;
            '"') _ct_stack[_ct_k++]=Q; (( ++_ct_i )); break ;;
            '`') _ct_skip_backquote ;;
            '$')
                _ct_nx=${_ct_t:_ct_i+1:1}
                if [[ "$_ct_nx" == '(' && "${_ct_t:_ct_i+2:1}" == '(' ]]; then
                    (( ++_ct_i ))
                    _ct_skip_parens
                elif [[ "$_ct_nx" == '(' ]]; then
                    _ct_stack[_ct_k++]=C
                    (( _ct_i += 2 ))
                    _ct_cmdpos=1
                    break
                elif [[ "$_ct_nx" == '{' ]]; then
                    (( ++_ct_i ))
                    _ct_skip_braces
                elif [[ "$_ct_nx" == "'" ]]; then
                    (( _ct_i += 2 ))
                    _ct_skip_to "'" escapes
                else
                    (( ++_ct_i ))
                fi
                ;;
            *) (( ++_ct_i )) ;;
        esac
    done
    if (( _ct_li == _ct_sl )); then
        _ct_word=${_ct_t:_ct_s:_ct_i - _ct_s}
    else
        _ct_word=""
    fi
}

# Move `_ct_i` past the next $1 (a single quote or a backquote), across
# lines; with $2 set, a backslash escapes the character after it (see
# `_ct_find_subshells`).
_ct_skip_to() {
    local _ct_rest _ct_pre
    while :; do
        _ct_rest=${_ct_t:_ct_i}
        if [[ -n "${2-}" ]]; then
            while :; do
                _ct_pre=${_ct_rest%%[\\"$1"]*}
                [[ "$_ct_pre" != "$_ct_rest" ]] || break
                _ct_i=$(( _ct_i + ${#_ct_pre} ))
                if [[ "${_ct_t:_ct_i:1}" == "$1" ]]; then
                    (( ++_ct_i ))
                    return 0
                fi
                (( _ct_i += 2 ))
                _ct_rest=${_ct_t:_ct_i}
            done
        else
            _ct_pre=${_ct_rest%%"$1"*}
            if [[ "$_ct_pre" != "$_ct_rest" ]]; then
                _ct_i=$(( _ct_i + ${#_ct_pre} + 1 ))
                return 0
            fi
        fi
        _ct_next_line || { _ct_i=$_ct_n; return 0; }
    done
}

# Skip a backquoted command substitution at `_ct_i` (see
# `_ct_find_subshells`).
_ct_skip_backquote() {
    (( ++_ct_i ))
    _ct_skip_to '`' escapes
}

# Skip the balanced parentheses that start at `_ct_i` (an arithmetic
# expansion or command, an array value, an extended pattern), with the
# single quotes in them, across lines (see `_ct_find_subshells`).
_ct_skip_parens() {
    local _ct_depth=0 _ct_ch
    while :; do
        if (( _ct_i >= _ct_n )); then
            _ct_next_line || return 0
        fi
        _ct_ch=${_ct_t:_ct_i:1}
        case "$_ct_ch" in
            '(') (( ++_ct_depth )) ;;
            ')')
                if (( --_ct_depth == 0 )); then
                    (( ++_ct_i ))
                    return 0
                fi
                ;;
            \\) (( ++_ct_i )) ;;
            "'") (( ++_ct_i )); _ct_skip_to "'"; continue ;;
        esac
        (( ++_ct_i ))
    done
}

# Skip the braces of a parameter expansion that start at `_ct_i`, across
# lines (see `_ct_find_subshells`).
_ct_skip_braces() {
    local _ct_depth=0 _ct_ch
    while :; do
        if (( _ct_i >= _ct_n )); then
            _ct_next_line || return 0
        fi
        _ct_ch=${_ct_t:_ct_i:1}
        case "$_ct_ch" in
            '{') (( ++_ct_depth )) ;;
            '}')
                if (( --_ct_depth == 0 )); then
                    (( ++_ct_i ))
                    return 0
                fi
                ;;
            \\) (( ++_ct_i )) ;;
            "'") (( ++_ct_i )); _ct_skip_to "'"; continue ;;
        esac
        (( ++_ct_i ))
    done
}

# After the newline of a line with here-document operators: skip their
# bodies, each up to the line that is its delimiter (see
# `_ct_find_subshells`).
_ct_skip_heredocs() {
    local _ct_h _ct_line _ct_found
    for _ct_h in "${_ct_heredocs[@]}"; do
        _ct_found=0
        while _ct_next_line; do
            _ct_line=${_ct_t%$'\n'}
            if [[ "${_ct_h:0:1}" == 1 ]]; then
                while [[ "$_ct_line" == $'\t'* ]]; do _ct_line=${_ct_line#$'\t'}; done
            fi
            if [[ "$_ct_line" == "${_ct_h:1}" ]]; then
                _ct_found=1
                break
            fi
        done
        (( _ct_found )) || _ct_heredoc_unclosed=1
    done
    _ct_i=$_ct_n
    _ct_heredocs=()
}

# Find the failing `( ... )` subshell whose ERR action is about to run in
# this shell, in file $1 at FUNCNAME depth $2 (as the DEBUG trap counts it):
# sets `_ct_resolved_line` to the line of its `)`, the line Bash 5.0 and
# later give the step, and `_ct_resolved_text` to its text as this Bash
# prints it (see `_ct_canonical_text`; its source text when it does not
# parse alone), and returns 0. Returns 1 when no subshell of this shell
# that ran since its last step fits, and the failure is then that of the
# command the DEBUG trap saw last.
#
# The subshells that ran since this shell's last step reported their first
# command (`_ct_subshell_records`). The source is scanned for its outermost
# subshells
# (`_ct_find_subshells`) from the line of the step last recorded at this
# depth in this file, or from the first reported line when that is earlier
# (a loop that went round), up to the end of the first line after the last
# reported one at which every construct is closed again: usually the
# reported line itself, so that the scan's cost is that of the subshell's
# own lines (and of those between the step and the subshell), not of the
# file; reading the rest of the file into `_ct_src_lines` is one builtin
# that does not run per line of shell code. The failing one is the last of them
# that spans the line of a record and whose text holds that record's
# command: a subshell that fails runs the ERR action before any command
# after it, so a later one in the source has not run, and a command
# substitution's commands (`x=$(false)`) are not inside a subshell of this
# shell. When BASH_COMMAND already names the subshell (Bash 4.3 and 4.4),
# that text is kept.
# Status 0 when the text $1, as `_ct_canonical_text` printed it last,
# holds the command text $2, as BASH_COMMAND gives it (see
# `_ct_text_has_command`). Where $1 was printed with aliases not expanded
# (`_ct_aliases_were_off`), and $2 starts with an alias's value as Bash
# prints it (BASH_COMMAND shows a command that starts with the alias that
# way), $2 with the alias's name in its place is looked for as well.
_ct_text_has_record() {
    _ct_text_has_command "$1" "$2" && return 0
    (( _ct_aliases_were_off )) || return 1
    local _ct_name _ct_value _ct_text="$1"
    for _ct_name in ${BASH_ALIASES[@]+"${!BASH_ALIASES[@]}"}; do
        _ct_value=${BASH_ALIASES[$_ct_name]}
        [[ -n "$_ct_value" ]] || continue
        _ct_canonical_text "$_ct_value" 1 || continue
        _ct_value=$_ct_reply
        if [[ "$2" == "$_ct_value"* ]]; then
            _ct_text_has_command "$_ct_text" "$_ct_name${2#"$_ct_value"}" && return 0
        elif [[ "$_ct_value" == "$2"[\;\|\&\ ]* ]]; then
            # An alias of more commands: $2 is its first.
            _ct_text_has_command "$_ct_text" "$_ct_name" && return 0
        fi
    done
    _ct_aliases_were_off=1
    return 1
}

_ct_resolve_subshell() {
    local -a _ct_rec_line=() _ct_rec_cmd=()
    _ct_subshell_records "$1" || return 1
    local _ct_abs="${_ct_absolute_paths[$1]-}"
    [[ -n "$_ct_abs" && -r "$_ct_abs" ]] || return 1
    local _ct_from=${_ct_rec_line[0]} _ct_to=${_ct_rec_line[0]} _ct_l _ct_k _ct_r
    for _ct_l in "${_ct_rec_line[@]}"; do
        (( _ct_l < _ct_from )) && _ct_from=$_ct_l
        (( _ct_l > _ct_to )) && _ct_to=$_ct_l
    done
    if [[ "${_ct_depth_step_file[$2]-}" == "$1" ]] && (( ${_ct_depth_step_line[$2]:-0} > 0 &&
          _ct_depth_step_line[$2] < _ct_from )); then
        _ct_from=${_ct_depth_step_line[$2]}
    fi
    # Into locals of this function, the scan's results too: a variable of
    # the shell's would be in every later step's `declare -p`, which every
    # step reads (`_ct_capture_variables`).
    local -a _ct_src_lines=() _ct_ss_first=() _ct_ss_last=() _ct_ss_text=() _ct_bk_line=() _ct_bk_inloop=()
    { mapfile -t -s $(( _ct_from - 1 )) _ct_src_lines < "$_ct_abs"; } 2>/dev/null || return 1
    (( ${#_ct_src_lines[@]} )) || return 1
    local _ct_part _ct_rest
    _ct_find_subshells "$_ct_from" "$_ct_to"
    for (( _ct_k = ${#_ct_ss_text[@]} - 1; _ct_k >= 0; _ct_k-- )); do
        for (( _ct_r = 0; _ct_r < ${#_ct_rec_line[@]}; _ct_r++ )); do
            (( _ct_ss_first[_ct_k] <= _ct_rec_line[_ct_r] && _ct_rec_line[_ct_r] <= _ct_ss_last[_ct_k] )) || continue
            if ! _ct_canonical_text "${_ct_ss_text[_ct_k]}"; then
                # Not parsed alone: its source text, on one line.
                _ct_reply=""
                _ct_rest=${_ct_ss_text[_ct_k]}
                while [[ -n "$_ct_rest" ]]; do
                    _ct_part=${_ct_rest%%$'\n'*}
                    [[ "$_ct_part" == "$_ct_rest" ]] && _ct_rest="" || _ct_rest=${_ct_rest#*$'\n'}
                    _ct_part=${_ct_part#"${_ct_part%%[![:space:]]*}"}
                    _ct_reply+="${_ct_reply:+ }$_ct_part"
                done
            fi
            _ct_part=$_ct_reply
            _ct_text_has_record "$_ct_part" "${_ct_rec_cmd[_ct_r]}" || continue
            _ct_resolved_line=${_ct_ss_last[_ct_k]}
            _ct_resolved_text=$_ct_part
            return 0
        done
    done
    return 1
}

# Set `_ct_trapped_cmd` to the command that triggered the trap whose action
# the caller runs in (see `_ct_trap_action_keeps_command`).
_ct_trapped_command() {
    if (( _ct_trap_action_keeps_command )); then
        _ct_trapped_cmd=$BASH_COMMAND
    else
        _ct_trapped_cmd=$_ct_debug_command
    fi
}

# ---------------------------------------------------------------------------
# Variable capture
# ---------------------------------------------------------------------------
#
# Every step records the variables the script created: each variable visible
# at that step that is not one of the recorder's (`_ct_*`), not one that
# existed before the script started (`_ct_baseline_vars`), and not one of
# Bash's dynamic ones (`BASH_*`, `COMP_*`, `READLINE_*`).
#
# The cost of a step must not grow with the variables the script did not
# create. A shell starts with two hundred or more of them (its own and the
# environment's), and the recorder's own add as many again. Parsing a
# `declare -p` of all of them at every step made a step cost 10 ms or more,
# about ten thousand times a step of a loop of arithmetic, far more overhead
# than a recording may add to a script. So a step
# does two things:
#
# 1. It lists the names of the visible variables, without their values
#    (`_ct_list_visible_names`), and compares them, as one string, with the
#    list the step before it saw. Only when they differ does it work out
#    again which of them are the script's (`_ct_update_script_names`).
# 2. It asks `declare -p` for the script's variables only, and parses that
#    (`_ct_parse_declarations`).
#
# A variable declared without a value (`local x`, `declare -a list`, or a
# local the script `unset`) is no exception to what is recorded:
# `declare -p` prints it (`declare -- x`) and it is recorded as the empty
# string. But no name listing shows it. Only a declaration builtin makes
# one, or `unset`, and only a declaration builtin makes a nameref, whose
# value the expansions below would read through. So the step after a
# command that names one of them (`_ct_decl_seen`, kept by
# `_ct_debug_trap`) asks `declare -p` about the words of that command
# (`_ct_check_declarations`), and keeps those that turn out to be the
# script's variables without a value, or namerefs, in `_ct_declared_names`;
# every later step asks `declare -p` for them together with the listed
# ones. When the command names its variable through an expansion
# (`local "$name"`, or `declare x{1..3}`, whose names are not words of its
# text), the step takes a full scan instead (`_ct_names_dirty`):
# `declare -p` of every variable, parsed as at the baseline, which records
# what the fast path would and refreshes `_ct_declared_names` from
# everything it prints. The first step takes one too, and so does every
# step while the script has `functrace` off, when the commands of its
# functions run no DEBUG trap.
#
# Where Bash has the `@a` transformation (4.4 and later), a step reads a
# scalar without `declare -p` at all: `${!name@a}` gives its attributes
# (`i` for an integer) and `${!name}` its value, which is what the parse of
# its declaration would record. `declare -p` is still asked for an array
# (attribute `a` or `A`: it is recorded as its declaration text) and for a
# name of `_ct_declared_names`, for which the two expansions say nothing
# true: `${!name@a}` is empty for a variable without a value, and both
# follow a nameref to its target.
#
# The listing, probed once below, fastest first:
#
# - `compgen-V`: `compgen -V <array> -v` (Bash 5.3) sets an array, with no
#   output to read back.
# - `compgen`: `compgen -v`, written to the variables file and read back
#   with `mapfile`. Bash writes a builtin's output a line at a time, so this
#   costs one write per name.
# - `declare-names`: for a Bash built without programmable completion,
#   which has no `compgen` (nixpkgs' non-interactive `bash` is one), from
#   Bash 5.2 on: `declare -p` of every variable, written to the variables
#   file and read back with `mapfile`, with each line cut down to its name
#   by two expansions over the whole array (`${lines[@]%%=*}`, then
#   `${lines[@]##* }`), not by a loop. It costs a write per variable, as
#   `compgen` does. Before 5.2 a value holding a newline is printed across
#   lines, which this cannot tell from a declaration.
# - `prefix`: `"${!A@}"` to `"${!z@}"`, one expansion per character a name
#   can start with, for a Bash before 5.2 without `compgen`. Each expansion
#   sorts every variable, so it is the slowest.
#
# `compgen-V`, `compgen` and `prefix` list the names `declare -p` prints
# with a value, and `declare-names` those without one as well, each in the
# order `declare -p` prints them (by `strcmp`: `A`-`Z`, `_`, `a`-`z`). One more value, `full`,
# takes the full scan at every step: the reference the tests compare the
# others with (`_CT_BASH_RECORDER_VAR_LISTING`, read below and then unset,
# selects one the Bash has; the tests set it, nothing else should).

# The visible names the last step listed, as one string, and the script's
# variables worked out from them: the names `declare -p` is asked for.
_ct_vis_names=()
_ct_vis_sig=""
_ct_script_names=()
declare -A _ct_declared_names
# 1 when the next step takes a full scan. The first one does.
_ct_names_dirty=1
# The texts of the declaration commands that ran since the last step, and of
# the one about to run, one per line (see `_ct_debug_trap`).
_ct_decl_seen=""
_ct_decl_this=""

# The variables file of this shell (`vars.$BASHPID` in the scratch
# directory) and the two descriptors it is written and read by.
#
# `declare -p` and `compgen -v` are written to a file and read back, rather
# than captured with `$(...)`, because the DEBUG trap must not fork. Bash
# runs the DEBUG trap of each command of a pipeline in the shell that runs
# the pipeline, before it forks that command, and before Bash 5.1 a child
# process started there (a command substitution, a subshell) is taken into
# the pipeline being built: for `false | true` the command substitution of
# the DEBUG trap of `true` replaces `false` in the pipeline's statuses.
# `PIPESTATUS` then lacks the failure, `pipefail` gives the pipeline status
# 0, and a script under `set -eo pipefail` runs on past the failure instead
# of stopping there. Measured with
# `set -o pipefail; trap ': $(:)' DEBUG; false | true; echo $?`: 0 on Bash
# 4.0, 4.4 and 5.0, 1 on 5.1 and later; without the command substitution in
# the trap, 1 on all of them. The fix is in bash-5.1-alpha ("Fixed several
# problems caused by running the DEBUG trap on simple commands executed as
# part of a pipeline").
# See: https://tiswww.case.edu/php/chet/bash/CHANGES (bash-5.1-alpha, gg)
#
# The file is opened once per shell, for appending and for reading, and is
# not truncated at every step: truncating a file costs far more than writing
# a line to it on some file systems (about 100 us on ZFS, against 25 us for
# the whole append-and-read), and each step writes only a few lines. Every
# step reads to the end of what it wrote, so the read descriptor is always at
# the end; the file is emptied and the read descriptor reopened after a full
# scan and every `_ct_vars_rotate_every` steps, so that it stays small. The
# descriptors are numbers from 10 up that are not open (Bash 4.0 has no
# `{var}>` redirection), and every step checks that both still refer to the
# file (`-ef`, which Bash answers for `/dev/fd/N` from the descriptor
# itself): a script that closes them, or opens a file of its own on one of
# their numbers, gets a new pair, and the recorder never writes to the
# script's file or reads from it.
#
# One file per shell (`$BASHPID`), so a subshell running beside its parent
# (`f &`, a pipeline element) never reads the parent's snapshot. `>|`
# creates it even under the script's `set -o noclobber`. When the two
# descriptors cannot be opened (no free one under a low open-files limit),
# the file is written with `>|` and read by name at every step instead.
# When it cannot be written or read at all (the directory is gone, the
# script's `umask` made the file unreadable), the step's variables are not
# recorded, silently.
_ct_vars_pid=-1
_ct_vars_file=""
_ct_vars_wfd=-1
_ct_vars_rfd=-1
_ct_vars_writes=0
_ct_vars_rotate_every=256

# Status 0 when this shell's variables file can be used; opens it first if
# it has not been in this shell yet, or no longer is.
_ct_vars_ready() {
    if (( _ct_vars_pid == BASHPID )); then
        (( _ct_vars_wfd < 0 )) && return 0
        [[ /dev/fd/$_ct_vars_wfd -ef $_ct_vars_file && /dev/fd/$_ct_vars_rfd -ef $_ct_vars_file ]] && return 0
        # A descriptor no longer refers to the file. Its number may be the
        # script's now, so it is left as it is.
    fi
    _ct_vars_pid=$BASHPID
    _ct_vars_file="$_ct_scratch_dir/vars.$BASHPID"
    _ct_vars_wfd=-1
    _ct_vars_rfd=-1
    _ct_vars_writes=0
    { : >| "$_ct_vars_file"; } 2>/dev/null || return 1
    local _ct_fd=10 _ct_w=-1
    while (( _ct_fd <= 255 )); do
        # Never the event stream's number, even when the script has closed
        # it: the events written there would be read back as names.
        if (( _ct_fd != _ct_events_fd )) && ! { : >&"$_ct_fd"; } 2>/dev/null; then
            if (( _ct_w < 0 )); then
                eval "\\exec $_ct_fd>>\"\$_ct_vars_file\"" 2>/dev/null || break
                _ct_w=$_ct_fd
            else
                if eval "\\exec $_ct_fd<\"\$_ct_vars_file\"" 2>/dev/null; then
                    _ct_vars_wfd=$_ct_w
                    _ct_vars_rfd=$_ct_fd
                else
                    eval "\\exec $_ct_w>&-" 2>/dev/null
                fi
                break
            fi
        fi
        _ct_fd=$(( _ct_fd + 1 ))
    done
    if (( _ct_vars_rfd < 0 && _ct_w >= 0 )); then
        eval "\\exec $_ct_w>&-" 2>/dev/null
    fi
    [[ -r "$_ct_vars_file" ]]
}

# Empty this shell's variables file, and reopen the read descriptor at its
# start. Only with the two descriptors open.
_ct_vars_rotate() {
    _ct_vars_writes=0
    { : >| "$_ct_vars_file"; } 2>/dev/null || :
    eval "\\exec $_ct_vars_rfd<\"\$_ct_vars_file\"" 2>/dev/null || _ct_vars_pid=-1
    return 0
}

# Whether `declare -p` prints a value holding a newline across lines.
#
# Bash 5.2 and later print such a value in `$'...'` form, so every
# declaration is one line: `declare -- multi=$'line1\nline2'`, and an array
# `declare -a arr=([0]="x" [1]=$'y\nz')`. Bash 4.0 prints it inside double
# quotes with the newline itself, so the declaration goes on over the
# following lines: `declare -- multi="line1` and then `line2"`, and an array
# `declare -a arr='([0]="x" [1]="y` and then `z")'`; so do 4.2 and 4.3.
# Bash 4.4 to 5.1 print a scalar that way and an array's elements in
# `$'...'` form. A line that continues a value can look like a declaration
# of its own (a value `$'x\ndeclare -- phantom="y"'`), and must not be read
# as one, or the script would be recorded with a variable it never set (see
# `_ct_parse_declarations`).
#
# Probed once, here, rather than decided by version number: a probe
# variable holding a newline is printed to a file of the scratch directory
# and read back (no `$(...)`, as in `_ct_capture_variables`). It is unset
# again before the variable baseline below is taken.
_ct_decl_multiline=0
_ct_decl_probe=$'a\nb'
_ct_decl_probe_lines=0
if { declare -p _ct_decl_probe >| "$_ct_scratch_dir/decl-probe"; } 2>/dev/null; then
    while IFS= read -r _ct_decl_probe_line; do
        _ct_decl_probe_lines=$(( _ct_decl_probe_lines + 1 ))
    done < "$_ct_scratch_dir/decl-probe"
    (( _ct_decl_probe_lines > 1 )) && _ct_decl_multiline=1
fi
unset _ct_decl_probe _ct_decl_probe_line _ct_decl_probe_lines

# The way the visible names are listed (see "Variable capture"), probed
# once, now that `_ct_decl_multiline` is known.
_ct_var_listing=prefix
if builtin compgen -V _ct_listing_probe -v 2>/dev/null; then
    _ct_var_listing=compgen-V
elif builtin compgen -v >/dev/null 2>&1; then
    _ct_var_listing=compgen
elif (( ! _ct_decl_multiline )); then
    _ct_var_listing=declare-names
fi
# A test that selects one is told which one ran, since one the Bash lacks
# is not used.
if [[ -n "${_CT_BASH_RECORDER_VAR_LISTING:-}" ]]; then
    case "$_CT_BASH_RECORDER_VAR_LISTING" in
        full|prefix) _ct_var_listing=$_CT_BASH_RECORDER_VAR_LISTING ;;
        compgen) [[ "$_ct_var_listing" == compgen* ]] && _ct_var_listing=compgen ;;
        declare-names) (( _ct_decl_multiline )) || _ct_var_listing=declare-names ;;
    esac
    echo "recorder.sh: variable listing: $_ct_var_listing" >&2
fi
unset _CT_BASH_RECORDER_VAR_LISTING _ct_listing_probe

# Status 0 when $1, a line of `declare -p` that ends with `\"`, ends a value
# in double quotes there: when an even number of backslashes comes before
# its last `"` (see `_ct_parse_declarations`). Called only for such a line,
# which is rare.
_ct_decl_closing_quote() {
    local _ct_t="${1%\"}" _ct_n=0
    while [[ "$_ct_t" == *\\ ]]; do
        _ct_t="${_ct_t%\\}"
        _ct_n=$(( _ct_n + 1 ))
    done
    (( _ct_n % 2 == 0 ))
}

# Parse the `declare -p` output this shell just wrote to its variables file,
# read from the descriptor $2 (0 when the caller redirected the file there),
# up to its end. $1 says what to do with each declaration:
#
# - `baseline`: add its name to `_ct_baseline_vars` (before the script runs).
# - `emit`: emit the VAR event of a variable of the script.
# - `full`: the same, for a full scan of every variable; it also collects the
#   script's variables without a value, and its namerefs, into
#   `_ct_declared_names`.
# - `declared`: no event; a variable of the script without a value, or a
#   nameref, is added to `_ct_declared_names`, and any other is taken out of
#   it.
#
# Reading the declarations. Each line that starts a declaration gives the
# flags and the name; the value of a scalar is read from the variable
# itself, and the text after the `=` is used only for an array or a
# nameref (flag `a`, `A` or `n`). In the multi-line mode of
# `_ct_decl_multiline`, `_ct_decl_open` is nonzero while a declaration goes
# on over the following lines: 1 for a value in double quotes that is not
# closed yet, 2 for an array in the `'(...)'` wrapper that is not closed
# yet. A line read while it is nonzero continues that declaration and is
# never read as a declaration of its own.
#
# Inside the double quotes Bash escapes `"`, `\`, `$` and `` ` `` with a
# backslash, and prints a newline as itself. So the only `"` not preceded
# by an escaping backslash are the opening and the closing quote, and a
# value is closed by a line that ends with a `"` after an even number of
# backslashes (a lone backslash at the end of a line cannot be an escape,
# since a backslash itself is printed `\\`). The opening quote follows the
# `=`, so a count of the backslashes before the closing one stops there.
# See: https://www.gnu.org/software/bash/manual/html_node/Double-Quotes.html
# The elements of an array in the wrapper are in double quotes too, and a
# single quote inside the wrapper is printed `'\''`, so the wrapper's own
# closing `)'` is the only place where a line can end with `)` and a single
# quote: `)'\''` ends with two single quotes.
#
# A full scan runs every line of every variable through this loop, so it
# runs as few commands per line as it can: under the recorder's `extdebug`
# and `functrace` each command, and each function call, costs, and a parser
# called per line made a recording under Bash 4.0 take about twice as long
# as before. The usual line takes a few prefix and suffix removals for its
# flags and name and, in the multi-line mode, one suffix match for where
# it ends; only a line that ends with `\"` calls `_ct_decl_closing_quote`.
# Never a scan of the line: a scan by pattern substitution
# (`${text//[!\"]/}`) takes Bash 4.0 more than a minute for a value of
# 20 kB. A removal like `${text%%[!-[:alpha:]]*}` stops at the first
# character that ends the match.
#
# A line that starts a declaration is `declare`, its flags, the name and,
# if a value follows, `=` and the value, which starts with a `"` (a
# scalar's, or a nameref's), with the `'(` of an array in the wrapper, or
# with the `(` of an array (Bash 4.4 and later). It is read with globs and
# parameter expansions, not `[[ =~ ]]`, which would replace the script's
# BASH_REMATCH (see `_ct_trim`).
_ct_parse_declarations() {
    local _ct_mode=$1 _ct_from=$2
    # Bash 4.0 matches `_ct_inline_quote`'s `[[:space:]]` pattern wrongly
    # under a script's `IFS=:` (a value `a:b c` was left unquoted), so the
    # parse runs with the IFS the fast path of `_ct_capture_variables` has.
    local IFS=' '
    [[ "$_ct_mode" == full ]] && _ct_declared_names=()
    # An array whose declaration goes on over several lines is emitted once
    # its last line has been read: `_ct_pending_name` names it, and
    # `_ct_pending_text` holds its text so far.
    local _ct_decl_line _ct_pending_name="" _ct_pending_text="" _ct_pending_type=""
    local _ct_flags _ct_varname _ct_type_flag _ct_value _ct_decl_open=0 _ct_after
    while IFS= read -r -u "$_ct_from" _ct_decl_line; do
        if (( _ct_decl_open )); then
            # A line that continues the declaration before it: is it the
            # last one?
            if (( _ct_decl_open == 2 )); then
                [[ "$_ct_decl_line" == *\)\' ]] && _ct_decl_open=0
            elif [[ "$_ct_decl_line" == \" || "$_ct_decl_line" == *[!\\]\" ]] ||
                 { [[ "$_ct_decl_line" == *\" ]] && _ct_decl_closing_quote "$_ct_decl_line"; }; then
                _ct_decl_open=0
            fi
            # It completes a pending array.
            if [[ -n "$_ct_pending_name" ]]; then
                _ct_pending_text+=$'\n'"$_ct_decl_line"
                if (( ! _ct_decl_open )); then
                    _ct_emit_array_var "$_ct_pending_name" "$_ct_pending_text" "$_ct_pending_type"
                    _ct_pending_name=""
                fi
            fi
            continue
        fi
        # `declare` and blanks, the flags (`-` and letters) and blanks, and
        # the name; `_ct_after` keeps the rest of the line: nothing, or `=`
        # and the value. Bash prints one blank between them; more are
        # accepted all the same.
        [[ "$_ct_decl_line" == "declare "* ]] || continue
        _ct_after=${_ct_decl_line#declare }
        _ct_after=${_ct_after#"${_ct_after%%[! ]*}"}
        _ct_flags=${_ct_after%%[!-[:alpha:]]*}
        _ct_after=${_ct_after:${#_ct_flags}}
        [[ -n "$_ct_flags" && "$_ct_after" == " "* ]] || continue
        _ct_after=${_ct_after#"${_ct_after%%[! ]*}"}
        _ct_varname=${_ct_after%%[!_[:alnum:]]*}
        [[ "$_ct_varname" == [_[:alpha:]]* ]] || continue
        _ct_after=${_ct_after:${#_ct_varname}}
        if (( _ct_decl_multiline )); then
            # Does the declaration go on over the following lines? The usual
            # line, a value in double quotes that it closes, takes one match.
            case "$_ct_after" in
                =\")
                    # The line ends with the opening quote: the value starts
                    # with a newline.
                    _ct_decl_open=1
                    ;;
                =\"*)
                    [[ "$_ct_decl_line" == *[!\\]\" ]] ||
                        { [[ "$_ct_decl_line" == *\" ]] && _ct_decl_closing_quote "$_ct_decl_line"; } ||
                        _ct_decl_open=1
                    ;;
                =\'\(*)
                    [[ "$_ct_decl_line" == *\)\' ]] || _ct_decl_open=2
                    ;;
            esac
        fi

        if [[ "$_ct_mode" == baseline ]]; then
            _ct_baseline_vars["$_ct_varname"]=1
            continue
        fi

        # Skip internal recorder variables
        [[ "$_ct_varname" == _ct_* ]] && continue
        # Skip any variable that existed before the user script was sourced
        [[ -n "${_ct_baseline_vars[$_ct_varname]+x}" ]] && continue
        # Skip bash internals that may be created dynamically
        [[ "$_ct_varname" == BASH_* ]] && continue
        [[ "$_ct_varname" == COMP_* ]] && continue
        [[ "$_ct_varname" == READLINE_* ]] && continue

        # A variable of the script without a value, which no name listing
        # shows, or a nameref (see "Variable capture").
        if [[ "$_ct_mode" == full ]] && [[ "$_ct_after" != =* || "$_ct_flags" == *n* ]]; then
            _ct_declared_names["$_ct_varname"]=1
        elif [[ "$_ct_mode" == declared ]]; then
            if [[ "$_ct_after" != =* || "$_ct_flags" == *n* ]]; then
                _ct_declared_names["$_ct_varname"]=1
            else
                unset "_ct_declared_names[$_ct_varname]"
            fi
            continue
        fi
        # Determine type flag from declare flags
        _ct_type_flag="s"
        if [[ "$_ct_flags" == *A* ]]; then
            _ct_type_flag="A"
        elif [[ "$_ct_flags" == *a* ]]; then
            _ct_type_flag="a"
        elif [[ "$_ct_flags" == *i* ]]; then
            _ct_type_flag="i"
        fi

        # The text after the `=`, for an array or a nameref (empty when
        # there is none, as for `declare -a arr`).
        _ct_value=""
        if [[ "$_ct_after" == =* && "$_ct_flags" == *[aAn]* ]]; then
            _ct_value=${_ct_after#=}
        fi

        if [[ "$_ct_type_flag" == [aA] ]]; then
            # An array is recorded as its declaration text (the trace bridge
            # stores it as a String). One that goes on over more lines is
            # completed from them first.
            if (( _ct_decl_open )); then
                _ct_pending_name=$_ct_varname
                _ct_pending_text=$_ct_value
                _ct_pending_type=$_ct_type_flag
            else
                _ct_emit_array_var "$_ct_varname" "$_ct_value" "$_ct_type_flag"
            fi
            continue
        fi

        if [[ "$_ct_flags" == *n* ]]; then
            # A nameref is recorded as the name it refers to, which is its
            # declaration text: a variable name needs no escapes.
            _ct_strip_outer_quotes "$_ct_value"
            _ct_value=$_ct_sv
        else
            # A scalar: the value is read from the variable itself, not
            # undone from Bash's quoting of it, which escapes `"`, `\`, `$`
            # and `` ` `` and prints control characters in `$'...'` form
            # (Bash 5.2 and later) or a newline across lines (before 5.2).
            # The default keeps a declared but unset variable
            # (`declare -- x`, no `=`) from failing under the script's
            # `set -u`.
            _ct_value=${!_ct_varname-}
        fi

        # Emit VAR event with quoted value
        _ct_inline_quote "$_ct_value"
        printf 'VAR name=%s value=%s type=%s\n' "$_ct_varname" "$_ct_qv" "$_ct_type_flag" >&"$_ct_events_fd"
    done
    # A declaration the file ended inside of (it cannot be, unless the file
    # was cut short) is emitted with the text that was read.
    if [[ -n "$_ct_pending_name" ]]; then
        _ct_emit_array_var "$_ct_pending_name" "$_ct_pending_text" "$_ct_pending_type"
    fi
    return 0
}

# Write `declare -p` of the variables named in "$@" (of every variable, with
# no argument) to this shell's variables file, and parse it in mode $1 (see
# `_ct_parse_declarations`). A name that is gone since it was listed (a
# local of a function that returned) is skipped by `declare -p` itself.
_ct_scan_declarations() {
    local _ct_mode=$1
    shift
    # `"$@"` with no argument is an error under the script's `set -u` in
    # Bash 4.0, which would end the script: the full scan names nothing.
    if (( $# == 0 )); then
        set -- -p
    else
        set -- -p "$@"
    fi
    # `declare -p` fails when one of the names is gone, after printing the
    # others; under the script's `set -e` that failure would end the script.
    if (( _ct_vars_wfd >= 0 )); then
        { builtin declare "$@" >&"$_ct_vars_wfd"; } 2>/dev/null || :
        _ct_parse_declarations "$_ct_mode" "$_ct_vars_rfd"
        if [[ "$_ct_mode" == full || "$_ct_mode" == baseline ]] ||
           (( ++_ct_vars_writes >= _ct_vars_rotate_every )); then
            _ct_vars_rotate
        fi
    else
        { builtin declare "$@" >| "$_ct_vars_file"; } 2>/dev/null || :
        [[ -r "$_ct_vars_file" ]] || return 0
        _ct_parse_declarations "$_ct_mode" 0 < "$_ct_vars_file"
        # Emptied once read, so that the snapshot of every subshell the
        # script started does not stay in the directory until the recording
        # ends.
        { : >| "$_ct_vars_file"; } 2>/dev/null || :
    fi
    return 0
}

# List the names of the visible variables into `_ct_vis_names`, in the
# order `declare -p` prints them (see "Variable capture" for the ways).
_ct_list_visible_names() {
    case "$_ct_var_listing" in
        compgen-V)
            builtin compgen -V _ct_vis_names -v
            ;;
        compgen)
            _ct_vars_ready || return 0
            if (( _ct_vars_wfd >= 0 )); then
                builtin compgen -v >&"$_ct_vars_wfd" || :
                builtin mapfile -t -u "$_ct_vars_rfd" _ct_vis_names || :
                (( ++_ct_vars_writes >= _ct_vars_rotate_every )) && _ct_vars_rotate
            else
                { builtin compgen -v >| "$_ct_vars_file"; } 2>/dev/null &&
                    builtin mapfile -t _ct_vis_names < "$_ct_vars_file"
            fi
            ;;
        declare-names)
            _ct_vars_ready || return 0
            if (( _ct_vars_wfd >= 0 )); then
                { builtin declare -p >&"$_ct_vars_wfd"; } 2>/dev/null || :
                builtin mapfile -t -u "$_ct_vars_rfd" _ct_vis_names || :
                # The whole listing is written at every step: the file is
                # emptied sooner.
                _ct_vars_writes=$(( _ct_vars_writes + 16 ))
                (( _ct_vars_writes >= _ct_vars_rotate_every )) && _ct_vars_rotate
            else
                { builtin declare -p >| "$_ct_vars_file"; } 2>/dev/null &&
                    builtin mapfile -t _ct_vis_names < "$_ct_vars_file"
            fi
            # `declare -a arr=([0]="x")` to `declare -a arr`, to `arr`.
            _ct_vis_names=("${_ct_vis_names[@]%%=*}")
            _ct_vis_names=("${_ct_vis_names[@]##* }")
            ;;
        *)
            _ct_vis_names=(
                "${!A@}" "${!B@}" "${!C@}" "${!D@}" "${!E@}" "${!F@}" "${!G@}"
                "${!H@}" "${!I@}" "${!J@}" "${!K@}" "${!L@}" "${!M@}" "${!N@}"
                "${!O@}" "${!P@}" "${!Q@}" "${!R@}" "${!S@}" "${!T@}" "${!U@}"
                "${!V@}" "${!W@}" "${!X@}" "${!Y@}" "${!Z@}" "${!_@}"
                "${!a@}" "${!b@}" "${!c@}" "${!d@}" "${!e@}" "${!f@}" "${!g@}"
                "${!h@}" "${!i@}" "${!j@}" "${!k@}" "${!l@}" "${!m@}" "${!n@}"
                "${!o@}" "${!p@}" "${!q@}" "${!r@}" "${!s@}" "${!t@}" "${!u@}"
                "${!v@}" "${!w@}" "${!x@}" "${!y@}" "${!z@}"
            )
            ;;
    esac
    return 0
}

# Work out `_ct_script_names` from `_ct_vis_names` and `_ct_declared_names`:
# the script's variables, with or without a value, in the order `declare -p`
# prints them. Only called when the listed names changed.
_ct_update_script_names() {
    # `strcmp` order for the comparisons below, whatever the script's locale.
    local LC_ALL=C
    local _ct_n _ct_i
    local -A _ct_listed=()
    _ct_script_names=()
    for _ct_n in "${_ct_vis_names[@]}"; do
        [[ "$_ct_n" == _ct_* || "$_ct_n" == BASH_* || "$_ct_n" == COMP_* || "$_ct_n" == READLINE_* ]] && continue
        [[ -n "${_ct_baseline_vars[$_ct_n]+x}" ]] && continue
        _ct_script_names+=("$_ct_n")
        _ct_listed["$_ct_n"]=1
    done
    # The few without a value go in where `declare -p` would print them.
    # (Bash 4.0 takes `${!name[@]}` of an empty array for an unset variable
    # under `set -u`.)
    (( ${#_ct_declared_names[@]} )) || return 0
    for _ct_n in "${!_ct_declared_names[@]}"; do
        [[ -n "${_ct_listed[$_ct_n]+x}" ]] && continue
        _ct_i=${#_ct_script_names[@]}
        while (( _ct_i > 0 )) && [[ "${_ct_script_names[_ct_i-1]}" > "$_ct_n" ]]; do
            _ct_script_names[_ct_i]=${_ct_script_names[_ct_i-1]}
            _ct_i=$(( _ct_i - 1 ))
        done
        _ct_script_names[_ct_i]=$_ct_n
    done
    return 0
}

# Check the names the declaration commands in $1 (`_ct_decl_seen`, one per
# line) mention: each that is now a variable of the script without a value,
# or a nameref, is added to `_ct_declared_names` (see "Variable capture").
# The names are the words of the text that could be names, so `local a b=1`
# checks `local`, `a` and `b`, and a word of a value is checked for nothing.
# A command that names a variable through an expansion (`local "$name"`,
# `"$decl" x`: a `$` or a backquote before the first `=` of a word; or a
# brace expansion or glob character there, `declare x{1..3}` making `x1` to
# `x3`, which are not words of the text) or whose
# text is too long to take apart cheaply sets `_ct_names_dirty` instead, for
# a full scan.
_ct_check_declarations() {
    local _ct_t=$1 _ct_w
    if (( ! _ct_declare_p_shows_unset || ${#_ct_t} > 4096 )); then
        _ct_names_dirty=1
        return 0
    fi
    _ct_t=${_ct_t//[$'\t\n']/ }
    while [[ -n "$_ct_t" ]]; do
        _ct_w=${_ct_t%%[! ]*}
        _ct_t=${_ct_t:${#_ct_w}}
        _ct_w=${_ct_t%% *}
        _ct_t=${_ct_t:${#_ct_w}}
        case "${_ct_w%%=*}" in
            *[\$\`{*?[]*)
                _ct_names_dirty=1
                return 0
                ;;
        esac
    done
    local IFS=' ' _ct_n
    local -a _ct_cands=()
    # Only letters, digits and `_` and spaces are left, so the unquoted
    # expansion below is split into words and globs nothing.
    _ct_t=${1//[!_[:alnum:]]/ }
    for _ct_n in $_ct_t; do
        [[ "$_ct_n" == [_[:alpha:]]* && "$_ct_n" != _ct_* ]] || continue
        [[ -n "${_ct_baseline_vars[$_ct_n]+x}" ]] && continue
        _ct_cands+=("$_ct_n")
    done
    (( ${#_ct_cands[@]} )) || return 0
    if _ct_vars_ready; then
        _ct_scan_declarations declared "${_ct_cands[@]}"
    fi
    # The script's names are worked out again with what changed.
    _ct_vis_sig=$'\n'
    return 0
}

# Whether `declare -p <name>` prints a variable declared without a value.
# Bash 4.0 prints one only when it lists every variable: given the name of
# a global without a value it answers "not found". There every declaration
# command is followed by a full scan (`_ct_check_declarations`), and so is
# every step while the script has a variable without a value or a nameref
# (`_ct_capture_variables`).
declare _ct_unset_probe
_ct_declare_p_shows_unset=0
if { builtin declare -p _ct_unset_probe >/dev/null; } 2>/dev/null; then
    _ct_declare_p_shows_unset=1
fi
unset _ct_unset_probe

# Whether `${name@a}` exists (Bash 4.4 and later): see "Variable capture".
_ct_read_attributes=0
if (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
    _ct_read_attributes=1
fi

# Capture the script's variables at this step and emit their VAR events
# (see "Variable capture"). Called after each STEP event.
_ct_capture_variables() {
    if [[ -n "$_ct_decl_seen" ]]; then
        _ct_check_declarations "$_ct_decl_seen"
        _ct_decl_seen=""
    fi
    # Where `declare -p <name>` does not print a variable without a value,
    # the steps that have one take a full scan, the only listing that shows
    # it. So does every step while the script has turned `functrace` off
    # (`set +T`): the commands of its functions then run no DEBUG trap, so
    # nothing tells what they declared.
    if (( _ct_names_dirty )) || [[ "$_ct_var_listing" == full || "$-" != *T* ]] ||
       (( ! _ct_declare_p_shows_unset && ${#_ct_declared_names[@]} )); then
        _ct_names_dirty=0
        _ct_vars_ready || return 0
        _ct_scan_declarations full
        # The next step works the script's names out again, with the
        # declared ones this scan found.
        _ct_vis_sig=$'\n'
        return 0
    fi
    _ct_list_visible_names
    local IFS=' '
    if [[ "${_ct_vis_names[*]}" != "$_ct_vis_sig" ]]; then
        _ct_vis_sig="${_ct_vis_names[*]}"
        _ct_update_script_names
    fi
    (( ${#_ct_script_names[@]} )) || return 0
    if (( ! _ct_read_attributes )); then
        _ct_vars_ready && _ct_scan_declarations emit "${_ct_script_names[@]}"
        return 0
    fi
    # `${!name@a}` of an empty array is an error under the script's
    # `set -u`, which would end the script. `local -` puts the option back
    # when this function returns.
    if [[ "$-" == *u* ]]; then
        local -
        set +u
    fi
    local _ct_n _ct_attrs
    for _ct_n in "${_ct_script_names[@]}"; do
        if [[ -z "${_ct_declared_names[$_ct_n]+x}" ]]; then
            _ct_attrs=${!_ct_n@a}
            if [[ "$_ct_attrs" != *[aA]* ]]; then
                _ct_inline_quote "${!_ct_n-}"
                if [[ "$_ct_attrs" == *i* ]]; then
                    printf 'VAR name=%s value=%s type=i\n' "$_ct_n" "$_ct_qv" >&"$_ct_events_fd"
                else
                    printf 'VAR name=%s value=%s type=s\n' "$_ct_n" "$_ct_qv" >&"$_ct_events_fd"
                fi
                continue
            fi
        fi
        _ct_vars_ready && _ct_scan_declarations emit "$_ct_n"
    done
    return 0
}

# Snapshot all variable names that exist BEFORE the target script runs.
# Any variable not in this set was created by the user script and should be captured.
declare -A _ct_baseline_vars
_ct_vars_ready && _ct_scan_declarations baseline
# BASH_REMATCH is Bash's, set by the script's own `[[ =~ ]]`, never a
# variable of the script to record.
_ct_baseline_vars["BASH_REMATCH"]=1

# Remove one pair of quotes around $1, double or single, if it has them:
# sets `_ct_sv`.
_ct_strip_outer_quotes() {
    _ct_sv="$1"
    if [[ "$_ct_sv" == \"*\" || "$_ct_sv" == \'*\' ]]; then
        _ct_sv="${_ct_sv:1:${#_ct_sv}-2}"
    fi
}

# Emit the VAR event of the array $1, of type $3 (`a` or `A`), from $2, the
# text after the `=` of its declaration. The text is recorded with its outer
# quotes removed: `([0]="x" [1]="y")`, or, from the `'(...)'` form of Bash
# 4.0, the same with the elements as that Bash prints them.
_ct_emit_array_var() {
    _ct_strip_outer_quotes "$2"
    _ct_inline_quote "$_ct_sv"
    printf 'VAR name=%s value=%s type=%s\n' "$1" "$_ct_qv" "$3" >&"$_ct_events_fd"
}

# ---------------------------------------------------------------------------
# Frame bookkeeping (see "Open frames" above)
# ---------------------------------------------------------------------------

# Reading the text of a command, or a number, in the recorder's handlers.
#
# The recorder never runs `[[ =~ ]]` once the script has started: Bash keeps
# one BASH_REMATCH, global, which every `=~` replaces (a failed match
# empties it), so a match in a handler would change the array the script
# reads between two of its commands. Before Bash 5.1 the array is
# read-only, so it could not be saved and put back either. These helpers,
# like `_ct_inline_quote` and `_ct_parse_declarations`, match with `case`
# and `[[ == ]]` globs and cut with parameter expansions, which leave it
# alone; each sets `local IFS` as `_ct_parse_declarations` does, for Bash
# 4.0's matching of `[[:space:]]` under a script's IFS.
# See: https://www.gnu.org/software/bash/manual/html_node/Conditional-Constructs.html
# (`=~` and BASH_REMATCH) and
# https://www.gnu.org/software/bash/manual/html_node/Pattern-Matching.html

# Set `_ct_trimmed` to $1 without the blanks (`[[:space:]]`) at its ends.
_ct_trim() {
    local IFS=' '
    _ct_trimmed=${1#"${1%%[![:space:]]*}"}
    _ct_trimmed=${_ct_trimmed%"${_ct_trimmed##*[![:space:]]}"}
}

# Status 0 when $1 is a decimal integer, with an optional `-` and blanks
# around it, as `return` and `exit` read one; `_ct_evaluated_status` is
# then its low eight bits, the status those builtins give it.
_ct_parse_status_int() {
    local _ct_digits
    _ct_trim "$1"
    _ct_digits=${_ct_trimmed#-}
    [[ -n "$_ct_digits" && "$_ct_digits" != *[!0-9]* ]] || return 1
    _ct_evaluated_status=$(( 10#$_ct_digits ))
    if [[ "$_ct_trimmed" == -* ]]; then
        _ct_evaluated_status=$(( -_ct_evaluated_status ))
    fi
    _ct_evaluated_status=$(( _ct_evaluated_status & 255 ))
    return 0
}

# Split $1, the text of a command as BASH_COMMAND shows it, after the
# `builtin` or `command` it may start with: `_ct_cw_prefixed` is 1 when it
# does, and `_ct_cw_rest` is the text after that word and its blanks (all
# of $1 when there is none).
_ct_split_command_prefix() {
    local IFS=' '
    _ct_cw_prefixed=1
    case "$1" in
        builtin[[:space:]]*) _ct_cw_rest=${1#builtin} ;;
        command[[:space:]]*) _ct_cw_rest=${1#command} ;;
        *)
            _ct_cw_prefixed=0
            _ct_cw_rest=$1
            return 0
            ;;
    esac
    _ct_cw_rest=${_ct_cw_rest#"${_ct_cw_rest%%[![:space:]]*}"}
}

# Status 0 when $1 is a `return` command, with `_ct_return_arg` set to the
# text of its argument, unexpanded (empty for none).
_ct_is_return_command() {
    local IFS=' '
    case "$1" in
        return) _ct_return_arg="" ;;
        return[[:space:]]*)
            _ct_return_arg=${1#return}
            _ct_return_arg=${_ct_return_arg#"${_ct_return_arg%%[![:space:]]*}"}
            ;;
        *) return 1 ;;
    esac
    return 0
}

# Status 0 when $1 is an `exit` command, possibly after `builtin` or
# `command` (`_ct_cw_prefixed` then tells which: see
# `_ct_split_command_prefix`).
_ct_is_exit_command() {
    local IFS=' '
    _ct_split_command_prefix "$1"
    case "$_ct_cw_rest" in
        exit | exit[[:space:]]*) return 0 ;;
    esac
    return 1
}

# Status 0 when $1 is a `source` or `.` command, possibly after `builtin`
# or `command`.
_ct_is_source_command() {
    local IFS=' '
    _ct_split_command_prefix "$1"
    case "$_ct_cw_rest" in
        source[[:space:]]* | .[[:space:]]*) return 0 ;;
    esac
    return 1
}

# Set `$?` to $1 for the next command.
_ct_set_status() {
    return "$1"
}

# Whether a command substitution run inside an ERR or RETURN trap action
# leaves the shell to free memory it goes on using (1), as Bash 4.3.2 to
# 4.3.48 do while a DEBUG trap is set, which the recorder's always is.
#
# Bash keeps one saved pipeline (jobs.c, `save_pipeline`: "only provides one
# save level"). The ERR or RETURN trap saves the pipeline as its action
# starts, and puts it back as the action ends, freeing the one current
# then. A command substitution leaves its child in the current pipeline
# until the next one starts, and every DEBUG trap of the action saves the
# current pipeline over the trap's save and puts it back. So once the
# action has run a command substitution, the trap's end puts back that
# child's entry and frees it in the same step, and the next command
# substitution of the shell reads the freed entry: Bash aborts ("malloc():
# unaligned fastbin chunk detected") or dies of SIGSEGV. 4.3.0 and 4.3.1
# save the pipeline once more inside each DEBUG trap, which hides it
# (bash43-002 removed that save). Reproduced without the recorder:
# `set -T; h() { v=$(echo 2); :; }; trap : DEBUG; trap h RETURN; p() { :; };
# p; r=$(true); r=$(true)` crashes 4.3.2 and 4.3.48, not 4.0, 4.2, 4.3.0 or
# 4.4.0.
#
# A forked command that is not a command substitution moves the current
# pipeline into a job of its own and clears it, and the shell then frees
# the job's entries when it has reaped them, not twice. So where this
# holds, the recorder runs `( : )` after each command substitution it runs
# itself where it can be in an ERR or RETURN action (`_ct_forget_comsub`);
# the next DEBUG trap then saves an empty pipeline. Bash runs no DEBUG
# trap in this shell for the `( : )` itself.
# See: https://git.savannah.gnu.org/cgit/bash.git/tree/jobs.c?h=bash-4.3 (save_pipeline, restore_pipeline)
#      https://ftp.gnu.org/gnu/bash/bash-4.3-patches/bash43-002
if (( BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] == 3 && BASH_VERSINFO[2] >= 2 )); then
    _ct_comsub_dangles=1
else
    _ct_comsub_dangles=0
fi

# Clear the current pipeline after a command substitution the recorder ran,
# where a trap action would otherwise free it twice (see
# `_ct_comsub_dangles`). Returns 0.
_ct_forget_comsub() {
    if (( _ct_comsub_dangles )); then
        ( : )
    fi
    return 0
}

# Evaluate $1, the argument of a `return` command, to the status it returns,
# into `_ct_evaluated_status`; $2 is the `$?` the argument saw and the rest
# are the positional parameters it saw. Returns non-zero when the value
# cannot be obtained safely, and the caller then keeps the status it has.
#
# A decimal literal (`return 7`) is read directly. Anything else is expanded
# again in a subshell, so that what the expansion assigns (`${x:=1}`,
# `$((i++))`) never reaches the script. An argument with a command or process
# substitution is not expanded again: that would run its command twice. The
# status is the low eight bits of the value, as bash's `return` takes it.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html#index-return
_ct_eval_status() {
    local _ct_et="$1" _ct_es="$2"
    shift 2
    _ct_parse_status_int "$_ct_et" && return 0
    # `$((` opens an arithmetic expansion; any other `$(` is a command
    # substitution. The pattern is in a variable: bash 5.2 fails to parse
    # `${var//'$(('/}` ("bad substitution: no closing `)'").
    # shellcheck disable=SC2016 # the literal text `$((` is the pattern
    local _ct_arith='$(('
    local _ct_scan="${_ct_et//"$_ct_arith"/}"
    # shellcheck disable=SC2016 # literal `$(`, not an expansion
    case "$_ct_scan" in
        *'$('* | *'`'* | *'<('* | *'>('*) return 1 ;;
    esac
    local _ct_ev
    _ct_ev=$(\_ct_set_status "$_ct_es"; \builtin eval "\\printf '%s' $_ct_et" 2>/dev/null) || { _ct_forget_comsub; return 1; }
    # Run by the RETURN handler (see `_ct_comsub_dangles`).
    _ct_forget_comsub
    _ct_parse_status_int "$_ct_ev"
}

# Remember the command the DEBUG trap at depth $1 is about to run, $2, when
# it is a `return` or a `source`, and count how many consecutive DEBUG traps
# saw it. A genuine command is seen twice before the RETURN trap that ends
# its frame: once for itself and once more as the DEBUG trap bash runs for
# the RETURN trap's action, with BASH_COMMAND unchanged. A count of one
# means the text was BASH_COMMAND left over from a frame that has already
# returned (`outer() { inner; }` ends with inner's last command). The DEBUG
# trap bash runs for the ERR trap's action is taken back by `_ct_err_trap`.
_ct_note_command() {
    if _ct_is_return_command "$2" || _ct_is_source_command "$2"; then
        if (( _ct_cmd_depth == $1 )) && [[ "$_ct_cmd_text" == "$2" ]]; then
            _ct_cmd_hits=$(( _ct_cmd_hits + 1 ))
        else
            _ct_cmd_depth=$1
            _ct_cmd_text="$2"
            _ct_cmd_hits=1
        fi
    else
        _ct_cmd_depth=-1
        _ct_cmd_text=""
        _ct_cmd_hits=0
    fi
}

# The status a frame at depth $1 of kind $2 returns, into
# `_ct_frame_status_result`: the value of the `return` command that ended it
# when there was one, otherwise $3. The rest are the positional parameters
# the `return` saw. A function's `return` must have been seen twice (see
# `_ct_note_command`); a sourced file's once, because the DEBUG trap before
# the RETURN trap of `source` runs at the caller's depth.
_ct_frame_status() {
    local _ct_fd="$1" _ct_need=2
    [[ "$2" == s ]] && _ct_need=1
    _ct_frame_status_result="$3"
    shift 3
    if (( _ct_cmd_depth == _ct_fd && _ct_cmd_hits >= _ct_need )) &&
       _ct_is_return_command "$_ct_cmd_text"; then
        local _ct_arg="$_ct_return_arg"
        if [[ -n "$_ct_arg" ]] && _ct_eval_status "$_ct_arg" "$_ct_frame_status_result" ${1+"$@"}; then
            _ct_frame_status_result=$_ct_evaluated_status
        fi
    fi
}

# The script's own `errtrace`
# ---------------------------
#
# Bash runs the ERR trap of a shell inside a function it calls, and inside a
# subshell or command substitution it starts, only under `errtrace`
# (`set -E`). Without it, a function starts with no ERR trap (`trap -p ERR`
# lists none there) and gets its caller's back as it returns, and a subshell
# runs none of its parent's (it still lists it). So the trap runs for a
# function, subshell or command substitution that fails as a whole, but not
# for a failure inside one, unless that one set a trap itself.
# See: https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html (-E)
#      https://git.savannah.gnu.org/cgit/bash.git/tree/execute_cmd.c (execute_function)
#
# The recorder keeps `errtrace` on for itself, so that its own ERR trap
# records every failure, inside functions and subshells too, and keeps the
# script's own setting apart, in `_ct_script_errtrace`. The script's ERR
# action then runs where Bash runs it without the recorder:
#
# - A function the script calls without `errtrace` runs without the
#   script's ERR action: the action is put aside as its frame opens
#   (`_ct_push_frame`, into `_ct_frame_errs`), and put back as the frame
#   closes (`_ct_pop_frame`), unless the function set an action of its own
#   (an ignored one, `trap '' ERR`, included), which Bash then keeps. Bash
#   4.0 to 4.3 put the caller's back over the function's own
#   (`_ct_err_restore_always`). The failures inside it are still recorded.
# - A subshell started without the script's `errtrace` runs no ERR action
#   of its parent's (`_ct_err_hidden`) until it sets one, and lists it.
#
# - `local -` in a function (Bash 4.4 and later; `declare -` and
#   `typeset -` too where this Bash saves the options for them,
#   `_ct_has_declare_dash`) makes Bash put the function's caller's options
#   back as it returns. Under the recorder the
#   options it saves always have `errtrace` on (the recorder's), so the
#   restore changes nothing Bash shows: the DEBUG trap keeps the script's
#   `errtrace` of that moment in the frame (`_ct_note_local_options`, into
#   `_ct_frame_opts`), and `_ct_pop_frame` makes it the script's again.
#
# The script's setting is read where Bash keeps it, not parsed from the
# commands that change it. A `set` or `shopt` command (`set -E`, `set -eE`,
# `set +o errtrace`, `shopt -s extdebug`, which turns `errtrace` on in Bash
# 5, or options given by an expansion) runs with `errtrace` as the script
# has it: the DEBUG trap before it turns the option off when the script has
# it off (`_ct_errtrace_probe`), and the next of the recorder's handlers
# reads what the command left in `$-`, and turns it on again
# (`_ct_track_errtrace`). The command is recognised after assignments
# (`X=1 set -E`), after `builtin`, `command` and `command -p`, and with a
# backslash before either name. Bash runs no DEBUG trap for the commands of
# the script's own DEBUG action: `errtrace` turned off there is seen at the
# next handler, turned on there it is not.
#
# What the script can still tell apart:
#
# - `set -o`, `set +o` and `shopt -o` report the script's `errtrace` as the
#   script has it, but `$-`, `[[ -o errtrace ]]` and `$SHELLOPTS` report the
#   recorder's, which is always on.
# - No function frame opens, so the action is not put aside, for a function
#   called from the script's own DEBUG, ERR or RETURN action, and after the
#   script runs `set +T`. A failing command in the script's RETURN action
#   under `set -T` runs the ERR action Bash would not run yet. On Bash 5,
#   after `shopt -u extdebug`, the failures inside a function still run the
#   action (the recorder warns about that mode).

# Set by the DEBUG trap before a `set` or `shopt` command: the next handler
# reads the script's `errtrace` from `$-`.
_ct_errtrace_probe=0
# The shell `_ct_err_hidden` was worked out for: a handler that runs in
# another one runs in a subshell started since, before any command of it.
_ct_err_scope_pid=$BASHPID
# 1 in a subshell started without the script's `errtrace` (or in one of its
# own subshells), until the subshell sets or resets its ERR action.
_ct_err_hidden=0
# The ERR action the recorder's ERR trap was last composed with (see
# `_ct_install_trap`).
_ct_err_composed=""

# Whether Bash puts the caller's ERR trap back when a function that ran
# without it returns even after the function set one of its own (1), or
# only when it has none then (0). Bash 4.0, 4.2 and 4.3.48 do the first,
# Bash 5.2 the second (measured, with a function that runs `trap x ERR`:
# `x` is left set on 5.2 only; execute_cmd.c, `execute_function`, restores
# the trap by `set_error_trap`, later by `maybe_set_error_trap`). Probed, as
# the trap behaviours above are, in a command substitution with
# `errtrace` off.
# shellcheck disable=SC2016 # nothing here is expanded later
_ct_probe=$(
    set +o errtrace
    _ct_probe_g() {
        builtin trap 'x' ERR
    }
    builtin trap ':' ERR
    _ct_probe_g
    builtin trap -p ERR
)
_ct_err_restore_always=1
[[ "$_ct_probe" == *"'x'"* ]] && _ct_err_restore_always=0
unset _ct_probe

# Whether this Bash has `local -` (Bash 4.4 and later): a function that runs
# it gets its caller's options back as it returns. Probed with `noglob`,
# which the function turns off: the caller has it again only where
# `local -` saved it. Earlier releases refuse `-` as a name, and the
# function's `set +f` then stays.
# See: https://www.gnu.org/software/bash/manual/html_node/Bash-Builtins.html (local)
_ct_probe=$(
    _ct_probe_g() {
        local - 2>/dev/null
        set +f
    }
    set -f
    _ct_probe_g
    [[ $- == *f* ]] && printf 1
)
_ct_has_local_dash=0
[[ "$_ct_probe" == 1 ]] && _ct_has_local_dash=1
# Whether `declare -` (and `typeset -`) saves the options as `local -`
# does (Bash 5.3 refuses `-` there), and whether a second `local -` in the
# same function saves them again (the last one counts) or not (the first
# one does; Bash 5.3). Probed the same way.
_ct_probe=$(
    _ct_probe_d() {
        declare - 2>/dev/null
        set +f
    }
    _ct_probe_l() {
        local - 2>/dev/null
        set +f
        local - 2>/dev/null
    }
    set -f
    _ct_probe_d
    [[ $- == *f* ]] && printf d
    set -f
    _ct_probe_l
    [[ $- == *f* ]] || printf l
)
_ct_has_declare_dash=0
[[ "$_ct_probe" == *d* ]] && _ct_has_declare_dash=1
_ct_local_dash_last=0
[[ "$_ct_probe" == *l* ]] && _ct_local_dash_last=1
unset _ct_probe

# The script's command $1: when it is `local` (or, where this Bash saves
# the options for it, `declare` or `typeset`) with a `-` operand, run inside
# a function, keep the script's `errtrace` and `functrace` of this moment
# in the innermost function's frame (a sourced file's frame may lie above
# it), as two digits, so that they are the script's again when that frame
# closes, as Bash puts the options back (see "The script's own `errtrace`"
# and "Where the script's RETURN action runs"). A second such command in
# the same function counts only where this Bash saves the options again
# (`_ct_local_dash_last`). `case` patterns, not `=~`, which would overwrite
# the script's BASH_REMATCH.
_ct_note_local_options() {
    (( _ct_has_local_dash )) || return 0
    case " $1 " in
        " local - "* | " local "*" - "*) ;;
        " declare - "* | " declare "*" - "* | " typeset - "* | " typeset "*" - "*)
            (( _ct_has_declare_dash )) || return 0
            ;;
        *) return 0 ;;
    esac
    local _ct_i=$(( ${#_ct_frame_depths[@]} - 1 ))
    while (( _ct_i >= 0 )) && [[ "${_ct_frame_kinds[_ct_i]}" != f ]]; do
        _ct_i=$(( _ct_i - 1 ))
    done
    if (( _ct_i >= 0 )) &&
       { (( _ct_local_dash_last )) || [[ -z "${_ct_frame_opts[_ct_i]-}" ]]; }; then
        _ct_frame_opts[_ct_i]=$_ct_script_errtrace$_ct_script_functrace
    fi
    return 0
}

# Status 0 when $1, the text of a command as BASH_COMMAND shows it, runs the
# `set` or `shopt` builtin: possibly after assignments (`X=1 set -E`), after
# `builtin`, `command` or `command -p`, or with a backslash before any of
# those names (`\set`, `\command`, which no alias stands for). An
# assignment whose value is quoted or expanded is not followed (the command
# is then not recognised, as before).
_ct_is_option_command() {
    local IFS=' '
    local _ct_t=$1 _ct_w
    while :; do
        _ct_w=${_ct_t%%[[:space:]]*}
        case "$_ct_w" in
            *[\'\"\\\$\`]*) break ;;
            [A-Za-z_]*=*) ;;
            *) break ;;
        esac
        case "${_ct_w%%=*}" in
            *[!A-Za-z0-9_]*) break ;;
        esac
        [[ "$_ct_t" == *[[:space:]]* ]] || return 1
        _ct_t=${_ct_t#"$_ct_w"}
        _ct_t=${_ct_t#"${_ct_t%%[![:space:]]*}"}
    done
    _ct_split_command_prefix "${_ct_t#\\}"
    if (( _ct_cw_prefixed )); then
        case "$_ct_cw_rest" in
            -p[[:space:]]*)
                _ct_cw_rest=${_ct_cw_rest#-p}
                _ct_cw_rest=${_ct_cw_rest#"${_ct_cw_rest%%[![:space:]]*}"}
                ;;
        esac
    fi
    case "${_ct_cw_rest#\\}" in
        set | set[[:space:]]* | shopt[[:space:]]*) return 0 ;;
    esac
    return 1
}

# Take the script's `errtrace` from `$-` and turn the option on again for
# the recorder (see "The script's own `errtrace`"). Called first by each of
# the recorder's handlers when a `set` or `shopt` command ran since the last
# one (`_ct_errtrace_probe`), when `errtrace` is off, or in a shell other
# than `_ct_err_scope_pid`: a subshell no command of which has run yet, so
# that `$-` still has the option Bash started it with. Without `errtrace`
# Bash started it with no ERR trap at all: the recorder's is set again, and
# the script's action stays hidden there, as it does when the option was on
# only for the recorder.
_ct_track_errtrace() {
    local _ct_on=0
    [[ $- == *E* ]] && _ct_on=1
    if (( BASHPID != _ct_err_scope_pid )); then
        _ct_err_scope_pid=$BASHPID
        if (( ! _ct_on )); then
            if [[ -n "${_ct_installed_traps[ERR]+x}" ]]; then
                builtin trap -- "${_ct_installed_traps[ERR]}" ERR
            fi
            _ct_err_hidden=1
        elif (( ! _ct_errtrace_probe && ! _ct_script_errtrace )); then
            _ct_err_hidden=1
        fi
    fi
    if (( _ct_errtrace_probe )); then
        _ct_errtrace_probe=0
        _ct_script_errtrace=$_ct_on
    elif (( ! _ct_on )); then
        _ct_script_errtrace=0
    fi
    if (( ! _ct_on )); then
        set -o errtrace
    fi
}

# The frame of a function that ran with the script's ERR action $1 put
# aside is closing: the action is the script's again, unless the function
# set one of its own and this Bash keeps it (see "The script's own
# `errtrace`"). Not in a subshell that is exiting, which runs no more
# script commands.
_ct_err_put_back() {
    (( _ct_subshell_exiting )) && return 0
    if (( _ct_err_restore_always )) || [[ -z "${_ct_script_traps[ERR]+x}" ]]; then
        _ct_script_traps[ERR]=$1
        # The trap Bash has still runs that action, unless the function set
        # or reset one.
        if [[ "$_ct_err_composed" != "$1" ]]; then
            _ct_install_trap ERR
        fi
    fi
    return 0
}

# Open a frame: depth $1, name $2, kind $3 (`f` or `s`), opened by the
# caller's command $4. A function called without the script's `errtrace`
# puts the script's ERR action aside until its frame closes (see "The
# script's own `errtrace`"); a sourced file runs with its caller's. The
# script's `functrace` as the frame is entered decides whether a function
# inherits the RETURN trap (see "Where the script's RETURN action runs").
_ct_push_frame() {
    _ct_frame_depths+=("$1")
    _ct_frame_names+=("$2")
    _ct_frame_kinds+=("$3")
    _ct_frame_cmds+=("$4")
    local _ct_aside=""
    if [[ "$3" == f && -n "${_ct_script_traps[ERR]:-}" ]] &&
       (( ! _ct_script_errtrace && ! _ct_err_hidden )); then
        _ct_aside=${_ct_script_traps[ERR]}
        unset '_ct_script_traps[ERR]'
    fi
    _ct_frame_errs+=("$_ct_aside")
    _ct_frame_opts+=("")
    _ct_frame_fts+=("$_ct_script_functrace")
}

# The script's `functrace` when the frame `_ct_pop_frame` closed last was
# entered (see `_ct_push_frame`).
_ct_popped_functrace=0

# Close the innermost open frame with status $1.
_ct_pop_frame() {
    local _ct_last=$(( ${#_ct_frame_depths[@]} - 1 ))
    local _ct_aside=${_ct_frame_errs[_ct_last]-}
    local _ct_opts=${_ct_frame_opts[_ct_last]-}
    _ct_popped_functrace=${_ct_frame_fts[_ct_last]:-$_ct_script_functrace}
    unset "_ct_frame_depths[$_ct_last]" "_ct_frame_names[$_ct_last]" "_ct_frame_kinds[$_ct_last]" \
        "_ct_frame_cmds[$_ct_last]" "_ct_frame_errs[$_ct_last]" "_ct_frame_opts[$_ct_last]" \
        "_ct_frame_fts[$_ct_last]"
    _ct_deferred_pop=-1
    printf 'RETURN status=%d\n' "$1" >&"$_ct_events_fd"
    # The function ran `local -`: Bash puts its caller's options back, the
    # script's `errtrace` and `functrace` included (see "The script's own
    # `errtrace`").
    if [[ -n "$_ct_opts" ]]; then
        _ct_script_errtrace=${_ct_opts:0:1}
        _ct_script_functrace=${_ct_opts:1:1}
    fi
    if [[ -n "$_ct_aside" ]]; then
        _ct_err_put_back "$_ct_aside"
    fi
}

# Close every open frame deeper than depth $1, innermost first; $2 is the
# status of a frame whose own status is not known. The frames are gone: the
# stack is shallower than they are.
_ct_close_frames_deeper_than() {
    local _ct_i
    while (( ${#_ct_frame_depths[@]} > 0 )); do
        _ct_i=$(( ${#_ct_frame_depths[@]} - 1 ))
        (( _ct_frame_depths[_ct_i] > $1 )) || break
        _ct_frame_status "${_ct_frame_depths[_ct_i]}" "${_ct_frame_kinds[_ct_i]}" "$2"
        _ct_pop_frame "$_ct_frame_status_result"
    done
}

# The EXIT trap of a subshell that is exiting: close the frames this subshell
# opened with its exit status $1, and leave `$?` at $1 for an EXIT trap of
# the script's that runs after it. Called as `_ct_subshell_exit_trap "$?" &&
# :`: a failing command that is not the last of an AND list neither runs the
# ERR trap nor ends a `set -e` shell, and the list leaves `$?` at $1.
_ct_subshell_exit_trap() {
    local _ct_code=$(( $1 & 255 ))
    _ct_flush_pending
    while (( ${#_ct_frame_depths[@]} > _ct_subshell_base )); do
        _ct_pop_frame "$_ct_code"
    done
    return "$1"
}

# Called in a subshell that is about to exit, by `exit` or by `errexit`,
# possibly from inside functions. Those frames will never return, so the
# subshell's EXIT trap closes them, with the status the subshell exits with
# (`$?` in an EXIT trap). The parent then goes on at the depth it had, as
# for any other subshell. An EXIT trap the subshell already has runs after.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html#index-trap
_ct_begin_subshell_exit() {
    (( _ct_subshell_exiting )) && return 0
    # The frame arrays describe this shell only once a DEBUG trap ran in it.
    (( _ct_frames_pid == BASHPID )) || return 0
    _ct_subshell_exiting=1
    local _ct_chain=""
    # Only an EXIT action this subshell set itself: Bash goes on showing the
    # parent's EXIT trap in a subshell that has not set one, but does not run
    # it there, and neither may the recorder (`_ct_exit_trap_pid`).
    if (( _ct_exit_trap_pid == BASHPID )) && _ct_trap_action_of EXIT; then
        _ct_chain="; $_ct_reply"
    fi
    # `builtin`: the script's view of `trap` is the shadow function below.
    # shellcheck disable=SC2064 # the chained action is expanded on purpose
    builtin trap -- "\\_ct_subshell_exit_trap \"\$?\" && \\:${_ct_chain}" EXIT
}

# Whether the command $1, as BASH_COMMAND holds it, is an output command
# (`echo`, `printf` or `print`) that writes to standard output as far as its
# text shows: no `|`, `;` or `&` in it, and none of the redirections that
# send its output elsewhere (`>>`, `>&`, `>/`, ` >`, `1>`, `2>`). Options
# that do (`printf -v`) are not looked at. Returns 0 when it is.
#
# The step's WRITE event is that text, unexpanded (`_ct_emit_step`). The
# recorder never runs the command to see what it prints, because running it
# again:
# - does twice whatever else it does: Bash has no `print` builtin, so
#   `print` is always the script's own function, alias or program, and
#   `echo` and `printf` can be functions too;
# - expands its words again, in a subshell, where `$BASHPID` and
#   `$BASH_SUBSHELL` are not what the script printed;
# - starts a process from the DEBUG trap, which, for a later command of a
#   pipeline, takes the place of an earlier one in the pipeline's statuses
#   before Bash 5.1 (see `_ct_vars_file`), so that
#   `set -eo pipefail; false | echo x` runs on past the failure.
# A pattern test starts no process.
_ct_prints_to_stdout() {
    [[ "$1" == echo\ * || "$1" == printf\ * || "$1" == print\ * ]] || return 1
    [[ "$1" != *'|'* && "$1" != *';'* && "$1" != *'&'* && "$1" != *'>>'* &&
       "$1" != *'>&'* && "$1" != *'>/'* && "$1" != *' >'* && "$1" != *'1>'* &&
       "$1" != *'2>'* ]]
}

# Record the step of command $3 at line $2 of the file whose quoted writer
# form is $1 and whose BASH_SOURCE string is $5, at depth $4 (as the DEBUG
# trap counts it): the STEP, its WRITE event if it prints (after the STEP,
# so that it belongs to the printing line; see `_ct_prints_to_stdout`), and
# the variables after it. With $6 set to `counted`, only what the shell
# keeps about the step is updated, for a step a subshell has already
# written for it (see `_ct_flush_pending`).
_ct_emit_step() {
    local _ct_written=1
    if [[ -n "${6-}" ]]; then
        _ct_written=0
    else
        printf 'STEP file=%s line=%d\n' "$1" "$2" >&"$_ct_events_fd"
        if _ct_prints_to_stdout "$3"; then
            local _ct_qv
            _ct_inline_quote "$3"
            printf 'WRITE content=%s\n' "$_ct_qv" >&"$_ct_events_fd"
        fi
    fi
    _ct_step_count=$(( _ct_step_count + 1 ))
    _ct_depth_step_file[$4]=$5
    _ct_depth_step_line[$4]=$2
    _ct_depth_step_cmd[$4]=$3
    _ct_returned_into=-1
    # The subshells this shell started so far ran before this step.
    if (( _ct_subshell_reports )) && [[ -s "$_ct_scratch_dir/subshell.$BASHPID" ]]; then
        { : >| "$_ct_scratch_dir/subshell.$BASHPID"; } 2>/dev/null || :
    fi
    (( _ct_written )) && _ct_capture_variables
    return 0
}

# The step a DEBUG trap held back (see `_ct_defer` in `_ct_debug_trap`):
# the shell it belongs to (0 for none), whether it is recorded only when
# the ERR handler finds a subshell, and its file, line, command and depth.
_ct_pend_pid=0
_ct_pend_quiet=0
_ct_pend_file=""
_ct_pend_file_q=""
_ct_pend_line=0
_ct_pend_cmd=""
_ct_pend_depth=0
# Whether the ERR handler records it as a repeat of the step last recorded
# at its depth, and that step's line and command (see `_ct_alt` in
# `_ct_debug_trap`).
_ct_pend_alt=0
_ct_pend_alt_line=0
_ct_pend_alt_cmd=""
# The subshell that has the EXIT action of `_ct_flush_pending`; 0 for none.
_ct_pend_exit_trap=0

# The step count when the shell `_ct_err_pid` last wrote an ERROR event
# (see `_ct_alt` in `_ct_debug_trap`).
_ct_err_step=-1
_ct_err_pid=0

# Record the step held back, as the DEBUG trap saw it: something other than
# the ERR action of a failing subshell ran after that trap.
#
# A subshell started after the DEBUG trap held the step back shows that it
# was a script command's: no ERR handler runs before a command of the
# script does. So the subshell writes the step itself, before its own
# events, which would otherwise come first, and notes it in
# `flushed.<BASHPID>` of the scratch directory, with the step count it was
# written at (`_ct_take_parents_pending`); the shell then only counts it.
_ct_flush_pending() {
    (( _ct_pend_pid )) || return 0
    if (( _ct_pend_pid != BASHPID )); then
        _ct_take_parents_pending
        return 0
    fi
    if (( ! _ct_pend_quiet )); then
        local _ct_mark="" _ct_how=""
        { IFS= read -r _ct_mark < "$_ct_scratch_dir/flushed.$BASHPID"; } 2>/dev/null || :
        [[ "$_ct_mark" == "$_ct_step_count" ]] && _ct_how=counted
        _ct_emit_step "$_ct_pend_file_q" "$_ct_pend_line" "$_ct_pend_cmd" "$_ct_pend_depth" \
            "$_ct_pend_file" "$_ct_how"
    fi
    _ct_drop_pending
}

# In the first DEBUG trap of a subshell: the step the shell that started it
# held back, if any (see `_ct_flush_pending`), is written here, once for all
# the subshells that shell starts before it records its next step; each of
# them counts it, as the shell will.
_ct_take_parents_pending() {
    (( _ct_pend_pid && _ct_pend_pid != BASHPID )) || return 0
    if (( ! _ct_pend_quiet )); then
        local _ct_markf="$_ct_scratch_dir/flushed.$_ct_pend_pid" _ct_mark="" _ct_how=""
        { IFS= read -r _ct_mark < "$_ct_markf"; } 2>/dev/null || :
        if [[ "$_ct_mark" == "$_ct_step_count" ]]; then
            _ct_how=counted
        else
            { printf '%s\n' "$_ct_step_count" >| "$_ct_markf"; } 2>/dev/null || :
        fi
        _ct_emit_step "$_ct_pend_file_q" "$_ct_pend_line" "$_ct_pend_cmd" "$_ct_pend_depth" \
            "$_ct_pend_file" "$_ct_how"
    fi
    # Not this subshell's to record again.
    _ct_pend_pid=0
    _ct_pend_exit_trap=0
}

# Forget the step held back, and the EXIT action that would record it.
_ct_drop_pending() {
    _ct_pend_pid=0
    if (( _ct_pend_exit_trap == BASHPID )); then
        _ct_pend_exit_trap=0
        builtin trap - EXIT
    fi
    return 0
}

# DEBUG trap handler — fires before each simple command
_ct_debug_trap() {
    # Capture $? immediately — before any command can clobber it. It is the
    # status given to a frame this trap finds gone without its RETURN trap
    # having closed it (see "Open frames"), and the `$?` the script's own
    # DEBUG action sees (see "Traps set by the script").
    local _ct_status=$?
    # The line the DEBUG action puts back once this function has returned
    # (see `_ct_recorder_handlers`).
    _ct_trap_line_DEBUG=${BASH_LINENO[0]}
    # The script's `errtrace` after a `set` or `shopt` command, and in a
    # subshell's first handler (see `_ct_track_errtrace`); its `functrace`
    # after one, and once it is off (see `_ct_track_functrace`).
    if (( _ct_errtrace_probe || BASHPID != _ct_err_scope_pid )) || [[ $- != *E* ]]; then
        _ct_track_errtrace
    fi
    if (( _ct_functrace_next >= 0 )) || [[ $- != *T* ]]; then
        _ct_track_functrace
    fi

    # The script's DEBUG action runs only for a command this trap records;
    # every early return below leaves it off.
    _ct_run_script_DEBUG=0
    _ct_in_script_debug=0

    # Whether the last DEBUG trap ran for the same command text: on a Bash
    # that keeps BASH_COMMAND through a trap action
    # (`_ct_trap_action_keeps_command`), every command of the action shows
    # the command that came before the action.
    local _ct_same_command=0
    [[ "$BASH_COMMAND" == "$_ct_prev_command" ]] && _ct_same_command=1
    _ct_prev_command=$BASH_COMMAND

    # A subshell that is exiting runs no more script commands. A file its
    # EXIT action sources is noted for the RETURN trap (see `_ct_ret_srcs`).
    if (( _ct_subshell_exiting )); then
        _ct_ret_note_frame "${#FUNCNAME[@]}" "${FUNCNAME[1]-}"
        return 0
    fi

    # BASH_SOURCE[0] is the recorder itself when in the trap function
    # BASH_SOURCE[1] is the actual source file being executed. It is unset
    # when the trap runs outside every file, as before the EXIT action on
    # Bash 4.4 (which unwinds the script's frames first), and the script's
    # `set -u` must not turn that into an error.
    local _ct_file="${BASH_SOURCE[1]-}"
    local _ct_line="${BASH_LINENO[0]}"
    local _ct_depth=${#FUNCNAME[@]}

    # The recorder's own commands, its handlers' included when they run as
    # part of a trap action.
    [[ "$_ct_file" == "$_ct_recorder_file" ]] && return 0

    # Bash resets the options `BASH_ENV` set; turn them back on before the
    # script's first command. Later the script may turn them off itself,
    # and the tracker below keeps that (see "The script's own `errtrace`").
    if (( ! _ct_opts_restored_after_bash_env )); then
        set -o functrace
        set -o errtrace
        shopt -s extdebug
        _ct_opts_restored_after_bash_env=1
    fi

    # A command that may make a variable without a value or a nameref,
    # which no name listing shows: the next step checks the names it
    # mentions (see "Variable capture"). That is a declaration builtin,
    # `unset` (of a local, which stays declared), or a command whose name is
    # an expansion or quoted, which could be either. Matched as text,
    # anywhere in the command: a match too many costs one check, one too
    # few would lose the variable until it has a value. Every command the
    # script runs comes through here, those of its own trap actions
    # included, before the returns below that leave it unrecorded. Bash
    # shows an alias expanded in BASH_COMMAND, and a `builtin` or `command`
    # prefix leaves the name in it. The text is kept until the next trap,
    # when the command has run: `_ct_decl_seen` holds the texts of the
    # commands that ran before this one.
    _ct_decl_seen+=$_ct_decl_this
    _ct_decl_this=""
    case "$BASH_COMMAND" in
        *declare*|*typeset*|*local*|*readonly*|*export*|*unset*|[\$\"\'\\\`]*)
            _ct_decl_this="$BASH_COMMAND"$'\n'
            # Some such commands can also give a function the trace
            # attribute, take it away, or remove a traced function (see
            # `_ct_function_traced`).
            _ct_may_retrace "$BASH_COMMAND" && _ct_traced_stale=1
            ;;
    esac
    # The exit of a function whose RETURN action ran, once a command runs
    # shallower than it (see "Where the script's RETURN action runs").
    (( BASHPID == _ct_ret_pid )) || _ct_ret_enter_shell
    (( _ct_ret_pending >= 0 && _ct_depth < _ct_ret_pending )) && _ct_ret_apply_pending

    [[ "$_ct_file" == "" ]] && return 0

    # A `set` or `shopt` command, of the script or of one of its trap
    # actions, runs with `errtrace` as the script has it, and the next
    # handler reads what it left (see "The script's own `errtrace`"); the
    # `functrace` its words turn on or off is the script's after it (see
    # `_ct_note_functrace_command`).
    # An assignment-led command (`X=1 set -E`) is looked at only when it
    # names `set` or `shopt` somewhere: two linear patterns, not one with
    # several `*`, which could backtrack on a long command.
    local _ct_option_candidate=0
    case "$BASH_COMMAND" in
        set* | shopt* | builtin* | command* | \\*) _ct_option_candidate=1 ;;
        [A-Za-z_]*=*)
            case "$BASH_COMMAND" in
                *set* | *shopt*) _ct_option_candidate=1 ;;
            esac
            ;;
    esac
    if (( _ct_option_candidate )) && _ct_is_option_command "$BASH_COMMAND"; then
        _ct_errtrace_probe=1
        if (( ! _ct_script_errtrace )); then
            set +o errtrace
        fi
        # `_ct_is_option_command` leaves the command from its `set` or
        # `shopt` on in `_ct_cw_rest`, perhaps with a backslash before it.
        # Read once: the same text seen again by the next DEBUG trap is the
        # command a trap action came after (see `_ct_same_command`), whose
        # setting may have changed since (`local -`).
        (( _ct_same_command )) || _ct_note_functrace_command "${_ct_cw_rest#\\}"
    fi

    # A script command: a step a DEBUG trap held back was not one before an
    # ERR action.
    (( _ct_pend_pid )) && _ct_flush_pending

    # A command of one of the script's own ERR or RETURN actions: Bash runs
    # the DEBUG trap before each of them. They are not script commands to
    # record (nor to hand to the script's DEBUG action: see
    # `_ct_begin_script_action`).
    if _ct_in_script_action_command "$_ct_depth" "$_ct_file" "$_ct_line"; then
        # A file the action sources, for the RETURN trap at its end (see
        # `_ct_ret_srcs`).
        _ct_ret_note_frame "$_ct_depth" "${FUNCNAME[1]-}"
        # A `return` of the script's ERR action, at the action's own depth
        # (not one of a function it calls): before Bash 4.4 the function
        # the action returns from ends with the `$?` it runs with (see
        # `_ct_err_action_return_status`).
        if (( _ct_return_jump_keeps_status && _ct_depth == _ct_script_action_depth &&
              BASHPID == _ct_script_action_pid )) &&
           [[ "$_ct_script_action_owner" == ERR ]] && _ct_is_return_command "$BASH_COMMAND"; then
            _ct_err_action_return_status=$_ct_status
        fi
        return 0
    fi

    # The command this DEBUG trap runs for. A leftover of the recorder's
    # last trap action means a trap action is starting, with no script
    # command run since (see `_ct_leftover_command`).
    local _ct_command="$BASH_COMMAND" _ct_action_start=0
    case "$_ct_command" in
        "$_ct_reentry_command")
            # Bash 4.3 gives the DEBUG trap before the first command of the
            # EXIT action, after the script's `exit`, the command of the
            # outermost frame: the `source` of the shell the recorder
            # re-entered itself in (see "Give the script its own `$0`").
            # It is the recorder's script-load command one frame out, and
            # never a command of the script (measured: 4.0 and 4.2 give the
            # `exit` there, 5.0 and later the load command).
            _ct_command=$_ct_load_command
            ;;
        "$_ct_debug_restore_command")
            _ct_command=$_ct_debug_command
            ;;
        "$_ct_leftover_command")
            _ct_command=$_ct_debug_command
            _ct_action_start=1
            # The line the last handler left behind is not the script's
            # (see `_ct_lineno_lost`).
            (( _ct_lineno_lost && _ct_handler_pid == BASHPID )) && _ct_line=$_ct_handler_line
            ;;
    esac

    # The DEBUG trap before the ERR action of a failing `( ... )` (see "A
    # failing `( ... )` subshell"). Where BASH_COMMAND names the subshell
    # but LINENO may not be its line (Bash 4.3 and 4.4, in a function), the
    # line is taken from the source. Where BASH_COMMAND does not name it
    # (before 4.3), this DEBUG trap cannot tell whether it runs before an
    # ERR action at all: BASH_COMMAND is the command before the subshell,
    # or a leftover, or the recorder's script-load command when the
    # subshell is the script's first command, as for a script command run
    # after a subshell that failed without an ERR action (`( false ) ||
    # x=1`). So when a subshell started since this shell's last step and
    # `$?` is not 0, the step is held back (`_ct_defer`): the ERR handler
    # that runs next, if any, records it at the subshell's line
    # (`_ct_err_trap`), and anything else that runs records it as it is now
    # (`_ct_flush_pending`).
    local _ct_defer=0 _ct_defer_quiet=0 _ct_alt=0 _ct_rec_line _ct_rec_cmd
    # None of this applies where every subshell is shown to its parent
    # (Bash 5.0 and later) and no trap action starts.
    if (( ! _ct_subshell_reports && ! _ct_action_start )); then
        :
    # A trap action right after an ERR action, with no step and no return
    # since: the RETURN action of the function the failure was in, or a
    # second ERR action for the same failure, that of a pipeline whose last
    # element, a subshell, already ran its own (`false | ( exit 6 )`). Bash
    # 4.3 and later show the subshell for the second one and its step
    # repeats the first one's; before 4.3 the two cannot be told apart
    # here, so the step is held back, and the ERR handler records it as
    # that repeat (`_ct_pend_alt`).
    elif (( ! _ct_subshell_text_known && _ct_action_start && _ct_err_step == _ct_step_count &&
          _ct_err_pid == BASHPID && _ct_returned_into != _ct_depth )) &&
       [[ -n "${_ct_depth_step_line[_ct_depth]+x}" && "${_ct_depth_step_file[_ct_depth]}" == "$_ct_file" ]]; then
        _ct_defer=1
        # Not when a subshell ran since: the second ERR action is its own.
        if ! { (( _ct_subshell_reports )) && _ct_subshell_records "$_ct_file"; }; then
            _ct_alt=1
        fi
    elif (( _ct_subshell_reports && _ct_subshell_text_known )); then
        if [[ "$_ct_command" == "("* ]] && _ct_resolve_subshell "$_ct_file" "$_ct_depth"; then
            _ct_line=$_ct_resolved_line
        fi
    elif (( _ct_subshell_reports && _ct_status != 0 )) &&
         { (( _ct_depth <= _ct_prev_depth )) || [[ "$_ct_command" == "$_ct_load_command" ]]; } &&
         _ct_subshell_records "$_ct_file"; then
        _ct_defer=1
    fi

    # A trap action is not a script command. Bash runs the DEBUG trap before
    # each command of the EXIT trap's action too, with BASH_SOURCE naming the
    # script and LINENO counting lines of the action string, which would add
    # a STEP at a line the script never ran (and a RETURN, when `exit` in a
    # sourced file has already unwound that file's frame). While a trap
    # action runs, BASH_COMMAND is "the command executing at the time of the
    # trap", which on Bash 5.0 and later is the recorder's own script-load
    # command below: it is never a command of the script itself. Bash 4.0
    # gives another command there (see `_ct_exit_pending`).
    # See: https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html#index-BASH_005fCOMMAND
    if [[ "$_ct_command" == "$_ct_load_command" ]]; then
        (( _ct_defer )) || return 0
        # Not a step of its own, unless the ERR handler finds the subshell.
        _ct_defer_quiet=1
    fi

    # The command a trap action that runs next was triggered by, for the
    # handlers (see `_ct_trap_action_keeps_command`). Taken before the
    # filters below, which may skip the DEBUG trap that comes before an ERR
    # action. Not the recorder's script-load command, which the filter
    # above leaves for a trap action whose triggering command is unknown:
    # one after a failing `( ... )` that is the script's first command, on
    # Bash before 4.3, which the ERR handler names (see `_ct_defer` above).
    _ct_debug_command=$_ct_command

    (( _ct_in_return_trap )) && return 0

    # The DEBUG trap of the EXIT action after the script's `exit`, or after
    # `errexit` stopped it, in the recorder's own shell (see
    # `_ct_exit_pending`). One trap at most is skipped this way.
    if (( _ct_exit_pending )); then
        local _ct_pending=$_ct_exit_pending
        _ct_exit_pending=0
        if (( BASHPID == _ct_recorder_pid )); then
            if (( _ct_pending == 1 )) && [[ "$_ct_command" == "$_ct_exit_pending_cmd" ]]; then
                return 0
            fi
            if (( _ct_pending == 2 )) && [[ "$-" == *e* ]]; then
                return 0
            fi
        fi
    fi

    # Bash 4.0 numbers the lines of an ERR (and EXIT) trap's action from 1:
    # bash-4.0 "changed trap command execution to reset the line number
    # before running a trap (except DEBUG and RETURN traps)", and
    # bash-4.1-alpha exempted ERR again ("Fixed a bug that caused traps to
    # set $LINENO to the wrong value when they execute"; trap.c,
    # `_run_trap_internal`, SEVAL_RESETLINE). The DEBUG trap Bash runs
    # before the first command of the ERR action then names line 1. From
    # Bash 4.1 it names the line of the command that failed, and the
    # recorder records it as a repeat of that command's step. On 4.0 it is
    # given the line of the step last recorded at this depth, which is that
    # command's (a failing function call's step is recorded before its
    # CALL), so that the stream is the same on every Bash and the trace does
    # not go back to a line 1 the script never ran there.
    #
    # The DEBUG trap is known to start a trap action when it saw a leftover
    # (`_ct_action_start`). Otherwise it is recognised as the same command,
    # in the same file, as the step last recorded at this depth, at line 1
    # when that step was not. A script command matches that only if it is
    # at line 1 and repeats the last command its frame ran on another line:
    # the condition of a loop that starts on line 1 and whose body ends with
    # the same command.
    #
    # A failing `( ... )` is the exception: its line is not that of the
    # step last recorded here, and the ERR handler finds it (see `_ct_defer`
    # above).
    # See: https://tiswww.case.edu/php/chet/bash/CHANGES (bash-4.0-release b,
    #      bash-4.1-alpha p)
    if (( _ct_line == 1 && ! _ct_defer_quiet )) &&
       [[ -n "${_ct_depth_step_line[_ct_depth]+x}" ]] &&
       (( _ct_depth_step_line[_ct_depth] != 1 )) &&
       [[ "$_ct_file" == "${_ct_depth_step_file[_ct_depth]}" ]]; then
        if (( _ct_action_start )); then
            # Only when a call returned into this depth just before is the
            # step last recorded here the command that failed. Otherwise it
            # is not known, and the trap is not recorded, unless the ERR
            # handler finds a subshell.
            if (( _ct_returned_into == _ct_depth )); then
                _ct_line=${_ct_depth_step_line[_ct_depth]}
            elif (( _ct_defer )); then
                _ct_defer_quiet=1
            else
                return 0
            fi
        elif [[ "$_ct_command" == "${_ct_depth_step_cmd[_ct_depth]}" ]]; then
            _ct_line=${_ct_depth_step_line[_ct_depth]}
        fi
    fi

    # Register new source files by their absolute path, resolved against
    # the working directory the file was opened in (see
    # `_ct_resolve_source_file`), and keep the quoted writer form of it
    # (see `_ct_native_path` and `_ct_inline_quote`) for the events below.
    # The filters above compare the raw string.
    _ct_note_source_dir "$_ct_command"
    local _ct_qv _ct_ap _ct_np
    if [[ -z "${_ct_registered_paths[$_ct_file]+x}" ]]; then
        _ct_resolve_source_file "$_ct_file" "${FUNCNAME[1]}"
        _ct_native_path "$_ct_ap"
        _ct_inline_quote "$_ct_np"
        _ct_registered_paths["$_ct_file"]=$_ct_qv
        _ct_absolute_paths["$_ct_file"]=$_ct_ap
        if [[ -z "${_ct_emitted_paths[$_ct_ap]+x}" ]]; then
            _ct_emitted_paths["$_ct_ap"]=1
            printf 'PATH file=%s\n' "$_ct_qv" >&"$_ct_events_fd"
        fi
    fi
    local _ct_file_q="${_ct_registered_paths[$_ct_file]}"

    # The first DEBUG trap of a subshell: the frames already open belong to
    # the parent, which closes them; this subshell closes those it opens.
    # Where the parent does not see a `( ... )`, the subshell tells it what
    # it ran (see `_ct_subshell_reports`).
    if (( BASHPID != _ct_frames_pid )); then
        if (( _ct_subshell_reports )); then
            { printf '%s\0%s\0%s\0%s\0' "$_ct_step_count" "$_ct_line" "$_ct_file" "$_ct_command" \
                >> "$_ct_scratch_dir/subshell.$_ct_frames_pid"; } 2>/dev/null || :
            _ct_report_parent=$_ct_frames_pid
        fi
        _ct_frames_pid=$BASHPID
        _ct_subshell_base=${#_ct_frame_depths[@]}
    fi

    # Frames deeper than this command are gone. A function's frame has
    # already been closed by the RETURN trap; what is left is a sourced
    # file's frame, or a frame whose RETURN trap the script replaced. The
    # first DEBUG trap shallower than a sourced file is the one bash runs
    # for the action of the RETURN trap `source` is about to run, so it
    # leaves the frame for that trap (see "Open frames").
    local _ct_deferred=0
    local _ct_n=${#_ct_frame_depths[@]}
    if (( _ct_n > 0 )) && (( _ct_frame_depths[_ct_n - 1] > _ct_depth )); then
        if [[ "${_ct_frame_kinds[_ct_n - 1]}" == s ]] &&
           (( _ct_frame_depths[_ct_n - 1] == _ct_depth + 1 && _ct_deferred_pop != _ct_n )); then
            _ct_deferred_pop=$_ct_n
            _ct_deferred=1
        else
            _ct_close_frames_deeper_than "$_ct_depth" "$_ct_status"
        fi
    fi

    if (( ! _ct_deferred )); then
        _ct_note_command "$_ct_depth" "$_ct_command"
        # `exit` in a subshell ends it inside whatever functions it is in.
        if (( BASHPID != _ct_recorder_pid )) && _ct_is_exit_command "$_ct_command"; then
            _ct_begin_subshell_exit
        fi
    fi

    # Detect function call: depth increased compared to previous trap invocation
    # FUNCNAME[0] is _ct_debug_trap, FUNCNAME[1] is the function we're inside
    if (( _ct_depth > _ct_prev_depth )); then
        local _ct_func_name="${FUNCNAME[1]}"

        # Structural frames that are always present in FUNCNAME but are NOT
        # user-visible function calls:
        #   FUNCNAME[N-1] = main   — the script's own top-level frame
        #   FUNCNAME[0]   = _ct_debug_trap — this DEBUG-trap frame itself
        # A genuine user-visible function entry therefore only exists once
        # FUNCNAME contains at least one frame *between* the trap frame and
        # `main`, i.e. _ct_depth >= 3.
        #
        # This mirrors the zsh recorder's guard, which counts only real
        # user-frame entries. We deliberately use this stack-depth invariant
        # rather than a `!= "source"` name check: a user is free to define a
        # function literally named `source`, and such a call would
        # (correctly) appear at _ct_depth >= 3 and be counted.
        local _ct_is_user_call=0
        if (( _ct_depth >= 3 )); then
            _ct_is_user_call=1
        fi

        # Register function if first time seen.  Registration is intentionally
        # NOT gated by _ct_is_user_call: the script-load `source` wrapper must
        # still appear in the function table (FUNC event), it just must not
        # surface as a counted CALL below.
        if [[ -z "${_ct_registered_funcs[$_ct_func_name]+x}" ]]; then
            _ct_inline_quote "$_ct_func_name"
            _ct_registered_funcs["$_ct_func_name"]=$_ct_qv
            printf 'FUNC name=%s file=%s line=%d\n' "$_ct_qv" "$_ct_file_q" "$_ct_line" >&"$_ct_events_fd"
        fi

        # Only emit ARG + CALL for genuine user-visible function entries.
        # This matches the zsh recorder, whose depth guard likewise keeps
        # later user-function calls.
        if (( _ct_is_user_call )); then
            # A frame still open at this depth or deeper is gone: its
            # RETURN trap never ran. Closed before the ARG events, which
            # belong to the CALL below.
            _ct_close_frames_deeper_than "$(( _ct_depth - 1 ))" "$_ct_status"

            # Stage positional parameters as ARG events BEFORE the CALL event.
            #
            # When `extdebug` is on, bash maintains `BASH_ARGC` (per-frame argv
            # count, top-of-stack = current frame) and `BASH_ARGV` (flat stack
            # of all positional parameters, reversed: BASH_ARGV[0] is the LAST
            # positional parameter of the innermost frame).
            # See: https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html
            #
            # Inside this DEBUG trap, FUNCNAME[0] = `_ct_debug_trap` and
            # FUNCNAME[1] is the user function we are inside.  Since we read
            # `_ct_func_name` from FUNCNAME[1], we likewise need BASH_ARGC[1]
            # (the user-function frame's argc) — BASH_ARGC[0] would be the
            # arg count of `_ct_debug_trap` itself, which is 0.  We also need
            # to skip BASH_ARGV[0..BASH_ARGC[0]-1] (the trap-frame argv slots,
            # if any) before reading the user-function frame's argv.
            local _ct_trap_argc=0
            if (( ${#BASH_ARGC[@]} > 0 )); then
                _ct_trap_argc="${BASH_ARGC[0]}"
            fi
            if (( ${#BASH_ARGC[@]} > 1 )); then
                local _ct_argc="${BASH_ARGC[1]}"
                local _ct_argv_base=$_ct_trap_argc
                local _ct_arg_idx
                # BASH_ARGV is reversed: the user-function frame's $1 lives at
                # index (argv_base + argc - 1), $2 at (argv_base + argc - 2),
                # and so on.  We walk forward 1..argc to emit ARG name=$1,
                # name=$2, ... in canonical order.
                for (( _ct_arg_idx = 1; _ct_arg_idx <= _ct_argc; _ct_arg_idx++ )); do
                    local _ct_arg_slot=$(( _ct_argv_base + _ct_argc - _ct_arg_idx ))
                    local _ct_arg_val="${BASH_ARGV[$_ct_arg_slot]:-}"
                    _ct_inline_quote "$_ct_arg_val"
                    printf 'ARG name=$%d value=%s type=s\n' "$_ct_arg_idx" "$_ct_qv" >&"$_ct_events_fd"
                done
            fi

            # Emit CALL event (drains the ARG events staged above)
            printf 'CALL name=%s\n' "${_ct_registered_funcs[$_ct_func_name]}" >&"$_ct_events_fd"
            local _ct_kind=f
            [[ "$_ct_func_name" == source ]] && _ct_kind=s
            _ct_push_frame "$_ct_depth" "$_ct_func_name" "$_ct_kind" \
                "${_ct_depth_step_cmd[_ct_depth - 1]-}"
        fi
    fi

    _ct_prev_depth=$_ct_depth

    # `local -` in a function (see "The script's own `errtrace`").
    case "$_ct_command" in
        local* | declare* | typeset*) _ct_note_local_options "$_ct_command" ;;
    esac

    # The script's `exit`, in the recorder's own shell: the next DEBUG trap
    # here is the one before the EXIT action (see `_ct_exit_pending`). Not
    # for a function the script named `exit`, which a plain `exit` calls.
    if (( BASHPID == _ct_recorder_pid )) && _ct_is_exit_command "$_ct_command" &&
       { (( _ct_cw_prefixed )) || ! declare -F exit >/dev/null; }; then
        _ct_exit_pending=1
        _ct_exit_pending_cmd=$_ct_command
    fi

    if (( _ct_defer )); then
        _ct_pend_pid=$BASHPID
        _ct_pend_quiet=$_ct_defer_quiet
        _ct_pend_file=$_ct_file
        _ct_pend_file_q=$_ct_file_q
        _ct_pend_line=$_ct_line
        _ct_pend_cmd=$_ct_command
        _ct_pend_depth=$_ct_depth
        _ct_pend_alt=$_ct_alt
        _ct_pend_alt_line=${_ct_depth_step_line[_ct_depth]-0}
        _ct_pend_alt_cmd=${_ct_depth_step_cmd[_ct_depth]-}
        # A subshell can end right after the command, with no trap of the
        # recorder's to record it; an EXIT action does, for as long as the
        # step is held back, unless the subshell has one of its own.
        if (( BASHPID != _ct_recorder_pid && _ct_exit_trap_pid != BASHPID )); then
            builtin trap '\_ct_flush_pending' EXIT
            _ct_pend_exit_trap=$BASHPID
            # The first `trap` command of a subshell may have dropped the
            # traps it inherited (see `_ct_subshell_trap_reset`), which the
            # script still has without the recorder.
            _ct_subshell_traps_dropped && _ct_restore_dropped_traps ""
        fi
    else
        # Bash runs the DEBUG trap once more before the EXIT action, with
        # BASH_COMMAND still the script's last command and the trap line 1.
        # That is not a second step of that command. On Bash 4 the DEBUG
        # trap before an ERR action also reports line 1, but with the
        # failing status, and it is the first such repeat; the EXIT one
        # comes after it, or alone when the last command succeeded.
        if (( BASHPID == _ct_recorder_pid && _ct_step_count > 0 )) &&
           (( _ct_trap_line_DEBUG == 1 )) &&
           (( ${_ct_depth_step_line[_ct_depth]:-0} != 1 )) &&
           [[ "$_ct_command" == "${_ct_depth_step_cmd[_ct_depth]-}" ]] &&
           [[ "$_ct_file" == "${_ct_depth_step_file[_ct_depth]-}" ]]; then
            if (( _ct_status == 0 || _ct_exit_dup_armed )); then
                return 0
            fi
            _ct_exit_dup_armed=1
        fi
        _ct_exit_dup_armed=0
        _ct_emit_step "$_ct_file_q" "$_ct_line" "$_ct_command" "$_ct_depth" "$_ct_file"
    fi

    # A command the script's own DEBUG action runs for too. It runs after
    # this function returns, as the rest of the trap action, with `$?` set
    # back to `_ct_status` (see `_ct_compose_trap_action`).
    if [[ -n "${_ct_script_traps[DEBUG]:-}" ]]; then
        _ct_run_script_DEBUG=1
        _ct_eval_line_DEBUG=$(( _ct_trap_line_DEBUG - _ct_eval_shift ))
        _ct_script_status_DEBUG=$_ct_status
        _ct_in_script_debug=1
        _ct_script_debug_depth=$_ct_depth
        # Bash runs no DEBUG trap for the commands of the DEBUG action, nor
        # of a function it calls, so nothing tells what they declared: the
        # next step takes a full scan (see "Variable capture").
        _ct_names_dirty=1
    fi

    # Don't skip the command: under `extdebug` a non-zero status of the
    # DEBUG trap's action would.
    return 0
}

# ERR trap handler — fires when a command returns non-zero exit status.
# BASH_SOURCE[0] is this file (recorder.sh, where the function is defined).
# BASH_SOURCE[1] is the file where the failing command was executed.
_ct_err_trap() {
    local _ct_status=$?
    _ct_trap_line_ERR=${BASH_LINENO[0]}
    # See `_ct_debug_trap`.
    if (( _ct_errtrace_probe || BASHPID != _ct_err_scope_pid )) || [[ $- != *E* ]]; then
        _ct_track_errtrace
    fi
    if (( _ct_functrace_next >= 0 )) || [[ $- != *T* ]]; then
        _ct_track_functrace
    fi
    _ct_script_status_ERR=$_ct_status
    local _ct_trapped_cmd
    _ct_trapped_command
    local _ct_cmd="$_ct_trapped_cmd"
    local _ct_file="${BASH_SOURCE[1]-}"
    _ct_run_script_ERR=0

    # Skip errors from recorder internals
    [[ "$_ct_file" == "$_ct_recorder_file" ]] && return 0
    [[ -z "$_ct_file" ]] && return 0
    _ct_handler_line=$_ct_trap_line_ERR
    _ct_handler_pid=$BASHPID

    # From here on the failing command is the script's, so the script's own
    # ERR action runs, after this function returns, as the rest of the trap
    # action, with `$?` set back to the failing status. Not where Bash runs
    # none of the script's without the recorder: in a function called
    # without the script's `errtrace`, the action is put aside, and in a
    # subshell started without it, hidden (see "The script's own
    # `errtrace`"). The failure is recorded all the same.
    local _ct_has_script_action=0
    if [[ -n "${_ct_script_traps[ERR]:-}" ]] && (( ! _ct_err_hidden )); then
        _ct_has_script_action=1
    fi
    _ct_script_status_ERR=$_ct_status

    # A command failing inside one of the script's own trap actions (Bash
    # runs the ERR trap inside the DEBUG and RETURN trap actions, too) is a
    # command of that action, not one of the script's commands to record.
    # The script's ERR action still runs for it, as it does without the
    # recorder.
    if (( _ct_in_script_action || _ct_in_script_debug )); then
        _ct_run_script_ERR=$_ct_has_script_action
        _ct_eval_line_ERR=$(( _ct_trap_line_ERR - _ct_eval_shift ))
        return 0
    fi

    # Bash ran the DEBUG trap for this trap's action just before it, with
    # BASH_COMMAND unchanged, and `_ct_note_command` counted that as one more
    # sighting of the remembered command. Take it back, so that only the
    # sighting before the RETURN trap's action is counted (`outer() { inner; }`
    # with a failing `inner` would otherwise count inner's `return $x` twice
    # in outer and evaluate it against outer's variables).
    if (( _ct_cmd_hits > 0 )); then
        _ct_cmd_hits=$(( _ct_cmd_hits - 1 ))
    fi

    # The step the DEBUG trap held back for this ERR action (see `_ct_defer`
    # in `_ct_debug_trap`): that of the failing subshell, at its line and
    # with its text, when one ran since the last step; otherwise that of
    # the command the DEBUG trap saw.
    if (( _ct_pend_pid == BASHPID )); then
        # The DEBUG trap is set aside meanwhile: Bash would run it before
        # every command of the functions below, which read the source and
        # every variable (`_ct_capture_variables`), and even with nothing to
        # do for them (see `_ct_compose_trap_action`) that makes them about
        # twice as slow. It is put back only when it is still the
        # recorder's, so that one the script set behind the shadow `trap`
        # stays.
        local _ct_debug_aside=0
        if _ct_trap_is_recorders DEBUG; then
            _ct_debug_aside=1
            builtin trap - DEBUG
        fi
        if _ct_resolve_subshell "$_ct_pend_file" "$_ct_pend_depth"; then
            _ct_drop_pending
            _ct_emit_step "$_ct_pend_file_q" "$_ct_resolved_line" "$_ct_resolved_text" \
                "$_ct_pend_depth" "$_ct_pend_file"
            _ct_cmd=$_ct_resolved_text
            _ct_debug_command=$_ct_resolved_text
        elif (( _ct_pend_alt )); then
            _ct_drop_pending
            _ct_emit_step "$_ct_pend_file_q" "$_ct_pend_alt_line" "$_ct_pend_alt_cmd" \
                "$_ct_pend_depth" "$_ct_pend_file"
            _ct_cmd=$_ct_pend_alt_cmd
            _ct_debug_command=$_ct_pend_alt_cmd
        else
            _ct_flush_pending
        fi
        (( _ct_debug_aside )) && builtin trap -- "${_ct_installed_traps[DEBUG]}" DEBUG
    fi

    local _ct_qv
    _ct_inline_quote "$_ct_cmd"
    printf 'ERROR cmd=%s status=%d\n' "$_ct_qv" "$_ct_status" >&"$_ct_events_fd"
    _ct_err_step=$_ct_step_count
    _ct_err_pid=$BASHPID

    # With `errexit` on, the shell exits right after this trap: bash runs the
    # ERR trap under exactly the conditions under which `set -e` exits. In a
    # subshell that ends it inside whatever functions it is in.
    # See: https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html
    if [[ "$-" == *e* ]]; then
        if (( BASHPID != _ct_recorder_pid )); then
            _ct_begin_subshell_exit
        else
            # In the recorder's own shell the EXIT action comes next.
            _ct_exit_pending=2
        fi
    fi

    if (( _ct_has_script_action )); then
        _ct_run_script_ERR=1
        _ct_eval_line_ERR=$(( _ct_trap_line_ERR - _ct_eval_shift ))
        _ct_begin_script_action ERR
    elif (( _ct_err_status_lost )); then
        # The action is this handler alone; see `_ct_err_status_lost`.
        _ct_set_status "$_ct_status" && :
    fi
    return 0
}

# RETURN trap handler: closes the frame of a function that returns.
#
# Bash runs the RETURN trap "each time a shell function or a script executed
# with the . or source builtins finishes executing", in the returning
# function's own shell, with the function still on FUNCNAME, before
# execution resumes in the caller. That is the one point that sees every
# return, including that of a function called in a subshell (`$(f)`,
# `(f)`), which ends before any later command could show the stack
# shrinking, and that of a function used as a condition (`if f`), whose
# status no later command reads. It is inherited by functions and subshells
# because `functrace` is set.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html#index-trap
#      https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html (-T)
#
# `$?` here is the status of the last command the function ran, which is the
# function's status unless it ended with `return N`: bash runs the trap
# before `$?` takes N. That case is taken from the `return` command the DEBUG
# trap saw (`_ct_frame_status`), evaluated against the function's positional
# parameters, which the trap action passes as its arguments.
#
# The trap also runs when a sourced file finishes, after bash has removed the
# file's FUNCNAME entry, so FUNCNAME and the depth then describe the caller.
# Three cases are told apart:
#   - a sourced file whose frame is open (it ran a command, so it got a
#     CALL) sits one level below the trap: close it;
#   - a sourced file that ran no command (only definitions) has no frame;
#     its `source` command was seen twice at this depth: nothing to close;
#   - otherwise, an open function frame at this depth with this name is the
#     function returning: close it.
_ct_return_trap() {
    local _ct_status=$?
    _ct_trap_line_RETURN=${BASH_LINENO[0]}
    _ct_script_status_RETURN=$_ct_status
    # See `_ct_debug_trap`.
    if (( _ct_errtrace_probe || BASHPID != _ct_err_scope_pid )) || [[ $- != *E* ]]; then
        _ct_track_errtrace
    fi
    if (( _ct_functrace_next >= 0 )) || [[ $- != *T* ]]; then
        _ct_track_functrace
    fi
    # The script's RETURN action runs only for a return this function
    # accepts below; every early return leaves it off.
    _ct_run_script_RETURN=0
    # A recorder function returned (the recorder's own script-load `source`
    # also ends here, with the recorder as the file).
    if [[ "${BASH_SOURCE[1]-}" == "$_ct_recorder_file" ]]; then
        # See `_ct_err_status_lost`.
        (( _ct_err_status_lost )) && _ct_set_status "$_ct_status" && :
        return "$_ct_trap_done"
    fi
    (( _ct_exit_emitted )) && return "$_ct_trap_done"
    _ct_handler_line=$_ct_trap_line_RETURN
    _ct_handler_pid=$BASHPID
    # A function returning: a step a DEBUG trap held back was not one before
    # an ERR action.
    (( _ct_pend_pid )) && _ct_flush_pending

    # A `return` run by the script's ERR action (`trap '...; return 1' ERR`)
    # ends the action together with the function the error happened in; this
    # is that function returning. Its RETURN is recorded as any other.
    # Before Bash 4.4 the function ends with the status
    # `_ct_err_action_return_status` gives, not the `return`'s; `$?` here
    # stays what the script's RETURN action sees.
    # Not a file the action sourced that ends (see `_ct_ret_srcs`).
    local _ct_frame_rc=$_ct_status _ct_src_depth=$(( ${#FUNCNAME[@]} + 1 ))
    if (( _ct_in_script_action && BASHPID == _ct_script_action_pid &&
          ${#FUNCNAME[@]} <= _ct_script_action_depth )) &&
       [[ "$_ct_script_action_owner" == ERR && -z "${_ct_ret_srcs[_ct_src_depth]-}" ]]; then
        (( _ct_err_action_return_status >= 0 )) && _ct_frame_rc=$_ct_err_action_return_status
        _ct_end_script_action
    fi

    # The script's RETURN action runs, with `$?` set back to `_ct_status`,
    # for a return of a script function or sourced file, recorded or not,
    # where Bash would run it without the recorder's `functrace` (see
    # "Where the script's RETURN action runs").
    _ct_script_status_RETURN=$_ct_status

    # A function called by one of the script's own trap actions returning, a
    # function returning in a subshell that is exiting: not recorded. It is
    # a file such an action sourced that ends, instead, when one was seen
    # open one frame deeper (`_ct_ret_srcs`), and always in the script's
    # DEBUG action, which runs no DEBUG trap to see one, and where only a
    # sourced file runs the RETURN trap: a function called there starts
    # without it, `functrace` or not.
    if (( _ct_in_script_action || _ct_in_script_debug || _ct_subshell_exiting )); then
        local _ct_early_kind=f _ct_early_depth=${#FUNCNAME[@]}
        if (( _ct_in_script_debug && _ct_early_depth >= _ct_script_debug_depth )) ||
           [[ -n "${_ct_ret_srcs[_ct_early_depth + 1]-}" ]]; then
            _ct_early_kind=s
            _ct_early_depth=$(( _ct_early_depth + 1 ))
            unset "_ct_ret_srcs[$_ct_early_depth]"
        fi
        if (( ${#_ct_ret_depths[@]} || _ct_ret_pending >= 0 )) &&
           _ct_script_return_runs "$_ct_early_kind" "$_ct_early_depth"; then
            _ct_run_script_RETURN=1
        fi
        _ct_eval_line_RETURN=$(( _ct_trap_line_RETURN - _ct_eval_shift ))
        return "$_ct_trap_done"
    fi
    (( _ct_in_return_trap )) && return "$_ct_trap_done"
    _ct_in_return_trap=1

    # Whether the trap action running now holds a script action, and so
    # goes on after this handler with the check of `_ct_run_script_RETURN`
    # and `_ct_script_action_end` (see `_ct_compose_trap_action`). Taken
    # before the script's RETURN trap entries are updated below, which can
    # install another action for the next return.
    local _ct_action_tail=0
    [[ -n "${_ct_script_traps[RETURN]:-}" ]] && _ct_action_tail=1

    local _ct_depth=${#FUNCNAME[@]}
    local _ct_n=${#_ct_frame_depths[@]}
    local _ct_top_depth=-1 _ct_top_kind="" _ct_top_name=""
    if (( _ct_n > 0 )); then
        _ct_top_depth=${_ct_frame_depths[_ct_n - 1]}
        _ct_top_kind=${_ct_frame_kinds[_ct_n - 1]}
        _ct_top_name=${_ct_frame_names[_ct_n - 1]}
    fi

    # The frame that returned, for the script's RETURN action: a function at
    # this depth, unless it is found below to be a sourced file one deeper,
    # and the script's `functrace` as it was entered, when the recorder
    # opened its frame (see `_ct_push_frame`).
    local _ct_ret_kind=f _ct_ret_depth=$_ct_depth _ct_ret_entry_ft=""
    if [[ "$_ct_top_kind" == s ]] && (( _ct_top_depth == _ct_depth + 1 )); then
        _ct_ret_kind=s
        _ct_ret_depth=$_ct_top_depth
        # The `source` command that opened the frame has now run, and is the
        # command a trap action that comes next was triggered by: the ERR
        # action of a file that returned non-zero names it, as Bash 4.3 and
        # later do. Bash 4.0 to 4.2 leave BASH_COMMAND at the file's last
        # command (`return 5`) instead (measured), which the DEBUG trap Bash
        # ran before this action has also given the step it recorded at the
        # caller's depth.
        local _ct_opener=${_ct_frame_cmds[_ct_n - 1]-}
        if [[ -n "$_ct_opener" ]]; then
            _ct_debug_command=$_ct_opener
            _ct_depth_step_cmd[_ct_depth]=$_ct_opener
        fi
        _ct_frame_status "$_ct_top_depth" s "$_ct_status" ${1+"$@"}
        _ct_pop_frame "$_ct_frame_status_result"
        _ct_prev_depth=$_ct_depth
        _ct_returned_into=$_ct_depth
    elif (( _ct_cmd_depth == _ct_depth && _ct_cmd_hits >= 2 )) &&
         _ct_is_source_command "$_ct_cmd_text"; then
        _ct_ret_kind=s
        _ct_ret_depth=$(( _ct_depth + 1 ))
        _ct_prev_depth=$_ct_depth
        _ct_returned_into=$_ct_depth
    elif [[ "$_ct_top_kind" == f && "$_ct_top_name" == "${FUNCNAME[1]}" ]] &&
         (( _ct_top_depth == _ct_depth )); then
        _ct_frame_status "$_ct_depth" f "$_ct_frame_rc" ${1+"$@"}
        _ct_pop_frame "$_ct_frame_status_result"
        _ct_prev_depth=$(( _ct_depth - 1 ))
        _ct_returned_into=$_ct_prev_depth
        _ct_ret_entry_ft=$_ct_popped_functrace
    fi

    # The remembered command belonged to the frame that just ended.
    _ct_cmd_depth=-1
    _ct_cmd_text=""
    _ct_cmd_hits=0
    _ct_deferred_pop=-1
    _ct_in_return_trap=0

    if (( ${#_ct_ret_depths[@]} || _ct_ret_pending >= 0 )) &&
       _ct_script_return_runs "$_ct_ret_kind" "$_ct_ret_depth" "$_ct_ret_entry_ft"; then
        _ct_run_script_RETURN=1
        _ct_eval_line_RETURN=$(( _ct_trap_line_RETURN - _ct_eval_shift ))
        _ct_begin_script_action RETURN
    elif (( _ct_action_tail )); then
        # The script's action does not run for this return, but the rest of
        # the trap action, its check and its end, still runs in the frame
        # that returned, which is closed by now: the DEBUG trap must take
        # those commands for the action's, not for a new call of the frame.
        _ct_begin_script_action RETURN
    fi
    return "$_ct_trap_done"
}

# Set once recording has stopped, and once the EXIT event has been
# written, so that each happens exactly once.
_ct_recording_stopped=0
_ct_exit_emitted=0

# Stop recording: nothing the shell runs after this is a command of the
# script to record. Called when the script's exit begins, before the
# script's own EXIT action runs, so that the action is not recorded (as it
# never was) and the recorder's DEBUG, RETURN and ERR traps no longer fire
# inside it. The latter matters for more than the event stream: Bash runs
# `exit` without an argument in a trap action with the `$?` saved by the
# most recent trap it entered, so a recorder trap firing inside the action
# would change the status the script's `exit` exits with.
_ct_stop_recording() {
    (( BASHPID == _ct_recorder_pid )) || return 0
    (( _ct_recording_stopped )) && return 0
    _ct_recording_stopped=1
    _ct_flush_pending

    # Before the traps are removed: a trap of the recorder's that the script
    # replaced behind its back leaves a partial recording, which is said here.
    _ct_report_replaced_traps

    # `builtin` bypasses the shadow `trap` below, which would keep them.
    builtin trap - DEBUG
    builtin trap - RETURN
    builtin trap - ERR

    # Without the DEBUG trap the recorder no longer sees the script's
    # frames: Bash scopes the script's RETURN action from here on, starting
    # with the one the script has now.
    _ct_ret_go_native
}

# Emit the EXIT event for exit status $1: the event that closes the
# `<script>` frame and carries the status the process exits with. It is the
# last event of the stream.
#
# The script's EXIT action can still change that status, with `exit N`, so
# the event is written once the action can no longer do so:
#
# - the recorder's EXIT trap (`_ct_exit_trap`) writes it at once when the
#   script has no EXIT action; otherwise the trap action writes it after
#   the script's action ran off its end, with the status the trap was
#   entered with, which Bash then exits with;
# - an `exit` of the script's EXIT action writes it with the status it is
#   about to exit with (the `exit` function `_ct_exit_trap` defines);
# - under `set -e`, the ERR trap of the script's EXIT action writes it with
#   the status of the failing command that ends the shell
#   (`_ct_exit_action_failed`);
# - the line after the recorder's `source` of the script writes it when the
#   script replaced the EXIT trap where the shadow `trap` cannot see it (see
#   "Traps set by the script").
#
# Only the recorder's own shell writes it. The EXIT trap is not run by a
# subshell in bash, but the PID test keeps a subshell's `exit` from ever
# being mistaken for the script's exit.
# See: https://www.gnu.org/software/bash/manual/html_node/Command-Execution-Environment.html
_ct_emit_exit() {
    (( BASHPID == _ct_recorder_pid )) || return 0
    (( _ct_exit_emitted )) && return 0
    _ct_exit_emitted=1
    _ct_stop_recording
    printf 'EXIT code=%d\n' "$1" >&"$_ct_events_fd"
}

# Make $1 the status Bash saved on entering the trap that runs now, as it
# was before the recorder's own traps ran inside it.
#
# Bash keeps one saved status for trap actions, the `$?` of the moment the
# most recent trap was entered, and `exit` without an argument in a trap
# action exits with it (POSIX: "the value of the special parameter '?'
# that it had immediately preceding the trap action"). Each DEBUG and
# RETURN trap the recorder's handlers ran inside the EXIT trap replaced it,
# so a script's `trap '...; exit' EXIT` would exit with the status of one
# of the recorder's commands. Entering one more trap with `$?` at $1 puts
# it back: a DEBUG trap (the one trap whose action Bash enters with the
# `$?` of the moment; a RETURN action is entered with 0) that removes
# itself the first time it runs with `$?` at $1, before the `:` below.
# Called after `_ct_stop_recording`, so no recorder trap runs after it.
# This is how Bash 5.1 and later behave; an older Bash instead stops using
# the saved status once any other trap has run inside the EXIT trap, which
# no trap entered here undoes, and the `exit` function deals with that (see
# `_ct_define_exit_function`).
# $1 is a number, the status a trap was entered with, and is expanded into
# the action as such.
# See: https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html#exit
_ct_restore_trap_status() {
    # shellcheck disable=SC2064 # $1 is meant to expand now; `\$?` later
    builtin trap "(( \$? != $1 )) || \\builtin trap - DEBUG" DEBUG
    _ct_set_status "$1" && :
    :
    builtin trap - DEBUG
}

# The recorder's EXIT trap handler, for exit status $1 (`$?` on entry to
# the trap: the argument of `exit`, or the status of the last command).
# The script's own EXIT action, chained after this in the EXIT trap (see
# "Traps set by the script"), runs with `$?` set back to $1.
_ct_exit_trap() {
    _ct_eval_line_EXIT=$(( BASH_LINENO[0] - _ct_eval_shift ))
    _ct_run_script_EXIT=1
    _ct_script_status_EXIT=$1
    (( BASHPID == _ct_recorder_pid )) || return 0
    _ct_stop_recording
    _ct_restore_trap_status "$1"
    if [[ -z "${_ct_script_traps[EXIT]:-}" ]]; then
        _ct_emit_exit "$1"
        return 0
    fi
    # The script's EXIT action can end the shell, and nothing Bash runs
    # after that could write the event: an `exit` inside an EXIT trap ends
    # the shell without running the trap again. So the recorder writes the
    # event at each point where the action ends the shell:
    #
    # - `exit`: for as long as the action runs, `exit` is a function that
    #   writes the event with the status the shell exits with and then runs
    #   the builtin (`_ct_define_exit_function`);
    # - `set -e`, at a failing command, with that command's status: Bash
    #   runs the ERR trap under exactly the conditions under which `set -e`
    #   exits (see `_ct_err_trap`), so an ERR trap writes the event when
    #   `set -e` is on as the command fails. It is set whether or not
    #   `set -e` is on as the action starts, since the action can turn it
    #   on itself (`trap 'set -e; ...' EXIT`).
    builtin trap '\_ct_exit_action_failed "$?"' ERR
    _ct_define_exit_function
}

# The ERR trap of the script's EXIT action (see `_ct_exit_trap`): a command
# of the action failed with status $1, and `set -e` ends the shell with it.
# An action that turned `set -e` off goes on, with the status `exit`
# without an argument uses put back to the one the EXIT trap was entered
# with, which entering this trap replaced (see `_ct_restore_trap_status`).
#
# Not where Bash keeps one saved status for every trap action and sets
# `$?` back from it when the ERR action ends (Bash 4.2, see
# `_ct_err_status_lost`): the DEBUG trap that restores it would leave the
# action's `$?` after the failing command at the EXIT trap's status
# (`( exit 9 ); echo $?` would print the trap's status instead of 9).
# Nothing is lost by that there: before Bash 5.1 `exit` without an
# argument does not use the saved status once another trap ran inside the
# EXIT trap, and the `exit` function gives it the trap's status itself
# (see `_ct_define_exit_function`).
_ct_exit_action_failed() {
    if [[ $- == *e* ]]; then
        _ct_emit_exit "$1"
    elif (( ! _ct_err_status_lost )); then
        _ct_restore_trap_status "$_ct_script_status_EXIT"
    fi
    return 0
}

# Define the `exit` function of the script's EXIT action (see
# `_ct_exit_trap`). It is defined only once the action is about to run,
# since anywhere else a function named `exit` would be recorded as a call.
# A function of that name the script defined itself is left in place, so
# that the recorder never overrides a definition the script made.
_ct_define_exit_function() {
    declare -F exit >/dev/null && return 0
    exit() {
        # `$?` as the caller left it: `exit` without an argument may use it.
        local _ct_status=$? _ct_probe _ct_code _ct_where="${BASH_SOURCE[1]-}"
        # Bash before 5.1 forgets that it runs the EXIT trap once any other
        # trap has run inside it (`_run_trap_internal` sets `running_trap`
        # to 0 when it returns), and an `exit` without an argument then
        # exits with `$?`, not with the status the trap was entered with.
        # The recorder's own traps have run inside it, so on those releases
        # the argument the script left out is given: the trap's status,
        # which is what such an `exit` exits with in the script's action
        # without the recorder (in a function or a subshell of it as well).
        # See: https://git.savannah.gnu.org/cgit/bash.git/tree/trap.c?h=bash-5.0 (_run_trap_internal)
        if (( $# == 0 && (BASH_VERSINFO[0] < 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] < 1)) )); then
            set -- "$_ct_script_status_EXIT"
        fi
        # What the builtin does with these arguments, asked of a command
        # substitution, where it ends only that subshell: the status it
        # exits with, and its messages, if any (`exit 1 2` exits, after
        # "too many arguments"); or, when it refuses its arguments and
        # returns (`exit foo`, except in Bash 4.0, which exits with 255),
        # its messages and, after the `_ct_exit_refused` mark, the status
        # it returns. Bash's rules (the low eight bits of the argument;
        # without one, the status the trap was entered with; which
        # arguments it refuses, and whether it then returns or exits) are
        # thereby the running Bash's own. `&& :` keeps a non-zero status
        # from ending a `set -e` shell (see `_ct_compose_trap_action`).
        _ct_probe=$(\_ct_set_status "$_ct_status" && \:; \builtin exit "$@" 2>&1; \builtin printf '\n_ct_exit_refused%d' "$?") && :
        _ct_code=$?
        # The builtin's messages name the script's file and line. The action
        # of a trap that the recorder's own `exit` ran, after the script ran
        # off its end, is the script's all the same; so is one that Bash 4.4
        # runs with no caller's file on the call stack.
        [[ -z "$_ct_where" || "$_ct_where" == "$_ct_recorder_file" ]] && _ct_where=$_ct_target_script
        _ct_where="${_ct_where}: line ${BASH_LINENO[0]}: "
        if [[ "$_ct_probe" == *$'\n'_ct_exit_refused* ]]; then
            # Refused: the shell goes on, as after the builtin's refusal.
            # Without the line break the mark's `printf` starts with.
            local _ct_messages="${_ct_probe%$'\n'_ct_exit_refused*}"
            _ct_messages=${_ct_messages%$'\n'}
            [[ -z "$_ct_messages" ]] || _ct_print_builtin_messages "$_ct_messages" "$_ct_where"
            return "${_ct_probe##*_ct_exit_refused}"
        fi
        [[ -z "$_ct_probe" ]] || _ct_print_builtin_messages "$_ct_probe" "$_ct_where"
        # A subshell of the action exiting is not the script's exit.
        _ct_emit_exit "$_ct_code"
        _ct_set_status "$_ct_status" && :
        # Its messages were printed above, from the probe.
        builtin exit "$@" 2>/dev/null
    }
}

# ---------------------------------------------------------------------------
# Traps set by the script
# ---------------------------------------------------------------------------
# The recorder works through its DEBUG, ERR and RETURN traps, and Bash has
# one trap per condition: a `trap` command of the script would replace the
# recorder's, and the recording would go on silently without the events it
# produces, a conflict the recorder must not leave unhandled. So the recorder
# shadows the `trap` builtin with the function `trap` below.
#
# For DEBUG, ERR and RETURN the function does not replace the recorder's
# trap: it keeps the script's action in `_ct_script_traps` and installs a
# trap action that runs the recorder's handler and then the script's action
# (`_ct_compose_trap_action`). The script's action is part of the trap
# action itself rather than called from a function, so that it runs exactly
# where Bash would run it: `$LINENO` is the line of the triggering command,
# FUNCNAME and the positional parameters are the interrupted function's,
# and `return` returns from that function, as in the common
# `trap 'echo "failed at $LINENO"; return 1' ERR`.
#
# EXIT is kept the same way in the recorder's own shell, where the
# recorder's EXIT trap writes the EXIT event: the script's EXIT action runs
# unrecorded, and the event is written once the action can no longer change
# the exit status (see `_ct_emit_exit`). A subshell has no EXIT trap
# of the recorder's (Bash resets it there), so its EXIT goes to the builtin;
# the subshell's PID is noted in `_ct_exit_trap_pid`, for
# `_ct_begin_subshell_exit`. Every other condition goes to the builtin
# unchanged.
#
# Listing (`trap`, `trap -p`, `trap -P`) shows the script its own actions
# for DEBUG, ERR, RETURN and EXIT and hides the recorder's, so that
# `saved=$(trap -p ERR)` ... `eval "$saved"` behaves as without the
# recorder.
#
# What the script can still tell apart, and the recorder's answer to each:
#
# - `builtin trap` and `command trap` bypass a shell function, and so does
#   `trap` in POSIX mode (`set -o posix`), where special builtins are found
#   before functions. A trap of the recorder's replaced that way is reported
#   at exit (`_ct_report_replaced_traps`).
# - The script's DEBUG action runs under the recorder's `functrace` and
#   `extdebug`, so it is inherited by functions and subshells as if the
#   script had run `set -T` itself. Its RETURN action runs only where Bash
#   runs it under the script's own `functrace` (see "Where the script's
#   RETURN action runs"), and its ERR action only where Bash runs it under
#   the script's own `errtrace` (see "The script's own `errtrace`").
# - Bash runs the DEBUG trap before the action of every RETURN trap, and
#   the recorder always has one: the script's DEBUG action also runs once
#   when each function or sourced file returns.
# - The status of the script's DEBUG action is not the status of the DEBUG
#   trap: under `extdebug` a non-zero status skips the next command, which
#   the script did not ask for unless it enabled `extdebug` itself. A
#   `return` in the action still ends the trap with its status, as Bash's
#   `extdebug` documents.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html#index-trap
#      https://www.gnu.org/software/bash/manual/html_node/The-Shopt-Builtin.html (extdebug)
#      https://www.gnu.org/software/bash/manual/html_node/Bash-POSIX-Mode.html

# The result of the helper functions below that return a string.
_ct_reply=""

# Whether this Bash's `trap` has `-P` (print the action only; Bash 5.3).
# Asked before the recorder installs any trap: there is none to print yet.
_ct_trap_has_print_only=0
if builtin trap -P EXIT >/dev/null 2>&1; then
    _ct_trap_has_print_only=1
fi

# The script's own action for each condition the recorder virtualises, by
# condition name; a condition the script has not trapped has no entry, and
# one it ignores (`trap '' ERR`) has an empty action.
declare -A _ct_script_traps=()
# The script's ERR and RETURN actions as Bash prints them, and the lines
# of them that hold a `break` or `continue` outside or inside a loop of
# their own (see `_ct_install_trap`).
declare -A _ct_script_trap_text=()
declare -A _ct_script_trap_aliasoff=()
declare -A _ct_script_trap_open=()
declare -A _ct_script_trap_breaks_out=()
declare -A _ct_script_trap_breaks_in=()

# The recorder's handler for each condition it traps, and the full action it
# installed last (handler plus the script's action), for comparing with what
# Bash has at exit.
# shellcheck disable=SC2016 # the actions are expanded when the traps run
declare -A _ct_recorder_handlers=(
    # Each handler's name is quoted, so that no alias of the script's can
    # stand for it (see `_ct_compose_trap_action`). Where Bash loses LINENO
    # to the handler (`_ct_lineno_lost`), the DEBUG action also puts it back
    # (see below).
    [DEBUG]='\_ct_debug_trap'
    # "$@" hands the returning function's positional parameters to the
    # handler, for a `return` whose argument refers to them. It is spelled
    # ${1+"$@"} because bash before 4.4 reports an empty "$@" as an unbound
    # variable under `set -u`, which would end a script that uses `set -u` at
    # its first return (bash 4.0 prints "$@: unbound variable"; 4.4 and later
    # expand it to nothing).
    # See: https://tiswww.case.edu/php/chet/bash/CHANGES (bash-4.4, nounset)
    [RETURN]='\_ct_return_trap ${1+"$@"}'
    [ERR]='\_ct_err_trap'
    # `$?` in an EXIT trap is the status the shell is exiting with: the
    # argument of `exit`, or the status of the last command when omitted.
    [EXIT]='\_ct_exit_trap "$?"'
)
declare -A _ct_installed_traps=()
# What the composed action of each condition runs by `eval`: `$?` set back
# and the script's action (see `_ct_compose_trap_action`).
declare -A _ct_script_eval=()

# Bash 4.1 and 4.2 leave LINENO at the last line a function ran once it
# returns (`_ct_lineno_lost`), and a trap action that starts next, with no
# command of the script run in between (the ERR action of a failing
# command), would see a line of this file instead of the script's. There
# the DEBUG action ends by putting LINENO back to the line it was at when
# the handler was called: assigning LINENO sets the shell's line number,
# and a DEBUG action of two commands keeps `$?`, PIPESTATUS and `pipefail`
# as one of one command does (measured on 4.1 and 4.2). Elsewhere the
# action stays the handler alone. The ERR and RETURN actions are kept to
# the handler alone everywhere: on Bash 4.2 an ERR action of more than one
# command sets the status of a pipeline whose last element ran its own
# ERR action to that of the action's last command (`false | ( exit 6 );
# echo $?` prints 0), so the line they lose is put back by the next DEBUG
# trap instead (`_ct_handler_line`).
# See: https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html#index-LINENO
if (( _ct_lineno_lost )); then
    # shellcheck disable=SC2016 # expanded when the trap runs
    _ct_recorder_handlers[DEBUG]='\_ct_debug_trap; LINENO=$_ct_trap_line_DEBUG'
fi

# What the recorder runs after the script's action for a condition, when
# the action runs off its end. For EXIT, the EXIT event, with the status
# the shell then exits with: the one the trap was entered with (see
# `_ct_emit_exit`).
# shellcheck disable=SC2016 # expanded when the trap runs
declare -A _ct_recorder_finishers=(
    [EXIT]=$'\n\\_ct_emit_exit "$_ct_script_status_EXIT"'
)

# Set by each handler: whether the script's action for its condition runs
# this time (1) or not (0), and the `$?` it runs with. One pair per
# condition, because the handlers of one condition run inside the trap
# action of another (Bash runs ERR inside a DEBUG or RETURN action, and
# RETURN when a function called by an ERR action returns).
_ct_run_script_DEBUG=0
_ct_run_script_ERR=0
_ct_run_script_RETURN=0
_ct_run_script_EXIT=0
_ct_script_status_DEBUG=0
_ct_script_status_ERR=0
_ct_script_status_RETURN=0
_ct_script_status_EXIT=0

# The PID of the shell in which the script last set or reset an EXIT trap
# through `trap`, a subshell's included; 0 for none. Bash shows a subshell
# the EXIT trap of its parent until the subshell sets its own, but does not
# run the parent's there, so `trap -p EXIT` alone cannot tell
# `_ct_begin_subshell_exit` whether the subshell has an EXIT action.
_ct_exit_trap_pid=0

# Set while the script's ERR or RETURN action runs: Bash runs the DEBUG
# trap before each of its commands and the ERR and RETURN traps inside it,
# and none of those is a script command to record. `_ct_script_action_owner`
# is the condition whose action set it, `_ct_script_action_depth` the
# FUNCNAME depth its handler ran at, `_ct_script_action_cmd` the command
# that triggered the trap (`_ct_trapped_command`; from Bash 5.1 Bash keeps it
# as BASH_COMMAND for the whole action) and `_ct_script_action_pid` the
# shell it runs in. `_ct_script_action_file` and the lines
# `_ct_script_action_first` to `_ct_script_action_last` are where the
# action's own commands run (see `_ct_in_script_action_command`).
_ct_in_script_action=0
_ct_script_action_owner=""
_ct_script_action_depth=-1
_ct_script_action_cmd=""
_ct_script_action_pid=0
_ct_script_action_file=""
_ct_script_action_first=0
_ct_script_action_last=0

# Bash before 4.4: the status a function ends with when the script's ERR
# action returns from it (`trap '...; return 1' ERR`), or -1 when the
# action ran no `return` at its own depth (yet).
#
# There the `return` does not set the function's status: the trap runner
# catches its jump, and hands the function the status of the last command
# the action completed, the `$?` the `return` saw, whatever its argument
# (trap.c, `_run_trap_internal`: `return_catch_value = trap_exit_value`,
# which is `last_command_exit_value`). `trap 'echo caught; return 1' ERR`
# thus makes the function return 0, the status of `echo`, and the RETURN
# trap that follows sees neither (it sees the status the ERR trap was
# entered with). Measured with Bash 4.0.0, 4.2.0 and 4.3.0, with an action
# `(exit 5); return 7`: the function returns 5, where 5.2 returns 7. The
# DEBUG trap, which Bash runs before each command of the action, sees that
# `$?` before the `return`, and keeps it here.
# See: https://git.savannah.gnu.org/cgit/bash.git/tree/trap.c?h=bash-4.3 (_run_trap_internal)
_ct_err_action_return_status=-1

# Whether this Bash behaves so (1), probed rather than decided by version
# number, as the trap behaviours above are: in a command substitution, with
# a DEBUG trap and the recorder's `functrace` and `errtrace`, an ERR action
# `(exit 5); return 7` returns from a function whose `false` failed, and
# the status the function ends with is printed: 5 where the jump keeps the
# `$?` the `return` saw, 7 where the `return` sets it. The action clears
# the ERR trap first, so that no ERR action runs again at the top level
# and the shared trap status of Bash 4.2 (see `_ct_err_status_lost`)
# cannot reach the printed `$?`; `errexit` is turned off so that the
# function's failure does not end the probe before it prints. No recorder
# trap is set yet.
# shellcheck disable=SC2016 # expanded by the probe
_ct_probe=$(
    set +o errexit -o functrace -o errtrace
    _ct_probe_f() {
        false
    }
    builtin trap ':' DEBUG
    builtin trap 'builtin trap - ERR; (exit 5); return 7' ERR
    _ct_probe_f
    printf %s "$?"
)
_ct_return_jump_keeps_status=0
[[ "$_ct_probe" == 5 ]] && _ct_return_jump_keeps_status=1
unset _ct_probe

# Set while the script's DEBUG action runs. Bash runs no DEBUG or RETURN
# trap inside a DEBUG action, but it runs the ERR trap.
_ct_in_script_debug=0

# ---------------------------------------------------------------------------
# Where the script's RETURN action runs
# ---------------------------------------------------------------------------
# The recorder turns `functrace` on for its own DEBUG and RETURN traps, so
# Bash runs the recorder's RETURN trap whenever any function returns. The
# script's RETURN action, chained into that trap, must still run only where
# Bash runs it without the recorder: the script behaves as when run directly.
#
# Without `functrace`, on entry to a function that does not have the trace
# attribute (`declare -ft`), Bash saves the RETURN trap and clears it for
# the function's run, when it is set and not ignored (`trap '' RETURN` is
# neither saved nor cleared). When the function returns, Bash runs the
# RETURN trap set at that point (one the function set, or a function it
# called), and then puts the saved one back, if it saved one. Bash 5 does
# that only when the function left no trap set (an ignored one counts as
# set); Bash 4 does it in any case (probed below). A sourced
# file neither saves nor clears the trap, and with `functrace` on, or for a
# traced function, nothing is saved or cleared either. So without
# `functrace`, the action set in a function runs when that function
# returns, again when each caller that was running at the time returns, and
# when a sourced file ends; it never runs when a function called after it
# was set returns. With `functrace` on it runs whenever any function returns.
# Measured with Bash 4.0, 4.2, 4.3.48, 5.2 and 5.3.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html#index-trap
#      https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html (-T)
#      https://www.gnu.org/software/bash/manual/html_node/Bash-Builtins.html#index-declare (-t)
#      https://git.savannah.gnu.org/cgit/bash.git/tree/execute_cmd.c (execute_function)
#
# The recorder keeps the script's RETURN trap as Bash would have it, by the
# FUNCNAME depth of the frames as the handlers count them (see
# `_ct_return_trap`): one entry per frame that set or reset it, outermost
# first, with strictly increasing depths. Each entry holds the depth of the
# frame it belongs to, whether it is set (1), ignored (2) or a reset (0),
# and the action. The innermost entry is the current action, the one
# `_ct_script_traps[RETURN]` holds, and the ones below it are what the
# frames between saved on entry. When a frame returns, its entry stays
# set in its caller (an action outlives the function that set it, as in
# Bash), unless the frame saved and cleared the trap on entry and puts the
# saved one back: then the entry goes, and the one below is current again.
#
# A frame that does not inherit the trap (a function without the trace
# attribute, while the script's `functrace` is off) runs the current action
# only when the action is its own. One that inherits it (a sourced file, a
# traced function, or any function while the script has `functrace` on)
# also runs an action set before it started, when every frame between the
# one the action belongs to and itself inherits the trap too. Bash decides
# whether a function inherits it when the function is called. The script's
# `functrace` of that moment is kept in the recorder's frame for the
# function (`_ct_push_frame`); a frame the recorder did not open (a
# function one of the script's trap actions calls) is taken with the
# script's `functrace` as it returns. The trace attribute is looked up as
# the function returns, which only differs for a function that changes
# its own attribute while a RETURN action is set outside it.
_ct_ret_depths=()
_ct_ret_isset=()
_ct_ret_actions=()

# The depth of a function whose RETURN action is running, or -1 when there
# is none. The action runs in the function's context and can set or reset
# the trap before Bash puts the saved one back, so the frame's exit
# (`_ct_ret_frame_exit`) is only applied once the action is over: at its
# end (`_ct_script_action_end`). An action that does not reach its end
# (one that runs `return`) has it applied at the first DEBUG trap
# shallower than the function, the next RETURN of a frame that is not
# deeper, or the next `trap` for RETURN made shallower than it, whichever
# comes first. Whether the function saved a set trap on entry, which its
# exit needs, is kept beside it.
_ct_ret_pending=-1
_ct_ret_pending_saved=0

# The script's own `functrace` (`_ct_script_functrace`, taken from `$-` as
# the recorder starts) is read from `$-` once a command turned it off: the
# recorder keeps the option on for its own traps, and the next of its
# handlers that finds it off takes it as the script's and turns it on again
# (`_ct_track_functrace`). That sees `set +T` however it is written (`set
# +o functrace`, `set +$opt`, `shopt -u extdebug` on Bash 5) and wherever
# it runs, the script's DEBUG action included.
#
# Turning the option on cannot be read that way: it is on already. The way
# the script's `errtrace` is read (see "The script's own `errtrace`"),
# with the option turned off for the `set` or `shopt` command so that `$-`
# shows what the command left, cannot serve here: a
# subshell started before the next handler (`set -e; ( cmd )`, where Bash
# runs no DEBUG trap for the subshell itself) would start without the
# recorder's DEBUG and RETURN traps, and nothing could put them back in it
# (measured with Bash 4.0, 4.2, 4.3.48, 5.2 and 5.3). So `set -T` and the
# other commands that turn it on are read from their words, with simple
# quotes removed (`set -o 'functrace'`, `set "-T"`): see
# `_ct_note_functrace_command`. An option word made by an expansion
# (`set -$opt`, `set "${opts[@]}"`) is not seen to turn it on, nor is a
# command of the script's DEBUG action, for which Bash runs no DEBUG trap.
#
# The value a command's words give is the script's from the recorder's
# next handler on (`_ct_functrace_next`, -1 for none), once the command has
# run: a function the command is the first of has been entered with the
# script's `functrace` of before it (see `_ct_push_frame`).
_ct_functrace_next=-1

# The script's `functrace` after the command that ran last: the value its
# words gave (`_ct_functrace_next`), and off when the option is off, which
# only a command of the script's turns off. The option is turned on again
# for the recorder's traps, but where Bash scopes the script's RETURN action
# (`_ct_ret_native`): there it stays the script's.
_ct_track_functrace() {
    (( _ct_ret_native )) && return 0
    if (( _ct_functrace_next >= 0 )); then
        _ct_script_functrace=$_ct_functrace_next
        _ct_functrace_next=-1
    fi
    if [[ $- != *T* ]]; then
        _ct_script_functrace=0
        set -o functrace
    fi
}

# The script's traced functions as `declare -Ft` lists them, and whether a
# command that can change them has run since they were listed (see
# `_ct_function_traced`).
_ct_traced_listing=""
_ct_traced_stale=0

# Whether a RETURN trap that a function sets is still set after the
# function returns, when the function saved another one on entry (1: Bash
# keeps it and puts the saved one back only when none is set), and whether
# `shopt -s extdebug` turns `functrace` on and `shopt -u extdebug` turns it
# off (1), probed as the trap behaviours above are. The probe runs with
# `functrace` off (the recorder turned it on above) and before the recorder
# sets any trap. Measured: Bash 4.0, 4.2 and 4.3.48 put the saved trap back
# and leave `functrace` as it is; 5.2 and 5.3 keep the function's trap and
# turn `functrace` on and off with `extdebug`.
# See: https://www.gnu.org/software/bash/manual/html_node/The-Shopt-Builtin.html (extdebug)
# shellcheck disable=SC2016 # expanded by the probe
_ct_probe=$(
    set +o functrace
    builtin trap ': saved' RETURN
    _ct_probe_f() {
        builtin trap ': own' RETURN
    }
    _ct_probe_f
    builtin trap -p RETURN
    builtin trap - RETURN
    shopt -u extdebug
    shopt -s extdebug
    printf ' flags=%s' "$-"
)
_ct_return_trap_kept=0
[[ "$_ct_probe" == *"': own'"* ]] && _ct_return_trap_kept=1
_ct_extdebug_traces=0
[[ "${_ct_probe##* flags=}" == *T* ]] && _ct_extdebug_traces=1
unset _ct_probe

# Whether the first `trap` command that sets a trap in a subshell (`( ... )`,
# a pipeline element) also drops the DEBUG and RETURN traps the subshell
# inherited under `functrace` (1), whatever condition it sets. Bash keeps a
# parent's trap strings in a subshell until then, and on these releases the
# builtin frees all of them at that point; later ones keep those of the
# traps the subshell inherited. Measured: Bash 4.2 and 4.3.48 drop them,
# 4.0, 5.2 and 5.3 keep them. The recorder's own DEBUG, ERR and RETURN
# traps go too, and with them its view of the subshell's frames: they are
# set again (`_ct_restore_dropped_traps`, `_ct_mirror_trap_reset`).
# See: https://git.savannah.gnu.org/cgit/bash.git/tree/builtins/trap.def?h=bash-4.3 (trap_builtin)
#      https://git.savannah.gnu.org/cgit/bash.git/tree/trap.c?h=bash-4.3 (free_trap_strings)
_ct_probe=$(
    set -o functrace
    builtin trap ':' DEBUG
    ( builtin trap ':' USR1; builtin trap -p DEBUG )
)
_ct_subshell_trap_reset=0
[[ -n "$_ct_probe" ]] || _ct_subshell_trap_reset=1
unset _ct_probe

# Note what the `set` or `shopt` command $1 (its text from the builtin's
# name on, as `_ct_is_option_command` leaves it) does to the script's own
# `functrace`, into `_ct_functrace_next`, when its option words are
# written out: `set -T`, `set -o functrace` and their `+` forms, in a
# cluster too (`set -eTu`, `set -euo functrace`), `shopt -s -o functrace`
# and `shopt -u -o functrace`, and `shopt -s extdebug` and
# `shopt -u extdebug` where they turn `functrace` on and off
# (`_ct_extdebug_traces`). A word in quotes, or with a backslash, is taken
# without them, as Bash takes it (`set -o 'functrace'`, `set "-T"`). A word
# with an expansion (`set -$opt`) is not known: for `set` it ends the
# option words, and for `shopt` it leaves the command unread. An option the
# builtin rejects is not seen either. Turning the option on needs this
# only: a command that turns it off is also seen by `_ct_track_functrace`
# (see "Where the script's RETURN action runs").
# See: https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html
#      https://www.gnu.org/software/bash/manual/html_node/The-Shopt-Builtin.html
#      https://www.gnu.org/software/bash/manual/html_node/Quoting.html
_ct_note_functrace_command() {
    local IFS=' '
    local _ct_rest=$1 _ct_name _ct_word
    _ct_name=${_ct_rest%%[[:space:]]*}
    _ct_rest=${_ct_rest:${#_ct_name}}
    # The words after the name, with quotes and backslashes removed, but
    # for one that holds an expansion, which is kept as it is: neither `$`
    # nor a backquote is part of an option word.
    local -a _ct_words=()
    while :; do
        _ct_rest=${_ct_rest#"${_ct_rest%%[![:space:]]*}"}
        [[ -n "$_ct_rest" ]] || break
        _ct_word=${_ct_rest%%[[:space:]]*}
        _ct_rest=${_ct_rest:${#_ct_word}}
        case "$_ct_word" in
            *[\$\`]*) ;;
            *) _ct_word=${_ct_word//[\'\"\\]/} ;;
        esac
        _ct_words+=("$_ct_word")
    done
    local _ct_i=0 _ct_n=${#_ct_words[@]} _ct_flags _ct_on
    if [[ "$_ct_name" == set ]]; then
        # Option words come first, each a `-` or `+` and option letters;
        # `-` or `--` ends them, as does the first other word. Each `o`
        # takes the next word as an option name, unless there is none or it
        # starts with `-` or `+` (`set -o` alone lists the options).
        while (( _ct_i < _ct_n )); do
            _ct_word=${_ct_words[_ct_i]}
            case "$_ct_word" in
                *[\$\`]* | - | --) break ;;
                [-+]?*) ;;
                *) break ;;
            esac
            _ct_on=0
            [[ "$_ct_word" == -* ]] && _ct_on=1
            _ct_flags=${_ct_word:1}
            while [[ -n "$_ct_flags" ]]; do
                case "$_ct_flags" in
                    T*) _ct_functrace_next=$_ct_on ;;
                    o*)
                        if (( _ct_i + 1 < _ct_n )) && [[ "${_ct_words[_ct_i + 1]}" != [-+]* ]]; then
                            _ct_i=$(( _ct_i + 1 ))
                            [[ "${_ct_words[_ct_i]}" == functrace ]] && _ct_functrace_next=$_ct_on
                        fi
                        ;;
                esac
                _ct_flags=${_ct_flags:1}
            done
            _ct_i=$(( _ct_i + 1 ))
        done
        return 0
    fi
    # `shopt [-pqsu] [-o] [optname ...]`: `-s` sets and `-u` unsets the
    # options named (both together is an error), `-o` names `set -o`
    # options; without `-s` or `-u` it only reports.
    local _ct_set=-1 _ct_long=0
    while (( _ct_i < _ct_n )); do
        _ct_word=${_ct_words[_ct_i]}
        case "$_ct_word" in
            *[\$\`]*) return 0 ;;
            --) _ct_i=$(( _ct_i + 1 )); break ;;
            -?*) ;;
            *) break ;;
        esac
        _ct_flags=${_ct_word:1}
        while [[ -n "$_ct_flags" ]]; do
            case "$_ct_flags" in
                s*) (( _ct_set == 0 )) && return 0; _ct_set=1 ;;
                u*) (( _ct_set == 1 )) && return 0; _ct_set=0 ;;
                o*) _ct_long=1 ;;
            esac
            _ct_flags=${_ct_flags:1}
        done
        _ct_i=$(( _ct_i + 1 ))
    done
    (( _ct_set >= 0 )) || return 0
    for (( ; _ct_i < _ct_n; _ct_i++ )); do
        _ct_word=${_ct_words[_ct_i]}
        if (( _ct_long )); then
            [[ "$_ct_word" == functrace ]] && _ct_functrace_next=$_ct_set
        elif (( _ct_extdebug_traces )) && [[ "$_ct_word" == extdebug ]]; then
            _ct_functrace_next=$_ct_set
        fi
    done
    return 0
}

# Status 0 when the function named $1 has the trace attribute. The traced
# functions are listed with `declare -Ft`, which every supported Bash
# answers (4.0 and 4.2 reject `declare -Fp <name>`), and listed again only
# once a command that can give or take the attribute has run
# (`_ct_traced_stale`, set by the DEBUG trap: see `_ct_may_retrace`). The
# listing is written to a file in the scratch directory and read back, as
# `_ct_canonical_text` does, rather than taken from a command substitution,
# which would fork a subshell for it; only a file that cannot be written
# makes it a command substitution.
_ct_function_traced() {
    if (( _ct_traced_stale )); then
        _ct_traced_stale=0
        local _ct_out="$_ct_scratch_dir/traced.$BASHPID"
        _ct_traced_listing=""
        if { \builtin declare -Ft >| "$_ct_out"; } 2>/dev/null; then
            # `read` returns 1 at the end of the file, which it reads whole.
            { IFS= read -r -d '' _ct_traced_listing < "$_ct_out"; } 2>/dev/null || :
        else
            _ct_traced_listing=$(\builtin declare -Ft 2>/dev/null)
            # Run by the RETURN handler (see `_ct_comsub_dangles`).
            _ct_forget_comsub
        fi
    fi
    [[ -n "$_ct_traced_listing" && $'\n'"$_ct_traced_listing"$'\n' == *" $1"$'\n'* ]]
}

# Status 0 when the command $1, as BASH_COMMAND shows it, which the DEBUG
# trap took for one that may declare a variable (see `_ct_decl_this`), can
# also change which functions have the trace attribute: `declare`,
# `typeset` or `local` with an option word that holds a `t` (`-ft`, `+t`,
# `-f -t`), `unset` (of a traced function), or a command whose name is an
# expansion or quoted, which could be any of them. `export` and `readonly`
# take no `t`, and a function defined again keeps the attribute. Matched as
# text: a match too many costs one listing (see `_ct_function_traced`).
_ct_may_retrace() {
    case "$1" in
        [\$\"\'\\\`]* | *unset*) return 0 ;;
        *declare* | *typeset* | *local*) ;;
        *) return 1 ;;
    esac
    local _ct_rest=$1
    while [[ "$_ct_rest" == *[[:space:]][-+]* ]]; do
        _ct_rest=${_ct_rest#*[[:space:]][-+]}
        [[ "${_ct_rest%%[[:space:]]*}" == *t* ]] && return 0
    done
    return 1
}

# The script's `functrace` when the open frame at depth $1 was entered, into
# `_ct_entry_functrace`: as the recorder's frame for it holds it (see
# `_ct_push_frame`), or, for a frame the recorder did not open (a function
# that one of the script's trap actions called), the script's `functrace`
# now.
_ct_entry_functrace=0
_ct_frame_entry_functrace() {
    local _ct_i=$(( ${#_ct_frame_depths[@]} - 1 ))
    _ct_entry_functrace=$_ct_script_functrace
    while (( _ct_i >= 0 )); do
        if (( _ct_frame_depths[_ct_i] <= $1 )); then
            if (( _ct_frame_depths[_ct_i] == $1 )); then
                _ct_entry_functrace=${_ct_frame_fts[_ct_i]:-$_ct_script_functrace}
            fi
            return 0
        fi
        _ct_i=$(( _ct_i - 1 ))
    done
    return 0
}

# Status 0 when every frame at depths $2 to $3 inherits the RETURN trap: a
# sourced file (Bash names its frame `source` on FUNCNAME, for `.` too), a
# function entered while the script had `functrace` on (see
# `_ct_frame_entry_functrace`), or a traced one. $1 is the FUNCNAME index of
# depth 0 in the caller, so that depth k is FUNCNAME[$1 + 1 - k] here.
_ct_ret_frames_inherit() {
    local _ct_base=$1 _ct_k _ct_name
    for (( _ct_k = $2; _ct_k <= $3; _ct_k++ )); do
        _ct_name=${FUNCNAME[_ct_base + 1 - _ct_k]-}
        [[ "$_ct_name" == source ]] && continue
        _ct_frame_entry_functrace "$_ct_k"
        (( _ct_entry_functrace )) && continue
        _ct_function_traced "$_ct_name" || return 1
    done
    return 0
}

# The shell the entries belong to. A subshell (`( ... )`, `$( ... )`, a
# pipeline element) gets a copy of them, but without `functrace` Bash does
# not let a subshell inherit the RETURN trap at all: there it starts with
# none, even when the subshell turns `functrace` on afterwards. So the
# first DEBUG trap of a subshell (or its first RETURN or `trap` for RETURN,
# whichever comes first) clears the copy, unless the script has `functrace`
# on (`_ct_ret_enter_shell`).
# See: https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html (-T)
_ct_ret_pid=$BASHPID

_ct_ret_enter_shell() {
    _ct_ret_pid=$BASHPID
    (( _ct_script_functrace )) && return 0
    _ct_ret_depths=()
    _ct_ret_isset=()
    _ct_ret_actions=()
    _ct_ret_pending=-1
}

# Once recording has stopped, for the script's EXIT action, the recorder
# runs no DEBUG trap (see `_ct_stop_recording`), and so no longer sees the
# script's frames: nothing tells a file that ends from a function that
# returns. From then on Bash scopes the script's RETURN action itself (1).
# The script's own `functrace` is the shell's again, and Bash's RETURN trap
# is what the script set: its action, with a handler before it that leaves
# out the returns of the recorder's own functions (`_ct_ret_native_trap`);
# ignored; or none. Each action set this way gets a number, under which
# its text is kept, and the trap names it: the trap Bash saves as a
# function is entered, and puts back as it returns, then runs the action
# it had.
#
# The shadow `trap`, and `_ct_install_trap`, which sets the trap for it,
# get the trace attribute: without it, a function saves the trap as it is
# entered and puts the saved one back as it returns, over the one the
# script just set on Bash 4, and over a reset on Bash 5.
# See: https://www.gnu.org/software/bash/manual/html_node/Bash-Builtins.html#index-declare (-t)
_ct_ret_native=0
_ct_ret_native_texts=()
_ct_ret_native_evals=()

# Hand the script's RETURN action, as it is now, over to Bash (see
# `_ct_ret_native`).
_ct_ret_go_native() {
    (( _ct_ret_native )) && return 0
    _ct_track_functrace
    (( BASHPID == _ct_ret_pid )) || _ct_ret_enter_shell
    (( _ct_ret_pending >= 0 )) && _ct_ret_apply_pending
    _ct_ret_native=1
    builtin declare -ft trap _ct_install_trap
    (( _ct_script_functrace )) || set +o functrace
    _ct_ret_restore_current
}

# Status 0 when Bash no longer has one of the recorder's DEBUG, ERR and
# RETURN traps but for condition $1 (if given) in this subshell, on a Bash
# whose first `trap` command in a subshell drops them all
# (`_ct_subshell_trap_reset`). Asked after each command that can be that
# first one, once per subshell. Bash's listing is written to a file in the
# scratch directory and read back, as `_ct_function_traced` does, rather
# than taken from a command substitution; each of the recorder's traps is
# one line of it, which ends with the condition's name.
_ct_trap_reset_pid=0
# Set (as a local) while the shadow `trap` runs a command of the script's.
_ct_trap_command_running=0
_ct_subshell_traps_dropped() {
    (( _ct_subshell_trap_reset )) || return 1
    # Once recording has stopped Bash's traps are the script's own (see
    # `_ct_ret_native`), dropped as Bash drops them without the recorder;
    # the recorder's DEBUG and ERR traps stay removed.
    (( ! _ct_ret_native )) || return 1
    (( BASHPID != _ct_recorder_pid && BASHPID != _ct_trap_reset_pid )) || return 1
    _ct_trap_reset_pid=$BASHPID
    local _ct_out="$_ct_scratch_dir/traps.$BASHPID" _ct_listing="" _ct_sig
    if { \builtin trap -p DEBUG ERR RETURN >| "$_ct_out"; } 2>/dev/null; then
        # `read` returns 1 at the end of the file, which it reads whole.
        { IFS= read -r -d '' _ct_listing < "$_ct_out"; } 2>/dev/null || :
    else
        _ct_listing=$(\builtin trap -p DEBUG ERR RETURN 2>/dev/null)$'\n'
        # See `_ct_comsub_dangles`.
        _ct_forget_comsub
    fi
    for _ct_sig in DEBUG ERR RETURN; do
        [[ "$_ct_sig" != "${1-}" && -n "${_ct_installed_traps[$_ct_sig]-}" ]] || continue
        [[ "$_ct_listing" == *" $_ct_sig"$'\n'* ]] || return 0
    done
    return 1
}

# Set the recorder's DEBUG, ERR and RETURN traps again but for condition $1,
# after Bash dropped them at a `trap` command of the recorder's own, which
# the script does not run without the recorder (see
# `_ct_subshell_trap_reset`): the script keeps every action it had.
_ct_restore_dropped_traps() {
    local _ct_sig
    for _ct_sig in DEBUG ERR RETURN; do
        [[ "$_ct_sig" != "$1" && -n "${_ct_installed_traps[$_ct_sig]-}" ]] || continue
        builtin trap -- "${_ct_installed_traps[$_ct_sig]}" "$_ct_sig"
    done
}

# The script's `trap` command, which the shadow `trap` ran in the frame at
# depth $1, dropped every trap the subshell inherited, as it does without
# the recorder (see `_ct_subshell_trap_reset`): the script's DEBUG, ERR and
# RETURN actions are reset there, as by `trap -` before the command, but
# for the conditions the command set itself ($2 ...), and the recorder's
# traps are set again. A function that saved the script's action as it was
# entered still puts it back as it returns, as Bash does.
_ct_mirror_trap_reset() {
    local _ct_depth=$1 _ct_sig
    shift
    for _ct_sig in DEBUG ERR RETURN; do
        if [[ " $* " != *" $_ct_sig "* ]]; then
            [[ "$_ct_sig" == RETURN ]] && _ct_ret_note_setting "$_ct_depth" reset ""
            unset "_ct_script_traps[$_ct_sig]"
        fi
        _ct_install_trap "$_ct_sig"
    done
}

# The handler that Bash's RETURN trap runs before the script's action
# number $1 where Bash scopes the action itself (see `_ct_ret_native`): the
# action runs, with `$?` set back, unless one of the recorder's functions
# returned (the shadow `trap`, which has the trace attribute, among them).
# The action Bash runs is the script's current one again, should Bash have
# put it back as a function returned.
_ct_ret_native_trap() {
    _ct_script_status_RETURN=$?
    _ct_eval_line_RETURN=$(( BASH_LINENO[0] - _ct_eval_shift ))
    local _ct_slot=$1
    _ct_script_traps[RETURN]=${_ct_ret_native_texts[_ct_slot]}
    _ct_run_script_RETURN=1
    if [[ "${BASH_SOURCE[1]-}" == "$_ct_recorder_file" ]]; then
        case ${FUNCNAME[1]-} in
            trap | exit | _ct_*) _ct_run_script_RETURN=0 ;;
        esac
    fi
    return 0
}

# Make `_ct_script_traps[RETURN]` the action of the trap Bash has now,
# where Bash scopes it (see `_ct_ret_native`), for the shadow `trap` to
# list it: Bash puts a saved trap back as a function returns, which no
# handler sees. $1 is a file that holds what `trap -p RETURN` printed where
# the trap is the script's: in a function that has the trace attribute, as
# the shadow `trap` has then. Not here: Bash enters this function with the
# trap saved and cleared. Nor in a command substitution, which has it under
# `functrace` only. A trap of the recorder's is known by the number it
# names; another, set where the shadow `trap` does not see it (`builtin
# trap`), is the script's as Bash prints it.
_ct_ret_native_sync() {
    local _ct_line=""
    # `read` returns 1 at the end of the file, which it reads whole.
    { IFS= read -r -d '' _ct_line < "$1"; } 2>/dev/null || :
    case $_ct_line in
        '')
            unset '_ct_script_traps[RETURN]'
            ;;
        "trap -- '\\_ct_ret_native_trap "*)
            local _ct_slot=${_ct_line#"trap -- '\\_ct_ret_native_trap "}
            _ct_slot=${_ct_slot%%;*}
            case $_ct_slot in
                '' | *[!0-9]*) ;;
                *) [[ -z "${_ct_ret_native_texts[_ct_slot]+set}" ]] ||
                       _ct_script_traps[RETURN]=${_ct_ret_native_texts[_ct_slot]} ;;
            esac
            ;;
        *)
            # `trap -p` prints `trap -- 'action' RETURN`, quoted for reuse
            # as input (see `_ct_trap_action_of`).
            local -a _ct_words
            eval "_ct_words=($_ct_line)"
            _ct_script_traps[RETURN]=${_ct_words[2]-}
            ;;
    esac
    return 0
}

# The files one of the script's ERR or RETURN actions, or the EXIT action
# of a subshell that is exiting, has sourced and that have not ended yet, by
# the FUNCNAME depth of their frame (1 at that index). The recorder opens no
# frame for the commands of those actions, and the RETURN trap that Bash
# runs as such a file ends comes after Bash has removed the file's frame:
# at the depth of the frame that sourced it, where it looks like a return
# of that frame. The DEBUG trap notes each frame such a command runs in
# (`_ct_ret_note_frame`), and the RETURN trap one deeper than itself is
# taken for the file's (see `_ct_return_trap`). Kept for the duration of an
# action (`_ct_begin_script_action`, `_ct_end_script_action`). The
# script's DEBUG action runs no DEBUG trap: there the RETURN trap is taken
# for a sourced file's at the depth the action runs at
# (`_ct_script_debug_depth`) or deeper.
_ct_ret_srcs=()
_ct_script_debug_depth=0

# Note, for a command at FUNCNAME depth $1 whose frame is named $2 (`source`
# for a sourced file), which frames are open: the one at $1 is a sourced
# file or not, and none is deeper than $1 + 1 (see `_ct_ret_srcs`). A file
# one deeper stays noted: Bash runs a DEBUG trap at the depth of the frame
# that sourced it just before the RETURN trap at its end, with no command
# run since.
_ct_ret_note_frame() {
    local _ct_d=$1 _ct_k
    for _ct_k in ${_ct_ret_srcs[@]+"${!_ct_ret_srcs[@]}"}; do
        if (( _ct_k > _ct_d + 1 )); then
            unset "_ct_ret_srcs[$_ct_k]"
        fi
    done
    if [[ "$2" == source ]]; then
        _ct_ret_srcs[_ct_d]=1
    else
        unset "_ct_ret_srcs[$1]"
    fi
}

# The array tests below keep each subscript that can be negative out of an
# arithmetic `&&`: Bash 4.0 and 4.2 evaluate the subscript of a
# short-circuited operand too, and report "bad array subscript". Numbers
# passed as arguments are quoted, so that the script's IFS (which may hold
# digits) cannot split them, and a subscript names a variable instead of
# expanding one (`${a[k]}`, not `${a[$1]}`): Bash 4.0, 4.2 and 4.3 split
# the expansions in a subscript with IFS too (measured; 5.2 and 5.3 do
# not).

# Remove entry $1 of the script's RETURN trap entries.
_ct_ret_drop() {
    unset "_ct_ret_depths[$1]" "_ct_ret_isset[$1]" "_ct_ret_actions[$1]"
    _ct_ret_depths=(${_ct_ret_depths[@]+"${_ct_ret_depths[@]}"})
    _ct_ret_isset=(${_ct_ret_isset[@]+"${_ct_ret_isset[@]}"})
    _ct_ret_actions=(${_ct_ret_actions[@]+"${_ct_ret_actions[@]}"})
}

# Take the entries of frames deeper than depth $1 as the frame at $1's: those
# frames have returned without their exit being applied here. The innermost
# such entry stays current, and the ones it covers go.
_ct_ret_collapse_to() {
    local _ct_top=$(( ${#_ct_ret_depths[@]} - 1 ))
    (( _ct_top >= 0 )) || return 0
    (( _ct_ret_depths[_ct_top] > $1 )) || return 0
    _ct_ret_depths[_ct_top]=$1
    while (( _ct_top > 0 )); do
        (( _ct_ret_depths[_ct_top - 1] >= $1 )) || break
        _ct_ret_drop "$(( _ct_top - 1 ))"
        _ct_top=$(( _ct_top - 1 ))
    done
    return 0
}

# Make the innermost entry the script's current RETURN action again, after
# the one above it went, and install the trap with it: set (an ignored
# trap's action is empty), or reset.
_ct_ret_restore_current() {
    local _ct_top=$(( ${#_ct_ret_depths[@]} - 1 )) _ct_set=0
    if (( _ct_top >= 0 )); then
        _ct_set=${_ct_ret_isset[_ct_top]}
    fi
    if (( _ct_set )); then
        _ct_script_traps[RETURN]=${_ct_ret_actions[_ct_top]}
    else
        unset '_ct_script_traps[RETURN]'
    fi
    _ct_install_trap RETURN
}

# The frame at depth $1 has returned. $2 is 1 when it saved a set trap on
# entry (a function that does not inherit the trap, called while one was
# set and not ignored), which Bash puts back as it returns: Bash 4 in any
# case, Bash 5 only when the frame left none set (a reset), not over one it
# set or ignored (`_ct_return_trap_kept`). The frame's entry then goes, and
# the one below is current again; otherwise the entry stays set, ignored or
# reset in the frame's caller, over the caller's own entry.
_ct_ret_frame_exit() {
    local _ct_d=$1
    (( ${#_ct_ret_depths[@]} )) || return 0
    _ct_ret_collapse_to "$_ct_d"
    local _ct_top=$(( ${#_ct_ret_depths[@]} - 1 ))
    (( _ct_ret_depths[_ct_top] == _ct_d )) || return 0
    if (( $2 )) && { (( ! _ct_return_trap_kept )) || (( _ct_ret_isset[_ct_top] == 0 )); }; then
        _ct_ret_drop "$_ct_top"
        _ct_ret_restore_current
        return 0
    fi
    _ct_ret_depths[_ct_top]=$(( _ct_d - 1 ))
    if (( _ct_top > 0 )) && (( _ct_ret_depths[_ct_top - 1] == _ct_d - 1 )); then
        _ct_ret_drop "$(( _ct_top - 1 ))"
    fi
    return 0
}

# Apply the exit of the function whose RETURN action ran (`_ct_ret_pending`).
_ct_ret_apply_pending() {
    local _ct_d=$_ct_ret_pending
    _ct_ret_pending=-1
    _ct_ret_frame_exit "$_ct_d" "$_ct_ret_pending_saved"
}

# The script set its RETURN trap (`$2` = assign, with action $3, empty to
# ignore it) or reset it (`$2` = reset) in the frame at depth $1 (see the
# `trap` function). The setting replaces the frame's own entry, and those of
# frames deeper than it, which have returned. A reset with nothing below it
# clears nothing, and leaves no entry.
_ct_ret_note_setting() {
    (( BASHPID == _ct_ret_pid )) || _ct_ret_enter_shell
    (( _ct_ret_pending >= 0 && $1 < _ct_ret_pending )) && _ct_ret_apply_pending
    local _ct_n=${#_ct_ret_depths[@]}
    while (( _ct_n > 0 )); do
        (( _ct_ret_depths[_ct_n - 1] >= $1 )) || break
        _ct_n=$(( _ct_n - 1 ))
        unset "_ct_ret_depths[$_ct_n]" "_ct_ret_isset[$_ct_n]" "_ct_ret_actions[$_ct_n]"
    done
    if [[ "$2" == reset ]]; then
        (( _ct_n )) || return 0
        _ct_ret_depths[_ct_n]=$1
        _ct_ret_isset[_ct_n]=0
        _ct_ret_actions[_ct_n]=""
    else
        _ct_ret_depths[_ct_n]=$1
        _ct_ret_isset[_ct_n]=1
        [[ -n "$3" ]] || _ct_ret_isset[_ct_n]=2
        _ct_ret_actions[_ct_n]=$3
    fi
    return 0
}

# Whether the script's RETURN action runs for the return of a frame of kind
# $1 (`f` for a function, `s` for a sourced file) at depth $2, as Bash runs
# it without the recorder's `functrace`; then the frame's exit, applied now
# or, when the action runs in the function's own context, once it is over
# (`_ct_ret_pending`). $3, when given, is the script's `functrace` as the
# function was entered (see `_ct_push_frame`); otherwise its `functrace`
# now stands for it. Called by `_ct_return_trap` only, which the FUNCNAME
# offsets below rely on: FUNCNAME[2] is the returning function (for a
# sourced file, whose entry Bash has removed by now, the frame that sourced
# it), and depth k is FUNCNAME[base - k].
_ct_script_return_runs() {
    local _ct_kind=$1 _ct_d=$2 _ct_entry_ft=${3:-$_ct_script_functrace}
    local _ct_base=$(( ${#FUNCNAME[@]} + 1 ))
    (( BASHPID == _ct_ret_pid )) || _ct_ret_enter_shell
    # A function whose RETURN action ran has returned by now: this frame is
    # not one its action called, which would be deeper.
    (( _ct_ret_pending >= 0 && _ct_d <= _ct_ret_pending )) && _ct_ret_apply_pending
    (( ${#_ct_ret_depths[@]} )) || return 1
    _ct_ret_collapse_to "$_ct_d"
    local _ct_top=$(( ${#_ct_ret_depths[@]} - 1 ))
    local _ct_owner=${_ct_ret_depths[_ct_top]} _ct_isset=${_ct_ret_isset[_ct_top]}
    local _ct_inherits=1
    if [[ "$_ct_kind" == f ]] && (( ! _ct_entry_ft )); then
        _ct_function_traced "${FUNCNAME[2]-}" || _ct_inherits=0
    fi
    # Only a set trap runs; an ignored one (`trap '' RETURN`) runs nothing.
    local _ct_runs=0
    if (( _ct_isset == 1 )); then
        if (( _ct_owner == _ct_d )); then
            _ct_runs=1
        elif (( _ct_inherits )) &&
             _ct_ret_frames_inherit "$_ct_base" "$(( _ct_owner + 1 ))" "$(( _ct_d - 1 ))"; then
            _ct_runs=1
        fi
    fi
    [[ -n "${_ct_script_traps[RETURN]:-}" ]] || _ct_runs=0
    # Whether this function saved a set trap on entry, which Bash puts back
    # as it returns (see `_ct_ret_frame_exit`): it does not inherit the
    # trap, and the trap at its call was set and not ignored. That is the
    # entry below its own, when every frame between that entry's frame and
    # this one inherits the trap too (one that does not would have cleared
    # it). Bash saves an ignored trap, or none, not at all, and puts nothing
    # back then.
    local _ct_saved=0
    if (( ! _ct_inherits && _ct_owner == _ct_d && _ct_top > 0 )) &&
       (( _ct_ret_isset[_ct_top - 1] == 1 )) &&
       _ct_ret_frames_inherit "$_ct_base" "$(( _ct_ret_depths[_ct_top - 1] + 1 ))" "$(( _ct_d - 1 ))"; then
        _ct_saved=1
    fi
    if (( _ct_runs )) && [[ "$_ct_kind" == f ]]; then
        _ct_ret_pending=$_ct_d
        _ct_ret_pending_saved=$_ct_saved
    else
        # A sourced file's action runs in the caller's context, after the
        # file's frame is gone: its exit comes first.
        _ct_ret_frame_exit "$_ct_d" "$_ct_saved"
    fi
    (( _ct_runs ))
}

# Start the script's action for condition $1: what runs until it ends is not
# recorded. A nested action (ERR inside a RETURN action) leaves the outer
# one in charge. Called by the handler (`_ct_err_trap`, `_ct_return_trap`)
# that the trap action runs first.
#
# The lines the action's own commands run at are taken here, from the line
# the action called the handler at: the script's action starts on that line
# (see `_ct_compose_trap_action`), so its commands run at that line and at
# the lines after it, one per line break of its text. That is the line of
# the failing command for an ERR action, but line 1 on Bash 4.0, which
# numbers the lines of an ERR action from 1 (see `_ct_debug_trap`).
_ct_begin_script_action() {
    (( _ct_in_script_action )) && return 0
    _ct_in_script_action=1
    _ct_ret_srcs=()
    _ct_script_action_owner="$1"
    # The caller's depth: this function's own frame is not counted.
    _ct_script_action_depth=$(( ${#FUNCNAME[@]} - 1 ))
    local _ct_trapped_cmd
    _ct_trapped_command
    _ct_script_action_cmd="$_ct_trapped_cmd"
    _ct_script_action_pid=$BASHPID
    # FUNCNAME[1] is the handler, FUNCNAME[2] the frame the action runs in.
    _ct_script_action_file=${BASH_SOURCE[2]-}
    _ct_script_action_first=${BASH_LINENO[1]-0}
    local _ct_breaks="${_ct_script_traps[$1]-}"
    _ct_breaks="${_ct_breaks//[!$'\n']/}"
    _ct_script_action_last=$(( _ct_script_action_first + ${#_ct_breaks} ))
    _ct_err_action_return_status=-1
}

_ct_end_script_action() {
    _ct_in_script_action=0
    _ct_ret_srcs=()
    _ct_action_leaving=0
    _ct_loop_msg=x
    _ct_script_action_owner=""
    _ct_script_action_depth=-1
    _ct_script_action_cmd=""
    _ct_script_action_file=""
    _ct_script_action_first=0
    _ct_script_action_last=0
    _ct_err_action_return_status=-1
}

# The last command of every composed trap action: the script's action for
# condition $1 ran to its end. An action can also end without reaching it,
# by `return` (see `_ct_return_trap`), `break`, `continue` or `exit`; see
# `_ct_in_script_action_command` for the rest. Returns 0, so that a DEBUG
# action that falls off its end never skips a command.
#
# Its `return` is spelled as `_ct_return_trap`'s: inside a RETURN action no
# RETURN trap runs for it, so it is the last command of that action (see
# `_ct_leftover_command`).
_ct_script_action_end() {
    if [[ "$1" == DEBUG ]]; then
        _ct_in_script_debug=0
    elif [[ "$_ct_script_action_owner" == "$1" ]]; then
        _ct_end_script_action
    fi
    # The function whose RETURN action this was is about to return: its
    # exit can be applied now. Here, rather than in the DEBUG trap that
    # would otherwise apply it, because Bash 4 puts back the RETURN trap
    # of the functions the DEBUG trap calls when they return, so a trap
    # installed from there would not stay (see `_ct_ret_pending`).
    if [[ "$1" == RETURN ]] && (( _ct_ret_pending >= 0 )); then
        _ct_ret_apply_pending
    fi
    # The last command before the `return`, where Bash 4.2 takes `$?`
    # after an ERR action from (see `_ct_err_status_lost`): the status the
    # trap was entered with.
    if (( _ct_err_status_lost )); then
        local _ct_keep="_ct_script_status_$1"
        _ct_set_status "${!_ct_keep}" && :
    fi
    return "$_ct_trap_done"
}

# Whether the DEBUG trap that calls this, for a command at FUNCNAME depth
# $1, in file $2 at line $3, runs for a command of the script's ERR or
# RETURN action (status 0) rather than for a script command (1).
#
# The action's own commands run at the depth its handler ran at, and the
# functions it calls deeper. A command shallower than that runs after the
# frame the action ran in has returned, so the action is over: a RETURN
# action that ended without reaching `_ct_script_action_end`.
#
# An action can also end without reaching `_ct_script_action_end` at its
# own depth: `break` or `continue` in an ERR action leaves it for the
# script's loop, and the command that runs next is the script's. Where
# BASH_COMMAND stays the command that triggered the action for the whole
# action (`_ct_trap_action_keeps_command`), a different BASH_COMMAND in the
# action's own shell tells that the action ended.
#
# Before Bash 5.1 BASH_COMMAND names each command of the action instead,
# from the second command of the trap action on (the first is the
# recorder's handler). There a command at the action's depth is the
# action's own when it is one of the recorder's (the prologue and the
# epilogue of `_ct_compose_trap_action`), or when it runs where the
# action's commands run and is one of them: in the action's file, from its
# first line to the line of its last line break (see
# `_ct_begin_script_action`), and found in the action's text as Bash
# prints it (`_ct_script_trap_text`; BASH_COMMAND is printed the same way).
# Any other command is the script's, and the action is over.
#
# A script command that is one of the action's own, in text, file, line
# and depth, looks the same to a DEBUG trap of these releases (BASH_COMMAND,
# LINENO, BASH_SOURCE and FUNCNAME are all it has). What tells it apart is
# how the action ended. An action leaves by `break` or `continue` only when
# it runs one and a loop of the script encloses it; so the action probes,
# as it starts, whether a loop does (`_ct_loop_msg`, see
# `_ct_compose_trap_action`), the action's text tells which of its lines
# hold a `break` or `continue` outside a loop of its own
# (`_ct_script_trap_breaks_out`, see `_ct_install_trap`), and the DEBUG trap
# that runs for such a `break` or `continue` notes that the action is
# leaving (`_ct_action_leaving`): the next command is the script's,
# whatever its text. This does not cover a `break` or `continue` whose
# count is an expansion (`break $n`), one on a line of the action that also
# holds one inside the action's own loop, or one run by a function the
# action calls (which leaves the action on Bash 4.0 to 4.3, where `break`
# reaches the caller's loops); for those the text, line and depth above
# decide, and a command of the script that matches all three right after
# such an action is taken for the action's.
#
# A subshell the action started keeps the flag, and its commands are the
# action's.
# See: https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html#index-BASH_005fCOMMAND
_ct_in_script_action_command() {
    (( _ct_in_script_action )) || return 1
    (( BASHPID == _ct_script_action_pid )) || return 0
    if (( $1 < _ct_script_action_depth || _ct_action_leaving )); then
        _ct_end_script_action
        return 1
    fi
    if (( _ct_trap_action_keeps_command )); then
        [[ "$BASH_COMMAND" == "$_ct_script_action_cmd" ]] && return 0
        _ct_end_script_action
        return 1
    fi
    (( $1 == _ct_script_action_depth )) || return 0
    # The DEBUG trap Bash runs at the action's depth just before the RETURN
    # trap at the end of a file the action sourced, with the file's last
    # command (see `_ct_ret_srcs`).
    local _ct_src_depth=$(( $1 + 1 ))
    [[ -n "${_ct_ret_srcs[_ct_src_depth]-}" ]] && return 0
    # shellcheck disable=SC2016 # the recorder's own command texts
    case "$BASH_COMMAND" in
        "\\_ct_script_action_end $_ct_script_action_owner" | '\_ct_set_status '* | '(( _ct_run_script_'* | \
        'LINENO=$_ct_eval_line_'* | '\builtin eval "${_ct_script_eval['* | '_ct_loop_msg='* | \
        '\_ct_forget_comsub')
            return 0
            ;;
    esac
    local _ct_text="${_ct_script_trap_text[$_ct_script_action_owner]-}"
    if [[ "$2" != "$_ct_script_action_file" ]] ||
       (( $3 < _ct_script_action_first || $3 > _ct_script_action_last )) ||
       { [[ -n "$_ct_text" ]] && ! _ct_action_has_command "$BASH_COMMAND"; }; then
        _ct_end_script_action
        return 1
    fi
    # A `break` or `continue` of the action, outside any loop of its own
    # (`_ct_script_trap_breaks_out`, by line, where no line also holds one
    # inside such a loop), with a count it accepts: when a loop of the
    # script encloses the action (`_ct_loop_msg`, empty then), it leaves
    # the action, and the next command is the script's.
    local _ct_offset=" $(( $3 - _ct_script_action_first )) "
    if [[ -z "$_ct_loop_msg" ]] && _ct_is_loop_exit_command "$BASH_COMMAND" &&
       [[ "${_ct_script_trap_breaks_out[$_ct_script_action_owner]-}" == *"$_ct_offset"* &&
          "${_ct_script_trap_breaks_in[$_ct_script_action_owner]-}" != *"$_ct_offset"* ]] &&
       _ct_loop_count_leaves "$_ct_loop_count"; then
        _ct_action_leaving=1
    fi
    return 0
}

# Status 0 when `break` or `continue` with the count text $1 (as written,
# unexpanded, as BASH_COMMAND shows it) leaves a loop: no count; a decimal
# count of 1 or more; or a plain parameter (`$n`, `${n}`, quoted or not),
# read here, whose value is such a count, or, unquoted, empty (the command
# then has no count). Reading a parameter has no side effect. Any other
# count (`$((n))`, `$(cmd)`, `${n:-2}`) is not expanded again, since that
# could run a command twice; for it the text, lines and depth of the
# action's commands decide (see above).
_ct_loop_count_leaves() {
    local _ct_count="$1" _ct_quoted=0 _ct_name
    [[ -z "$_ct_count" ]] && return 0
    if [[ "$_ct_count" == \"*\" ]]; then
        _ct_quoted=1
        _ct_count=${_ct_count:1:${#_ct_count}-2}
    fi
    # A count that is one plain parameter: `$name` or `${name}`.
    # shellcheck disable=SC2016 # patterns of the unexpanded text
    case "$_ct_count" in
        '${'*'}') _ct_name=${_ct_count:2:${#_ct_count}-3} ;;
        '$'*) _ct_name=${_ct_count:1} ;;
        *) _ct_name="" ;;
    esac
    if [[ "$_ct_name" == [_[:alpha:]]* && "$_ct_name" != *[!_[:alnum:]]* ]]; then
        _ct_count=${!_ct_name-}
        if (( ! _ct_quoted )); then
            # Word splitting of an unquoted value: blanks around it go.
            _ct_count=${_ct_count#"${_ct_count%%[![:space:]]*}"}
            _ct_count=${_ct_count%"${_ct_count##*[![:space:]]}"}
            [[ -z "$_ct_count" ]] && return 0
        fi
    elif (( _ct_quoted )); then
        return 1
    fi
    [[ -n "$_ct_count" && "$_ct_count" != *[!0-9]* ]] || return 1
    (( 10#$_ct_count >= 1 ))
}

# Whether the script's action now running holds the command text $1 (see
# `_ct_text_has_record`), with that action's text as it was printed.
_ct_action_has_command() {
    _ct_aliases_were_off=${_ct_script_trap_aliasoff[$_ct_script_action_owner]:-0}
    _ct_text_has_record "${_ct_script_trap_text[$_ct_script_action_owner]}" "$1"
}

# Status 0 when $1 is a `break` or `continue` command, possibly after
# `builtin` or `command`, with at most one word after it: its count, as
# written (unexpanded), in `_ct_loop_count` (empty for none).
_ct_is_loop_exit_command() {
    local IFS=' '
    _ct_split_command_prefix "$1"
    case "$_ct_cw_rest" in
        break | break[[:space:]]*) _ct_loop_count=${_ct_cw_rest#break} ;;
        continue | continue[[:space:]]*) _ct_loop_count=${_ct_cw_rest#continue} ;;
        *) return 1 ;;
    esac
    _ct_trim "$_ct_loop_count"
    _ct_loop_count=$_ct_trimmed
    [[ "$_ct_loop_count" != *[[:space:]]* ]]
}
# Whether a loop of the script encloses the ERR or RETURN action that runs
# (empty) or not (see `_ct_compose_trap_action`), and whether the action's
# `break` or `continue` that runs now leaves it.
_ct_loop_msg=x
_ct_action_leaving=0

# Set _ct_reply to $1 quoted for reuse as shell input, the way `trap -p` quotes
# an action: in single quotes, with each `'` written `'\''`. The pattern and
# its replacement are variables because Bash before 4.3 and after it treat
# quotes inside a `${var//pattern/string}` replacement differently.
# See: https://tiswww.case.edu/php/chet/bash/COMPAT (compat42)
_ct_sh_single_quote() {
    local _ct_quote="'" _ct_escaped="'\\''"
    _ct_reply="'${1//$_ct_quote/$_ct_escaped}'"
}

# The trap action to install for condition $1: the recorder's handler, and,
# when the script has an action for it, that action, run only when the
# handler says so (`_ct_run_script_<cond>`).
#
# The action is a string Bash parses each time the trap runs, with the
# script's aliases, and an alias applies to the first word of any command
# in it, reserved words (`case`, `if`, `{`) and function names included: a
# script with `alias case='...'` would otherwise run that alias's body every
# time a recorder's trap runs. So every command word in it is quoted (a
# quoted word is never an alias, and `\_ct_debug_trap` still calls the
# function), and the condition is an arithmetic command, which is not a
# word. With no reserved word, the script's action cannot be inlined in a
# compound command; it is run by `eval` (`_ct_script_eval`), whose
# commands run in the trap's own context, as an inlined action's do:
# `$LINENO`, FUNCNAME and the positional parameters are the interrupted
# function's, and `return`, `break` and `continue` act on it. Bash parses
# the action with the script's aliases then, as it parses a trap action of
# the script's. `eval` numbers its first line one higher than the current
# one on Bash 4.0 to 4.4 and the same on 5.0 and later (`_ct_eval_shift`),
# so the current line is set first to what makes the action's first line
# the line Bash gives a trap action of its own (`_ct_eval_line_<cond>`, set
# by the handler). Before the action, `$?` is set back to the status the
# trap was entered with, by a function call followed by
# `&& \_ct_set_status 0`: a failing command that is not the last of an AND
# list neither runs the ERR trap nor ends a `set -e` shell, and the list
# leaves `$?` at that command's status.
# See: https://www.gnu.org/software/bash/manual/html_node/Aliases.html
#      https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html (-e)
_ct_compose_trap_action() {
    local _ct_sig="$1"
    local _ct_handler="${_ct_recorder_handlers[$_ct_sig]}"
    _ct_reply="$_ct_handler"
    _ct_script_eval[$_ct_sig]=""
    [[ -n "${_ct_script_traps[$_ct_sig]:-}" ]] || return 0
    # What `eval` runs: `$?` set back, then the script's action, on the
    # same line, so that the action's lines are numbered as Bash numbers
    # those of a trap action of the script's (see `_ct_eval_line`).
    local _ct_prologue=""
    # Whether a loop of the script encloses the action, where a `break` or
    # `continue` of the action can leave it (see
    # `_ct_in_script_action_command`): `break` reports "only meaningful in
    # a loop" exactly when there is none, and run in a command substitution
    # it breaks nothing of the action's own shell. Bash sets that for the
    # action from the commands it interrupted, so it runs here, in the
    # action, not in a function of the recorder's.
    if (( ! _ct_trap_action_keeps_command )) && [[ -n "${_ct_script_trap_breaks_out[$_ct_sig]-}" ]]; then
        # shellcheck disable=SC2016 # expanded when the trap runs
        # The action is an ERR or RETURN action (see `_ct_comsub_dangles`).
        _ct_prologue+='_ct_loop_msg=$(\builtin break 2>&1); \_ct_forget_comsub; '
    fi
    _ct_prologue+="\\_ct_set_status \"\$_ct_script_status_${_ct_sig}\" && \\_ct_set_status 0; "
    # After the action, on a line of its own, a command that succeeds, so
    # that `eval` returns 0: its failure would run the ERR action once more
    # than without the recorder, where the trap action's last command
    # failing runs it once (`eval` runs that one too). Not after an action
    # whose last line goes on (a backslash at its end) or that leaves a
    # here-document open (`_ct_script_trap_open`), where the line would be
    # part of the action.
    #
    # An action that does not parse (`_ct_define_text`) Bash reports as it
    # runs it, each time, as for a trap action of the script's, but under
    # `eval`'s name ("eval: line N: syntax error") rather than the trap's
    # ("error trap: line N"). Its `eval` then fails, and is followed by
    # `|| \:`, so that this failure runs no ERR action, as the syntax error
    # of a trap action runs none.
    local _ct_epilog=$'\n\\_ct_set_status 0' _ct_orelse=""
    local _ct_tailbs="${_ct_script_traps[$_ct_sig]##*[!\\]}"
    if (( ${#_ct_tailbs} % 2 )) || (( ${_ct_script_trap_open[$_ct_sig]:-0} )); then
        _ct_epilog=""
    fi
    if _ct_define_text "${_ct_script_traps[$_ct_sig]}" 1; then
        unset -f _ct_canon_0
    else
        _ct_epilog=""
        _ct_orelse=' || \:'
    fi
    _ct_script_eval[$_ct_sig]="${_ct_prologue}${_ct_script_traps[$_ct_sig]}${_ct_epilog}"
    # Where Bash scopes the script's RETURN action, the trap names the
    # action by its number (see `_ct_ret_native`).
    if [[ "$_ct_sig" == RETURN ]] && (( _ct_ret_native )); then
        local _ct_n=${#_ct_ret_native_evals[@]}
        _ct_ret_native_evals[_ct_n]=${_ct_script_eval[RETURN]}
        _ct_ret_native_texts[_ct_n]=${_ct_script_traps[RETURN]}
        _ct_reply="\\_ct_ret_native_trap ${_ct_n}; (( _ct_run_script_RETURN )) && LINENO=\$_ct_eval_line_RETURN && \\builtin eval \"\${_ct_ret_native_evals[${_ct_n}]}\"${_ct_orelse}; \\_ct_script_action_end RETURN"
        return 0
    fi
    _ct_reply="${_ct_handler};(( _ct_run_script_${_ct_sig} )) && LINENO=\$_ct_eval_line_${_ct_sig} && \\builtin eval \"\${_ct_script_eval[${_ct_sig}]}\"${_ct_orelse}; \\_ct_script_action_end ${_ct_sig}${_ct_recorder_finishers[$_ct_sig]-}"
}

# Install the recorder's trap for condition $1, with the script's action
# for it if it has one.
_ct_install_trap() {
    # The script's action as Bash prints it, for telling its commands from
    # the script's (see `_ct_in_script_action_command`); empty when there is
    # none, or it does not parse.
    _ct_script_trap_text[$1]=""
    _ct_script_trap_breaks_out[$1]=""
    _ct_script_trap_breaks_in[$1]=""
    _ct_script_trap_open[$1]=0
    # Where Bash scopes the script's RETURN action (see `_ct_ret_native`),
    # Bash's RETURN trap is ignored or reset when the script's is, rather
    # than set to the handler alone: whether it is set decides what Bash
    # saves as a function is entered and puts back as it returns.
    if [[ "$1" == RETURN ]] && (( _ct_ret_native )) && [[ -z "${_ct_script_traps[RETURN]:-}" ]]; then
        _ct_installed_traps[RETURN]=""
        if [[ -n "${_ct_script_traps[RETURN]+x}" ]]; then
            builtin trap '' RETURN
        else
            builtin trap - RETURN
        fi
        return 0
    fi
    if [[ -n "${_ct_script_traps[$1]:-}" ]]; then
        # The DEBUG trap is set aside while the action is read: Bash would
        # run it before every command of the functions that read it (see
        # `_ct_err_trap`).
        local _ct_debug_aside=0
        if _ct_trap_is_recorders DEBUG; then
            _ct_debug_aside=1
            builtin trap - DEBUG
        fi
        # The action's own lines that hold a `break` or `continue` outside
        # a loop of the action (one that leaves the action itself when a
        # loop of the script encloses it), and those that hold one inside
        # (see `_ct_in_script_action_command`), as offsets from its first
        # line, each between spaces; and whether its text ends inside a
        # construct (see `_ct_compose_trap_action`).
        local -a _ct_src_lines=() _ct_ss_first=() _ct_ss_last=() _ct_ss_text=() _ct_bk_line=() _ct_bk_inloop=()
        local _ct_rest=${_ct_script_traps[$1]} _ct_k
        while :; do
            _ct_src_lines+=("${_ct_rest%%$'\n'*}")
            [[ "$_ct_rest" == *$'\n'* ]] || break
            _ct_rest=${_ct_rest#*$'\n'}
        done
        _ct_find_subshells 0 "${#_ct_src_lines[@]}"
        _ct_script_trap_open[$1]=$_ct_lex_open
        for (( _ct_k = 0; _ct_k < ${#_ct_bk_line[@]}; _ct_k++ )); do
            if (( _ct_bk_inloop[_ct_k] )); then
                _ct_script_trap_breaks_in[$1]+=" ${_ct_bk_line[_ct_k]} "
            else
                _ct_script_trap_breaks_out[$1]+=" ${_ct_bk_line[_ct_k]} "
            fi
        done
        if [[ "$1" == ERR || "$1" == RETURN ]] && _ct_canonical_text "${_ct_script_traps[$1]}"; then
            _ct_script_trap_text[$1]=$_ct_reply
            _ct_script_trap_aliasoff[$1]=$_ct_aliases_were_off
        fi
        (( _ct_debug_aside )) && builtin trap -- "${_ct_installed_traps[DEBUG]}" DEBUG
    fi
    _ct_compose_trap_action "$1"
    _ct_installed_traps[$1]="$_ct_reply"
    builtin trap -- "$_ct_reply" "$1"
    # That may have been the first `trap` command of a subshell, which
    # drops the others (see `_ct_subshell_trap_reset`). The shadow `trap`
    # sees to a command of the script's as a whole.
    if (( ! _ct_trap_command_running )) && _ct_subshell_traps_dropped "$1"; then
        _ct_restore_dropped_traps "$1"
    fi
    if [[ "$1" == ERR ]]; then
        # The action the trap now runs, which runs in this shell even where
        # the parent's was hidden (see "The script's own `errtrace`").
        _ct_err_composed=${_ct_script_traps[ERR]-}
        _ct_err_hidden=0
    fi
}

# Set _ct_reply to the action Bash has for condition $1 and return 0, or return
# 1 when it has none. Bash shows a parent's traps in a command
# substitution, the DEBUG, ERR and RETURN traps because they are inherited
# here (`functrace`, `errtrace`).
_ct_trap_action_of() {
    local _ct_line
    _ct_line=$(\builtin trap -p "$1")
    # Also run by the ERR handler and in the script's trap actions (see
    # `_ct_comsub_dangles`).
    _ct_forget_comsub
    [[ -n "$_ct_line" ]] || return 1
    # `trap -p` prints `trap -- 'action' NAME`, quoted for reuse as input.
    local -a _ct_words
    eval "_ct_words=($_ct_line)"
    _ct_reply="${_ct_words[2]}"
}

# Whether Bash's trap for condition $1 is the one the recorder installed.
_ct_trap_is_recorders() {
    _ct_trap_action_of "$1" && [[ "$_ct_reply" == "${_ct_installed_traps[$1]-}" ]]
}

# Set _ct_reply to the name of condition $1 when it is one the recorder keeps
# for itself (DEBUG, ERR, RETURN or EXIT, any case, as Bash accepts them, or
# EXIT's number 0, which Bash accepts with leading zeros and surrounding
# blanks) and return 0; return 1 for any other. Whether EXIT is the
# recorder's depends on the shell it is set in (see the `trap` function).
_ct_virtual_condition() {
    local _ct_upper="${1^^}"
    case "$_ct_upper" in
        DEBUG | ERR | RETURN | EXIT) _ct_reply="$_ct_upper"; return 0 ;;
    esac
    local _ct_digits
    _ct_trim "$1"
    _ct_digits=${_ct_trimmed#[+-]}
    if [[ -n "$_ct_digits" && "$_ct_digits" != *[!0]* ]]; then
        _ct_reply=EXIT
        return 0
    fi
    return 1
}

# Print what `trap -p` ($2 = -p) or `trap -P` ($2 = -P) prints for
# condition $1, one the recorder keeps: the script's own action. Should the
# recorder's trap have been replaced behind its back, what Bash really has.
_ct_print_script_trap() {
    # Where Bash scopes the script's RETURN action, the action is the one
    # `_ct_ret_native_sync` read: Bash's RETURN trap is not seen in here.
    if [[ "$1" != RETURN ]] || (( ! _ct_ret_native )); then
        if ! _ct_trap_is_recorders "$1"; then
            # shellcheck disable=SC2064 # $2 is the -p or -P option, not an action
            builtin trap "$2" "$1"
            return
        fi
    fi
    [[ -n "${_ct_script_traps[$1]+x}" ]] || return 0
    if [[ "$2" == -P ]]; then
        printf '%s\n' "${_ct_script_traps[$1]}"
    else
        _ct_sh_single_quote "${_ct_script_traps[$1]}"
        printf 'trap -- %s %s\n' "$_ct_reply" "$1"
    fi
}

# `trap` and `trap -p` with no condition: every trap, as Bash prints them,
# with the recorder's replaced by the script's own. Bash lists EXIT first
# and DEBUG, ERR and RETURN last, after the signals, so the recorder's
# lines are cut from the two ends; the script's are printed in their place.
_ct_print_all_traps() {
    local _ct_all _ct_line
    _ct_all=$(\builtin trap -p)
    if _ct_trap_is_recorders EXIT; then
        _ct_line=$(\builtin trap -p EXIT)
        _ct_all="${_ct_all#"$_ct_line"}"
        _ct_all="${_ct_all#$'\n'}"
        _ct_print_script_trap EXIT -p
    fi
    _ct_line=$(\builtin trap -p DEBUG ERR RETURN)
    # The script's `trap` can run in its own trap actions (see
    # `_ct_comsub_dangles`).
    _ct_forget_comsub
    if [[ -n "$_ct_line" && "$_ct_all" == *"$_ct_line" ]]; then
        _ct_all="${_ct_all%"$_ct_line"}"
        _ct_all="${_ct_all%$'\n'}"
    fi
    [[ -n "$_ct_all" ]] && printf '%s\n' "$_ct_all"
    local _ct_sig
    for _ct_sig in DEBUG ERR RETURN; do
        _ct_print_script_trap "$_ct_sig" -p
    done
    return 0
}

# Print $1, the error messages of a builtin the recorder ran for a command
# of the script, on standard error as the builtin prints them for the
# script's own command: the location prefix ("<file>: line <n>: ") naming
# this file is replaced by $2, the script's file and line in that form.
_ct_print_builtin_messages() {
    local _ct_here="${BASH_SOURCE[0]}: line " _ct_message _ct_rest _ct_num
    while IFS= read -r _ct_message; do
        # The prefix, a line number, `: ` and the message itself.
        if [[ "$_ct_message" == "$_ct_here"* ]]; then
            _ct_rest=${_ct_message#"$_ct_here"}
            _ct_num=${_ct_rest%%[!0-9]*}
            if [[ -n "$_ct_num" && "${_ct_rest:${#_ct_num}}" == ": "* ]]; then
                _ct_message="${2}${_ct_rest:${#_ct_num}+2}"
            fi
        fi
        printf '%s\n' "$_ct_message" >&2
    done <<< "$1"
}

# Run the `trap` builtin with "$@" for the script's `trap` (called from it
# directly). When it fails, its message is printed as the builtin prints it
# for a command of the script, naming the script's file and line, not this
# file's: the builtin runs again in a subshell to capture the message (it
# has no effect there).
_ct_builtin_trap() {
    # shellcheck disable=SC2064 # the script's own `trap` arguments
    builtin trap "$@" 2>/dev/null && return 0
    local _ct_rc=$? _ct_messages
    # shellcheck disable=SC2064 # the same arguments, for the message
    _ct_messages=$(\builtin trap "$@" 2>&1 >/dev/null)
    # See `_ct_comsub_dangles`.
    _ct_forget_comsub
    _ct_print_builtin_messages "$_ct_messages" "${BASH_SOURCE[2]}: line ${BASH_LINENO[1]}: "
    return "$_ct_rc"
}

# Whether the options among "$@" (before `--` or the first operand) include
# both `p` and `P`, which the builtin refuses.
_ct_has_both_listing_options() {
    local _ct_arg _ct_opts=""
    for _ct_arg in "$@"; do
        case "$_ct_arg" in
            --) break ;;
            -?*) _ct_opts+="${_ct_arg#-}" ;;
            *) break ;;
        esac
    done
    [[ "$_ct_opts" == *p* && "$_ct_opts" == *P* ]]
}

# The script's view of the `trap` builtin; see "Traps set by the script".
# It takes the builtin's arguments and returns its status: options `-p`
# and `-P` list, `--` ends the options, a lone condition or `-` resets, an
# empty action ignores. Anything it does not handle itself (`-l`, an
# unknown option, a usage error) goes to the builtin as it was given, so
# that the script sees the builtin's own messages.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html#index-trap
trap() {
    local -a _ct_args=("$@")
    local _ct_list=0 _ct_popt=-p _ct_opt
    while (( $# > 0 )); do
        case "$1" in
            --) shift; break ;;
            -) break ;;
            -?*)
                _ct_opt="${1#-}"
                while [[ -n "$_ct_opt" ]]; do
                    case "${_ct_opt:0:1}" in
                        p) _ct_list=1 ;;
                        P)
                            # `-P` is Bash 5.3's; older ones refuse it.
                            (( _ct_trap_has_print_only )) || { _ct_builtin_trap "${_ct_args[@]}" || return; return 0; }
                            _ct_list=1; _ct_popt=-P
                            ;;
                        *) _ct_builtin_trap "${_ct_args[@]}" || return; return 0 ;;
                    esac
                    _ct_opt="${_ct_opt:1}"
                done
                shift
                ;;
            *) break ;;
        esac
    done

    # `-p` and `-P` together: the builtin's usage error.
    if _ct_has_both_listing_options "${_ct_args[@]}"; then
        _ct_builtin_trap "${_ct_args[@]}" || return
        return 0
    fi

    # Listing.
    if (( _ct_list || $# == 0 )); then
        if (( _ct_ret_native )); then
            # Here the RETURN trap is the script's (see
            # `_ct_ret_native_sync`). Without a scratch directory the
            # action last set or run is listed.
            local _ct_native_out="$_ct_scratch_dir/return.$BASHPID"
            if { \builtin trap -p RETURN >| "$_ct_native_out"; } 2>/dev/null; then
                _ct_ret_native_sync "$_ct_native_out"
            fi
        fi
        if (( $# == 0 )); then
            if [[ "$_ct_popt" == -P ]]; then
                _ct_builtin_trap "${_ct_args[@]}" || return
                return 0
            fi
            _ct_print_all_traps
            return
        fi
        local _ct_rc=0 _ct_spec
        for _ct_spec in "$@"; do
            if _ct_virtual_condition "$_ct_spec"; then
                _ct_print_script_trap "$_ct_reply" "$_ct_popt" || _ct_rc=$?
            else
                _ct_builtin_trap "$_ct_popt" "$_ct_spec" || _ct_rc=$?
            fi
        done
        return "$_ct_rc"
    fi

    # Setting, resetting or ignoring. `trap NAME` alone resets NAME when it
    # names a condition (not in POSIX mode, where this function is not
    # called anyway).
    local _ct_action _ct_mode
    local -a _ct_specs
    if (( $# == 1 )) && { _ct_virtual_condition "$1" || builtin trap -p "$1" >/dev/null 2>&1; }; then
        _ct_mode=reset
        _ct_specs=("$1")
    elif [[ "$1" == - ]]; then
        _ct_mode=reset
        _ct_specs=("${@:2}")
    else
        _ct_mode=assign
        _ct_action="$1"
        _ct_specs=("${@:2}")
    fi
    if (( ${#_ct_specs[@]} == 0 )); then
        _ct_builtin_trap "${_ct_args[@]}" || return
        return 0
    fi

    local -a _ct_mine=() _ct_others=()
    local _ct_spec
    for _ct_spec in "${_ct_specs[@]}"; do
        if _ct_virtual_condition "$_ct_spec"; then
            if [[ "$_ct_reply" != EXIT ]] || (( BASHPID == _ct_recorder_pid )); then
                _ct_mine+=("$_ct_reply")
                continue
            fi
            # A subshell's EXIT goes to the builtin; note whose it is.
            _ct_exit_trap_pid=$BASHPID
        fi
        _ct_others+=("$_ct_spec")
    done

    # The builtin handles the others, and reports the invalid ones; the
    # conditions the recorder keeps are set even then, as the builtin sets
    # the valid conditions of a list with an invalid one.
    local _ct_rc=0
    # This command may be the first `trap` command of a subshell, which
    # drops every trap the subshell inherited; that is seen to once the
    # command is done (`_ct_mirror_trap_reset`), not by `_ct_install_trap`.
    local _ct_trap_command_running=1
    if (( ${#_ct_others[@]} > 0 )); then
        if [[ "$_ct_mode" == reset ]]; then
            _ct_builtin_trap - "${_ct_others[@]}" || _ct_rc=$?
        else
            _ct_builtin_trap -- "$_ct_action" "${_ct_others[@]}" || _ct_rc=$?
        fi
    fi
    for _ct_spec in ${_ct_mine[@]+"${_ct_mine[@]}"}; do
        # The RETURN trap belongs to the frame that sets it, at this
        # function's caller's depth as the handlers count it (see "Where
        # the script's RETURN action runs"), unless Bash scopes it
        # (`_ct_ret_native`).
        if [[ "$_ct_spec" == RETURN ]] && (( ! _ct_ret_native )); then
            _ct_ret_note_setting "${#FUNCNAME[@]}" "$_ct_mode" "${_ct_action-}"
        fi
        if [[ "$_ct_mode" == reset ]]; then
            unset "_ct_script_traps[$_ct_spec]"
        else
            _ct_script_traps[$_ct_spec]="$_ct_action"
        fi
        _ct_install_trap "$_ct_spec"
    done
    if _ct_subshell_traps_dropped; then
        _ct_mirror_trap_reset "${#FUNCNAME[@]}" ${_ct_mine[@]+"${_ct_mine[@]}"}
    fi
    return "$_ct_rc"
}

# Defense in depth: the shadow `trap` cannot see `builtin trap`, `command
# trap`, or `trap` in POSIX mode, and a trap of the recorder's replaced that
# way stops the events it produces (every step, after DEBUG; every error,
# after ERR; every function return, after RETURN). Checked once, when the
# recording ends, against what the recorder installed last.
#
# A recording known to be partial must not look complete, so the
# replacement is reported in both places it can be seen: on standard error,
# for whoever runs the recorder, and in the trace, as an `Error` event (the
# one kind of event the trace writer already has for "something went
# wrong"), for whoever reads it later. The event's status is 0: no command
# of the script failed. Ending the recording without its EXIT event would
# also make the writer warn, but would lose the script's exit code, and
# changing the wire protocol for this would make the recorders and the
# writer move together; neither is warranted.
_ct_report_replaced_traps() {
    local _ct_sig _ct_replaced=""
    for _ct_sig in DEBUG ERR RETURN; do
        _ct_trap_is_recorders "$_ct_sig" || _ct_replaced+="${_ct_replaced:+, }$_ct_sig"
    done
    [[ -n "$_ct_replaced" ]] || return 0
    local _ct_message="the script replaced the recorder's ${_ct_replaced} trap without going through \`trap\` (\`builtin trap\`, \`command trap\` or POSIX mode); events recorded through it are missing after that point"
    printf 'codetracer-bash-recorder: warning: %s\n' "$_ct_message" >&2
    local _ct_qv
    _ct_inline_quote "$_ct_message"
    printf 'ERROR cmd=%s status=0\n' "$_ct_qv" >&"$_ct_events_fd"
}

_ct_install_trap DEBUG
_ct_install_trap RETURN
_ct_install_trap ERR
_ct_install_trap EXIT

# The last command of `BASH_ENV`. On Bash 4.0 the DEBUG trap of the
# script's first command, and the ERR trap of a failing `( ... )` that is
# that first command, still name this command. The DEBUG trap recognises
# it as the recorder's own (see `_ct_load_command`).
# shellcheck disable=SC2016 # the unexpanded command text is the point
_ct_load_command=': _ct_recorder_ready'

# The loader variables must not reach the script. The caller's `BASH_ENV`
# is put back: a direct run still has it in the environment after reading
# the file.
if [[ -n "${_CT_BASH_RECORDER_ORIG_BASH_ENV:-}" ]]; then
    BASH_ENV=$_CT_BASH_RECORDER_ORIG_BASH_ENV
else
    unset BASH_ENV
fi
unset _CT_BASH_RECORDER_AS_SCRIPT _CT_BASH_RECORDER_TARGET _CT_BASH_RECORDER_ORIG_BASH_ENV

# Fall off the end of `BASH_ENV`. Bash then runs the target as this
# shell's main script. The EXIT trap writes the EXIT event when the
# script ends.
: _ct_recorder_ready
