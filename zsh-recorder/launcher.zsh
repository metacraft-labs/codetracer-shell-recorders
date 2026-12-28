#!/usr/bin/env zsh
# codetracer-zsh-recorder launcher: sets up the pipe between recorder.zsh and
# the ct-shell-trace-writer trace writer.
#
# CTFS-only.  CodeTracer recorders always emit the canonical CTFS `.ct`
# container; there is no output-format choice to make.  Use
# `ct print` from `codetracer-trace-format-nim` to convert the recorded
# `.ct` bundle to JSON for debugging or golden-snapshot fixtures — the
# recorder itself never produces JSON.
#
# Usage:
#   codetracer-zsh-recorder [--out-dir <dir>] [--] <script.zsh> [script-args...]
#   codetracer-zsh-recorder --help
#   codetracer-zsh-recorder --version
#
# Environment variables:
#   CODETRACER_ZSH_RECORDER_OUT_DIR
#       Output directory for the trace bundle (overridden by --out-dir).
#   CODETRACER_ZSH_RECORDER_DISABLED
#       When set to `1` or `true`, run the target script directly without
#       recording — useful for short-circuiting the recorder in CI when
#       the binary is on PATH but tracing is undesired.
#   CODETRACER_ZSH_RECORDER_TRACE_WRITER
#       Path of the ct-shell-trace-writer to run. When set, it is used
#       instead of looking the writer up, and it must name an executable
#       file. A test sets it to the writer it has just built, so that the
#       recording cannot use another build left on PATH or in a target
#       directory.

set -eo pipefail

_ct_script_dir="${0:A:h}"
_ct_repo_root="${_ct_script_dir:h}"

# The zsh that runs the recorder (or, with recording disabled, the script).
# Assigned directly rather than through `$(...)`: a command substitution
# needs a pipe at descriptors of 10 or above, and the disabled short-circuit
# below must work under any open-files limit the script itself runs under
# (codetracer-zsh-recorder checks the limit only for a recording).
if [[ -n "${CODETRACER_ZSH:-}" ]]; then
    _ct_zsh="$CODETRACER_ZSH"
elif (( ${+commands[zsh]} )); then
    _ct_zsh="$commands[zsh]"
elif [[ -x "/proc/$$/exe" ]]; then
    _ct_zsh="/proc/$$/exe"
elif [[ -n "${SHELL:-}" && "${SHELL:t}" == "zsh" && -x "$SHELL" ]]; then
    _ct_zsh="$SHELL"
else
    _ct_zsh="zsh"
fi

# ---------------------------------------------------------------------------
# Version + help
#
# Single source of truth for the version is the top-level `VERSION` file so
# launcher, Cargo.toml, and the verifier all agree.  We fall back to
# `unknown` if VERSION is missing (defensive — should not happen in a
# correctly-built tree).
# ---------------------------------------------------------------------------

_ct_binary_name="codetracer-zsh-recorder"

_ct_read_version() {
    local _ct_version_file="$_ct_repo_root/VERSION"
    if [[ -r "$_ct_version_file" ]]; then
        # Trim trailing whitespace/newlines so `--version` produces a single line.
        tr -d '\n\r' < "$_ct_version_file"
    else
        printf "unknown"
    fi
}

_ct_print_version() {
    printf "%s %s\n" "$_ct_binary_name" "$(_ct_read_version)"
}

_ct_print_help() {
    cat <<HELP
$_ct_binary_name $(_ct_read_version) — CodeTracer Zsh Recorder

Record execution traces of Zsh scripts in the canonical CTFS format.

Usage:
  $_ct_binary_name [OPTIONS] [--] <script.zsh> [SCRIPT_ARGS...]

Arguments:
  <script.zsh>    Path to the Zsh script to record.
  [SCRIPT_ARGS]   Arguments forwarded to the recorded script.

Options:
  -o, --out-dir <PATH>    Directory where the CTFS trace bundle is written.
                          Falls back to \$CODETRACER_ZSH_RECORDER_OUT_DIR when
                          omitted; one of the two must be provided.
  -h, --help              Print this help text and exit.
  -V, --version           Print the recorder version and exit.

Output:
  The recorder always writes a CTFS \`.ct\` bundle.
  To inspect or convert the trace to JSON for debugging, run
  \`ct print [--json|--summary|--follow] <out-dir>/<script>.ct\` from
  codetracer-trace-format-nim.  No output-format flag is exposed: the
  recorder is hard-pinned to CTFS so the toolchain has a single canonical
  on-disk representation.

Environment variables:
  CODETRACER_ZSH_RECORDER_OUT_DIR       Default value for --out-dir.
  CODETRACER_ZSH_RECORDER_DISABLED      When set to \`1\` or \`true\`, run the
                                        target script directly without recording.
  CODETRACER_ZSH_RECORDER_TRACE_WRITER  Path of the ct-shell-trace-writer to run,
                                        instead of looking it up.
HELP
}

# ---------------------------------------------------------------------------
# Argument parsing
#
# `--help` and `--version` short-circuit before we require --out-dir or a
# target script so the user can introspect the CLI without supplying a
# script (matches the pattern in every other CodeTracer recorder).
# ---------------------------------------------------------------------------

_ct_output_dir="${CODETRACER_ZSH_RECORDER_OUT_DIR:-}"
_ct_script=""
_ct_script_args=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --help | -h)
            _ct_print_help
            exit 0
            ;;
        --version | -V)
            _ct_print_version
            exit 0
            ;;
        --out-dir | -o)
            if [[ $# -lt 2 ]]; then
                echo "Error: ${1} requires a value" >&2
                exit 2
            fi
            _ct_output_dir="$2"
            shift 2
            ;;
        --)
            shift
            if [[ $# -lt 1 ]]; then
                echo "Error: no script specified after --" >&2
                exit 2
            fi
            _ct_script="$1"
            shift
            _ct_script_args=("$@")
            break
            ;;
        -*)
            echo "Error: unknown option: $1" >&2
            echo "Run '$_ct_binary_name --help' for usage." >&2
            exit 2
            ;;
        *)
            _ct_script="$1"
            shift
            _ct_script_args=("$@")
            break
            ;;
    esac
done

if [[ -z "$_ct_script" ]]; then
    echo "Error: no script specified" >&2
    echo "Run '$_ct_binary_name --help' for usage." >&2
    exit 2
fi

# ---------------------------------------------------------------------------
# CODETRACER_ZSH_RECORDER_DISABLED short-circuit.
#
# When the user wants the binary on PATH but does not want recording for a
# given invocation (e.g. inside a CI step that exercises the program for
# functional reasons), we exec the target script directly.  This must
# happen *after* CLI parsing so `--help`/`--version` still work, and
# *before* we require --out-dir or touch the trace writer / FIFO so we
# don't reject the call for missing trace plumbing the user explicitly
# disabled.
# ---------------------------------------------------------------------------

_ct_disabled="${CODETRACER_ZSH_RECORDER_DISABLED:-}"
case "$_ct_disabled" in
    1 | true | TRUE | yes | YES)
        exec "$_ct_zsh" "$_ct_script" "${_ct_script_args[@]}"
        ;;
esac

if [[ -z "$_ct_output_dir" ]]; then
    echo "Error: --out-dir is required (or set CODETRACER_ZSH_RECORDER_OUT_DIR)" >&2
    exit 2
fi

# Look at the script before resolving it or creating the output directory.
# A direct `zsh <script>` exits 127 with `zsh: can't open input file: <path>`
# when the file is missing, unreadable, or a folder. The launcher already
# exited 127 for a missing file, but it still wrote a bundle, and an
# unreadable file or a folder took a different path (exit 1 or even 0) and
# left a bundle too. The message is written here rather than by running
# `"$_ct_zsh" -- <script>`: that zsh is often an absolute path, and its
# diagnostic would then name `/usr/bin/zsh` where a direct `zsh <script>`
# names `zsh`.
if [[ -d "$_ct_script" || ! -r "$_ct_script" ]]; then
    print -u2 -r -- "zsh: can't open input file: $_ct_script"
    exit 127
fi

# Resolve the script to an absolute path without resolving symlinks, the
# same result as the bash launcher's `cd "$(dirname ...)" && pwd` (logical
# `pwd`). `:A` would also resolve symlinks, so on macOS, where /tmp links to
# /private/tmp, the zsh recorder would report a different `program` than the
# bash recorder for the same path. `:a` folds `.`/`..` lexically and keeps
# symlinks, but it makes a relative path absolute against the physical
# working directory, so join a relative path to the logical $PWD first.
# recorder.zsh resolves its target the same way.
# https://zsh.sourceforge.io/Doc/Release/Expansion.html#Modifiers
[[ "$_ct_script" == /* ]] || _ct_script="$PWD/$_ct_script"
_ct_script="${_ct_script:a}"

# The path the trace writer and the metadata record for a path of this
# shell. Under an MSYS2 or Cygwin shell (Windows) the shell's `/c/...` and
# `/tmp/...` paths mean nothing to the native writer or to the trace
# readers, and MSYS's own rewrite of command-line arguments yields 8.3 short
# names, so the path is converted to Windows mixed long form
# (`C:/Users/...`) here. recorder.zsh converts the paths it sends the same
# way, so both name the script identically. Elsewhere the path is unchanged.
# When cygpath fails, the path is used unconverted after a warning, as the
# recorder does; failing here would abort the launcher under `set -e`.
# https://cygwin.com/cygwin-ug-net/cygpath.html
_ct_native_path() {
    case "$OSTYPE" in
        msys* | cygwin*)
            if command -v cygpath >/dev/null 2>&1; then
                if cygpath -m -l -- "$1"; then
                    return 0
                fi
                echo "ct-zsh-recorder: cygpath could not convert '$1'" >&2
            fi
            ;;
    esac
    printf '%s\n' "$1"
}

_ct_script_native="$(_ct_native_path "$_ct_script")"

# Create output directory
mkdir -p "$_ct_output_dir"

# Find the trace-writer binary.
#
# CODETRACER_ZSH_RECORDER_TRACE_WRITER, when set, names it, and nothing is looked up. It
# exists so that a caller which has just built the writer, such as this
# repository's tests, can run exactly that build: the lookup below prefers a
# writer on PATH, then a release build to a debug one, so a test that rebuilt
# only the debug profile would otherwise record with whatever release binary
# an earlier `just build` left behind.
# A value that names no executable file is an error rather than a reason to
# fall back to the lookup, which would bring that substitution back silently.
#
# Otherwise look for it in: PATH, Cargo's configured target dir, then the
# workspace target dirs.
_ct_trace_writer=""
_ct_trace_writer_override="${CODETRACER_ZSH_RECORDER_TRACE_WRITER:-}"
_ct_cargo_target_dir="${CARGO_TARGET_DIR:-}"
case "$_ct_cargo_target_dir" in
    "" | /* | [A-Za-z]:*) ;;
    *) _ct_cargo_target_dir="$_ct_script_dir/../$_ct_cargo_target_dir" ;;
esac

if [[ -n "$_ct_trace_writer_override" ]]; then
    if [[ ! -f "$_ct_trace_writer_override" || ! -x "$_ct_trace_writer_override" ]]; then
        echo "Error: CODETRACER_ZSH_RECORDER_TRACE_WRITER=$_ct_trace_writer_override does not name an executable file" >&2
        exit 1
    fi
    # A value with no directory part names a file in the current directory,
    # which is what the test above checked. Run it as `./<value>`: invoked
    # bare, the shell would look the name up on PATH and could run another
    # writer.
    case "$_ct_trace_writer_override" in
        */* | *\\* | [A-Za-z]:*) _ct_trace_writer="$_ct_trace_writer_override" ;;
        *) _ct_trace_writer="./$_ct_trace_writer_override" ;;
    esac
elif command -v ct-shell-trace-writer >/dev/null 2>&1; then
    _ct_trace_writer="ct-shell-trace-writer"
elif [[ -n "$_ct_cargo_target_dir" && -x "$_ct_cargo_target_dir/release/ct-shell-trace-writer" ]]; then
    _ct_trace_writer="$_ct_cargo_target_dir/release/ct-shell-trace-writer"
elif [[ -n "$_ct_cargo_target_dir" && -x "$_ct_cargo_target_dir/debug/ct-shell-trace-writer" ]]; then
    _ct_trace_writer="$_ct_cargo_target_dir/debug/ct-shell-trace-writer"
elif [[ -x "$_ct_script_dir/../target/release/ct-shell-trace-writer" ]]; then
    _ct_trace_writer="$_ct_script_dir/../target/release/ct-shell-trace-writer"
elif [[ -x "$_ct_script_dir/../target/debug/ct-shell-trace-writer" ]]; then
    _ct_trace_writer="$_ct_script_dir/../target/debug/ct-shell-trace-writer"
else
    echo "Error: ct-shell-trace-writer not found in PATH, CARGO_TARGET_DIR, or target directories" >&2
    exit 1
fi

# Stage the FD 3 event stream through a temp file rather than a FIFO.
#
# A Unix FIFO would let `recorder.zsh` and the trace writer run concurrently,
# but `ct-shell-trace-writer` is a *native* binary: on Windows the recorder
# runs under a Cygwin/MSYS shell whose `mkfifo` produces a Cygwin-emulated
# pipe that a non-Cygwin executable cannot read — it opens the FIFO path,
# sees an immediate EOF, and exits before any event arrives ("EOF reached
# without EXIT event"), which in turn delivers SIGPIPE (exit 141) to the
# recorder. Routing the events through a plain file is byte-identical from
# the writer's point of view (it consumes the whole stream from stdin) and
# works uniformly on every platform.
_ct_events_file=$(mktemp "${TMPDIR:-/tmp}/ct-events-XXXXXX")

# Clean up on exit
trap 'rm -f "$_ct_events_file"' EXIT

# Run the recorder with FD 3 connected to the event file. The recorder moves
# the stream to a free descriptor of 10 or above and closes FD 3 before it
# sources the script, so a script that uses FD 3 itself does not touch it.
#
# The recorder exits with the recorded script's status, and that status is
# saved here to be returned by the launcher's last line, after the trace is
# written: the recorder's exit code is a pass-through of the target's, and
# the trace must be written however the script ends. The status is captured
# with `||` rather than read from `$?` on the next line, because this
# launcher runs under `set -eo pipefail`: a non-zero status from a plain
# command would end the launcher right here, before the trace writer runs,
# and the `EXIT` trap would delete the event file. A command on the left of
# `||` is exempt from `errexit`.
_ct_exit_code=0
"$_ct_zsh" "$_ct_script_dir/recorder.zsh" "$_ct_script" "${_ct_script_args[@]}" 3>"$_ct_events_file" || _ct_exit_code=$?

# Feed the recorded event stream to the trace writer, passing the program
# name and its positional argv for metadata + top-level call-arg staging.
#
# `--args` MUST be the last flag because the trace writer treats every
# remaining token after `--args` as a positional argv element.
#
# The CTFS format is hard-pinned in the writer, which rejects `--format`;
# no such flag is forwarded here.
#
# The writer exits 1 when it ends without writing a trace: the container
# could not be created, no START event arrived, or finalizing failed
# (`main` in crates/ct-shell-trace-writer/src/main.rs). Its status is captured
# with `||` for the same `errexit` reason as the recorder's above, so that the
# check below reports the failure instead of the launcher ending silently
# here.
_ct_writer_status=0
if (( ${#_ct_script_args[@]} > 0 )); then
    "$_ct_trace_writer" \
        --out-dir "$_ct_output_dir" \
        --program "$_ct_script_native" \
        --args "${_ct_script_args[@]}" \
        < "$_ct_events_file" || _ct_writer_status=$?
else
    "$_ct_trace_writer" \
        --out-dir "$_ct_output_dir" \
        --program "$_ct_script_native" \
        < "$_ct_events_file" || _ct_writer_status=$?
fi

# A recording that wrote no trace fails here, before the launcher writes its
# own sidecars and makes the directory look like a bundle: exiting 0 then
# would report an incomplete recording as a success, which a recorder must
# never do. The writer's status is the authority: a
# `<script>.ct` that is present after a failed writer is one a previous run
# left in the same directory, not this run's trace. The test for the file
# remains as a second check, for a writer that exits 0 without one.
#
# The exit code is 1 whatever the script's status, the code every recorder
# exits with on an error of its own; the script's status is reported in the
# message instead of being lost.
#
# The writer names the container after the script: the basename of
# `--program` (`_ct_script_native`) without its last extension, a leading
# dot not counting as one
# (Rust's `Path::file_stem`, applied in `trace_writer_begin_events`,
# codetracer-trace-format `codetracer_trace_writer_ffi/src/writer.rs`).
# The format stores the program as UTF-8, so the writer first writes the
# lossy stem and then restores the original bytes of `--program`; the
# name below is those original bytes.
# https://doc.rust-lang.org/std/path/struct.Path.html#method.file_stem
# `-f` rather than `-e`: a directory of that name is not a trace.
#
# An empty event file means the recorder stopped during its own setup (the
# move of its event channel off FD 3 failed, or the START write did), before
# it sourced the script, which it does only after a START it has checked was
# written. The status is then the recorder's, not the script's, and the
# recorder has already said why on stderr; reporting it as the script's would
# point the reader at a script that never ran.
#
# The message is written with `print -u2`, which writes to FD 2 directly:
# `echo ... >&2` needs a free descriptor of 10 or above to save FD 1 in, and
# when descriptors are short it fails, and the launcher exits 1 saying
# nothing.
_ct_trace_base="${_ct_script_native##*/}"
_ct_trace_stem="${_ct_trace_base%.*}"
[[ -n "$_ct_trace_stem" ]] || _ct_trace_stem="$_ct_trace_base"
_ct_trace_file="$_ct_output_dir/$_ct_trace_stem.ct"
if (( _ct_writer_status != 0 )) || [[ ! -f "$_ct_trace_file" ]]; then
    if (( _ct_writer_status != 0 )); then
        _ct_message="Error: recording failed: the trace writer exited with status $_ct_writer_status without writing $_ct_trace_file"
    else
        _ct_message="Error: recording failed: the trace writer finished without writing $_ct_trace_file"
    fi
    if [[ ! -s "$_ct_events_file" ]]; then
        _ct_message+=" (the recorder stopped with status $_ct_exit_code before the script ran)"
    elif (( _ct_exit_code != 0 )); then
        _ct_message+=" (the script exited with status $_ct_exit_code)"
    fi
    print -u2 -r -- "$_ct_message"
    exit 1
fi

# ============================================================================
# Post-recording steps: enrich the trace folder for self-containment
# ============================================================================
#
# Source files are copied into the trace folder's `files/` directory by the
# trace writer itself (see `crates/ct-shell-trace-writer/src/trace_bridge.rs`,
# `copy_source_files`).  The writer already holds the interned source paths
# from the CTFS container, so the launcher no longer reads any paths sidecar
# or copies source files.

# Encode $1 as a JSON string, including the surrounding quotes.
#
# Every string written to trace_db_metadata.json goes through this one
# function: `"`, `\`, and every character U+0000 through U+001F are
# escaped (RFC 8259 §7). A folder named `we"ird`, a tab in a path or a
# newline in an argument used to produce a file no JSON parser would
# accept. `nomultibyte` makes `${#s}` and `$s[i]` count bytes, so the
# walk does not depend on the locale.
#
# Bytes that are not UTF-8 are replaced by U+FFFD, the same replacement
# `String::from_utf8_lossy` applies in the trace writer (`read_event_line`
# in crates/ct-shell-trace-writer/src/wire_protocol.rs): each maximal
# invalid subsequence becomes one U+FFFD. Zsh cannot hold a NUL byte in a
# variable, and neither a path nor an argument can contain one.
# https://www.rfc-editor.org/rfc/rfc8259#section-7
# https://doc.rust-lang.org/std/string/struct.String.html#method.from_utf8_lossy
_ct_json_escape() {
    setopt localoptions nomultibyte
    local _ct_s="$1"
    local _ct_n=${#_ct_s}
    local _ct_i=1
    local _ct_out='"'
    local _ct_ch _ct_b _ct_b2 _ct_b3 _ct_b4
    local _ct_need _ct_lo2 _ct_hi2 _ct_got _ct_u
    local _ct_fffd=$'\xef\xbf\xbd'

    while (( _ct_i <= _ct_n )); do
        _ct_ch=$_ct_s[_ct_i]
        printf -v _ct_b '%d' "'${_ct_ch}"
        if (( _ct_b < 128 )); then
            case ${_ct_b} in
                34) _ct_out+='\"' ;;
                92) _ct_out+="\\\\" ;;
                8) _ct_out+='\b' ;;
                9) _ct_out+='\t' ;;
                10) _ct_out+='\n' ;;
                12) _ct_out+='\f' ;;
                13) _ct_out+='\r' ;;
                *)
                    if (( _ct_b < 32 )); then
                        printf -v _ct_u '\\u%04x' "${_ct_b}"
                        _ct_out+="${_ct_u}"
                    else
                        _ct_out+="${_ct_ch}"
                    fi
                    ;;
            esac
            _ct_i=$((_ct_i + 1))
            continue
        fi

        # Expected length and the legal range of the second byte, from the
        # UTF-8 well-formed subsequences in Unicode Table 3-7. Lead bytes
        # outside that table (continuations, C0/C1, F5–FF) are one U+FFFD.
        _ct_need=0
        _ct_lo2=128
        _ct_hi2=191
        if (( _ct_b >= 194 && _ct_b <= 223 )); then
            _ct_need=2
        elif (( _ct_b == 224 )); then
            _ct_need=3
            _ct_lo2=160
        elif (( _ct_b >= 225 && _ct_b <= 236 )); then
            _ct_need=3
        elif (( _ct_b == 237 )); then
            _ct_need=3
            _ct_hi2=159
        elif (( _ct_b >= 238 && _ct_b <= 239 )); then
            _ct_need=3
        elif (( _ct_b == 240 )); then
            _ct_need=4
            _ct_lo2=144
        elif (( _ct_b >= 241 && _ct_b <= 243 )); then
            _ct_need=4
        elif (( _ct_b == 244 )); then
            _ct_need=4
            _ct_hi2=143
        fi

        if (( _ct_need == 0 )); then
            _ct_out+="${_ct_fffd}"
            _ct_i=$((_ct_i + 1))
            continue
        fi

        # Consume the longest valid prefix of this sequence. A truncated
        # or otherwise ill-formed prefix is one U+FFFD; the first byte
        # that does not belong is left for the next iteration.
        _ct_got=1
        if (( _ct_i + 1 <= _ct_n )); then
            _ct_ch=$_ct_s[_ct_i+1]
            printf -v _ct_b2 '%d' "'${_ct_ch}"
            if (( _ct_b2 >= _ct_lo2 && _ct_b2 <= _ct_hi2 )); then
                _ct_got=2
                if (( _ct_need >= 3 )); then
                    if (( _ct_i + 2 <= _ct_n )); then
                        _ct_ch=$_ct_s[_ct_i+2]
                        printf -v _ct_b3 '%d' "'${_ct_ch}"
                        if (( _ct_b3 >= 128 && _ct_b3 <= 191 )); then
                            _ct_got=3
                            if (( _ct_need == 4 )); then
                                if (( _ct_i + 3 <= _ct_n )); then
                                    _ct_ch=$_ct_s[_ct_i+3]
                                    printf -v _ct_b4 '%d' "'${_ct_ch}"
                                    if (( _ct_b4 >= 128 && _ct_b4 <= 191 )); then
                                        _ct_got=4
                                    fi
                                fi
                            fi
                        fi
                    fi
                fi
            fi
        fi

        if (( _ct_got == _ct_need )); then
            _ct_out+="${_ct_s[_ct_i,_ct_i+_ct_need-1]}"
            _ct_i=$((_ct_i + _ct_need))
        else
            _ct_out+="${_ct_fffd}"
            _ct_i=$((_ct_i + _ct_got))
        fi
    done
    _ct_out+='"'
    printf '%s' "${_ct_out}"
}

# Write enhanced metadata with language-specific fields
_ct_write_enhanced_metadata() {
    local _ct_args_json="["
    local _ct_first=true
    local _ct_escaped
    for _ct_arg in "${_ct_script_args[@]}"; do
        if [[ "$_ct_first" == true ]]; then
            _ct_first=false
        else
            _ct_args_json+=","
        fi
        _ct_escaped="$(_ct_json_escape "$_ct_arg")"
        _ct_args_json+="${_ct_escaped}"
    done
    _ct_args_json+="]"

    # The version is the FIRST x.y[.z] on the `zsh --version` banner. The
    # banner also names the host triple, which on macOS carries a version of
    # its own ("(aarch64-apple-darwin24.0)"); `grep -o` prints every match on
    # its own line, so only the first is kept, or the JSON string would hold
    # a raw newline. An empty result falls back to the running zsh's version.
    local _ct_zsh_version
    _ct_zsh_version=$("$_ct_zsh" --version | head -n 1 | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -n 1) || true
    [[ -n "$_ct_zsh_version" ]] || _ct_zsh_version="$ZSH_VERSION"

    cat > "$_ct_output_dir/trace_db_metadata.json" <<METADATA
{
  "language": $(_ct_json_escape "zsh"),
  "program": $(_ct_json_escape "$_ct_script_native"),
  "args": $_ct_args_json,
  "workdir": $(_ct_json_escape "$(_ct_native_path "$(pwd)")"),
  "recorder": $(_ct_json_escape "codetracer-zsh-recorder"),
  "zsh_version": $(_ct_json_escape "$_ct_zsh_version")
}
METADATA
}

_ct_write_enhanced_metadata

# The trace writer binary now writes symbols.json directly as a sidecar file
# alongside the .ct container. Only write an empty fallback if the trace writer
# did not produce one (e.g. if it crashed before finishing).
if [[ ! -f "$_ct_output_dir/symbols.json" ]]; then
    echo "[]" > "$_ct_output_dir/symbols.json"
fi

exit "$_ct_exit_code"
