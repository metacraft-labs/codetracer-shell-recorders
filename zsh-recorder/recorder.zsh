#!/usr/bin/env zsh
# ct-zsh-recorder: Records a Zsh script execution via trap-based instrumentation.
# FD 3 must be open and connected to ct-shell-trace-writer's stdin. The
# recorder moves that channel to a free descriptor of 10 or above before the
# script runs (see `_ct_events_fd` below).

setopt DEBUG_BEFORE_CMD    # DEBUG trap fires BEFORE each command

# Two builtins the trap listing needs (see `_ct_trap_listing_open`): only
# those features of their modules, so that no parameter of theirs appears
# among the script's variables. Without them, the listing falls back.
zmodload -F zsh/system b:sysopen 2>/dev/null
zmodload -F zsh/files b:zf_rm 2>/dev/null
# The DEBUG trap reads $functions (zsh/parameter), which zsh creates the
# first time it is used: create it now, before the variable baseline below,
# so that it is not reported as a variable of the script.
: ${+functions}

_ct_target_script="$1"
shift  # remaining args are the script's arguments

if [[ -z "$_ct_target_script" ]]; then
    echo "Usage: recorder.zsh <script.zsh> [args...]" >&2
    exit 1
fi

# Resolve to an absolute path without resolving symlinks: join a relative
# path to the logical $PWD (`:a` alone would use the physical working
# directory), then let `:a` fold `.`/`..`. This must match launcher.zsh,
# which passes the same path to the trace writer as `--program`; keeping
# symlinks matches the bash recorder's logical `cd && pwd` as well.
[[ "$_ct_target_script" == /* ]] || _ct_target_script="$PWD/$_ct_target_script"
_ct_target_script="${_ct_target_script:a}"

# Move the event channel off FD 3 before the script runs.
#
# The script is sourced into this shell, so it shares our descriptors. FD 3
# is one scripts take for themselves (`exec 3>&1` keeps a handle on the
# original standard output; `exec 3>&-` closes it), and every event written
# to `>&3` would then go wherever the script pointed it -- onto the user's
# terminal, or nowhere -- and the trace would end at that line. The trace
# channel must stay invisible to the script and the user.
#
# `{var}>&3` has zsh open the lowest free descriptor of 10 or above and
# store its number in the variable; FD 3 is then closed, leaving the script
# the descriptors a script normally uses (0-9). A script can still redirect
# or close a descriptor of 10 or above by number; that is the residual risk
# the recorder accepts. The variable carries the `_ct_` prefix, so the variable
# capture skips it like the recorder's other state.
# See: https://zsh.sourceforge.io/Doc/Release/Redirection.html (Opening file descriptors in variables)
#
# The move is checked: a non-interactive zsh does not exit when a
# redirection on `exec` fails, it returns non-zero and carries on, so the
# script would run with no event channel and the writer would get an empty
# stream. The recording must fail instead of letting the script run
# unrecorded. It fails when FD 3 is not open (the recorder was not started
# by launcher.zsh), and when no descriptor of 10 or above is free under the
# open-files limit; codetracer-zsh-recorder refuses such a limit before zsh
# starts, so the second is left to a recorder started otherwise. zsh's own
# diagnostic, printed just before ours, says which
# ("3: bad file descriptor", "3: too many open files").
#
# No separate probe of FD 3 comes first, because one (`{ : >&3 } 2>/dev/null`)
# needs free descriptors of 10 or above itself, to save FD 1 and FD 2 in, and
# would report FD 3 closed whenever those are missing. For the same reason the
# message is written with `print -u2`, which writes to FD 2 directly, and not
# with `echo ... >&2`.
# See: https://zsh.sourceforge.io/Doc/Release/Shell-Builtin-Commands.html#index-exec
typeset -i _ct_events_fd
if ! exec {_ct_events_fd}>&3 3>&-; then
    print -u2 -r -- "recorder.zsh: cannot move the event stream from FD 3 to a descriptor of 10 or above (FD 3 is not open, or no descriptor of 10 or above is free under the open-files limit); the script was not run. Run the recorder through codetracer-zsh-recorder."
    exit 1
fi

# Quote a value for the wire protocol: sets `_ct_qv` to the quoted form of
# $1. Avoids subshell $() which interacts badly with the DEBUG trap.
#
# The writer ends an unquoted value at the first whitespace and reads a
# double-quoted value with `\"`, `\\` and `\n` escapes (`parse_key_values` in
# crates/ct-shell-trace-writer/src/wire_protocol.rs). Every free-form value
# an event carries goes through here: variable and argument values, command
# texts, and every path and function name, which may hold a space, a tab, a
# `"` or a `\` like any other string (zsh accepts any function name, and
# names a sourced file's frame after its path). A newline, which would end
# the event line, is written as the two characters `\n` inside the quotes;
# `\` is escaped first, so a backslash followed by `n` in the value arrives
# as `\\n` and is not read as a newline.
#
# A path or a function name, which every STEP and CALL repeats, is quoted
# once, when it is registered, and read back from `_ct_registered_paths` /
# `_ct_registered_funcs`. A glob rather than `=~`, which the script's
# RE_MATCH_PCRE would change. Kept the same as `_ct_inline_quote` in
# recorder.sh.
_ct_inline_quote() {
    _ct_qv="$1"
    if [[ "$_ct_qv" == *[[:space:]\"\\]* ]]; then
        _ct_qv="${_ct_qv//\\/\\\\}"
        _ct_qv="${_ct_qv//\"/\\\"}"
        _ct_qv="${_ct_qv//$'\n'/\\n}"
        _ct_qv="\"$_ct_qv\""
    fi
}

# Make a source file's path absolute: sets `_ct_ap`.
#
# zsh reports a sourced file in funcsourcetrace by the path it was opened
# by: `./helpers.zsh` for `source ./helpers.zsh`, `../bin/h.zsh` for
# `source h.zsh` found through a `path` entry `../bin`. Such a path names
# the file only in the working directory the script had at that moment,
# and the trace writer copies sources after the script has ended, from its
# own directory. So the DEBUG trap calls this for a file the first time it
# sees it, while `$PWD` is still the directory the path is relative to,
# and every event carries the result.
#
# The same form as the main script's above: joined to the logical `$PWD`,
# then normalised lexically by `:a`, which drops empty and `.` components
# and lets `..` remove the component before it. `:a` leaves a `..` above
# `/` as a leading `//` (`/a/../../x` becomes `//x`), which a second `:a`
# folds, so the result matches the bash recorder's `_ct_absolute_path`.
# See: https://zsh.sourceforge.io/Doc/Release/Expansion.html#Modifiers
#
# The system resolves a `..` that follows a symlinked directory from the
# link's target instead, so there the folded path names another file than
# the one zsh opened, or none (`${0:h}/../lib/x.zsh` for a script in a
# symlinked `bin`). When the joined path names an existing file that the
# folded one is not (`-ef`), the joined path is kept as it is, as the bash
# recorder does.
_ct_absolute_path() {
    local _ct_joined="$1"
    [[ "$_ct_joined" == /* ]] || _ct_joined="${PWD-}/$_ct_joined"
    _ct_ap="${${_ct_joined:a}:a}"
    if [[ -e "$_ct_joined" && ! "$_ct_ap" -ef "$_ct_joined" ]]; then
        _ct_ap="$_ct_joined"
    fi
}
# Declared here, global, so that setting it in the DEBUG trap, which runs in
# the scope of whatever function the script is in, creates no global there
# (and draws no warning under WARN_CREATE_GLOBAL).
_ct_ap=""

# The trace writer is a native executable. On Windows this recorder runs
# under an MSYS2 or Cygwin zsh, whose paths (`/c/...`, `/tmp/...`) only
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
        (( ${+commands[cygpath]} )) && _ct_use_cygpath=1
        ;;
esac

# Sets _ct_np to the writer's form of the path in $1. Like _ct_inline_quote
# it returns through a variable, so no subshell is spawned off Windows.
_ct_native_path() {
    _ct_np="$1"
    if (( _ct_use_cygpath )); then
        _ct_np="$(cygpath -m -l -- "$1")" || {
            echo "ct-zsh-recorder: cygpath could not convert '$1'" >&2
            _ct_np="$1"
        }
    fi
}

_ct_native_path "$_ct_target_script"
_ct_target_script_native="$_ct_np"

# Emit START event
#
# The write is checked for the same reason as the move above: a failed
# `printf` (the event file's filesystem is full, say) does not stop zsh, and
# the script would run with no START, so unrecorded. Stopping here also keeps
# the launcher's reading of an empty event file true: the recorder stopped
# before the script ran (launcher.zsh, after the trace writer).
_ct_inline_quote "$_ct_target_script_native"
_ct_target_script_q=$_ct_qv
_ct_inline_quote "$ZSH_VERSION"
if ! printf 'START program=%s shell=zsh shell_version=%s\n' "$_ct_target_script_q" "$_ct_qv" >&$_ct_events_fd; then
    print -u2 -r -- "recorder.zsh: cannot write the START event to FD $_ct_events_fd; the script was not run"
    exit 1
fi

# Register the main script path
printf 'PATH file=%s\n' "$_ct_target_script_q" >&$_ct_events_fd

# The source files already registered, by the path funcsourcetrace
# reports, each mapped to the quoted writer form (see `_ct_native_path`) of
# its absolute path for the PATH, FUNC and STEP events (see
# `_ct_absolute_path`). Keyed by the reported string because that is all a
# later step offers: a function keeps the funcsourcetrace entry it was
# defined with, and a step in it after another `cd` must map to the path
# fixed when the file was first seen. The same key makes one limit
# inherent: two different files reported by the same relative string from
# different directories cannot be told apart, and both are recorded as the
# first one.
typeset -A _ct_registered_paths
_ct_registered_paths[$_ct_target_script]=$_ct_target_script_q

# The absolute paths a PATH event has registered: two reported strings for
# one file (`./h.zsh`, and `h.zsh` after a `cd`) register it once.
typeset -A _ct_emitted_paths
_ct_emitted_paths[$_ct_target_script]=1

# The functions already registered, each mapped to its quoted name for the
# FUNC and CALL events
typeset -A _ct_registered_funcs

# Previous funcstack depth, or the caller's depth after a function's EXIT
# trap closed its frame. A DEBUG trap deeper than this is the first command
# of a new frame: a CALL.
# When we source the target script, funcstack will have the script as depth 1.
# At top-level (before source), depth is 0.
_ct_prev_depth=0

# ---------------------------------------------------------------------------
# Open frames
# ---------------------------------------------------------------------------
# One entry per frame the recorder wrote a CALL for and has not yet written
# the RETURN for, innermost last: its funcstack depth, and its kind, `f` for
# a function and `s` for a sourced file. Every RETURN pops one entry, so the
# event stream holds exactly one RETURN per CALL.
#
# Zsh has no RETURN trap. A function's frame is closed by an EXIT trap the
# DEBUG trap sets inside the function when it writes the CALL: "If sig is 0
# or EXIT and the trap statement is executed inside the body of a function,
# then the command arg is executed after the function completes", with `$?`
# the function's return status, in the function's own shell, subshell or
# not. So a function called in `$(...)` or used as a condition is closed
# with its own status. A sourced file's frame, and a function whose EXIT trap
# the script replaced, is closed by the first DEBUG trap shallower than it.
# See: https://zsh.sourceforge.io/Doc/Release/Shell-Builtin-Commands.html#index-trap
#      https://zsh.sourceforge.io/Doc/Release/Functions.html#Trap-Functions
typeset -a _ct_frame_depths _ct_frame_kinds

# A function's EXIT trap also runs when `exit` unwinds the function, with `$?`
# not yet the exit status. When the DEBUG trap saw an `exit` in the command
# it ran (`_ct_exit_suspect`), the trap's RETURN is held here, as
# "<frame position>:<status>", until it is known whether the shell exits:
# the next DEBUG or ZERR trap writes the held RETURNs (the shell went on),
# and the zshexit hook decides for an exit. `_ct_exit_suspect_size` is the
# number of frames open when the `exit` was seen: frames at or below that
# position are the ones `exit` unwinds. `_ct_exit_suspect_fn` is the
# position of the innermost function frame among them, or 0: only an `exit`
# made inside a function is left pending while the functions return, while
# one made at the top level of the script or of a sourced file ends the
# shell at once (see `_ct_hooks_first_only`).
#
# The DEBUG trap runs once for a whole list, so `f && exit 4` at the top
# level is seen before `f` runs, and the `exit` after `f` returns is not
# seen again: what the trap saw last is the last command of `f`. When that
# command is not an `exit` alone (`[[ -z $x ]] || exit 3` may not run its
# `exit`) and a command still running outside every function names `exit`
# too, the `exit` may have been made there, and `_ct_exit_suspect_fn` is 0:
# the hooks then run as after any other `exit`, as they did before this
# was told apart. `_ct_exit_mentions` holds, for each level of open frames
# from the top level down, 1 when the command the trap saw last at that
# level names `exit`, else 0; `_ct_exit_first_fn` is a scratch variable of
# the trap.
typeset -a _ct_held_returns
_ct_exit_suspect=0
_ct_exit_suspect_size=0
_ct_exit_suspect_fn=0
typeset -a _ct_exit_mentions
_ct_exit_first_fn=0

# While `exit` is pending, zsh ends the list of a function's EXIT trap as
# soon as a shell function the list calls returns: it sets `retflag` there,
# or exits the shell at once when no function is left to unwind (the end of
# `doshfunc`, Src/exec.c). The recorder's part of such a trap must then call
# no function before the script's action, or the action never runs. Whether
# an `exit` is pending cannot be told from the trap (the `exit` may be run
# by `$cmd`, or seen before an `always` block ran), but the trap is then
# entered with `$?` 0, the status of the `exit` builtin (`bin_break`,
# Src/builtin.c). So the EXIT trap composed with a script action
# (`_ct_fn_exit_composed_prefix`), entered with `$?` 0, notes without a
# call "<status> <caller depth>" here, and its frame is closed after the
# action (`_ct_run_deferred_fn_returns`). If the action does not get there
# (it returned, or `exit` is pending and it called a function), the frame
# is closed by the next recorder code that runs, in the order the traps
# ran: the EXIT trap of the next function that returns, the DEBUG or ZERR
# trap, or the exit of the shell or of a subshell. `_ct_fn_exit_status` is
# the `$?` that trap was entered with.
# See: https://github.com/zsh-users/zsh/blob/zsh-5.9/Src/exec.c (doshfunc)
#      https://github.com/zsh-users/zsh/blob/zsh-5.9/Src/builtin.c (bin_break)
typeset -a _ct_deferred_fn_returns
_ct_fn_exit_status=0

# An `exit` among the commands of a list: at its start or after `;`, `&`,
# `|`, `(`, `{`, `then`, `else` or `do`, optionally spelled `builtin exit`
# or `command exit`. Zsh runs the DEBUG trap once for a whole list
# (`[[ $x ]] || exit 3`), so ZSH_DEBUG_CMD is the list.
_ct_exit_re='(^|[;&|({]|then|else|do)[[:space:]]*((builtin|command)[[:space:]]+)?exit([[:space:];)}]|$)'

# Whether the command $1 may run `exit`: it matches `_ct_exit_re` once its
# quoted strings are removed (`echo "done; exit"` runs no `exit`). Returns 0
# when it may.
_ct_mentions_exit() {
    setopt localoptions extendedglob
    local _ct_text="$1"
    _ct_text="${_ct_text//\'[^\']#\'/}"
    _ct_text="${_ct_text//\"[^\"]#\"/}"
    [[ "$_ct_text" =~ $_ct_exit_re ]]
}

# Whether the command $1, as ZSH_DEBUG_CMD holds it, is an `exit` alone
# (`exit`, `exit 3`), which runs its `exit` once it runs: not a list, a
# pipeline or a background job, whose `;`, `&` or `|` may end it before its
# `exit`. Returns 0 when it is.
_ct_is_plain_exit() {
    [[ "$1" == exit || "$1" == "exit "* ]] && [[ "$1" != *[\;\&\|]* ]]
}

# Whether the command $1, as ZSH_DEBUG_CMD holds it, is an output command
# (`echo`, `printf` or `print`) that writes to standard output as far as its
# text shows: no `|`, `;` or `&` in it (ZSH_DEBUG_CMD is a whole pipeline or
# list, see `_ct_exit_re`), and none of the redirections that send its output
# elsewhere (`>>`, `>&`, `>/`, ` >`, `1>`, `2>`). Options that do (`print -u`,
# `print -s`, `print -z`, `print -v`, `printf -v`) are not looked at. Returns
# 0 when it is.
#
# The step's WRITE event is that text, unexpanded (the DEBUG action). The
# recorder never runs the command to see what it prints, because running it
# again does twice whatever else it does (a function named `echo` or `print`,
# `print -u` to a descriptor the script opened), and expands its words again,
# in a subshell, where `$ZSH_SUBSHELL` and `$sysparams[pid]` are not what the
# script printed. A pattern test starts no process.
# See: https://zsh.sourceforge.io/Doc/Release/Shell-Builtin-Commands.html (print)
_ct_prints_to_stdout() {
    [[ "$1" == echo\ * || "$1" == printf\ * || "$1" == print\ * ]] || return 1
    [[ "$1" != *'|'* && "$1" != *';'* && "$1" != *'&'* && "$1" != *'>>'* &&
       "$1" != *'>&'* && "$1" != *'>/'* && "$1" != *' >'* && "$1" != *'1>'* &&
       "$1" != *'2>'* ]]
}

# The subshell level the frame arrays belong to, and how many of their
# entries it inherited from its parent. Updated by the first DEBUG trap of a
# subshell. `_ct_subshell_closed` is set once a subshell that exits has
# closed its frames.
_ct_frames_subshell=0
_ct_subshell_base=0
_ct_subshell_closed=0

# Write a RETURN for the innermost open frame with status $1 and pop it.
_ct_pop_frame() {
    _ct_frame_depths[-1]=()
    _ct_frame_kinds[-1]=()
    printf 'RETURN status=%d\n' "$1" >&$_ct_events_fd
}

# Close every open frame deeper than funcstack depth $1 with status $2: the
# stack is shallower than they are, so they are gone.
_ct_close_frames_deeper_than() {
    while (( ${#_ct_frame_depths} > 0 && _ct_frame_depths[-1] > $1 )); do
        _ct_pop_frame "$2"
    done
}

# Write every held RETURN with its own status: the shell did not exit.
_ct_flush_held_returns() {
    local _ct_entry
    (( ${#_ct_deferred_fn_returns} == 0 )) || _ct_run_deferred_fn_returns
    for _ct_entry in "${_ct_held_returns[@]}"; do
        printf 'RETURN status=%d\n' "${_ct_entry#*:}" >&$_ct_events_fd
    done
    _ct_held_returns=()
    _ct_exit_suspect=0
}

# The EXIT trap of a function frame: the function completed with status $1,
# and the caller is at funcstack depth $2. Set by the DEBUG trap with the
# CALL; runs in the function's own shell, after the function's frame left
# funcstack.
#
# Zsh can also run it before the function returns (see
# `_ct_fn_exit_lost_depth`): the function is then still on funcstack, at
# depth $2, and the innermost frame open is its own. That run closes no
# frame. It may be the end of the function's body, and so its return, or
# the end of a list in it after which the function goes on; zsh shows no
# difference. The trap is noted as lost, and the function's next DEBUG or
# ZERR trap, if one runs before it returns, sets it again
# (`_ct_fn_exit_trap_due`).
_ct_function_returned() {
    emulate -L zsh
    # The script's own EXIT trap for this function, if it set one, runs
    # after this (see "Traps set by the script"), with the function's status.
    _ct_run_script_EXIT=1
    _ct_script_status_EXIT=$1
    # zsh runs the ZERR trap, and applies ERR_RETURN and ERR_EXIT, for a
    # failing command only while its `donetrap` flag is clear (`execlist`,
    # Src/exec.c). Running ZERR sets the flag, and the next command, or any
    # trap's own commands, clear it. Every function has the recorder's EXIT
    # trap, so without help the caller of a function that returns non-zero
    # would treat the function's status as a fresh failure.
    # - When the script's ZERR action ran for the function's last command
    #   (`_ct_zerr_done`), the flag was set without the recorder and stays
    #   set: the caller neither runs ZERR again nor returns under
    #   ERR_RETURN. The trap ends with a failing command
    #   (`_ct_function_trap_end`), which sets the flag again.
    # - Otherwise the flag was clear without the recorder too, and the trap
    #   leaves it clear: the caller's ZERR runs, and ERR_RETURN and ERR_EXIT
    #   apply there, as they do without the recorder. When the script has a
    #   ZERR action, that ZERR is the script's; without one, only the
    #   recorder's trap sees it.
    # A script EXIT action composed with this trap ends it instead, and its
    # last command decides the flag (see `_ct_compose_trap`).
    _ct_keep_zerr_done=0
    # The frames of functions that returned before this one, whose traps
    # left them open (see `_ct_deferred_fn_returns`), are inner to this
    # one: they are closed first.
    (( ${#_ct_deferred_fn_returns} == 0 )) || _ct_run_deferred_fn_returns
    (( _ct_exit_emitted || _ct_subshell_closed )) && return 0
    if (( $1 != 0 && _ct_zerr_done )); then
        _ct_keep_zerr_done=1
    fi
    # `_ct_in_tracked_function`, inline: while an `exit` is pending, zsh
    # ends this function as soon as a function it calls returns (see
    # `_ct_deferred_fn_returns`), and the frame would not be closed.
    if (( _ct_frames_subshell == ZSH_SUBSHELL &&
          ${#_ct_frame_depths} > _ct_subshell_base &&
          _ct_frame_depths[-1] == $2 )) &&
       [[ "${_ct_frame_kinds[-1]}" == f ]]; then
        _ct_fn_exit_lost_depth=$2
        _ct_fn_exit_lost_name="${funcstack[2]}"
        return 0
    fi
    _ct_close_function_frame "$1" "$2"
}

# Close the innermost open frame for a function that completed with status
# $1, its caller at funcstack depth $2, if that frame is the function's: a
# frame closed already, or one the function's EXIT trap was replaced in, is
# left to the depth-decrease fallback of the DEBUG trap.
_ct_close_function_frame() {
    emulate -L zsh
    local _ct_n=${#_ct_frame_depths}
    (( _ct_n > 0 )) || return 0
    [[ "${_ct_frame_kinds[-1]}" == f ]] || return 0
    (( _ct_frame_depths[-1] == $2 + 1 )) || return 0
    _ct_frame_depths[-1]=()
    _ct_frame_kinds[-1]=()
    _ct_prev_depth=$2
    # The status is the function's own: a ZERR status saved for the
    # depth-decrease fallback does not apply to it.
    _ct_had_error=0
    # Only a frame that was open when the `exit` was seen can be unwound by
    # it; one opened since has returned.
    if (( _ct_exit_suspect && _ct_n <= _ct_exit_suspect_size )); then
        _ct_held_returns+=("$_ct_n:$1")
    else
        printf 'RETURN status=%d\n' "$1" >&$_ct_events_fd
    fi
}

# Close the frames whose EXIT trap left them open
# (`_ct_deferred_fn_returns`), in the order the traps ran, each with the
# status and caller depth its trap noted. Their traps did, without a call,
# what `_ct_function_returned` and `_ct_note_exit_action_zerr` do for
# status 0 to zsh's ZERR flag (nothing is kept), so only the frames are
# left to close.
_ct_run_deferred_fn_returns() {
    emulate -L zsh
    local _ct_entry
    local -a _ct_entries
    _ct_entries=("${_ct_deferred_fn_returns[@]}")
    _ct_deferred_fn_returns=()
    local -a _ct_e
    for _ct_entry in "${_ct_entries[@]}"; do
        (( _ct_exit_emitted || _ct_subshell_closed )) && continue
        _ct_e=(${=_ct_entry})
        # An early run (see `_ct_fn_exit_lost_depth`): the function, at
        # depth _ct_e[2], still has the innermost open frame. It closes no
        # frame; the function's next DEBUG or ZERR trap sets the recorder's
        # EXIT trap again. Tested inline, as in `_ct_function_returned`.
        if (( _ct_frames_subshell == ZSH_SUBSHELL &&
              ${#_ct_frame_depths} > _ct_subshell_base &&
              _ct_frame_depths[-1] == _ct_e[2] )) &&
           [[ "${_ct_frame_kinds[-1]}" == f ]]; then
            _ct_fn_exit_lost_depth=$_ct_e[2]
            _ct_fn_exit_lost_name="${_ct_entry#* * }"
            continue
        fi
        _ct_close_function_frame $_ct_e[1] $_ct_e[2]
    done
    return 0
}

# The last command of the recorder's per-function EXIT trap when the
# script set no EXIT action of its own for the function (see
# `_ct_function_returned`). It fails when the ZERR flag must stay set, so
# that zsh sets it again after the trap's other commands cleared it: the
# `false` below is the last command of this function, and zsh marks the
# ZERR done for it even inside a trap, where it runs no ZERR trap. That
# marking also makes the trap's own list skip its check for this call, so
# ERR_EXIT and ERR_RETURN, off here, are not applied by it either. The trap
# leaves `$?` the function's status: zsh restores it after a trap that does
# not `return`.
# See: https://zsh.sourceforge.io/Doc/Release/Options.html#index-ERRRETURN
_ct_function_trap_end() {
    emulate -L zsh
    (( _ct_keep_zerr_done )) || return 0
    _ct_keep_zerr_done=0
    false
}

# Whether the per-function EXIT trap that zsh ran early (see
# `_ct_fn_exit_lost_depth`) is to be set again by the trap running now, at
# funcstack depth $1 in function $2: the function is still running and its
# frame is still open. Returns 0 when it is. The trap set again is the
# recorder's own (`_ct_fn_exit_trap`): a script EXIT action composed with
# the one that ran has run with it. The trap must be set by the caller's
# own list, not here: an EXIT trap set in a function is that function's.
# Once the function is gone (a shallower command, or its frame closed)
# nothing is due any more; its frame is then closed by the first DEBUG trap
# shallower than it (see "Open frames").
_ct_fn_exit_trap_due() {
    emulate -L zsh
    (( _ct_fn_exit_lost_depth )) || return 1
    if (( $1 < _ct_fn_exit_lost_depth )) ||
       ! _ct_in_tracked_function "$_ct_fn_exit_lost_depth"; then
        _ct_fn_exit_lost_depth=0
        return 1
    fi
    (( $1 == _ct_fn_exit_lost_depth )) && [[ "$2" == "$_ct_fn_exit_lost_name" ]] || return 1
    _ct_fn_exit_lost_depth=0
    return 0
}

# Whether the script has a ZERR action set now: zsh's listing shows a ZERR
# trap that is not the recorder's, or the recorder's composed with a script
# action (`: ct-script-trap`, see `_ct_compose_trap`). Returns 0 when it has.
_ct_script_zerr_installed() {
    emulate -L zsh
    # A command substitution would do (zsh keeps ZERR in a subshell), at
    # the cost of a fork; see `_ct_report_replaced_traps`.
    if _ct_trap_listing_open; then
        builtin trap >&$_ct_trap_fd
        _ct_trap_listing_read
    else
        _ct_trap_set_listing "$(builtin trap)"
    fi
    local _ct_t_line _ct_t_action
    local -a _ct_t_words
    for _ct_t_line in "${_ct_trap_listing[@]}"; do
        [[ "$_ct_t_line" == "trap -- "*" "(ZERR|ERR) ]] || continue
        _ct_t_words=(${(z)_ct_t_line})
        _ct_t_action="${(Q)_ct_t_words[3]}"
        _ct_is_recorder_action ZERR "$_ct_t_action" || return 0
        [[ "$_ct_t_action" == *$'\n: ct-script-trap '* ]] && return 0
    done
    return 1
}

# Whether ERR_EXIT would apply to a failing command here: zsh suppresses it
# (and with it ZERR, and the marking of a failure as done) for the whole of
# a command run on the left of `&&` or `||`, after `!`, or as a condition,
# functions it calls and their EXIT traps included, by a flag the shell
# keeps (`noerrexit`, Src/exec.c) and a subshell inherits. So a subshell
# that turns ERR_EXIT on and runs a failing command ends with it exactly
# where it applies. Sets `_ct_errexit_here` to 1 when it applies, else 0.
# It must be called as a plain command, never as a condition (`if`, `&&`,
# `||`, `!`), which would suppress ERR_EXIT for the probe itself; hence a
# variable and not the status. A fork, so only for the rare case that needs
# it (`_ct_note_exit_action_zerr`); the subshell runs no trap and no zshexit
# hook (it ends without `exit`).
_ct_probe_errexit() {
    emulate -L zsh
    ( builtin setopt errexit; false; true )
    _ct_errexit_here=$(( $? != 0 ))
}

# The recorder's part of a function's EXIT trap composed with the script's
# EXIT action, after `_ct_function_returned`, for the function's status $1.
# The action's last command ends the trap and decides zsh's ZERR flag
# after it, which the recorder cannot see. When the status is non-zero the
# caller shows it: where the flag was left clear, the caller's ZERR runs
# for that status and sets `_ct_zerr_done` anew; where it does not run, the
# flag was left set. But zsh marks a failure done only where ERR_EXIT could
# apply (`_ct_probe_errexit`) and while a ZERR trap is set; elsewhere the
# caller runs no ZERR whatever the action did, and without a script ZERR
# action a set flag is the recorder's doing (it keeps the caller from
# applying ERR_RETURN, which is a known difference) and must not be kept
# any further up. So the flag is taken as set only when ERR_EXIT could apply
# here and the script has a ZERR action set as the trap runs (zsh has put
# back the caller's traps under LOCAL_TRAPS by then, and decides with
# those). The checks are made only for a non-zero status: for status 0 the
# flag is never used.
_ct_note_exit_action_zerr() {
    emulate -L zsh
    _ct_keep_zerr_done=0
    _ct_zerr_done=0
    (( $1 != 0 )) || return 0
    _ct_script_zerr_installed || return 0
    # A plain command (see `_ct_probe_errexit`).
    _ct_probe_errexit
    _ct_zerr_done=$_ct_errexit_here
    return 0
}

# Close, in a subshell that exits with status $1, the frames it opened: the
# RETURNs held while an `exit` was pending (the frames `exit` unwound get
# the exit status, frames that returned before it their own), then every
# frame still open above the subshell's base. The parent then goes on at
# the depth it had. Only a subshell whose DEBUG trap recorded its base owns
# the frames above it.
_ct_close_subshell_frames() {
    (( _ct_subshell_closed )) && return 0
    (( _ct_frames_subshell == ZSH_SUBSHELL )) || return 0
    (( ${#_ct_deferred_fn_returns} == 0 )) || _ct_run_deferred_fn_returns
    _ct_subshell_closed=1
    local _ct_entry _ct_code=$(( $1 & 255 ))
    for _ct_entry in "${_ct_held_returns[@]}"; do
        if (( ${_ct_entry%%:*} <= _ct_exit_suspect_size )); then
            printf 'RETURN status=%d\n' "$_ct_code" >&$_ct_events_fd
        else
            printf 'RETURN status=%d\n' "${_ct_entry#*:}" >&$_ct_events_fd
        fi
    done
    _ct_held_returns=()
    while (( ${#_ct_frame_depths} > _ct_subshell_base )); do
        _ct_pop_frame "$_ct_code"
    done
}

# Before the EXIT event of the recorder's own shell: the held RETURNs of
# frames that returned before the `exit` are written; the frames `exit`
# unwound are left to the EXIT event, which closes every open frame with
# the exit status.
_ct_flush_held_returns_before_exit() {
    local _ct_entry
    (( ${#_ct_deferred_fn_returns} == 0 )) || _ct_run_deferred_fn_returns
    for _ct_entry in "${_ct_held_returns[@]}"; do
        if (( ${_ct_entry%%:*} > _ct_exit_suspect_size )); then
            printf 'RETURN status=%d\n' "${_ct_entry#*:}" >&$_ct_events_fd
        fi
    done
    _ct_held_returns=()
}

# Store the recorder script path so we can filter it out. funcsourcetrace
# names this file by the path it was run as, which is relative when the
# recorder is run by a relative path, so both spellings are kept.
_ct_recorder_path="${0:A}"
_ct_recorder_path_as_run="$0"

# Store the last command seen in the DEBUG trap, for use in the ZERR trap
_ct_last_cmd=""

# Guard to prevent recursion within trap
_ct_in_trap=0

# The id of the script's EXIT action of the shell, as the shim last set it,
# or "", and the id `_ct_define_runoff_function` last defined a function
# for.
_ct_shell_exit_id=""
_ct_runoff_fn_id=""

# The script's KSH_ARRAYS while the DEBUG and ZERR actions run without it.
_ct_ksh_DEBUG=0
_ct_ksh_ZERR=0

# Store the error status from the ZERR trap so the DEBUG trap can use it
# when detecting function returns (ZERR runs before the next DEBUG trap
# and clobbers $?)
_ct_last_error_status=0
_ct_had_error=0

# Set once recording has stopped, and once the EXIT event has been
# written, so that each happens exactly once.
_ct_recording_stopped=0
_ct_exit_emitted=0

# Stop recording: nothing the shell runs after this is a command of the
# script to record. Called when the shell's exit begins, before the
# script's own EXIT action runs (see "The script's EXIT action" below), so
# that the action is not recorded and the recorder's DEBUG and ZERR traps
# no longer fire inside it.
_ct_stop_recording() {
    (( ZSH_SUBSHELL == 0 )) || return 0
    (( _ct_recording_stopped )) && return 0
    _ct_recording_stopped=1

    # Before the traps are removed: a trap of the recorder's that the script
    # replaced behind its back leaves a partial recording, which is said here.
    _ct_report_replaced_traps

    # `builtin` bypasses the script's `trap` alias, and without LOCAL_TRAPS
    # the reset is not undone when this function returns.
    setopt localoptions nolocaltraps
    builtin trap - DEBUG
    builtin trap - ZERR
}

# Emit the EXIT event for exit status $1: the event that closes the
# `<script>` frame and carries the status the process exits with. It is the
# last event of the stream.
#
# The script's EXIT action can still change that status (`exit N`), so the
# event is written once it no longer can:
#
# - the `zshexit` hook (`_ct_zshexit_hook`) writes it, after running the
#   script's EXIT action if the script set one, with the status the shell
#   exits with. It covers a script that calls `exit` (which ends this shell
#   inside the `source` below, so no line after `source` runs), one that
#   runs off its end (the recorder then calls `exit`), and an ERR_EXIT exit
#   of a script with an EXIT action (`_ct_zerr_finish`);
# - the ZERR trap writes it for an ERR_EXIT exit that runs no zshexit hook
#   (`_ct_zerr_finish`), and the ZERR trap of the script's EXIT action for
#   an ERR_EXIT exit inside that action (`_ct_exit_action_failed`);
# - the line after `source` writes it when the script removed the hook
#   from `zshexit_functions`.
#
# Whichever runs first writes the event; the flag makes the others no-ops.
#
# Only the recorder's own shell writes it. zsh runs the zshexit hooks in a
# subshell that exits, too, so `( exit 2 )` or `$(exit 5)` would call it
# there with the subshell's status; ZSH_SUBSHELL is 0 only in the recorder's
# own shell.
# See: https://zsh.sourceforge.io/Doc/Release/Parameters.html#index-ZSH_005fSUBSHELL
_ct_emit_exit() {
    # zsh keeps the full argument of `exit` in `$?` (`exit 300` leaves 300,
    # `exit -1` leaves -1), while the process exit status the parent sees is
    # its low eight bits (44, 255). Record the status the process ends with,
    # as bash does.
    # See: https://pubs.opengroup.org/onlinepubs/9799919799/functions/_Exit.html
    local _ct_code=$(( $1 & 255 ))
    (( ZSH_SUBSHELL == 0 )) || return 0
    (( _ct_exit_emitted )) && return 0
    _ct_exit_emitted=1
    _ct_stop_recording
    printf 'EXIT code=%d\n' "$_ct_code" >&$_ct_events_fd
}

# The script's EXIT action
# ------------------------
#
# The EXIT trap of the shell itself, set by the script outside any
# function (`trap '...' EXIT` at the top level of the script or of a file
# it sources, or a TRAPEXIT defined there), runs when the shell exits, and
# an `exit` in it changes the status the process exits with. zsh runs it
# from `zexit`, after which an `exit` only stores the new status where no
# shell code can read it: the `$?` the zshexit hooks then see is the one
# the trap was entered with (zsh 5.9, 5.9.1: `trap "exit 7" EXIT` exits 7
# with `$?` 0 in the hooks). So the recorder takes the action over:
#
# - the shim installs, in its place, an EXIT trap of the recorder's
#   (`_ct_compose_trap SHELL_EXIT`) whose work is to note that the shell
#   is on its way out with that action (`_ct_shell_exit_trap`), with the
#   `$0`, positional parameters, name and line the action would see. Should
#   the recorder's functions be gone (`unfunction -m '*'`), it runs the
#   action itself, as the trap would;
# - zsh runs the zshexit hooks right after the EXIT trap, still inside
#   `zexit`: first a function named `zshexit`, then `zshexit_functions`.
#   The recorder's trap makes `zshexit` its own (`_ct_zshexit_first`, the
#   script's moved aside to `_ct_script_zshexit`), so that the action runs
#   before any hook of the script's, as the trap does, and the script's
#   `zshexit` after it. The action runs from there (`_ct_run_exit_action`).
#   An `exit` there behaves as it does in the trap: it sets the exit status
#   and ends the function or list it is in, and the shell exits once the
#   hooks have run. But the hook is not a trap, so the recorder can see
#   what the action does: while it runs, `exit` is a function of the
#   recorder's that learns the status from the builtin (`_ct_exit_function`),
#   a DEBUG trap makes the code after an `exit` stop as it does natively
#   (`_ct_exit_continue_action`), and a ZERR trap covers an ERR_EXIT exit
#   inside the action (`_ct_exit_action_failed`).
#
# The trap of the recorder's never runs the action in the trap: whenever
# zsh runs it, the shell is exiting through `zexit` and the hooks follow.
# That includes an ERR_EXIT exit, which zsh would end with the EXIT trap
# and no hooks; for a script with an EXIT action, the ZERR trap turns it
# into an ordinary `exit` with the same status (`_ct_zerr_finish`), and the
# hook then lets run only the hooks zsh would have run
# (`_ct_suppress_script_hooks`). It also includes the EXIT trap zsh runs
# too early, at the first command after a ZERR trap when a DEBUG trap is
# set (see `_ct_zshexit_hook`): the action then still runs at the real
# exit, as it does without the recorder.
#
# The recorder's own code there runs under `emulate -L zsh`, so that the
# script's options (NO_UNSET, KSH_ARRAYS, SH_WORD_SPLIT, ERR_RETURN, ...)
# do not change what it does, and the action runs under the script's
# options, put back for it (`_ct_restore_script_options`).
# See: https://zsh.sourceforge.io/Doc/Release/Functions.html#Hook-Functions

# Whether the script has set an EXIT action of the shell through the shim
# (1) or not (0).
_ct_shell_exit_set=0
# The id of the script's EXIT action whose trap zsh has run on the way out
# (see `_ct_script_trap_src`), or "" when there is none to run.
_ct_shell_exit_pending=""
# The positional parameters, `$0`, name (`%N`) and line (`%i`) the action
# runs with: those of the place the trap ran in.
typeset -ga _ct_exit_action_argv
_ct_exit_action_argzero=""
_ct_exit_action_name=""
_ct_exit_action_line=0
# The script's function named as the function the action's list runs in,
# if any (see `_ct_exit_action_list`), and whether the script ran off its
# end (the recorder's `exit` then began the exit).
_ct_ran_off_end=0
_ct_exit_action_had=0
_ct_exit_action_saved=""
_ct_shell_exit_status=0
# The line of the last command recorded at the script's top level.
_ct_last_top_line=0
# The script's options when the action is about to run, as option/value
# pairs, in the order `_ct_restore_script_options` sets them.
typeset -ga _ct_exit_action_options
_ct_opt_k=""
_ct_opt_v=""
_ct_options_saved=0
# Set while the hook runs the action, and the id of the action.
_ct_exit_action_running=0
_ct_exit_action_id=""
# The script's DEBUG, ZERR and EXIT traps as `trap` lists them while the
# action runs: the action itself, and what the action set (see
# `_ct_trap_plan`), by condition, as ids.
typeset -gA _ct_exit_action_traps
# The status an `exit` of the action ends the shell with, or "" while no
# `exit` of the action has.
_ct_exit_action_status=""
# The status the shell was exiting with when the action started.
_ct_exit_action_entry_status=0
# The funcstack depth of the function or list whose code stops at its next
# command because an `exit` ran in it, or -1 (see `_ct_exit_continue_action`).
_ct_exit_action_stop_depth=-1
# The funcstack depth of the action's own list, and whether an `exit` ran
# there rather than in a function the action called.
_ct_exit_action_depth=0
_ct_exit_action_top_exit=0
# Whether the action ran off its end, and whether an error that ends the
# shell ended it (see `_ct_exit_action_list`).
_ct_exit_action_completed=0
_ct_exit_action_hard=0
# Set when an `always` block of the action ran after an error.
_ct_exit_action_try_error=0
# TRY_BLOCK_ERROR where the `exit` the DEBUG trap stops after ran: -1 in a
# try list, 0 or more in an `always` block (see `_ct_exit_action_stops`).
_ct_exit_action_stop_tbe=-1
# Whether the recorder defined the `exit` function for the action.
_ct_exit_function_defined=0
# Set in the command substitution in which `_ct_exit_function` asks the
# builtin what it does; nothing of the recorder's runs there.
_ct_exit_probing=0
# Set when the ZERR trap turned an ERR_EXIT exit into an `exit`.
_ct_exit_via_errexit=0
# Whether the recorder's `zshexit` is in place, and whether the script's
# hooks are not to run.
_ct_zshexit_wrapped=0
_ct_exit_hooks_suppressed=0
_ct_hook_status=0
# The `$?` the script's hooks get, and whether `_ct_zshexit_first` runs
# those of `zshexit_functions` itself.
_ct_hooks_status=0
# Whether the hook `_ct_run_script_hooks` runs was ended by an error, and
# whether that error was the one of `${name?message}` (see there).
_ct_hook_failed=0
_ct_hook_hard=0
# Whether `_ct_run_script_hooks` runs only the first of its hooks that is a
# function. zsh leaves an `exit` made inside a function pending while the
# functions return (`bin_break`), and exits as the last of them returns (the
# end of `doshfunc`). It exits again as the first exit hook function it
# calls returns, and, already exiting, then ends each function it calls
# before the function's first command (`zexit`): of the exit hooks only the
# first function runs, `zshexit` if there is one, else the first of
# `zshexit_functions` (`callhookfunc`).
# See: https://github.com/zsh-users/zsh/blob/zsh-5.9/Src/builtin.c (bin_break, zexit)
#      https://github.com/zsh-users/zsh/blob/zsh-5.9/Src/exec.c (doshfunc)
#      https://github.com/zsh-users/zsh/blob/zsh-5.9/Src/utils.c (callhookfunc)
_ct_hooks_first_only=0
# Set while `_ct_zshexit_first` calls the hook, and once the hook has run the
# action there and left the rest to `_ct_zshexit_first` (`_ct_exit_finish`).
_ct_in_wrapper=0
_ct_exit_finish_deferred=0
_ct_script_zshexit_kept=0

# The number of lines of the script: the line zsh is at when it runs off
# its end is the one after its last newline. In `_ct_reply`.
_ct_script_line_count() {
    emulate -L zsh
    local _ct_l _ct_n=0
    {
        while IFS= read -r _ct_l; do
            _ct_n=$(( _ct_n + 1 ))
        done < "$_ct_target_script"
    } 2>/dev/null
    _ct_reply=$_ct_n
}

# The recorder's EXIT trap for the script's EXIT action $2 (an id), entered
# with status $1, `$0` $3, the name and line zsh was running ($4 and $5)
# and the positional parameters "${@[6,-1]}".
_ct_shell_exit_trap() {
    emulate -L zsh
    _ct_shell_exit_pending=$2
    _ct_exit_action_argzero=$3
    _ct_exit_action_name=$4
    _ct_exit_action_line=$5
    shift 5
    _ct_exit_action_argv=("$@")
    # The recorder's own `exit`, after the script ran off its end: the
    # script's name and the line after its last one, as when the script is
    # run by itself.
    if _ct_is_recorder_file "$_ct_exit_action_name"; then
        _ct_exit_action_name="$_ct_target_script"
        _ct_exit_action_argzero="$_ct_target_script"
        _ct_script_line_count
        _ct_exit_action_line=$(( _ct_reply + 1 ))
    fi
    # Only when the shell really exits: zsh also runs the EXIT trap too
    # early (see `_ct_zshexit_hook`), and the script would then see the
    # recorder's `zshexit` while it goes on. A subshell of an exiting shell
    # exits with the status `exit` stored, which a subshell starts at 0, so
    # it ends with 0 whatever its last command returned.
    ( _ct_set_status 77 )
    if (( $? != 77 || _ct_exit_via_errexit )); then
        _ct_wrap_zshexit
    fi
    return 0
}

# Make the function `zshexit`, which zsh runs before the hooks in
# `zshexit_functions`, the recorder's (`_ct_zshexit_first`), and keep the
# script's as `_ct_script_zshexit`.
_ct_wrap_zshexit() {
    emulate -L zsh
    setopt noaliases
    (( _ct_zshexit_wrapped )) && return 0
    _ct_zshexit_wrapped=1
    _ct_script_zshexit_kept=0
    if (( ${+functions[zshexit]} )); then
        functions -c zshexit _ct_script_zshexit
        _ct_script_zshexit_kept=1
    fi
    functions[zshexit]='_ct_zshexit_first "$@"'
}

# Put the script's `zshexit` back, or none if it had none: zsh has called
# the recorder's already, and the action and the hooks see the script's,
# as without the recorder. Replacing the function that is running is safe:
# zsh holds on to the code it runs.
_ct_unwrap_zshexit() {
    emulate -L zsh
    if (( _ct_script_zshexit_kept )); then
        functions -c _ct_script_zshexit zshexit
        unfunction _ct_script_zshexit
        _ct_script_zshexit_kept=0
    else
        unfunction zshexit
    fi
}

# The recorder's `zshexit`, which zsh runs right after the EXIT trap and
# before it reads `zshexit_functions`: the EXIT action, then whatever
# `zshexit` is defined then (the script's, or one the action defined), then
# the hooks, and the EXIT event once none of them can change the status.
#
# The recorder's `exit` function and DEBUG and ZERR traps (see
# `_ct_run_exit_action`) stay in place through `zshexit` and the hooks,
# which can call `exit` too. The hooks of `zshexit_functions` are run from
# here (`_ct_run_script_hooks`), in the order zsh runs them and with the
# `$?` zsh gives them, and removed before zsh reaches them: the DEBUG trap
# that ends the function an `exit` ran in has to be told where one hook
# ends and the next begins, which zsh, calling them one after another,
# gives no command to see. zsh gives every hook the same `$?` (a hook's
# status does not change it): the one the EXIT trap was entered with; 1
# after an error in the action; or, when an `exit` in the action's own list
# ends an ERR_EXIT exit, that `exit`'s status (zsh ran the hooks from the
# action's `exit` there, the recorder from its own, with the failing
# command's status). The event is written after the last hook, or as soon
# as zsh would run no more of them.
#
# The hook is not called as a condition (`if _ct_zshexit_hook`), where zsh
# would suppress ERR_EXIT for everything it runs, the action included; its
# status does not end the shell here either. `zshexit` and the hooks run
# under the script's options (`_ct_restore_script_options`).
_ct_zshexit_first() {
    _ct_hook_status=$?
    _ct_save_script_options
    setopt localoptions noerrexit noerrreturn
    _ct_hooks_status=$_ct_hook_status
    _ct_unwrap_zshexit
    # The action sees `zshexit_functions` as the script left it (see below
    # for the recorder's own entry).
    zshexit_functions=("${(@)zshexit_functions:#_ct_zshexit_hook}")
    _ct_in_wrapper=1
    {
        _ct_set_status $_ct_hook_status && :
        _ct_zshexit_hook
    } always {
        _ct_in_wrapper=0
        # The error that ends the shell (see `_ct_exit_action_list`): zsh
        # exits with status 1 and runs no hook after it.
        if (( TRY_BLOCK_ERROR && _ct_exit_finish_deferred )); then
            _ct_exit_action_status=1
            _ct_exit_finish
        fi
    }
    (( _ct_exit_finish_deferred )) || return 0
    # `${name?message}` ended the shell (see `_ct_exit_action_list`): with
    # status 1, and zsh runs no hook after it.
    if (( _ct_exit_action_hard )); then
        _ct_exit_action_status=1
        _ct_exit_finish
        _ct_suppress_script_hooks
        return 0
    fi
    if (( _ct_exit_via_errexit && ! _ct_exit_action_top_exit )); then
        _ct_exit_finish
        _ct_suppress_script_hooks
        return 0
    fi
    if (( _ct_exit_via_errexit )); then
        _ct_hooks_status=${_ct_exit_action_status:-$_ct_hooks_status}
    fi
    # After an error in the action, zsh enters the hooks with `$?` at 1:
    # the action neither ran off its end nor ended at an `exit` of its own
    # list. (A `return` in its list counts as an error here.) An error that
    # reached an `always` block of the action may have been the one of
    # `${name?message}`, which ended the shell with status 1, and which the
    # `always` block turned into an ordinary error (see
    # `_ct_exit_action_list`); the status is taken to be 1 then.
    if (( ! _ct_exit_action_completed && ! _ct_exit_action_top_exit )); then
        _ct_hooks_status=1
        if (( _ct_exit_action_try_error )); then
            _ct_exit_action_status=1
        fi
    fi
    # zsh no longer lists the EXIT trap it has run.
    _ct_exit_action_traps=()
    # After an `exit` made inside a function, zsh runs only the first of the
    # exit hooks (`_ct_hooks_first_only`): `zshexit`, if there is one, and
    # then no hook of `zshexit_functions`; else the first of those. Not after
    # an ERR_EXIT exit (see above), nor after the script ran off its end, as
    # in `_ct_exit_through_hooks`.
    _ct_hooks_first_only=$(( ! _ct_exit_via_errexit && _ct_exit_suspect && _ct_exit_suspect_fn && ! _ct_ran_off_end ))
    if (( ${+functions[zshexit]} )); then
        _ct_exit_action_stop_depth=-1
        _ct_restore_script_options $_ct_hooks_status && :
        zshexit "$@"
        if (( _ct_hooks_first_only )); then
            _ct_exit_finish
            _ct_suppress_script_hooks
            return 0
        fi
    fi
    _ct_restore_script_options $_ct_hooks_status && :
    _ct_run_script_hooks "${zshexit_functions[@]}"
    _ct_exit_finish
    return 0
}

# End the recording after the EXIT action ran from `_ct_zshexit_first`:
# remove the recorder's traps and `exit` function of the action and write
# the EXIT event, with the status the last `exit` set, or the one the shell
# was exiting with.
_ct_exit_finish() {
    emulate -L zsh
    _ct_exit_finish_deferred=0
    _ct_exit_action_teardown
    _ct_emit_exit "${_ct_exit_action_status:-$_ct_exit_action_entry_status}"
}

# Run the hooks named by the arguments (those of `zshexit_functions`) but
# the recorder's, in order, with `$?` at `_ct_hooks_status`, as zsh would,
# and then keep zsh from running any hook of `zshexit_functions` again (see
# `_ct_zshexit_first`): they are removed, at the exit. In the script's
# options. With `_ct_hooks_first_only` set, only the first of them that is
# a function runs.
#
# An error in a hook (an unset parameter under NO_UNSET, an assignment to a
# read-only one, a bad substitution) ends that hook, and zsh, whose error
# flag stays set, runs no hook after it; the shell exits with the status it
# was exiting with. The error of `${name?message}` on an unset `name` also
# sets that status to 1, as `exit 1` would. Either error would also end the
# recorder's code here before the EXIT event is written, so each hook runs
# from an `eval` whose list notes that the hook returned (`_ct_hook_failed`
# stays 1 otherwise): zsh clears an ordinary error as the `eval` returns,
# and the loop stops at it. The error of `${name?message}` is not cleared
# there (see `_ct_exit_action_list`), so it also ends the command after the
# `eval` (`_ct_hook_hard` stays 1); after an `always` block zsh keeps only
# an ordinary error, which the `eval` has cleared, so the block around the
# two ends it. No function is called between the hook and these checks:
# while an `exit` made inside a function is pending, zsh ends a list as
# soon as a function it calls returns.
# See: https://zsh.sourceforge.io/Doc/Release/Shell-Grammar.html#Complex-Commands
#      https://zsh.sourceforge.io/Doc/Release/Expansion.html#Parameter-Expansion
_ct_run_script_hooks() {
    local _ct_h
    for _ct_h in "$@"; do
        [[ "$_ct_h" == _ct_zshexit_hook ]] && continue
        if (( ${+functions[$_ct_h]} )); then
            # An `exit` in an earlier hook ended that hook only.
            _ct_exit_action_stop_depth=-1
            _ct_hook_failed=1
            _ct_hook_hard=1
            {
                _ct_set_status $_ct_hooks_status && :
                eval '"$_ct_h"; _ct_hook_failed=0'
                _ct_hook_hard=0
            } always {
                if (( _ct_hook_hard )); then
                    _ct_exit_action_status=1
                fi
            }
            if (( _ct_hook_failed || _ct_hooks_first_only )); then
                break
            fi
        fi
    done
    # Also those run here that a hook took out of the array: zsh may hold a
    # copy of it that still names them (see `_ct_exit_through_hooks`).
    _ct_suppress_script_hooks "$@"
}

# Note the script's options, for `_ct_restore_script_options`: called in
# the script's options, from the hook. KSH_ARRAYS and the rest do not
# change `${(kv)options}`; the options that trace or end the restore are
# set last.
_ct_save_script_options() {
    local -a _ct_all
    # `[@]`: with KSH_ARRAYS, an array named alone is its first element.
    _ct_all=("${(@kv)options[@]}")
    emulate -L zsh
    _ct_options_saved=1
    local -A _ct_o
    _ct_o=("${_ct_all[@]}")
    # DEBUG_BEFORE_CMD stays on: the DEBUG trap stops the code after an
    # `exit` before it runs.
    local _ct_k _ct_last=(localoptions verbose xtrace)
    _ct_exit_action_options=()
    for _ct_k in "${(@k)_ct_o}"; do
        [[ "$_ct_k" == debugbeforecmd ]] && continue
        (( ${_ct_last[(Ie)$_ct_k]} )) && continue
        _ct_exit_action_options+=("$_ct_k" "${_ct_o[$_ct_k]}")
    done
    for _ct_k in "${_ct_last[@]}"; do
        (( ${+_ct_o[$_ct_k]} )) && _ct_exit_action_options+=("$_ct_k" "${_ct_o[$_ct_k]}")
    done
    return 0
}

# Put back the script's options noted by `_ct_save_script_options`, and
# return $1. The options stay as set after this function returns: it sets
# LOCAL_OPTIONS to the script's value, which is off unless the script
# turned it on at its top level. Options zsh does not let a script set are
# left as they are.
_ct_restore_script_options() {
    for _ct_opt_k _ct_opt_v in "${_ct_exit_action_options[@]}"; do
        if [[ "${options[$_ct_opt_k]}" != "$_ct_opt_v" ]]; then
            options[$_ct_opt_k]=$_ct_opt_v
        fi
    done 2>/dev/null
    return "$1"
}

# The DEBUG trap set while the action runs. zsh ends the function (or the
# action's own list) an `exit` runs in, when the shell is already exiting;
# the recorder's `exit` is a function, so it is its own function that the
# builtin ends. At the next command in the function the `exit` was called
# from, or in an `eval` inside it, this trap's `return` ends that function
# or list instead: a `return` in a list-form trap returns from the code the
# trap interrupted, through an `eval`, as the builtin's `exit` does. A
# command at a shallower depth means that function has already ended.
# It runs in the script's options: `[@]`, because with KSH_ARRAYS
# `${#funcstack}` is the length of its first element.
# See: https://zsh.sourceforge.io/Doc/Release/Functions.html#Trap-Functions
_ct_exit_continue_action='(( ${TRY_BLOCK_ERROR:-0} > 0 )) && _ct_exit_action_try_error=1
(( _ct_exit_action_stop_depth >= 0 )) && _ct_exit_action_stops ${#funcstack[@]} ${TRY_BLOCK_ERROR:--1} && return'

# Whether the command about to run at funcstack depth $1 must not run,
# because an `exit` ran at that depth or below it (see
# `_ct_exit_continue_action`).
_ct_exit_action_stops() {
    emulate -L zsh
    if (( $1 >= _ct_exit_action_stop_depth )); then
        # In an `always` block ($2, TRY_BLOCK_ERROR, is -1 outside one)
        # after an `exit` in its try list: zsh runs the block, and the code
        # after it stops. An `exit` in the `always` block itself stops the
        # block.
        (( $2 >= 0 && _ct_exit_action_stop_tbe < 0 )) && return 1
        _ct_exit_action_stop_depth=-1
        return 0
    fi
    _ct_exit_action_stop_depth=-1
    return 1
}

# The `exit` function of the action, copied to `exit` while it runs (see
# `_ct_run_exit_action`).
#
# It asks the builtin, in a command substitution, what it does with its
# arguments: that subshell inherits the shell's exiting state, so the
# builtin's `exit` there ends it with the status it would give the shell
# (the low eight bits of a number or of an arithmetic expression; without
# an argument, `$?`), while one that refuses its arguments (`exit 1 2`)
# prints its message and lets the subshell go on, to print the marker.
# An argument it cannot evaluate (`exit "a b"`) is an error that also ends
# the shell, with status 0, after its message. Only an `exit` that ends the
# shell sets the status; the builtin's messages are printed as zsh prints
# them for the script's command, and the builtin then runs here.
_ct_exit_function() {
    local _ct_x_status=$? _ct_x_out _ct_x_rc _ct_x_where _ct_x_line _ct_x_k=2 _ct_x_stop=-1 _ct_x_tbe=${TRY_BLOCK_ERROR:--1}
    emulate -L zsh
    _ct_x_out=$(_ct_exit_probing=1; _ct_set_status $_ct_x_status; builtin exit "$@" 2>&1; print -rn -- $'\0')
    _ct_x_rc=$?
    if [[ "$_ct_x_out" != *$'\0' ]]; then
        _ct_exit_action_status=$_ct_x_rc
        # What the `exit` ends: the function (or the action's own list)
        # it was called from, through any `eval` in between, which zsh
        # lists in funcstack but which an `exit` does not stop at.
        while [[ "${funcstack[_ct_x_k]-}" == "(eval)" ]]; do
            _ct_x_k=$(( _ct_x_k + 1 ))
        done
        _ct_x_stop=$(( ${#funcstack} - _ct_x_k + 1 ))
        (( _ct_x_stop == _ct_exit_action_depth )) && _ct_exit_action_top_exit=1
    fi
    if [[ -n "${_ct_x_out%$'\0'}" ]]; then
        # zsh names this function and its line: "exit:exit:<n>: ..." for
        # what the builtin refuses, "exit:<n>: ..." for an argument it
        # cannot evaluate. The caller is named instead, as zsh names it:
        # the action's list runs in a function named after the script, at
        # the line zsh gives it (see `_ct_exit_action_list`).
        _ct_x_where="${functrace[1]}"
        for _ct_x_line in "${(@f)_ct_x_out%$'\0'}"; do
            if [[ "$_ct_x_line" == exit:exit:<->:\ * ]]; then
                _ct_x_line="${_ct_x_where%:*}:exit:${_ct_x_where##*:}: ${_ct_x_line#exit:exit:<->: }"
            elif [[ "$_ct_x_line" == exit:<->:\ * ]]; then
                _ct_x_line="${_ct_x_where}: ${_ct_x_line#exit:<->: }"
            fi
            [[ -n "$_ct_x_line" ]] && print -r -u2 -- "$_ct_x_line"
        done
    fi
    {
        _ct_set_status $_ct_x_status && :
        builtin exit "$@" 2>/dev/null
    } always {
        # Last, after the builtin: from here on the DEBUG trap stops the
        # code the `exit` ends (see `_ct_exit_continue_action`).
        _ct_exit_action_stop_tbe=$_ct_x_tbe
        _ct_exit_action_stop_depth=$_ct_x_stop
    }
}

# The ZERR trap of the action, for the failing command's status $1. zsh
# runs ZERR exactly where ERR_EXIT applies; with ERR_EXIT on, the shell
# then exits right after this trap, without hooks, with the status it was
# already exiting with, or, for an exit that began as an ERR_EXIT exit,
# with the failing command's status, as zsh does when the action runs in
# the EXIT trap. A subshell of the action ends only itself.
# See: https://zsh.sourceforge.io/Doc/Release/Options.html#index-ERREXIT
_ct_exit_action_failed() {
    # The status of the function the action runs in, as the recorder's code
    # gets it back ($2 and $3 are the innermost function names): the
    # options the action leaves would make zsh exit or return there, in
    # the recorder's code, so they are turned off for it.
    if [[ "$2" == _ct_exit_action_list || ( "$2" == "(eval)" && "$3" == _ct_exit_action_list ) ]]; then
        options[errexit]=off
        options[errreturn]=off
        return 0
    fi
    [[ -o errexit ]] || return 0
    emulate -L zsh
    (( ZSH_SUBSHELL == 0 )) || return 0
    if (( _ct_exit_via_errexit )); then
        _ct_emit_exit "$1"
        builtin exit "$1"
        return 0
    fi
    _ct_emit_exit "${_ct_exit_action_status:-$_ct_exit_action_entry_status}"
}

# Run the script's EXIT action $1 (an id), from the zshexit hook, with `$?`
# at $2, the status the shell exits with so far, and with the positional
# parameters and `$0` the EXIT trap had. Sets `_ct_exit_action_status`
# when an `exit` of the action set the exit status. With $3 at 1, the
# recorder's `exit` function and traps stay for `zshexit` and the hooks
# (`_ct_exit_action_teardown` removes them).
_ct_run_exit_action() {
    emulate -L zsh
    local _ct_keep=${3:-0}
    _ct_exit_action_id=$1
    {
        _ct_exit_action_setup "$2"
        _ct_exit_action_traps=(EXIT "$1")
        _ct_exit_action_list "$1"
    } always {
        emulate -L zsh
        (( _ct_keep )) || _ct_exit_action_teardown
    }
}

# Put in place what lets the recorder see what the script's code run at the
# exit does (its EXIT action, `zshexit`, the hooks of `zshexit_functions`),
# with the shell exiting with status $1 so far: the recorder's `exit`
# function (`_ct_exit_function`), which sets `_ct_exit_action_status`, and
# the DEBUG and ZERR traps of the action (`_ct_exit_continue_action`,
# `_ct_exit_action_failed`). `_ct_exit_action_teardown` removes them.
_ct_exit_action_setup() {
    emulate -L zsh
    setopt nolocaltraps
    _ct_exit_action_entry_status=$1
    _ct_exit_action_status=""
    _ct_exit_action_stop_depth=-1
    _ct_exit_action_top_exit=0
    _ct_exit_action_try_error=0
    _ct_exit_action_traps=()
    # A function of the script's named `exit` stays what `exit` runs; the
    # status of an `exit` it makes is then not seen.
    if (( ! ${+functions[exit]} )); then
        functions -c _ct_exit_function exit
        _ct_exit_function_defined=1
    fi
    _ct_exit_action_running=1
    # The recorder's traps were removed (`_ct_stop_recording`), and no
    # trap of the script's runs inside its EXIT action or the zshexit hooks:
    # these two are the only ones while they run.
    builtin trap -- "$_ct_exit_continue_action" DEBUG
    builtin trap -- '_ct_exit_action_failed $? "${funcstack[@]:0:2}"' ZERR
}

# Remove the recorder's `exit` function and traps of the action.
_ct_exit_action_teardown() {
    emulate -L zsh
    setopt nolocaltraps
    _ct_exit_action_running=0
    builtin trap - DEBUG
    builtin trap - ZERR
    if (( _ct_exit_function_defined )); then
        unfunction exit
        _ct_exit_function_defined=0
    fi
}

# The body of the function the list of the script's EXIT action $1 runs
# in (see `_ct_exit_action_list`), in `_ct_reply`: a first line that gives
# it the action's `$0`, positional parameters and `$?` and the script's
# options, the action's text at the line zsh runs the trap at, and a last
# line that notes that the action ran off its end
# (`_ct_exit_action_completed`): an `exit`, a `return` or an error ends it
# before.
_ct_exit_action_body() {
    emulate -L zsh
    local _ct_b _ct_pad=""
    _ct_b='0="$_ct_exit_action_argzero"; argv=("${_ct_exit_action_argv[@]}"); _ct_exit_action_depth=${#funcstack}; _ct_restore_script_options $_ct_exit_action_entry_status && :'
    if (( _ct_exit_action_line > 1 )); then
        _ct_b+="${(pl:_ct_exit_action_line-1::\n:)_ct_pad}"
    else
        _ct_b+=$'\n'
    fi
    _ct_b+="${_ct_script_trap_text[$1]}"
    _ct_b+=$'\n_ct_exit_action_completed=1'
    _ct_reply="$_ct_b"
}

# Define `_ct_runoff_action`, the function the list of the script's EXIT
# action runs in should the script run off its end (see
# `_ct_shell_exit_trap`): called from the DEBUG trap while the script's own
# file runs, so that zsh records that file as the function's (`%x` in a
# prompt), and again whenever the script sets another EXIT action. The
# line is the one after the script's last, where zsh is when it runs off
# the end.
_ct_define_runoff_function() {
    # The action's text is parsed with the script's ALIASES.
    local _ct_aliases=${options[aliases]}
    emulate -L zsh
    options[aliases]=$_ct_aliases
    local _ct_line_was=$_ct_exit_action_line
    _ct_runoff_fn_id=$_ct_shell_exit_id
    _ct_script_line_count
    _ct_exit_action_line=$(( _ct_reply + 1 ))
    _ct_exit_action_body "$_ct_shell_exit_id"
    _ct_exit_action_line=$_ct_line_was
    {
        eval "function _ct_runoff_action {"$'\n'"$_ct_reply"$'\n}'
    } 2>/dev/null || _ct_runoff_fn_id=""
    return 0
}

# Keep a function of the script's that is named $1, the name the action's
# function takes, to put back once the action has run.
_ct_exit_action_save_function() {
    emulate -L zsh
    _ct_exit_action_had=0
    _ct_exit_action_saved=""
    if (( ${+functions[$1]} )); then
        _ct_exit_action_had=1
        _ct_exit_action_saved="${functions[$1]}"
    fi
}

# The action $1 itself, as the EXIT trap would run it: its list, or the
# TRAPEXIT function the script defined, called with 0 (the number of EXIT).
# `return` in it ends it, as it ends the trap. Either runs under the
# script's options, put back for it.
#
# zsh runs a list trap under the name and at the line it was running when
# the trap fired (`%N` and `%i` in a prompt): the script's file and the line
# its exit began at, which LINENO gives and zsh's messages name. So the list
# runs as the body of a function of that name, starting at that line of it.
# It is the text the script gave `trap` (`_ct_script_trap_text`), parsed
# with the script's ALIASES, so that a list written on one line runs on
# one line, as in the trap; zsh keeps that line for every command of a list
# trap, so a list written over several lines counts them here.
# See: https://zsh.sourceforge.io/Doc/Release/Prompt-Expansion.html
_ct_exit_action_list() {
    emulate -L zsh
    local _ct_id=$1 _ct_name="$_ct_exit_action_name" _ct_body _ct_saved="" _ct_had=0 _ct_i
    if (( ${+_ct_script_trap_fn[$_ct_id]} )); then
        0="$_ct_exit_action_argzero"
        argv=("${_ct_exit_action_argv[@]}")
        # Its commands are a level deeper, in the function, as in the trap.
        _ct_exit_action_depth=${#funcstack}
        _ct_exit_action_completed=0
        _ct_exit_action_hard=1
        {
            _ct_restore_script_options $_ct_exit_action_entry_status && :
            eval '"_ct_script_trapfn_'"$_ct_id"'" 0; _ct_exit_action_completed=1'
            _ct_exit_action_hard=0
        } always {
            emulate -L zsh
        }
        return 0
    fi
    # Defined here, at the exit, and removed again once the action has run,
    # so that the script never sees it. zsh records the file it runs in as
    # a function's file (`%x` in a prompt) when the function is defined, and
    # here, in the zshexit hooks, that is the file the script exits in, as
    # the trap sees it. After the script ran off its end it is the
    # recorder, so the function was defined while the script ran, under
    # another name (`_ct_define_runoff_function`), and is copied, file and
    # all. The action's text is parsed with the script's ALIASES.
    if (( _ct_ran_off_end )); then
        # Also when zsh ran the EXIT trap too early, elsewhere.
        _ct_name="$_ct_target_script"
        _ct_exit_action_name="$_ct_target_script"
        _ct_exit_action_argzero="$_ct_target_script"
        _ct_script_line_count
        _ct_exit_action_line=$(( _ct_reply + 1 ))
    fi
    _ct_exit_action_save_function "$_ct_name"
    _ct_had=$_ct_exit_action_had
    _ct_saved="$_ct_exit_action_saved"
    if (( _ct_ran_off_end )) && [[ "$_ct_runoff_fn_id" == "$_ct_id" ]] &&
       (( ${+functions[_ct_runoff_action]} )); then
        functions -c _ct_runoff_action "$_ct_name"
    else
        _ct_exit_action_body "$_ct_id"
        _ct_i=${_ct_exit_action_options[(Ie)aliases]}
        if (( _ct_i > 0 )); then
            options[aliases]=${_ct_exit_action_options[_ct_i+1]}
        fi
        { eval "function ${(q)_ct_name} {"$'\n'"$_ct_reply"$'\n}' } 2>/dev/null || return 0
        setopt aliases
    fi
    # From an `eval`: zsh's error flag of an ordinary error in the action
    # (a bad substitution, a math error) ends the action and is cleared as
    # the `eval` returns, so the hooks still run, as zsh runs them after an
    # error in the EXIT trap (with `$?` at 1). The error of
    # `${name?message}` on an unset `name` ends a non-interactive shell with
    # status 1 and is not cleared, so nothing after the `eval` runs:
    # `_ct_exit_action_hard` stays 1 (see `_ct_zshexit_first`). No `always`
    # block may come between the action and this `eval`: zsh clears that
    # error to an ordinary one after an `always` block.
    # See: https://zsh.sourceforge.io/Doc/Release/Expansion.html#Parameter-Expansion
    _ct_exit_action_completed=0
    _ct_exit_action_hard=1
    {
        eval '"$_ct_name"'
        _ct_exit_action_hard=0
    } always {
        emulate -L zsh
        if (( _ct_had )); then
            functions[$_ct_name]="$_ct_saved"
        else
            unfunction -- "$_ct_name"
        fi
    }
}

# Stop the script's zshexit hooks: zsh ends the shell after an ERR_EXIT
# exit without them, unless the EXIT action ends it with an `exit` in its
# own list. Those in
# `zshexit_functions`, and those named by the arguments, are removed before
# zsh reaches them; the script's `zshexit` is skipped by
# `_ct_zshexit_first`.
_ct_suppress_script_hooks() {
    emulate -L zsh
    local _ct_h
    _ct_exit_hooks_suppressed=1
    for _ct_h in "${zshexit_functions[@]}" "$@"; do
        [[ "$_ct_h" == _ct_zshexit_hook ]] && continue
        (( ${+functions[$_ct_h]} )) && unfunction -- "$_ct_h"
    done
    return 0
}

# A zshexit hook rather than an EXIT trap. With a DEBUG trap set, as here,
# zsh (5.9, 5.9.1) runs the EXIT trap at the first command after any ZERR
# trap has run, with that command's status, and then not at the real exit.
# A script file holding these six lines
#
#   trap 'print EXIT $?' EXIT
#   trap : DEBUG
#   trap : ZERR
#   false
#   echo mid
#   exit 3
#
# prints "mid", then "EXIT 0", and exits 3. The zshexit hooks run once, at
# the exit, with `$?` set to the exit status (the one the EXIT trap was
# entered with; see "The script's EXIT action"). They also leave the EXIT
# trap free for the script's own use.
#
# Also called first, from the recorder's `zshexit` (`_ct_zshexit_first`);
# it then does nothing when zsh calls it again from `zshexit_functions`.
# It returns 0: zsh gives the next hook the `$?` it gave this one anyway,
# and under ERR_EXIT a hook's non-zero status would end the shell before
# the script's hooks.
# See: https://zsh.sourceforge.io/Doc/Release/Functions.html#Hook-Functions
_ct_zshexit_hook() {
    local _ct_code=$? _ct_id
    local -a _ct_later
    if (( ZSH_SUBSHELL == 0 && ! _ct_exit_probing && ! _ct_options_saved && ! _ct_exit_emitted )); then
        _ct_save_script_options
    fi
    emulate -L zsh
    (( _ct_exit_probing )) && return 0
    if (( ZSH_SUBSHELL > 0 )); then
        # `exit` in a subshell ends only the subshell, inside whatever
        # functions it was in.
        _ct_close_subshell_frames "$_ct_code"
        return 0
    fi
    (( _ct_exit_emitted )) && return 0
    # The last hook, after `_ct_zshexit_first` ran the action and zsh the
    # script's hooks.
    if (( _ct_exit_finish_deferred && ! _ct_in_wrapper )); then
        _ct_exit_finish
        return 0
    fi
    _ct_flush_held_returns_before_exit
    if [[ -n "$_ct_shell_exit_pending" ]] && (( _ct_in_wrapper )); then
        _ct_id=$_ct_shell_exit_pending
        _ct_shell_exit_pending=""
        _ct_stop_recording
        _ct_exit_finish_deferred=1
        _ct_run_exit_action "$_ct_id" "$_ct_code" 1
        return 0
    fi
    if [[ -n "$_ct_shell_exit_pending" ]]; then
        # zsh ran the EXIT trap too early, and the recorder's `zshexit` is
        # not in place: the action runs here, among the hooks.
        _ct_id=$_ct_shell_exit_pending
        _ct_shell_exit_pending=""
        _ct_stop_recording
        {
            _ct_run_exit_action "$_ct_id" "$_ct_code"
        } always {
            # Also after the error that ends the shell with status 1 (see
            # `_ct_exit_action_list`), which, as in the trap, ends the action
            # and the hooks after it.
            emulate -L zsh
            if (( TRY_BLOCK_ERROR )); then
                _ct_exit_action_status=1
            fi
            if [[ -n "$_ct_exit_action_status" ]]; then
                _ct_code=$_ct_exit_action_status
            fi
            _ct_emit_exit "$_ct_code"
            if (( _ct_exit_via_errexit && ! _ct_exit_action_top_exit )); then
                _ct_suppress_script_hooks
            elif (( _ct_exit_via_errexit )); then
                # zsh would have entered the hooks from the action's `exit`.
                _ct_hooks_status=$_ct_code
                _ct_hooks_rerun=1
            fi
        }
        return 0
    fi
    # No EXIT action: zsh runs the hooks after the recorder's entry (the
    # script's own, added with `zshexit_functions+=(...)`) once this one
    # returns, and an `exit` there still sets the status the process exits
    # with. zsh iterates over a copy of the array, so they are run from here
    # instead (`_ct_exit_through_hooks`), where the recorder sees their
    # `exit`, and the EXIT event is written after the last of them.
    _ct_later=("${(@)zshexit_functions[${zshexit_functions[(ie)_ct_zshexit_hook]}+1,-1]}")
    if (( ${#_ct_later} > 0 )); then
        _ct_stop_recording
        _ct_exit_through_hooks "$_ct_code" "${_ct_later[@]}"
        return 0
    fi
    _ct_emit_exit "$_ct_code"
    return 0
}

# For a script without an EXIT action, from the recorder's zshexit hook:
# run the hooks named by the arguments, those after the recorder's in
# `zshexit_functions`, with `$?` at $1, the status the shell is exiting
# with, and then write the EXIT event, with the status the last `exit` of
# a hook set, or $1. An `exit` in a hook ends that hook only, as it does
# natively (see `_ct_exit_continue_action`), and the hooks after it still
# run; but after an `exit` made inside a function, zsh runs only the first
# of them (`_ct_hooks_first_only`). The hooks run under the script's
# options (`_ct_restore_script_options`), as in `_ct_zshexit_first`.
_ct_exit_through_hooks() {
    setopt localoptions noerrexit noerrreturn
    _ct_hooks_status=$1
    shift
    # Not after the script ran off its end: the `exit` the DEBUG trap saw
    # last did not run then. Tested inline, as the other checks on the path
    # of a pending `exit` are (see `_ct_run_script_hooks`).
    _ct_hooks_first_only=$(( _ct_exit_suspect && _ct_exit_suspect_fn && ! _ct_ran_off_end ))
    _ct_exit_action_setup "$_ct_hooks_status"
    _ct_restore_script_options $_ct_hooks_status && :
    _ct_run_script_hooks "$@"
    _ct_exit_finish
}
# Registered before the variable baseline below, so that the recorder's own
# `zshexit_functions` entry is not reported as a variable of the script.
zshexit_functions+=(_ct_zshexit_hook)

# The start of one parameter's line in `typeset -p` output, up to and
# including its name: the declaration keyword, the option flags, the name.
# match[1] is the keyword, match[2] the flags ("-g -i ", "-i16 ", "-Z3 -r "
# or ""), match[4] the name. A flag word is letters followed by an optional
# number: the integer base of `-i` (`-i16`) or the field width of `-Z`, `-L`
# and `-R` (`-Z5`). The type is read from the letters alone. Shared by the
# baseline snapshot and `_ct_capture_variables`, so that the two accept
# exactly the same lines: a line the capture accepts but the baseline skips
# would report an inherited parameter (such as `typeset -i10 COLUMNS=0`) as
# one of the script's.
# See the `typeset -p` output format above `_ct_capture_variables`.
_ct_decl_prefix_re='^(typeset|export) (([-][[:alpha:]]+[[:digit:]]* )*)([_[:alpha:]][_[:alnum:]]*)'

# ---------------------------------------------------------------------------
# Variable capture
# ---------------------------------------------------------------------------
#
# Every step records the variables the script created: each parameter
# visible at that step that is not one of the recorder's (`_ct_*`), not one
# that existed before the script started (`_ct_baseline_vars`), and not one
# of zsh's dynamic ones (`ZSH_*`, `zsh_*`, `MATCH`, `match`, `MBEGIN`,
# `MEND`, `mbegin`, `mend`).
#
# The cost of a step must not grow with the parameters the script did not
# create. A shell starts with two hundred or more of them (its own and the
# environment's), and the recorder's own add as many again. Printing all of
# them with `typeset -p` in a command substitution at every step, and
# parsing every line, made a step cost 15 ms or more, thousands of times a
# step of a loop of arithmetic. So a step lists the names of the parameters
# from the `parameters` hash of the zsh/parameter module, without their
# values, and compares them, as one string, with the list the step before
# saw. Only when they differ does it work out again which of them are the
# script's (`_ct_update_script_names`). Each of those is then read where it
# is, without forking, by the type the same hash gives
# (`_ct_capture_variables`):
#
# - a scalar, an integer in base 10 and a float: its value, which is what
#   the `(Q)` of its `typeset -p` text below gives;
# - an array: `( <elements> )`, each element quoted by the `(q+)` flag,
#   which quotes as `typeset -p` does (bare, `'...'`, or `$'...'` for a
#   control or high byte, and `''` for a `'` under RC_QUOTES);
# - any other (an associative array, whose keys `typeset -p` prints in an
#   order of its own; an integer in another base; a parameter with a width,
#   case or tie attribute; a hidden or special one): `typeset -p` of that
#   name alone, parsed as before (`_ct_capture_declarations`).
#
# Without zsh/parameter, or with `_CT_ZSH_RECORDER_VAR_LISTING=full` (read
# below and then unset; the tests that compare the two ways set it, nothing
# else should), every step parses a `typeset -p` of every parameter.
# See: https://zsh.sourceforge.io/Doc/Release/Zsh-Modules.html#The-zsh_002fparameter-Module
: ${+parameters}
_ct_var_listing=parameters
(( ${+parameters} )) || _ct_var_listing=full
# The `(q+)` flag (zsh 5.3 and later; the recorder supports older zsh):
# probed in a subshell, where an unknown flag is only an error of that
# subshell.
# Without it an array is read from its `typeset -p` text.
_ct_quote_like_typeset=0
if ( _ct_probe=(a 'b c'); [[ "${(j: :)${(@q+)_ct_probe}}" == "a 'b c'" ]] ) 2>/dev/null; then
    _ct_quote_like_typeset=1
fi
# A test that selects one is told which one ran.
if [[ -n "${_CT_ZSH_RECORDER_VAR_LISTING:-}" ]]; then
    [[ "$_CT_ZSH_RECORDER_VAR_LISTING" == full ]] && _ct_var_listing=full
    print -r -- "recorder.zsh: variable listing: $_ct_var_listing" >&2
fi
unset _CT_ZSH_RECORDER_VAR_LISTING

# Snapshot all variable names that exist BEFORE the target script runs.
# Any variable not in this set was created by the user script and should be captured.
# The names `parameters` lists are added to the ones `typeset -p` prints:
# it also lists parameters `typeset -p` does not print yet, zsh/parameter's
# own (`options`, `functions`, `commands`, ...), and none of them is the
# script's. (`typeset -p` prints `options` once something has read it, and
# a full listing of every parameter took it for one of the script's.)
typeset -A _ct_baseline_vars
{
    local _ct_baseline_line
    typeset -p 2>/dev/null | while IFS= read -r _ct_baseline_line; do
        # Match: typeset|export [optional flags] varname[=value]
        if [[ "$_ct_baseline_line" =~ $_ct_decl_prefix_re ]]; then
            _ct_baseline_vars[${match[4]}]=1
        fi
    done
    if (( ${+parameters} )); then
        for _ct_baseline_line in "${(@k)parameters}"; do
            _ct_baseline_vars[$_ct_baseline_line]=1
        done
    fi
}

# The names the last step listed, as one string, and the script's
# parameters worked out from them, in the order `typeset -p` prints them.
_ct_vis_sig=""
typeset -a _ct_script_names

# Work out `_ct_script_names` from the names in $@: the script's parameters,
# sorted by byte, as `typeset -p` sorts them. Only called when the listed
# names changed.
_ct_update_script_names() {
    local _ct_n
    local -a _ct_names
    for _ct_n in "$@"; do
        # A name `typeset -p` could print: not `*`, `#` or `0`.
        [[ "$_ct_n" == [_[:alpha:]]* && "$_ct_n" != *[^_[:alnum:]]* ]] || continue
        [[ "$_ct_n" == _ct_* ]] && continue
        (( ${+_ct_baseline_vars[$_ct_n]} )) && continue
        case "$_ct_n" in
            ZSH_*|zsh_*|MATCH|match|MBEGIN|MEND|mbegin|mend) continue ;;
        esac
        _ct_names+=("$_ct_n")
    done
    # By byte, whatever the script's locale.
    local _ct_non_ascii=0
    () {
        local LC_ALL=C
        _ct_script_names=("${(@o)_ct_names}")
        [[ "${(j::)_ct_names}" == *[^\ -~]* ]] && _ct_non_ascii=1
    }
    (( _ct_non_ascii )) || return 0
    # A name with a byte above 127 (`é=1` in a UTF-8 locale) is not where a
    # byte sort puts it: `typeset -p` compares names as C `char`s, which are
    # signed on some platforms and not on others, and puts a name before
    # its own prefix when the next byte is negative (`aé`, then `a`). Such
    # a script is rare, so its order is taken from `typeset +`, which lists
    # the names without their values in the order `typeset -p` prints them,
    # each as the last word of its line. It forks, but only when the names
    # change.
    local -A _ct_wanted
    local _ct_line
    for _ct_n in "${_ct_names[@]}"; do
        _ct_wanted[$_ct_n]=1
    done
    _ct_script_names=()
    for _ct_line in "${(@f)$(typeset + 2>/dev/null)}"; do
        _ct_n=${_ct_line##* }
        if (( ${+_ct_wanted[$_ct_n]} )); then
            _ct_script_names+=("$_ct_n")
            unset "_ct_wanted[$_ct_n]"
        fi
    done
    # One `typeset +` did not show (it cannot be) still goes in, at the end.
    _ct_script_names+=("${(@k)_ct_wanted}")
}

# Capture the script's variables at this step and emit their VAR events
# (see "Variable capture"). Called after each STEP event.
_ct_capture_variables() {
    if [[ "$_ct_var_listing" == full ]]; then
        _ct_capture_declarations
        return 0
    fi
    local -a _ct_listed
    _ct_listed=("${(@k)parameters}")
    if [[ "${(j: :)_ct_listed}" != "$_ct_vis_sig" ]]; then
        _ct_vis_sig="${(j: :)_ct_listed}"
        _ct_update_script_names "${_ct_listed[@]}"
    fi
    local _ct_n _ct_kind _ct_value _ct_type
    for _ct_n in "${_ct_script_names[@]}"; do
        # The type, without the attributes that change neither the type
        # nor the printed value.
        _ct_kind=${parameters[$_ct_n]-}
        _ct_kind=${${${${_ct_kind//-local/}//-export/}//-readonly/}//-tag/}
        case "$_ct_kind" in
            scalar)
                _ct_value=${(P)_ct_n}
                _ct_type=s
                ;;
            integer)
                # `typeset -p` prints an integer in base 10; one in another
                # base expands as `16#FF`.
                _ct_value=${(P)_ct_n}
                if [[ "$_ct_value" == *\#* ]]; then
                    _ct_capture_declarations "$_ct_n"
                    continue
                fi
                _ct_type=i
                ;;
            float)
                _ct_value=${(P)_ct_n}
                _ct_type=F
                ;;
            array)
                if (( ! _ct_quote_like_typeset )); then
                    _ct_capture_declarations "$_ct_n"
                    continue
                fi
                _ct_value="( ${(j: :)${(@q+)${(@P)_ct_n}}} )"
                _ct_type=a
                ;;
            '')
                # Gone since it was listed (a local of a function that has
                # returned).
                continue
                ;;
            *)
                _ct_capture_declarations "$_ct_n"
                continue
                ;;
        esac
        _ct_inline_quote "$_ct_value"
        printf 'VAR name=%s value=%s type=%s\n' "$_ct_n" "$_ct_qv" "$_ct_type" >&$_ct_events_fd
    done
    return 0
}

# Emit the VAR events of the script's parameters named in $@, or of all of
# them with no argument, from their `typeset -p` text: the way a step takes
# a parameter `_ct_capture_variables` does not read itself, and the way
# every step takes all of them under the `full` listing (see "Variable
# capture"). It forks, for the command substitution; zsh, unlike Bash
# before 5.1, keeps a pipeline's statuses when its DEBUG trap does.
# Only captures variables NOT in the baseline snapshot (i.e., user-created variables).
#
# Zsh typeset -p output format (may include -g flag when called from functions):
#   typeset name=value                    (string, no flags)
#   typeset -g name=value                 (global, string)
#   typeset -i name=value                 (integer)
#   typeset -g -i name=value              (global integer)
#   typeset -F name=value                 (float, fixed-point)
#   typeset -E name=value                 (float, scientific)
#   typeset -a name=( ... )              (indexed array)
#   typeset -A name=( [k]=v ... )        (associative array)
#   typeset -g -a name=( ... )           (global array)
#
# A flag word may end in a number, the integer base of -i or the field width
# of -Z, -L and -R; other flags follow as separate words (zsh 5.9.1):
#   typeset -i16 name=255                 (integer, base 16; value in decimal)
#   typeset -i10 name=value               (integer, how zsh's own are printed)
#   typeset -Z5 name=42                   (zero-filled string; the value as
#                                          assigned, though $name is 00042)
#   typeset -L3 name=value                (left-justified string)
#   typeset -R4 name=value                (right-justified string)
#   typeset -Z3 -r name=value             (typeset -rZ3)
#   typeset -L4 -Z4 name=value            (typeset -L4 -Z4)
#   typeset -i2 name=value                (typeset -gi2 in a function)
#
# An exported scalar parameter is printed with the keyword `export` instead
# of `typeset`, and without the -x flag (zsh 5.9, 5.9.1):
#   export name=value                     (export name=value, or
#                                          typeset -gx name=value in a function)
#   export -i name=value                  (exported integer)
#   export -F name=value                  (exported float)
#   export -i16 name=value                (exported integer, base 16)
#   export -Z4 name=value                 (typeset -gxZ4 in a function)
# An exported array keeps the keyword: `typeset -ax name=( ... )`.
# See `typeset -p` under "typeset" in
# https://zsh.sourceforge.io/Doc/Release/Shell-Builtin-Commands.html
#
# Regex: ^(typeset|export) ((-flag )*)name=value ($_ct_decl_prefix_re, then
# `=value`)
_ct_capture_declarations() {
    local _ct_decl_output
    if (( $# )); then
        # A name gone since it was listed is reported and left out.
        _ct_decl_output=$(typeset -p -- "$@" 2>/dev/null)
    else
        _ct_decl_output=$(typeset -p 2>/dev/null) || return
    fi

    # One element per line, read in place: a here-string (`<<<`) would
    # write the text to a temporary file at every step.
    local _ct_decl_line
    for _ct_decl_line in "${(@f)_ct_decl_output}"; do
        # Skip empty lines
        [[ -z "$_ct_decl_line" ]] && continue
        # The recorder's own parameters, most of the listing, are skipped
        # with a pattern before the regular expressions below, which cost
        # far more: a line of one names it after its flags, with a space
        # before it. A line that only holds " _ct_" in a value goes on to
        # the full test.
        if [[ "$_ct_decl_line" == (typeset|export)\ *_ct_* &&
              "${${_ct_decl_line%%=*}##* }" == _ct_* ]]; then
            continue
        fi

        local _ct_flags_raw=""
        local _ct_varname=""
        local _ct_has_value=0
        local _ct_raw_value=""

        # Match: typeset|export [optional flags] name=value
        if [[ "$_ct_decl_line" =~ "${_ct_decl_prefix_re}=(.*)" ]]; then
            _ct_flags_raw="${match[2]}"
            _ct_varname="${match[4]}"
            _ct_raw_value="${match[5]}"
            _ct_has_value=1
        elif [[ "$_ct_decl_line" =~ $_ct_decl_prefix_re ]]; then
            _ct_flags_raw="${match[2]}"
            _ct_varname="${match[4]}"
        else
            continue
        fi

        # Skip internal recorder variables
        [[ "$_ct_varname" == _ct_* ]] && continue
        # Skip any variable that existed before the user script was sourced
        (( ${+_ct_baseline_vars[$_ct_varname]} )) && continue
        # Skip zsh special variables that may be created dynamically
        [[ "$_ct_varname" == ZSH_* ]] && continue
        [[ "$_ct_varname" == zsh_* ]] && continue
        [[ "$_ct_varname" == MATCH ]] && continue
        [[ "$_ct_varname" == match ]] && continue
        [[ "$_ct_varname" == MBEGIN ]] && continue
        [[ "$_ct_varname" == MEND ]] && continue
        [[ "$_ct_varname" == mbegin ]] && continue
        [[ "$_ct_varname" == mend ]] && continue

        # Determine type flag from the combined flags string
        # Flags string looks like "-g -i ", "-a ", "-i16 ", "-Z3 -r " or "".
        # Each pattern anchors on the dash, so a width or base after the
        # letter does not change the match: "-i16 " is integer, "-Z5 " is
        # none of these and stays a string.
        local _ct_type_flag="s"
        if [[ "$_ct_flags_raw" == *-A* ]]; then
            _ct_type_flag="A"
        elif [[ "$_ct_flags_raw" == *-a* ]]; then
            _ct_type_flag="a"
        elif [[ "$_ct_flags_raw" == *-i* ]]; then
            _ct_type_flag="i"
        elif [[ "$_ct_flags_raw" == *-F* ]] || [[ "$_ct_flags_raw" == *-E* ]]; then
            _ct_type_flag="F"
        fi

        # The value, from the text `typeset -p` printed after the `=`.
        local _ct_value=""
        if (( _ct_has_value )); then
            if [[ "$_ct_type_flag" == [aA] ]]; then
                # An array is recorded as its printed text (the trace bridge
                # stores it as a String), with one pair of outer quotes
                # removed if it has them.
                _ct_value="$_ct_raw_value"
                if [[ "$_ct_value" == \'*\' ]]; then
                    _ct_value="${_ct_value:1:${#_ct_value}-2}"
                elif [[ "$_ct_value" == \"*\" ]]; then
                    _ct_value="${_ct_value:1:${#_ct_value}-2}"
                fi
            else
                # Any other parameter: the printed text with its quoting
                # removed as zsh removes it (the `(Q)` flag), which undoes
                # every form `typeset -p` prints, `'...'` with `'\''` for a
                # single quote, `$'...'` with `\n`, `\C-M` or `\M-\C-@`
                # for control and high bytes, and a bare word. The value is
                # the variable's, byte for byte, and it is the text as
                # assigned, not as `$name` expands: `typeset -Z5 z=42` is
                # recorded as `42`, not `00042`.
                # See: https://zsh.sourceforge.io/Doc/Release/Expansion.html#Parameter-Expansion-Flags
                _ct_value="${(Q)_ct_raw_value}"
            fi
        fi

        # Inline quoting (no subshell) - sets _ct_qv
        _ct_inline_quote "$_ct_value"
        printf 'VAR name=%s value=%s type=%s\n' "$_ct_varname" "$_ct_qv" "$_ct_type_flag" >&$_ct_events_fd
    done
}

# ---------------------------------------------------------------------------
# Traps set by the script
# ---------------------------------------------------------------------------
# The recorder works through its DEBUG and ZERR traps and the EXIT trap it
# sets in every function it records, and zsh has one trap per condition (and
# per function, for EXIT): a `trap` command of the script would replace the
# recorder's, and the recording would go on silently without the events it
# produces.
#
# So `trap` is an alias, defined just before the script is sourced, for
# `source trap-shim.zsh --ct-trap`. Sourcing, unlike calling a function,
# does not open a function scope, so the shim's `builtin trap` commands set
# their traps exactly where the script's `trap` would: an EXIT trap in a
# function is that function's, and LOCAL_TRAPS restores a trap set in a
# function when it returns, natively. (A shell function cannot do this:
# the EXIT trap it set would be its own.)
# See: https://zsh.sourceforge.io/Doc/Release/Shell-Builtin-Commands.html#index-trap
#      https://zsh.sourceforge.io/Doc/Release/Options.html#index-LOCALTRAPS
#
# For DEBUG, ZERR (and its alias ERR) and the EXIT trap of a function the
# recorder records, the shim does not replace the recorder's trap: it
# installs the recorder's action followed by the script's
# (`_ct_compose_trap`). The script's action is part of the trap's list
# itself, so it runs in the environment of the interrupted command, as a
# list trap does: LINENO, the positional parameters, `return` and the
# DEBUG trap's `setopt errexit` (skip the command) all mean what they mean
# without the recorder. Every other trap goes to the builtin unchanged.
#
# A function-form trap (`TRAPZERR() { ... }`) replaces a trap by being
# defined, which no alias can see. A TRAPZERR or TRAPERR is adopted by the
# next DEBUG trap: moved to another name, which the recorder's ZERR trap
# then calls (`_ct_adopt_defined_trap_function`). A TRAPDEBUG would replace
# the DEBUG trap itself, and a TRAPEXIT the function's EXIT trap, before
# that: the DEBUG trap sees the definition coming in ZSH_DEBUG_CMD, skips it
# (`setopt errexit` in a DEBUG trap skips the command) and defines the same
# function under another name instead (`_ct_adopt_trap_function`).
#
# Listing (`trap`) shows the script its own actions and functions, and
# hides the recorder's. Each composed action carries the line
# `: ct-script-trap <id>`, which names the script's action in
# `_ct_script_trap_src` (or its function in `_ct_script_trap_fn`), so the
# listing works from what zsh really has, even after LOCAL_TRAPS restored
# an older trap.
#
# What the script can still tell apart:
#
# - `builtin trap`, `command trap`, a quoted `\trap`, `unalias trap`, or a
#   function or alias of its own named `trap` bypass the alias, as does a
#   function-form trap defined in a way the DEBUG trap does not see
#   (`eval 'TRAPZERR() { ... }'`). A trap of the recorder's replaced that
#   way is reported at exit (`_ct_report_replaced_traps`).
# - `alias` lists the `trap` alias. The script's function-form traps have
#   other names, so `functions TRAPZERR` finds nothing; `unfunction` of
#   such names only (`unfunction TRAPZERR`) is recognised and resets the
#   script's trap, any other form removes the recorder's and is reported.
# - Skipping a definition (TRAPDEBUG, TRAPEXIT) or an `unfunction` leaves
#   `$?` at the status before it, where zsh would give 0.
# - A function-form trap that returns non-zero no longer makes zsh "behave
#   as interrupted": the recorder's list trap calls it, and its status is
#   only a status.
# - zsh lists a trap's action as it reconstructs it from the parsed code;
#   the shim lists the script's action reconstructed the same way.
# See: https://zsh.sourceforge.io/Doc/Release/Functions.html#Trap-Functions

# The result of the helper functions below that return a string.
#
# The helpers run in the script's shell, outside any trap when the shim
# calls them, so under the script's ERR_EXIT a failing command in one of
# them would end the script: they test with conditions and `||` / `&&`
# lists, count with `x=$(( x + 1 ))` (an `(( ))` that evaluates to 0
# fails), and end with a command that succeeds.
_ct_reply=""

# The `trap` shim, beside this file, and the alias text that runs it.
#
# recorder.zsh defines `alias trap="source <the shim> --ct-trap"` before it
# sources the recorded script, so every `trap ...` of the script runs the
# shim with `--ct-trap` and the `trap` arguments as its positional
# parameters. (The marker keeps a bare `trap`, which passes no arguments,
# from seeing the caller's positional parameters instead.) See "Traps set
# by the script".
#
# The shim is sourced, not called, so its `builtin trap` commands run in
# the scope of the command that called `trap`: an EXIT trap set in a
# function is that function's, and LOCAL_TRAPS behaves natively. The work
# that needs no particular scope is done by this file's functions; only
# the `builtin trap` calls themselves are made there, at the shim's top
# level. Its variables are globals the recorder declared, so that nothing
# there creates a variable in the script's scope.
#
# Its commands are not recorded: the recorder's DEBUG and ZERR traps leave
# the shim out (`_ct_is_recorder_file`). Its status is the `trap` status.
#
# The shim holds no blank or comment-only line and does not end with
# `return`: after an `exit` made inside a function, zsh (5.9) ends a file
# sourced from a zshexit hook at its first such line or at a `return`, and
# the function that sourced it with it. Its comments are kept here instead:
# - `_ct_shim_b` is the first subscript of an array in the script's
#   options: KSH_ARRAYS makes it 0. The recorder's functions run in their
#   own options; the shim runs in the script's.
# - `_ct_shim_caller` is where the script called `trap` ("<function or
#   file>:<line>"), for the builtin's error messages
#   (`_ct_trap_report_error`).
# - For `list`, the listing must be written by this shell, at the script's
#   scope (it includes a function's own EXIT trap); without a temporary
#   file for it, zsh's listing is shown as it is.
# - For `apply`, each operation is its argument count followed by its
#   arguments.
# See: https://zsh.sourceforge.io/Doc/Release/Shell-Builtin-Commands.html#index-trap
#      https://zsh.sourceforge.io/Doc/Release/Options.html#index-KSHARRAYS
_ct_shim_path="${_ct_recorder_path:h}/trap-shim.zsh"
_ct_trap_alias_text="source ${(q)_ct_shim_path} --ct-trap"

# The script's trap actions, by the id their composed action carries: the
# action as zsh reconstructs it (`_ct_script_trap_src`) or, for a
# function-form trap, the name the script defined (`_ct_script_trap_fn`;
# the function itself is `_ct_script_trapfn_<id>`).
typeset -A _ct_script_trap_src _ct_script_trap_fn _ct_script_trap_text
_ct_script_trap_next=0

# The number zsh passes a function-form trap as `$1`, by condition. For
# ZERR and DEBUG it is zsh's own numbering past the real signals, not their
# position in $signals (zsh 5.9 on Linux passes 32 and 33), so it is
# measured here, by two trap functions run once before the recorder installs
# its own traps: no subshell, and no trap runs inside another.
typeset -A _ct_trap_signal_numbers
_ct_trap_signal_numbers[EXIT]=0
TRAPZERR() { _ct_trap_signal_numbers[ZERR]=$1; }
false
unfunction TRAPZERR
TRAPDEBUG() { _ct_trap_signal_numbers[DEBUG]=$1; unfunction TRAPDEBUG; }
:

# Set by the recorder's part of each trap: whether the script's action runs
# this time (1) or not (0), and the `$?` it runs with.
_ct_run_script_DEBUG=0
_ct_run_script_ZERR=0
_ct_run_script_EXIT=0
_ct_script_status_DEBUG=0
_ct_script_status_ZERR=0
_ct_script_status_EXIT=0
_ct_debug_entry_status=0

# Set by the DEBUG trap when it adopted a function-form trap: the end of the
# DEBUG action skips the definition, and the condition it was for.
_ct_skip_next_command=0
_ct_adopted_condition=""
_ct_trap_compose=""

# The ZERR trap found the shell about to exit under ERR_EXIT.
_ct_zerr_exits=0

# Set by the DEBUG trap when the definition it skips will make zsh run the
# ZERR trap.
_ct_ignore_next_zerr=0
_ct_unfunction_name=""

# Set by the ZERR trap when the failure is the recorder's own (a skipped
# definition, see the DEBUG trap): neither recorded nor the script's.
_ct_zerr_ignored=0

# Whether zsh's ZERR flag would be set without the recorder: the script's
# ZERR action ran for the last command, and no command has started since
# (the DEBUG trap clears it, and a ZERR the script's action does not run
# for leaves it clear). `_ct_keep_zerr_done` passes the decision of
# `_ct_function_returned` to `_ct_function_trap_end`.
_ct_zerr_done=0
_ct_keep_zerr_done=0
_ct_errexit_here=0

# A function's EXIT trap that zsh ran before the function returned, and so
# took away: the funcstack depth (0 when there is none) and the name of the
# function.
#
# zsh (5.9) keeps its ZERR flag (`donetrap`) in `execlist`'s `exiting`
# argument while it runs the DEBUG trap, and does not put the argument
# back; at the end of the list, `exiting` set runs the EXIT trap there and
# then clears it (Src/exec.c). So with a DEBUG trap set, a list in which
# the ZERR trap ran for one command and another command follows runs the
# function's EXIT trap at its end, inside the function. The recorder's
# DEBUG and ZERR traps are always set, so under the recorder this happens
# also to a script that sets neither trap: for one, at the end of the
# `always` block of a function whose try block failed
# (`{ false } always { ... }`), after which an ERR_RETURN return of the
# function ran no EXIT trap of the recorder's. Its commands are what clears the ZERR flag the recorder's
# ZERR trap set for the failure (see `_ct_function_returned`): without them
# the caller saw it set, and neither ran ZERR nor applied ERR_RETURN or
# ERR_EXIT for the function's status. `_ct_function_returned` notes the
# early run here, and the function's next DEBUG or ZERR trap sets the trap
# again (`_ct_fn_exit_trap_due`), for the function's real return.
# See: https://zsh.sourceforge.io/Doc/Release/Options.html#index-ERRRETURN
_ct_fn_exit_lost_depth=0
_ct_fn_exit_lost_name=""

# State of the shim and of the trap listing. Declared here, global, so that
# the shim's assignments, which run in the scope of whatever function the
# script called `trap` from, neither create nor warn about globals
# (WARN_CREATE_GLOBAL).
typeset -ga _ct_trap_ops _ct_trap_listing
_ct_trap_mode=""
_ct_shim_i=0
_ct_shim_n=0
_ct_shim_rc=0
_ct_shim_b=1
_ct_trap_tmp=""
_ct_trap_tmp_count=0
_ct_trap_fd=""

# The per-function EXIT trap the DEBUG trap sets with each CALL (see "Open
# frames"). Its first word is how the recorder recognises it as its own.
# `_ct_fn_exit_action` is the recorder's part, which runs before a script
# EXIT action composed with it; `_ct_fn_exit_trap` is the whole trap without
# one, which ends with `_ct_function_trap_end` (see `_ct_compose_trap`).
_ct_fn_exit_action='_ct_function_returned $? ${#funcstack[@]}'
_ct_fn_exit_trap="${_ct_fn_exit_action}"$'\n_ct_function_trap_end'

# The recorder's part of a function's EXIT trap composed with a script EXIT
# action (`_ct_compose_trap`). Entered with a non-zero status, the status
# of a function that returned, it is `_ct_fn_exit_action` followed by
# `_ct_note_exit_action_zerr`, and the action runs in the `case` arm 1.
# Entered with `$?` 0, as it is while an `exit` may be pending, it calls no
# function (see `_ct_deferred_fn_returns`): it does what those two do for
# status 0, except closing the frame, which the `case` arm 2 does after
# the action. For status 0 zsh's ZERR flag is never used, so commands after
# the action change nothing the script can see.
# It is plain list code in the script's environment: it only assigns
# parameters the recorder declared and tests with conditions, which
# neither run ZERR nor end an ERR_EXIT shell, under any option the script
# may have set. Its first word is how the recorder recognises it as its own
# (`_ct_is_recorder_action`).
_ct_fn_exit_composed_prefix='_ct_fn_exit_status=$?
if (( _ct_fn_exit_status == 0 )); then
_ct_deferred_fn_returns+=("0 ${#funcstack[@]} ${funcstack[@]:0:1}")
_ct_run_script_EXIT=2
_ct_script_status_EXIT=0
_ct_keep_zerr_done=0
_ct_zerr_done=0
else
_ct_function_returned $_ct_fn_exit_status ${#funcstack[@]}
_ct_note_exit_action_zerr "$_ct_script_status_EXIT"
fi'

# Whether file $1 is the recorder's own, the shim, or no file at all: no
# command there is a script command.
_ct_is_recorder_file() {
    [[ -z "$1" || "$1" == "$_ct_recorder_path" ||
       "$1" == "$_ct_recorder_path_as_run" || "$1" == "$_ct_shim_path" ]]
}

# Set `$?` to $1 for the next command. Called as `_ct_set_status N && :`:
# a failing command that is not the last of an AND list neither runs the
# ZERR trap nor ends an ERR_EXIT shell, and the list leaves `$?` at N.
# See: https://zsh.sourceforge.io/Doc/Release/Options.html#index-ERREXIT
_ct_set_status() {
    return "$1"
}

# Whether the script's code that the recorder is working for runs at the
# level of the shell itself, in the recorder's own shell: in no function,
# so that an EXIT trap set there is the shell's. $1 is the number of the
# innermost function levels that are the recorder's own, this function's
# included (2 for a function called by the shim or by a trap). Sourced
# files, `eval` and traps open no function level.
# See: https://zsh.sourceforge.io/Doc/Release/Parameters.html#index-zsh_005feval_005fcontext
_ct_at_shell_level() {
    emulate -L zsh
    (( ZSH_SUBSHELL == 0 )) || return 1
    local -a _ct_t_ctx
    _ct_t_ctx=("${(@)zsh_eval_context[1,-$(( $1 + 1 ))]}")
    (( ${_ct_t_ctx[(I)shfunc]} == 0 ))
}

# Whether the innermost frame the recorder has open is a function at
# funcstack depth $1 opened in this shell: one that has the recorder's
# per-function EXIT trap. A subshell inherits the frame but not the trap
# (zsh resets EXIT in subshells).
_ct_in_tracked_function() {
    (( _ct_frames_subshell == ZSH_SUBSHELL &&
       ${#_ct_frame_depths} > _ct_subshell_base &&
       _ct_frame_depths[-1] == $1 )) && [[ "${_ct_frame_kinds[-1]}" == f ]]
}

# The condition name the recorder keeps for itself that signal spec $1 names
# (DEBUG, ZERR, ERR or EXIT, with or without SIG, or 0 for EXIT), in _ct_reply;
# returns 1 for any other. Whether EXIT is the recorder's depends on where
# the trap is set (`_ct_in_tracked_function`).
_ct_trap_condition() {
    emulate -L zsh
    local _ct_t_name="${1#SIG}"
    [[ "$1" == 0 ]] && _ct_t_name=EXIT
    case "$_ct_t_name" in
        DEBUG | ZERR | ERR | EXIT) _ct_reply="$_ct_t_name"; return 0 ;;
    esac
    return 1
}

# Whether $1 is a signal spec zsh accepts: a number, or a name in $signals
# (or ERR, or one of the alternative names `kill` lists), with or without SIG.
_ct_is_signal_spec() {
    emulate -L zsh
    [[ "$1" == <-> ]] && (( $1 < ${#signals} )) && return 0
    local _ct_t_name="${1#SIG}"
    (( ${signals[(Ie)$_ct_t_name]} )) && return 0
    [[ "$_ct_t_name" == (ERR|CLD|POLL|IOT) ]]
}

# The recorder's own part of the trap for condition $1, in _ct_reply: the
# action that runs before the script's (`_ct_recorder_trap_prefix`) and the
# commands that end every composed action (`_ct_recorder_trap_suffix`).
_ct_recorder_trap_prefix() {
    case "$1" in
        DEBUG) _ct_reply="$_ct_debug_action" ;;
        ZERR | ERR) _ct_reply="$_ct_zerr_action" ;;
        EXIT) _ct_reply="$_ct_fn_exit_action" ;;
    esac
}
_ct_recorder_trap_suffix() {
    case "$1" in
        # Skip a function-form trap definition the DEBUG trap adopted. In
        # the list itself: `setopt` in a function would be undone by a
        # script that runs with LOCAL_OPTIONS.
        DEBUG) _ct_reply=$'\n(( _ct_skip_next_command )) && { _ct_skip_next_command=0; setopt errexit; }' ;;
        ZERR | ERR) _ct_reply=$'\n_ct_zerr_finish' ;;
        # Only without a script action (`_ct_compose_trap`): a script action
        # ends the trap with its own last command, whose status decides
        # zsh's ZERR flag as it does without the recorder.
        EXIT) _ct_reply=$'\n_ct_function_trap_end' ;;
        *) _ct_reply="" ;;
    esac
}

# Whether action $2, as zsh lists it for condition $1, is one the recorder
# installed: its first command is the recorder's (see `_ct_debug_action`).
_ct_is_recorder_action() {
    case "$1" in
        DEBUG) [[ "$2" == '_ct_debug_entry_status=$?'* || "$2" == '(( ${TRY_BLOCK_ERROR:-0} > 0 ))'* ]] ;;
        ZERR | ERR) [[ "$2" == '_ct_zerr_status=$?'* || "$2" == '_ct_exit_action_failed '* ]] ;;
        EXIT) [[ "$2" == '_ct_function_returned '* || "$2" == '_ct_fn_exit_status=$?'* ||
                 "$2" == '_ct_shell_exit_status=$?'* ]] ;;
        *) return 1 ;;
    esac
}

# The trap action to install for condition $1, in _ct_reply: the recorder's
# part and, when $2 names a script action (an id), that action, run only
# when the recorder's part says so (`_ct_run_script_<cond>`), with `$?` set
# back to the status the trap was entered with.
_ct_compose_trap() {
    emulate -L zsh
    local _ct_t_cond="$1" _ct_t_id="${2:-}" _ct_t_key="$1" _ct_t_body _ct_t_prefix
    local _ct_t_arms=""
    [[ "$_ct_t_key" == ERR ]] && _ct_t_key=ZERR
    # The EXIT trap of the shell itself (see "The script's EXIT action"):
    # it only notes the action for the zshexit hook, which runs it. Without
    # an action there is nothing to install (`_ct_trap_plan` resets it).
    if [[ "$_ct_t_cond" == SHELL_EXIT ]]; then
        # Without the recorder's functions (a script that removed them all),
        # the action runs here, in the trap, with the status the trap was
        # entered with, as it would without the recorder.
        if (( ${+_ct_script_trap_fn[$_ct_t_id]} )); then
            _ct_t_body="_ct_script_trapfn_${_ct_t_id} 0"
        else
            _ct_t_body="${_ct_script_trap_src[$_ct_t_id]}"
        fi
        # On an ERR_EXIT exit (`_ct_zerr_finish`), the `exit` that runs the
        # zshexit hooks: in the trap's own list, not in a function, so that
        # it ends the shell at once, and as the body of an `if`, not the
        # right side of `&&`, where zsh would suppress ERR_EXIT for the
        # hooks it runs.
        _ct_reply="_ct_shell_exit_status=\$?
_ct_shell_exit_trap \$_ct_shell_exit_status ${_ct_t_id} \"\$0\" \"\${(%):-%N}\" \$LINENO \"\$@\" 2>/dev/null || {
( exit \$_ct_shell_exit_status )
${_ct_t_body}
}
: ct-script-trap ${_ct_t_id}
if (( _ct_exit_via_errexit )); then builtin exit \"\$_ct_zerr_status\"; fi"
        return 0
    fi
    _ct_recorder_trap_prefix "$_ct_t_cond"
    _ct_t_prefix="$_ct_reply"
    _ct_recorder_trap_suffix "$_ct_t_cond"
    if [[ -z "$_ct_t_id" ]]; then
        _ct_reply="${_ct_t_prefix}${_ct_reply}"
        return 0
    fi
    if (( ${+_ct_script_trap_fn[$_ct_t_id]} )); then
        _ct_trap_signal_number "$_ct_t_key"
        _ct_t_body="_ct_script_trapfn_${_ct_t_id} ${_ct_reply}"
        _ct_recorder_trap_suffix "$_ct_t_cond"
    else
        _ct_t_body="${_ct_script_trap_src[$_ct_t_id]}"
    fi
    # A script EXIT action's last command, not the recorder's, ends the
    # trap, and so decides zsh's ZERR flag after it: the recorder's suffix
    # is left out, and `_ct_function_returned` keeps nothing for it (see
    # `_ct_note_exit_action_zerr`). Entered with `$?` 0, the trap runs the
    # action in arm 2, which calls no function before it and closes the
    # frame after it (`_ct_fn_exit_composed_prefix`).
    if [[ "$_ct_t_key" == EXIT ]]; then
        _ct_t_prefix="$_ct_fn_exit_composed_prefix"
        _ct_t_arms="
(2) :
${_ct_t_body}
_ct_run_deferred_fn_returns
;;"
        _ct_reply=""
    fi
    # Only with a script ZERR action does zsh mark the ZERR done for a
    # failing command; the recorder's part says whether this ZERR is one
    # the script's action runs for (see `_ct_zerr_done`).
    [[ "$_ct_t_key" == ZERR ]] && _ct_t_prefix+=$'\n_ct_zerr_done=$_ct_run_script_ZERR'
    _ct_reply="${_ct_t_prefix}
: ct-script-trap ${_ct_t_id}
case \$_ct_run_script_${_ct_t_key} in
(1) _ct_set_status \"\$_ct_script_status_${_ct_t_key}\" && :
${_ct_t_body}
;;${_ct_t_arms}
esac${_ct_reply}"
}

# Register the script's list action $1, as zsh reconstructs it, and set
# _ct_reply to its id. The reconstruction is the body of a function defined
# with it, less the one tab zsh indents a body with (the same text `trap`
# lists). An action that does not parse is kept as it is: the builtin then
# refuses the composed action with zsh's own message.
_ct_register_script_trap() {
    emulate -L zsh
    local _ct_t_text="$1"
    if { functions[_ct_trap_reconstruct]="$1" } 2>/dev/null; then
        local -a _ct_t_lines
        _ct_t_lines=("${(@f)functions[_ct_trap_reconstruct]}")
        _ct_t_text="${(F)${(@)_ct_t_lines#$'\t'}}"
        unfunction _ct_trap_reconstruct
    fi
    _ct_script_trap_next=$(( _ct_script_trap_next + 1 ))
    _ct_script_trap_src[$_ct_script_trap_next]="$_ct_t_text"
    _ct_script_trap_text[$_ct_script_trap_next]="$1"
    _ct_reply=$_ct_script_trap_next
}

# Adopt the function-form trap TRAP$1 whose definition, as zsh reconstructs
# it, is $2: define it as `_ct_script_trapfn_<id>` and set _ct_reply to the
# composed action for its condition, and `_ct_adopted_condition` to that
# condition. TRAPERR is TRAPZERR's alias. $3, when given, is the condition
# the recorder composes the trap for: SHELL_EXIT for a TRAPEXIT of the
# shell itself (see "The script's EXIT action").
_ct_adopt_trap_function() {
    local _ct_t_name="TRAP$1" _ct_t_cond="$1" _ct_t_compose="${3:-$1}"
    [[ "$_ct_t_cond" == ERR ]] && _ct_t_cond=ZERR
    [[ "$_ct_t_compose" == ERR ]] && _ct_t_compose=ZERR
    local _ct_t_id=$(( _ct_script_trap_next + 1 ))
    eval "_ct_script_trapfn_${_ct_t_id}${2#$_ct_t_name}" 2>/dev/null || return 1
    _ct_script_trap_next=$_ct_t_id
    _ct_script_trap_fn[$_ct_t_id]="$_ct_t_name"
    _ct_adopted_condition="$_ct_t_cond"
    if [[ "$_ct_t_compose" == SHELL_EXIT ]]; then
        _ct_shell_exit_set=1
        _ct_shell_exit_pending=""
        _ct_shell_exit_id=""
    fi
    _ct_compose_trap "$_ct_t_compose" "$_ct_t_id"
}

# Adopt the TRAPZERR or TRAPERR the script has defined: move it to
# `_ct_script_trapfn_<id>` (removing the function removes the trap it set)
# and set `_ct_reply` to the composed ZERR action that calls it.
_ct_adopt_defined_trap_function() {
    local _ct_t_name
    for _ct_t_name in TRAPZERR TRAPERR; do
        (( ${+functions[$_ct_t_name]} )) || continue
        _ct_script_trap_next=$(( _ct_script_trap_next + 1 ))
        functions[_ct_script_trapfn_${_ct_script_trap_next}]="${functions[$_ct_t_name]}"
        unfunction "$_ct_t_name"
        _ct_script_trap_fn[$_ct_script_trap_next]="$_ct_t_name"
        _ct_compose_trap ZERR "$_ct_script_trap_next"
        return 0
    done
    return 1
}

# The number zsh passes a function-form trap for condition $1 as `$1`, in
# `_ct_reply` (see `_ct_trap_signal_numbers`).
_ct_trap_signal_number() {
    _ct_reply="${_ct_trap_signal_numbers[$1]:-0}"
}


# Open a temporary file for `builtin trap`'s listing, which must be written
# by the shell itself: a command substitution is a subshell, where zsh
# resets the traps. The file is created exclusively and readable only by
# its owner, with `sysopen`, so no external command runs. Returns 1 when it
# cannot be created.
# See: https://zsh.sourceforge.io/Doc/Release/Zsh-Modules.html#The-zsh_002fsystem-Module
_ct_trap_listing_open() {
    emulate -L zsh
    (( ${+builtins[sysopen]} )) || return 1
    local _ct_t_try
    for _ct_t_try in 1 2 3 4 5 6 7 8; do
        _ct_trap_tmp_count=$(( _ct_trap_tmp_count + 1 ))
        _ct_trap_tmp="${TMPDIR:-/tmp}/ct-zsh-trap.$$.${_ct_trap_tmp_count}"
        sysopen -w -o creat,excl -m 600 -u _ct_trap_fd "$_ct_trap_tmp" 2>/dev/null && return 0
    done
    _ct_trap_tmp=""
    return 1
}

# Set `_ct_trap_listing` to the lines of listing $1: none for an empty one.
_ct_trap_set_listing() {
    emulate -L zsh
    _ct_trap_listing=()
    [[ -z "$1" ]] || _ct_trap_listing=("${(@f)1}")
}

# Close the listing file and read it into `_ct_trap_listing`, one line per
# element, and remove it.
_ct_trap_listing_read() {
    emulate -L zsh
    exec {_ct_trap_fd}>&-
    _ct_trap_set_listing "$(<"$_ct_trap_tmp")"
    if (( ${+builtins[zf_rm]} )); then
        zf_rm -f -- "$_ct_trap_tmp"
    else
        command rm -f -- "$_ct_trap_tmp"
    fi
    _ct_trap_tmp=""
}

# Print `_ct_trap_listing`, zsh's own listing, as the script would see it
# without the recorder: each trap of the recorder's is left out, or replaced
# by the script's action it carries.
_ct_trap_print_listing() {
    emulate -L zsh
    local _ct_t_line _ct_t_action _ct_t_id
    local -a _ct_t_words
    local _ct_t_id_re=$'(^|\n)[[:space:]]*: ct-script-trap ([0-9]+)'
    # Inside the EXIT action, run by the zshexit hook: zsh lists the EXIT
    # trap it runs, or what the action set in its place, and the DEBUG and
    # ZERR traps the action set (see `_ct_trap_plan`), in zsh's order:
    # EXIT first, ZERR and DEBUG last.
    if (( _ct_exit_action_running && ${+_ct_exit_action_traps[EXIT]} )); then
        _ct_print_script_trap "${_ct_exit_action_traps[EXIT]}" EXIT
    fi
    for _ct_t_line in "${_ct_trap_listing[@]}"; do
        if [[ "$_ct_t_line" == "trap -- "*" "(DEBUG|ZERR|ERR|EXIT) ]]; then
            _ct_t_words=(${(z)_ct_t_line})
            _ct_t_action="${(Q)_ct_t_words[3]}"
            if _ct_is_recorder_action "${_ct_t_words[-1]}" "$_ct_t_action"; then
                if [[ "$_ct_t_action" =~ $_ct_t_id_re ]]; then
                    _ct_print_script_trap "${match[2]}" "${_ct_t_words[-1]}"
                fi
                continue
            fi
        fi
        print -r -- "$_ct_t_line"
    done
    if (( _ct_exit_action_running )); then
        local _ct_t_cond
        for _ct_t_cond in ZERR DEBUG; do
            if (( ${+_ct_exit_action_traps[$_ct_t_cond]} )); then
                _ct_print_script_trap "${_ct_exit_action_traps[$_ct_t_cond]}" "$_ct_t_cond"
            fi
        done
    fi
}

# Print the script's trap with id $1 for condition $2 the way zsh lists it:
# a list action as `trap -- <action> <cond>`, a function-form trap as its
# definition under the name the script gave it.
_ct_print_script_trap() {
    emulate -L zsh
    if (( ${+_ct_script_trap_fn[$1]} )); then
        print -r -- "${_ct_script_trap_fn[$1]} () {"
        print -r -- "${functions[_ct_script_trapfn_$1]}"
        print -r -- "}"
    else
        # zsh reconstructs a `trap` inside the action as the alias expanded it.
        print -r -- "trap -- ${(q+)${_ct_script_trap_src[$1]//"$_ct_trap_alias_text"/trap}} $2"
    fi
}

# Plan what the shim does for the script's `trap "$@"`: sets `_ct_trap_mode`
# to `list`, `passthrough` (the builtin, as given: everything this does not
# handle, so that the script sees the builtin's own messages) or `apply`,
# and for `apply` fills `_ct_trap_ops` with the `builtin trap` calls to
# make, each as its argument count followed by its arguments. Runs one
# function level below the shim, so the script's scope is `$1` levels up.
#
# The builtin's rules: no argument lists; `-` with no condition resets all
# traps; a first argument that is a signal means `-`; an empty action
# ignores.
# See: https://zsh.sourceforge.io/Doc/Release/Shell-Builtin-Commands.html#index-trap
_ct_trap_plan() {
    emulate -L zsh
    _ct_trap_ops=()
    _ct_trap_mode=passthrough
    # The script's funcstack depth: this function and the shim are above it.
    local _ct_t_depth=$(( ${#funcstack} - 2 ))
    [[ "${1-}" == -- ]] && shift
    if (( $# == 0 )); then
        _ct_trap_mode=list
        return 0
    fi

    local _ct_t_mode _ct_t_action=""
    local -a _ct_t_specs
    if _ct_is_signal_spec "$1"; then
        _ct_t_mode=reset
        _ct_t_specs=("$@")
    elif [[ "$1" == - ]]; then
        _ct_t_mode=reset
        _ct_t_specs=("${@[2,-1]}")
        if (( ${#_ct_t_specs} == 0 )); then
            # Reset every trap, then put the recorder's back.
            _ct_trap_ops=(1 -)
            if (( _ct_exit_action_running )); then
                # Inside the script's EXIT action: the recorder's two traps
                # of the action (see `_ct_run_exit_action`), and none of the
                # script's to list.
                _ct_exit_action_traps=()
                _ct_trap_ops+=(3 -- "$_ct_exit_continue_action" DEBUG 3 -- '_ct_exit_action_failed $? "${funcstack[@]:0:2}"' ZERR)
                _ct_trap_mode=apply
                return 0
            fi
            _ct_t_specs=(DEBUG ZERR)
            if _ct_in_tracked_function "$_ct_t_depth"; then
                _ct_t_specs+=(EXIT)
            elif _ct_at_shell_level 2; then
                # The shell's EXIT trap is gone with the others.
                _ct_shell_exit_set=0
                _ct_shell_exit_pending=""
                _ct_shell_exit_id=""
            fi
        fi
    else
        _ct_t_mode=set
        _ct_t_action="$1"
        _ct_t_specs=("${@[2,-1]}")
    fi
    (( ${#_ct_t_specs} > 0 )) || return 0

    local _ct_t_spec _ct_t_id
    local -a _ct_t_others _ct_t_mine _ct_t_inaction
    for _ct_t_spec in "${_ct_t_specs[@]}"; do
        if ! _ct_trap_condition "$_ct_t_spec"; then
            _ct_t_others+=("$_ct_t_spec")
        elif (( _ct_exit_action_running )) && [[ "$_ct_reply" == EXIT ]] &&
             (( ! ${funcstack[(Ie)_ct_exit_action_list]} )); then
            # A function's EXIT trap in a zshexit hook: native.
            _ct_t_others+=("$_ct_t_spec")
        elif (( _ct_exit_action_running )); then
            # Inside the script's EXIT action, run by the zshexit hook: a
            # DEBUG, ZERR or EXIT trap it sets would never run in the EXIT
            # trap (zsh runs no trap inside a trap, and the shell is
            # exiting), so none is set here, where it would. `trap` lists
            # it, as zsh does (`_ct_exit_action_traps`).
            _ct_t_inaction+=("${_ct_reply/#ERR/ZERR}")
        elif [[ "$_ct_reply" != EXIT ]] || _ct_in_tracked_function "$_ct_t_depth"; then
            _ct_t_mine+=("$_ct_reply")
        elif _ct_at_shell_level 2; then
            # The EXIT trap of the shell itself (see "The script's EXIT
            # action"). Whatever the script does with it, an earlier one
            # zsh already ran is no longer the one to run.
            _ct_t_mine+=(SHELL_EXIT)
            _ct_shell_exit_pending=""
            if [[ "$_ct_t_mode" == set ]]; then
                _ct_shell_exit_set=1
            else
                _ct_shell_exit_set=0
            fi
        else
            _ct_t_others+=("$_ct_t_spec")
        fi
    done
    if (( ${#_ct_t_others} > 0 )); then
        if [[ "$_ct_t_mode" == reset ]]; then
            _ct_trap_ops+=($(( ${#_ct_t_others} + 1 )) - "${_ct_t_others[@]}")
        else
            _ct_trap_ops+=($(( ${#_ct_t_others} + 2 )) -- "$_ct_t_action" "${_ct_t_others[@]}")
        fi
    fi
    if (( ${#_ct_t_mine} + ${#_ct_t_inaction} > 0 )) && [[ "$_ct_t_mode" == set ]]; then
        _ct_register_script_trap "$_ct_t_action"
        _ct_t_id="$_ct_reply"
    fi
    for _ct_t_spec in "${_ct_t_inaction[@]}"; do
        if [[ "$_ct_t_mode" == set ]]; then
            _ct_exit_action_traps[$_ct_t_spec]=$_ct_t_id
        else
            unset "_ct_exit_action_traps[$_ct_t_spec]"
        fi
    done
    for _ct_t_spec in "${_ct_t_mine[@]}"; do
        if [[ "$_ct_t_spec" == SHELL_EXIT ]]; then
            if [[ -n "${_ct_t_id:-}" ]]; then
                _ct_compose_trap SHELL_EXIT "$_ct_t_id"
                _ct_trap_ops+=(3 -- "$_ct_reply" EXIT)
                _ct_shell_exit_id=$_ct_t_id
            else
                _ct_trap_ops+=(2 - EXIT)
                _ct_shell_exit_id=""
            fi
            continue
        fi
        _ct_compose_trap "$_ct_t_spec" "${_ct_t_id:-}"
        _ct_trap_ops+=(3 -- "$_ct_reply" "$_ct_t_spec")
    done
    _ct_trap_mode=apply
}

# A `builtin trap` call of the shim, with arguments "${@[2,-1]}", failed:
# print the builtin's message as the builtin prints it for a command of the
# script, at $1, the script's "<function or file>:<line>", rather than at
# the shim's line, and return the builtin's status. The builtin runs again
# in a subshell to capture the message (it has no effect there).
_ct_trap_report_error() {
    emulate -L zsh
    local _ct_t_caller="$1" _ct_t_messages _ct_t_message _ct_t_rc
    shift
    _ct_t_messages=$(builtin trap "$@" 2>&1 >/dev/null)
    _ct_t_rc=$?
    (( _ct_t_rc != 0 )) || _ct_t_rc=1
    local _ct_t_re='^.*:trap:[0-9]+: (.*)$'
    for _ct_t_message in "${(@f)_ct_t_messages}"; do
        if [[ "$_ct_t_message" =~ $_ct_t_re ]]; then
            _ct_t_message="${_ct_t_caller%:*}:trap:${_ct_t_caller##*:}: ${match[1]}"
        fi
        print -r -u2 -- "$_ct_t_message"
    done
    return $_ct_t_rc
}

# Defense in depth: the alias cannot see `builtin trap` and the other ways
# around it listed above, and a trap of the recorder's replaced that way
# stops the events it produces (every step, after DEBUG; every error, after
# ZERR). Checked once, when the recording ends, in zsh's own listing.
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
    emulate -L zsh
    # DEBUG and ZERR are the two traps zsh keeps in a subshell, so without
    # a temporary file a command substitution can list them, for a fork.
    if _ct_trap_listing_open; then
        builtin trap >&$_ct_trap_fd
        _ct_trap_listing_read
    else
        _ct_trap_set_listing "$(builtin trap)"
    fi
    local _ct_t_line _ct_t_cond _ct_t_replaced="" _ct_t_debug_ok=0 _ct_t_zerr_ok=0
    local -a _ct_t_words
    for _ct_t_line in "${_ct_trap_listing[@]}"; do
        [[ "$_ct_t_line" == "trap -- "*" "(DEBUG|ZERR|ERR) ]] || continue
        _ct_t_words=(${(z)_ct_t_line})
        _ct_t_cond="${_ct_t_words[-1]}"
        _ct_is_recorder_action "$_ct_t_cond" "${(Q)_ct_t_words[3]}" || continue
        if [[ "$_ct_t_cond" == DEBUG ]]; then
            _ct_t_debug_ok=1
        else
            _ct_t_zerr_ok=1
        fi
    done
    (( _ct_t_debug_ok )) || _ct_t_replaced="DEBUG"
    (( _ct_t_zerr_ok )) || _ct_t_replaced+="${_ct_t_replaced:+, }ZERR"
    [[ -n "$_ct_t_replaced" ]] || return 0
    local _ct_t_message="the script replaced the recorder's ${_ct_t_replaced} trap without going through \`trap\` (\`builtin trap\`, \`command trap\` or a function-form trap the recorder did not see defined); events recorded through it are missing after that point"
    print -r -u2 -- "codetracer-zsh-recorder: warning: $_ct_t_message"
    _ct_inline_quote "$_ct_t_message"
    printf 'ERROR cmd=%s status=0\n' "$_ct_qv" >&$_ct_events_fd
}

# DEBUG trap (LIST FORM - critical for correct $LINENO)
#
# In Zsh's sourced-script context:
# - funcstack[1] = script path (when at top-level of sourced script)
# - funcstack[1] = function name, funcstack[2] = script path (inside a function)
# - funcfiletrace[N] = "file:line" of each call site
# - funcsourcetrace[N] = "file:line" where each function/script was defined
# - $LINENO = line number in current execution context
#
# The action is kept in `_ct_debug_action` and installed by
# the recorder's top-level code below (see "Traps set by the script"). Its first command
# saves the `$?` the trap was entered with, for the script's own DEBUG
# action, and is also how the recorder recognises the action as its own in
# `trap`'s listing (zsh lists a trap's action as it reconstructs it from
# the parsed code, and this command reconstructs as itself).
_ct_debug_action='
    _ct_debug_entry_status=$?
    # The recorder'\''s part runs without KSH_ARRAYS, which the script'\''s
    # options may have on (its arrays index from 1); the script'\''s own
    # action, after it, runs with the script'\''s value, put back below.
    # `[[ -o ]]`, not $options: the variable capture lists every parameter
    # each step, and a parameter $options would be one more, and a large one.
    _ct_ksh_DEBUG=0
    if [[ -o ksharrays ]]; then
        _ct_ksh_DEBUG=1
        unsetopt ksharrays
    fi
    _ct_run_script_DEBUG=0
    # A command starts: zsh clears its ZERR flag (see `_ct_zerr_done`).
    _ct_zerr_done=0
    # Guard against re-entry
    if (( _ct_in_trap )); then
        :
    else
        _ct_in_trap=1

        _ct_trap_status=$?
        _ct_depth=${#funcstack}
        _ct_line=$LINENO
        _ct_cmd="$ZSH_DEBUG_CMD"
        _ct_ignore_next_zerr=0
        # zsh reconstructs the script'\''s `trap` as the alias expanded it:
        # show it as the `trap` the script wrote, here, in the ZERR trap'\''s
        # report and to the script'\''s own DEBUG action.
        if [[ "$_ct_cmd" == *"$_ct_trap_alias_text"* ]]; then
            _ct_cmd="${_ct_cmd//"$_ct_trap_alias_text"/trap}"
            ZSH_DEBUG_CMD="$_ct_cmd"
        fi

        # Determine the current source file and adjust line numbers
        _ct_file=""
        _ct_func_def_line=0
        if (( _ct_depth == 0 )); then
            # Top-level: this is in the recorder itself, skip
            _ct_in_trap=0
        else
            # depth >= 1: inside sourced script or function within it
            # funcsourcetrace[1] = "file:line" where the innermost entry was defined
            _ct_fsrc="${funcsourcetrace[1]}"
            _ct_file="${_ct_fsrc%%:*}"
            _ct_func_def_line="${_ct_fsrc##*:}"

            # When inside a function (depth >= 2), $LINENO is relative to
            # the function definition. Actual file line = def_line + LINENO.
            # When at top-level of sourced script (depth == 1), $LINENO
            # is the actual file line number.
            if (( _ct_depth >= 2 )); then
                _ct_line=$(( _ct_func_def_line + _ct_line ))
            fi

            # Skip events from the recorder itself, and from the `trap`
            # shim, which runs as a sourced file
            if _ct_is_recorder_file "$_ct_file"; then
                _ct_in_trap=0
            fi
        fi

        if (( _ct_in_trap )); then
            # The command the ZERR trap reports if it fails: only a command
            # of the script, never one of the recorder or the shim.
            _ct_last_cmd="$_ct_cmd"

            # Register new source files by their absolute path, resolved
            # now, while the working directory is the one a relative path
            # is relative to (and keep the quoted writer form of it for the
            # events below; see `_ct_absolute_path`, `_ct_native_path` and
            # `_ct_inline_quote`; `-`
            # keeps an unknown, empty file from failing when the script
            # sets NO_UNSET). The recorder-file filter above compares the
            # raw string.
            if [[ -n "$_ct_file" ]] && (( ! ${+_ct_registered_paths[$_ct_file]} )); then
                _ct_absolute_path "$_ct_file"
                _ct_native_path "$_ct_ap"
                _ct_inline_quote "$_ct_np"
                _ct_registered_paths[$_ct_file]=$_ct_qv
                if (( ! ${+_ct_emitted_paths[$_ct_ap]} )); then
                    _ct_emitted_paths[$_ct_ap]=1
                    printf '\''PATH file=%s\n'\'' "$_ct_qv" >&$_ct_events_fd
                fi
            fi
            _ct_file_q="${_ct_registered_paths[$_ct_file]-}"

            # The function the script'\''s EXIT action runs in when the script
            # runs off its end, defined while the script runs (see
            # `_ct_define_runoff_function`).
            if [[ -n "$_ct_shell_exit_id" && "$_ct_shell_exit_id" != "$_ct_runoff_fn_id" &&
                  "$_ct_file" == "$_ct_target_script" ]]; then
                _ct_define_runoff_function
            fi

            # The shell went on, so nothing held for a pending `exit` exits.
            if (( ${#_ct_held_returns} > 0 || ${#_ct_deferred_fn_returns} > 0 || _ct_exit_suspect )); then
                _ct_flush_held_returns
            fi

            # The first DEBUG trap of a subshell: the frames already open
            # belong to the parent, which closes them; this subshell closes
            # those it opens.
            if (( ZSH_SUBSHELL != _ct_frames_subshell )); then
                _ct_frames_subshell=$ZSH_SUBSHELL
                _ct_subshell_base=${#_ct_frame_depths}
                _ct_subshell_closed=0
            fi

            # Frames deeper than this command are gone: a sourced file that
            # finished, or a function whose EXIT trap the script replaced.
            # If the ZERR trap fired (for a non-zero return), use its saved
            # status since $? may have been clobbered by ZERR trap commands.
            if (( ${#_ct_frame_depths} > 0 && _ct_frame_depths[-1] > _ct_depth )); then
                if (( _ct_had_error )); then
                    _ct_close_frames_deeper_than "$_ct_depth" "$_ct_last_error_status"
                    _ct_had_error=0
                else
                    _ct_close_frames_deeper_than "$_ct_depth" "$_ct_trap_status"
                fi
            fi

            # The EXIT trap of the function this command is in, if zsh ran
            # it early (see `_ct_fn_exit_lost_depth`): set again before the
            # command, for the function'\''s return. Before the CALL below,
            # which opens a new frame at this depth only once the function
            # that had it is gone.
            if (( _ct_fn_exit_lost_depth )) &&
               _ct_fn_exit_trap_due $_ct_depth "${funcstack[1]-}"; then
                builtin trap -- "$_ct_fn_exit_trap" EXIT
            fi

            # Detect function call: depth increased compared to previous trap invocation
            # At depth >= 2, funcstack[1] is a function name
            if (( _ct_depth > _ct_prev_depth && _ct_depth >= 2 )); then
                _ct_func_name="${funcstack[1]}"

                # A frame still open at this depth or deeper is gone: its
                # EXIT trap never ran. Closed before the ARG events, which
                # belong to the CALL below.
                _ct_close_frames_deeper_than $(( _ct_depth - 1 )) "$_ct_trap_status"

                # Register function if first time seen
                # Use the definition line from funcsourcetrace
                if (( ! ${+_ct_registered_funcs[$_ct_func_name]} )); then
                    _ct_inline_quote "$_ct_func_name"
                    _ct_registered_funcs[$_ct_func_name]=$_ct_qv
                    printf '\''FUNC name=%s file=%s line=%d\n'\'' "$_ct_qv" "$_ct_file_q" "$_ct_func_def_line" >&$_ct_events_fd
                fi

                # Stage positional parameters as ARG events BEFORE the CALL
                # event.  Zsh DEBUG traps inherit `$@` from the enclosing
                # function frame, so we can iterate `argv` directly.  Each
                # ARG line is consumed by the trace writers pending-call-args
                # buffer and drained on the next CALL.
                _ct_arg_count=${#argv}
                _ct_arg_idx=1
                while (( _ct_arg_idx <= _ct_arg_count )); do
                    _ct_arg_val="${argv[$_ct_arg_idx]}"
                    _ct_inline_quote "$_ct_arg_val"
                    printf '\''ARG name=$%d value=%s type=s\n'\'' "$_ct_arg_idx" "$_ct_qv" >&$_ct_events_fd
                    _ct_arg_idx=$(( _ct_arg_idx + 1 ))
                done

                # Emit CALL event (drains the ARG events staged above)
                printf '\''CALL name=%s\n'\'' "${_ct_registered_funcs[$_ct_func_name]}" >&$_ct_events_fd

                # Open the frame. A function frame gets the EXIT trap that
                # closes it (see "Open frames"); set here, before the
                # function runs its first command, and so before any EXIT
                # trap of the function itself, which replaces it. A sourced
                # file is not a function: an EXIT trap set there would be
                # the EXIT trap of the shell itself.
                if [[ "${zsh_eval_context[-2]}" == shfunc ]]; then
                    _ct_frame_depths+=($_ct_depth)
                    _ct_frame_kinds+=(f)
                    builtin trap -- "$_ct_fn_exit_trap" EXIT
                else
                    _ct_frame_depths+=($_ct_depth)
                    _ct_frame_kinds+=(s)
                fi
            fi

            # An `exit` in this command may unwind functions: hold the
            # RETURNs their EXIT traps write until it is known whether the
            # shell exits. Counted after the CALL above, so that a function
            # whose first command is the `exit` (`f() { exit 3 }`) is among
            # the frames it unwinds.
            # The levels deeper than this command are gone (see
            # `_ct_exit_mentions`); this command is the one at its level.
            # Cleared only when longer: clearing a slice past the end of an
            # array pads it.
            if (( ${#_ct_exit_mentions} > ${#_ct_frame_depths} )); then
                _ct_exit_mentions[${#_ct_frame_depths}+1,-1]=()
            fi
            if _ct_mentions_exit "$_ct_cmd"; then
                _ct_exit_suspect=1
                _ct_exit_suspect_size=${#_ct_frame_depths}
                _ct_exit_suspect_fn=${_ct_frame_kinds[(Ie)f]}
                # The `exit` may have been made outside every function, by
                # a command still running at a level above the first
                # function frame. The levels hold 0 or 1, so the joined
                # slice names a 1 when one of them does.
                if (( _ct_exit_suspect_fn )) && ! _ct_is_plain_exit "$_ct_cmd"; then
                    _ct_exit_first_fn=${_ct_frame_kinds[(ie)f]}
                    if [[ "${_ct_exit_mentions[1,_ct_exit_first_fn]}" == *1* ]]; then
                        _ct_exit_suspect_fn=0
                    fi
                fi
                _ct_exit_mentions[${#_ct_frame_depths}+1]=1
            else
                _ct_exit_mentions[${#_ct_frame_depths}+1]=0
            fi

            _ct_prev_depth=$_ct_depth

            # Emit step event first so WRITE attaches to this step
            printf '\''STEP file=%s line=%d\n'\'' "$_ct_file_q" "$_ct_line" >&$_ct_events_fd
            (( _ct_depth == 1 )) && _ct_last_top_line=$_ct_line

            # An output command: its WRITE event is its text, which is
            # never run to see what it prints (see _ct_prints_to_stdout).
            if _ct_prints_to_stdout "$_ct_cmd"; then
                _ct_inline_quote "$_ct_cmd"
                printf '\''WRITE content=%s\n'\'' "$_ct_qv" >&$_ct_events_fd
            fi

            # Capture variables at this step
            _ct_capture_variables

            # Function-form traps (see "Traps set by the script"). The
            # traps are set here, in the environment of the command, so
            # that they are local to a function where zsh makes them local.
            #
            # A TRAPZERR (or TRAPERR) the script defined since the last
            # command replaced the recorder'\''s ZERR trap, and no ZERR has
            # run since (a definition does not fail): adopt it now.
            if (( ${+functions[TRAPZERR]} || ${+functions[TRAPERR]} )) &&
               _ct_adopt_defined_trap_function; then
                builtin trap -- "$_ct_reply" ZERR
            fi
            # A TRAPDEBUG would replace this very trap, and a TRAPEXIT the
            # function'\''s EXIT trap that closes its frame, before the
            # recorder could see them: the definition about to run is
            # skipped instead, by the `setopt errexit` the end of this action
            # runs, and adopted under another name.
            #
            # A TRAPEXIT defined outside any function sets the EXIT trap of
            # the shell itself, which the recorder takes over as well (see
            # "The script'\''s EXIT action").
            _ct_trap_compose=""
            if [[ "$_ct_cmd" =~ "^TRAP(DEBUG|EXIT) \(\) \{" ]]; then
                _ct_trap_compose="${match[1]}"
                if [[ "$_ct_trap_compose" == EXIT ]] && ! _ct_in_tracked_function "$_ct_depth"; then
                    _ct_trap_compose=""
                    _ct_at_shell_level 1 && _ct_trap_compose=SHELL_EXIT
                fi
            fi
            if [[ -n "$_ct_trap_compose" ]] &&
               _ct_adopt_trap_function "${_ct_trap_compose/SHELL_EXIT/EXIT}" "$_ct_cmd" "$_ct_trap_compose"; then
                builtin trap -- "$_ct_reply" "${_ct_adopted_condition}"
                _ct_skip_next_command=1
                # zsh runs the ZERR trap after a skipped function
                # definition when `$?` was non-zero before it; that ZERR
                # would not happen without the recorder.
                if (( _ct_debug_entry_status != 0 )); then
                    _ct_ignore_next_zerr=1
                fi
            fi

            # `unfunction TRAPZERR` removes the ZERR trap whether or not
            # the function exists, and the script'\''s function-form traps
            # have other names here: `unfunction` of nothing but those
            # names is skipped, and the script'\''s traps they name are
            # reset instead, keeping the recorder'\''s.
            if [[ "$_ct_cmd" =~ "^unfunction( +TRAP(DEBUG|ZERR|ERR|EXIT))+ *\$" ]]; then
                for _ct_unfunction_name in ${=_ct_cmd#unfunction}; do
                    _ct_unfunction_name="${_ct_unfunction_name#TRAP}"
                    [[ "$_ct_unfunction_name" == ERR ]] && _ct_unfunction_name=ZERR
                    if [[ "$_ct_unfunction_name" != EXIT ]] ||
                       _ct_in_tracked_function "$_ct_depth"; then
                        _ct_compose_trap "$_ct_unfunction_name"
                        builtin trap -- "$_ct_reply" "$_ct_unfunction_name"
                    elif _ct_at_shell_level 1; then
                        builtin trap - EXIT
                        _ct_shell_exit_set=0
                        _ct_shell_exit_pending=""
                    fi
                done
                _ct_skip_next_command=1
                if (( _ct_debug_entry_status != 0 )); then
                    _ct_ignore_next_zerr=1
                fi
            fi

            # A command the script'\''s own DEBUG action runs for too.
            _ct_run_script_DEBUG=1
            _ct_script_status_DEBUG=$_ct_debug_entry_status

            _ct_in_trap=0
        fi
    fi
    if (( _ct_ksh_DEBUG )); then setopt ksharrays; fi
'

# ZERR trap for errors — fires when a command returns non-zero exit status.
# Installed like the DEBUG trap; its first command is
# how the recorder recognises it as its own.
_ct_zerr_action='
    _ct_zerr_status=$?
    # Without KSH_ARRAYS, as in the DEBUG action.
    _ct_ksh_ZERR=0
    if [[ -o ksharrays ]]; then
        _ct_ksh_ZERR=1
        unsetopt ksharrays
    fi
    # The EXIT trap of the function this failure is in, if zsh ran it early
    # (see `_ct_fn_exit_lost_depth`): set again here, before zsh applies
    # ERR_RETURN for the failure and the function returns.
    if (( _ct_fn_exit_lost_depth )) &&
       _ct_fn_exit_trap_due ${#funcstack} "${funcstack[1]-}"; then
        builtin trap -- "$_ct_fn_exit_trap" EXIT
    fi
    _ct_run_script_ZERR=0
    _ct_zerr_exits=0
    # Set again below, after the script'\''s action when it has one
    # (see `_ct_zerr_done`).
    _ct_zerr_done=0
    # The ZERR a skipped definition causes: neither recorded nor the
    # script'\''s (see the DEBUG trap).
    _ct_zerr_ignored=0
    if (( _ct_ignore_next_zerr )); then
        _ct_ignore_next_zerr=0
        _ct_zerr_ignored=1
    fi
    if (( ! _ct_in_trap && ! _ct_zerr_ignored )); then
        _ct_in_trap=1
        _ct_zerr_depth=${#funcstack}

        # Skip errors at depth 0 (recorder level), and from the recorder'\''s
        # functions and the `trap` shim at any depth
        if (( _ct_zerr_depth >= 1 )) &&
           ! _ct_is_recorder_file "${funcsourcetrace[1]%%:*}"; then
            # The shell went on, so nothing held for a pending `exit` exits.
            if (( ${#_ct_held_returns} > 0 || ${#_ct_deferred_fn_returns} > 0 || _ct_exit_suspect )); then
                _ct_flush_held_returns
            fi
            _ct_zerr_cmd="$_ct_last_cmd"
            _ct_inline_quote "$_ct_zerr_cmd"
            printf '\''ERROR cmd=%s status=%d\n'\'' "$_ct_qv" "$_ct_zerr_status" >&$_ct_events_fd
            # Save the error status for the next DEBUG trap (for RETURN detection)
            _ct_last_error_status=$_ct_zerr_status
            _ct_had_error=1
            # A failure of the script: its own ZERR action runs for it.
            _ct_run_script_ZERR=1
            _ct_script_status_ZERR=$_ct_zerr_status
            # With ERR_EXIT set, the shell exits right after this trap, and
            # does not run the zshexit hooks (an errexit exit is not a
            # "normal" exit), so this trap is the last point to write EXIT.
            # ZERR runs only where ERR_EXIT applies, so the exit is certain.
            # See: https://zsh.sourceforge.io/Doc/Release/Options.html#index-ERREXIT
            # It is written by `_ct_zerr_finish`, the last command of the
            # action, after the script'\''s own ZERR action: that action may
            # `exit` with another status, which the zshexit hook then writes.
            if [[ -o errexit ]]; then
                _ct_zerr_exits=1
            fi
        fi

        _ct_in_trap=0
    fi
    if (( _ct_ksh_ZERR )); then setopt ksharrays; fi
'

# The end of the ZERR action, after the script's own action: with ERR_EXIT
# set the shell exits now, so write the EXIT event. A subshell ends there
# inside whatever functions it is in, and runs no zshexit hook either:
# close the frames it opened.
#
# Not reached when the script's action ends with `return`, after which zsh
# still exits under ERR_EXIT: that recording then ends without its EXIT
# event, and the writer says so ("EOF reached without EXIT event").
#
# When the shell's own EXIT trap would run now (the script set an EXIT
# action outside any function, and the failing command is outside any
# function too), zsh would run it and end the process at once, without the
# zshexit hooks, so nothing could see the status an `exit` in it sets.
# Instead the event is left to the zshexit hook: zsh runs the EXIT trap,
# which is the recorder's, and that trap ends the shell with an `exit` of
# the same status (`_ct_exit_via_errexit`), which runs the hooks (see "The
# script's EXIT action"); the hook then lets run only the hooks zsh would
# have run (`_ct_suppress_script_hooks`).
_ct_zerr_finish() {
    emulate -L zsh
    (( _ct_zerr_exits )) || return 0
    _ct_zerr_exits=0
    if (( ZSH_SUBSHELL > 0 )); then
        _ct_close_subshell_frames "$_ct_zerr_status"
    elif (( _ct_shell_exit_set )) && _ct_at_shell_level 2; then
        _ct_exit_via_errexit=1
        return 0
    fi
    _ct_emit_exit "$_ct_zerr_status"
}

# The recorder's own traps, without a script action, set here at the top
# level and not from a function: zsh remembers the function depth a trap
# was set at, and LOCAL_TRAPS saves (and restores when the function
# returns) only a trap set at a shallower depth than the function changing
# it. Set from a function, these would count as set at depth 1, and a
# script function at that depth that sets its own DEBUG or ZERR trap with
# LOCAL_TRAPS would keep it after it returns.
# See: https://zsh.sourceforge.io/Doc/Release/Options.html#index-LOCALTRAPS
_ct_compose_trap DEBUG
builtin trap -- "$_ct_reply" DEBUG
_ct_compose_trap ZERR
builtin trap -- "$_ct_reply" ZERR

# The script's `trap` (see "Traps set by the script"). Aliases are
# expanded as the script is read, so this applies to all of it, its
# functions and `eval`ed code included.
# See: https://zsh.sourceforge.io/Doc/Release/Shell-Grammar.html#Aliasing
alias trap="$_ct_trap_alias_text"

# Execute the target script by sourcing it so traps apply
source "$_ct_target_script" "$@"
_ct_exit_code=$?

# The script ran off its end. The `exit` below runs the script's EXIT
# action, if it set one, and then the zshexit hook, which writes the EXIT
# event with the status the action leaves (see `_ct_emit_exit`). Written
# here only when the script took the hook out of `zshexit_functions`. This
# code runs in the script's options, so the test is a function of its own
# (KSH_ARRAYS would make the hook's index 0).
_ct_hook_registered() {
    emulate -L zsh
    (( ${zshexit_functions[(Ie)_ct_zshexit_hook]} ))
}
if ! _ct_hook_registered; then
    _ct_emit_exit "$_ct_exit_code"
fi

# `builtin`: a function of the script's named `exit` is not this exit.
_ct_ran_off_end=1
builtin exit "$_ct_exit_code"
