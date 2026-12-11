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
Linux dev shell provides as `CT_TEST_BASH_4_0`, and
`tests/test_bash_suite_under_old_bash.sh` runs the recording suite under
Bash 4.0, 4.2 and 4.3 (`CT_TEST_BASH_4_0`, `_4_2`, `_4_3`;
`just test-bash-4-0`, `test-bash-4-2`, `test-bash-4-3`).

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

## Output

The trace bundle written to `--out-dir` contains:

```
<out-dir>/
  trace.ct                     # CTFS container with the multi-stream event log
                               #   (program, args, working directory and the
                               #   interned source paths live inside meta.dat /
                               #   the paths stream)
  symbols.json                 # function names for symbol search
  files/                       # copies of every source file referenced by the trace
```

The container is `trace.ct` whatever the script is called, the name the
CodeTracer recorder CLI conventions give it; `ct` reads the recording's
metadata from its `meta.dat`, so no metadata sidecar is written beside it.
The trace writer streams the container into a hidden staging directory in
`--out-dir` and moves it to `trace.ct` once the rest of the bundle is
written, so a `trace.ct` from this run means the whole bundle is there.

The `files/` directory is populated by the trace writer, which copies each
source file interned in the container's paths stream to
`files/<absolute-path-without-leading-slash>`, so the bundle is
self-contained. There is no `trace_paths.json` (retired with the v3 CTFS
rollout) — the source paths live inside the `.ct` container.

To inspect the bundle:

```bash
ct print --json    <out-dir>/trace.ct   # full JSON dump
ct print --summary <out-dir>/trace.ct   # high-level overview
ct print --follow  <out-dir>/trace.ct   # human-readable event stream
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
