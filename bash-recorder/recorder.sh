#!/usr/bin/env bash
# ct-bash-recorder: Records a Bash script execution via trap-based instrumentation.
# FD 3 must be open and connected to ct-shell-trace-writer's stdin. The
# recorder moves that channel to a free descriptor of 10 or above before the
# script runs (see `_ct_events_fd` below).

set -o functrace    # DEBUG trap inherited by functions
set -o errtrace     # ERR trap inherited by functions
shopt -s extdebug   # Required for DEBUG trap in functions + RETURN trap

# The path of this file, by which the traps tell the recorder's own commands
# from the script's. `$0` cannot serve: it is set to the script's path below.
_ct_recorder_file=${BASH_SOURCE[0]}

_ct_target_script="$1"
shift  # remaining args are the script's arguments

if [[ -z "$_ct_target_script" ]]; then
    echo "Usage: recorder.sh <script.sh> [args...]" >&2
    exit 1
fi

# Resolve absolute path (already done when Bash 4 re-entered the recorder
# below, and done again it could come out different, e.g. under CDPATH).
if [[ -z "${_ct_reentered_with_argv0:-}" ]]; then
    _ct_target_script="$(cd "$(dirname "$_ct_target_script")" && pwd)/$(basename "$_ct_target_script")"
fi

# Give the script its own `$0`.
#
# The script is sourced into this shell, where `$0` is this file. A script
# that runs its entry point only when executed
# (`[[ "${BASH_SOURCE[0]}" == "$0" ]] && main "$@"`) would then do nothing,
# and one that finds files beside itself (`$(dirname "$0")`) would look
# beside the recorder. Spec `Recording-Backends/Shell-Recorder.md`,
# "Interactive Preservation": the script behaves as when run directly.
# `$0` is set to the absolute path the script is sourced by, so that it
# equals `${BASH_SOURCE[0]}` in the script's top level, as in a direct run
# (`bash ./x.sh` gives both as `./x.sh`; here both are absolute).
#
# Bash 5.0 and later set `$0` by assignment to `BASH_ARGV0`, done just
# before the script is sourced (at the end of this file). Bash 4 has no
# such variable, and the only way to choose `$0` there is the name argument
# of `bash -c <string> <name>`, so the recorder re-enters itself once, as a
# file sourced by `bash -c` with the script's path as that name, before it
# does anything else (FD 3 is inherited unchanged). The script sees the
# same stack depth either way: the recorder's bottom frame is then `source`
# instead of `main`, and the traps count frames, not names. The marker
# variable is a shell variable, not exported, and exists before the
# variable baseline is taken, so it is never recorded as the script's.
# `BASH_EXECUTION_STRING`, which only a `-c` shell has, is removed, as a
# direct run has none.
# See: https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html#index-BASH_005fARGV0
# See: https://www.gnu.org/software/bash/manual/html_node/Invoking-Bash.html (-c)
if (( BASH_VERSINFO[0] < 5 )); then
    if [[ -z "${_ct_reentered_with_argv0:-}" ]]; then
        # shellcheck disable=SC2016 # expanded by the re-entered shell
        exec "$BASH" -c '_ct_reentered_with_argv0=1; source "$1" "$0" "${@:2}"' \
            "$_ct_target_script" "$_ct_recorder_file" "$@"
    fi
    unset BASH_EXECUTION_STRING
fi

# Move the event channel off FD 3 before the script runs.
#
# The script is sourced into this shell, so it shares our descriptors. FD 3
# is one scripts take for themselves (`exec 3>&1` keeps a handle on the
# original standard output; `exec 3>&-` closes it), and every event written
# to `>&3` would then go wherever the script pointed it -- onto the user's
# terminal, or nowhere -- and the trace would end at that line. Spec
# `Recording-Backends/Shell-Recorder.md`, "Interactive Preservation": the
# trace channel is invisible to the script and the user.
#
# The channel is duplicated onto the lowest free descriptor of 10 or above
# and FD 3 is closed, leaving the script the descriptors a script normally
# uses (0-9) and the state it would have without the recorder. A script can
# still redirect or close a descriptor of 10 or above by number; that is
# the residual risk the spec names. Bash's `exec {var}>&3`, which picks the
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
# it. Under `ulimit -n 12`, with 10 and 11 taken, that is FD 12. Spec
# `CLI/recorders/shell.md`, "Rules": the recording fails rather than letting
# the script run unrecorded. Bash's own diagnostic ("3: Bad file
# descriptor") names the source, not the descriptor it could not open, so
# it is replaced by one that does.
# See: https://www.gnu.org/software/bash/manual/html_node/Bourne-Shell-Builtins.html (exec)
if ! eval "exec $_ct_events_fd>&3 3>&-" 2>/dev/null; then
    echo "recorder.sh: cannot move the event stream from FD 3 to FD $_ct_events_fd (open-files limit: $(ulimit -n)); the script was not run" >&2
    exit 1
fi

# A private directory for the variable snapshots the DEBUG trap takes (see
# `_ct_capture_variables`).
#
# The launcher makes it, removes it when the recording is over, and names it
# in `_CT_BASH_RECORDER_SCRATCH_DIR`: the recorder cannot clean up reliably
# itself, since a script that `exec`s another program ends this shell
# without running the EXIT trap. The variable is unset here, after the Bash 4
# re-entry above has passed it on and before the variable baseline below,
# so the script and its children never see it.
#
# Run without the launcher (as the tests that read the raw event stream
# do), the recorder makes the directory itself and removes it when the
# EXIT event is written (`_ct_remove_scratch_dir`); only an `exec` of the
# script leaves that one behind. `rm` is resolved now, while `PATH` is
# still the caller's: the script may change it.
#
# A directory that cannot be made or used stops the recorder before START,
# as the failures above do: without it, every step would be recorded
# without its variables.
# See: https://www.gnu.org/software/coreutils/manual/html_node/mktemp-invocation.html
_ct_scratch_dir="${_CT_BASH_RECORDER_SCRATCH_DIR:-}"
unset _CT_BASH_RECORDER_SCRATCH_DIR
_ct_owns_scratch_dir=0
if [[ -z "$_ct_scratch_dir" ]]; then
    if ! _ct_scratch_dir=$(mktemp -d "${TMPDIR:-/tmp}/ct-bash-recorder.XXXXXX"); then
        _ct_scratch_dir=""
    fi
    _ct_owns_scratch_dir=1
fi
if [[ -z "$_ct_scratch_dir" || ! -d "$_ct_scratch_dir" || ! -w "$_ct_scratch_dir" ]]; then
    echo "recorder.sh: no usable temporary directory (${_ct_scratch_dir:-mktemp -d in ${TMPDIR:-/tmp} failed}); the script was not run" >&2
    exit 1
fi
# A relative `TMPDIR` gives a relative name, which would stop resolving
# once the script changes directory.
[[ "$_ct_scratch_dir" == /* ]] || _ct_scratch_dir="$PWD/$_ct_scratch_dir"
_ct_rm=$(type -P rm) || _ct_rm="rm"

# Remove the scratch directory when the recorder made it. Called once the
# recording has ended, by the recorder's own shell only: a subshell still
# running (a background job) finds the directory gone and records no more
# variables, which `_ct_capture_variables` tolerates.
_ct_remove_scratch_dir() {
    (( _ct_owns_scratch_dir )) || return 0
    "$_ct_rm" -rf -- "$_ct_scratch_dir" 2>/dev/null
    return 0
}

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
# event carries the result (spec `Recording-Backends/Shell-Recorder.md`, "Wire
# Protocol (FD 3)"; codetracer-pm issue
# `2026-11-15-shell-recorders-record-a-relatively-sourced-file-by-its-relative-path-and-may-not-copy-it`).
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
_ct_absolute_path() {
    local _ct_rest="$1" _ct_comp="" _ct_out="" _ct_joined
    if [[ "$_ct_rest" != /* ]]; then
        if [[ -z "${PWD:-}" ]]; then
            _ct_ap="$_ct_rest"
            return 0
        fi
        _ct_rest="$PWD/$_ct_rest"
    fi
    _ct_joined="$_ct_rest"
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
    _ct_ap="${_ct_out:-/}"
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
    if [[ "$1" != /* && "$2" != source ]]; then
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
        _ct_np="$(cygpath -m -l -- "$1")" || {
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

# Flag: set to 1 inside the RETURN trap so the DEBUG trap skips processing
_ct_in_return_trap=0

# ---------------------------------------------------------------------------
# Open frames
# ---------------------------------------------------------------------------
# One entry per frame the recorder wrote a CALL for and has not yet written
# the RETURN for, innermost last: its FUNCNAME depth as the DEBUG trap counts
# it, its name, and its kind, `f` for a function and `s` for a sourced file
# (bash puts a `source` frame on FUNCNAME for `source` and `.`).
#
# Every RETURN the recorder writes pops one entry, so the event stream holds
# exactly one RETURN per CALL. A subshell (`( ... )`, `$( ... )`) inherits a
# copy of the arrays; the frames it opens are closed in the subshell, by
# the RETURN trap or, when it calls `exit`, by `_ct_close_subshell_frames`.
# See: https://www.gnu.org/software/bash/manual/html_node/Command-Execution-Environment.html
_ct_frame_depths=()
_ct_frame_names=()
_ct_frame_kinds=()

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
_ct_probe=$(builtin trap ':' DEBUG; builtin trap ':; printf %s "$BASH_COMMAND"' ERR; false; :)
if [[ "$_ct_probe" == false ]]; then
    _ct_trap_action_keeps_command=1
else
    _ct_trap_action_keeps_command=0
fi
unset _ct_probe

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
# about ten thousand times a step of a loop of arithmetic (spec
# `Recording-Backends/Shell-Recorder.md`, "Performance Overhead"). So a step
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
                eval "exec $_ct_fd>>\"\$_ct_vars_file\"" 2>/dev/null || break
                _ct_w=$_ct_fd
            else
                if eval "exec $_ct_fd<\"\$_ct_vars_file\"" 2>/dev/null; then
                    _ct_vars_wfd=$_ct_w
                    _ct_vars_rfd=$_ct_fd
                else
                    eval "exec $_ct_w>&-" 2>/dev/null
                fi
                break
            fi
        fi
        _ct_fd=$(( _ct_fd + 1 ))
    done
    if (( _ct_vars_rfd < 0 && _ct_w >= 0 )); then
        eval "exec $_ct_w>&-" 2>/dev/null
    fi
    [[ -r "$_ct_vars_file" ]]
}

# Empty this shell's variables file, and reopen the read descriptor at its
# start. Only with the two descriptors open.
_ct_vars_rotate() {
    _ct_vars_writes=0
    { : >| "$_ct_vars_file"; } 2>/dev/null || :
    eval "exec $_ct_vars_rfd<\"\$_ct_vars_file\"" 2>/dev/null || _ct_vars_pid=-1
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

# A line that starts a declaration: the flags, the name, the `=` if a
# value follows, and how the value starts: a `"` with the character after
# it, if any (none: the line may end with the opening quote), or the `'(` of
# an array in the wrapper. One match per line gives everything
# `_ct_parse_declarations` needs to know before the end of the line.
_ct_decl_re='^declare +([-[:alpha:]]+) +([_[:alpha:]][_[:alnum:]]*)(=("(.)?|'"'"'\()?)?'

# Status 0 when $1, a line of `declare -p` that ends with `\"`, ends a value
# in double quotes there: when an even number of backslashes comes before
# its last `"` (see `_ct_parse_declarations`). Called only for such a line,
# which is rare; it runs no regular expression, so the caller's
# BASH_REMATCH is kept.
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
# as before. The usual line takes one match of `_ct_decl_re` and, in the
# multi-line mode, one suffix match for where it ends; only a line that
# ends with `\"` calls `_ct_decl_closing_quote`. Never a scan of the line:
# a scan by pattern substitution (`${text//[!\"]/}`) takes Bash 4.0 more
# than a minute for a value of 20 kB.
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
    local _ct_flags _ct_varname _ct_type_flag _ct_value _ct_decl_open=0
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
        [[ "$_ct_decl_line" =~ $_ct_decl_re ]] || continue
        if (( _ct_decl_multiline )); then
            # Does the declaration go on over the following lines? The usual
            # line, a value in double quotes that it closes, takes one match.
            case "${BASH_REMATCH[4]}" in
                \"?)
                    [[ "$_ct_decl_line" == *[!\\]\" ]] ||
                        { [[ "$_ct_decl_line" == *\" ]] && _ct_decl_closing_quote "$_ct_decl_line"; } ||
                        _ct_decl_open=1
                    ;;
                \")
                    # The line may end with the opening quote, so that the
                    # value starts with a newline. (`.` in `_ct_decl_re`
                    # matches no byte that is not a character of the locale,
                    # so the comparison tells this from a value that starts
                    # with one.)
                    if [[ "$_ct_decl_line" == "${BASH_REMATCH[0]}" ]]; then
                        _ct_decl_open=1
                    else
                        [[ "$_ct_decl_line" == *[!\\]\" ]] ||
                            { [[ "$_ct_decl_line" == *\" ]] && _ct_decl_closing_quote "$_ct_decl_line"; } ||
                            _ct_decl_open=1
                    fi
                    ;;
                \'\()
                    [[ "$_ct_decl_line" == *\)\' ]] || _ct_decl_open=2
                    ;;
            esac
        fi
        # Nothing below runs a regular expression until the next line, so
        # BASH_REMATCH still holds this line's match where it is read.
        _ct_varname="${BASH_REMATCH[2]}"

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

        # Determine type flag from declare flags
        _ct_flags="${BASH_REMATCH[1]}"

        # A variable of the script without a value, which no name listing
        # shows, or a nameref (see "Variable capture").
        if [[ "$_ct_mode" == full ]] && [[ -z "${BASH_REMATCH[3]}" || "$_ct_flags" == *n* ]]; then
            _ct_declared_names["$_ct_varname"]=1
        elif [[ "$_ct_mode" == declared ]]; then
            if [[ -z "${BASH_REMATCH[3]}" || "$_ct_flags" == *n* ]]; then
                _ct_declared_names["$_ct_varname"]=1
            else
                unset "_ct_declared_names[$_ct_varname]"
            fi
            continue
        fi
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
        if [[ -n "${BASH_REMATCH[3]}" && "$_ct_flags" == *[aAn]* ]]; then
            _ct_value="${_ct_decl_line:${#BASH_REMATCH[0]}-${#BASH_REMATCH[4]}}"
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
# Also add BASH_REMATCH itself to baseline since the regex above created/modified it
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

# Commands whose text the DEBUG trap remembers, and the parts read back.
# Kept in variables because `[[ =~ ]]` treats a quoted right-hand side as a
# literal string (bash 3.2 and later).
# See: https://www.gnu.org/software/bash/manual/html_node/Conditional-Constructs.html
_ct_return_re='^return([[:space:]]+(.*))?$'
_ct_exit_re='^((builtin|command)[[:space:]]+)?exit([[:space:]]|$)'
_ct_source_re='^((builtin|command)[[:space:]]+)?(source|\.)[[:space:]]'
_ct_int_re='^[[:space:]]*(-?)([0-9]+)[[:space:]]*$'

# Set `$?` to $1 for the next command.
_ct_set_status() {
    return "$1"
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
    if [[ "$_ct_et" =~ $_ct_int_re ]]; then
        _ct_evaluated_status=$(( 10#${BASH_REMATCH[2]} ))
        if [[ -n "${BASH_REMATCH[1]}" ]]; then
            _ct_evaluated_status=$(( -_ct_evaluated_status ))
        fi
        _ct_evaluated_status=$(( _ct_evaluated_status & 255 ))
        return 0
    fi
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
    _ct_ev=$(_ct_set_status "$_ct_es"; eval "printf '%s' $_ct_et" 2>/dev/null) || return 1
    if [[ "$_ct_ev" =~ $_ct_int_re ]]; then
        _ct_evaluated_status=$(( 10#${BASH_REMATCH[2]} ))
        if [[ -n "${BASH_REMATCH[1]}" ]]; then
            _ct_evaluated_status=$(( -_ct_evaluated_status ))
        fi
        _ct_evaluated_status=$(( _ct_evaluated_status & 255 ))
        return 0
    fi
    return 1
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
    if [[ "$2" =~ $_ct_return_re ]] || [[ "$2" =~ $_ct_source_re ]]; then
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
       [[ "$_ct_cmd_text" =~ $_ct_return_re ]]; then
        local _ct_arg="${BASH_REMATCH[2]}"
        if [[ -n "$_ct_arg" ]] && _ct_eval_status "$_ct_arg" "$_ct_frame_status_result" ${1+"$@"}; then
            _ct_frame_status_result=$_ct_evaluated_status
        fi
    fi
}

# Open a frame: depth $1, name $2, kind $3 (`f` or `s`).
_ct_push_frame() {
    _ct_frame_depths+=("$1")
    _ct_frame_names+=("$2")
    _ct_frame_kinds+=("$3")
}

# Close the innermost open frame with status $1.
_ct_pop_frame() {
    local _ct_last=$(( ${#_ct_frame_depths[@]} - 1 ))
    unset "_ct_frame_depths[$_ct_last]" "_ct_frame_names[$_ct_last]" "_ct_frame_kinds[$_ct_last]"
    _ct_deferred_pop=-1
    printf 'RETURN status=%d\n' "$1" >&"$_ct_events_fd"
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
    builtin trap -- "_ct_subshell_exit_trap \"\$?\" && :${_ct_chain}" EXIT
}

# DEBUG trap handler — fires before each simple command
_ct_debug_trap() {
    # Capture $? immediately — before any command can clobber it. It is the
    # status given to a frame this trap finds gone without its RETURN trap
    # having closed it (see "Open frames"), and the `$?` the script's own
    # DEBUG action sees (see "Traps set by the script").
    local _ct_status=$?

    # The script's DEBUG action runs only for a command this trap records;
    # every early return below leaves it off.
    _ct_run_script_DEBUG=0
    _ct_in_script_debug=0

    # A subshell that is exiting runs no more script commands.
    (( _ct_subshell_exiting )) && return 0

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
            ;;
    esac

    [[ "$_ct_file" == "" ]] && return 0

    # A command of one of the script's own ERR or RETURN actions: Bash runs
    # the DEBUG trap before each of them. They are not script commands to
    # record (nor to hand to the script's DEBUG action: see
    # `_ct_begin_script_action`).
    _ct_in_script_action_command "$_ct_depth" && return 0

    # The command this DEBUG trap runs for. A leftover of the recorder's
    # last trap action means a trap action is starting, with no script
    # command run since (see `_ct_leftover_command`).
    local _ct_command="$BASH_COMMAND" _ct_action_start=0
    if [[ "$_ct_command" == "$_ct_leftover_command" ]]; then
        _ct_command=$_ct_debug_command
        _ct_action_start=1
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
    [[ "$_ct_command" == "$_ct_load_command" ]] && return 0

    # The command a trap action that runs next was triggered by, for the
    # handlers (see `_ct_trap_action_keeps_command`). Taken before the
    # filters below, which may skip the DEBUG trap that comes before an ERR
    # action. Not the recorder's script-load command, which the filter
    # above leaves for a trap action whose triggering command is unknown:
    # one after a failing `( ... )` on Bash 4.0, which runs no DEBUG trap
    # for it in this shell nor sets BASH_COMMAND to it.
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
    # See: https://tiswww.case.edu/php/chet/bash/CHANGES (bash-4.0-release b,
    #      bash-4.1-alpha p)
    if (( _ct_line == 1 )) && [[ -n "${_ct_depth_step_line[_ct_depth]+x}" ]] &&
       (( _ct_depth_step_line[_ct_depth] != 1 )) &&
       [[ "$_ct_file" == "${_ct_depth_step_file[_ct_depth]}" ]]; then
        if (( _ct_action_start )); then
            # Only when a call returned into this depth just before is the
            # step last recorded here the command that failed. Otherwise it
            # is not known (on Bash 4.0 a failing `( ... )` gets no DEBUG
            # trap in this shell and leaves BASH_COMMAND as it was), and the
            # trap is not recorded.
            (( _ct_returned_into == _ct_depth )) || return 0
            _ct_line=${_ct_depth_step_line[_ct_depth]}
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
        if [[ -z "${_ct_emitted_paths[$_ct_ap]+x}" ]]; then
            _ct_emitted_paths["$_ct_ap"]=1
            printf 'PATH file=%s\n' "$_ct_qv" >&"$_ct_events_fd"
        fi
    fi
    local _ct_file_q="${_ct_registered_paths[$_ct_file]}"

    # The first DEBUG trap of a subshell: the frames already open belong to
    # the parent, which closes them; this subshell closes those it opens.
    if (( BASHPID != _ct_frames_pid )); then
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
        if (( BASHPID != _ct_recorder_pid )) && [[ "$_ct_command" =~ $_ct_exit_re ]]; then
            _ct_begin_subshell_exit
        fi
    fi

    # Detect function call: depth increased compared to previous trap invocation
    # FUNCNAME[0] is _ct_debug_trap, FUNCNAME[1] is the function we're inside
    if (( _ct_depth > _ct_prev_depth )); then
        local _ct_func_name="${FUNCNAME[1]}"

        # Structural frames that are always present in FUNCNAME but are NOT
        # user-visible function calls:
        #   FUNCNAME[N-1] = main   — the recorder's own top-level frame
        #   FUNCNAME[N-2] = source — the recorder's synthetic script-load
        #                            wrapper (`source "$_ct_target_script"`)
        #   FUNCNAME[0]   = _ct_debug_trap — this DEBUG-trap frame itself
        # A genuine user-visible function entry therefore only exists once
        # FUNCNAME contains at least one frame *between* the trap frame and
        # the script-load `source` frame, i.e. _ct_depth >= 4.
        #
        # This mirrors the zsh recorder's guard (`_ct_depth >= 2`), which
        # excludes the script-load transition (zsh depth 0 -> 1) so that
        # only real user-frame entries (zsh depth >= 2) are counted. In bash
        # the same three non-user frames (main, script-load source, trap)
        # shift the equivalent threshold to 4. We deliberately use this
        # stack-depth invariant rather than a `!= "source"` name check: a
        # user is free to define a function literally named `source`, and
        # such a call would (correctly) appear at _ct_depth >= 4 and be
        # counted, while the synthetic script-load wrapper at _ct_depth == 3
        # is suppressed regardless of its name.
        local _ct_is_user_call=0
        if (( _ct_depth >= 4 )); then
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

        # The synthetic script-load `source` wrapper (_ct_depth == 3) is
        # registered in the function table above but must NOT surface as a
        # counted CALL — nor stage its ARG events (the wrapper carries the
        # script's own $1..$N, which would otherwise be misattributed to a
        # phantom call).  Only emit ARG + CALL for genuine user-visible
        # function entries.  This matches the zsh recorder, whose
        # `_ct_depth >= 2` guard likewise suppresses the script-load call
        # while keeping later user-function calls.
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
            if [[ "$_ct_func_name" == source ]]; then
                _ct_push_frame "$_ct_depth" "$_ct_func_name" s
            else
                _ct_push_frame "$_ct_depth" "$_ct_func_name" f
            fi
        fi
    fi

    _ct_prev_depth=$_ct_depth

    # Detect output commands from the command text
    local _ct_cmd="$_ct_command"
    if [[ "$_ct_cmd" == echo\ * ]] || [[ "$_ct_cmd" == printf\ * ]] || [[ "$_ct_cmd" == print\ * ]]; then
        # Extract the content (approximate — just use the full command)
        _ct_inline_quote "$_ct_cmd"
        printf 'WRITE content=%s\n' "$_ct_qv" >&"$_ct_events_fd"
    fi

    # Emit step event
    printf 'STEP file=%s line=%d\n' "$_ct_file_q" "$_ct_line" >&"$_ct_events_fd"
    _ct_depth_step_file[_ct_depth]=$_ct_file
    _ct_depth_step_line[_ct_depth]=$_ct_line
    _ct_depth_step_cmd[_ct_depth]=$_ct_command
    _ct_returned_into=-1

    # The script's `exit`, in the recorder's own shell: the next DEBUG trap
    # here is the one before the EXIT action (see `_ct_exit_pending`). Not
    # for a function the script named `exit`, which a plain `exit` calls.
    if (( BASHPID == _ct_recorder_pid )) && [[ "$_ct_command" =~ $_ct_exit_re ]] &&
       { [[ -n "${BASH_REMATCH[1]}" ]] || ! declare -F exit >/dev/null; }; then
        _ct_exit_pending=1
        _ct_exit_pending_cmd=$_ct_command
    fi

    # Capture variables at this step
    _ct_capture_variables

    # A command the script's own DEBUG action runs for too. It runs after
    # this function returns, as the rest of the trap action, with `$?` set
    # back to `_ct_status` (see `_ct_compose_trap_action`).
    if [[ -n "${_ct_script_traps[DEBUG]:-}" ]]; then
        _ct_run_script_DEBUG=1
        _ct_script_status_DEBUG=$_ct_status
        _ct_in_script_debug=1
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
    local _ct_trapped_cmd
    _ct_trapped_command
    local _ct_cmd="$_ct_trapped_cmd"
    local _ct_file="${BASH_SOURCE[1]-}"
    _ct_run_script_ERR=0

    # Skip errors from recorder internals
    [[ "$_ct_file" == "$_ct_recorder_file" ]] && return 0
    [[ -z "$_ct_file" ]] && return 0

    # From here on the failing command is the script's, so the script's own
    # ERR action runs, after this function returns, as the rest of the trap
    # action, with `$?` set back to the failing status.
    local _ct_has_script_action=0
    if [[ -n "${_ct_script_traps[ERR]:-}" ]]; then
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

    local _ct_qv
    _ct_inline_quote "$_ct_cmd"
    printf 'ERROR cmd=%s status=%d\n' "$_ct_qv" "$_ct_status" >&"$_ct_events_fd"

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
        _ct_begin_script_action ERR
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
    # The script's RETURN action runs only for a return this function
    # accepts below; every early return leaves it off.
    _ct_run_script_RETURN=0
    # A recorder function returned (the recorder's own script-load `source`
    # also ends here, with the recorder as the file).
    [[ "${BASH_SOURCE[1]-}" == "$_ct_recorder_file" ]] && return "$_ct_trap_done"
    (( _ct_exit_emitted )) && return "$_ct_trap_done"

    # A `return` run by the script's ERR action (`trap '...; return 1' ERR`)
    # ends the action together with the function the error happened in; this
    # is that function returning. Its RETURN is recorded as any other.
    if (( _ct_in_script_action && BASHPID == _ct_script_action_pid &&
          ${#FUNCNAME[@]} <= _ct_script_action_depth )) &&
       [[ "$_ct_script_action_owner" == ERR ]]; then
        _ct_end_script_action
    fi

    # The script's RETURN action runs for every return of a script function
    # or sourced file, recorded or not, with `$?` set back to `_ct_status`.
    local _ct_has_script_action=0
    if [[ -n "${_ct_script_traps[RETURN]:-}" ]]; then
        _ct_has_script_action=1
    fi
    _ct_script_status_RETURN=$_ct_status

    # A function called by one of the script's own trap actions returning, a
    # function returning in a subshell that is exiting: not recorded.
    if (( _ct_in_script_action || _ct_in_script_debug || _ct_subshell_exiting )); then
        _ct_run_script_RETURN=$_ct_has_script_action
        return "$_ct_trap_done"
    fi
    (( _ct_in_return_trap )) && return "$_ct_trap_done"
    _ct_in_return_trap=1

    local _ct_depth=${#FUNCNAME[@]}
    local _ct_n=${#_ct_frame_depths[@]}
    local _ct_top_depth=-1 _ct_top_kind="" _ct_top_name=""
    if (( _ct_n > 0 )); then
        _ct_top_depth=${_ct_frame_depths[_ct_n - 1]}
        _ct_top_kind=${_ct_frame_kinds[_ct_n - 1]}
        _ct_top_name=${_ct_frame_names[_ct_n - 1]}
    fi

    if [[ "$_ct_top_kind" == s ]] && (( _ct_top_depth == _ct_depth + 1 )); then
        _ct_frame_status "$_ct_top_depth" s "$_ct_status" ${1+"$@"}
        _ct_pop_frame "$_ct_frame_status_result"
        _ct_prev_depth=$_ct_depth
        _ct_returned_into=$_ct_depth
    elif (( _ct_cmd_depth == _ct_depth && _ct_cmd_hits >= 2 )) &&
         [[ "$_ct_cmd_text" =~ $_ct_source_re ]]; then
        _ct_prev_depth=$_ct_depth
        _ct_returned_into=$_ct_depth
    elif [[ "$_ct_top_kind" == f && "$_ct_top_name" == "${FUNCNAME[1]}" ]] &&
         (( _ct_top_depth == _ct_depth )); then
        _ct_frame_status "$_ct_depth" f "$_ct_status" ${1+"$@"}
        _ct_pop_frame "$_ct_frame_status_result"
        _ct_prev_depth=$(( _ct_depth - 1 ))
        _ct_returned_into=$_ct_prev_depth
    fi

    # The remembered command belonged to the frame that just ended.
    _ct_cmd_depth=-1
    _ct_cmd_text=""
    _ct_cmd_hits=0
    _ct_deferred_pop=-1
    _ct_in_return_trap=0

    if (( _ct_has_script_action )); then
        _ct_run_script_RETURN=1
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

    # Before the traps are removed: a trap of the recorder's that the script
    # replaced behind its back leaves a partial recording, which is said here.
    _ct_report_replaced_traps

    # `builtin` bypasses the shadow `trap` below, which would keep them.
    builtin trap - DEBUG
    builtin trap - RETURN
    builtin trap - ERR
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
    _ct_remove_scratch_dir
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
    builtin trap "if (( \$? == $1 )); then builtin trap - DEBUG; fi" DEBUG
    _ct_set_status "$1" && :
    :
    builtin trap - DEBUG
}

# The recorder's EXIT trap handler, for exit status $1 (`$?` on entry to
# the trap: the argument of `exit`, or the status of the last command).
# The script's own EXIT action, chained after this in the EXIT trap (see
# "Traps set by the script"), runs with `$?` set back to $1.
_ct_exit_trap() {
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
    builtin trap '_ct_exit_action_failed "$?"' ERR
    _ct_define_exit_function
}

# The ERR trap of the script's EXIT action (see `_ct_exit_trap`): a command
# of the action failed with status $1, and `set -e` ends the shell with it.
# An action that turned `set -e` off goes on, with the status `exit`
# without an argument uses put back to the one the EXIT trap was entered
# with, which entering this trap replaced (see `_ct_restore_trap_status`).
_ct_exit_action_failed() {
    if [[ $- == *e* ]]; then
        _ct_emit_exit "$1"
    else
        _ct_restore_trap_status "$_ct_script_status_EXIT"
    fi
    return 0
}

# Define the `exit` function of the script's EXIT action (see
# `_ct_exit_trap`). It is defined only once the action is about to run,
# since anywhere else a function named `exit` would be recorded as a call.
# A function of that name the script defined itself is left in place (see
# "Signal Handler Conflicts" in the spec).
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
        _ct_probe=$(_ct_set_status "$_ct_status" && :; builtin exit "$@" 2>&1; printf '\n_ct_exit_refused%d' "$?") && :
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
# produces (spec "Limitations", "Signal Handler Conflicts"). So the recorder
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
# - The script's actions run under the recorder's `functrace`, `errtrace`
#   and `extdebug`, so they are inherited by functions and subshells as if
#   the script had run `set -E -T` itself.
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

# The recorder's handler for each condition it traps, and the full action it
# installed last (handler plus the script's action), for comparing with what
# Bash has at exit.
# shellcheck disable=SC2016 # the actions are expanded when the traps run
declare -A _ct_recorder_handlers=(
    [DEBUG]='_ct_debug_trap'
    # "$@" hands the returning function's positional parameters to the
    # handler, for a `return` whose argument refers to them. It is spelled
    # ${1+"$@"} because bash before 4.4 reports an empty "$@" as an unbound
    # variable under `set -u`, which would end a script that uses `set -u` at
    # its first return (bash 4.0 prints "$@: unbound variable"; 4.4 and later
    # expand it to nothing).
    # See: https://tiswww.case.edu/php/chet/bash/CHANGES (bash-4.4, nounset)
    [RETURN]='_ct_return_trap ${1+"$@"}'
    [ERR]='_ct_err_trap'
    # `$?` in an EXIT trap is the status the shell is exiting with: the
    # argument of `exit`, or the status of the last command when omitted.
    [EXIT]='_ct_exit_trap "$?"'
)
declare -A _ct_installed_traps=()

# What the recorder runs after the script's action for a condition, when
# the action runs off its end. For EXIT, the EXIT event, with the status
# the shell then exits with: the one the trap was entered with (see
# `_ct_emit_exit`).
# shellcheck disable=SC2016 # expanded when the trap runs
declare -A _ct_recorder_finishers=(
    [EXIT]=$'\n_ct_emit_exit "$_ct_script_status_EXIT"'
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
# shell it runs in.
_ct_in_script_action=0
_ct_script_action_owner=""
_ct_script_action_depth=-1
_ct_script_action_cmd=""
_ct_script_action_pid=0

# Set while the script's DEBUG action runs. Bash runs no DEBUG or RETURN
# trap inside a DEBUG action, but it runs the ERR trap.
_ct_in_script_debug=0

# Start the script's action for condition $1: what runs until it ends is not
# recorded. A nested action (ERR inside a RETURN action) leaves the outer
# one in charge.
_ct_begin_script_action() {
    (( _ct_in_script_action )) && return 0
    _ct_in_script_action=1
    _ct_script_action_owner="$1"
    # The caller's depth: this function's own frame is not counted.
    _ct_script_action_depth=$(( ${#FUNCNAME[@]} - 1 ))
    local _ct_trapped_cmd
    _ct_trapped_command
    _ct_script_action_cmd="$_ct_trapped_cmd"
    _ct_script_action_pid=$BASHPID
}

_ct_end_script_action() {
    _ct_in_script_action=0
    _ct_script_action_owner=""
    _ct_script_action_depth=-1
    _ct_script_action_cmd=""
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
    return "$_ct_trap_done"
}

# Whether the DEBUG trap that calls this, at FUNCNAME depth $1, runs for a
# command of the script's ERR or RETURN action (status 0) rather than for a
# script command (1).
#
# The action's own commands run at the depth its handler ran at, and the
# functions it calls deeper. A command shallower than that runs after the
# frame the action ran in has returned, so the action is over: a RETURN
# action that ended without reaching `_ct_script_action_end`.
#
# Where BASH_COMMAND stays the command that triggered the action for the
# whole action (`_ct_trap_action_keeps_command`), a different BASH_COMMAND
# in the action's own shell also means the action ended without reaching
# `_ct_script_action_end` (a `break` or `continue` in it): the flag is
# stale, and the command is the script's. On a Bash where BASH_COMMAND
# follows the action's commands, a different one is expected inside the
# action and says nothing; there an ERR action left by `break` or
# `continue` is taken to last until its frame returns, and the script's
# commands until then are not recorded.
#
# A subshell the action started keeps the flag, and its commands are the
# action's.
# See: https://www.gnu.org/software/bash/manual/html_node/Bash-Variables.html#index-BASH_005fCOMMAND
_ct_in_script_action_command() {
    (( _ct_in_script_action )) || return 1
    (( BASHPID == _ct_script_action_pid )) || return 0
    if (( $1 < _ct_script_action_depth )); then
        _ct_end_script_action
        return 1
    fi
    [[ "$BASH_COMMAND" == "$_ct_script_action_cmd" ]] && return 0
    if (( _ct_trap_action_keeps_command )); then
        _ct_end_script_action
        return 1
    fi
    return 0
}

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
# The script's action starts on the handler's line, so that `$LINENO` in its
# first line is what Bash gives a trap action of its own. Before it, `$?` is
# set back to the status the trap was entered with, by a function call
# followed by `&& :`: a failing command that is not the last of an AND list
# neither runs the ERR trap nor ends a `set -e` shell, and the list leaves
# `$?` at that command's status.
# See: https://www.gnu.org/software/bash/manual/html_node/The-Set-Builtin.html (-e)
#
# An action that does not parse would make the whole trap action fail to
# parse when it runs, the recorder's handler with it. Such an action is run
# through `eval` instead, which reports the same syntax error, each time,
# without taking the handler down.
_ct_compose_trap_action() {
    local _ct_sig="$1"
    local _ct_handler="${_ct_recorder_handlers[$_ct_sig]}"
    _ct_reply="$_ct_handler"
    [[ -n "${_ct_script_traps[$_ct_sig]:-}" ]] || return 0
    local _ct_prologue="case \$_ct_run_script_${_ct_sig} in 1) _ct_set_status \"\$_ct_script_status_${_ct_sig}\" && :;"
    local _ct_epilogue=$'\n;; esac\n'"_ct_script_action_end ${_ct_sig}${_ct_recorder_finishers[$_ct_sig]-}"
    local _ct_composed="${_ct_handler}; ${_ct_prologue} ${_ct_script_traps[$_ct_sig]}${_ct_epilogue}"
    if ( builtin eval "_ct_parse_probe() { ${_ct_composed}"$'\n}' ) >/dev/null 2>&1; then
        _ct_reply="$_ct_composed"
    else
        _ct_reply="${_ct_handler}; ${_ct_prologue} builtin eval \"\${_ct_script_traps[${_ct_sig}]}\"${_ct_epilogue}"
    fi
}

# Install the recorder's trap for condition $1, with the script's action
# for it if it has one.
_ct_install_trap() {
    _ct_compose_trap_action "$1"
    _ct_installed_traps[$1]="$_ct_reply"
    builtin trap -- "$_ct_reply" "$1"
}

# Set _ct_reply to the action Bash has for condition $1 and return 0, or return
# 1 when it has none. Bash shows a parent's traps in a command
# substitution, the DEBUG, ERR and RETURN traps because they are inherited
# here (`functrace`, `errtrace`).
_ct_trap_action_of() {
    local _ct_line
    _ct_line=$(builtin trap -p "$1")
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
    local _ct_zero_re='^[[:space:]]*[+-]?0+[[:space:]]*$'
    if [[ "$1" =~ $_ct_zero_re ]]; then
        _ct_reply=EXIT
        return 0
    fi
    return 1
}

# Print what `trap -p` ($2 = -p) or `trap -P` ($2 = -P) prints for
# condition $1, one the recorder keeps: the script's own action. Should the
# recorder's trap have been replaced behind its back, what Bash really has.
_ct_print_script_trap() {
    if ! _ct_trap_is_recorders "$1"; then
        # shellcheck disable=SC2064 # $2 is the -p or -P option, not an action
        builtin trap "$2" "$1"
        return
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
    _ct_all=$(builtin trap -p)
    if _ct_trap_is_recorders EXIT; then
        _ct_line=$(builtin trap -p EXIT)
        _ct_all="${_ct_all#"$_ct_line"}"
        _ct_all="${_ct_all#$'\n'}"
        _ct_print_script_trap EXIT -p
    fi
    _ct_line=$(builtin trap -p DEBUG ERR RETURN)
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
    local _ct_here="${BASH_SOURCE[0]}: line " _ct_message
    local _ct_rest_re='^[0-9]+: (.*)$'
    while IFS= read -r _ct_message; do
        if [[ "$_ct_message" == "$_ct_here"* ]] &&
           [[ "${_ct_message#"$_ct_here"}" =~ $_ct_rest_re ]]; then
            _ct_message="${2}${BASH_REMATCH[1]}"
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
    _ct_messages=$(builtin trap "$@" 2>&1 >/dev/null)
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
    if (( ${#_ct_others[@]} > 0 )); then
        if [[ "$_ct_mode" == reset ]]; then
            _ct_builtin_trap - "${_ct_others[@]}" || _ct_rc=$?
        else
            _ct_builtin_trap -- "$_ct_action" "${_ct_others[@]}" || _ct_rc=$?
        fi
    fi
    for _ct_spec in ${_ct_mine[@]+"${_ct_mine[@]}"}; do
        if [[ "$_ct_mode" == reset ]]; then
            unset "_ct_script_traps[$_ct_spec]"
        else
            _ct_script_traps[$_ct_spec]="$_ct_action"
        fi
        _ct_install_trap "$_ct_spec"
    done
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

# The script's `$0` (see "Give the script its own `$0`" at the top). Set
# before the traps, so the assignment is not a step of the recording.
if (( BASH_VERSINFO[0] >= 5 )); then
    BASH_ARGV0=$_ct_target_script
fi

_ct_install_trap DEBUG
_ct_install_trap RETURN
_ct_install_trap ERR
_ct_install_trap EXIT

# Execute the target script by sourcing it so traps apply
# Set positional parameters for the script
set -- "$@"
# `_ct_load_command` must be the exact text of the `source` command below:
# the DEBUG trap compares BASH_COMMAND against it to recognise trap actions.
# shellcheck disable=SC2016 # the unexpanded command text is the point
_ct_load_command='source "$_ct_target_script"'
source "$_ct_target_script"
_ct_exit_code=$?

# The script ran off its end. The recorder's EXIT trap, run by the `exit`
# below, writes the EXIT event, after the script's EXIT action if it has
# one (see `_ct_emit_exit`). A script that replaced that trap where the
# shadow `trap` cannot see it gets its event here instead.
#
# Recording stops first, as the EXIT trap would stop it: the `exit` below
# is the recorder's, not a command of the script, and Bash 4.4 would run
# the DEBUG trap for the EXIT trap's action with a call stack in which,
# under the script's `set -u`, the trap fails on an unset `BASH_SOURCE`
# element and ends the shell before the event is written.
_ct_trap_is_recorders EXIT || _ct_emit_exit "$_ct_exit_code"
_ct_stop_recording

exit "$_ct_exit_code"
