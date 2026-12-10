# codetracer-bash-recorder

A Bash trace recorder that captures step-by-step execution and emits the
canonical CodeTracer CTFS `.ct` container.

## Architecture

* `launcher.sh` — CLI entry point.  Resolves the target script, sets up
  the FD 3 event stream between the recorder and the trace writer (staged
  through a temporary file; the recorder moves it to a descriptor of 10 or
  above before the script runs, so the script keeps FD 3), and forwards
  argv as `--args ...` so the implicit `<toplevel>` call records the
  script's positional parameters.  Wrapped by `codetracer-bash-recorder`
  so the recorder is invoked by its canonical `codetracer-<lang>-recorder`
  name.
* `recorder.sh` — DEBUG/ERR/RETURN-trap-based instrumentation layer.
  Emits the line-oriented wire protocol consumed by
  `crates/ct-shell-trace-writer/`.

The recorder sources the script into its own shell, so that its traps
apply to it. The script still sees its own path as `$0`: the script's
absolute path, equal to `${BASH_SOURCE[0]}` at its top level, so the usual
`[[ "${BASH_SOURCE[0]}" == "$0" ]] && main "$@"` guard holds and
`$(dirname "$0")` names the script's directory. One difference from a
direct run remains: a script given by a relative path (`./x.sh`) sees `$0`
as an absolute path. Bash 5.0 and later set `$0` through `BASH_ARGV0`; on
Bash 4 the recorder re-enters itself once as a file sourced by
`bash -c '...' <script-path>`, the only way to choose `$0` there. That
`-c` shell shows in two more ways on Bash 4 only: `$-` contains `c`, and
a file named by `BASH_ENV` is read once more before the script starts.

## Requirements

Bash 4.0 or newer, both for the launcher and for the recorded script (the
`bash` found on `PATH` runs both). On an older Bash the launcher exits with
an error that names the version it found. `tests/test_bash_recorder_cli.sh`
runs the recorder under Bash 4.0, the oldest supported release, which the
Linux dev shell provides as `CT_TEST_BASH_4_0`.

## Usage

```bash
codetracer-bash-recorder --out-dir ./traces -- script.sh arg1 arg2
codetracer-bash-recorder --help
codetracer-bash-recorder --version
```

The recorder follows the CLI conventions shared by every CodeTracer recorder:

| Convention          | Compliance                                                                     |
| ------------------- | ------------------------------------------------------------------------------ |
| Binary name         | `codetracer-bash-recorder` (wrapper script delegates to `launcher.sh`)         |
| `--out-dir`/`-o`    | Required (or `CODETRACER_BASH_RECORDER_OUT_DIR`)                               |
| `--help`/`-h`       | Prints binary name + version, options, env vars, and `ct print` instructions   |
| `--version`/`-V`    | Prints `codetracer-bash-recorder <version>` from the top-level `VERSION` file  |
| Output format       | CTFS-only — no `--format` flag; convert via `ct print` from the trace-format-nim repo |
| Env vars            | `CODETRACER_BASH_RECORDER_OUT_DIR`, `CODETRACER_BASH_RECORDER_DISABLED`, `CODETRACER_BASH_RECORDER_TRACE_WRITER`        |

## Subshells and background jobs

A subshell of the script (a background job, a `$(...)`, a pipeline
element, a `( ... )`) is recorded too: it writes its events to the same
stream as the shell that started it. Every event line names the shell
process that wrote it (`$BASHPID`, as `p=`, with a per-process line number
`seq=`; a subshell's first line also names the shell it was started from,
`pp=`, and that shell's last line before the fork, `ps=`), and the trace
writer records each such process as a thread of the
trace, with its own frames, written one call after another (the trace
has one call stack): the script's own shell is thread 0,
and the others are numbered 1, 2, ... in the order they first write, so
recording the same script again gives the same thread ids. Two background
jobs that run at the same time are written one call after the other, each
call whole, so that their steps, variables and returns stay in their own
frames. A background job that is still inside a function holds the script's
later events back until it returns or the script exits; a job still inside
a function when the script exits has that frame closed with no return value.

The writer holds back at most 100,000 events at once. Past that, it ends
the calls in the way with no return value, writes the events it held back
in the order they arrived, and records a trace log event in each thread
concerned, so that the trace shows where it is degraded; a later return
from a call ended this way is reported on stderr and ignored.

## Output

The trace bundle written to `--out-dir` contains:

```
<out-dir>/
  <script>.ct                  # CTFS container with the multi-stream event log
                               #   (program, args, and interned source paths
                               #   all live inside meta.dat / the paths stream)
  symbols.json                 # function names for symbol search
  trace_db_metadata.json       # language-specific metadata (bash version, recorder, ...)
  files/                       # copies of every source file referenced by the trace
```

The `files/` directory is populated by the trace writer, which copies each
source file interned in the container's paths stream to
`files/<absolute-path-without-leading-slash>`, so the bundle is
self-contained. There is no `trace_paths.json` (retired with the v3 CTFS
rollout) — the source paths live inside the `.ct` container.

To inspect the bundle:

```bash
ct print --json   <out-dir>/<script>.ct   # full JSON dump
ct print --summary <out-dir>/<script>.ct  # high-level overview
ct print --follow <out-dir>/<script>.ct   # human-readable event stream
```

`ct print` ships with `codetracer-trace-format-nim`; the recorder
itself is hard-pinned to CTFS to keep the toolchain's on-disk
representation canonical.

## Environment variables

| Variable                            | Effect                                                                  |
| ----------------------------------- | ----------------------------------------------------------------------- |
| `CODETRACER_BASH_RECORDER_OUT_DIR`  | Default value for `--out-dir`.  CLI flag wins.                          |
| `CODETRACER_BASH_RECORDER_DISABLED` | When set to `1`/`true`/`yes`, exec the target script directly with no recording.  Useful for short-circuiting the recorder in CI when the binary is on PATH but tracing is undesired. |
| `CODETRACER_BASH_RECORDER_TRACE_WRITER` | Path of the `ct-shell-trace-writer` to run. When set, it must name an executable file, and the launcher uses it instead of looking for the writer on `PATH`, under `$CARGO_TARGET_DIR` and in `target/` (release before debug). A caller that has just built the writer, such as this repository's tests, sets it so that the recording uses exactly that build. |
